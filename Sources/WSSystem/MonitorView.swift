import SwiftUI
import WSCore

/// Ranked processes for any page. Keeps process sampling on only while visible.
public struct TopProcessesView: View {
    @Environment(Suite.self) private var suite
    let limit: Int, rank: ProcessRank, kind: ProcessSample.Kind?, search: String, actions: Bool
    @State private var viewer = "monitor.processes." + UUID().uuidString
    public init(limit: Int) { self.init(limit: limit, rank: .cpu, kind: nil, search: "", actions: false) }
    init(limit: Int, rank: ProcessRank, kind: ProcessSample.Kind?, search: String, actions: Bool) { self.limit = limit; self.rank = rank; self.kind = kind; self.search = search; self.actions = actions }
    public var body: some View {
        let module = suite.host.module(MonitorModule.self)
        Group {
            if let model = module?.model {
                let list = model.ranked(by: rank, limit: limit, kind: kind, search: search)
                if list.isEmpty { EmptyNote(search.isEmpty ? "Reading processes" : "No match", search.isEmpty ? "The first list appears after two readings." : "No measured process has that name.") }
                VStack(spacing: 0) { ForEach(list) { ProcessRow(process: $0, rank: rank, actions: actions) } }
            } else { EmptyNote("Monitor is off", "Turn on the Monitor module to see processes.") }
        }
        .onAppear { module?.model.processViewers.insert(viewer); suite.readings.attach(viewer) }
        .onDisappear { module?.model.processViewers.remove(viewer); suite.readings.detach(viewer) }
    }
}

private struct ProcessRow: View {
    @Environment(\.theme) private var theme
    let process: ProcessSample, rank: ProcessRank, actions: Bool
    var body: some View {
        let inputs = ["pid": "\(process.pid)", "started": "\(process.started.timeIntervalSince1970)"]
        HStack(spacing: Space.m) {
            VStack(alignment: .leading, spacing: 1) {
                Text(process.name).lineLimit(1).truncationMode(.middle)
                if actions { Text("\(process.kind.rawValue), process \(process.pid)").font(.caption).foregroundStyle(theme.inkSoft) }
            }
            Spacer(minLength: Space.s)
            if rank == .energy { Text(process.watts.map { String(format: "%.2f W", $0) } ?? "–").frame(width: 70, alignment: .trailing) }
            Text(process.cpu.map { Format.percent($0) } ?? "–").frame(width: 56, alignment: .trailing).accessibilityLabel("CPU \(process.cpu.map { Format.percent($0) } ?? "not known yet")")
            Text(Format.memory(process.memory)).frame(width: 78, alignment: .trailing)
            if actions {
                if process.kind == .system { Tag("Protected", symbol: "lock").frame(width: 122, alignment: .trailing) }
                else { HStack(spacing: 6) { CommandButton("monitor.quit", title: "Quit", inputs: inputs); CommandButton("monitor.forceQuit", title: "Force", inputs: inputs, style: .danger) }.frame(width: 122, alignment: .trailing) }
            }
        }.monospacedDigit().padding(.vertical, 5)
    }
}

struct OverlayView: View {
    let module: MonitorModule
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let theme = module.suite.themes.resolve(systemIsDark: scheme == .dark)
        VStack(alignment: .leading, spacing: 4) {
            ForEach(module.widgetReadings) { r in
                HStack(spacing: Space.m) { Text(r.label).foregroundStyle(theme.inkSoft); Spacer(minLength: 12); Text(r.value ?? "Unavailable").monospacedDigit() }.font(.callout)
            }
            if module.widgetReadings.isEmpty { Text("Waiting for readings").font(.callout) }
        }.foregroundStyle(theme.ink).padding(.horizontal, 12).padding(.vertical, 9).frame(width: 230).background(theme.raised.opacity(0.94), in: .rect(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.line))
    }
}

/// Segmented sections shared by the system pages.
struct Sections: View {
    let names: [String]; @Binding var selection: String
    var body: some View { Picker("Section", selection: $selection) { ForEach(names, id: \.self) { Text($0).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize().frame(maxWidth: .infinity, alignment: .leading) }
}
struct DemoNote: View {
    @Environment(Suite.self) private var suite
    var body: some View { if suite.isIsolated { Tag("Demonstration data", symbol: "testtube.2") } }
}
extension SettingsStore {
    func binding<T: Codable>(_ key: String, _ fallback: T) -> Binding<T> { Binding(get: { self.get(key, fallback) }, set: { self.set(key, $0) }) }
}

struct MonitorPage: View {
    @Environment(Suite.self) private var suite
    @Environment(\.theme) private var theme
    let module: MonitorModule
    @State var section = "Overview"
    @State private var metric = "CPU"
    @State private var range = "Live"
    @State private var rank = ProcessRank.cpu
    @State private var kind: ProcessSample.Kind?
    @State private var search = ""
    @State private var startup: [StartupItem] = []
    @State private var running: [RawProcess] = []
    @State private var smart: String?
    var body: some View {
        Page("Monitor", subtitle: module.model.isSampling ? "Reading every \(Int(module.model.interval)) seconds while this page is open" : "Not sampling", actions: { DemoNote(); CommandButton("monitor.export", title: "Export report") }) {
            Sections(names: ["Overview", "Processes", "Hardware", "Alerts"], selection: $section)
            switch section {
            case "Processes": processes
            case "Hardware": hardware
            case "Alerts": options
            default: overview
            }
        }.watchesReadings("monitor.page")
    }

    @ViewBuilder private var overview: some View {
        ReadingStrip(["cpu", "memory", "net", "diskio"].compactMap { suite.readings.values[$0] })
        Block(metric == "Memory" ? "Memory pressure" : metric, trailing: {
            HStack { Picker("Reading", selection: $metric) { ForEach(["CPU", "Memory", "GPU", "Network", "Disk"], id: \.self) { Text($0) } }.labelsHidden().fixedSize()
                Picker("Range", selection: $range) { ForEach(["Live", "Hour", "Day", "Week"], id: \.self) { Text($0) } }.labelsHidden().fixedSize().disabled(!["CPU", "Memory"].contains(metric)) }
        }) { chart.frame(height: 170) }
        if let cores = module.model.sample?.cores, !cores.isEmpty { Block("CPU cores", note: module.model.clusterUsage.map { "Performance \(Format.percent($0.performance)), efficiency \(Format.percent($0.efficiency))" }) {
            LazyVGrid(columns: [.init(.adaptive(minimum: 150), spacing: Space.l)], alignment: .leading, spacing: Space.s) {
                ForEach(Array(cores.enumerated()), id: \.offset) { i, v in
                    VStack(spacing: 3) { HStack { Text("\(module.model.clusters.indices.contains(i) ? module.model.clusters[i] == "P" ? "Performance" : "Efficiency" : "Core") \(i + 1)").foregroundStyle(theme.inkSoft); Spacer(); Text(Format.percent(v)).monospacedDigit() }.font(.caption); Meter(v) }
                }
            }
        } }
        if let m = module.model.sample?.raw.memory {
            Block("Unified memory", note: "Used memory alone does not mean the Mac is short of it") {
                ForEach([("Apps", m.app), ("Wired, cannot be moved", m.wired), ("Compressed", m.compressed), ("Cached files, freed when needed", m.cached)], id: \.0) { n, v in Row(n) { HStack { Meter(Double(v) / Double(m.total)).frame(width: 140); Text(Format.memory(v)).frame(width: 76, alignment: .trailing) } } }
                Row("Swap", value: suite.readings.values["swap"]?.value, detail: suite.readings.values["swap"]?.detail)
            }
        }
    }
    @ViewBuilder private var chart: some View {
        let live = suite.readings.series, percent: (Double) -> String = { "\(Int($0))%" }, m = module.model
        switch (metric, range) {
        case ("GPU", _): TrendChart(m.gpuSeries, ceiling: 100, unit: "GPU use, driver estimate", format: percent)
        case ("Network", _): TrendChart(m.netSeries, unit: "MB/s, down and up", format: { String(format: "%.1f", $0) })
        case ("Disk", _): TrendChart(m.diskSeries, unit: "MB/s, read and write", format: { String(format: "%.0f", $0) })
        case (_, "Live"): TrendChart(live[metric == "CPU" ? "cpu" : "memory"] ?? [], ceiling: 100, unit: metric == "CPU" ? "Share of all cores" : "Memory pressure", format: percent)
        default:
            let span: TimeInterval = ["Hour": 3600, "Day": 86_400, "Week": 604_800][range]!, now = Date.now, from = now.addingTimeInterval(-span)
            TrendChart(MonitorModule.buckets(suite.history.points(metric == "CPU" ? "monitor.cpu" : "monitor.memory", since: from), from: from, to: now, count: 60), ceiling: 100, unit: "Minute averages. Gaps were not recorded.", start: range + " ago", format: percent)
        }
    }

    @ViewBuilder private var processes: some View {
        HStack {
            TextField("Filter by name", text: $search).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
            Picker("Show", selection: $kind) { Text("Everything").tag(ProcessSample.Kind?.none); Text("Apps").tag(ProcessSample.Kind?.some(.app)); Text("Background").tag(ProcessSample.Kind?.some(.background)) }.labelsHidden().fixedSize()
            Picker("Rank by", selection: $rank) { ForEach(ProcessRank.allCases, id: \.self) { Text($0.rawValue) } }.fixedSize()
            Spacer(); CommandButton("monitor.checkResponsive", title: "Find stuck apps")
        }
        Block("Processes", note: "CPU is a share of one core. Processes of other users and macOS services need administrator rights and are not listed.") { TopProcessesView(limit: 60, rank: rank, kind: kind, search: search, actions: true) }
    }

    @ViewBuilder private var hardware: some View {
        Block("This Mac") { ForEach(module.model.hardware) { Row($0.label, value: $0.value, detail: $0.note) } }
            .task { if module.model.hardware.isEmpty { module.model.hardware = module.source.hardware() }
                startup = suite.isIsolated ? [] : StartupItem.scan(StartupItem.folders); running = module.source.processes()
                smart = suite.isIsolated ? nil : await DriveHealth.internalStatus() }
        Block("Sensors") {
            Row("Heat", value: suite.readings.values["thermal"]?.value, detail: "macOS reports a level, not a chip temperature")
            Row("GPU use", value: suite.readings.values["gpu"]?.value, detail: "Estimate from the graphics driver")
            Row("Internal drive health", value: smart, detail: "SMART status. USB drives rarely report one.")
            Row("Chip temperature and fans", value: nil, detail: "macOS has no public way to read these.")
        }
        Block("Startup items", note: "Launch agents and daemons. Login items are listed in System Settings.") {
            if startup.isEmpty { EmptyNote("None found", "No installed software adds a launch agent or daemon.") }
            ForEach(startup) { s in
                let p = running.first { $0.path == s.program }
                Row(s.label, detail: s.program ?? s.file) { VStack(alignment: .trailing) { Text(p.map { "\(Format.memory($0.memory)), \(Format.duration($0.cpuTime)) CPU" } ?? "Not running or not readable"); Text(s.disabled ? "Disabled" : s.runsAtLoad ? "Starts at login" : s.keptAlive ? "Kept running" : "Starts on demand").foregroundStyle(theme.inkSoft) }.font(.caption) }
            }
        }
    }

    @ViewBuilder private var options: some View {
        Block("Alerts", note: "Heat and memory arrive as events. The others need sampling.") {
            ForEach(module.rules) { r in
                Row(r.metric.title, detail: r.metric.unit.map { "Above \(Int(r.threshold)) \($0) for \(Int(r.seconds)) s" }) {
                    HStack {
                        if r.metric.unit != nil { Stepper("Threshold", value: bind(r, \.threshold), in: 1...1000, step: r.metric == .disk ? 1 : 10).labelsHidden().accessibilityLabel("\(r.metric.title) threshold") }
                        Toggle(r.metric.title, isOn: bind(r, \.enabled)).toggleStyle(.switch).labelsHidden()
                    }
                }
            }
        }
        Block("Pinned readings", note: "Used by the overlay and menu bar") {
            ForEach(MonitorModule.widgetChoices, id: \.0) { id, name in
                Row(name) { HStack {
                    if let i = module.widgets.firstIndex(of: id), i > 0 { Button { module.widgets.swapAt(i, i - 1) } label: { Image(systemName: "arrow.up") }.buttonStyle(.ws).help("Move earlier").accessibilityLabel("Move \(name) earlier") }
                    Toggle(name, isOn: .init(get: { module.widgets.contains(id) }, set: { on in module.widgets = on ? module.widgets + [id] : module.widgets.filter { $0 != id } })).toggleStyle(.switch).labelsHidden()
                } }
            }
        }
        Block("Where readings appear") {
            Row("Overlay", detail: "Stays on top and ignores clicks") { CommandButton("monitor.toggleOverlay", title: module.model.overlayShown ? "Hide" : "Show") }
            toggle("Keep the overlay above full-screen games", "Works in windowed and borderless games. Exclusive full screen may cover it.", "monitor.overlayAboveGames")
            toggle("Readings in the menu bar", "Adds the first three pinned readings. Sampling stays on.", "menu.stats")
            toggle("Monitor continuously", "Records history with every page closed. Uses a little power.", "monitor.continuous")
            Row("Interval", detail: "Doubles on battery") { Picker("Interval", selection: suite.settings.binding("monitor.interval", 2.0)) { ForEach(MonitorModule.intervals, id: \.self) { Text("\(Int($0)) s").tag($0) } }.labelsHidden().fixedSize() }
        }
    }
    private func toggle(_ title: String, _ detail: String, _ key: String) -> some View { Row(title, detail: detail) { Toggle(title, isOn: suite.settings.binding(key, false)).toggleStyle(.switch).labelsHidden() } }
    private func bind<T>(_ r: AlertRule, _ path: WritableKeyPath<AlertRule, T>) -> Binding<T> {
        Binding(get: { (module.rules.first { $0.id == r.id } ?? r)[keyPath: path] }, set: { v in var all = module.rules; if let i = all.firstIndex(where: { $0.id == r.id }) { all[i][keyPath: path] = v }; module.rules = all })
    }
}

enum DriveHealth {
    static func internalStatus() async -> String? { (try? await Tool.run("/usr/sbin/diskutil", ["info", "-plist", "disk0"], timeout: 8)).flatMap { parse(Data($0.out.utf8)) } }
    static func parse(_ plist: Data) -> String? {
        guard let p = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any], let s = p["SMARTStatus"] as? String, s != "Not Supported" else { return nil }
        return s
    }
}
