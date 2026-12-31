import AppKit
import IOKit
import IOKit.ps
import SwiftUI
import WSCore

// MARK: State

public struct PowerAdapter: Equatable, Sendable { public var watts: Int?, volts: Double?, amps: Double?, name: String?, maker: String?, wireless = false }

public struct PowerState: Equatable, Sendable {
    public var hasBattery = false, onAC = false, charging = false, full = false, lowPowerMode = false
    /// 0...1
    public var level: Double?
    public var volts: Double?, amps: Double?, celsius: Double?, cycles: Int?, ratedCycles: Int?
    /// mAh
    public var designCapacity: Double?, fullCapacity: Double?
    public var minutesToEmpty: Int?, minutesToFull: Int?
    public var adapter: PowerAdapter?
    /// Undocumented telemetry. Present on current Apple silicon laptops.
    public var systemWatts: Double?
    public var lidClosed: Bool?, externalDisplays = 0

    /// Positive while charging, negative while discharging.
    public var batteryWatts: Double? { if let volts, let amps { volts * amps } else { nil } }
    public var chargeWatts: Double? { batteryWatts.flatMap { $0 > 0.05 ? $0 : nil } }
    public var dischargeWatts: Double? { batteryWatts.flatMap { $0 < -0.05 ? -$0 : nil } }
    /// Measured capacity against design. The System Settings figure is smoothed and can be higher.
    public var health: Double? { if let f = fullCapacity, let d = designCapacity, d > 0 { f / d } else { nil } }
    /// Runtime from the present draw, separate from the macOS estimate.
    public var estimatedMinutes: Int? {
        guard let w = dischargeWatts, let f = fullCapacity, let l = level, let v = volts, w > 0.2 else { return nil }
        return Int(f / 1000 * v * l / w * 60)
    }
    public var isDocked: Bool { onAC && externalDisplays > 0 }

    /// `battery` is AppleSmartBattery, `source` the public power source description.
    static func parse(battery b: [String: Any], source: [String: Any]?, onAC: Bool, adapter a: [String: Any]?) -> PowerState {
        func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
        func signed(_ v: Any?) -> Double? { (v as? NSNumber).map { Double($0.int64Value) } }
        func minutes(_ v: Any?) -> Int? { (v as? NSNumber)?.intValue }
        var s = PowerState(); s.onAC = onAC
        s.hasBattery = (b["BatteryInstalled"] as? Bool ?? false) || source != nil
        s.charging = b["IsCharging"] as? Bool ?? source?[kIOPSIsChargingKey] as? Bool ?? false
        s.full = b["FullyCharged"] as? Bool ?? source?[kIOPSIsChargedKey] as? Bool ?? false
        if let c = num(source?[kIOPSCurrentCapacityKey] ?? b["CurrentCapacity"]), let m = num(source?[kIOPSMaxCapacityKey] ?? b["MaxCapacity"]), m > 0 { s.level = c / m }
        s.volts = num(b["Voltage"]).map { $0 / 1000 }; s.amps = signed(b["Amperage"]).map { $0 / 1000 }
        // Tenths of a kelvin.
        s.celsius = num(b["Temperature"]).map { $0 / 10 - 273.15 }.flatMap { (-30...100).contains($0) ? $0 : nil }
        s.cycles = num(b["CycleCount"]).map { Int($0) }; s.ratedCycles = num(b["DesignCycleCount9C"]).map { Int($0) }
        s.designCapacity = num(b["DesignCapacity"]); s.fullCapacity = num(b["NominalChargeCapacity"] ?? b["AppleRawMaxCapacity"])
        if !onAC { s.minutesToEmpty = minutes(source?[kIOPSTimeToEmptyKey]).flatMap { $0 > 0 ? $0 : nil } }
        if s.charging { s.minutesToFull = minutes(source?[kIOPSTimeToFullChargeKey]).flatMap { $0 > 0 ? $0 : nil } }
        if onAC, let a {
            s.adapter = .init(watts: num(a["Watts"]).map { Int($0) }, volts: num(a["AdapterVoltage"]).map { $0 / 1000 }, amps: num(a["Current"]).map { $0 / 1000 },
                              name: a["Name"] as? String ?? a["Description"] as? String, maker: a["Manufacturer"] as? String, wireless: a["IsWireless"] as? Bool ?? false)
        }
        s.systemWatts = num((b["PowerTelemetryData"] as? [String: Any])?["SystemLoad"]).flatMap { $0 > 0 && $0 < 300_000 ? $0 / 1000 : nil }
        return s
    }
}

protocol PowerSource: Sendable { func read() -> PowerState; func sleepLog() async throws -> [SleepEvent]; func maximumCapacity() async -> String? }

struct LivePower: PowerSource {
    static let keys = ["BatteryInstalled", "IsCharging", "FullyCharged", "CurrentCapacity", "MaxCapacity", "Voltage", "Amperage", "Temperature", "CycleCount", "DesignCycleCount9C", "DesignCapacity", "NominalChargeCapacity", "AppleRawMaxCapacity", "PowerTelemetryData"]
    func read() -> PowerState {
        let blob = IOPSCopyPowerSourcesInfo().takeRetainedValue(), list = IOPSCopyPowerSourcesList(blob).takeRetainedValue() as [CFTypeRef]
        let source = list.compactMap { IOPSGetPowerSourceDescription(blob, $0)?.takeUnretainedValue() as? [String: Any] }.first { $0[kIOPSTypeKey] as? String == kIOPSInternalBatteryType }
        let onAC = (IOPSGetProvidingPowerSourceType(blob).takeUnretainedValue() as String) == kIOPMACPowerKey
        var s = PowerState.parse(battery: Registry.all("AppleSmartBattery", Self.keys).first ?? [:], source: source, onAC: onAC, adapter: IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any])
        s.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        s.lidClosed = Registry.all("IOPMrootDomain", ["AppleClamshellState"]).first?["AppleClamshellState"] as? Bool
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        if CGGetOnlineDisplayList(16, &ids, &n) == .success { s.externalDisplays = ids.prefix(Int(n)).filter { CGDisplayIsBuiltin($0) == 0 }.count }
        return s
    }
    func sleepLog() async throws -> [SleepEvent] {
        let found = Collected()
        _ = try await Tool.run("/usr/bin/pmset", ["-g", "log"], timeout: 20) { if let e = SleepEvent($0) { found.add(e) } }
        return found.all
    }
    func maximumCapacity() async -> String? {
        guard let out = try? await Tool.run("/usr/sbin/system_profiler", ["SPPowerDataType", "-json"], timeout: 15).out else { return nil }
        return Self.capacity(Data(out.utf8))
    }
    static func capacity(_ json: Data) -> String? {
        let items = (try? JSONSerialization.jsonObject(with: json) as? [String: Any])?["SPPowerDataType"] as? [[String: Any]]
        let health = items?.lazy.compactMap { $0["sppower_battery_health_info"] as? [String: Any] }.first
        return health?["sppower_battery_health_maximum_capacity"] as? String
    }
    private final class Collected: @unchecked Sendable { private let l = NSLock(); private var e: [SleepEvent] = []; func add(_ x: SleepEvent) { l.withLock { e.append(x) } }; var all: [SleepEvent] { l.withLock { e } } }
}

final class SimulatedPower: PowerSource, @unchecked Sendable {
    var state: PowerState = {
        var s = PowerState(); s.hasBattery = true; s.level = 0.72; s.volts = 12.4; s.amps = -0.71; s.celsius = 30.4; s.cycles = 132; s.ratedCycles = 1000
        s.designCapacity = 4629; s.fullCapacity = 4549; s.minutesToEmpty = 402; s.systemWatts = 8.8; s.lidClosed = false; return s
    }()
    var log = [SleepEvent]()
    func read() -> PowerState { state }
    func sleepLog() -> [SleepEvent] { log }
    func maximumCapacity() -> String? { "98%" }
}

// MARK: Sleep history

public struct SleepEvent: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable { case sleep = "Sleep", wake = "Wake", darkWake = "DarkWake"
        var title: String { switch self { case .sleep: "Went to sleep"; case .wake: "Woke up"; case .darkWake: "Woke briefly, screen off" } } }
    public var id: String { "\(date.timeIntervalSince1970)\(kind.rawValue)" }
    public let date: Date, kind: Kind, reason: String, charge: Int?, onBattery: Bool, seconds: Int?

    private nonisolated(unsafe) static let line = #/^(\d{4})-(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d) ([+-])(\d\d)(\d\d) (Sleep|Wake|DarkWake)\s{2,}(.*)$/#
    /// One line of `pmset -g log`. Nil for everything that is not a sleep or wake.
    init?(_ text: String) {
        guard text.count > 40, let m = try? Self.line.wholeMatch(in: text), let kind = Kind(rawValue: String(m.10)) else { return nil }
        var c = DateComponents(); (c.year, c.month, c.day, c.hour, c.minute, c.second) = (Int(m.1), Int(m.2), Int(m.3), Int(m.4), Int(m.5), Int(m.6))
        c.timeZone = TimeZone(secondsFromGMT: (m.7 == "-" ? -1 : 1) * (Int(m.8)! * 3600 + Int(m.9)! * 60))
        guard let d = Calendar(identifier: .gregorian).date(from: c) else { return nil }
        let body = String(m.11)
        date = d; self.kind = kind; onBattery = body.range(of: "Using BATT", options: .caseInsensitive) != nil
        charge = body.firstMatch(of: #/\(Charge:\s*(\d+)%?\)/#).flatMap { Int($0.1) }
        seconds = body.firstMatch(of: #/(\d+) secs/#).flatMap { Int($0.1) }
        let cause = body.components(separatedBy: "due to ").dropFirst().joined(separator: "due to ")
        reason = (cause.isEmpty ? body : cause).components(separatedBy: ":TCPKeepAlive")[0].components(separatedBy: " Using ")[0].trimmingCharacters(in: .init(charactersIn: " '"))
    }
    /// Plain words for the common causes. Anything else keeps the text macOS logged.
    public var cause: String {
        let r = reason.lowercased()
        let table = [("hid activity", "Keyboard, mouse or trackpad"), ("useractivity", "Keyboard, mouse or trackpad"), ("clamshell", "Lid closed"), ("lid", "Lid opened"), ("usb-c_plug", "Cable plugged or unplugged"), ("acattach", "Power adapter"), ("ac attach", "Power adapter"),
                     ("notification", "Notification"), ("maintenance", "Scheduled maintenance"), ("sleep service", "Scheduled maintenance"), ("sleepservice", "Scheduled maintenance"), ("rtc", "Scheduled wake"), ("idle sleep", "No activity"), ("software sleep", "Sleep was requested"), ("low power", "Battery very low"), ("wifi", "Wi-Fi"), ("bluetooth", "Bluetooth")]
        return table.first { r.contains($0.0) }?.1 ?? (reason.isEmpty ? "Not recorded" : String(reason.prefix(80)))
    }
}
struct WakeAnalysis: Equatable {
    var wakes = 0, briefWakes = 0, asleep: TimeInterval = 0, batteryUsed = 0, causes: [String] = [], counts: [String: Int] = [:]
    init(_ events: [SleepEvent]) {
        var slept: SleepEvent?
        for e in events.sorted(by: { $0.date < $1.date }) {
            if e.kind == .sleep { if slept == nil { slept = e }; continue }
            if e.kind == .wake { wakes += 1 } else { briefWakes += 1 }
            counts[e.cause, default: 0] += 1
            if let s = slept {
                asleep += e.date.timeIntervalSince(s.date)
                if let a = s.charge, let b = e.charge, s.onBattery, e.onBattery, a > b { batteryUsed += a - b }
                slept = nil
            }
        }
        causes = counts.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key)
    }
}

// MARK: Trends

enum BatteryTrend {
    /// Percentage points per year, from daily readings. Needs two weeks of data to mean anything.
    static func perYear(_ p: [HistoryStore.Point]) -> Double? {
        guard let a = p.first?.date, let b = p.last?.date, p.count >= 5, b.timeIntervalSince(a) >= 14 * 86_400 else { return nil }
        let x = p.map { $0.date.timeIntervalSince(a) / 31_557_600 }, y = p.map(\.value), n = Double(p.count)
        let mx = x.reduce(0, +) / n, my = y.reduce(0, +) / n, d = x.reduce(0) { $0 + pow($1 - mx, 2) }
        return d > 0 ? zip(x, y).reduce(0) { $0 + ($1.0 - mx) * ($1.1 - my) } / d : nil
    }
}
/// Fires when the level crosses a line, not while it stays past it.
struct ChargeAlerts {
    private var last: PowerState?
    mutating func check(_ s: PowerState, high: Int, low: Int) -> String? {
        defer { last = s }
        guard let p = last?.level.map({ Int(($0 * 100).rounded()) }), let n = s.level.map({ Int(($0 * 100).rounded()) }) else { return nil }
        if s.onAC, p < high, n >= high { return "Battery reached \(n)%. You can unplug it." }
        if !s.onAC, p > low, n <= low { return "Battery is at \(n)%. Plug in soon." }
        return nil
    }
}

/// Enters a profile while a condition holds and restores it afterwards.
@MainActor final class ProfileHold {
    let suite: Suite; private(set) var session: String?, mode: String?
    init(_ suite: Suite) { self.suite = suite }
    func set(_ id: String?) async {
        guard id != mode else { return }
        if let session { self.session = nil; mode = nil; await suite.modes.restore(session) }
        guard let id, let m = SystemProfiles.find(id, in: suite) else { return }
        // Someone else already turned it on. Leave it to them.
        guard !suite.modes.sessions.contains(where: { $0.mode == id }) else { return }
        mode = id
        await suite.modes.activate(await suite.modes.plan(m))
        session = suite.modes.sessions.last { $0.mode == id }?.id
    }
}

// MARK: Module

@MainActor @Observable public final class PowerModel {
    public internal(set) var state = PowerState()
    var log: [SleepEvent] = []
    var logError: String?
    var officialHealth: String?
}

public struct WakePreset: Codable, Identifiable, Equatable, Sendable { public var id: String { name }; public var name: String, minutes: Int?, display: Bool }

@MainActor
public final class PowerModule: WorkstationModule {
    public static let info = ModuleInfo("power", "Battery and power", group: .system, symbol: "battery.75percent", summary: "Battery, charger, wake sessions and sleep history",
                                        background: "Listens for power changes and stores one battery point a minute at most.")
    public let scope = ModuleScope(), model = PowerModel()
    let suite: Suite, source: PowerSource, hold: ProfileHold
    private var alerts = ChargeAlerts(), lastRecord: (Date, Bool)?, modeWake: UUID?, manualWake: UUID?, automation: Task<Void, Never>?
    public convenience init(suite: Suite) { self.init(suite: suite, source: suite.isIsolated ? SimulatedPower() : LivePower()) }
    init(suite: Suite, source: PowerSource) { self.suite = suite; self.source = source; hold = ProfileHold(suite) }

    static let standardPresets = [WakePreset(name: "30 minutes", minutes: 30, display: false), .init(name: "1 hour", minutes: 60, display: false), .init(name: "2 hours", minutes: 120, display: false), .init(name: "2 hours, screen on", minutes: 120, display: true), .init(name: "Until stopped", minutes: nil, display: false)]
    var presets: [WakePreset] { get { suite.settings.get("power.presets", Self.standardPresets) } set { suite.settings.set("power.presets", newValue) } }

    public func activate() {
        if !suite.isIsolated {
            let context = Unmanaged.passRetained(Weak(self))
            if let src = IOPSNotificationCreateRunLoopSource({ p in
                let box = Unmanaged<Weak>.fromOpaque(p!).takeUnretainedValue()
                MainActor.assumeIsolated { box.module?.refresh() }
            }, context.toOpaque())?.takeRetainedValue() {
                CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
                scope.hold { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes); context.release() }
            } else { context.release() }
        }
        scope.observe(.NSProcessInfoPowerStateDidChange) { [weak self] _ in self?.refresh() }
        scope.observe(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in self?.refresh() }
        refresh()
    }
    public func deactivate() { automation?.cancel(); [modeWake, manualWake].compactMap { $0 }.forEach(suite.wake.stop); modeWake = nil; manualWake = nil }
    private final class Weak { weak var module: PowerModule?; init(_ m: PowerModule) { module = m } }

    func refresh(now: Date = .now) {
        let s = source.read(); model.state = s
        suite.readings.publish(Self.reading(s, now: now))
        record(s, now)
        if suite.settings.get("power.alerts", false), let text = alerts.check(s, high: suite.settings.get("power.alert.high", 80), low: suite.settings.get("power.alert.low", 20)) {
            suite.notices.post(.info, text, alert: true)
        }
        let wanted = Self.automaticProfile(s, saver: suite.settings.get("power.auto.saver", false), below: suite.settings.get("power.auto.below", 30), docked: suite.settings.get("power.auto.docked", false))
        if wanted != hold.mode { let before = automation; automation = Task { await before?.value; guard !Task.isCancelled else { return }; await hold.set(wanted) } }
    }
    func settle() async { await automation?.value }
    nonisolated static func automaticProfile(_ s: PowerState, saver: Bool, below: Int, docked: Bool) -> String? {
        if saver, s.lowPowerMode || (!s.onAC && s.level.map { $0 * 100 <= Double(below) } ?? false) { return "portable" }
        return docked && s.isDocked ? "docked" : nil
    }
    static func reading(_ s: PowerState, now: Date) -> Reading {
        guard s.hasBattery else { return Reading("power", module: "power", label: "Power", value: s.onAC ? "Adapter" : nil, detail: "No battery", sampledAt: now, unavailableReason: "No power source reported") }
        let detail = s.charging ? "Charging\(s.adapter?.watts.map { ", \($0) W adapter" } ?? "")" : s.onAC ? s.full ? "Charged, on adapter" : "On adapter, not charging"
            : s.minutesToEmpty.map { "On battery, \(duration($0)) left" } ?? "On battery"
        return Reading("power", module: "power", label: "Power", value: s.level.map { Format.percent($0) }, detail: detail, fraction: s.level, sampledAt: now, unavailableReason: "The battery did not answer")
    }
    nonisolated static func duration(_ minutes: Int) -> String { minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) min" : "\(minutes) min" }
    private func record(_ s: PowerState, _ now: Date) {
        guard let level = s.level, lastRecord.map({ now.timeIntervalSince($0.0) >= 60 || $0.1 != s.onAC }) ?? true else { return }
        lastRecord = (now, s.onAC)
        suite.history.append("power.level", level * 100, at: now)
        if let w = s.batteryWatts { suite.history.append("power.battery", w, at: now) }
        if let w = s.systemWatts ?? s.dischargeWatts { suite.history.append("power.system", w, at: now) }
        if let h = s.health, now.timeIntervalSince(suite.history.points("power.health").last?.date ?? .distantPast) >= 86_400 { suite.history.append("power.health", h * 100, at: now) }
    }

    func startWake(minutes: Int?, display: Bool) throws {
        // Replace only our own timed session. Modes and other tools keep theirs.
        if let manualWake { suite.wake.stop(manualWake) }
        manualWake = try suite.wake.start("Keep awake", seconds: minutes.map { Double($0) * 60 }, displayToo: display)
    }
    private func loadLog() async throws {
        do { model.log = try await source.sleepLog(); model.logError = nil } catch { model.logError = error.localizedDescription; throw error }
    }

    public var commands: [Command] {
        [Command("power.wake", "Keep this Mac awake", subtitle: "For a set time, then sleep works normally again", symbol: "cup.and.saucer", module: "power", keywords: ["caffeinate", "awake", "sleep", "prevent"],
                 inputs: [CommandInput("minutes", "Minutes, or 0 until stopped", kind: .number, placeholder: "60"), CommandInput("display", "Screen", kind: .choice(["Can turn off", "Stays on"]), optional: true)], effect: .changesSetting, recovery: "Run Let this Mac sleep.") { [self] i in
             guard let m = Int(i["minutes"] ?? ""), (0...10_080).contains(m) else { throw Problem("Enter minutes between 0 and 10080") }
             try startWake(minutes: m == 0 ? nil : m, display: i["display"] == "Stays on")
             return CommandResult(m == 0 ? "Awake until you stop it" : "Awake for \(Self.duration(m))", detail: "Closing the lid still sleeps a MacBook without an external display.")
         },
         Command("power.wakeStop", "Let this Mac sleep", subtitle: "Ends every wake session Workstation started", symbol: "moon", module: "power", keywords: ["caffeinate", "cancel"], effect: .changesSetting, recovery: "Start a new wake session.",
                 availability: { [suite] in suite.wake.sessions.isEmpty ? .unavailable("No wake session is running") : .available }) { [self] _ in suite.wake.stopAll(); modeWake = nil; return CommandResult("Wake session ended") },
         Command("power.status", "Battery status", symbol: "battery.75percent", module: "power", keywords: ["charge", "health", "cycles"]) { [self] _ in
             refresh(); let r = Self.reading(model.state, now: .now)
             return CommandResult(r.value.map { "Battery \($0)" } ?? r.unavailableReason!, detail: r.detail)
         },
         Command("power.sleepHistory", "Show sleep and wake history", subtitle: "Reads the power log macOS already keeps", symbol: "bed.double", module: "power", keywords: ["wake", "reason"]) { [self] _ in
             try await loadLog(); let a = WakeAnalysis(model.log)
             return CommandResult("\(a.wakes) wakes, \(a.briefWakes) brief wakes", detail: a.causes.first.map { "Most often: \($0)" })
         }]
    }
    public var controls: [SettingControl] {
        [SettingControl("power.wakeSession", "Keep awake", choices: { [("off", "Off"), ("system", "Mac awake, screen can turn off"), ("display", "Mac and screen awake")] },
                        read: { [self] in suite.wake.sessions.first { $0.id == modeWake }.map { $0.displayToo ? "display" : "system" } ?? "off" },
                        write: { [self] v in
                            guard ["off", "system", "display"].contains(v) else { throw Problem("Unknown wake setting") }
                            if let modeWake { suite.wake.stop(modeWake) }; modeWake = nil
                            if v != "off" { modeWake = try suite.wake.start("Mode", seconds: nil, displayToo: v == "display") }
                        })]
    }
    public func makeView() -> AnyView { AnyView(PowerPage(module: self)) }
}
