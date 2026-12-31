import AppKit
import Foundation
import SwiftUI
import Testing
@testable import WSCore
@testable import WSSystem

@MainActor func suite(_ modules: [WorkstationModule.Type] = [], granted: Set<PermissionKind> = []) -> WSCore.Suite { WSCore.Suite.testing(granted: granted, modules: modules) }
@MainActor func interval(_ s: WSCore.Suite) -> Double { s.settings.get("monitor.interval", 2.0) }
@MainActor func eventually(_ seconds: Double = 20, _ check: () -> Bool) async -> Bool {
    let end = Date.now.addingTimeInterval(seconds)
    while Date.now < end { if check() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
    return check()
}

@MainActor @Suite struct MonitorTests {
    @Test func cpuTicksBecomeUsage() {
        // Core 0 is half busy, core 1 wraps its counter and is fully busy.
        #expect(SystemSample.usage([[0, 0, 0, 0], [.max - 49, 0, 0, 0]], [[30, 20, 50, 0], [50, 0, 0, 0]]) == [0.5, 1])
        #expect(SystemSample.usage([[0, 0, 0, 0]], []).isEmpty)
        let one = SystemSample(nil, RawSample()); #expect(one.cpu == nil); #expect(one.down == nil)
    }
    @Test func ratesNeedTwoReadingsAndIgnoreResets() {
        var a = RawSample(date: Date(timeIntervalSince1970: 0)), b = RawSample(date: Date(timeIntervalSince1970: 2))
        a.net = .init(incoming: 1000, outgoing: 50); b.net = .init(incoming: 5000, outgoing: 10); a.disk = .init(incoming: 0, outgoing: 0); b.disk = .init(incoming: 8, outgoing: 4)
        let s = SystemSample(a, b)
        #expect(s.down == 2000); #expect(s.up == nil); #expect(s.read == 4); #expect(s.write == 2)
    }
    @Test func liveReadingsAreReal() async throws {
        let src = LiveSource(), a = src.read(); try await Task.sleep(for: .milliseconds(250)); let b = src.read(), s = SystemSample(a, b)
        #expect(s.cores.count == ProcessInfo.processInfo.activeProcessorCount); #expect((0...1).contains(try #require(s.cpu)))
        let m = try #require(b.memory); #expect(m.total == ProcessInfo.processInfo.physicalMemory); #expect(m.used > 0 && m.used < m.total)
        #expect(b.pressure != nil); #expect(b.swapTotal != nil); #expect(b.net != nil); #expect(try #require(b.disk).incoming > 0); #expect(s.read != nil)
    }
    @Test func liveClustersMatchTheChip() {
        let c = LiveSource().clusters
        #expect(c.count == ProcessInfo.processInfo.activeProcessorCount)
        #expect(c.filter { $0 == "P" }.count == Int(Sysctl.int("hw.perflevel0.logicalcpu") ?? -1)); #expect(c.filter { $0 == "E" }.count == Int(Sysctl.int("hw.perflevel1.logicalcpu") ?? -1))
    }
    @Test func liveProcessCostMatchesTheKernel() throws {
        let src = LiveSource(), before = try #require(src.process(getpid())), start = Date.now
        var x = 0.0; while Date.now.timeIntervalSince(start) < 0.2 { x += sin(x) + 1 }
        let after = try #require(src.process(getpid())); #expect(x > 0)
        let spent = after.cpuTime - before.cpuTime; #expect(spent > 0.05 && spent < 5, "\(spent)")
        #expect(after.memory > 1_000_000); #expect(src.processes().contains { $0.pid == getpid() })
    }
    /// Generous limit, because other builds may be running.
    @Test func oneSampleIsCheap() {
        let src = LiveSource(); _ = src.read(); let clock = ContinuousClock()
        let a = (0..<5).map { _ in clock.measure { _ = src.read() } }.min()!, b = (0..<5).map { _ in clock.measure { _ = src.processes() } }.min()!
        print("sample cost: counters \(a), processes \(b)"); #expect(a < .milliseconds(50)); #expect(b < .milliseconds(100))
    }
    @Test func liveHardwareOverview() {
        let h = LiveSource().hardware(); #expect(h.first { $0.label == "Model" }?.value?.isEmpty == false)
        #expect(h.first { $0.label == "CPU cores" }?.value == "\(Sysctl.int("hw.physicalcpu")!)"); #expect(h.allSatisfy { $0.value != "0" })
    }
    @Test func samplingFollowsDemand() async throws {
        let s = suite([MonitorModule.self]), m = try #require(s.host.module(MonitorModule.self))
        #expect(!m.model.isSampling); #expect(m.ticks == 0)
        s.readings.attach("page"); #expect(m.model.isSampling)
        #expect(await eventually { s.readings.values["cpu"]?.value != nil })
        #expect(s.readings.values["memory"]?.value == "Normal"); #expect(s.readings.values["memory"]?.detail?.contains("used") == true)
        for id in ["gpu", "swap", "net", "diskio", "thermal"] { #expect(s.readings.values[id] != nil, "\(id)") }
        s.readings.detach("page"); #expect(!m.model.isSampling)
        let frozen = m.ticks; try await Task.sleep(for: .milliseconds(600)); #expect(m.ticks == frozen)
        s.settings.set("monitor.continuous", true); #expect(await eventually { m.model.isSampling })
        s.host.setOn("monitor", false); #expect(!m.model.isSampling); #expect(m.scope.activeCount == 0); #expect(s.readings.values["cpu"] == nil)
    }
    @Test func intervalDoublesOnBattery() async throws {
        let s = suite(), src = SimulatedSource(), m = MonitorModule(suite: s, source: src)
        m.activate(); #expect(m.interval == 2); src.battery = true; #expect(m.interval == 4)
        let c = try #require(m.controls.first { $0.id == "monitor.interval" }); try await c.write("10"); #expect(try await c.read() == "10"); #expect(m.interval == 20)
        await #expect(throws: Problem.self) { try await c.write("0") }; m.deactivate(); m.scope.releaseAll()
    }
    @Test func processesRankAndSurvivePidReuse() {
        let t = Date(timeIntervalSince1970: 5), old = RawProcess(pid: 1, uid: 0, path: "/a/one", started: t, cpuTime: 1, memory: 10), reused = RawProcess(pid: 2, uid: 0, path: "/a/two", started: t, cpuTime: 50, memory: 99)
        var one = old; one.cpuTime = 3; let two = RawProcess(pid: 2, uid: 0, path: "/a/new", started: t.addingTimeInterval(9), cpuTime: 0.5, memory: 50)
        let r = ProcessSample.derive([1: old, 2: reused], [one, two], elapsed: 2, apps: [1: "One"])
        #expect(r[0].cpu == 1); #expect(r[0].kind == .app); #expect(r[1].cpu == nil); #expect(r[1].kind == .background)
        #expect(ProcessSample.ranked(r, by: .cpu).map(\.pid) == [1, 2]); #expect(ProcessSample.ranked(r, by: .memory).map(\.pid) == [2, 1])
    }
    @Test func protectedProcessesAreRefused() {
        func p(_ pid: Int32, _ path: String, uid: UInt32 = getuid()) -> RawProcess { .init(pid: pid, uid: uid, path: path, started: .now, cpuTime: 0, memory: 0) }
        #expect(ProcessGuard.refusal(p(1, "/sbin/launchd")) != nil); #expect(ProcessGuard.refusal(p(getpid(), "/x")) != nil); #expect(ProcessGuard.refusal(p(900, "/Applications/A.app/a", uid: getuid() + 1)) != nil)
        #expect(ProcessGuard.refusal(p(900, "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock")) != nil); #expect(ProcessGuard.refusal(p(900, "")) != nil)
        #expect(ProcessGuard.refusal(p(900, "/System/Applications/Notes.app/Contents/MacOS/Notes")) == nil); #expect(ProcessGuard.refusal(p(900, "/Applications/A.app/a")) == nil)
    }
    /// Stops only a process this test starts.
    @Test func forceQuitStopsOnlyTheConfirmedProcess() async throws {
        let child = Process(); child.executableURL = URL(filePath: "/bin/sleep"); child.arguments = ["30"]; try child.run(); defer { if child.isRunning { child.terminate() } }
        let s = suite(), m = MonitorModule(suite: s, source: LiveSource()); s.commands.register(m.commands)
        let started = try #require(LiveSource().process(child.processIdentifier)).started.timeIntervalSince1970
        guard case .needsConfirmation(let p) = await s.commands.run("monitor.forceQuit", inputs: ["pid": "\(child.processIdentifier)", "started": "\(started)"]) else { Issue.record("no preview"); return }
        #expect(p.warning?.contains("Unsaved") == true); #expect(child.isRunning)
        #expect(!(await s.commands.run("monitor.forceQuit", inputs: ["pid": "\(child.processIdentifier)", "started": "1"], confirmed: true)).succeeded); #expect(child.isRunning)
        #expect(await s.commands.run("monitor.forceQuit", inputs: ["pid": "\(child.processIdentifier)", "started": "\(started)"], confirmed: true).succeeded)
        #expect(await eventually { !child.isRunning }); #expect(child.terminationReason == .uncaughtSignal)
        #expect(!(await s.commands.run("monitor.forceQuit", inputs: ["pid": "1"])).succeeded)
    }
    @Test func alertsFireOncePerEpisode() {
        var e = AlertEngine(); let rules = [AlertRule(metric: .cpu, threshold: 90, seconds: 10, enabled: true), .init(metric: .process, threshold: 150, seconds: 0, enabled: true), .init(metric: .memory, threshold: 0, seconds: 0, enabled: true), .init(metric: .thermal, threshold: 0, seconds: 0, enabled: true)]
        func at(_ t: Double, _ busy: Bool, _ heavy: Double = 0, pressure: MemoryPressure = .normal, heat: ProcessInfo.ThermalState = .nominal) -> [AlertRule.Metric] {
            let d = Date(timeIntervalSince1970: t); var a = RawSample(date: d.addingTimeInterval(-1)), b = RawSample(date: d)
            a.ticks = [[0, 0, 0, 0]]; b.ticks = [busy ? [99, 0, 1, 0] : [1, 0, 99, 0]]; b.pressure = pressure; b.thermal = heat
            return e.check(rules, SystemSample(a, b), heaviest: .init(pid: 9, name: "Model", path: "", cpu: heavy, memory: 0, watts: nil, kind: .background, started: d), now: d).map(\.metric)
        }
        #expect(at(0, true).isEmpty); #expect(at(5, true).isEmpty); #expect(at(10, true) == [.cpu]); #expect(at(20, true).isEmpty)
        #expect(at(21, false).isEmpty); #expect(at(22, true).isEmpty); #expect(at(33, true) == [.cpu])
        #expect(at(40, false, 2.0) == [.process]); #expect(at(41, false, 0.1, pressure: .warning) == [.memory]); #expect(at(42, false, heat: .serious) == [.thermal]); #expect(at(43, false, heat: .critical).isEmpty)
    }
    @Test func historyAveragesAndShowsGaps() {
        let s = suite(), src = SimulatedSource(), m = MonitorModule(suite: s, source: src)
        for _ in 0..<70 { m.ingest(src.read()) }   // 140 simulated seconds
        let p = s.history.points("monitor.cpu"); #expect(p.count == 2); #expect(p.allSatisfy { (1...100).contains($0.value) })
        let z = Date(timeIntervalSince1970: 0), b = MonitorModule.buckets([.init(date: z.addingTimeInterval(1), value: 10), .init(date: z.addingTimeInterval(2), value: 20), .init(date: z.addingTimeInterval(35), value: 5)], from: z, to: z.addingTimeInterval(40), count: 4)
        #expect(b[0] == 15); #expect(b[1].isNaN); #expect(b[3] == 5)
    }
    @Test func reportIsWrittenWhereAsked() async throws {
        let s = suite(), src = SimulatedSource(), m = MonitorModule(suite: s, source: src); s.commands.register(m.commands)
        for _ in 0..<40 { m.ingest(src.read(), src.processes()) }
        let r = await s.commands.run("monitor.export", inputs: ["folder": s.dataDirectory.path])
        guard case .success(let ok) = r else { Issue.record("\(r.message)"); return }
        let text = try String(contentsOfFile: ok.copyable!, encoding: .utf8)
        #expect(text.contains("Example Editor")); #expect(text.contains("Memory pressure: Normal")); #expect(text.contains("Demonstration Mac"))
        #expect(await s.commands.run("monitor.export", inputs: ["folder": s.dataDirectory.path, "format": "History as CSV"]).succeeded); #expect(m.reportText(csv: true).split(separator: "\n").count == 2)
        #expect(!(await s.commands.run("monitor.export", inputs: ["folder": "/nowhere"])).succeeded)
    }
    @Test func pinnedReadingsKeepTheirOrder() {
        let s = suite(), src = SimulatedSource(), m = MonitorModule(suite: s, source: src); for _ in 0..<2 { m.ingest(src.read()) }
        m.widgets = ["thermal", "cpu"]; #expect(m.widgetReadings.map(\.id) == ["thermal", "cpu"]); #expect(MonitorModule.statusText(m.widgetReadings).hasPrefix("Heat Normal  CPU "))
    }
    @Test func overlayHoldsSamplingOnlyWhileShown() async throws {
        let s = suite([MonitorModule.self]), m = try #require(s.host.module(MonitorModule.self))
        await s.commands.run("monitor.toggleOverlay"); #expect(m.model.isSampling); #expect(m.model.overlayShown)
        await s.commands.run("monitor.toggleOverlay"); #expect(!m.model.isSampling); #expect(!m.model.overlayShown)
    }
    @Test func startupItemsAreParsed() throws {
        let d = FileManager.default.temporaryDirectory.appending(path: "ws-\(UUID())"); try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: d) }
        try PropertyListSerialization.data(fromPropertyList: ["Label": "a.b", "ProgramArguments": ["/usr/local/bin/x", "-d"], "RunAtLoad": true, "KeepAlive": ["Crashed": true]], format: .xml, options: 0).write(to: d.appending(path: "a.plist")); try Data("junk".utf8).write(to: d.appending(path: "b.plist"))
        let i = StartupItem.scan([d, d.appending(path: "missing")]); #expect(i.count == 1); #expect(i[0].program == "/usr/local/bin/x"); #expect(i[0].runsAtLoad && i[0].keptAlive && !i[0].disabled)
    }
    @Test func driveHealthReadsSmart() async throws {
        func plist(_ v: String) throws -> Data { try PropertyListSerialization.data(fromPropertyList: ["SMARTStatus": v], format: .xml, options: 0) }
        #expect(DriveHealth.parse(try plist("Verified")) == "Verified"); #expect(DriveHealth.parse(try plist("Failing")) == "Failing"); #expect(DriveHealth.parse(try plist("Not Supported")) == nil); #expect(DriveHealth.parse(Data()) == nil)
        #expect(await DriveHealth.internalStatus() != nil)
    }
}

@MainActor @Suite struct PowerTests {
    static let discharging: [String: Any] = ["BatteryInstalled": true, "IsCharging": false, "Voltage": 12_000, "Amperage": NSNumber(value: UInt64(bitPattern: -1000)), "Temperature": 3024, "CycleCount": 132, "DesignCapacity": 4629, "NominalChargeCapacity": 4549, "PowerTelemetryData": ["SystemLoad": 11_500]]
    @Test func batteryFieldsAreDecoded() throws {
        let s = PowerState.parse(battery: Self.discharging, source: ["Current Capacity": 50, "Max Capacity": 100, "Time to Empty": 120], onAC: false, adapter: nil)
        #expect(s.dischargeWatts == 12); #expect(s.chargeWatts == nil); #expect(s.cycles == 132); #expect(abs(try #require(s.celsius) - 29.25) < 0.01); #expect(abs(try #require(s.health) - 0.9827) < 0.001)
        #expect(s.minutesToEmpty == 120); #expect(s.estimatedMinutes == 136); #expect(s.systemWatts == 11.5); #expect(s.adapter == nil)
        #expect(PowerModule.reading(s, now: .now).detail == "On battery, 2 h 0 min left")
    }
    @Test func chargerIsIdentified() {
        let s = PowerState.parse(battery: ["BatteryInstalled": true, "IsCharging": true, "Voltage": 12_500, "Amperage": 2000], source: ["Time to Full Charge": 45], onAC: true, adapter: ["Watts": 50, "AdapterVoltage": 20_000, "Current": 2490, "Name": "50W USB-C", "Manufacturer": "Example"])
        #expect(s.chargeWatts == 25); #expect(s.minutesToFull == 45); #expect(s.adapter == .init(watts: 50, volts: 20, amps: 2.49, name: "50W USB-C", maker: "Example")); #expect(s.celsius == nil); #expect(s.cycles == nil)
    }
    @Test func livePowerSourceIsRead() async throws {
        let s = LivePower().read(); guard s.hasBattery else { #expect(s.onAC); return }
        #expect((0...1).contains(try #require(s.level))); #expect(try #require(s.cycles) >= 0); #expect((0.3...1.2).contains(try #require(s.health))); #expect((-10...70).contains(try #require(s.celsius)))
        #expect(s.lidClosed != nil); if s.onAC { #expect(s.adapter != nil) }
        #expect(LivePower.capacity(Data(#"{"SPPowerDataType":[{},{"sppower_battery_health_info":{"sppower_battery_health_maximum_capacity":"98%"}}]}"#.utf8)) == "98%")
    }
    static let log = """
    2026-12-29 09:36:01 -0500 Wake Requests       \t[process=mDNSResponder request=Maintenance deltaSecs=7200]
    2026-12-29 09:00:00 -0500 Sleep               \tEntering Sleep state due to 'Clamshell Sleep':TCPKeepAlive=active Using Batt (Charge:60%) 2583 secs
    2026-12-29 09:43:13 -0500 DarkWake            \tDarkWake from Deep Idle [CDNP] : due to smc.sysState.Wake(0x70070000) USB-C_plug SMC.OutboxNotEmpty Using BATT (Charge:54%) 5 secs
    2026-12-29 09:43:18 -0500 Sleep               \tEntering Sleep state due to 'Maintenance Sleep':TCPKeepAlive=active Using AC (Charge:53%) 24 secs
    2026-12-29 09:43:42 -0500 Wake                \tDarkWake to FullWake from Deep Idle [CDNVA] : due to HID Activity Using AC (Charge:53%)
    2026-12-29 09:43:25 -0500 Kernel Client Acks  \tDelays to Wake notifications: [x driver is slow]
    """
    @Test func sleepLogIsParsedAndAnalyzed() {
        let e = Self.log.split(separator: "\n").compactMap { SleepEvent(String($0)) }
        #expect(e.map(\.kind) == [.sleep, .darkWake, .sleep, .wake]); #expect(e[0].cause == "Lid closed"); #expect(e[1].cause == "Cable plugged or unplugged"); #expect(e[3].cause == "Keyboard, mouse or trackpad")
        #expect(e[0].charge == 60); #expect(e[0].onBattery); #expect(!e[2].onBattery); #expect(e[0].date == Date(timeIntervalSince1970: 1_798_552_800)); #expect(e[2].seconds == 24)
        let a = WakeAnalysis(e); #expect(a.wakes == 1); #expect(a.briefWakes == 1); #expect(a.asleep == 2593 + 24); #expect(a.batteryUsed == 6)
    }
    @Test func liveSleepLogIsReadable() async throws { for e in try await LivePower().sleepLog().suffix(50) { #expect(!e.cause.isEmpty) } }
    @Test func wakeCommandsStartAndRelease() async throws {
        let s = suite([PowerModule.self])
        #expect(await s.commands.run("power.wake", inputs: ["minutes": "30"]).succeeded); #expect(s.wake.sessions.count == 1); #expect(try #require(s.wake.sessions[0].ends).timeIntervalSinceNow > 1790); #expect(!s.wake.sessions[0].displayToo)
        #expect(await s.commands.run("power.wake", inputs: ["minutes": "0", "display": "Stays on"]).succeeded); #expect(s.wake.sessions.count == 1); #expect(s.wake.sessions[0].displayToo && s.wake.sessions[0].ends == nil)
        let other = try s.wake.start("Another tool", seconds: nil); await s.commands.run("power.wake", inputs: ["minutes": "5"]); #expect(s.wake.sessions.contains { $0.id == other }); #expect(s.wake.sessions.count == 2)
        #expect(await s.commands.run("power.wakeStop").succeeded); #expect(s.wake.sessions.isEmpty); #expect(!(await s.commands.run("power.wakeStop")).succeeded); #expect(!(await s.commands.run("power.wake", inputs: ["minutes": "-5"])).succeeded)
    }
    @Test func wakeControlRoundTrips() async throws {
        let s = suite([PowerModule.self]), c = try #require(s.controls.controls["power.wakeSession"])
        for v in ["system", "display", "off"] { try await c.write(v); #expect(try await c.read() == v) }; #expect(s.wake.sessions.isEmpty)
        try await c.write("system"); s.host.setOn("power", false); #expect(s.wake.sessions.isEmpty)
    }
    @Test func wakePresetsPersist() { let s = suite(), m = PowerModule(suite: s, source: SimulatedPower()); m.presets.append(.init(name: "Render", minutes: 90, display: true)); #expect(PowerModule(suite: s, source: SimulatedPower()).presets.last?.minutes == 90); #expect(m.presets.count == 6) }
    @Test func historyRecordsPowerChanges() {
        let s = suite(), src = SimulatedPower(), m = PowerModule(suite: s, source: src), t = Date(timeIntervalSince1970: 1_000_000)
        m.refresh(now: t); m.refresh(now: t.addingTimeInterval(10)); #expect(s.history.points("power.level").count == 1)
        src.state.onAC = true; src.state.amps = 1.5; m.refresh(now: t.addingTimeInterval(20)); m.refresh(now: t.addingTimeInterval(90))
        #expect(s.history.points("power.level").count == 3); let w = s.history.points("power.battery").map(\.value); #expect(w[0] < 0 && w[1] > 0); #expect(s.history.points("power.health").count == 1); #expect(s.history.points("power.system").count == 3)
    }
    @Test func wearTrendNeedsEnoughData() throws {
        let z = Date(timeIntervalSince1970: 0), p = (0..<60).map { HistoryStore.Point(date: z.addingTimeInterval(Double($0) * 86_400), value: 100 - Double($0) * 0.01) }
        #expect(BatteryTrend.perYear(Array(p.prefix(10))) == nil); #expect(abs(try #require(BatteryTrend.perYear(p)) + 3.6525) < 0.01)
    }
    @Test func chargeAlertsFireOnCrossing() {
        var a = ChargeAlerts(); func s(_ l: Double, _ ac: Bool) -> PowerState { var p = PowerState(); p.level = l; p.onAC = ac; return p }
        #expect(a.check(s(0.79, true), high: 80, low: 20) == nil); #expect(a.check(s(0.8, true), high: 80, low: 20)?.contains("80%") == true); #expect(a.check(s(0.81, true), high: 80, low: 20) == nil)
        #expect(a.check(s(0.21, false), high: 80, low: 20) == nil); #expect(a.check(s(0.2, false), high: 80, low: 20) != nil); #expect(a.check(s(0.19, false), high: 80, low: 20) == nil)
    }
    @Test func lowBatteryAndDockProfilesEnterAndRestore() async {
        let s = suite([MonitorModule.self]), src = SimulatedPower(), m = PowerModule(suite: s, source: src); s.controls.register(m.controls, module: "power")
        s.settings.set("power.auto.saver", true); s.settings.set("power.auto.docked", true)
        m.refresh(); await m.settle(); #expect(s.modes.sessions.isEmpty)
        src.state.level = 0.2; m.refresh(); await m.settle(); #expect(s.modes.active?.mode == "portable"); #expect(interval(s) == 30.0)
        src.state.onAC = true; src.state.externalDisplays = 1; m.refresh(); await m.settle(); #expect(s.modes.sessions.map(\.mode) == ["docked"]); #expect(interval(s) == 2.0)
        src.state.externalDisplays = 0; m.refresh(); await m.settle(); #expect(s.modes.sessions.isEmpty)
        #expect(PowerModule.automaticProfile(src.state, saver: false, below: 30, docked: false) == nil)
    }
}
