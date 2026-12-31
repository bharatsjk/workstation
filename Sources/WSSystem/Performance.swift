import AppKit
import Foundation
import Metal
import SwiftUI
import WSCore

// MARK: Profiles

/// Performance profiles built only from settings this group can read and restore. The app may replace them with richer modes of the same id.
public enum SystemProfiles {
    private static func set(_ control: String, _ value: String, _ label: String, optIn: Bool = false) -> ModeAction { ModeAction(control, label, .set(control: control, value: value), optIn: optIn) }
    public static let all: [ModeDefinition] = [
        .init(id: "gaming", name: "Gaming", symbol: "gamecontroller", summary: "Fewer background reads, screen stays on, other displays dimmed",
              actions: [set("monitor.interval", "5", "Read sensors less often"), set("power.wakeSession", "display", "Keep the screen on"), set("display.dim.secondary", "0.6", "Dim other displays")]),
        .init(id: "development", name: "Development", symbol: "hammer", summary: "Long builds are not cut off by sleep",
              actions: [set("power.wakeSession", "system", "Keep the Mac awake"), set("monitor.interval", "2", "Read sensors every 2 seconds")]),
        .init(id: "intelligence", name: "Intelligence", symbol: "cpu", summary: "Keeps the Mac awake for local models",
              actions: [set("power.wakeSession", "system", "Keep the Mac awake"), set("monitor.interval", "5", "Read sensors less often")]),
        .init(id: "productivity", name: "Productivity", symbol: "tray.full", summary: "Normal sleep, light monitoring",
              actions: [set("power.wakeSession", "off", "Allow normal sleep"), set("monitor.interval", "5", "Read sensors less often")]),
        .init(id: "focus", name: "Focus", symbol: "circle.circle", summary: "Fifty minutes with other displays dimmed",
              actions: [set("display.dim.secondary", "0.35", "Dim other displays"), set("monitor.interval", "10", "Read sensors less often")], minutes: 50),
        .init(id: "portable", name: "Portable", symbol: "battery.50percent", summary: "Least background work, normal sleep",
              actions: [set("monitor.interval", "30", "Read sensors every 30 seconds"), set("power.wakeSession", "off", "Allow normal sleep")]),
        .init(id: "docked", name: "Docked", symbol: "display.2", summary: "Desk display settings",
              actions: [set("display.dim.secondary", "1", "Other displays at full brightness"), set("monitor.interval", "2", "Read sensors every 2 seconds")]),
    ]
    /// Modes defined by the app win.
    @MainActor public static func available(in suite: Suite) -> [ModeDefinition] { let known = suite.modes.all; return known + all.filter { p in !known.contains { $0.id == p.id } } }
    @MainActor static func find(_ key: String, in suite: Suite) -> ModeDefinition? { available(in: suite).first { $0.id == key || $0.name.caseInsensitiveCompare(key) == .orderedSame } }
}

// MARK: Benchmarks

public struct Benchmark: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID(), date = Date.now, label = "", onBattery = false, heat = ""
    /// Millions of steps a second for CPU and GPU, GB/s for memory, MB/s for disk.
    public var single: Double?, multi: Double?, memory: Double?, gpu: Double?, diskWrite: Double?, diskRead: Double?
    static let metrics: [(String, String, KeyPath<Benchmark, Double?> & Sendable)] = [
        ("CPU, one core", "M steps/s", \.single), ("CPU, all cores", "M steps/s", \.multi), ("Memory copy", "GB/s", \.memory), ("GPU compute", "M steps/s", \.gpu), ("Disk write", "MB/s", \.diskWrite), ("Disk read", "MB/s", \.diskRead)]
    struct Delta: Equatable { let name: String, unit: String, before: Double, after: Double; var change: Double { after / before - 1 }
        /// Short runs vary by a few percent on their own.
        var isMeaningful: Bool { abs(change) >= 0.05 } }
    static func compare(_ a: Benchmark, _ b: Benchmark) -> [Delta] {
        metrics.compactMap { n, u, k in if let x = a[keyPath: k], let y = b[keyPath: k], x > 0 { Delta(name: n, unit: u, before: x, after: y) } else { nil } }
    }

    /// Runs off the main thread. `seconds` is the time given to each CPU and memory part.
    static func measure(seconds: Double, megabytes: Int, folder: URL) async throws -> Benchmark {
        var b = Benchmark()
        b.heat = ProcessInfo.processInfo.thermalState.word
        try Task.checkCancellation(); b.single = spin(seconds) / 1e6
        try Task.checkCancellation()
        let n = ProcessInfo.processInfo.activeProcessorCount, sums = Sums()
        DispatchQueue.concurrentPerform(iterations: n) { _ in sums.add(spin(seconds)) }
        b.multi = sums.total / 1e6
        try Task.checkCancellation(); b.memory = copyRate(seconds)
        try Task.checkCancellation(); b.gpu = gpuRate()
        try Task.checkCancellation(); (b.diskWrite, b.diskRead) = try disk(folder, megabytes: megabytes)
        return b
    }
    private final class Sums: @unchecked Sendable { private let l = NSLock(); private(set) var total = 0.0; func add(_ v: Double) { l.withLock { total += v } } }
    private static func spin(_ seconds: Double) -> Double {
        let start = ContinuousClock.now, end = start + .seconds(seconds); var x: UInt64 = 0x9E3779B97F4A7C15, f = 1.0, steps = 0
        repeat { for _ in 0..<20_000 { x ^= x << 13; x ^= x >> 7; x ^= x << 17; f = f * 0.999_999 + Double(x & 255) }; steps += 20_000 } while ContinuousClock.now < end
        withExtendedLifetime(f) {}
        return Double(steps) / ((ContinuousClock.now - start) / .seconds(1)) * (f.isNaN ? 0 : 1)
    }
    private static func copyRate(_ seconds: Double) -> Double {
        let n = 32 << 20, a = UnsafeMutableRawPointer.allocate(byteCount: n, alignment: 16_384), b = UnsafeMutableRawPointer.allocate(byteCount: n, alignment: 16_384)
        defer { a.deallocate(); b.deallocate() }
        memset(a, 1, n); memset(b, 2, n)
        let start = ContinuousClock.now, end = start + .seconds(seconds); var copies = 0
        repeat { memcpy(copies % 2 == 0 ? a : b, copies % 2 == 0 ? b : a, n); copies += 1 } while ContinuousClock.now < end
        return Double(copies * n) / ((ContinuousClock.now - start) / .seconds(1)) / 1e9
    }
    private static func gpuRate() -> Double? {
        let code = "#include <metal_stdlib>\nusing namespace metal; kernel void k(device float *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { float x = i; for (int n = 0; n < 512; n++) x = fma(x, 0.9999f, 1.0f); o[i] = x; }"
        let count = 1 << 20
        guard let d = MTLCreateSystemDefaultDevice(), let f = try? d.makeLibrary(source: code, options: nil).makeFunction(name: "k"), let p = try? d.makeComputePipelineState(function: f),
              let q = d.makeCommandQueue(), let buffer = d.makeBuffer(length: count * 4, options: .storageModePrivate) else { return nil }
        var best = 0.0
        for _ in 0..<4 {
            guard let c = q.makeCommandBuffer(), let e = c.makeComputeCommandEncoder() else { return nil }
            e.setComputePipelineState(p); e.setBuffer(buffer, offset: 0, index: 0)
            e.dispatchThreads(.init(width: count, height: 1, depth: 1), threadsPerThreadgroup: .init(width: p.threadExecutionWidth, height: 1, depth: 1)); e.endEncoding()
            c.commit(); c.waitUntilCompleted()
            let t = c.gpuEndTime - c.gpuStartTime; if c.status == .completed, t > 0 { best = max(best, Double(count) * 512 / t / 1e6) }
        }
        return best > 0 ? best : nil
    }
    /// Uses one temporary file, bypasses the file cache, and always removes the file.
    private static func disk(_ folder: URL, megabytes: Int) throws -> (Double, Double) {
        let url = folder.appending(path: ".workstation-benchmark-\(UUID().uuidString)")
        let free = try folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
        guard free > megabytes << 21 else { throw Problem("Not enough free space for the disk test") }
        let fd = open(url.path, O_CREAT | O_EXCL | O_RDWR, 0o600)
        guard fd >= 0 else { throw Problem("Cannot write to \(folder.lastPathComponent)") }
        defer { close(fd); unlink(url.path) }
        _ = fcntl(fd, F_NOCACHE, 1)
        let chunk = 4 << 20, n = max(1, megabytes / 4), p = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16_384); defer { p.deallocate() }
        arc4random_buf(p, chunk)
        func time(_ body: () throws -> Void) rethrows -> Double { let s = ContinuousClock.now; try body(); return Double(n * chunk) / ((ContinuousClock.now - s) / .seconds(1)) / 1e6 }
        let w = try time { for _ in 0..<n { try Task.checkCancellation(); guard write(fd, p, chunk) == chunk else { throw Problem("The disk test could not finish writing") } }; _ = fcntl(fd, F_FULLFSYNC) }
        lseek(fd, 0, SEEK_SET)
        return (w, try time { for _ in 0..<n { try Task.checkCancellation(); guard read(fd, p, chunk) == chunk else { throw Problem("The disk test could not read its file") } } })
    }
}

// MARK: Apps

public struct AppInfo: Identifiable, Equatable, Sendable { public var id: Int32 { pid }; public var pid: Int32, bundleID: String?, name: String, regular: Bool, hidden: Bool, active: Bool }
@MainActor protocol AppSource { func running() -> [AppInfo]; func hide(_ pid: Int32) -> Bool }
struct LiveApps: AppSource {
    func running() -> [AppInfo] { NSWorkspace.shared.runningApplications.filter { $0.activationPolicy != .prohibited && $0.processIdentifier != getpid() }.map { .init(pid: $0.processIdentifier, bundleID: $0.bundleIdentifier, name: $0.localizedName ?? "App", regular: $0.activationPolicy == .regular, hidden: $0.isHidden, active: $0.isActive) } }
    func hide(_ pid: Int32) -> Bool { NSRunningApplication(processIdentifier: pid)?.hide() ?? false }
}
final class SimulatedApps: AppSource {
    var apps: [AppInfo] = [.init(pid: 501, bundleID: "example.editor", name: "Example Editor", regular: true, hidden: false, active: true), .init(pid: 502, bundleID: "example.browser", name: "Example Browser", regular: true, hidden: false, active: false), .init(pid: 504, bundleID: "example.music", name: "Example Music", regular: true, hidden: false, active: false), .init(pid: 507, bundleID: "example.sync", name: "Example Sync", regular: false, hidden: false, active: false)]
    func running() -> [AppInfo] { apps }
    func hide(_ pid: Int32) -> Bool { guard let i = apps.firstIndex(where: { $0.pid == pid }) else { return false }; apps[i].hidden = true; return true }
}
/// When each app was last in front. Starts counting when the module turns on, and costs nothing between switches.
struct IdleTracker {
    private var last: [Int32: Date] = [:]; let began: Date
    private var front: Int32?
    init(began: Date) { self.began = began }
    mutating func activated(_ pid: Int32, at now: Date) { if let front { last[front] = now }; front = pid; last[pid] = now }
    mutating func ended(_ pid: Int32) { last[pid] = nil; if front == pid { front = nil } }
    func idle(_ a: AppInfo, now: Date) -> TimeInterval { a.active || a.pid == front ? 0 : now.timeIntervalSince(last[a.pid] ?? began) }
}

// MARK: Scheduled sleep, restart and shutdown

public enum EndAction: String, Codable, CaseIterable, Sendable { case sleep = "Sleep", restart = "Restart", shutdown = "Shut down" }
public struct ScheduledEnd: Equatable, Sendable { public let action: EndAction, date: Date }
protocol EndActor: Sendable { func perform(_ a: EndAction) async throws }
struct LiveEnd: EndActor {
    func perform(_ a: EndAction) async throws {
        if a == .sleep { let r = try await Tool.run("/usr/bin/pmset", ["sleepnow"]); if !r.ok { throw Problem(r.err) }; return }
        // The ordinary Apple menu request. Apps with unsaved work can still stop it.
        let r = try await Tool.run("/usr/bin/osascript", ["-e", "tell application \"System Events\" to \(a == .restart ? "restart" : "shut down")"], timeout: 60)
        if !r.ok { throw Problem("macOS did not accept the request. Allow Workstation to control System Events in Privacy & Security, Automation.") }
    }
}
final class SimulatedEnd: EndActor, @unchecked Sendable { private let l = NSLock(); private var list: [EndAction] = []; var done: [EndAction] { l.withLock { list } }; func perform(_ a: EndAction) { l.withLock { list.append(a) } } }

// MARK: Module

@MainActor @Observable final class PerformanceModel {
    var apps: [AppInfo] = []
    var runs: [Benchmark] = []
    var scheduled: ScheduledEnd?
    var idle: [Int32: TimeInterval] = [:]
}

@MainActor
public final class PerformanceModule: WorkstationModule {
    public static let info = ModuleInfo("performance", "Performance", group: .system, symbol: "gauge.with.dots.needle.67percent", summary: "Profiles, idle apps, benchmarks and timed shutdown",
                                        background: "Notes when apps come to the front, to find idle ones. No polling.")
    public let scope = ModuleScope()
    let suite: Suite, model = PerformanceModel(), apps: AppSource, ender: EndActor, hold: ProfileHold
    private var tracker: IdleTracker, pending: UUID?, switching: Task<Void, Never>?
    var measureSeconds = 0.6, measureMegabytes = 256
    public convenience init(suite: Suite) { self.init(suite: suite, apps: suite.isIsolated ? SimulatedApps() : LiveApps(), ender: suite.isIsolated ? SimulatedEnd() : LiveEnd()) }
    init(suite: Suite, apps: AppSource, ender: EndActor) { self.suite = suite; self.apps = apps; self.ender = ender; hold = ProfileHold(suite); tracker = .init(began: .now); model.runs = suite.settings.get("performance.runs", []) }

    public func activate() {
        let center = NSWorkspace.shared.notificationCenter
        if !suite.isIsolated {
            if let a = NSWorkspace.shared.frontmostApplication { tracker.activated(a.processIdentifier, at: .now) }
            scope.observe(NSWorkspace.didActivateApplicationNotification, center: center) { [weak self] n in
                guard let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.foreground(a.processIdentifier, a.bundleIdentifier)
            }
            scope.observe(NSWorkspace.didTerminateApplicationNotification, center: center) { [weak self] n in
                if let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { self?.tracker.ended(a.processIdentifier) }
            }
        }
        refreshApps()
    }
    public func deactivate() { switching?.cancel(); model.scheduled = nil }

    // MARK: Foreground app
    /// Bundle ID to profile ID.
    var appProfiles: [String: String] { get { suite.settings.get("performance.appProfiles", [:]) } set { suite.settings.set("performance.appProfiles", newValue) } }
    func foreground(_ pid: Int32, _ bundle: String?, now: Date = .now) {
        tracker.activated(pid, at: now)
        guard suite.settings.get("performance.autoSwitch", false) else { return }
        // Workstation itself coming forward is not a reason to leave a profile.
        guard bundle != Bundle.main.bundleIdentifier || bundle == nil else { return }
        // Only this page's own map. Modes with trigger apps are handled by the Modes page, so nothing fires twice.
        let want = bundle.flatMap { appProfiles[$0] }
        let before = switching; switching = Task { await before?.value; guard !Task.isCancelled else { return }; await hold.set(want) }
    }
    func settle() async { await switching?.value }
    func refreshApps(now: Date = .now) {
        model.apps = apps.running().sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        model.idle = Dictionary(model.apps.map { ($0.pid, tracker.idle($0, now: now)) }, uniquingKeysWith: { $1 })
    }
    func idleApps(minutes: Double, now: Date = .now) -> [AppInfo] { refreshApps(now: now); return model.apps.filter { $0.regular && !$0.hidden && model.idle[$0.pid, default: 0] >= minutes * 60 } }

    // MARK: Schedule
    func schedule(_ a: EndAction, seconds: Double, warnAt: Double = 60) {
        cancelSchedule(); model.scheduled = .init(action: a, date: .now.addingTimeInterval(seconds))
        pending = scope.task { [weak self] in
            if seconds > warnAt {
                try? await Task.sleep(for: .seconds(seconds - warnAt)); if Task.isCancelled { return }
                self?.suite.notices.post(.warning, "\(a.rawValue) in \(Int(warnAt)) seconds", detail: "Run Cancel scheduled power action to stop it.", command: "performance.cancelSchedule", alert: true)
                try? await Task.sleep(for: .seconds(warnAt))
            } else { try? await Task.sleep(for: .seconds(seconds)) }
            guard !Task.isCancelled, let self else { return }
            self.model.scheduled = nil
            do { try await self.ender.perform(a) } catch { self.suite.notices.post(.error, "\(a.rawValue) did not happen", detail: error.localizedDescription, alert: true) }
        }
    }
    func cancelSchedule() { scope.release(pending); pending = nil; model.scheduled = nil }

    // MARK: Commands
    private func ending(_ id: String, _ a: EndAction, _ symbol: String) -> Command {
        func minutes(_ i: Inputs) throws -> Double { guard let m = Double(i["minutes"] ?? ""), (1...1440).contains(m) else { throw Problem("Enter minutes between 1 and 1440") }; return m }
        return Command(id, "\(a.rawValue) after a delay", subtitle: "You can cancel until it happens", symbol: symbol, module: "performance", keywords: ["timer", "schedule", "power off"], inputs: [CommandInput("minutes", "Minutes from now", kind: .number, placeholder: "30")],
                       effect: .irreversible, recovery: "Run Cancel scheduled power action before the time is up.", preview: { i in
            let m = try minutes(i), at = Date.now.addingTimeInterval(m * 60).formatted(date: .omitted, time: .shortened)
            return CommandPreview("\(a.rawValue) at \(at)?", changes: [Change("This Mac", from: "On", to: "\(a.rawValue) at \(at)", reversible: false)],
                                  warning: a == .sleep ? "Quitting Workstation cancels this." : "Apps are asked to quit normally. An app with unsaved work can stop it. You get a warning one minute before. Quitting Workstation cancels this.", confirmLabel: "Schedule")
        }) { [self] i in let m = try minutes(i); schedule(a, seconds: m * 60); return CommandResult("\(a.rawValue) scheduled in \(PowerModule.duration(Int(m)))") }
    }
    public var commands: [Command] {
        [Command("performance.applyProfile", "Use a performance profile", subtitle: "Shows every change first", symbol: "slider.horizontal.3", module: "performance", keywords: ["mode", "gaming", "battery saver", "focus"], inputs: [CommandInput("profile", "Profile", kind: .choice(SystemProfiles.all.map(\.name)))],
                 effect: .changesSetting, recovery: "Run Restore previous settings.", preview: { [suite] i in
             guard let m = SystemProfiles.find(i["profile"] ?? "", in: suite) else { throw Problem("There is no profile with that name") }
             let plan = await suite.modes.plan(m), skipped = plan.steps.filter { if case .unavailable = $0.state { true } else { false } }
             return CommandPreview("Use \(m.name)?", changes: plan.steps.filter { plan.defaultSelection.contains($0.id) }.map { Change($0.action.label, from: $0.current, to: $0.target) },
                                   warning: skipped.isEmpty ? nil : "Skipped, not available now: " + skipped.map(\.action.label).joined(separator: ", "), confirmLabel: "Use \(m.name)")
         }) { [suite] i in
             guard let m = SystemProfiles.find(i["profile"] ?? "", in: suite) else { throw Problem("There is no profile with that name") }
             let r = await suite.modes.switchTo(m)
             return CommandResult("\(m.name) is on", detail: "\(r.filter { $0.outcome == .done }.count) settings changed")
         },
         Command("performance.restoreProfile", "Restore previous settings", subtitle: "Leaves the active profile. Your own changes are kept.", symbol: "arrow.uturn.backward", module: "performance", keywords: ["undo", "mode"], effect: .changesSetting, recovery: "Apply the profile again.",
                 availability: { [suite] in suite.modes.sessions.isEmpty && suite.modes.unfinished.isEmpty ? .unavailable("No profile is on") : .available }) { [suite] _ in
             let r = await suite.modes.restoreAll(); let failed = r.filter { $0.outcome == .failed }
             if !failed.isEmpty { throw Problem("Could not restore " + failed.map(\.label).joined(separator: ", ")) }
             return CommandResult("Previous settings restored")
         },
         Command("performance.benchmark", "Run a benchmark", subtitle: "CPU, memory, GPU and disk, about five seconds", symbol: "stopwatch", module: "performance", keywords: ["speed", "test", "ssd"],
                 inputs: [CommandInput("folder", "Folder on the disk to test", kind: .folder, optional: true), CommandInput("label", "Name", placeholder: "Before update", optional: true)], effect: .writesFiles, recovery: "The temporary test file is removed automatically.") { [self] i in
             let folder = i["folder"]?.nonEmpty.map { URL(filePath: $0) } ?? suite.dataDirectory
             var b = try await Benchmark.measure(seconds: measureSeconds, megabytes: measureMegabytes, folder: folder)
             b.label = i["label"]?.nonEmpty ?? "Run \(model.runs.count + 1)"
             b.onBattery = suite.isIsolated ? false : LiveSource().onBattery()
             model.runs = Array(([b] + model.runs).prefix(30)); suite.settings.set("performance.runs", model.runs)
             return CommandResult("Benchmark finished", detail: Benchmark.metrics.compactMap { n, u, k in b[keyPath: k].map { "\(n) \($0.formatted(.number.precision(.fractionLength(0)))) \(u)" } }.joined(separator: ", "))
         },
         Command("performance.hideIdle", "Hide idle apps", subtitle: "Apps not used for a while. Nothing is closed.", symbol: "eye.slash", module: "performance", keywords: ["background", "declutter"], inputs: [CommandInput("minutes", "Idle for minutes", kind: .number, placeholder: "30")], effect: .changesSetting, recovery: "Click an app in the Dock to show it again.", preview: { [self] i in
             let list = idleApps(minutes: Double(i["minutes"] ?? "") ?? 30)
             guard !list.isEmpty else { throw Problem("No visible app has been idle that long") }
             return CommandPreview("Hide \(list.count) idle \(list.count == 1 ? "app" : "apps")?", changes: list.map { Change($0.name, from: "Visible", to: "Hidden") }, confirmLabel: "Hide")
         }) { [self] i in
             let list = idleApps(minutes: Double(i["minutes"] ?? "") ?? 30), n = list.filter { apps.hide($0.pid) }.count; refreshApps()
             return CommandResult("\(n) \(n == 1 ? "app" : "apps") hidden")
         },
         ending("performance.scheduleSleep", .sleep, "moon.zzz"), ending("performance.scheduleRestart", .restart, "arrow.clockwise"), ending("performance.scheduleShutdown", .shutdown, "power"),
         Command("performance.cancelSchedule", "Cancel scheduled power action", symbol: "xmark.circle", module: "performance", keywords: ["shutdown", "restart", "sleep"], effect: .changesSetting, recovery: "Schedule it again.",
                 availability: { [model] in model.scheduled == nil ? .unavailable("Nothing is scheduled") : .available }) { [self] _ in cancelSchedule(); return CommandResult("Schedule cancelled") }]
    }
    public func makeView() -> AnyView { AnyView(PerformancePage(module: self)) }
}
