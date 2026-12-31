import SwiftUI
import WSCore

struct PowerPage: View {
    @Environment(Suite.self) private var suite
    @Environment(\.theme) private var theme
    let module: PowerModule
    @State var section = "Now"
    @State private var days = 1
    @State private var minutes = 45
    @State private var display = false
    @State private var loading = false
    var body: some View {
        Page("Battery and power", subtitle: PowerModule.reading(s, now: .now).detail, actions: { DemoNote()
            if suite.wake.sessions.isEmpty { CommandButton("power.wake", title: "Keep awake", style: .primary) } else { CommandButton("power.wakeStop", title: "Let it sleep", style: .primary) } }) {
            Sections(names: ["Now", "Keep awake", "History", "Sleep", "Automatic"], selection: $section)
            switch section {
            case "Keep awake": wake
            case "History": history
            case "Sleep": sleep
            case "Automatic": automatic
            default: now
            }
        }
        .task { module.refresh(); module.model.officialHealth = await module.source.maximumCapacity() }
    }
    private var s: PowerState { module.model.state }
    private func watts(_ w: Double?) -> String? { w.map { String(format: "%.1f W", $0) } }

    @ViewBuilder private var now: some View {
        if !s.hasBattery { EmptyNote("No battery", "This Mac runs from its adapter. Wake and sleep tools still work.") } else {
            Block("Battery") {
                Row("Charge", detail: s.charging ? "Charging" : s.onAC ? "On adapter" : "On battery") { HStack { Meter(s.level ?? 0).frame(width: 140); Text(s.level.map { Format.percent($0) } ?? "Unavailable") } }
                Row(s.onAC ? "Time until full" : "Time left", value: (s.onAC ? s.minutesToFull : s.minutesToEmpty).map(PowerModule.duration) ?? (s.full ? "Full" : s.onAC && !s.charging ? "Not charging" : "Still estimating"), detail: "macOS estimate")
                if let e = s.estimatedMinutes { Row("Time left at the present draw", value: PowerModule.duration(e), detail: "Our estimate. Moves with every change in load.") }
                Row(s.charging ? "Going into the battery" : "Leaving the battery", value: watts(s.charging ? s.chargeWatts : s.dischargeWatts) ?? (s.onAC ? "None" : nil), detail: "Voltage times current")
                Row("Whole Mac", value: watts(s.systemWatts), detail: "Experimental estimate from battery telemetry")
            }
            Block("Condition") {
                Row("Maximum capacity", value: module.model.officialHealth, detail: "As shown in System Settings")
                Row("Measured full charge", value: s.health.map { Format.percent($0, digits: 1) }, detail: s.fullCapacity.flatMap { f in s.designCapacity.map { "\(Int(f)) of \(Int($0)) mAh design" } })
                Row("Cycles", value: s.cycles.map(String.init), detail: s.ratedCycles.map { "Designed for \($0)" })
                Row("Battery temperature", value: s.celsius.map { Measurement(value: $0, unit: UnitTemperature.celsius).formatted(.measurement(width: .abbreviated, numberFormatStyle: .number.precision(.fractionLength(1)))) }, detail: "The battery pack, not the chip")
            }
        }
        Block("Power source") {
            Row("Source", value: s.onAC ? "Power adapter" : "Battery")
            if let a = s.adapter {
                Row("Adapter", value: a.watts.map { "\($0) W" }, detail: [a.name, a.maker, a.wireless ? "Wireless" : nil].compactMap { $0 }.joined(separator: ", ").nonEmpty ?? "It does not report a name")
                if let v = a.volts, let i = a.amps { Row("Negotiated", value: String(format: "%.0f V, %.2f A", v, i)) }
            }
            Row("Low Power Mode", value: s.lowPowerMode ? "On" : "Off", detail: "Change it in System Settings, Battery")
            Row("Desk", value: s.isDocked ? "Docked" : "Not docked", detail: "\(s.externalDisplays) external \(s.externalDisplays == 1 ? "display" : "displays"), lid \(s.lidClosed.map { $0 ? "closed" : "open" } ?? "state unavailable")")
            Row("Charge limit", detail: "macOS has no public control for other apps. Set it in System Settings, Battery.") { Button("Open settings") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Battery-Settings.extension")!) }.buttonStyle(.ws) }
        }
    }
    @ViewBuilder private var wake: some View {
        Block("Running now") {
            if suite.wake.sessions.isEmpty { EmptyNote("Nothing is keeping the Mac awake", "Start a session below. It ends by itself, or when Workstation quits.") }
            ForEach(suite.wake.sessions) { w in
                TimelineView(.periodic(from: .now, by: 1)) { t in
                    Row(w.reason, detail: w.displayToo ? "Screen stays on" : "Screen can turn off") { HStack { Text(w.ends.map { Format.duration(max(0, $0.timeIntervalSince(t.date))) } ?? "Until stopped"); Button("Stop") { suite.wake.stop(w.id) }.buttonStyle(.ws) } }
                }
            }
        }
        Block("Presets") {
            ForEach(module.presets) { p in
                Row(p.name, detail: p.display ? "Screen stays on" : "Screen can turn off") { HStack {
                    CommandButton("power.wake", title: "Start", inputs: ["minutes": "\(p.minutes ?? 0)", "display": p.display ? "Stays on" : "Can turn off"])
                    if !PowerModule.standardPresets.contains(p) { Button { module.presets.removeAll { $0.id == p.id } } label: { Image(systemName: "trash") }.buttonStyle(.ws).help("Remove preset").accessibilityLabel("Remove \(p.name)") }
                } }
            }
            HStack { Stepper("\(minutes) minutes", value: $minutes, in: 5...1440, step: 5).monospacedDigit(); Toggle("Screen on", isOn: $display)
                Button("Add preset") { let p = WakePreset(name: PowerModule.duration(minutes) + (display ? ", screen on" : ""), minutes: minutes, display: display); if !module.presets.contains(where: { $0.id == p.id }) { module.presets.append(p) } }.buttonStyle(.ws) }
        }
    }
    @ViewBuilder private var history: some View {
        let from = Date.now.addingTimeInterval(-Double(days) * 86_400), h = suite.history
        let watts = MonitorModule.buckets(h.points("power.battery", since: from), from: from, to: .now, count: 72)
        Picker("Range", selection: $days) { Text("Day").tag(1); Text("Week").tag(7); Text("Month").tag(30) }.labelsHidden().fixedSize()
        Block("Charge") { chart(MonitorModule.buckets(h.points("power.level", since: from), from: from, to: .now, count: 72), 100, "Battery level", "%") }
        Block("Charging") { chart(watts.map { $0.isNaN ? .nan : max(0, $0) }, nil, "Watts into the battery", " W") }
        Block("Discharging") { chart(watts.map { $0.isNaN ? .nan : max(0, -$0) }, nil, "Watts out of the battery", " W") }
        Block("Power use", note: "Experimental estimate") { chart(MonitorModule.buckets(h.points("power.system", since: from), from: from, to: .now, count: 72), nil, "Watts, whole Mac", " W") }
        Block("Wear") {
            let p = h.points("power.health")
            Row("Change per year", value: BatteryTrend.perYear(p).map { String(format: "%+.1f points", $0) } ?? "Needs two weeks of daily readings", detail: p.isEmpty ? "No readings yet" : "\(p.count) daily readings since \(p[0].date.formatted(date: .abbreviated, time: .omitted))")
        }
    }
    private func chart(_ v: [Double], _ top: Double?, _ unit: String, _ suffix: String) -> some View {
        TrendChart(v, ceiling: top, unit: unit, start: days == 1 ? "Yesterday" : "\(days) days ago") { "\(Int($0.rounded()))\(suffix)" }.frame(height: 110)
    }
    @ViewBuilder private var sleep: some View {
        let events = module.model.log, a = WakeAnalysis(events)
        Block("Last week", trailing: { Button(loading ? "Reading" : "Read again") { load() }.buttonStyle(.ws).disabled(loading) }) {
            if let e = module.model.logError { EmptyNote("The power log could not be read", e) }
            else if events.isEmpty { EmptyNote(loading ? "Reading the power log" : "No sleep recorded", "macOS keeps about a week of sleep and wake events.") }
            else {
                Row("Full wakes", value: "\(a.wakes)"); Row("Brief wakes with the screen off", value: "\(a.briefWakes)", detail: "Mail, backups and other maintenance")
                Row("Time asleep", value: PowerModule.duration(Int(a.asleep / 60))); Row("Battery used while asleep", value: "\(a.batteryUsed) points")
            }
        }.task { if events.isEmpty { load() } }
        if !events.isEmpty {
            Block("Why it woke") { ForEach(a.causes.prefix(6), id: \.self) { Row($0, value: "\(a.counts[$0]!) times") } }
            Block("Events") { ForEach(events.suffix(40).reversed()) { e in Row(e.kind.title, detail: e.cause) { VStack(alignment: .trailing) { Text(e.date.formatted(date: .abbreviated, time: .shortened)); Text(e.charge.map { "\($0)%\(e.onBattery ? " on battery" : " on adapter")" } ?? "").foregroundStyle(theme.inkSoft) }.font(.caption) } } }
        }
    }
    private func load() { loading = true; Task { _ = await suite.commands.run("power.sleepHistory"); loading = false } }

    @ViewBuilder private var automatic: some View {
        let set = suite.settings
        Block("Alerts") {
            toggle("Charge alerts", "Tells you once when the level crosses a line", "power.alerts")
            Row("Enough charge") { Stepper("\(set.get("power.alert.high", 80))%", value: set.binding("power.alert.high", 80), in: 50...100, step: 5) }
            Row("Low charge") { Stepper("\(set.get("power.alert.low", 20))%", value: set.binding("power.alert.low", 20), in: 5...50, step: 5) }
        }
        Block("Profiles", note: "Entered and restored automatically. Changes you make in between are kept.") {
            toggle("Use Portable on low battery", "Also when Low Power Mode is on", "power.auto.saver")
            Row("Low battery means") { Stepper("\(set.get("power.auto.below", 30))%", value: set.binding("power.auto.below", 30), in: 5...80, step: 5) }
            toggle("Use Docked at the desk", "When an adapter and an external display are connected", "power.auto.docked")
        }
    }
    private func toggle(_ t: String, _ d: String, _ k: String) -> some View { Row(t, detail: d) { Toggle(t, isOn: .init(get: { suite.settings.get(k, false) }, set: { suite.settings.set(k, $0); module.refresh() })).toggleStyle(.switch).labelsHidden() } }
}
extension String { var nonEmpty: String? { isEmpty ? nil : self } }
