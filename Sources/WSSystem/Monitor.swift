import AppKit
import SwiftUI
import WSCore

// MARK: Alerts

public struct AlertRule: Codable, Identifiable, Equatable, Sendable {
    public enum Metric: String, Codable, CaseIterable, Sendable {
        case cpu, memory, thermal, process, disk
        var title: String { switch self { case .cpu: "CPU stays high"; case .memory: "Memory pressure is high"; case .thermal: "Mac is hot and slowing down"; case .process: "One process stays heavy"; case .disk: "Swap use is large" } }
        var unit: String? { switch self { case .cpu: "% of all cores"; case .process: "% of one core"; case .disk: "GB of swap"; default: nil } }
    }
    public var id: String { metric.rawValue }
    public var metric: Metric, threshold: Double, seconds: Double, enabled: Bool
    static let defaults: [AlertRule] = [
        .init(metric: .thermal, threshold: 0, seconds: 0, enabled: true), .init(metric: .memory, threshold: 0, seconds: 0, enabled: true),
        .init(metric: .cpu, threshold: 90, seconds: 60, enabled: false), .init(metric: .process, threshold: 150, seconds: 60, enabled: false),
        .init(metric: .disk, threshold: 6, seconds: 60, enabled: false)]
}

/// Fires once per episode, after the condition has held long enough.
struct AlertEngine {
    struct Alert: Equatable { let metric: AlertRule.Metric, title: String, detail: String }
    private var since: [String: Date] = [:], fired: Set<String> = []
    mutating func check(_ rules: [AlertRule], _ s: SystemSample, heaviest: ProcessSample?, now: Date) -> [Alert] {
        rules.filter(\.enabled).compactMap { r in
            let hit: (Bool, String)? = switch r.metric {
            case .cpu: s.cpu.map { ($0 * 100 >= r.threshold, "\(Format.percent($0)) of all cores") }
            case .memory: s.raw.pressure.map { ($0 != .normal, "Pressure is \($0.word.lowercased()). Closing a large app helps most.") }
            case .thermal: (s.raw.thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue, "macOS is reducing speed to cool down.")
            case .process: heaviest?.cpu.map { ($0 * 100 >= r.threshold, "\(heaviest!.name) is using \(Format.percent($0)) of one core") }
            case .disk: s.raw.swapUsed.map { (Double($0) / 1_073_741_824 >= r.threshold, "\(Format.memory($0)) of swap in use") }
            }
            guard let (over, detail) = hit else { return nil }
            guard over else { since[r.id] = nil; fired.remove(r.id); return nil }
            let start = since[r.id] ?? now; since[r.id] = start
            guard now.timeIntervalSince(start) >= r.seconds, fired.insert(r.id).inserted else { return nil }
            return Alert(metric: r.metric, title: r.metric.title, detail: detail)
        }
    }
}

// MARK: Startup items

struct StartupItem: Identifiable, Equatable {
    var id: String { file }
    let label: String, program: String?, file: String, runsAtLoad: Bool, keptAlive: Bool, disabled: Bool
    static let folders = ["/Library/LaunchAgents", "/Library/LaunchDaemons", NSHomeDirectory() + "/Library/LaunchAgents"].map { URL(filePath: $0) }
    static func scan(_ folders: [URL]) -> [StartupItem] {
        folders.flatMap { f in ((try? FileManager.default.contentsOfDirectory(at: f, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "plist" } }
            .compactMap { u in
                guard let d = try? Data(contentsOf: u), let p = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any], let label = p["Label"] as? String else { return nil }
                let keep = p["KeepAlive"]
                return StartupItem(label: label, program: p["Program"] as? String ?? (p["ProgramArguments"] as? [String])?.first, file: u.path,
                                   runsAtLoad: p["RunAtLoad"] as? Bool ?? false, keptAlive: keep as? Bool ?? (keep != nil), disabled: p["Disabled"] as? Bool ?? false)
            }.sorted { $0.label < $1.label }
    }
}

// MARK: Model

/// Latest values for any view. Changes only while something samples.
@MainActor @Observable
public final class MonitorModel {
    public internal(set) var sample: SystemSample?
    /// Unranked. Use `ranked`.
    public internal(set) var processes: [ProcessSample] = []
    public internal(set) var clusters: [Character] = []
    public internal(set) var isSampling = false
    public internal(set) var interval: Double = 2
    public internal(set) var netSeries: [Double] = []
    public internal(set) var diskSeries: [Double] = []
    public internal(set) var gpuSeries: [Double] = []
    public internal(set) var overlayShown = false
    var hardware: [HardwareFact] = []
    @ObservationIgnored var processViewers: Set<String> = []
    public func ranked(by rank: ProcessRank = .cpu, limit: Int? = nil, kind: ProcessSample.Kind? = nil, search: String = "") -> [ProcessSample] {
        let list = ProcessSample.ranked(processes.filter { (kind == nil || $0.kind == kind) && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)) }, by: rank)
        return limit.map { Array(list.prefix($0)) } ?? list
    }
    /// Mean of performance and efficiency cores.
    public var clusterUsage: (performance: Double, efficiency: Double)? {
        guard let c = sample?.cores, c.count == clusters.count, !c.isEmpty else { return nil }
        func mean(_ k: Character) -> Double? { let v = zip(clusters, c).filter { $0.0 == k }.map(\.1); return v.isEmpty ? nil : v.reduce(0, +) / Double(v.count) }
        guard let p = mean("P"), let e = mean("E") else { return nil }
        return (p, e)
    }
}

// MARK: Module

@MainActor
public final class MonitorModule: WorkstationModule {
    public static let info = ModuleInfo("monitor", "Monitor", group: .system, symbol: "waveform.path.ecg", summary: "CPU, memory pressure, disk, network and processes",
                                        background: "Listens for heat and memory warnings. Samples only while a reading is visible, or always if you turn on continuous monitoring.")
    public let scope = ModuleScope()
    public let model = MonitorModel()
    let suite: Suite, source: SystemSource
    private let queue = DispatchQueue(label: "workstation.monitor", qos: .utility)
    private var timer: UUID?, timerInterval = 0.0, busy = false, active = false
    private var previous: RawSample?, previousProcesses: [Int32: RawProcess] = [:], previousProcessDate: Date?
    private var alerts = AlertEngine(), minute: [(cpu: Double, memory: Double)] = [], minuteStart: Date?
    private(set) var ticks = 0
    var overlay: NSPanel?

    public convenience init(suite: Suite) { self.init(suite: suite, source: suite.isIsolated ? SimulatedSource() : LiveSource()) }
    init(suite: Suite, source: SystemSource) { self.suite = suite; self.source = source; model.clusters = source.clusters }

    public static let intervals: [Double] = [1, 2, 5, 10, 30]
    var rules: [AlertRule] { get { suite.settings.get("monitor.alerts", AlertRule.defaults) } set { suite.settings.set("monitor.alerts", newValue) } }
    /// Readings shown in the overlay, menu bar and page strip, in this order.
    public static let widgetChoices = [("cpu", "CPU"), ("memory", "Memory pressure"), ("gpu", "GPU"), ("swap", "Swap"), ("net", "Network"), ("diskio", "Disk activity"), ("thermal", "Heat"), ("power", "Power")]
    public var widgets: [String] { get { suite.settings.get("monitor.widgets", ["cpu", "memory", "net", "diskio"]) } set { suite.settings.set("monitor.widgets", newValue) } }
    public var widgetReadings: [Reading] { widgets.compactMap { suite.readings.values[$0] } }

    // MARK: Lifecycle
    public func activate() {
        active = true
        suite.readings.demandChanged["monitor"] = { [weak self] in self?.refreshDemand() }
        scope.observe(ProcessInfo.thermalStateDidChangeNotification) { [weak self] _ in self?.checkEvents() }
        scope.observe(.NSProcessInfoPowerStateDidChange) { [weak self] _ in self?.refreshDemand() }
        if !suite.isIsolated {
            let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
            pressure.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.checkEvents() } }
            pressure.activate(); scope.hold { pressure.cancel() }
        }
        track(); refreshDemand()
    }
    public func deactivate() {
        active = false; stopTimer()
        overlay?.close(); overlay = nil; model.overlayShown = false; suite.readings.detach("monitor.overlay")
    }
    /// Follow settings changed anywhere, by a mode or the settings page.
    private func track() {
        withObservationTracking { _ = suite.settings.get("monitor.interval", 2.0) } onChange: { [weak self] in
            Task { @MainActor in guard let self, self.active else { return }; self.refreshDemand(); self.track() }
        }
    }
    var wantsSampling: Bool { active && (suite.readings.isWatched || suite.settings.get("monitor.continuous", false)) }
    var interval: Double { max(1, suite.settings.get("monitor.interval", 2.0)) * (source.onBattery() ? 2 : 1) }
    func refreshDemand() {
        guard wantsSampling else { stopTimer(); return }
        let want = interval
        guard timer == nil || timerInterval != want else { return }
        stopTimer(); timerInterval = want; model.interval = want; model.isSampling = true
        timer = scope.every(want, fireNow: true) { [weak self] in self?.tick() }
        // Rates need two readings. Take the second one early.
        scope.task { [weak self] in try? await Task.sleep(for: .milliseconds(400)); if let self, self.timer != nil { self.tick() } }
    }
    private func stopTimer() {
        scope.release(timer); timer = nil; model.isSampling = false; previous = nil; previousProcesses = [:]; previousProcessDate = nil
    }
    private func tick() {
        ticks += 1
        // Power source can change between ticks.
        if interval != timerInterval { refreshDemand(); return }
        guard !busy else { return }
        busy = true
        let wantsProcesses = !model.processViewers.isEmpty || (ticks % 5 == 0 && rules.contains { $0.metric == .process && $0.enabled })
        let source = source
        queue.async {
            let raw = source.read(), list = wantsProcesses ? source.processes() : nil
            DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in
                guard let self else { return }
                self.busy = false
                if self.timer != nil { self.ingest(raw, list) }
            } }
        }
    }

    // MARK: Publishing
    func ingest(_ raw: RawSample, _ list: [RawProcess]? = nil) {
        if previous == nil, model.sample != nil {
            // Sampling just resumed. Leave the older values, with their age, until rates exist again.
            previous = raw; previousProcesses = Dictionary((list ?? []).map { ($0.pid, $0) }, uniquingKeysWith: { $1 }); previousProcessDate = list == nil ? nil : raw.date
            return
        }
        let s = SystemSample(previous, raw); previous = raw; model.sample = s
        if let list {
            let apps = suite.isIsolated ? Dictionary(uniqueKeysWithValues: list.filter { $0.path.hasPrefix("/Applications") }.map { ($0.pid, $0.name) })
                : NSWorkspace.shared.runningApplications.reduce(into: [:]) { if $1.activationPolicy == .regular { $0[$1.processIdentifier] = $1.localizedName } }
            model.processes = ProcessSample.derive(previousProcesses, list, elapsed: previousProcessDate.map { raw.date.timeIntervalSince($0) } ?? 0, apps: apps)
            previousProcesses = Dictionary(list.map { ($0.pid, $0) }, uniquingKeysWith: { $1 }); previousProcessDate = raw.date
        }
        publish(s)
        report(alerts.check(rules, s, heaviest: list == nil ? nil : model.ranked(limit: 1).first, now: raw.date))
        record(s)
        suite.readings.publish(Reading("menu.text", module: "monitor", label: "Menu bar", value: Self.statusText(widgetReadings)))
    }
    private func publish(_ s: SystemSample) {
        func post(_ id: String, _ label: String, _ value: String?, _ detail: String? = nil, _ fraction: Double? = nil, why: String? = nil) {
            suite.readings.publish(Reading(id, module: "monitor", label: label, value: value, detail: detail, fraction: fraction, sampledAt: s.date, unavailableReason: why))
        }
        let waiting = "Waiting for a second reading", r = s.raw
        post("cpu", "CPU", s.cpu.map { Format.percent($0) }, model.clusterUsage.map { "P \(Format.percent($0.performance)), E \(Format.percent($0.efficiency))" }, s.cpu, why: r.ticks.isEmpty ? "macOS did not report CPU time" : waiting)
        post("memory", "Memory pressure", r.pressure?.word, r.memory.map { "\(Format.memory($0.used)) of \(Format.memory($0.total)) used" }, r.pressureFraction, why: "macOS did not report pressure")
        post("gpu", "GPU", r.gpu.map { Format.percent($0) }, "Driver estimate", r.gpu, why: "The graphics driver does not report use")
        post("swap", "Swap", r.swapUsed.map(Format.memory), r.swapTotal.map { $0 == 0 ? "None allocated" : "of \(Format.memory($0))" }, why: "macOS did not report swap")
        post("net", "Network", s.down.map { "↓ \(Self.rate($0))" }, s.up.map { "↑ \(Self.rate($0))" }, why: r.net == nil ? "No network interface" : waiting)
        post("diskio", "Disk activity", s.read.map { "R \(Self.rate($0))" }, s.write.map { "W \(Self.rate($0))" }, why: r.disk == nil ? "No disk counters" : waiting)
        post("thermal", "Heat", r.thermal.word, "Reported by macOS")
        if let c = s.cpu { suite.readings.push("cpu", c * 100) }
        if let m = r.pressureFraction { suite.readings.push("memory", m * 100) }
        func add(_ list: inout [Double], _ v: Double?) { if let v { list = Array((list + [v]).suffix(Readings.seriesLimit)) } }
        add(&model.netSeries, s.down.map { ($0 + (s.up ?? 0)) / 1e6 }); add(&model.diskSeries, s.read.map { ($0 + (s.write ?? 0)) / 1e6 }); add(&model.gpuSeries, r.gpu.map { $0 * 100 })
    }
    public static func rate(_ bytes: Double) -> String { Format.bytes(Int64(bytes)) + "/s" }
    static func statusText(_ r: [Reading]) -> String { r.prefix(3).map { "\($0.label.split(separator: " ")[0]) \($0.value ?? "–")" }.joined(separator: "  ") }

    /// One averaged point a minute, kept for a week.
    private func record(_ s: SystemSample) {
        guard let cpu = s.cpu, let m = s.raw.pressureFraction else { return }
        if let start = minuteStart, s.date.timeIntervalSince(start) >= 60, !minute.isEmpty {
            let n = Double(minute.count)
            suite.history.append("monitor.cpu", minute.map(\.cpu).reduce(0, +) / n * 100, at: s.date, limit: 10_080)
            suite.history.append("monitor.memory", minute.map(\.memory).reduce(0, +) / n * 100, at: s.date, limit: 10_080)
            minute = []; minuteStart = s.date
        }
        if minuteStart == nil { minuteStart = s.date }
        minute.append((cpu, m))
    }
    /// Averages into evenly spaced slots. A slot with no data is NaN, so charts show a gap.
    static func buckets(_ points: [HistoryStore.Point], from: Date, to: Date, count: Int) -> [Double] {
        let width = to.timeIntervalSince(from) / Double(count); var sum = [Double](repeating: 0, count: count), n = [Double](repeating: 0, count: count)
        for p in points { let i = Int(p.date.timeIntervalSince(from) / width); if sum.indices.contains(i) { sum[i] += p.value; n[i] += 1 } }
        return zip(sum, n).map { $1 == 0 ? .nan : $0 / $1 }
    }
    /// Heat and memory warnings arrive as events, so they work without sampling.
    func checkEvents() { let s = SystemSample(nil, source.read()); report(alerts.check(rules.filter { [.thermal, .memory].contains($0.metric) }, s, heaviest: nil, now: s.date)) }
    private func report(_ list: [AlertEngine.Alert]) { for a in list { suite.notices.post(.warning, a.title, detail: a.detail, alert: true) } }

    // MARK: Windows
    func toggleOverlay() -> Bool {
        if let overlay { overlay.close(); self.overlay = nil; model.overlayShown = false; suite.readings.detach("monitor.overlay"); return false }
        suite.readings.attach("monitor.overlay", always: true); model.overlayShown = true
        guard !suite.isIsolated else { overlay = NSPanel(); return true }
        let p = FloatingPanel.make(OverlayView(module: self).environment(suite), level: suite.settings.get("monitor.overlayAboveGames", false) ? .screenSaver : .floating, clickThrough: true)
        if let f = NSScreen.main?.visibleFrame { p.setFrameTopLeftPoint(.init(x: f.minX + 16, y: f.maxY - 12)) }
        p.orderFrontRegardless(); overlay = p
        return true
    }
    // MARK: Report
    func reportText(csv: Bool, now: Date = .now) -> String {
        let cpu = suite.history.points("monitor.cpu"), mem = suite.history.points("monitor.memory")
        if csv { return "time,cpu_percent,memory_pressure_percent\n" + zip(cpu, mem).map { "\($0.date.ISO8601Format()),\(String(format: "%.1f", $0.value)),\(String(format: "%.1f", $1.value))" }.joined(separator: "\n") + "\n" }
        var t = "# Performance report\n\n\(now.formatted(date: .long, time: .shortened))\n\n## Hardware\n\n"
        t += source.hardware().map { "- \($0.label): \($0.value ?? "Unavailable")\($0.note.map { " (\($0))" } ?? "")" }.joined(separator: "\n")
        t += "\n\n## Readings\n\n" + Self.widgetChoices.compactMap { suite.readings.values[$0.0] }.map { "- \($0.label): \($0.value ?? "Unavailable, \($0.unavailableReason ?? "no reading")")\($0.detail.map { " (\($0))" } ?? "")" }.joined(separator: "\n")
        t += "\n\n## Largest processes\n\n| Process | CPU | Memory |\n|---|---:|---:|\n"
        t += model.ranked(limit: 15).map { "| \($0.name) | \($0.cpu.map { Format.percent($0, digits: 1) } ?? "–") | \(Format.memory($0.memory)) |" }.joined(separator: "\n")
        if let peak = cpu.map(\.value).max() { t += "\n\n## Recorded history\n\n\(cpu.count) minutes, mean CPU \(String(format: "%.0f", cpu.map(\.value).reduce(0, +) / Double(cpu.count)))%, peak minute \(String(format: "%.0f", peak))%\n" }
        return t + "\n"
    }

    // MARK: Commands
    private func target(_ i: Inputs) throws -> RawProcess {
        guard let pid = i["pid"].flatMap({ Int32($0) }), let p = source.process(pid) else { throw Problem("That process has already ended") }
        if let s = i["started"].flatMap(Double.init), abs(p.started.timeIntervalSince1970 - s) > 0.01 { throw Problem("That process ended and its number was reused. Nothing was stopped.") }
        if let why = ProcessGuard.refusal(p) { throw Problem(why) }
        return p
    }
    private func quit(_ id: String, force: Bool) -> Command {
        Command(id, force ? "Force quit a process" : "Quit a process", subtitle: force ? "Ends it at once. Unsaved work is lost." : "Asks it to close normally",
                symbol: force ? "xmark.octagon" : "xmark.circle", module: "monitor", keywords: ["kill", "stop", "end"], inputs: [CommandInput("pid", "Process number", kind: .number), CommandInput("started", "Start time", optional: true)],
                effect: .irreversible, recovery: "Open it again.", preview: { [self] i in
            let p = try target(i), name = model.processes.first { $0.pid == p.pid }?.name ?? p.name
            return CommandPreview("\(force ? "Force quit" : "Quit") \(name)?", changes: [Change("\(name), process \(p.pid)", from: "Running, \(Format.memory(p.memory))", to: "Stopped", reversible: false)],
                                  warning: force ? "Unsaved work in \(name) will be lost. Workstation cannot tell whether there is any. Try Quit first." : nil, confirmLabel: force ? "Force quit" : "Quit")
        }) { [self] i in
            let p = try target(i); try source.signal(p, force: force)
            model.processes.removeAll { force && $0.pid == p.pid }
            return CommandResult(force ? "\(p.name) was stopped" : "Asked \(p.name) to quit")
        }
    }
    public var commands: [Command] {
        [quit("monitor.quit", force: false), quit("monitor.forceQuit", force: true),
         Command("monitor.open", "Open Monitor", subtitle: "CPU, memory and processes", symbol: "waveform.path.ecg", module: "monitor", keywords: ["activity", "cpu", "memory", "ram"], effect: .opensInterface) { [suite] _ in suite.openModule("monitor"); return CommandResult("Monitor opened") },
         Command("monitor.toggleOverlay", "Show or hide the readings overlay", subtitle: "A small panel that stays on top and ignores clicks", symbol: "rectangle.on.rectangle", module: "monitor", keywords: ["hud", "float", "game"], effect: .opensInterface, recovery: "Run it again to hide the overlay.") { [self] _ in CommandResult(toggleOverlay() ? "Overlay shown" : "Overlay hidden") },
         Command("monitor.export", "Export a performance report", subtitle: "Hardware, readings, processes and history", symbol: "square.and.arrow.up", module: "monitor", keywords: ["save", "csv"],
                 inputs: [CommandInput("folder", "Save in", kind: .folder), CommandInput("format", "Format", kind: .choice(["Report", "History as CSV"]), optional: true)], effect: .writesFiles, recovery: "Delete the file.") { [self] i in
             let csv = i["format"] == "History as CSV"
             if csv, suite.history.points("monitor.cpu").isEmpty { throw Problem("No history yet. It builds up while Monitor is open, or with continuous monitoring on.") }
             let stamp = Date.now.formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)", timeZone: .current, calendar: .current))
             let url = URL(filePath: i["folder"]!).appending(path: "Performance \(stamp).\(csv ? "csv" : "md")")
             try Data(reportText(csv: csv).utf8).write(to: url, options: .withoutOverwriting)
             return CommandResult("Report saved", detail: url.path, copyable: url.path)
         },
         Command("monitor.checkResponsive", "Find apps that are not responding", subtitle: "Asks each open app for a reply and waits one second", symbol: "hourglass", module: "monitor", keywords: ["hang", "frozen", "beachball"], permissions: [.accessibility]) { [suite] _ in
             let stuck = suite.isIsolated ? [] : await Responsiveness.unresponsive()
             return CommandResult(stuck.isEmpty ? "Every open app answered" : "Not responding: \(stuck.joined(separator: ", "))")
         },
         Command("monitor.startupItems", "Count startup items", subtitle: "Launch agents and daemons from installed software", symbol: "power", module: "monitor", keywords: ["launch", "login"]) { [suite] _ in
             let items = suite.isIsolated ? [] : StartupItem.scan(StartupItem.folders)
             return CommandResult("\(items.count) startup items", detail: items.map(\.label).joined(separator: ", "))
         }]
    }
    public var controls: [SettingControl] {
        let settings = suite.settings
        return [SettingControl("monitor.interval", "Monitoring interval", choices: { Self.intervals.map { (String(Int($0)), "Every \(Int($0)) s") } },
                               read: { String(Int(settings.get("monitor.interval", 2.0))) },
                               write: { guard let v = Double($0), (1...300).contains(v) else { throw Problem("Choose between 1 and 300 seconds") }; settings.set("monitor.interval", v) })]
    }
    public func search(_ query: String) async -> [SearchHit] {
        guard query.count > 2 else { return [] }
        return model.processes.compactMap { p in
            let s = Fuzzy.score(query, p.name); guard s > 0.6, p.kind != .system else { return nil }
            return SearchHit(id: "process.\(p.pid)", title: "Quit \(p.name)", subtitle: "\(Format.memory(p.memory)), process \(p.pid)", symbol: "xmark.circle", group: "Processes", score: s * 0.6,
                             command: "monitor.quit", inputs: ["pid": "\(p.pid)", "started": "\(p.started.timeIntervalSince1970)"])
        }
    }
    public func makeView() -> AnyView { AnyView(MonitorPage(module: self)) }
}

/// An app that cannot answer an accessibility request within a second is hung or very busy.
enum Responsiveness {
    @MainActor static func unresponsive() async -> [String] {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != getpid() }.map { ($0.processIdentifier, $0.localizedName ?? "App") }
        return await Task.detached { apps.filter { !answers($0.0) }.map(\.1) }.value
    }
    static func answers(_ pid: pid_t) -> Bool {
        let e = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(e, 1)
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &v) != .cannotComplete
    }
}

@MainActor enum FloatingPanel {
    static func make(_ view: some View, level: NSWindow.Level = .floating, clickThrough: Bool = false) -> NSPanel {
        let host = NSHostingView(rootView: view); host.sizingOptions = [.intrinsicContentSize]
        let p = NSPanel(contentRect: .init(origin: .zero, size: host.fittingSize), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.contentView = host; p.level = level; p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true; p.ignoresMouseEvents = clickThrough
        p.hidesOnDeactivate = false; p.isReleasedWhenClosed = false; p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        return p
    }
}
