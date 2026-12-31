import AppKit
import Carbon.HIToolbox
import Foundation
import SwiftUI
import Testing
@testable import WSCore
@testable import WSSystem

@MainActor @Suite struct PerformanceTests {
    /// Real settings engine and real suite settings. Display and wake backends are simulated.
    @Test(arguments: ["gaming", "development", "intelligence", "productivity", "focus", "portable"]) func profilesApplyAndRestore(_ id: String) async throws {
        let s = suite(WSSystemModules); s.settings.set("monitor.interval", 1.0)
        guard case .needsConfirmation(let p) = await s.commands.run("performance.applyProfile", inputs: ["profile": id]) else { Issue.record("no preview"); return }
        #expect(!p.changes.isEmpty); #expect(p.warning == nil); #expect(interval(s) == 1.0)
        #expect(await s.commands.run("performance.applyProfile", inputs: ["profile": id], confirmed: true).succeeded)
        #expect(s.modes.active?.mode == id); #expect(interval(s) != 1.0)
        let dim = try await s.controls.controls["display.dim.secondary"]!.read(); if ["gaming", "focus"].contains(id) { #expect(dim != "1.0") }
        #expect(s.wake.sessions.isEmpty == !["gaming", "development", "intelligence"].contains(id))
        #expect(await s.commands.run("performance.restoreProfile").succeeded)
        #expect(interval(s) == 1.0); #expect(s.wake.sessions.isEmpty); #expect(try await s.controls.controls["display.dim.secondary"]!.read() == "1.0"); #expect(s.modes.sessions.isEmpty)
    }
    @Test func customProfilesWorkLikeBuiltInOnes() async {
        let s = suite(WSSystemModules); s.modes.custom = [ModeDefinition(id: "mine", name: "Mine", symbol: "star", summary: "", actions: [.init("a", "Slow", .set(control: "monitor.interval", value: "30"))], isBuiltIn: false)]
        #expect(await s.commands.run("performance.applyProfile", inputs: ["profile": "Mine"], confirmed: true).succeeded); #expect(interval(s) == 30.0)
        s.settings.set("monitor.interval", 5.0); await s.commands.run("performance.restoreProfile"); #expect(interval(s) == 5.0, "a manual change is kept")
    }
    @Test func profileFollowsTheFrontApp() async throws {
        let s = suite(WSSystemModules), m = try #require(s.host.module(PerformanceModule.self)); m.appProfiles = ["game.app": "gaming"]
        m.foreground(5, "game.app"); await m.settle(); #expect(s.modes.sessions.isEmpty, "off by default")
        s.settings.set("performance.autoSwitch", true); m.foreground(5, "game.app"); await m.settle(); #expect(s.modes.active?.mode == "gaming")
        m.foreground(6, "other.app"); await m.settle(); #expect(s.modes.sessions.isEmpty); #expect(interval(s) == 2.0)
    }
    @Test func idleAppsAreFoundAndHidden() async throws {
        let s = suite([PerformanceModule.self]), m = try #require(s.host.module(PerformanceModule.self)), t = Date.now
        m.foreground(501, nil, now: t); m.foreground(502, nil, now: t.addingTimeInterval(60)); m.foreground(501, nil, now: t.addingTimeInterval(1200))
        // 502 was last used at 20 minutes, 504 never.
        #expect(m.idleApps(minutes: 30, now: t.addingTimeInterval(2400)).map(\.name) == ["Example Music"]); #expect(m.idleApps(minutes: 15, now: t.addingTimeInterval(2400)).count == 2)
        guard case .needsConfirmation(let p) = await s.commands.run("performance.hideIdle", inputs: ["minutes": "0"]) else { Issue.record("no preview"); return }; #expect(p.changes.count == 2)
        #expect(await s.commands.run("performance.hideIdle", inputs: ["minutes": "0"], confirmed: true).message == "2 apps hidden"); #expect(m.apps.running().filter(\.hidden).count == 2)
    }
    @Test func benchmarkMeasuresAndCleansUp() async throws {
        let s = suite([PerformanceModule.self]), m = try #require(s.host.module(PerformanceModule.self)); m.measureSeconds = 0.05; m.measureMegabytes = 16
        let r = await s.commands.run("performance.benchmark", inputs: ["label": "A"]); #expect(r.succeeded, "\(r.message)")
        let b = try #require(m.model.runs.first); for v in [b.single, b.multi, b.memory, b.diskWrite, b.diskRead] { #expect(try #require(v) > 0) }
        #expect(b.multi! > b.single!); #expect(try FileManager.default.contentsOfDirectory(atPath: s.dataDirectory.path).allSatisfy { !$0.contains("benchmark") })
        #expect(PerformanceModule(suite: s).model.runs == m.model.runs)
    }
    @Test func comparisonIgnoresNoise() {
        var a = Benchmark(), b = Benchmark(); a.single = 100; b.single = 103; a.memory = 50; b.memory = 60; a.gpu = 1
        let d = Benchmark.compare(a, b); #expect(d.map(\.name) == ["CPU, one core", "Memory copy"]); #expect(!d[0].isMeaningful); #expect(d[1].isMeaningful); #expect(abs(d[1].change - 0.2) < 1e-9)
    }
    @Test func scheduledActionsWarnRunAndCancel() async throws {
        let s = suite(), end = SimulatedEnd(), m = PerformanceModule(suite: s, apps: SimulatedApps(), ender: end); s.commands.register(m.commands)
        for id in ["Sleep", "Restart", "Shutdown"] { guard case .needsConfirmation = await s.commands.run("performance.schedule\(id)", inputs: ["minutes": "5"]) else { Issue.record("\(id) has no preview"); return } }
        #expect(m.model.scheduled == nil); #expect(await s.commands.run("performance.scheduleShutdown", inputs: ["minutes": "5"], confirmed: true).succeeded); #expect(m.model.scheduled?.action == .shutdown)
        #expect(await s.commands.run("performance.cancelSchedule").succeeded); #expect(m.model.scheduled == nil); #expect(m.scope.activeCount == 0)
        m.schedule(.restart, seconds: 0.1, warnAt: 0.05); #expect(await eventually { end.done == [.restart] }); #expect(s.notices.items.contains { $0.title.hasPrefix("Restart in") }); #expect(m.model.scheduled == nil)
        m.schedule(.sleep, seconds: 0.1); m.scope.releaseAll(); try await Task.sleep(for: .milliseconds(200)); #expect(end.done == [.restart])
    }
}

@MainActor @Suite struct DisplayTests {
    func rig(confirm: Double = 15) -> (WSCore.Suite, SimulatedDisplays, DisplaysModule) {
        let s = suite(), d = SimulatedDisplays(), m = DisplaysModule(suite: s, source: d); m.confirmSeconds = confirm; s.commands.register(m.commands); s.controls.register(m.controls, module: "displays"); m.activate(); return (s, d, m)
    }
    @Test func liveDisplaysAreDescribed() {
        for d in LiveDisplays().displays() {
            #expect(!d.uuid.isEmpty); #expect(d.frame.width > 0); #expect(d.modes.contains { $0.key == d.mode?.key }, "\(d.modes.count) modes"); #expect(Set(d.modes.map(\.key)).count == d.modes.count)
        }
    }
    @Test func liveProfileAndGammaAreReadable() {
        let l = LiveDisplays(); #expect(l.profiles().count > 1)
        for d in l.displays() { #expect(l.currentProfile(d.uuid) != nil); if let g = l.baseline(d.id) { #expect(g.red.count > 1); #expect(g.adjusted(.init()).red == g.red.map { min(1, max(0, $0)) } || zip(g.adjusted(.init()).red, g.red).allSatisfy { abs($0 - $1) < 0.001 }) } }
    }
    @Test func modeRevertsWithoutConfirmation() async {
        let (s, d, m) = rig(confirm: 0.1); let r = await s.commands.run("displays.setMode", inputs: ["display": "DEMO-A", "mode": "1920x1080@60"])
        #expect(!r.succeeded); #expect(d.list[0].mode?.hz == 100); #expect(d.log.map(\.keep) == [false, true]); #expect(m.model.pending == nil)
    }
    @Test func modeStaysWhenConfirmed() async {
        let (s, d, m) = rig(); let t = Task { await s.commands.run("displays.setMode", inputs: ["display": "DEMO-A", "mode": "1280x720@60@2x"]) }
        #expect(await eventually { m.model.pending != nil }); #expect(await s.commands.run("displays.confirm").succeeded); #expect(await t.value.succeeded)
        #expect(d.list[0].mode?.isHiDPI == true); #expect(d.log.last?.keep == true)
        // The original mode is known to work, so going back is immediate.
        #expect(await s.commands.run("displays.setMode", inputs: ["display": "DEMO-A", "mode": "1920x1080@100"]).succeeded); #expect(m.model.pending == nil)
    }
    @Test func cancelAndQuitRevertAPendingMode() async {
        let (s, d, m) = rig(); for how in 0..<2 {
            let t = Task { await s.commands.run("displays.setMode", inputs: ["display": "DEMO-A", "mode": "1920x1080@60"]) }
            #expect(await eventually { m.model.pending != nil }); how == 0 ? s.commands.cancel("displays.setMode") : m.deactivate()
            #expect(!(await t.value).succeeded); #expect(d.list[0].mode?.hz == 100)
        }
    }
    @Test func layoutSurvivesAMissingDisplay() async throws {
        let (s, d, m) = rig(); m.adjust(["DEMO-B"]) { $0.dim = 0.5 }
        #expect(await s.commands.run("displays.saveLayout", inputs: ["name": "Desk"]).succeeded); #expect(DisplaysModule(suite: s, source: d).layouts.first?.items.count == 2)
        let saved = m.layouts[0]; d.list[1].frame.origin = .init(x: -3440, y: 0); d.list[0].mode = SimulatedDisplays.mode(1920, 1080, 60)
        let full = LayoutPlan(saved, d.list); #expect(full.changes.count == 2); #expect(full.missing.isEmpty)
        let second = d.list.remove(at: 1), partial = LayoutPlan(saved, d.list); #expect(partial.missing == [second.name]); #expect(partial.changes.count == 1); #expect(partial.config[1]?.origin == nil); #expect(LayoutPlan(saved, [second]).note != nil, "main display missing"); #expect(LayoutPlan(saved, [second]).config[2]?.origin == nil)
        d.list.append(second); m.model.displays = d.list
        let t = Task { await s.commands.run("displays.restoreLayout", confirmed: true) }; #expect(await eventually { m.model.pending != nil }); m.resolve(keep: true)
        #expect(await t.value.succeeded); #expect(d.list[1].frame.origin == .init(x: 1920, y: 0)); #expect(d.list[0].mode?.hz == 100); #expect(m.adjustment("DEMO-B").dim == 0.5)
    }
    @Test func dockingRestoresOnlyWhenAllowed() async {
        let (s, d, m) = rig(); await s.commands.run("displays.saveLayout", inputs: ["name": "Desk"]); let b = d.list.remove(at: 1); m.displaysChanged(); #expect(s.notices.items.first?.title == "Ultrawide display with a long name disconnected")
        var moved = b; moved.frame.origin = .init(x: 0, y: 1080); d.list.append(moved); m.displaysChanged(); #expect(d.log.isEmpty); #expect(s.notices.items.first?.command == "displays.restoreLayout")
        d.list.remove(at: 1); m.displaysChanged(); s.settings.set("displays.autoRestore", true); d.list.append(moved); m.displaysChanged(); #expect(d.list[1].frame.origin == .init(x: 1920, y: 0))
    }
    @Test func dimmingIsPerDisplayAndResets() async throws {
        let (s, d, m) = rig(), c = try #require(s.controls.controls["display.dim.secondary"]); try await c.write("0.6"); #expect(c.matches(try #require(try await c.read()), "0.6"))
        #expect(abs(d.gamma[2]!.red.last! - 0.6) < 0.001); #expect(d.gamma[1]!.red.last! == 1); #expect(m.adjustment("DEMO-A").isNeutral)
        m.adjust(["DEMO-B"]) { $0.dim = 0 }; #expect(m.adjustment("DEMO-B").dim == DisplayAdjustment.floor, "never fully dark")
        s.settings.set("displays.sync", true); m.adjust(["DEMO-A"]) { $0.dim = 0.7 }; #expect(m.adjustment("DEMO-B").dim == 0.7)
        m.deactivate(); #expect(d.gamma.isEmpty)
    }
    @Test func warmthAndContrastShapeTheCurve() {
        let w = GammaTable.linear.adjusted(.init(warmth: 1)); #expect(w.red.last! == 1); #expect(w.blue.last! < w.green.last!); #expect(w.green.last! < 1)
        let c = GammaTable.linear.adjusted(.init(contrast: 1.3)); #expect(c.red[40] < GammaTable.linear.red[40]); #expect(c.red[200] > GammaTable.linear.red[200]); #expect(zip(c.red, c.red.dropFirst()).allSatisfy { $0 <= $1 })
    }
    @Test func unavailableDisplayControlsSayWhy() async throws {
        let (s, d, m) = rig(); #expect(s.controls.controls["display.brightness.main"]?.availability().reason?.contains("no public way") == true)
        d.list.remove(at: 1); m.displaysChanged(); #expect(s.controls.controls["display.dim.secondary"]?.availability().reason == "Only one display is connected"); #expect(!(await s.commands.run("displays.placeWindow", inputs: ["zone": "Left third"])).succeeded)
        #expect(try await s.controls.controls["display.mode.main"]?.read() == "1920x1080@100")
    }
    @Test func ultrawideZonesTileTheScreen() {
        let r = CGRect(x: 100, y: 25, width: 3440, height: 1400); #expect(WindowZone.centerHalf.frame(in: r) == .init(x: 960, y: 25, width: 1720, height: 1400)); #expect(WindowZone.rightQuarter.frame(in: r).maxX == r.maxX); #expect(WindowZone.leftQuarter.frame(in: r).maxX == WindowZone.centerHalf.frame(in: r).minX)
    }
    @Test func diagnosticsDescribeEveryDisplay() { let (_, _, m) = rig(); let t = m.diagnostics(); #expect(t.contains("Desk display, main")); #expect(t.contains("3440 × 1440, 60 Hz")); #expect(t.contains("92 pixels per inch")) }
}

@MainActor @Suite struct PeripheralTests {
    func rig(granted: Set<PermissionKind> = [.accessibility, .inputMonitoring]) -> (WSCore.Suite, SimulatedDevices, SimulatedHID, SimulatedKeys, PeripheralsModule) {
        let s = suite(granted: granted), d = SimulatedDevices(), h = SimulatedHID(), k = SimulatedKeys(), m = PeripheralsModule(suite: s, source: d, hid: h, keys: k)
        s.commands.register(m.commands); s.controls.register(m.controls, module: "peripherals"); m.activate(); return (s, d, h, k, m)
    }
    @Test func usbDevicesAreParsed() {
        let d = USBDevice.parse(["idVendor": 5426, "idProduct": 599, "USB Product Name": "Razer Keyboard", "Device Speed": 1], id: 7); #expect(d?.key == "1532:0257"); #expect(d?.isKeyboard == true); #expect(d?.speedText == "12 Mb/s"); #expect(d?.support?.contains("not available") == true)
        #expect(USBDevice.parse([:], id: 1) == nil); let live = LiveDevices().usb(); #expect(Set(live.map(\.id)).count == live.count); #expect(live.allSatisfy { $0.vendorID > 0 && !$0.name.isEmpty })
    }
    @Test func liveUSBWatchArmsAndReleases() { let release = LiveDevices().watch {}; release() }
    @Test func connectionAlertsAreOptIn() {
        let (s, d, _, _, _) = rig(); let ssd = d.list.removeLast(); d.changed?(); #expect(s.notices.items.isEmpty)
        s.settings.set("peripherals.alerts", true); d.list.append(ssd); d.changed?(); #expect(s.notices.items.first?.title == "External SSD connected"); d.list.removeLast(); d.changed?(); #expect(s.notices.items.first?.title == "External SSD disconnected")
    }
    @Test func pointerSpeedReadsAndWrites() async throws {
        let (s, _, h, _, m) = rig(), c = try #require(s.controls.controls["peripheral.pointer.speed"]); #expect(try await c.read() == "0.6875"); try await c.write("1.5"); #expect(try await c.read() == "1.5")
        #expect(h.log.contains(["property", "--matching", #"{"VendorID":4617,"ProductID":2}"#, "--set", #"{"HIDPointerAcceleration":98304}"#])); #expect(m.profiles["1209:0002"]?.pointer == 1.5)
        await #expect(throws: Problem.self) { try await c.write("9") }; let w = try #require(s.controls.controls["peripheral.scroll.speed"]); #expect(try await w.read() == "0.3125")
    }
    /// Reads only.
    @Test func livePointerSettingIsReadable() async throws {
        guard let m = LiveDevices().usb().first(where: \.isMouse) else { return }
        #expect((0...3).contains(try #require(try await HIDSettings(tool: LiveHID()).speed(m, PeripheralsModule.pointerKey))))
    }
    @Test func keyRemapsRoundTrip() async throws {
        let (_, d, h, _, m) = rig(), k = d.list[0]; try await m.setRemaps(k, [.init(from: 0x39, to: 0x29), .init(from: 0x04, to: 0x04)])
        #expect(h.log.last?.last == #"{"UserKeyMapping":[{"HIDKeyboardModifierMappingSrc":30064771129,"HIDKeyboardModifierMappingDst":30064771113}]}"#); #expect(try await m.hid.remaps(k) == [.init(from: 0x39, to: 0x29)])
        await #expect(throws: Problem.self) { try await m.setRemaps(k, [.init(from: 1, to: 2), .init(from: 1, to: 3)]) }; try await m.setRemaps(k, []); #expect(try await m.hid.remaps(k).isEmpty)
    }
    @Test func deviceProfilesReapplyOnConnect() async throws {
        let (s, d, h, _, m) = rig(); try await m.setSpeed(d.list[1], scroll: false, 2); let mouse = d.list.remove(at: 1); d.changed?(); let n = h.log.count
        var again = mouse; again.id = 99; d.list.append(again); d.changed?(); try await Task.sleep(for: .milliseconds(30)); #expect(h.log.count == n)
        d.list.removeLast(); d.changed?(); s.settings.set("peripherals.reapply", true); again.id = 100; d.list.append(again); d.changed?(); #expect(await eventually { h.log.last?.last == #"{"HIDPointerAcceleration":131072}"# })
    }
    @Test func keyboardLayoutIsComplete() { #expect(Keycap.rows.flatMap { $0 }.count == 61); #expect(Set(Keycap.all.map(\.usage)).count == Keycap.all.count); for r in Keycap.rows { #expect(r.map(\.width).reduce(0, +) == 15) } }
    /// Events are created and edited here. None is posted.
    @Test func scrollReversesPerDeviceKind() throws {
        var r = InputRules(); r.reverseWheel = true; let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 3, wheel2: 0, wheel3: 0)); wheel.setIntegerValueField(.scrollWheelEventIsContinuous, value: 0)
        #expect(r.apply(.scrollWheel, wheel) == .changed); #expect(wheel.getIntegerValueField(.scrollWheelEventDeltaAxis1) == -3); #expect(wheel.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1) <= 0)
        let pad = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 30, wheel2: 0, wheel3: 0)); pad.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        #expect(r.apply(.scrollWheel, pad) == .pass); #expect(pad.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 30); r.reverseTrackpad = true; #expect(r.apply(.scrollWheel, pad) == .changed); #expect(pad.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == -30)
    }
    @Test func shortcutsAndLayersRemap() throws {
        var r = InputRules(); r.shortcuts = InputRules.compactLayer; let e = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_H), keyDown: true)); e.flags = .maskAlternate
        #expect(r.apply(.keyDown, e) == .changed); #expect(e.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_LeftArrow)); #expect(!e.flags.contains(.maskAlternate))
        let plain = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_H), keyDown: true)); plain.flags = []; #expect(r.apply(.keyDown, plain) == .pass)
        e.setIntegerValueField(.keyboardEventKeycode, value: Int64(kVK_ANSI_H)); e.flags = .maskAlternate; e.setIntegerValueField(.eventSourceUserData, value: InputRules.marker); #expect(r.apply(.keyDown, e) == .pass, "never loops on our own events")
    }
    @Test func mouseButtonsRunTheirTarget() throws {
        var r = InputRules(); r.buttons = [.init(number: 3, target: .command("power.wake")), .init(number: 4, target: .combo(.init(keyCode: 33, modifiers: UInt32(cmdKey))))]
        func e(_ n: Int64) throws -> CGEvent { let e = try #require(CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown, mouseCursorPosition: .zero, mouseButton: .center)); e.setIntegerValueField(.mouseEventButtonNumber, value: n); return e }
        #expect(r.apply(.otherMouseDown, try e(3)) == .command("power.wake")); #expect(r.apply(.otherMouseUp, try e(3)) == .drop); #expect(r.apply(.otherMouseDown, try e(4)) == .press(.init(keyCode: 33, modifiers: UInt32(cmdKey)))); #expect(r.apply(.otherMouseDown, try e(2)) == .pass)
    }
    @Test func inputRulesNeedPermission() async { let (s, _, _, _, m) = rig(granted: []); guard case .denied = await s.commands.run("peripherals.toggleRules") else { Issue.record("ran without permission"); return }; #expect(!m.model.tapRunning) }
    @Test func macrosPlayInOrderAndStopAtPasswords() async {
        let (s, _, _, k, m) = rig(), a = KeyCombo(keyCode: 0, modifiers: UInt32(cmdKey)), b = KeyCombo(keyCode: 8, modifiers: UInt32(cmdKey)); m.macros = [.init(name: "Copy all", steps: [.init(combo: a, delay: 0), .init(combo: b, delay: 0)])]
        guard case .needsConfirmation(let p) = await s.commands.run("peripherals.playMacro", inputs: ["name": "copy all"]) else { Issue.record("no preview"); return }; #expect(p.changes[0].to == "⌘A ⌘C")
        #expect(await s.commands.run("peripherals.playMacro", inputs: ["name": "copy all"], confirmed: true).succeeded); #expect(k.pressed == [a, b]); k.blocked = true
        #expect(!(await s.commands.run("peripherals.playMacro", inputs: ["name": "copy all"], confirmed: true)).succeeded); #expect(k.pressed.count == 2)
    }
    @Test func typingSpeedCountsOnlyPresses() throws {
        var c = TypingCounter(); let t = Date(timeIntervalSince1970: 0); for i in 0..<150 { c.press(at: t.addingTimeInterval(Double(i) * 0.2)) }; #expect(abs(try #require(c.average) - 60) < 1); c.press(at: t.addingTimeInterval(600)); #expect(abs(try #require(c.average) - 60) < 2, "pauses do not count")
        let (s, _, _, _, m) = rig(); m.setTyping(on: true); for i in 0..<60 { m.typed(at: t.addingTimeInterval(Double(i) * 0.25)) }; m.setTyping(on: false); #expect(s.history.points("typing.wpm").count == 1); #expect(s.log.entries().isEmpty)
    }
    @Test func shortcutViewerIgnoresPlainTyping() async throws {
        let (_, _, _, _, m) = rig(); func key(_ f: NSEvent.ModifierFlags) throws -> KeyCombo? { KeyCombo(event: try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: f, timestamp: 0, windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))) }
        m.show(try key([])); #expect(m.model.lastCombo == nil); m.show(try key(.shift)); #expect(m.model.lastCombo == nil); m.show(try key([.command, .shift])); #expect(m.model.lastCombo == "⇧⌘A")
    }
    @Test func customCombinationsBindCommands() throws {
        let (s, _, _, _, _) = rig(), c = KeyCombo(keyCode: UInt32(kVK_ANSI_G), modifiers: UInt32(cmdKey | optionKey)); try s.hotKeys.bind("peripherals.hints", to: c); #expect(s.hotKeys.bindings["peripherals.hints"] == c); #expect(throws: Problem.self) { try s.hotKeys.bind("power.wake", to: c) }
    }
    @Test func hintLabelsAreUniqueAndPrefixFree() { for n in [3, 9, 10, 81, 200] { let l = Hints.labels(n); #expect(l.count == n); #expect(Set(l).count == n); #expect(Set(l.map(\.count)).count == 1) } }
    @Test func bluetoothTogglesByName() async { let (s, d, _, _, _) = rig(); #expect(await s.commands.run("peripherals.bluetooth", inputs: ["device": "example headphones"]).message == "Example headphones connected"); #expect(d.blue[0].connected) }
    @Test func controllerBatteryIsHonest() { #expect(ControllerState.batteryText(level: 0, state: .unknown) == nil); #expect(ControllerState.batteryText(level: 0.5, state: .charging) == "50%, charging"); _ = ControllerState.read() }
    @Test func lightingDesignIsPreviewOnly() {
        let p = LightingPattern(name: "x", effect: .wave, a: 0x000000, b: 0xFFFFFF, speed: 1); #expect(p.color(x: 0, y: 0, t: 0) == 0); #expect(p.color(x: 0.5, y: 0, t: 0) == 0xFFFFFF); #expect(p.color(x: 0, y: 0, t: 0.5) == 0xFFFFFF)
        let (s, _, _, _, _) = rig(); #expect(!s.controls.controls.keys.contains { $0.hasPrefix("lighting") })
    }
}

/// Every section of every page draws in an isolated suite, narrow and wide, light and dark.
/// Set WS_RENDER_DIR to keep the images for inspection.
@MainActor @Suite struct RenderTests {
    @Test(arguments: ["monitor", "performance", "displays", "peripherals", "power"]) func pagesRender(_ id: String) async throws {
        let s = suite(WSSystemModules), monitor = try #require(s.host.module(MonitorModule.self)), power = try #require(s.host.module(PowerModule.self))
        (power.source as? SimulatedPower)?.log = PowerTests.log.split(separator: "\n").compactMap { SleepEvent(String($0)) }
        for i in 0..<40 { s.history.append("power.level", 90 - Double(i), at: .now.addingTimeInterval(Double(i - 40) * 1200)); s.history.append("power.battery", i < 20 ? -8 : 20, at: .now.addingTimeInterval(Double(i - 40) * 1200)) }
        for _ in 0..<30 { monitor.ingest(monitor.source.read(), monitor.source.processes()) }
        let pages: [(String, AnyView)] = switch id {
        case "monitor": ["Overview", "Processes", "Hardware", "Alerts"].map { ($0, AnyView(MonitorPage(module: monitor, section: $0))) }
        case "performance": ["Profiles", "Apps", "Benchmark", "Schedule"].map { ($0, AnyView(PerformancePage(module: s.host.module(PerformanceModule.self)!, section: $0))) }
        case "displays": ["Displays", "Adjust", "Layouts", "Diagnostics"].map { ($0, AnyView(DisplaysPage(module: s.host.module(DisplaysModule.self)!, section: $0))) }
        case "peripherals": ["Devices", "Keyboard", "Mouse", "Controller", "Lighting"].map { ($0, AnyView(PeripheralsPage(module: s.host.module(PeripheralsModule.self)!, section: $0))) }
        default: ["Now", "Keep awake", "History", "Sleep", "Automatic"].map { ($0, AnyView(PowerPage(module: power, section: $0))) }
        }
        for (name, page) in pages { for (w, dark) in [(700.0, true), (1200.0, false)] {
            let host = NSHostingView(rootView: page.environment(s).environment(\.theme, s.themes.resolve(systemIsDark: dark)).environment(\.colorScheme, dark ? .dark : .light).frame(width: w, height: 900))
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua); host.frame = .init(x: 0, y: 0, width: w, height: 900)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true); window.isReleasedWhenClosed = false; window.contentView = host
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(80)); host.layoutSubtreeIfNeeded()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: rep)
            var tones = Set<Int>(); for x in stride(from: 10, to: rep.pixelsWide, by: 23) { for y in stride(from: 10, to: rep.pixelsHigh, by: 17) { if let c = rep.colorAt(x: x, y: y) { tones.insert(Int(c.brightnessComponent * 50)) } } }
            #expect(tones.count > 3, "\(id) \(name) at \(w) looks blank")
            if let dir = ProcessInfo.processInfo.environment["WS_RENDER_DIR"] { try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: dir).appending(path: "\(id)-\(name)-\(Int(w)).png")) }
        } }
    }
}
