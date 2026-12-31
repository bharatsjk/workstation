import Foundation
import Testing
@testable import WSCore

@MainActor final class Probe: WorkstationModule {
    static let info = ModuleInfo("probe", "Probe", group: .system, symbol: "gauge", summary: "Test module")
    let scope = ModuleScope(); let suite: Suite; var ticks = 0
    var stored = ["level": "1"]
    init(suite: Suite) { self.suite = suite }
    var commands: [Command] {
        [Command("probe.read", "Read level", module: "probe") { _ in CommandResult("Level \(self.stored["level"]!)") },
         Command("probe.wipe", "Wipe level", module: "probe", effect: .irreversible, preview: { _ in CommandPreview("Wipe?", changes: [Change("Level", to: "gone", reversible: false)]) }) { _ in self.stored["level"] = "0"; return CommandResult("Wiped") },
         Command("probe.slow", "Slow", module: "probe") { _ in try await Task.sleep(for: .seconds(30)); return CommandResult("no") },
         Command("probe.echo", "Echo", module: "probe", inputs: [CommandInput("text", "Text")]) { CommandResult($0["text"]!) },
         Command("probe.tile", "Tile", module: "probe", permissions: [.accessibility]) { _ in CommandResult("Tiled") }]
    }
    func activate() { scope.every(0.01) { [weak self] in self?.ticks += 1 }; suite.readings.publish(Reading("probe.x", module: "probe", label: "X", value: "1")) }
    func makeView() -> AnyView { AnyView(EmptyView()) }
}
import SwiftUI

/// A pretend device with a settable value.
@MainActor final class Fake { var value: String?; var failWrites = false; var writes = 0
    init(_ v: String?) { value = v }
    func control(_ id: String) -> SettingControl {
        SettingControl(id, id.capitalized, read: { self.value }, write: { if self.failWrites { throw Problem("Refused") }; self.writes += 1; self.value = $0 })
    }
}
@MainActor func rig(_ values: [String: String?]) -> (Suite, [String: Fake]) {
    let s = Suite.testing(); var f: [String: Fake] = [:]
    for (k, v) in values { f[k] = Fake(v); s.controls.register([f[k]!.control(k)], module: "fake") }
    return (s, f)
}
func mode(_ id: String, _ sets: [(String, String)], minutes: Int? = nil) -> ModeDefinition {
    ModeDefinition(id: id, name: id.capitalized, symbol: "circle", summary: "", actions: sets.map { ModeAction($0.0, $0.0, .set(control: $0.0, value: $0.1)) }, minutes: minutes)
}

@MainActor @Suite struct RegistryTests {
    /// Cancelling at any moment around launch must not leave the process behind.
    @Test func cancelledToolsNeverKeepRunning() async throws {
        let mark = "31\(Int.random(in: 1000...9999))"
        for n in 0..<12 { let t = Task { try await Tool.run("/bin/sleep", [mark]) }; if n % 3 > 0 { try await Task.sleep(for: .microseconds(n * 400)) }; t.cancel(); _ = await t.result }
        #expect(try await Tool.run("/usr/bin/pgrep", ["-f", "sleep \(mark)"]).out.isEmpty)
    }
    @Test func everyCallerGetsTheSameChecks() async {
        let s = WSCore.Suite.testing(modules: [Probe.self])
        #expect(await s.commands.run("probe.read").message == "Level 1")
        guard case .needsConfirmation = await s.commands.run("probe.wipe") else { Issue.record("no preview"); return }
        #expect(await s.commands.run("probe.read").message == "Level 1")
        guard case .denied = await s.commands.run("probe.read", caller: .agent("local")) else { Issue.record("agent not gated"); return }
        s.commands.setGrants(["probe.read"], for: "agent.local")
        #expect(await s.commands.run("probe.read", caller: .agent("local")).succeeded)
        guard case .needsInput = await s.commands.run("probe.echo") else { Issue.record("no input request"); return }
        #expect(await s.commands.run("probe.echo", inputs: ["text": "hi"]).message == "hi")
        #expect(await s.commands.run("probe.wipe", confirmed: true).succeeded)
        #expect(await s.commands.run("probe.read").message == "Level 0")
    }
    @Test func deniedPermissionExplainsItself() async {
        let s = WSCore.Suite.testing(modules: [Probe.self])
        guard case .denied(let m) = await s.commands.run("probe.tile") else { Issue.record("ran without permission"); return }
        #expect(m.contains("Accessibility"))
        #expect(await WSCore.Suite.testing(granted: [.accessibility], modules: [Probe.self]).commands.run("probe.tile").succeeded)
    }
    @Test func commandsCanBeCancelled() async throws {
        let s = WSCore.Suite.testing(modules: [Probe.self])
        let t = Task { await s.commands.run("probe.slow") }
        while s.commands.running["probe.slow"] == nil { try await Task.sleep(for: .milliseconds(2)) }
        s.commands.cancel("probe.slow")
        guard case .cancelled = await t.value else { Issue.record("not cancelled"); return }
        #expect(s.commands.running.isEmpty)
    }
    @Test func historyFavoritesAndFrequency() async {
        let s = WSCore.Suite.testing(modules: [Probe.self])
        for _ in 0..<3 { await s.commands.run("probe.read") }
        await s.commands.run("probe.echo", inputs: ["text": "private words"])
        #expect(s.commands.history.count == 4)
        #expect(s.commands.frequency()["probe.read"]! > s.commands.frequency()["probe.echo"]!)
        s.commands.toggleFavorite("probe.echo"); #expect(s.commands.favorites == ["probe.echo"])
        #expect(!s.log.export().contains("private words"))
    }
    @Test func disablingAModuleStopsEverything() async throws {
        let s = WSCore.Suite.testing(modules: [Probe.self])
        let probe = s.host.module(Probe.self)!, scope = probe.scope
        for _ in 0..<200 where probe.ticks == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(probe.ticks > 0)
        s.host.setOn("probe", false)
        let frozen = probe.ticks; try await Task.sleep(for: .milliseconds(80))
        #expect(probe.ticks == frozen); #expect(scope.activeCount == 0)
        #expect(s.commands.commands.isEmpty); #expect(s.readings.values.isEmpty); #expect(!s.host.isOn("probe"))
    }
}

@MainActor @Suite struct ModeTests {
    @Test func previewReadsAndNeverWrites() async {
        let (s, f) = rig(["a": "1", "b": "9", "gone": nil])
        let plan = await s.modes.plan(mode("m", [("a", "2"), ("b", "9"), ("gone", "1"), ("absent", "1")]))
        #expect(plan.steps.map(\.canRun) == [true, false, false, false])
        #expect(plan.steps[0].current == "1"); #expect(f.values.allSatisfy { $0.writes == 0 })
    }
    @Test func restoreReturnsOwnedAndKeepsManual() async {
        let (s, f) = rig(["a": "1", "b": "1"])
        await s.modes.activate(await s.modes.plan(mode("m", [("a", "2"), ("b", "2")])))
        #expect(f["a"]!.value == "2"); f["b"]!.value = "7"
        let r = await s.modes.restoreAll()
        #expect(f["a"]!.value == "1"); #expect(f["b"]!.value == "7")
        #expect(Set(r.map(\.outcome)) == [.done, .keptManual]); #expect(s.modes.active == nil)
    }
    @Test func overlappingModesUnwindInAnyOrder() async {
        for firstOut in [0, 1] {
            let (s, f) = rig(["a": "1"])
            await s.modes.activate(await s.modes.plan(mode("x", [("a", "2")])))
            let p = await s.modes.plan(mode("y", [("a", "3")]))
            #expect(p.conflicts.count == 1); #expect(p.defaultSelection.isEmpty)
            await s.modes.activate(p, accepting: ["a"])
            let ids = s.modes.sessions.map(\.id)
            await s.modes.restore(ids[firstOut]); #expect(f["a"]!.value == (firstOut == 0 ? "3" : "2"))
            await s.modes.restore(ids[1 - firstOut]); #expect(f["a"]!.value == "1")
        }
    }
    @Test func partialFailureStillRestores() async {
        let (s, f) = rig(["a": "1", "b": "1"]); f["b"]!.failWrites = true
        let r = await s.modes.activate(await s.modes.plan(mode("m", [("a", "2"), ("b", "2")])))
        #expect(r.map(\.outcome) == [.done, .failed])
        await s.modes.restoreAll(); #expect(f["a"]!.value == "1"); #expect(s.modes.unfinished.isEmpty)
    }
    @Test func rapidSwitchesSerialize() async {
        let (s, f) = rig(["a": "0"])
        await withTaskGroup(of: Void.self) { g in for i in 1...8 { g.addTask { await s.modes.switchTo(mode("m\(i)", [("a", "\(i)")]), accepting: ["a"]) } } }
        await s.modes.restoreAll()
        #expect(f["a"]!.value == "0"); #expect(s.modes.unfinished.isEmpty)
    }
    @Test func journalSurvivesRestart() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ws-\(UUID())"); defer { try? FileManager.default.removeItem(at: dir) }
        let device = Fake("1")
        do { let s = try WSCore.Suite(directory: dir, isolated: true); s.controls.register([device.control("a")], module: "f")
            await s.modes.activate(await s.modes.plan(mode("m", [("a", "2")]))) }
        let s = try WSCore.Suite(directory: dir, isolated: true)
        #expect(s.modes.unfinished.count == 1); #expect(s.modes.active?.mode == "m"); #expect(device.value == "2")
        // Device missing at first, then back.
        #expect(await s.modes.restoreAll().first?.outcome == .failed); #expect(s.modes.unfinished.count == 1)
        s.controls.register([device.control("a")], module: "f")
        await s.modes.restoreAll(); #expect(device.value == "1"); #expect(s.modes.unfinished.isEmpty)
    }
    @Test func timedModeRestoresItself() async throws {
        let (s, f) = rig(["a": "1"])
        await s.modes.activate(await s.modes.plan(mode("m", [("a", "2")], minutes: 0)))
        for _ in 0..<200 where f["a"]!.value != "1" { try await Task.sleep(for: .milliseconds(10)) }
        #expect(f["a"]!.value == "1"); #expect(s.modes.sessions.isEmpty)
    }
}

@MainActor @Suite struct ServiceTests {
    @Test func cancelledWakeTimerReleasesAssertion() async throws {
        let b = SimulatedWake(), w = WakeKeeper(backend: b)
        let id = try w.start("Build", seconds: 60); #expect(b.held.count == 1)
        w.stop(id); #expect(b.held.isEmpty); #expect(w.sessions.isEmpty)
        try w.start("Short", seconds: 0.02); for _ in 0..<100 where !b.held.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(b.held.isEmpty)
        try w.start("Quit", seconds: nil); w.stopAll(); #expect(b.held.isEmpty)
    }
    /// Uses the real power API on this process only. Prevents nothing beyond the test.
    @Test func realAssertionIsReleased() async throws {
        let w = WakeKeeper(backend: SystemWake()), tag = "ws-test-\(UUID().uuidString)"
        func listed() async throws -> Bool { try await Tool.run("/usr/bin/pmset", ["-g", "assertions"]).out.contains(tag) }
        let id = try w.start(tag, seconds: 30); #expect(try await listed())
        w.stop(id); #expect(try await !listed())
    }
    @Test func redactsSecretsInLogs() {
        let s = WSCore.Suite.testing()
        s.log.write(.error, "password=hunter2 key sk-abcdefghijklmnop mail a.b@example.com /Users/someone/x Authorization: Bearer abcdefghijklmnopqrst 4111 1111 1111 1111")
        let t = s.log.export()
        for bad in ["hunter2", "sk-abc", "example.com", "someone", "abcdefghijklmnopqrst", "4111 1111"] { #expect(!t.contains(bad), "\(bad)") }
    }
    @Test func vaultRoundTripAndTamper() throws {
        let v = try Vault(secrets: MemorySecrets()); let sealed = try v.seal(Data("note".utf8))
        #expect(try v.open(sealed) == Data("note".utf8)); #expect(sealed.range(of: Data("note".utf8)) == nil)
        var bad = sealed; bad[bad.count - 1] ^= 1; #expect(throws: (any Error).self) { try v.open(bad) }
        let salt = Data("salt".utf8)
        #expect(throws: (any Error).self) { try Vault(passphrase: "b", salt: salt).open(try Vault(passphrase: "a", salt: salt).seal(Data([1]))) }
    }
    @Test func settingsPersistExportAndImport() throws {
        let s = WSCore.Suite.testing(); s.settings.set("a", 3); s.settings.set("notes.items", ["secret"])
        #expect(s.settings.exportAll()["a"] == "[3]"); #expect(s.settings.exportAll()["notes.items"] == nil)
        let t = WSCore.Suite.testing(); try t.settings.importAll(s.settings.exportAll()); #expect(t.settings.get("a", 0) == 3)
        #expect(throws: (any Error).self) { try t.settings.importAll(["a": "[9]", "b": "{oops"]) }; #expect(t.settings.get("a", 0) == 3)
    }
    @Test func shortcutConflictsAreCaught() throws {
        let s = WSCore.Suite.testing(), c = KeyCombo(keyCode: 49, modifiers: 2048)
        try s.hotKeys.bind("one", to: c); #expect(throws: (any Error).self) { try s.hotKeys.bind("two", to: c) }
        #expect(KeyCombo(keyCode: 49, modifiers: 256).knownConflict == "Spotlight"); #expect(c.display == "⌥Space")
        try s.hotKeys.bind("one", to: nil); try s.hotKeys.bind("two", to: c)
    }
    @Test func toolsTimeOutAndCancel() async throws {
        #expect(try await Tool.run("/bin/echo", ["a b;$HOME"]).out == "a b;$HOME\n")
        await #expect(throws: Problem.self) { try await Tool.run("/bin/sleep", ["20"], timeout: 0.2) }
        await #expect(throws: Problem.self) { try await Tool.run("/nope/tool") }
        let t = Task { try await Tool.run("/bin/sleep", ["20"]) }; try await Task.sleep(for: .milliseconds(100)); t.cancel()
        await #expect(throws: CancellationError.self) { try await t.value }
    }
    @Test func fuzzyRanksSensibly() {
        #expect(Fuzzy.score("bo3", "BO3 Launcher") > Fuzzy.score("bo3", "Combo 32")); #expect(Fuzzy.score("vsc", "Visual Studio Code") > 0)
        #expect(Fuzzy.score("saf", "Safari") > Fuzzy.score("saf", "System Affinity")); #expect(Fuzzy.score("xyz", "Safari") == 0); #expect(Fuzzy.score("safari", "Safari") == 1)
        #expect(Fuzzy.score("resume", "Résumé") > 0.9)
    }
    @Test func historyIsBounded() {
        let s = WSCore.Suite.testing(); for i in 0..<300 { s.history.append("x", Double(i), at: Date(timeIntervalSince1970: Double(i)), limit: 100) }
        #expect(s.history.points("x").count <= 100); #expect(s.history.points("x").last?.value == 299)
        for i in 0..<500 { s.readings.push("y", Double(i)) }; #expect(s.readings.series["y"]!.count == Readings.seriesLimit)
    }
    @Test func themesStayReadable() throws {
        for p in [Palette.noir, .oled, .heritage, .bordeaux, .ivory] {
            for bg in [p.base, p.raised, p.lifted] { #expect(Palette.contrast(p.ink, bg) >= 7); #expect(Palette.contrast(p.inkSoft, bg) >= 4.5); #expect(Palette.contrast(p.accent, bg) >= 4.5) ; #expect(Palette.contrast(p.danger, bg) >= 4.5) }
            #expect(Palette.contrast(p.onAccent, p.accent) >= 4.5)
        }
        let t = WSCore.Suite.testing().themes
        #expect(t.resolve(systemIsDark: true).palette == .noir); #expect(t.resolve(systemIsDark: false).palette == .ivory)
        var faint = Palette.noir; faint.ink = 0x222222
        #expect(throws: (any Error).self) { try t.importTheme(JSONEncoder().encode(faint)) }
        try t.importTheme(JSONEncoder().encode(Palette.heritage)); #expect(t.resolve(systemIsDark: true).palette == .heritage); t.reset(); #expect(t.imported == nil)
    }
}

/// Each of these once failed. Found by a review of the finished code.
@MainActor @Suite struct ReviewFindings {
    @Test func sharedSettingsCannotGrantAnything() throws {
        let s = Suite.testing(); s.settings.set("automation.workflows", [["id": "mine", "name": "Mine"]])
        let hostile = ["theme.name": "[\"heritage\"]", "grants.workflow.w1": "[[\"terminal.run\"]]", "automation.approvals.w1": "[[\"x\"]]", "automation.triggers": "[true]", "ai.agent.enabled": "[true]", "clipboard.capture": "[true]", "module.capture": "[true]", "terminal.profiles": "[[]]", "privacy.lock": "[false]", "automation.workflows": "[[{\"id\":\"w1\",\"name\":\"Theirs\",\"isEnabled\":true}]]"]
        #expect(SettingsStore.review(hostile).taken == ["automation.workflows", "theme.name"]); try s.settings.importShared(hostile)
        #expect(s.settings.get("theme.name", "") == "heritage" && !s.settings.get("automation.triggers", false) && !s.settings.get("ai.agent.enabled", false) && !s.settings.get("clipboard.capture", false) && s.commands.grants(for: "workflow.w1").isEmpty)
        struct W: Codable { var id: String, name: String, isEnabled: Bool? }; let w = s.settings.get("automation.workflows", [W]())
        #expect(w.map(\.name) == ["Mine", "Theirs"]); #expect(w[1].id != "w1" && w[1].isEnabled == false)
    }
    @Test func aCommandCanSkipItsPreviewForPeopleOnly() async {
        let s = Suite.testing(); var c = Command("t.type", "Type", module: "t", preview: { _ in CommandPreview("Run?") }) { _ in CommandResult("ran") }; c.previewsForUser = false
        s.commands.register([c]); s.commands.setGrants(["t.type"], for: "workflow.w"); #expect(await s.commands.run("t.type").succeeded)
        guard case .needsConfirmation = await s.commands.run("t.type", caller: .workflow("w")) else { Issue.record("a workflow skipped the preview"); return }
    }
    @Test func aGateRefusesEveryCaller() async {
        let s = Suite.testing(); s.commands.register([Command("t.x", "X", module: "t") { _ in CommandResult("ran") }]); s.commands.gate = { $0.module == "t" ? "Locked" : nil }
        #expect(await s.commands.run("t.x", confirmed: true).message == "Locked")
    }
    @Test func aManualChangeBetweenModesIsKept() async {
        let (s, f) = rig(["x": "1"]); func mode(_ id: String, _ v: String) -> ModeDefinition { .init(id: id, name: id, symbol: "circle", summary: "", actions: [.init("a", "X", .set(control: "x", value: v))]) }
        let a = mode("a", "2"), b = mode("b", "4"); let pa = await s.modes.plan(a); await s.modes.activate(pa); f["x"]!.value = "3"
        let pb = await s.modes.plan(b); await s.modes.activate(pb, accepting: Set(pb.steps.map(\.id)))
        #expect(f["x"]!.value == "4"); let first = s.modes.sessions.first { $0.mode == "a" }!.id; await s.modes.restore(first); #expect(f["x"]!.value == "4"); await s.modes.restoreAll(); #expect(f["x"]!.value == "3")
    }
    @Test func aFailedRollbackStaysOpenUntilItWorks() async {
        let s = Suite.testing(); final class Box { var v = "1", broken = true }; let b = Box()
        s.controls.register([SettingControl("half", "Half", read: { b.v }, write: { if b.broken { b.v = "partial"; throw Problem("Lost the device") }; b.v = $0 })], module: "t")
        await s.modes.activate(await s.modes.plan(.init(id: "m", name: "M", symbol: "circle", summary: "", actions: [.init("a", "Half", .set(control: "half", value: "2"))])))
        #expect(b.v == "partial" && s.modes.unfinished.map(\.status) == [.restoreFailed]); b.broken = false; await s.modes.restoreAll(); #expect(b.v == "1" && s.modes.unfinished.isEmpty)
    }
}
