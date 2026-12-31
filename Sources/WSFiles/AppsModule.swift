import AppKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers
import WSCore

@MainActor @Observable
public final class AppsModule: WorkstationModule {
    public static let info = ModuleInfo("apps", "Applications", group: .files, symbol: "square.grid.2x2", summary: "What is installed, how big it is, who signed it and what it leaves behind.",
                                        background: "Nothing. Usage history is separate and off by default.")
    @ObservationIgnored public let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    public let index: AppIndex
    @ObservationIgnored var library: URL
    @ObservationIgnored var bin: Bin
    @ObservationIgnored let events: NotificationCenter
    @ObservationIgnored var brew: Homebrew
    @ObservationIgnored var isRunning: (InstalledApp) -> Bool = { a in !NSRunningApplication.runningApplications(withBundleIdentifier: a.bundleID).isEmpty }
    @ObservationIgnored var fetch: @Sendable (URL) async throws -> Data = { u in
        var r = URLRequest(url: u); r.timeoutInterval = 10
        let (d, _) = try await URLSession(configuration: .ephemeral).data(for: r); return d
    }
    public internal(set) var facts: [String: AppFacts] = [:]
    public internal(set) var sizes: [String: Int64] = [:]
    public internal(set) var orphans: [SizedFile]?
    public internal(set) var updates: [String: String]?
    public internal(set) var packages: [Homebrew.Outdated]?
    public private(set) var using: (id: String, since: Date)?
    @ObservationIgnored private var tracker: [UUID] = []

    public required convenience init(suite: Suite) { self.init(suite: suite, index: AppIndex(roots: suite.isIsolated ? AppIndex.isolatedRoots : AppIndex.standardRoots)) }
    init(suite: Suite, index: AppIndex) {
        self.suite = suite; self.index = index
        library = suite.isIsolated ? suite.dataDirectory.appending(path: "Library") : URL(filePath: NSHomeDirectory() + "/Library")
        bin = .of(suite); events = suite.isIsolated ? NotificationCenter() : NSWorkspace.shared.notificationCenter
        brew = suite.isIsolated ? Homebrew(candidates: []) : Homebrew()
        if suite.isIsolated { isRunning = { _ in false } }
    }
    public var versionLog: [VersionChange] { suite.settings.get("apps.versionLog", []) }
    /// Seconds in front per app and day, kept for 90 days.
    public var usage: [String: [String: Double]] { suite.settings.get("private.apps.usage", [:]) }
    public var tracksUsage: Bool { suite.settings.get("apps.trackUsage", false) }

    public func activate() { trackUsage() }
    public func deactivate() { closeUsage() }
    /// Privacy mode pauses the record without changing the choice.
    private var records: Bool { tracksUsage && !suite.settings.get("privacy.mode", false) }
    public func trackUsage() {
        tracker.forEach(scope.release); tracker = []
        guard records else { closeUsage(); return }
        tracker = [scope.observe(NSWorkspace.didActivateApplicationNotification, center: events) { [weak self] n in
            self?.became((n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier) },
            scope.observe(NSWorkspace.willSleepNotification, center: events) { [weak self] _ in self?.closeUsage() }]
    }
    func became(_ id: String?, at now: Date = .now) { closeUsage(at: now); if records, let id { using = (id, now) } }
    private func closeUsage(at now: Date = .now) {
        guard let u = using else { return }; using = nil
        let s = now.timeIntervalSince(u.since); guard s >= 1 else { return }
        var all = usage; all[Self.day(now), default: [:]][u.id, default: 0] += s
        for old in all.keys.sorted().dropLast(90) { all[old] = nil }
        suite.settings.set("private.apps.usage", all)
    }
    static func day(_ d: Date) -> String { d.formatted(.iso8601.year().month().day()) }
    public func usageTotals(days: Int = 30) -> [(id: String, seconds: Double)] {
        usage.keys.sorted().suffix(days).reduce(into: [String: Double]()) { t, d in usage[d]!.forEach { t[$0.key, default: 0] += $0.value } }.map { ($0.key, $0.value) }.sorted { $0.1 > $1.1 }
    }
    /// Loads the list and notes version changes since last time.
    public func load(refresh: Bool = false) async {
        let first = index.loadedAt == nil; await index.load(refresh: refresh)
        guard first || refresh else { return }
        let old: [String: String] = suite.settings.get("apps.versions", [:]), names: [String: String] = suite.settings.get("apps.names", [:])
        let c = AppTools.changes(old: old, new: index.apps, names: names)
        if !c.isEmpty { suite.settings.set("apps.versionLog", Array((c + versionLog).prefix(500))) }
        suite.settings.set("apps.versions", Dictionary(index.apps.map { ($0.bundleID, $0.version ?? "") }) { a, _ in a })
        suite.settings.set("apps.names", Dictionary(index.apps.map { ($0.bundleID, $0.name) }) { a, _ in a })
    }
    func app(_ path: String?) async throws -> InstalledApp {
        await index.load()
        guard let a = index.apps.first(where: { $0.url.path == path || $0.bundleID == path || $0.name == path }) else { throw Problem("That app is not installed") }; return a
    }
    private func removal(_ i: Inputs) async throws -> (InstalledApp, [URL]) {
        let a = try await app(i["path"])
        guard !a.isApple, !a.url.path.hasPrefix("/System/") else { throw Problem("\(a.name) is part of macOS and will not be removed") }
        guard a.bundleID != Bundle.main.bundleIdentifier else { throw Problem("Workstation cannot remove itself") }
        guard !isRunning(a) else { throw Problem("Quit \(a.name) first") }
        return (a, i["leftovers"] == "Keep" ? [] : AppTools.leftovers(a, library: library, installed: index.apps))
    }

    public var commands: [Command] {
        let id = "apps", path = CommandInput("path", "App", kind: .file)
        return [
            Command("apps.launch", "Open an app", symbol: "arrow.up.right.square", module: id, keywords: ["launch"], inputs: [path], effect: .opensInterface) { [suite] i in
                let u = try Files.existing(i["path"]); guard u.pathExtension == "app" else { throw Problem("That is not an app") }
                let name = u.deletingPathExtension().lastPathComponent
                guard !suite.isIsolated else { return CommandResult("\(name) would open", detail: "Demonstration data. No app was started.") }
                _ = try await NSWorkspace.shared.openApplication(at: u, configuration: .init()); return CommandResult("Opened \(name)") },
            Command("apps.refresh", "Refresh the app list", symbol: "arrow.clockwise", module: id) { [unowned self] _ in await load(refresh: true); return CommandResult("\(index.apps.count) apps installed") },
            Command("apps.inspect", "Inspect an app", subtitle: "Size, architecture, signature and access", symbol: "info.circle", module: id, inputs: [path]) { [unowned self] i in
                let a = try await app(i["path"]), f = await AppTools.facts(a); facts[a.id] = f; sizes[a.id] = f.size
                return CommandResult("\(a.name) \(a.version ?? "")", detail: "\(Format.bytes(f.size)). \(Binary.describe(f.architectures)). \(f.signature.state.rawValue).") },
            Command("apps.measure", "Measure all apps", symbol: "ruler", module: id) { [unowned self] _ in
                await index.load(); for a in index.apps { try Task.checkCancellation(); sizes[a.id] = await Self.measure(a.url) }
                return CommandResult("\(Format.bytes(sizes.values.reduce(0, +))) in \(sizes.count) apps") },
            Command("apps.uninstall", "Uninstall an app", subtitle: "Moves the app and the files it left to the Trash", symbol: "trash", module: id, inputs: [path, CommandInput("leftovers", "Files it left behind", kind: .choice(["Include", "Keep"]), optional: true)], effect: .writesFiles, recovery: "Use Put Back in the Trash", preview: { [unowned self] i in
                let (a, l) = try await removal(i)
                return CommandPreview("Move \(a.name) to the Trash?", changes: ([a.url] + l).map { Change($0.path, to: "Trash, \(Format.bytes(Files.size(of: $0)))") }, warning: l.isEmpty ? nil : "Its settings and saved data go too. Keep them if you may reinstall it.", confirmLabel: "Move to Trash") }) { [unowned self] i in
                let (a, l) = try await removal(i); var failed = 0
                _ = try bin.move(a.url); for u in l { do { _ = try bin.move(u) } catch { failed += 1 } }
                await load(refresh: true); return CommandResult("\(a.name) is in the Trash", detail: failed > 0 ? "\(failed) files could not be moved" : nil) },
            Command("apps.orphans", "Find files left by removed apps", symbol: "questionmark.folder", module: id) { [unowned self] _ in
                await index.load(); let l = library, apps = index.apps
                orphans = await Task.detached { AppTools.orphans(library: l, installed: apps).map { SizedFile(url: $0, size: Files.size(of: $0), date: nil, note: nil) }.sorted { $0.size > $1.size } }.value
                return CommandResult("\(orphans!.count) possible leftovers", detail: "Helpers and command line tools can look the same. Review each one.") },
            Command("apps.trashOrphans", "Move leftovers to the Trash", symbol: "trash", module: id, inputs: [CommandInput("paths", "Files, one per line", kind: .multiline)], effect: .writesFiles, recovery: "Use Put Back in the Trash", preview: { [unowned self] i in
                let l = try chosen(i); return CommandPreview("Move \(l.count) items to the Trash?", changes: l.map { Change($0.lastPathComponent, from: $0.deletingLastPathComponent().path, to: "Trash") }, confirmLabel: "Move to Trash") }) { [unowned self] i in
                let l = try chosen(i); for u in l { _ = try bin.move(u) }; orphans = orphans?.filter { !l.contains($0.url) }; return CommandResult("\(l.count) items are in the Trash") },
            Command("apps.checkUpdates", "Check for app updates", subtitle: "Contacts the update address each app declares", symbol: "arrow.down.circle", module: id, effect: .network, preview: { [unowned self] _ in
                await index.load(); let a = index.apps.filter { Self.feed($0) != nil }; guard !a.isEmpty else { throw Problem("No installed app publishes an update feed. App Store apps update in the App Store.") }
                return CommandPreview("Contact \(a.count) update servers?", changes: a.map { Change($0.name, to: Self.feed($0)!.host() ?? "") }, warning: "Each server sees your IP address. Nothing is downloaded or installed.", confirmLabel: "Check") }) { [unowned self] _ in
                await index.load(); var found: [String: String] = [:], failed = 0
                for a in index.apps { guard let u = Self.feed(a) else { continue }; try Task.checkCancellation()
                    guard let d = try? await fetch(u), let v = AppTools.newestVersion(appcast: d) else { failed += 1; continue }
                    if let now = a.version, AppTools.isNewer(v, than: now) { found[a.id] = v } }
                updates = found; return CommandResult(found.isEmpty ? "No updates found" : "\(found.count) updates available", detail: failed > 0 ? "\(failed) servers did not answer" : nil) },
            Command("apps.loginItems", "Open Login Items settings", symbol: "person.badge.key", module: id, effect: .opensInterface) { [suite] _ in if !suite.isIsolated { SMAppService.openSystemSettingsLoginItems() }; return CommandResult("Opened Login Items") },
            Command("apps.trackUsage", "Turn app usage history on or off", subtitle: "Records which app is in front, on this Mac only", symbol: "clock", module: id, effect: .changesSetting, recovery: "Run it again") { [unowned self] _ in
                suite.settings.set("apps.trackUsage", !tracksUsage); trackUsage(); return CommandResult(tracksUsage ? "Usage history is on" : "Usage history is off") },
            Command("apps.clearUsage", "Clear app usage history", symbol: "trash", module: id, effect: .irreversible, preview: { [unowned self] _ in CommandPreview("Clear usage history?", changes: [Change("\(usage.count) days", to: "Deleted", reversible: false)], confirmLabel: "Clear") }) { [unowned self] _ in suite.settings.remove("private.apps.usage"); return CommandResult("Usage history cleared") },
            Command("apps.setDefault", "Change the default app for a file type", symbol: "doc.badge.gearshape", module: id, inputs: [CommandInput("ext", "File extension", placeholder: "md"), path], effect: .changesSetting, recovery: "Choose the previous app again", preview: { i in
                let (t, a) = try Self.defaultInputs(i); return CommandPreview("Open .\(i["ext"] ?? "") files with \(a.deletingPathExtension().lastPathComponent)?", changes: [Change("Default app", from: NSWorkspace.shared.urlForApplication(toOpen: t)?.deletingPathExtension().lastPathComponent ?? "None", to: a.deletingPathExtension().lastPathComponent)], confirmLabel: "Change") }) { [suite] i in
                let (t, a) = try Self.defaultInputs(i); guard !suite.isIsolated else { return CommandResult("The default would change", detail: "Demonstration data. Nothing was set.") }
                try await NSWorkspace.shared.setDefaultApplication(at: a, toOpen: t); return CommandResult("Default app changed") },
            Command("apps.outdatedPackages", "List outdated Homebrew packages", subtitle: "Homebrew contacts its own servers", symbol: "shippingbox", module: id, effect: .network, availability: { [weak self] in self?.brew.availability ?? .available }) { [unowned self] _ in packages = try await brew.outdated(); return CommandResult("\(packages!.count) packages can be updated") },
            Command("apps.installPackage", "Install a Homebrew package", symbol: "shippingbox", module: id, inputs: [CommandInput("name", "Package")], effect: .network, recovery: "brew uninstall", availability: { [weak self] in self?.brew.availability ?? .available }, preview: { i in CommandPreview("Install \(i["name"] ?? "")?", changes: [Change("Homebrew", to: "Downloads and installs \(i["name"] ?? "")")], confirmLabel: "Install") }) { [unowned self] i in try await brew.install(i["name"] ?? ""); return CommandResult("Installed \(i["name"] ?? "")") },
            Command("apps.updatePackages", "Update all Homebrew packages", symbol: "shippingbox", module: id, effect: .network, availability: { [weak self] in self?.brew.availability ?? .available }, preview: { [unowned self] _ in let l = try await brew.outdated(); return CommandPreview("Update \(l.count) packages?", changes: l.map { Change($0.name, from: $0.installed, to: $0.current) }, confirmLabel: "Update") }) { [unowned self] _ in let l = try await brew.outdated(); try await brew.upgrade(l.map(\.name)); return CommandResult("\(l.count) packages updated") },
        ]
    }
    nonisolated static func measure(_ u: URL) async -> Int64 { Files.size(of: u) }
    /// Only encrypted feeds are contacted.
    static func feed(_ a: InstalledApp) -> URL? { a.updateFeed.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil } }
    private static func defaultInputs(_ i: Inputs) throws -> (UTType, URL) {
        guard let t = UTType(filenameExtension: (i["ext"] ?? "").trimmingCharacters(in: .init(charactersIn: ". "))), !t.isDynamic else { throw Problem("macOS does not know this file type") }
        return (t, try Files.existing(i["path"]))
    }
    private func chosen(_ i: Inputs) throws -> [URL] {
        let l = Files.list(i["paths"]).filter(Files.exists); guard !l.isEmpty else { throw Problem("Nothing is selected") }
        for u in l { guard Files.isInside(u, library), Files.relative(u, to: library).contains("/") else { throw Problem("“\(u.lastPathComponent)” is not an app support file") } }
        return l
    }
    public func search(_ query: String) async -> [SearchHit] {
        guard !query.isEmpty else { return [] }
        await load()
        return index.matches(query).map { a, s in
            SearchHit(id: "app." + a.url.path, title: a.name, subtitle: "Application" + (a.version.map { " · \($0)" } ?? ""), symbol: "app", group: "Applications", score: s, icon: { NSWorkspace.shared.icon(forFile: a.url.path) }, command: "apps.launch", inputs: ["path": a.url.path])
        }
    }
    public func makeView() -> AnyView { AnyView(AppsView(m: self)) }
}

struct AppsView: View {
    enum Tab: String, CaseIterable { case installed = "Installed", leftovers = "Leftovers", background = "Background", history = "History", packages = "Updates" }
    @Environment(\.theme) private var theme
    let m: AppsModule
    @State var tab = Tab.installed
    @State private var query = ""
    @State private var selected: InstalledApp?
    @State private var order = "Name"
    @State private var items: [BackgroundItem] = []
    @State private var installs: [AppTools.Install] = []
    @State private var unused: [(app: InstalledApp, last: Date)] = []
    @State private var picked: Set<String> = []
    @State private var request: RunRequest?
    private var shown: [InstalledApp] {
        let l = query.isEmpty ? m.index.apps : m.index.apps.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.bundleID.localizedCaseInsensitiveContains(query) }
        return order == "Size" ? l.sorted { (m.sizes[$0.id] ?? -1) > (m.sizes[$1.id] ?? -1) } : l
    }
    var body: some View {
        Page("Applications", subtitle: m.index.loadedAt == nil ? "Reading the app list" : "\(m.index.apps.count) apps" + (m.sizes.isEmpty ? "" : ", \(Format.bytes(m.sizes.values.reduce(0, +))) measured")) {
            CommandButton("apps.measure", title: "Measure sizes"); CommandButton("apps.refresh", title: "Refresh")
        } content: {
            Picker("Section", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
            switch tab { case .installed: installed; case .leftovers: leftovers; case .background: background; case .history: history; case .packages: packages }
        }.task { await m.load() }.runs($request) { if $0.succeeded, selected.map({ s in !m.index.apps.contains(s) }) == true { selected = nil } }
    }
    @ViewBuilder private var installed: some View {
        HStack {
            TextField("Filter apps", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 300)
            Picker("Sort by", selection: $order) { Text("Name").tag("Name"); Text("Size").tag("Size") }.fixedSize()
        }
        if let a = selected { detail(a) }
        LazyVStack(spacing: 0) {
            ForEach(shown) { a in
                Button { selected = a; request = RunRequest(id: "apps.inspect", inputs: ["path": a.id]) } label: {
                    HStack(spacing: Space.m) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: a.url.path)).resizable().frame(width: 26, height: 26).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) { Text(a.name).lineLimit(1); Text(a.bundleID).font(.caption).foregroundStyle(theme.inkSoft).lineLimit(1) }
                        Spacer()
                        Text(a.version ?? "").foregroundStyle(theme.inkSoft).monospacedDigit().lineLimit(1)
                        if !m.sizes.isEmpty { Text(m.sizes[a.id].map(Format.bytes) ?? "").monospacedDigit().frame(width: 76, alignment: .trailing) }
                    }.padding(.vertical, 5).padding(.horizontal, 6).background(selected == a ? theme.hover : .clear, in: .rect(cornerRadius: 6)).contentShape(.rect)
                }.buttonStyle(.plain).accessibilityHint("Shows details")
            }
        }
    }
    private func detail(_ a: InstalledApp) -> some View {
        Block(a.name, note: a.version) { HStack { CommandButton("apps.launch", title: "Open", inputs: ["path": a.id]); if !a.isApple { CommandButton("apps.uninstall", title: "Uninstall…", inputs: ["path": a.id], style: .danger) }; Button("Close") { selected = nil }.buttonStyle(.ws) } } content: {
            if let f = m.facts[a.id] {
                Row("Size", value: Format.bytes(f.size), detail: f.parts.prefix(4).map { "\($0.name) \(Format.bytes($0.size))" }.joined(separator: ", "))
                Row("Runs on", value: Binary.describe(f.architectures))
                Row("Signature", detail: [f.signature.authority, f.signature.team.map { "Team \($0)" }].compactMap { $0 }.joined(separator: ", ")) { Tag(f.signature.state.rawValue, symbol: f.signature.state == .valid ? "checkmark.seal" : "exclamationmark.triangle") }
                Row("Last opened", value: f.lastUsed?.formatted(date: .abbreviated, time: .omitted) ?? "No record")
                Row("May ask for", detail: f.asksFor.isEmpty ? "Nothing declared" : f.asksFor.joined(separator: ", ")) { Text("Declared, not granted").font(.caption).foregroundStyle(theme.inkSoft) }
                if !f.loginHelpers.isEmpty { Row("Includes login helpers", detail: f.loginHelpers.joined(separator: ", ")) }
                let l = AppTools.leftovers(a, library: m.library, installed: m.index.apps); if !a.isApple { Row("Files outside the app", detail: l.prefix(4).map(\.lastPathComponent).joined(separator: ", ")) { Text("\(l.count)") } }
            } else { ProgressView().controlSize(.small) }
        }
    }
    @ViewBuilder private var leftovers: some View {
        Block("Left by removed apps", note: "Possible matches, not verdicts") { CommandButton("apps.orphans", title: "Look") } content: {
            if let o = m.orphans {
                if o.isEmpty { EmptyNote("Nothing found", "Every support file matches an installed app or its maker.") }
                ForEach(o.prefix(150)) { f in
                    Toggle(isOn: .init(get: { picked.contains(f.id) }, set: { if $0 { picked.insert(f.id) } else { picked.remove(f.id) } })) { Row(f.url.lastPathComponent, value: Format.bytes(f.size), detail: f.url.deletingLastPathComponent().lastPathComponent) }.toggleStyle(.checkbox)
                }
                if !picked.isEmpty { CommandButton("apps.trashOrphans", title: "Move \(picked.count) to Trash…", inputs: ["paths": picked.sorted().joined(separator: "\n")], style: .danger) { if $0.succeeded { picked = [] } } }
            } else { EmptyNote("Not checked yet", "Looks in your Library for files whose app is gone. Nothing is moved until you choose it.") }
        }
        Block("Not opened for 90 days", note: "From Spotlight’s record") {
            if unused.isEmpty { EmptyNote("Nothing to show", "Apps without a record are not listed, because no record is not the same as unused.") }
            ForEach(unused, id: \.app.id) { u in Row(u.app.name, value: u.last.formatted(date: .abbreviated, time: .omitted)) }
        }.task { await m.index.load(); let a = m.index.apps; unused = await Task.detached { AppTools.unused(a, days: 90) }.value }
    }
    @ViewBuilder private var background: some View {
        Block("Login items", note: "macOS keeps this list private from other apps") { CommandButton("apps.loginItems", title: "Open settings") } content: { Text("Turn login items on or off in System Settings. Apps that include a login helper say so in their details.").font(.callout).foregroundStyle(theme.inkSoft) }
        Block("Background services", note: items.isEmpty ? nil : "\(items.count) definitions") {
            if items.isEmpty { EmptyNote("None found", "Launch agents and daemons would be listed here.") }
            ForEach(items) { b in Row(b.label, detail: b.program) { HStack { if !b.programExists { Tag("Program missing", symbol: "exclamationmark.triangle") }; if b.keepsRunning { Tag("Keeps running") } else if b.runsAtLogin { Tag("At login") }; Tag(b.scope) } } }
        }.task { if !m.suite.isIsolated { items = await Task.detached { AppTools.backgroundItems(AppTools.backgroundFolders) }.value } }
    }
    @ViewBuilder private var history: some View {
        Block("Usage", note: "Time in front, last 30 days") { HStack { if !m.usage.isEmpty { CommandButton("apps.clearUsage", title: "Clear…") }; CommandButton("apps.trackUsage", title: m.tracksUsage ? "Turn off" : "Turn on") } } content: {
            let t = m.usageTotals(); if t.isEmpty { EmptyNote(m.tracksUsage ? "Collecting" : "Usage history is off", "It records only which app is in front and for how long. It stays on this Mac.") }
            ForEach(t.prefix(12), id: \.id) { u in Row(m.index.apps.first { $0.bundleID == u.id }?.name ?? u.id, value: Format.duration(u.seconds)) }
        }
        Block("Version changes", note: "Since Workstation first looked") {
            if m.versionLog.isEmpty { EmptyNote("No changes yet", "New, updated and removed apps appear here after the next refresh.") }
            ForEach(m.versionLog.prefix(30)) { c in Row(c.name, detail: c.date.formatted(date: .abbreviated, time: .omitted)) { Text(c.from == nil ? "Added \(c.to ?? "")" : c.to == nil ? "Removed" : "\(c.from!) → \(c.to!)") } }
        }
        if !installs.isEmpty { Block("Installer history", note: "Recorded by macOS") { ForEach(installs.prefix(30)) { i in Row(i.name, value: i.version, detail: "\(i.date.formatted(date: .abbreviated, time: .shortened)), \(i.source)") } } }
        else { Color.clear.frame(height: 0).task { if !m.suite.isIsolated { installs = await Task.detached { (try? AppTools.parseInstallHistory(Data(contentsOf: URL(filePath: "/Library/Receipts/InstallHistory.plist")))) ?? [] }.value } } }
    }
    @ViewBuilder private var packages: some View {
        Block("App updates", note: "Apps that publish a feed") { CommandButton("apps.checkUpdates", title: "Check…") } content: {
            if let u = m.updates { if u.isEmpty { EmptyNote("No updates found", "App Store apps update in the App Store.") }; ForEach(m.index.apps.filter { u[$0.id] != nil }) { a in Row(a.name, detail: "Update inside the app") { Text("\(a.version ?? "") → \(u[a.id]!)") } } }
            else { EmptyNote("Not checked", "Checking contacts each developer’s server, so it only happens when you ask.") }
        }
        Block("Homebrew") { if m.brew.path != nil { HStack { CommandButton("apps.installPackage", title: "Install…"); CommandButton("apps.outdatedPackages", title: "Check"); CommandButton("apps.updatePackages", title: "Update all…") } } } content: {
            if let why = m.brew.availability.reason { EmptyNote("Not available", why) }
            ForEach(m.packages ?? []) { p in Row(p.name) { Text("\(p.installed) → \(p.current)") } }
        }
    }
}
