import AppKit
import SwiftUI
import WSCore

struct SavedCommand: Codable, Identifiable, Hashable { var id = UUID().uuidString; var name: String, command: String, directory = "" }
struct Bookmark: Codable, Identifiable, Hashable { var id: String { path }; var name: String, path: String }

/// How one tab is divided.
indirect enum PaneNode: Codable, Hashable {
    case leaf(String), split(sideBySide: Bool, [PaneNode])
    var leaves: [String] { switch self { case .leaf(let id): [id]; case .split(_, let c): c.flatMap(\.leaves) } }
    func splitting(_ id: String, with new: String, sideBySide: Bool) -> PaneNode {
        switch self {
        case .leaf(let x): return x == id ? .split(sideBySide: sideBySide, [self, .leaf(new)]) : self
        case .split(let s, let c):
            // A split in the same direction joins the row instead of nesting.
            if s == sideBySide, let i = c.firstIndex(of: .leaf(id)) { var c = c; c.insert(.leaf(new), at: i + 1); return .split(sideBySide: s, c) }
            return .split(sideBySide: s, c.map { $0.splitting(id, with: new, sideBySide: sideBySide) })
        }
    }
    func removing(_ id: String) -> PaneNode? {
        switch self {
        case .leaf(let x): return x == id ? nil : self
        case .split(let s, let c): let k = c.compactMap { $0.removing(id) }; return k.isEmpty ? nil : k.count == 1 ? k[0] : .split(sideBySide: s, k)
        }
    }
}

@MainActor @Observable
final class TerminalPane: Identifiable {
    let id: String; let profile: ShellProfile
    private(set) var process: TerminalProcess? = nil
    private(set) var title = ""
    private(set) var exitCode: Int32? = nil
    private(set) var startError: String? = nil
    private(set) var jobStarted: Date? = nil
    @ObservationIgnored weak var view: TerminalGridView?
    @ObservationIgnored var onJobFinished: (TimeInterval) -> Void = { _ in }
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private(set) var directory: String
    init(id: String = UUID().uuidString, profile: ShellProfile, directory: String) { self.id = id; self.profile = profile; self.directory = directory }

    func start(environment: [String: String]) {
        exitCode = nil; startError = nil
        if !FileManager.default.fileExists(atPath: directory) { startError = "The folder \(directory) is not available"; return }
        do {
            process = try TerminalProcess(profile.path, profile.arguments, directory: directory, environment: environment,
                onChange: { [weak self] in MainActor.assumeIsolated { self?.changed() } }, onExit: { [weak self] code in MainActor.assumeIsolated { self?.ended(code) } })
        } catch { startError = error.localizedDescription }
    }
    private func changed() { view?.outputArrived(); if let t = process?.snapshot({ $0.title }), t != title { title = t } }
    private func ended(_ code: Int32) { exitCode = code; watch?.cancel(); watch = nil; jobStarted = nil; view?.outputArrived() }
    var currentDirectory: String { if let d = process?.workingDirectory { directory = d }; return directory }
    var name: String { title.isEmpty ? (directory as NSString).lastPathComponent : title }

    func run(_ command: String) { process?.write(command + "\r"); typed([13]) }
    /// After Return, checks whether a program took over the terminal, and only then keeps checking until it ends.
    func typed(_ bytes: [UInt8]) {
        guard bytes.contains(13), watch == nil else { return }
        watch = Task { [weak self] in
            let start = Date.now
            try? await Task.sleep(for: .milliseconds(400))
            while !Task.isCancelled, let self, self.process?.isBusy == true { if self.jobStarted == nil { self.jobStarted = start }; try? await Task.sleep(for: .seconds(1)) }
            guard !Task.isCancelled, let self else { return }
            self.watch = nil; if self.jobStarted != nil { self.jobStarted = nil; self.onJobFinished(Date.now.timeIntervalSince(start)) }
        }
    }
    func close() { watch?.cancel(); watch = nil; _ = currentDirectory; process?.terminate(); process = nil }
}

@MainActor @Observable
final class TerminalTab: Identifiable {
    let id = UUID().uuidString
    var root: PaneNode
    var panes: [String: TerminalPane]
    var focused: String
    init(_ pane: TerminalPane) { root = .leaf(pane.id); panes = [pane.id: pane]; focused = pane.id }
    init(root: PaneNode, panes: [TerminalPane], focused: String) { self.root = root; self.panes = Dictionary(uniqueKeysWithValues: panes.map { ($0.id, $0) }); self.focused = focused }
    var active: TerminalPane? { panes[focused] ?? panes[root.leaves[0]] }
}

@MainActor @Observable
final class TerminalModule: WorkstationModule {
    static let info = ModuleInfo("terminal", "Terminal", group: .developer, symbol: "terminal", summary: "Shell tabs, split panes and saved commands.", background: "Keeps open shells running until you close them.")
    @ObservationIgnored let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    private(set) var tabs: [TerminalTab] = []
    var selected: String?
    /// Read only when the person opens history search.
    private(set) var history: [String]?
    init(suite: Suite) { self.suite = suite }

    struct SavedPane: Codable { var id: String, directory: String, profile: String }
    struct SavedTab: Codable { var root: PaneNode, panes: [SavedPane], focused: String }
    var layout: [SavedTab] { suite.settings.get("private.terminal.layout", []) }
    var saved: [SavedCommand] { get { suite.settings.get("terminal.saved", []) } set { suite.settings.set("terminal.saved", newValue) } }
    var bookmarks: [Bookmark] { get { suite.settings.get("terminal.bookmarks", []) } set { suite.settings.set("terminal.bookmarks", newValue) } }
    var customProfiles: [ShellProfile] { get { suite.settings.get("terminal.profiles", []) } set { suite.settings.set("terminal.profiles", newValue) } }
    var defaultProfile: String { get { suite.settings.get("terminal.profile", "login") } set { suite.settings.set("terminal.profile", newValue) } }
    var themeID: String { get { suite.settings.get("terminal.theme", "app") } set { suite.settings.set("terminal.theme", newValue) } }
    var fontSize: Double { get { suite.settings.get("terminal.font", 13) } set { suite.settings.set("terminal.font", newValue) } }
    /// Seconds before a finished command is worth a note. 0 turns it off.
    var longTask: Double { get { suite.settings.get("terminal.longTask", 30) } set { suite.settings.set("terminal.longTask", newValue) } }
    var profiles: [ShellProfile] {
        // Isolated runs never start a personal login shell.
        if suite.isIsolated { var p = ShellProfile(name: "Shell", path: "/bin/sh"); p.id = "login"; return [p] + customProfiles }
        var login = ShellProfile(name: "Login shell", path: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh", arguments: ["-l"]); login.id = "login"
        var bash = ShellProfile(name: "Bash", path: "/bin/bash", arguments: ["-l"]); bash.id = "bash"
        return [login, bash] + customProfiles
    }
    var current: TerminalTab? { tabs.first { $0.id == selected } ?? tabs.last }

    func environment(_ p: ShellProfile, extra: [String: String] = [:]) -> [String: String] {
        let mine = ProcessInfo.processInfo.environment
        var e = mine.filter { ["USER", "LOGNAME", "TMPDIR", "SSH_AUTH_SOCK", "LANG", "PATH", "__CF_USER_TEXT_ENCODING"].contains($0.key) }
        e["HOME"] = suite.isIsolated ? suite.dataDirectory.path : NSHomeDirectory(); e["SHELL"] = p.path
        e["TERM"] = "xterm-256color"; e["COLORTERM"] = "truecolor"; e["TERM_PROGRAM"] = "Workstation"; if e["LANG"] == nil { e["LANG"] = "en_US.UTF-8" }
        return e.merging(p.environment) { $1 }.merging(extra) { $1 }
    }
    private func makePane(_ profile: String?, _ directory: String?, id: String = UUID().uuidString, extra: [String: String] = [:]) -> TerminalPane {
        let p = profiles.first { $0.id == profile || $0.name == profile } ?? profiles.first { $0.id == defaultProfile } ?? profiles[0]
        let dir = [directory, p.directory].compactMap { $0 }.first { !$0.isEmpty } ?? suite.home.path
        if suite.isIsolated { try? FileManager.default.createDirectory(at: suite.home, withIntermediateDirectories: true) }
        let pane = TerminalPane(id: id, profile: p, directory: (dir as NSString).expandingTildeInPath)
        pane.onJobFinished = { [weak self, weak pane] s in
            guard let self, let pane else { return }
            self.saveLayout()
            if self.longTask > 0, s >= self.longTask { self.suite.notices.post(.info, "A command finished in \(pane.name)", detail: "It ran for \(Format.duration(s)).", command: "terminal.show", alert: true) }
        }
        pane.start(environment: environment(p, extra: extra)); return pane
    }
    @discardableResult
    func open(directory: String? = nil, profile: String? = nil, extra: [String: String] = [:]) -> TerminalPane {
        let pane = makePane(profile, directory, extra: extra), tab = TerminalTab(pane)
        tabs.append(tab); selected = tab.id; saveLayout(); return pane
    }
    func split(sideBySide: Bool) {
        guard let t = current, let a = t.active else { return }
        let pane = makePane(a.profile.id, a.currentDirectory)
        t.panes[pane.id] = pane; t.root = t.root.splitting(a.id, with: pane.id, sideBySide: sideBySide); t.focused = pane.id; saveLayout()
    }
    func closePane(_ id: String) {
        guard let t = tabs.first(where: { $0.panes[id] != nil }) else { return }
        guard let rest = t.root.removing(id) else { closeTab(t.id); return }
        t.panes.removeValue(forKey: id)?.close(); t.root = rest; if t.focused == id { t.focused = rest.leaves[0] }; saveLayout()
    }
    func closeTab(_ id: String) {
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[i].panes.values.forEach { $0.close() }; tabs.remove(at: i)
        if selected == id { selected = tabs.isEmpty ? nil : tabs[min(i, tabs.count - 1)].id }; saveLayout()
    }
    func saveLayout() {
        suite.settings.set("private.terminal.layout", tabs.map { t in SavedTab(root: t.root, panes: t.panes.values.map { .init(id: $0.id, directory: $0.currentDirectory, profile: $0.profile.id) }, focused: t.focused) })
    }
    /// Reopens folders and panes with fresh shells. Programs are not brought back.
    func restoreLayout() {
        guard tabs.isEmpty else { return }
        tabs = layout.compactMap { s in
            guard Set(s.root.leaves) == Set(s.panes.map(\.id)), !s.panes.isEmpty else { return nil }
            return TerminalTab(root: s.root, panes: s.panes.map { makePane($0.profile, $0.directory, id: $0.id) }, focused: s.focused)
        }
        selected = tabs.first?.id
    }
    /// Opening the page is the request for a shell. Closing the last tab is respected until the page is opened again.
    func startIfEmpty() { guard tabs.isEmpty else { return }; restoreLayout(); if tabs.isEmpty { open() } }
    func loadHistory(from url: URL? = nil) {
        let file = url ?? suite.home.appending(path: ".zsh_history")
        history = (try? Data(contentsOf: file, options: .mappedIfSafe)).map(ShellText.history) ?? []
    }
    func activate() {}
    func deactivate() { if !tabs.isEmpty { saveLayout() }; tabs.flatMap(\.panes.values).forEach { $0.close() }; tabs = []; history = nil }

    var commands: [Command] {
        let folder = CommandInput("directory", "Folder", kind: .folder, optional: true), profile = CommandInput("profile", "Shell profile", optional: true)
        let needsPane: @MainActor () -> Availability = { [weak self] in self?.current == nil ? .unavailable("Open a terminal first") : .available }
        return [
            Command("terminal.show", "Show terminal", symbol: "terminal", module: "terminal", effect: .opensInterface) { _ in self.suite.openModule("terminal"); return CommandResult("Terminal opened") },
            Command("terminal.new", "New terminal", symbol: "plus.rectangle", module: "terminal", keywords: ["shell", "tab"], inputs: [folder, profile], effect: .opensInterface, recovery: "Close the tab.") { i in
                let p = self.open(directory: i["directory"], profile: i["profile"]); if let e = p.startError { throw Problem(e) }
                self.suite.openModule("terminal"); return CommandResult("Terminal opened in \((p.directory as NSString).lastPathComponent)") },
            Command("terminal.restore", "Reopen terminal folders", subtitle: "Fresh shells in the folders you last had open", symbol: "arrow.counterclockwise", module: "terminal", effect: .opensInterface, recovery: "Close the tabs.", availability: { [weak self] in
                guard let self else { return .unavailable("The terminal is off") }; return !self.tabs.isEmpty ? .unavailable("Terminal tabs are already open") : self.layout.isEmpty ? .unavailable("No terminal folders were saved yet") : .available }) { _ in
                self.restoreLayout(); self.suite.openModule("terminal"); return CommandResult("Reopened \(self.tabs.count) \(self.tabs.count == 1 ? "tab" : "tabs")") },
            { var c = Command("terminal.run", "Run in terminal", subtitle: "Types a command into a new tab", symbol: "play.rectangle", module: "terminal", inputs: [CommandInput("command", "Command"), folder, profile, CommandInput("environment", "Environment profile", optional: true)], effect: .opensInterface, recovery: "Press Control-C or close the tab.", preview: { i in
                CommandPreview("Run this in your shell?", changes: [Change("Command", to: i["command"]!), Change("Folder", to: i["directory"].flatMap { $0.isEmpty ? nil : $0 } ?? "Home")], warning: "It runs with your account's access.", confirmLabel: "Run") }) { i in
                let extra = try i["environment"].flatMap { $0.isEmpty ? nil : try EnvironmentProfiles(suite: self.suite).resolve($0) } ?? [:]
                let p = self.open(directory: i["directory"], profile: i["profile"], extra: extra); if let e = p.startError { throw Problem(e) }
                p.run(i["command"]!); self.suite.openModule("terminal"); return CommandResult("Started in a new tab") }; c.previewsForUser = false; return c }(),
            Command("terminal.splitRight", "Split pane to the right", symbol: "rectangle.split.2x1", module: "terminal", effect: .suiteOnly, availability: needsPane) { _ in self.split(sideBySide: true); return CommandResult("Pane added") },
            Command("terminal.splitDown", "Split pane below", symbol: "rectangle.split.1x2", module: "terminal", effect: .suiteOnly, availability: needsPane) { _ in self.split(sideBySide: false); return CommandResult("Pane added") },
            Command("terminal.keepAwake", "Keep awake for a task", subtitle: "Like caffeinate, with an end time", symbol: "cup.and.saucer", module: "terminal", keywords: ["caffeinate", "sleep"], inputs: [CommandInput("minutes", "Minutes", kind: .number, placeholder: "60")], effect: .changesSetting, recovery: "Run Let the Mac sleep, or wait for the timer.") { i in
                guard let m = Double(i["minutes"]!), m > 0, m <= 1440 else { throw Problem("Enter between 1 and 1440 minutes") }
                self.releaseWake(); let id = try self.suite.wake.start("Terminal task", seconds: m * 60); self.wake = self.scope.hold { [suite = self.suite] in suite.wake.stop(id) }
                return CommandResult("The Mac stays awake for \(Int(m)) minutes") },
            Command("terminal.allowSleep", "Let the Mac sleep", subtitle: "Ends the terminal's wake session", symbol: "moon", module: "terminal", keywords: ["caffeinate"], effect: .changesSetting, recovery: "Start a new wake session.") { _ in self.releaseWake(); return CommandResult("Normal sleep is back") },
        ]
    }
    @ObservationIgnored private var wake: UUID?
    var isKeepingAwake: Bool { suite.wake.sessions.contains { $0.reason == "Terminal task" } }
    private func releaseWake() { scope.release(wake); wake = nil }
    func makeView() -> AnyView { AnyView(TerminalPage(module: self)) }
}
