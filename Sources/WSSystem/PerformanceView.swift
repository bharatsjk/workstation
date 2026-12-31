import SwiftUI
import WSCore

struct PerformancePage: View {
    @Environment(Suite.self) private var suite
    @Environment(\.theme) private var theme
    let module: PerformanceModule
    @State var section = "Profiles"
    @State private var before: UUID?
    @State private var after: UUID?
    private var model: PerformanceModel { module.model }
    var body: some View {
        Page("Performance", subtitle: suite.modes.active.map { "\($0.name) is on" } ?? "No profile is on", actions: { DemoNote(); if !suite.modes.sessions.isEmpty { CommandButton("performance.restoreProfile", title: "Restore", style: .primary) } }) {
            Sections(names: ["Profiles", "Apps", "Benchmark", "Schedule"], selection: $section)
            switch section {
            case "Apps": apps
            case "Benchmark": benchmark
            case "Schedule": schedule
            default: profiles
            }
        }
    }
    @ViewBuilder private var profiles: some View {
        let all = SystemProfiles.available(in: suite)
        Block("Profiles", note: "Each one lists its changes before anything happens") {
            ForEach(all) { p in Row(p.name, detail: p.summary, symbol: p.symbol) { if suite.modes.sessions.contains(where: { $0.mode == p.id }) { Tag("On", symbol: "checkmark", strong: true) } else { CommandButton("performance.applyProfile", title: "Review", inputs: ["profile": p.id]) } } }
        }
        Block("Switch by app", note: "Uses a profile while the app is in front, then restores") {
            Row("Switch automatically") { Toggle("Switch automatically", isOn: suite.settings.binding("performance.autoSwitch", false)).toggleStyle(.switch).labelsHidden() }
            ForEach(model.apps.filter { $0.regular && $0.bundleID != nil }) { a in
                Row(a.name) { Picker("Profile for \(a.name)", selection: .init(get: { module.appProfiles[a.bundleID!] ?? "" }, set: { module.appProfiles[a.bundleID!] = $0.nonEmpty })) { Text("None").tag(""); ForEach(all) { Text($0.name).tag($0.id) } }.labelsHidden().fixedSize() }
            }
        }
    }
    @ViewBuilder private var apps: some View {
        Block("Running apps", note: "Idle time counts from when this module started", trailing: { HStack { CommandButton("performance.hideIdle", title: "Hide idle apps"); Button("Refresh") { module.refreshApps() }.buttonStyle(.ws) } }) {
            ForEach(model.apps.sorted { model.idle[$0.pid, default: 0] > model.idle[$1.pid, default: 0] }) { a in
                Row(a.name, detail: a.regular ? a.hidden ? "Hidden" : nil : "Runs in the background") { HStack {
                    Text(a.active ? "In front" : "Idle \(PowerModule.duration(Int(model.idle[a.pid, default: 0] / 60)))").foregroundStyle(theme.inkSoft)
                    CommandButton("monitor.quit", title: "Quit", inputs: ["pid": "\(a.pid)"])
                } }
            }
        }.onAppear { module.refreshApps() }
        if let c = suite.commands.all.first(where: { $0.id.localizedCaseInsensitiveContains("unload") }) {
            Block("Local models") { Row(c.title, detail: c.availability().reason ?? c.subtitle) { CommandButton(c.id, title: "Unload") } }
        }
    }
    @ViewBuilder private var benchmark: some View {
        Block("Compare", trailing: { CommandButton("performance.benchmark", title: "Run now", inputs: ["folder": suite.dataDirectory.path], style: .primary); CommandButton("performance.benchmark", title: "Test another disk") }) {
            if model.runs.isEmpty { EmptyNote("No runs yet", "Run once, change something, then run again. Close heavy apps first and stay on the same power source.") }
            else {
                HStack { pick("Before", $before, model.runs.last); pick("After", $after, model.runs.first) }
                let a = model.runs.first { $0.id == before } ?? model.runs.last!, b = model.runs.first { $0.id == after } ?? model.runs.first!
                ForEach(Benchmark.compare(a, b), id: \.name) { d in
                    Row(d.name, detail: "\(number(d.before))  →  \(number(d.after)) \(d.unit)") { if a.id == b.id { Text(number(d.after)) } else { Text(d.isMeaningful ? "\(d.change > 0 ? "+" : "")\(Format.percent(d.change))" : "No clear change") } }
                }
                if a.onBattery != b.onBattery { Label("These runs used different power sources", systemImage: "exclamationmark.triangle").font(.callout) }
                Text("Differences under 5% are normal variation. These numbers only compare runs on this Mac.").font(.caption).foregroundStyle(theme.inkSoft)
            }
        }
        if !model.runs.isEmpty { Block("Runs") { ForEach(model.runs) { r in Row(r.label, detail: "\(r.date.formatted(date: .abbreviated, time: .shortened)), \(r.onBattery ? "battery" : "adapter"), heat \(r.heat.lowercased())") {
            Button { module.model.runs.removeAll { $0.id == r.id }; suite.settings.set("performance.runs", module.model.runs) } label: { Image(systemName: "trash") }.buttonStyle(.ws).help("Remove this run").accessibilityLabel("Remove \(r.label)") } } } }
    }
    private func number(_ v: Double) -> String { v.formatted(.number.precision(.fractionLength(v < 100 ? 1 : 0))) }
    private func pick(_ title: String, _ value: Binding<UUID?>, _ fallback: Benchmark?) -> some View {
        Picker(title, selection: .init(get: { value.wrappedValue ?? fallback?.id }, set: { value.wrappedValue = $0 })) { ForEach(model.runs) { Text($0.label).tag(UUID?.some($0.id)) } }.frame(maxWidth: 240)
    }
    @ViewBuilder private var schedule: some View {
        Block("Scheduled") {
            if let s = model.scheduled {
                TimelineView(.periodic(from: .now, by: 1)) { t in Row("\(s.action.rawValue) at \(s.date.formatted(date: .omitted, time: .shortened))", detail: "Warns you one minute before") { HStack { Text(Format.duration(max(0, s.date.timeIntervalSince(t.date)))); CommandButton("performance.cancelSchedule", title: "Cancel it", style: .danger) } } }
            } else { EmptyNote("Nothing scheduled", "Pick an action below. Quitting Workstation cancels it.") }
        }
        Block("After a delay") {
            Row("Sleep", symbol: "moon.zzz") { CommandButton("performance.scheduleSleep", title: "Set time") }
            Row("Restart", detail: "Asks apps to quit normally", symbol: "arrow.clockwise") { CommandButton("performance.scheduleRestart", title: "Set time") }
            Row("Shut down", detail: "Asks apps to quit normally", symbol: "power") { CommandButton("performance.scheduleShutdown", title: "Set time") }
        }
        Block("Keep awake") {
            Row(suite.wake.sessions.isEmpty ? "Normal sleep" : "Kept awake", detail: suite.wake.sessions.first?.ends.map { "Until \($0.formatted(date: .omitted, time: .shortened))" }) { suite.wake.sessions.isEmpty ? AnyView(CommandButton("power.wake", title: "Keep awake")) : AnyView(CommandButton("power.wakeStop", title: "Stop")) }
            let s = suite.host.module(PowerModule.self)?.model.state
            Row("Lid", value: s?.lidClosed.map { $0 ? "Closed" : "Open" }); Row("Dock", value: s.map { $0.isDocked ? "Adapter and external display connected" : "Not docked" })
        }
    }
}
