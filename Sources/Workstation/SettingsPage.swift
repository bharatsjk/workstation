import AppKit
import ServiceManagement
import SwiftUI
import WSCore

/// A signed-off list of releases. There is no public feed, so this reads one you choose.
struct ReleaseFeed: Codable, Equatable {
    struct Item: Codable, Equatable, Identifiable { var id: String { version }; var version: String, channel: String, date: String, notes: String, url: String, sha256: String }
    var releases: [Item]
    static func newer(_ a: String, than b: String) -> Bool {
        func parts(_ s: String) -> ([Int], String) { let h = s.split(separator: "-", maxSplits: 1); return ((h.first ?? "").split(separator: ".").map { Int($0) ?? 0 }, h.count > 1 ? String(h[1]) : "") }
        let (x, xp) = parts(a), (y, yp) = parts(b)
        for i in 0..<max(x.count, y.count) { let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0; if l != r { return l > r } }
        if xp.isEmpty || yp.isEmpty { return xp.isEmpty && !yp.isEmpty }
        return xp.compare(yp, options: .numeric) == .orderedDescending
    }
    func update(for version: String, channel: String) -> Item? { releases.filter { ($0.channel == "stable" || channel == "beta") && $0.sha256.count == 64 && Self.newer($0.version, than: version) }.max { Self.newer($1.version, than: $0.version) } }
}

struct SettingsPage: View {
    @Environment(Suite.self) private var suite; @Environment(\.theme) private var theme; @Environment(\.colorScheme) private var scheme
    @State var tab = "General"
    @State private var note: String?
    @State private var login = false
    var body: some View {
        Page("Settings") { } content: {
            Picker("Section", selection: $tab) { ForEach(["General", "Appearance", "Tools", "Shortcuts", "About"], id: \.self) { Text($0) } }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 480, alignment: .leading)
            if let note { Label(note, systemImage: "info.circle").foregroundStyle(theme.accent).fixedSize(horizontal: false, vertical: true) }
            switch tab { case "Appearance": appearance; case "Tools": tools; case "Shortcuts": ShortcutsEditor(note: $note); case "About": about; default: general }
        }
    }
    private func toggle(_ title: String, _ detail: String, _ key: String, _ d: Bool = false) -> some View {
        Row(title, detail: detail) { Toggle(title, isOn: .init(get: { suite.settings.get(key, d) }, set: { suite.settings.set(key, $0) })).toggleStyle(.switch).labelsHidden() }
    }
    @ViewBuilder private var general: some View {
        Block("Behavior") {
            Row("Open at login", detail: "Off unless you turn it on") { Toggle("Open at login", isOn: $login).toggleStyle(.switch).labelsHidden().disabled(suite.isIsolated || Bundle.main.bundleIdentifier == nil) }
                .onAppear { if !suite.isIsolated { login = SMAppService.mainApp.status == .enabled } }
                .onChange(of: login) { _, on in guard !suite.isIsolated, on != (SMAppService.mainApp.status == .enabled) else { return }; do { on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() } catch { note = error.localizedDescription; login = !on } }
            toggle("Menu bar only", "Keep Workstation out of the Dock, even while its window is open", "app.menuOnly")
            toggle("Show readings in the menu bar", "Adds processor use and keeps sampling while on", "menu.stats")
            toggle("Keep sampling in the background", "For history, alerts and reports. Uses a little power.", "monitor.continuous")
            toggle("Hold notices", "They still collect in the bell menu", "notices.quiet")
        }
        Block("Settings file", note: "Leaves out notes, clipboard history and secrets") {
            Button("Export…") { export() }.buttonStyle(.ws); Button("Import…") { importFile() }.buttonStyle(.ws)
        } content: { Text("For notes and tasks as well, use the encrypted backup on the Privacy page.").foregroundStyle(theme.inkSoft) }
    }
    @ViewBuilder private var appearance: some View {
        let t = suite.themes
        Block("Theme") { Button("Reset") { t.reset() }.buttonStyle(.ws) } content: {
            Picker("Theme", selection: .init(get: { t.name }, set: { t.imported = nil; t.name = $0 })) { ForEach(ThemeName.allCases) { Text($0.title).tag($0) } }.pickerStyle(.radioGroup).labelsHidden()
            if t.imported != nil { Row("Imported theme", detail: "Choose a theme above to leave it") }
            HStack { Button("Import theme…") { pick { try t.importTheme(Data(contentsOf: $0)) } }.buttonStyle(.ws); Button("Export theme…") { save("Workstation theme.json") { try t.exportTheme(systemIsDark: scheme == .dark) } }.buttonStyle(.ws) }
        }
        Block("Detail") {
            Row("Accent color") { HStack { ColorPicker("Accent color", selection: .init(get: { theme.accent }, set: { c in if let n = NSColor(c).usingColorSpace(.sRGB) { t.accent = UInt32(n.redComponent * 255) << 16 | UInt32(n.greenComponent * 255) << 8 | UInt32(n.blueComponent * 255) } }), supportsOpacity: false).labelsHidden(); Button("Use theme accent") { t.accent = nil }.buttonStyle(.ws).disabled(t.accent == nil) } }
            Row("Monochrome", detail: "Uses only the text color for emphasis") { Toggle("Monochrome", isOn: .init(get: { t.monochrome }, set: { t.monochrome = $0 })).toggleStyle(.switch).labelsHidden() }
            Row("Liquid Glass", detail: "On the palette and overlays. Reduce Transparency always turns it off.") { Toggle("Liquid Glass", isOn: .init(get: { t.glass }, set: { t.glass = $0 })).toggleStyle(.switch).labelsHidden() }
            Row("Compact", detail: "Smaller text and controls") { Toggle("Compact", isOn: .init(get: { t.compact }, set: { t.compact = $0 })).toggleStyle(.switch).labelsHidden() }
        }
    }
    private var tools: some View {
        ForEach(ModuleGroup.allCases.filter { $0 != .home }, id: \.self) { g in Block(g.rawValue) { ForEach(suite.host.infos.filter { $0.group == g }) { i in
            Row(i.name, detail: "\(i.summary)\nIn the background: \(i.background)", symbol: i.symbol) { Toggle(i.name, isOn: .init(get: { suite.host.isOn(i.id) }, set: { suite.host.setOn(i.id, $0) })).toggleStyle(.switch).labelsHidden() } } } }
    }
    @ViewBuilder private var about: some View {
        Block("Workstation \(appVersion)") { CommandButton("app.diagnostics", title: "Copy diagnostics") } content: {
            Row("Tools on", value: "\(suite.host.active.count) of \(suite.host.infos.count)"); Row("Commands", value: "\(suite.commands.commands.count)")
            Row("Running tasks", value: "\(suite.commands.running.count)"); Row("Background resources held", value: "\(suite.host.active.values.reduce(0) { $0 + $1.scope.activeCount })")
            Row("Memory", value: Diagnostics.footprint().map { Format.memory($0) }, detail: "Physical footprint of this app"); Row("Data", detail: suite.isIsolated ? "Isolated session, removed afterward" : ActivityLog.redact(suite.dataDirectory.path))
        }
        Block("Updates", note: "Workstation never checks on its own") {
            Picker("Channel", selection: .init(get: { suite.settings.get("updates.channel", "stable") }, set: { suite.settings.set("updates.channel", $0) })) { Text("Stable").tag("stable"); Text("Beta").tag("beta") }.fixedSize()
            Button("Check a release file…") { pick { u in let f = try JSONDecoder().decode(ReleaseFeed.self, from: Data(contentsOf: u)); let n = f.update(for: appVersion, channel: suite.settings.get("updates.channel", "stable")); note = n.map { "Version \($0.version) is available: \($0.notes)" } ?? "You have the newest version in that file." } }.buttonStyle(.ws)
        } content: { Text("There is no public release server yet. You can check a release file by hand.").foregroundStyle(theme.inkSoft) }
        Block("Version history") { MarkdownText(Diagnostics.changelog().replacing("# Version history\n\n", with: "")) }
        Block("Credits") { Text("Bodoni Moda, copyright 2020 The Bodoni Moda Project Authors, SIL Open Font License 1.1.").foregroundStyle(theme.inkSoft) }
    }
    private func pick(_ f: (URL) throws -> Void) { let p = NSOpenPanel(); p.allowedContentTypes = [.json]; guard p.runModal() == .OK, let u = p.url else { return }; do { note = nil; try f(u) } catch { note = "Could not read that file. \(error.localizedDescription)" } }
    private func save(_ name: String, _ f: () throws -> Data) { let p = NSSavePanel(); p.nameFieldStringValue = name; guard p.runModal() == .OK, let u = p.url else { return }; do { try f().write(to: u); note = "Saved \(u.lastPathComponent)" } catch { note = error.localizedDescription } }
    private func export() { save("Workstation settings.json") { let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; return try e.encode(suite.settings.exportAll()) } }
    private func importFile() { pick { u in
        let v = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: u)), r = SettingsStore.review(v); guard !r.taken.isEmpty else { throw Problem("It holds no settings that can be shared.") }
        let a = NSAlert(); a.messageText = "Replace \(r.taken.count) settings?"
        a.informativeText = "Changes: \(r.taken.prefix(14).joined(separator: ", "))\(r.taken.count > 14 ? " and more" : "")." + (r.left.isEmpty ? "" : "\n\nLeft as they are on this Mac: \(r.left.count) settings, such as approvals, tool switches and capture.") + (v["automation.workflows"] == nil ? "" : "\n\nWorkflows are added turned off. Review each one before you enable it.")
        a.addButton(withTitle: "Replace"); a.addButton(withTitle: "Cancel"); guard a.runModal() == .alertFirstButtonReturn else { return }
        try suite.settings.importShared(v); note = "Settings imported. Restart Workstation to reload every tool."
    } }
}

struct ShortcutsEditor: View {
    @Environment(Suite.self) private var suite; @Environment(\.theme) private var theme
    @Binding var note: String?
    @State private var recording: String?
    @State private var filter = ""
    @State private var monitor: Any?
    @State private var revision = 0
    var body: some View {
        Block("Global shortcuts", note: "Work in every app. No permission needed.") { TextField("Filter", text: $filter).textFieldStyle(.roundedBorder).frame(width: 180) } content: {
            let bound = suite.hotKeys.bindings, _ = revision
            let list = suite.commands.all.filter { $0.inputs.allSatisfy(\.optional) && (filter.isEmpty ? bound[$0.id] != nil || suite.commands.favorites.contains($0.id) || $0.id == "app.palette" : Fuzzy.score(filter, $0.title) > 0.5) }
            ForEach(list) { c in Row(c.title, detail: c.subtitle.isEmpty ? nil : c.subtitle) { HStack {
                Button(recording == c.id ? "Press keys" : bound[c.id]?.display ?? "Record") { recording == c.id ? stop() : start(c.id) }.buttonStyle(.ws).accessibilityLabel("Shortcut for \(c.title), \(bound[c.id]?.display ?? "none")")
                Button("Clear") { try? suite.hotKeys.bind(c.id, to: nil); revision += 1 }.buttonStyle(.ws).disabled(bound[c.id] == nil) } } }
            if filter.isEmpty { Text("Type in the filter to add a shortcut for any other command.").font(.caption).foregroundStyle(theme.inkSoft) }
        }.onDisappear { stop() }
    }
    private func start(_ id: String) {
        stop(); recording = id; note = nil
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == 53 { stop(); return nil }
            guard let k = KeyCombo(event: e) else { note = "Include Command, Option or Control"; return nil }
            do { try suite.hotKeys.bind(id, to: k); note = nil } catch { note = error.localizedDescription }
            stop(); return nil
        }
    }
    private func stop() { recording = nil; if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil; revision += 1 }
}

enum Diagnostics {
    static func footprint(_ pid: pid_t = getpid()) -> UInt64? {
        var r = rusage_info_v4()
        return withUnsafeMutablePointer(to: &r) { p in p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) } } == 0 ? r.ri_phys_footprint : nil
    }
    static func resources() -> URL? {
        if Bundle.main.bundleIdentifier != nil { return Bundle.main.resourceURL }
        let u = URL(filePath: FileManager.default.currentDirectoryPath).appending(path: "Resources"); return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }
    static func changelog() -> String { resources().flatMap { try? String(contentsOf: $0.appending(path: Bundle.main.bundleIdentifier == nil ? "../CHANGELOG.md" : "CHANGELOG.md"), encoding: .utf8) } ?? "The version history file is missing from this build." }
    @MainActor static func report(_ s: Suite) -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersionString
        return ActivityLog.redact((["Workstation \(appVersion)", "macOS \(v)", "Tools on: \(s.host.active.keys.sorted().joined(separator: ", "))", "Commands: \(s.commands.commands.count), running \(s.commands.running.count)",
            "Resources held: " + s.host.active.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value.scope.activeCount)" }.joined(separator: ", "), "Memory: \(footprint().map { Format.memory($0) } ?? "unavailable")", "Open mode entries: \(s.modes.unfinished.count)",
            "Permissions: " + PermissionKind.allCases.map { "\($0.rawValue) \(s.permissions.isGranted($0) ? "yes" : "no")" }.joined(separator: ", "), "", "Recent problems:"] + s.log.entries(limit: 200).filter { $0.kind == .error || $0.kind == .security }.prefix(20).map(\.text)).joined(separator: "\n"))
    }
}
