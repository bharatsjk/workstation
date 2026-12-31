import AppKit
import SwiftUI
import WSCore

enum BuiltInModes {
    private static func set(_ control: String, _ value: String, _ label: String, optIn: Bool = false) -> ModeAction { ModeAction(control + "=" + value, label, .set(control: control, value: value), optIn: optIn) }
    private static func run(_ command: String, _ label: String, _ inputs: Inputs = [:]) -> ModeAction { ModeAction(command + inputs.values.sorted().joined(), label, .run(command: command, inputs: inputs), optIn: true) }
    static let all: [ModeDefinition] = [
        .init(id: "everyday", name: "Everyday", symbol: "house", summary: "Return to the saved baseline for apps, displays and power.", actions: []),
        .init(id: "gaming", name: "Gaming", symbol: "gamecontroller", summary: "Check the library, free memory and quiet the desktop. Everything goes back when the game closes.", actions: [
            set("power.wakeSession", "display", "Keep the display awake"), set("desktop.liveWallpaper", "off", "Pause live wallpaper"), set("monitor.interval", "5", "Sample less often"),
            run("gaming.checkLibraries", "Check game library paths"), run("ai.unloadIdle", "Unload an idle AI model"), set("lighting.preset", "gaming", "Keyboard lighting", optIn: true)], triggerApps: []),
        .init(id: "development", name: "Development", symbol: "hammer", summary: "Open a project, arrange its windows and stay awake for builds.", actions: [
            set("power.wakeSession", "system", "Keep the Mac awake for builds"), run("windows.restoreLayout", "Restore the saved window layout"), run("developer.openProject", "Open the most recent project"), run("terminal.restore", "Reopen terminal folders")]),
        .init(id: "intelligence", name: "Intelligence", symbol: "brain", summary: "Check models and memory, then start the model you choose.", actions: [
            set("power.wakeSession", "system", "Keep the Mac awake for inference"), set("desktop.liveWallpaper", "off", "Pause live wallpaper"), run("ai.status", "Check models and memory"), run("ai.loadPreferred", "Load your preferred model")]),
        .init(id: "creative", name: "Creative", symbol: "paintbrush", summary: "Neutral color and awake displays for visual work.", actions: [
            set("display.warmth", "0", "Neutral color temperature"), set("power.wakeSession", "display", "Keep the display awake"), set("desktop.appearance", "dark", "Dark appearance", optIn: true)]),
        .init(id: "focus", name: "Focus", symbol: "moon", summary: "Start a timer, clear the desktop and hide distracting apps.", actions: [
            set("focus.blocking", "on", "Hide the apps you listed"), set("desktop.icons", "hidden", "Cover desktop icons"), set("suite.notices", "quiet", "Hold Workstation notices"), run("productivity.focus", "Start a 25 minute timer", ["minutes": "25"])]),
        .init(id: "portable", name: "Portable", symbol: "battery.75percent", summary: "Reduce polling and background activity to save the battery.", actions: [
            set("monitor.interval", "10", "Sample less often"), set("desktop.liveWallpaper", "off", "Pause live wallpaper"), set("automation.triggers", "off", "Pause background automations"), set("power.wakeSession", "off", "Allow normal sleep")]),
        .init(id: "docked", name: "Docked", symbol: "display.2", summary: "Restore the workspace for the displays that are connected.", actions: [
            run("displays.restoreLayout", "Restore the display arrangement"), run("windows.restoreLayout", "Restore the saved window layout"), run("storage.refresh", "Check the external drive")]),
        .init(id: "presentation", name: "Presentation", symbol: "play.rectangle", summary: "Cover the desktop and hold notices before you share a screen.", actions: [
            set("desktop.icons", "hidden", "Cover desktop icons"), set("suite.notices", "quiet", "Hold Workstation notices"), set("power.wakeSession", "display", "Keep the display awake"), set("clipboard.capture", "off", "Pause clipboard history")]),
        .init(id: "cinema", name: "Cinema", symbol: "film", summary: "Dim the other screens and keep this one awake.", actions: [
            set("display.dim.secondary", "0.2", "Dim secondary displays"), set("display.warmth", "0", "Neutral color temperature"), set("power.wakeSession", "display", "Keep the display awake"), set("suite.notices", "quiet", "Hold Workstation notices")]),
        .init(id: "overnight", name: "Overnight", symbol: "moon.stars", summary: "Keep a task running with the displays asleep. Ends after eight hours.", actions: [
            set("power.wakeSession", "system", "Keep the Mac awake, displays may sleep"), set("desktop.liveWallpaper", "off", "Pause live wallpaper"), set("monitor.interval", "10", "Sample less often")], minutes: 480),
    ]
}

@MainActor @Observable
final class ModesModule: WorkstationModule {
    static let info = ModuleInfo("modes", "Modes", group: .home, symbol: "dial.medium", summary: "Preview, apply and restore groups of settings.", background: "Listens for app switches only if automatic modes are on")
    let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    var plan: ModePlan?
    var selected: Set<String> = []
    /// Mode that was already running when automatic switching began, so exits do not undo a manual choice.
    @ObservationIgnored private(set) var automatic: (session: String, bundle: String)?
    var automaticOn: Bool { get { suite.settings.get("modes.automatic", false) } set { suite.settings.set("modes.automatic", newValue); newValue ? watch() : scope.releaseAll() } }
    init(suite: Suite) { self.suite = suite; suite.modes.builtIn = BuiltInModes.all }
    func activate() { suite.modes.resumeTimers(); if automaticOn { watch() } }

    private func watch() {
        scope.releaseAll(); guard !suite.isIsolated else { return }
        let c = NSWorkspace.shared.notificationCenter
        func bundle(_ n: Notification) -> String? { (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier }
        scope.observe(NSWorkspace.didActivateApplicationNotification, center: c) { [weak self] n in if let b = bundle(n) { Task { await self?.appCameForward(b) } } }
        scope.observe(NSWorkspace.didTerminateApplicationNotification, center: c) { [weak self] n in if let b = bundle(n) { Task { await self?.appClosed(b) } } }
    }
    /// Applies only the reversible steps. One-way steps always wait for a person.
    func appCameForward(_ bundle: String) async {
        guard automatic == nil, suite.modes.active == nil, let m = suite.modes.all.first(where: { $0.triggerApps.contains(bundle) }) else { return }
        await suite.modes.activate(await suite.modes.plan(m))
        if let s = suite.modes.active { automatic = (s.id, bundle); suite.notices.post(.info, "\(m.name) mode is on", detail: "It started with the app and ends when the app closes.", command: "modes.restore") }
    }
    func appClosed(_ bundle: String) async { guard let a = automatic, a.bundle == bundle else { return }; automatic = nil; await suite.modes.restore(a.session) }

    func show(_ m: ModeDefinition) async { let p = await suite.modes.plan(m); plan = p; selected = p.defaultSelection }

    var controls: [SettingControl] { [SettingControl("suite.notices", "Workstation notices", choices: { [("normal", "Shown"), ("quiet", "Held")] }, read: { self.suite.settings.get("notices.quiet", false) ? "quiet" : "normal" }, write: { self.suite.settings.set("notices.quiet", $0 == "quiet") })] }
    var commands: [Command] { [
        Command("modes.show", "Choose a mode", subtitle: "Preview what each mode changes", symbol: "dial.medium", module: "modes", effect: .opensInterface) { _ in self.suite.openModule("modes"); return CommandResult("Opened Modes") },
        Command("modes.open", "Preview a mode", symbol: "dial.medium", module: "modes", inputs: [CommandInput("mode", "Mode", kind: .choice(BuiltInModes.all.map(\.name)))], effect: .opensInterface) { i in
            guard let m = self.suite.modes.all.first(where: { $0.name.lowercased() == i["mode"]!.lowercased() || $0.id == i["mode"]!.lowercased() }) else { throw Problem("There is no mode called \(i["mode"]!)") }
            await self.show(m); self.suite.openModule("modes"); return CommandResult("Showing \(m.name)")
        },
        Command("modes.restore", "Restore previous settings", subtitle: "Undo what the current mode changed", symbol: "arrow.uturn.backward", module: "modes", keywords: ["undo", "everyday"], effect: .changesSetting, recovery: "Apply the mode again",
                availability: { self.suite.modes.sessions.isEmpty && self.suite.modes.unfinished.isEmpty ? .unavailable("No mode has changed anything") : .available }) { _ in
            let r = await self.suite.modes.restoreAll(); self.automatic = nil
            let bad = r.filter { $0.outcome == .failed }
            guard bad.isEmpty else { throw Problem("Could not restore " + bad.map { "\($0.label): \($0.detail ?? "")" }.joined(separator: ", ")) }
            return CommandResult("Restored \(r.filter { $0.outcome == .done }.count) settings", detail: r.filter { $0.outcome == .keptManual }.map { "Kept your change to \($0.label)" }.joined(separator: "\n"))
        }] }
    func search(_ q: String) async -> [SearchHit] {
        suite.modes.all.compactMap { m in let s = Fuzzy.score(q, m.name); return s > 0.5 ? SearchHit(id: "mode." + m.id, title: "\(m.name) mode", subtitle: m.summary, symbol: m.symbol, group: "Modes", score: s, command: "modes.open", inputs: ["mode": m.id]) : nil }
    }
    func makeView() -> AnyView { AnyView(ModesPage(module: self)) }
}

struct ModesPage: View {
    @Environment(\.theme) private var theme
    @Bindable var module: ModesModule
    @State private var editing: ModeDefinition?
    @State private var asking = false
    private var engine: ModeEngine { module.suite.modes }
    var body: some View {
        Page("Modes", subtitle: engine.active.map { "\($0.name) is on" + ($0.ends.map { ", until \($0.formatted(date: .omitted, time: .shortened))" } ?? "") } ?? "No mode is on. Your settings are your own.") {
            CommandButton("modes.restore", title: "Restore", style: engine.sessions.isEmpty ? .secondary : .primary)
        } content: {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: Space.xl) { list.frame(width: 230); detail.frame(minWidth: 420) }
                VStack(alignment: .leading, spacing: Space.l) { Menu(module.plan?.mode.name ?? "Choose a mode") { ForEach(engine.all) { m in Button(m.name) { pick(m) } } }.fixedSize(); detail }
            }
            if !engine.lastReport.isEmpty { Block("Last change") { ForEach(engine.lastReport) { r in Row(r.label, detail: r.detail) { Tag(r.outcome.rawValue, symbol: r.outcome == .done ? "checkmark" : r.outcome == .failed ? "exclamationmark.triangle" : "minus") } } } }
        }
        .task { if module.plan == nil { await module.show(engine.active.flatMap { a in engine.mode(a.mode) } ?? engine.mode("gaming")!) } }
        .sheet(item: $editing) { m in ModeEditor(module: module, mode: m) { editing = nil } }
        .confirmationDialog("Another mode is already on", isPresented: $asking) {
            Button("Restore first, then switch") { apply(switching: true) }; Button("Add on top of it") { apply(switching: false) }; Button("Cancel", role: .cancel) {}
        } message: { Text("Choose which one takes priority. Both can be restored.") }
    }
    private func pick(_ m: ModeDefinition) { Task { await module.show(m) } }
    private var list: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(engine.all) { m in
                let on = module.plan?.mode.id == m.id
                Button { pick(m) } label: {
                    HStack { Image(systemName: m.symbol).frame(width: 22).foregroundStyle(theme.accent); Text(m.name); Spacer(); if engine.sessions.contains(where: { $0.mode == m.id }) { Text("On").font(.caption).foregroundStyle(theme.accent) } }
                        .padding(.horizontal, 10).padding(.vertical, 7).background(on ? theme.lifted : .clear, in: .rect(cornerRadius: 6)).contentShape(.rect)
                }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
            }
            Button("New custom mode") { editing = ModeDefinition(id: "custom." + UUID().uuidString.prefix(8), name: "Custom", symbol: "slider.horizontal.3", summary: "", actions: [], isBuiltIn: false) }.buttonStyle(.ws).padding(.top, Space.s)
            Toggle("Start modes with their apps", isOn: $module.automaticOn).toggleStyle(.checkbox).font(.callout).padding(.top, Space.s).help("Applies reversible steps only")
        }
    }
    @ViewBuilder private var detail: some View {
        if let p = module.plan {
            VStack(alignment: .leading, spacing: Space.m) {
                HStack(alignment: .firstTextBaseline) { Text(p.mode.name).font(Typeface.display(22)); Spacer(); Button("Edit") { editing = p.mode }.buttonStyle(.ws).disabled(p.mode.id == "everyday")
                    if p.mode.id == "everyday" { CommandButton("modes.restore", title: "Return to baseline", style: .primary) }
                    else { Button("Apply \(module.selected.count) \(module.selected.count == 1 ? "change" : "changes")") { if engine.active != nil { asking = true } else { apply(switching: false) } }.buttonStyle(.wsPrimary).disabled(module.selected.isEmpty || engine.isBusy) } }
                Text(p.mode.summary).foregroundStyle(theme.inkSoft).fixedSize(horizontal: false, vertical: true)
                Rectangle().fill(theme.line).frame(height: 1)
                if p.steps.isEmpty { baseline } else { ForEach(p.steps) { step($0) }
                    if p.mode.id == "presentation" { Label("Your menu bar, open windows and notifications from other apps stay visible. Turn on a system Focus to hide those.", systemImage: "eye").font(.callout).foregroundStyle(theme.inkSoft).fixedSize(horizontal: false, vertical: true) }
                    Text("Nothing changes until you apply. Restore returns every setting marked Can undo, unless you changed it yourself.").font(.caption).foregroundStyle(theme.inkSoft) }
            }
        }
    }
    @ViewBuilder private var baseline: some View {
        let open = engine.unfinished
        if open.isEmpty { EmptyNote("Already at your baseline", "No mode has changed a setting.") }
        ForEach(open) { e in let c = module.suite.controls.controls[e.control]; Row(e.label, detail: "Now \(c?.display(e.set) ?? e.set)  →  \(c?.display(e.before) ?? e.before ?? "unknown")") { Tag(e.status == .restoreFailed ? "Retry" : "Can undo", symbol: "arrow.uturn.backward") } }
    }
    private func step(_ s: PlannedStep) -> some View {
        Toggle(isOn: .init(get: { module.selected.contains(s.id) }, set: { if $0 { module.selected.insert(s.id) } else { module.selected.remove(s.id) } })) {
            HStack {
                VStack(alignment: .leading, spacing: 1) { Text(s.action.label); Text(caption(s)).font(.caption).foregroundStyle(theme.inkSoft).fixedSize(horizontal: false, vertical: true) }
                Spacer()
                switch s.state { case .willChange: Tag("Can undo", symbol: "arrow.uturn.backward"); case .alreadySet: Tag("Already set", symbol: "checkmark"); case .oneWay: Tag("One way", symbol: "arrow.right"); case .conflict: Tag("Conflict", symbol: "exclamationmark.triangle", strong: true); case .unavailable: Tag("Unavailable", symbol: "slash.circle") }
            }
        }.toggleStyle(.checkbox).disabled(!s.canRun).padding(.vertical, 4)
    }
    private func caption(_ s: PlannedStep) -> String {
        switch s.state { case .willChange, .conflict: let base = "\(s.current ?? "?")  →  \(s.target)"; if case .conflict(let m) = s.state { return base + ". \(m) already changed this." }; return base
        case .alreadySet: return s.target; case .oneWay: return "\(s.target). Runs once and is not undone by Restore."; case .unavailable(let w): return w }
    }
    private func apply(switching: Bool) {
        guard let p = module.plan else { return }; let picked = module.selected
        Task { if switching { await engine.switchTo(p.mode, accepting: picked) } else { await engine.activate(p, accepting: picked) }; await module.show(p.mode) }
    }
}

struct ModeEditor: View {
    @Environment(\.theme) private var theme
    let module: ModesModule; @State var mode: ModeDefinition; let done: () -> Void
    @State private var control = ""
    @State private var value = ""
    @State private var command = ""
    @State private var app = ""
    var body: some View {
        let suite = module.suite
        VStack(alignment: .leading, spacing: Space.m) {
            Text(mode.isBuiltIn ? "Edit \(mode.name)" : "Custom mode").font(Typeface.display(20))
            HStack { TextField("Name", text: $mode.name).textFieldStyle(.roundedBorder).disabled(mode.isBuiltIn); TextField("Minutes", value: $mode.minutes, format: .number, prompt: Text("No time limit")).textFieldStyle(.roundedBorder).frame(width: 130) }
            List { ForEach(mode.actions) { a in HStack { Text(a.label); Spacer(); Text(a.optIn ? "Off until ticked" : "On by default").font(.caption).foregroundStyle(theme.inkSoft); Button("Remove") { mode.actions.removeAll { $0.id == a.id } }.buttonStyle(.ws) } }.onMove { mode.actions.move(fromOffsets: $0, toOffset: $1) } }.frame(height: 190).scrollContentBackground(.hidden).background(theme.base, in: .rect(cornerRadius: 6))
            HStack {
                Picker("Setting", selection: $control) { Text("Setting").tag(""); ForEach(suite.controls.all) { Text($0.label).tag($0.id) } }.labelsHidden()
                if let c = suite.controls.controls[control] {
                    let choices = c.choices()
                    if choices.isEmpty { TextField("Value", text: $value).textFieldStyle(.roundedBorder).frame(width: 110) } else { Picker("Value", selection: $value) { Text("Value").tag(""); ForEach(choices, id: \.value) { Text($0.label).tag($0.value) } }.labelsHidden() }
                    Button("Add") { mode.actions.append(ModeAction(control + "=" + value, "\(c.label): \(c.display(value) ?? value)", .set(control: control, value: value))); value = "" }.buttonStyle(.ws).disabled(value.isEmpty || mode.actions.contains { $0.id == control + "=" + value })
                }
            }
            HStack { Picker("Command", selection: $command) { Text("Command to run once").tag(""); ForEach(suite.commands.all.filter { $0.inputs.allSatisfy(\.optional) }) { Text($0.title).tag($0.id) } }.labelsHidden()
                Button("Add") { if let c = suite.commands.commands[command] { mode.actions.append(ModeAction(command, c.title, .run(command: command, inputs: [:]), optIn: true)) } }.buttonStyle(.ws).disabled(command.isEmpty || mode.actions.contains { $0.id == command }) }
            HStack { TextField("Start with app (bundle identifier)", text: $app).textFieldStyle(.roundedBorder); Button("Add") { mode.triggerApps.append(app); app = "" }.buttonStyle(.ws).disabled(app.isEmpty) }
            if !mode.triggerApps.isEmpty { HStack { Text(mode.triggerApps.joined(separator: ", ")).font(.caption).foregroundStyle(theme.inkSoft).lineLimit(2); Button("Clear") { mode.triggerApps = [] }.buttonStyle(.ws) } }
            HStack {
                if mode.isBuiltIn { Button("Reset") { module.suite.modes.overrides[mode.id] = nil; finish(BuiltInModes.all.first { $0.id == mode.id }!) }.buttonStyle(.ws) } else if module.suite.modes.custom.contains(where: { $0.id == mode.id }) { Button("Delete") { module.suite.modes.custom.removeAll { $0.id == mode.id }; module.plan = nil; done() }.buttonStyle(.wsDanger) }
                Spacer(); Button("Cancel", action: done).buttonStyle(.ws).keyboardShortcut(.cancelAction)
                Button("Save") { if mode.isBuiltIn { suite.modes.overrides[mode.id] = mode } else { suite.modes.custom.removeAll { $0.id == mode.id }; suite.modes.custom.append(mode) }; finish(mode) }.buttonStyle(.wsPrimary).keyboardShortcut(.defaultAction).disabled(mode.name.isEmpty)
            }
        }.padding(22).frame(width: 560).background(theme.raised).foregroundStyle(theme.ink)
    }
    private func finish(_ m: ModeDefinition) { Task { await module.show(m) }; done() }
}
