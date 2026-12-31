import SwiftUI
import WSCore

struct AutomationPage: View {
    enum Tab: String, CaseIterable { case workflows = "Workflows", history = "History", shortcuts = "Apple Shortcuts" }
    @Environment(\.theme) private var theme
    @Environment(Suite.self) private var suite
    let module: AutomationModule
    @State var tab = Tab.workflows
    @State var editing: Workflow?
    @State private var reviewing: Workflow?
    var body: some View {
        if let editing { WorkflowEditor(module: module, draft: editing) { self.editing = nil } }
        else {
            Page("Automation", subtitle: "Chain any commands. Nothing runs by itself until you allow it.") {
                if !module.runner.active.isEmpty { CommandButton("automation.stopAll", title: "Stop all", style: .danger) }
                Menu("New workflow") {
                    Button("Empty") { editing = Workflow(name: "New workflow") }
                    Divider(); ForEach(Workflow.templates) { t in Button(t.name) { var w = t; w.id = UUID().uuidString; w.steps = w.steps.renewed; editing = w } }
                }.menuStyle(.button).buttonStyle(.wsPrimary).fixedSize()
            } content: {
                Sections(selection: $tab)
                switch tab { case .workflows: list; case .history: history; case .shortcuts: AppleShortcuts(module: module) }
            }
            .sheet(item: $reviewing) { w in ReviewSheet(module: module, workflow: w) { reviewing = nil } }
        }
    }
    @ViewBuilder private var list: some View {
        Row("Background triggers", detail: module.triggersOn ? "Enabled workflows can start on their own." : "Off. Workflows run only when you start them.", symbol: "bolt") {
            Toggle("Background triggers", isOn: .init(get: { module.triggersOn }, set: { module.setTriggers($0) })).labelsHidden().toggleStyle(.switch)
        }
        Block("Workflows", trailing: { CommandButton("automation.import", title: "Import…") }) {
            if module.workflows.isEmpty { EmptyNote("No workflows yet", "Start from a template or an empty workflow. Each one asks for approval of exactly the commands it uses.") }
            ForEach(module.workflows) { w in
                let waiting = !module.unapproved(w).isEmpty, running = module.runner.active[w.id] != nil
                Row(w.name, detail: w.trigger.label + " · \(w.steps.flattened.count) \(w.steps.flattened.count == 1 ? "step" : "steps")") {
                    HStack(spacing: Space.s) {
                        if running { Tag("Running", symbol: "play.fill", strong: true) }
                        if waiting { Button("Review") { reviewing = w }.buttonStyle(.ws) }
                        else {
                            if w.trigger.isBackground { Toggle("Enabled", isOn: .init(get: { w.isEnabled }, set: { try? module.setEnabled(w.id, $0) })).toggleStyle(.checkbox) }
                            Button(running ? "Stop" : "Run") { running ? module.runner.active[w.id]?.cancel() : module.start(w, reason: "Run by you") }.buttonStyle(.ws)
                        }
                        Menu { Button("Edit") { editing = w }; Button("Review approvals") { reviewing = w }; Button("Export…") { export(w) }; Divider(); Button("Delete", role: .destructive) { module.delete(w.id) } }
                            label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("More for \(w.name)").help("More")
                    }
                }
            }
        }
    }
    private func export(_ w: Workflow) { if let f = pickFolder("Export") { Task { let o = await suite.commands.run("automation.export", inputs: ["workflow": w.id, "folder": f.path]); suite.notices.post(o.succeeded ? .success : .error, o.message) } } }
    @ViewBuilder private var history: some View {
        Block("Recent runs", note: "The last \(WorkflowRunner.historyLimit)", trailing: { if !module.runner.history.isEmpty { Button("Clear") { module.runner.history = [] }.buttonStyle(.ws) } }) {
            if module.runner.history.isEmpty { EmptyNote("Nothing has run", "Each run keeps its steps and any error here. Command results and script output are not stored.") }
            ForEach(module.runner.history) { r in
                DisclosureGroup {
                    ForEach(r.lines) { l in Row(l.step, detail: l.note, symbol: l.ok ? "checkmark" : "xmark") }
                } label: { Row(r.name, detail: r.reason + " · " + r.started.formatted(date: .abbreviated, time: .standard)) { Tag(r.outcome.rawValue, symbol: r.outcome == .finished ? "checkmark" : "exclamationmark") } }
            }
        }
    }
}

private struct AppleShortcuts: View {
    let module: AutomationModule
    @State private var names: [String]? = nil
    @State private var error: String? = nil
    var body: some View {
        Block("Apple Shortcuts", note: "Listed only when you ask", trailing: { Button(names == nil ? "Load list" : "Refresh") { load() }.buttonStyle(.ws).disabled(module.suite.isIsolated) }) {
            if let error { EmptyNote("Shortcuts did not answer", error) }
            else if let names { if names.isEmpty { EmptyNote("No shortcuts", "Create one in the Shortcuts app.") }; ForEach(names, id: \.self) { n in Row(n) { CommandButton("automation.shortcuts.run", title: "Run", inputs: ["name": n]) } } }
            else { EmptyNote("Use your existing shortcuts", "Run them here, or as a step in any workflow through “Run Apple shortcut”.") }
        }
    }
    private func load() { Task { do { names = try await module.shortcuts.list(); error = nil } catch { self.error = error.localizedDescription } } }
}

struct ReviewSheet: View {
    @Environment(\.theme) private var theme
    let module: AutomationModule, workflow: Workflow, done: () -> Void
    @State private var chosen: Set<AutomationModule.Need.Kind> = []
    var body: some View {
        let needs = module.needs(workflow)
        VStack(alignment: .leading, spacing: Space.m) {
            Text("What \(workflow.name) may do").font(.title3.weight(.semibold))
            Text("Tick what you allow. Changing a script or a step that needs confirmation asks again.").font(.callout).foregroundStyle(theme.inkSoft)
            ScrollView { VStack(alignment: .leading) {
                if needs.isEmpty { Text("It uses no commands or scripts.") }
                ForEach(needs) { n in
                    Toggle(isOn: .init(get: { chosen.contains(n.kind) }, set: { if $0 { chosen.insert(n.kind) } else { chosen.remove(n.kind) } })) {
                        VStack(alignment: .leading) { Text(n.title); Text(n.detail).font(n.detail.contains("\n") || n.title.contains("script") ? .caption.monospaced() : .caption).foregroundStyle(theme.inkSoft).lineLimit(8).textSelection(.enabled) }
                    }.toggleStyle(.checkbox).padding(.vertical, 4)
                }
            }.frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 340)
            HStack { Spacer(); Button("Cancel", action: done).buttonStyle(.ws).keyboardShortcut(.cancelAction)
                Button("Save approvals") { module.approve(workflow, chosen); done() }.buttonStyle(.wsPrimary).keyboardShortcut(.defaultAction) }
        }.padding(22).frame(width: 500).background(theme.raised).foregroundStyle(theme.ink)
        .onAppear { chosen = Set(needs.map(\.kind)).subtracting(module.unapproved(workflow).map(\.kind)) }
    }
}

struct WorkflowEditor: View {
    @Environment(\.theme) private var theme
    let module: AutomationModule
    @State var draft: Workflow
    let done: () -> Void
    @State private var error: String?
    var body: some View {
        Page(draft.name.isEmpty ? "Workflow" : draft.name, subtitle: "Steps run from top to bottom. Use {{name}} to insert a variable.") {
            Button("Cancel", action: done).buttonStyle(.ws).keyboardShortcut(.cancelAction)
            Button("Save") { module.save(draft); done() }.buttonStyle(.wsPrimary).disabled(draft.name.trimmingCharacters(in: .whitespaces).isEmpty)
        } content: {
            Row("Name") { Field("Name", text: $draft.name).frame(width: 300) }
            Block("Starts") { TriggerEditor(trigger: $draft.trigger)
                if draft.trigger == .shortcut { Row("Shortcut", detail: error) { ShortcutRecorder(combo: module.suite.hotKeys.bindings["automation.run." + draft.id]) { c in
                    module.save(draft); do { try module.suite.hotKeys.bind("automation.run." + draft.id, to: c); error = nil } catch { self.error = error.localizedDescription }
                } } } }
            Block("Steps", trailing: { AddStep { draft.steps.add($0) } }) {
                if draft.steps.isEmpty { EmptyNote("No steps yet", "Add a command, a wait, a condition, a loop, a variable or a script.") }
                StepList(module: module, root: $draft.steps, steps: draft.steps, depth: 0)
            }
        }
    }
}

private struct AddStep: View {
    var title = "Add step"; let add: (Step) -> Void
    var body: some View {
        Menu(title) {
            Button("Command") { add(Step(.command(id: "", inputs: [:]))) }; Button("Wait") { add(Step(.delay(seconds: 5))) }
            Button("Condition") { add(Step(.condition(.onCharger, then: [], otherwise: []))) }; Button("Repeat") { add(Step(.loop(times: 2, steps: []))) }
            Button("Set variable") { add(Step(.setVariable(name: "name", value: ""))) }; Button("Script") { add(Step(.script(Script()))) }
        }.menuStyle(.button).buttonStyle(.ws).fixedSize()
    }
}

private struct StepList: View {
    let module: AutomationModule; @Binding var root: [Step]; let steps: [Step], depth: Int
    var body: some View {
        ForEach(steps) { s in
            StepRow(module: module, root: $root, step: s, depth: depth)
                .draggable(s.id).dropDestination(for: String.self) { ids, _ in ids.first.map { root.place($0, before: s.id) }; return !ids.isEmpty }
            switch s.kind {
            case .condition(_, let a, let b):
                branch("Then", a, s.id, .then); branch("Otherwise", b, s.id, .otherwise)
            case .loop(_, let a): branch("Each time", a, s.id, .then)
            default: EmptyView()
            }
        }
    }
    @ViewBuilder private func branch(_ title: String, _ list: [Step], _ parent: String, _ b: [Step].Branch) -> some View {
        HStack { Text(title).font(.caption); AddStep(title: "Add") { root.add($0, into: parent, branch: b) }.controlSize(.small); Spacer() }.padding(.leading, CGFloat(depth + 1) * 26)
        AnyView(StepList(module: module, root: $root, steps: list, depth: depth + 1))
    }
}

private struct StepRow: View {
    @Environment(\.theme) private var theme
    let module: AutomationModule; @Binding var root: [Step]; let step: Step, depth: Int
    private func set(_ k: Step.Kind) { var s = step; s.kind = k; root.update(s) }
    var body: some View {
        HStack(alignment: .top, spacing: Space.m) {
            Image(systemName: step.symbol).frame(width: 20).foregroundStyle(theme.accent).padding(.top, 5).accessibilityHidden(true)
            editor.frame(maxWidth: .infinity, alignment: .leading)
            Menu {
                Button("Move up") { root.move(step.id, by: -1) }; Button("Move down") { root.move(step.id, by: 1) }
                Picker("If it fails", selection: .init(get: { step.onError }, set: { var s = step; s.onError = $0; root.update(s) })) { ForEach(Step.ErrorPolicy.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                Divider(); Button("Delete", role: .destructive) { root.delete(step.id) }
            } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().padding(.top, 5).help("Step options").accessibilityLabel("Options for \(step.label)")
        }.padding(.vertical, 6).padding(.leading, CGFloat(depth) * 26).overlay(alignment: .bottom) { Rectangle().fill(theme.line).frame(height: 1) }
    }
    @ViewBuilder private var editor: some View {
        switch step.kind {
        case .command(let id, let inputs):
            VStack(alignment: .leading, spacing: 6) {
                Picker("Command", selection: .init(get: { id }, set: { set(.command(id: $0, inputs: [:])) })) {
                    Text("Choose a command").tag("")
                    if !id.isEmpty, module.suite.commands.commands[id] == nil { Text("\(id) (not available)").tag(id) }
                    ForEach(module.suite.commands.all.filter { $0.module != "automation.workflows" }) { Text($0.title).tag($0.id) }
                }.labelsHidden().frame(maxWidth: 340, alignment: .leading)
                if let c = module.suite.commands.commands[id], !c.inputs.isEmpty { InputFields(fields: c.inputs, values: .init(get: { inputs }, set: { set(.command(id: id, inputs: $0)) })).frame(maxWidth: 440) }
            }
        case .delay(let n): HStack { Text("Wait"); number(n) { set(.delay(seconds: $0)) }; Text("seconds") }
        case .loop(let n, let s): HStack { Text("Repeat"); number(Double(n)) { set(.loop(times: Int($0), steps: s)) }; Text("times") }
        case .setVariable(let n, let v): HStack { Text("Set"); Field("Variable", text: .init(get: { n }, set: { set(.setVariable(name: $0, value: v)) })).frame(width: 130); Text("to"); Field("Value", text: .init(get: { v }, set: { set(.setVariable(name: n, value: $0)) })) }
        case .script(let s):
            VStack(alignment: .leading) {
                Picker("Language", selection: .init(get: { s.language }, set: { var x = s; x.language = $0; set(.script(x)) })) { ForEach(Script.Language.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.labelsHidden().fixedSize()
                CodeBox("Script", text: .init(get: { s.source }, set: { var x = s; x.source = $0; set(.script(x)) }), height: 90)
                Text("Variables arrive as WS_NAME in the environment. Output becomes {{output}}.").font(.caption).foregroundStyle(theme.inkSoft)
            }
        case .condition(let c, let a, let b): ConditionEditor(condition: c) { set(.condition($0, then: a, otherwise: b)) }
        }
    }
    private func number(_ v: Double, _ set: @escaping (Double) -> Void) -> some View {
        TextField("Number", value: .init(get: { v }, set: set), format: .number).textFieldStyle(.roundedBorder).frame(width: 70).multilineTextAlignment(.trailing)
    }
}

private struct ConditionEditor: View {
    let condition: Condition, set: (Condition) -> Void
    private static let kinds: [(String, Condition)] = [("On charger", .onCharger), ("Battery below", .batteryBelow(30)), ("Online", .online), ("App is running", .appRunning(bundleID: "")), ("File exists", .fileExists(path: "")),
        ("Time is between", .between(fromMinute: 540, toMinute: 1020)), ("Variable equals", .variable(name: "result", equals: "")), ("Variable contains", .variableContains(name: "output", text: "")), ("Last step worked", .lastStepWorked)]
    private var kind: Int { switch condition { case .onCharger: 0; case .batteryBelow: 1; case .online: 2; case .appRunning: 3; case .fileExists: 4; case .between: 5; case .variable: 6; case .variableContains: 7; case .lastStepWorked: 8 } }
    var body: some View {
        HStack {
            Text("If"); Picker("Condition", selection: .init(get: { kind }, set: { set(Self.kinds[$0].1) })) { ForEach(Self.kinds.indices, id: \.self) { Text(Self.kinds[$0].0).tag($0) } }.labelsHidden().fixedSize()
            switch condition {
            case .batteryBelow(let p): Stepper("\(p)%", value: .init(get: { p }, set: { set(.batteryBelow($0)) }), in: 5...95, step: 5)
            case .appRunning(let b): Field("Bundle identifier", text: .init(get: { b }, set: { set(.appRunning(bundleID: $0)) }), prompt: "com.example.app")
            case .fileExists(let p): Field("Path", text: .init(get: { p }, set: { set(.fileExists(path: $0)) }))
            case .between(let a, let b): ClockField(minute: a) { set(.between(fromMinute: $0, toMinute: b)) }; Text("and"); ClockField(minute: b) { set(.between(fromMinute: a, toMinute: $0)) }
            case .variable(let n, let v): Field("Variable", text: .init(get: { n }, set: { set(.variable(name: $0, equals: v)) })); Field("Value", text: .init(get: { v }, set: { set(.variable(name: n, equals: $0)) }))
            case .variableContains(let n, let t): Field("Variable", text: .init(get: { n }, set: { set(.variableContains(name: $0, text: t)) })); Field("Text", text: .init(get: { t }, set: { set(.variableContains(name: n, text: $0)) }))
            default: EmptyView()
            }
        }
    }
}

private struct ClockField: View {
    let minute: Int, set: (Int) -> Void
    var body: some View {
        DatePicker("Time", selection: .init(get: { Calendar.current.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: .now) ?? .now }, set: { let d = Calendar.current.dateComponents([.hour, .minute], from: $0); set(d.hour! * 60 + d.minute!) }), displayedComponents: .hourAndMinute).labelsHidden().fixedSize()
    }
}

private struct TriggerEditor: View {
    @Environment(\.theme) private var theme
    @Binding var trigger: Trigger
    private static let kinds: [(String, Trigger)] = [("Only when I run it", .manual), ("Global shortcut", .shortcut), ("App opens", .appLaunch(bundleID: "")), ("App quits", .appQuit(bundleID: "")), ("Time of day", .daily(minute: 540, weekdays: [])), ("Interval", .every(minutes: 60)),
        ("Battery level", .batteryBelow(percent: 20)), ("Charger", .charger(connected: true)), ("USB device", .device(name: "", connected: true)), ("Display", .display(connected: true)), ("Folder", .folder(path: "")), ("Network", .network(online: true)), ("Wi-Fi", .wifi(name: ""))]
    private var kind: Int { switch trigger { case .manual: 0; case .shortcut: 1; case .appLaunch: 2; case .appQuit: 3; case .daily: 4; case .every: 5; case .batteryBelow: 6; case .charger: 7; case .device: 8; case .display: 9; case .folder: 10; case .network: 11; case .wifi: 12 } }
    var body: some View {
        HStack {
            Picker("Trigger", selection: .init(get: { kind }, set: { trigger = Self.kinds[$0].1 })) { ForEach(Self.kinds.indices, id: \.self) { Text(Self.kinds[$0].0).tag($0) } }.labelsHidden().fixedSize()
            detail; Spacer(minLength: 0)
        }
        if case .wifi = trigger { Text("macOS shares network names only with Location permission. Without it, leave the name empty.").font(.caption).foregroundStyle(theme.inkSoft) }
    }
    private func onOff(_ v: Bool, _ yes: String, _ no: String, _ set: @escaping (Bool) -> Void) -> some View { Picker("Direction", selection: .init(get: { v }, set: set)) { Text(yes).tag(true); Text(no).tag(false) }.labelsHidden().fixedSize() }
    @ViewBuilder private var detail: some View {
        switch trigger {
        case .appLaunch(let b): Field("Bundle identifier", text: .init(get: { b }, set: { trigger = .appLaunch(bundleID: $0) }), prompt: "com.example.app"); running { trigger = .appLaunch(bundleID: $0) }
        case .appQuit(let b): Field("Bundle identifier", text: .init(get: { b }, set: { trigger = .appQuit(bundleID: $0) }), prompt: "com.example.app"); running { trigger = .appQuit(bundleID: $0) }
        case .daily(let m, let days):
            ClockField(minute: m) { trigger = .daily(minute: $0, weekdays: days) }
            HStack(spacing: 4) { ForEach(1..<8) { d in
                let on = days.isEmpty || days.contains(d)
                Button { var s = days.isEmpty ? Set(1...7) : days; if on { s.remove(d) } else { s.insert(d) }; if !s.isEmpty { trigger = .daily(minute: m, weekdays: s.count == 7 ? [] : s) } } label: {
                    Text(Calendar.current.veryShortWeekdaySymbols[d - 1]).font(.callout.weight(on ? .semibold : .regular)).frame(width: 24, height: 24)
                        .foregroundStyle(on ? theme.onAccent : theme.inkSoft).background(on ? theme.accent : .clear, in: .rect(cornerRadius: 5)).overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(theme.line) }
                }.buttonStyle(.plain).accessibilityLabel(Calendar.current.weekdaySymbols[d - 1]).accessibilityAddTraits(on ? .isSelected : [])
            } }
        case .every(let m): Stepper("Every \(m) minutes", value: .init(get: { m }, set: { trigger = .every(minutes: $0) }), in: 5...1440, step: 5)
        case .batteryBelow(let p): Stepper("Below \(p)%", value: .init(get: { p }, set: { trigger = .batteryBelow(percent: $0) }), in: 5...95, step: 5)
        case .charger(let c): onOff(c, "Connected", "Disconnected") { trigger = .charger(connected: $0) }
        case .device(let n, let c): Field("Name contains", text: .init(get: { n }, set: { trigger = .device(name: $0, connected: c) }), prompt: "Any device, or part of a name"); onOff(c, "Connected", "Disconnected") { trigger = .device(name: n, connected: $0) }
        case .display(let c): onOff(c, "Connected", "Disconnected") { trigger = .display(connected: $0) }
        case .folder(let p): Text(p.isEmpty ? "No folder chosen" : p).lineLimit(1).truncationMode(.middle); Button("Choose…") { if let u = pickFolder() { trigger = .folder(path: u.path) } }.buttonStyle(.ws)
        case .network(let on): onOff(on, "Comes back", "Drops") { trigger = .network(online: $0) }
        case .wifi(let n): Field("Network name", text: .init(get: { n }, set: { trigger = .wifi(name: $0) }), prompt: "Any network")
        default: EmptyView()
        }
    }
    private func running(_ pick: @escaping (String) -> Void) -> some View {
        Menu("Running apps") { ForEach(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }, id: \.processIdentifier) { a in if let b = a.bundleIdentifier { Button(a.localizedName ?? b) { pick(b) } } } }.fixedSize()
    }
}

private struct ShortcutRecorder: View {
    let combo: KeyCombo?, set: (KeyCombo?) -> Void
    @State private var monitor: Any? = nil
    @State private var shown: KeyCombo? = nil
    var body: some View {
        HStack {
            Button(monitor != nil ? "Press keys…" : (shown ?? combo)?.display ?? "Record shortcut") { monitor == nil ? listen() : end() }.buttonStyle(.ws)
            if (shown ?? combo) != nil { Button("Clear") { shown = nil; set(nil) }.buttonStyle(.ws) }
        }.onDisappear(perform: end)
    }
    private func listen() { monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
        if e.keyCode == 53 { end(); return nil }
        if let c = KeyCombo(event: e) { shown = c; set(c); end() }
        return nil
    } }
    private func end() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
}
