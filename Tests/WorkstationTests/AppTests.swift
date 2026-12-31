import AppKit
import Foundation
import SwiftUI
import Testing
import WSCore
@testable import WSFiles
@testable import Workstation

@MainActor private func shell(_ extra: [WorkstationModule.Type] = [], granted: Set<PermissionKind> = []) -> WSCore.Suite {
    .testing(granted: granted, modules: [ModesModule.self, LauncherModule.self, ProductivityModule.self, PrivacyModule.self] + extra)
}
private extension PaletteItem {
    var command: String? { if case .command(let c, _) = action { c } else { nil } }
    var inputs: Inputs { if case .command(_, let i) = action { i } else { [:] } }
}
private func temp() -> URL { let u = FileManager.default.temporaryDirectory.appending(path: "ws-app-\(UUID())"); try! FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u }

@Suite struct AnswerTests {
    @Test func calculatorHandlesPrecedenceAndRejectsNonsense() {
        let good: [(String, Double)] = [("2+3*4", 14), ("(2+3)*4", 20), ("2^3^2", 512), ("-2^2", -4), ("200+10%", 220), ("200-10%", 180), ("50%*80", 40), ("sqrt(81)", 9), ("1,200/4", 300), ("10 ÷ 4", 2.5), ("2*pi", 2 * .pi)]
        for (e, v) in good { #expect(abs((Calculator.evaluate(e) ?? .nan) - v) < 1e-9, "\(e)") }
        for bad in ["", "42", "1/0", "2+", "(2+3", "bo3", "rm -rf /", "1e999*2", String(repeating: "(", count: 200)] { #expect(Calculator.evaluate(bad) == nil, "\(bad)") }
        #expect(Calculator.format(0.1 + 0.2) == "0.3")
    }
    @Test func unitsConvertWithinOneKind() {
        #expect(abs(UnitConverter.convert("5 km in mi")!.value - 3.106856) < 1e-4); #expect(abs(UnitConverter.convert("72 f to c")!.value - 22.2222) < 1e-3)
        #expect(UnitConverter.convert("1 gib in mib")!.value == 1024); #expect(abs(UnitConverter.convert("100 mbps to mb/s")!.value - 12.5) < 1e-9)
        #expect(UnitConverter.convert("5 km in kg") == nil); #expect(UnitConverter.convert("5 mb to mbps") == nil); #expect(UnitConverter.convert("hello") == nil)
    }
    @Test func currencyUsesDatedRates() throws {
        let xml = "<Cube time='2026-12-29'>" + [("USD", 1.25), ("GBP", 0.8), ("JPY", 160), ("CHF", 0.9), ("CAD", 1.5), ("AUD", 1.6)].map { "<Cube currency='\($0.0)' rate='\($0.1)'/>" }.joined()
        let r = try Rates.parse(xml); #expect(r.date == "2026-12-29"); #expect(r.convert("20 usd to eur") == "16.00 EUR"); #expect(r.convert("10 gbp in usd") == "15.62 USD" || r.convert("10 gbp in usd") == "15.63 USD")
        #expect(throws: (any Error).self) { try Rates.parse("<html>offline</html>") }
    }
    @Test func phrasesBecomePreviewedCommands() {
        #expect(Phrases.interpret("keep my mac awake for 2 hours") == .init(command: "power.wake", inputs: ["minutes": "120"], reading: "Keep this Mac awake for 120 minutes"))
        #expect(Phrases.interpret("note: Buy Cables")?.inputs["text"] == "Buy Cables"); #expect(Phrases.interpret("start gaming mode")?.inputs["mode"] == "gaming")
        #expect(Phrases.interpret("move window to the other display")?.command == "windows.nextDisplay"); #expect(Phrases.interpret("delete everything") == nil)
    }
    @Test func symbolsComeFromUnicode() { #expect(Symbols.search("rocket").first?.character == "🚀"); #expect(Symbols.search("greek capital omega").contains { $0.character == "Ω" }); #expect(Symbols.search("").isEmpty) }
    @Test func webShortcutsEncodeAndStayOnTheWeb() {
        #expect(WebShortcut(keyword: "g", name: "", url: "https://a.com/?q={query}").resolve("a b&c=d")?.absoluteString == "https://a.com/?q=a%20b%26c%3Dd")
        #expect(WebShortcut(keyword: "x", name: "", url: "file:///{query}").resolve("etc") == nil)
    }
    @Test func snippetsExpandAndForgetOnReset() {
        var m = ExpansionMatcher([";sig": "Regards", ";s": "short"]); func type(_ s: String) -> (Int, String)? { var r: (Int, String)?; for c in s { if let x = m.type(String(c)) { r = (x.delete, x.insert) } }; return r }
        m = ExpansionMatcher([";sig": "Regards"]); #expect(type("hello ;sig")! == (4, "Regards")); #expect(type(";si\u{8}ig")! == (4, "Regards"))
        _ = type(";si"); m.reset(); #expect(type("g") == nil); #expect(type(";s ig") == nil)
        #expect(!ExpansionMatcher.fill("{date} {uuid}").contains("{"))
    }
    @Test func dictionaryDefinesWords() { #expect(Definitions.lookUp("house")?.isEmpty == false); #expect(Definitions.lookUp("  ") == nil) }
    @Test func markdownParses() { #expect(MarkdownText.parse("# T\n- [x] a\n- b\n> q\n```\nx\n```") == [.heading(1, "T"), .check(true, "a"), .bullet("b"), .quote("q"), .code("x")]) }
}

@MainActor @Suite struct PaletteTests {
    @Test func searchRanksAndRunsByKeyboard() async {
        let s = shell(), m = PaletteModel(suite: s); var closed = 0; m.close = { closed += 1 }
        m.query = "48*2"; #expect(m.selection?.title == "96"); m.activate(); #expect(closed == 1); #expect(s.host.module(LauncherModule.self)!.calculations.first?.answer == "96")
        m.query = "stopwatch"; #expect(m.selection?.id == "productivity.stopwatch"); let n = m.items.count; m.move(-1); #expect(m.selected == n - 1); m.move(1); #expect(m.selected == 0)
        m.query = "zzqqxx"; await m.settle(); #expect(m.items.isEmpty); m.back(); #expect(closed == 2)
    }
    @Test func aliasesFavoritesAndWebShortcutsAppear() async {
        let s = shell(), l = s.host.module(LauncherModule.self)!, m = PaletteModel(suite: s)
        l.aliases["sw"] = "productivity.stopwatch"; m.query = "sw"; #expect(m.items.first?.group == "Alias")
        m.query = "wiki brass"; await m.settle(); #expect(m.items.contains { $0.title.contains("Wikipedia") })
        s.commands.toggleFavorite("productivity.pomodoro"); m.query = ""; #expect(m.items.first?.id == "productivity.pomodoro")
        s.settings.set("recents", ["/Applications/Example.app"]); m.query = "exampl"; await m.settle(); #expect(m.items.contains { $0.group == "Recent" })
        m.query = "bluetooth"; await m.settle(); #expect(m.items.contains { $0.group == "Settings" })
        m.query = "gaming"; await m.settle(); #expect(m.items.contains { $0.title == "Gaming mode" })
    }
    @Test func unavailableCommandsSayWhy() async { let m = PaletteModel(suite: shell()); m.query = "restore previous"; #expect(m.selection?.disabled == "No mode has changed anything"); m.activate(); if case .search = m.stage {} else { Issue.record("ran an unavailable command") } }
    @Test func inputsThenResult() async throws {
        let s = shell(), m = PaletteModel(suite: s); m.query = "quick note"; m.activate()
        for _ in 0..<100 { if case .input = m.stage { break }; try await Task.sleep(for: .milliseconds(5)) }
        guard case .input = m.stage else { Issue.record("no form"); return }
        m.values["text"] = "hello"; m.activate(); for _ in 0..<100 { if case .message = m.stage { break }; try await Task.sleep(for: .milliseconds(5)) }
        #expect(s.host.module(ProductivityModule.self)!.notes.first?.text == "hello")
    }
    @Test func fileSearchWalksAFolder() async throws {
        let d = temp(); defer { try? FileManager.default.removeItem(at: d) }; try Data().write(to: d.appending(path: "Budget 2026.txt")); try Data().write(to: d.appending(path: "other.txt"))
        let l = shell().host.module(LauncherModule.self)!; #expect(try await l.files(named: "budget", in: d).map(\.lastPathComponent) == ["Budget 2026.txt"])
        #expect(await l.suite.commands.run("launcher.open", inputs: ["path": d.path + "/missing"]).message.contains("no longer there"))
        #expect(await l.suite.commands.run("launcher.open", inputs: ["path": d.path]).succeeded); #expect(l.recents.first == d.path)
    }
    @Test func extensionsNeedApprovalAndStopWhenChanged() async throws {
        let s = shell(), l = s.host.module(LauncherModule.self)!, d = l.extensionRoot.appending(path: "hello"); defer { try? FileManager.default.removeItem(at: s.dataDirectory) }
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true); let exe = d.appending(path: "run.sh")
        try Data("#!/bin/sh\necho \"hi $1\"\n".utf8).write(to: exe); try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        try Data(#"{"id":"demo.hello","name":"Hello","version":"1","commands":[{"id":"hi","title":"Say hi","executable":"run.sh","arguments":["{input}"],"input":"Name"}]}"#.utf8).write(to: d.appending(path: "extension.json"))
        l.loadExtensions(); #expect(s.commands.commands["ext.demo.hello.hi"] == nil)
        let x = Extensions.scan(l.extensionRoot).first!; l.approved[x.id] = x.digest; l.loadExtensions()
        #expect(await s.commands.run("ext.demo.hello.hi", inputs: ["input": "a; ls"]).message == "hi a; ls")
        try Data("#!/bin/sh\necho changed\n".utf8).write(to: exe); #expect(!(await s.commands.run("ext.demo.hello.hi", inputs: ["input": "x"])).succeeded)
        // A helper the script loads is part of what was approved.
        try Data("one".utf8).write(to: d.appending(path: "lib.txt")); let one = Extensions.scan(l.extensionRoot).first!.digest; try Data("two".utf8).write(to: d.appending(path: "lib.txt")); #expect(Extensions.scan(l.extensionRoot).first!.digest != one)
        try FileManager.default.createSymbolicLink(atPath: d.path + "/out", withDestinationPath: "/etc"); #expect(Extensions.scan(l.extensionRoot).isEmpty)
        #expect(Extensions.inside("../../bin/sh", d) == nil); #expect(Extensions.inside("/bin/sh", d) == nil)
    }
}

@MainActor @Suite struct ProductivityTests {
    @Test func pomodoroCyclesAndSurvivesSleep() {
        let t0 = Date(timeIntervalSince1970: 0); var t = TimerState(phase: .focus, ends: t0 + 1500, length: 1500, cycles: true)
        #expect(t.remaining(t0 + 600) == 900); t.pause(t0 + 600); #expect(t.remaining(t0 + 5000) == 900); t.resume(t0 + 5000); #expect(t.isOver(t0 + 5900)); #expect(!t.isOver(t0 + 5899))
        var phases: [TimerState.Phase] = []; var c: TimerState? = t; for _ in 0..<8 { c = c?.following(t0); phases.append(c!.phase) }
        #expect(phases == [.rest, .focus, .rest, .focus, .rest, .focus, .longRest, .focus]); #expect(TimerState(phase: .countdown, ends: t0, length: 1).following(t0) == nil)
    }
    @Test func countdownFinishesAndRecordsFocus() async throws {
        let p = shell().host.module(ProductivityModule.self)!; p.timer = .init(phase: .focus, ends: .now + 0.05, length: 60)
        for _ in 0..<200 where p.timer != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(p.timer == nil); #expect(p.sessions.first?.completed == true); #expect(p.suite.notices.items.first?.title == "Focus finished")
        #expect(!(await p.suite.commands.run("productivity.countdown", inputs: ["minutes": "-3"])).succeeded)
    }
    @Test func alarmsPickTheNextDay() {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = .gmt; let wed = cal.date(from: .init(year: 2026, month: 12, day: 30, hour: 9))!
        #expect(Alarm(hour: 8, minute: 30, label: "").next(after: wed, calendar: cal) == cal.date(from: .init(year: 2026, month: 12, day: 31, hour: 8, minute: 30)))
        #expect(Alarm(hour: 10, minute: 0, label: "", weekdays: [2]).next(after: wed, calendar: cal) == cal.date(from: .init(year: 2027, month: 1, day: 4, hour: 10))); #expect(Alarm(hour: 1, minute: 0, label: "", on: false).next(after: wed) == nil)
    }
    @Test func stopwatchBanksTime() async throws { let p = shell().host.module(ProductivityModule.self)!; p.toggleStopwatch(); try await Task.sleep(for: .milliseconds(60)); p.lap(); p.toggleStopwatch(); let e = p.elapsed(.now); #expect(e >= 0.05); #expect(p.elapsed(.now + 100) == e); #expect(p.stopwatch.laps.count == 1) }
    @Test func usageKeepsNamesAndSecondsOnly() {
        let p = shell().host.module(ProductivityModule.self)!, now = Date.now; p.record("a", "Alpha", 60, on: now); p.record("a", "Alpha", 30, on: now); p.record("b", "Beta", 200, on: now); p.record("c", "Old", 500, on: now - 100 * 86400)
        #expect(p.usageTotals(days: 1).map(\.name) == ["Beta", "Alpha"]); #expect(p.usageTotals(days: 1)[1].seconds == 90); #expect(p.report(days: 7).contains("| Beta | 3:20 |")); #expect(!p.usageOn)
    }
    @Test func focusHidesOnlyChosenApps() async {
        let p = shell().host.module(ProductivityModule.self)!; p.blocked = ["com.example.game"]; #expect(!p.shouldHide("com.example.game"))
        #expect(await p.suite.commands.run("productivity.focus", inputs: ["minutes": "25"]).succeeded); #expect(p.shouldHide("com.example.game")); #expect(!p.shouldHide("com.example.editor")); p.stopTimer(); #expect(!p.shouldHide("com.example.game"))
    }
    @Test func agendaMergesSources() async {
        struct Fake: AgendaSource { func events(on d: Date) async throws -> [AgendaItem] { [.init(id: "e", title: "Call", start: d, detail: "Work", isReminder: false)] }; func reminders() async throws -> [AgendaItem] { [.init(id: "r", title: "Pay", start: .now - 60, detail: "", isReminder: true), .init(id: "z", title: "Someday", start: nil, detail: "", isReminder: true)] }; func complete(_ id: String) throws {} }
        let p = shell(granted: [.calendar, .reminders]).host.module(ProductivityModule.self)!; p.agenda = Fake(); p.tasks = [TaskItem(title: "Ship", due: .now + 60)]
        await p.loadAgenda(); #expect(p.today().map(\.title) == ["Pay", "Call", "Ship"])
        let q = shell().host.module(ProductivityModule.self)!; q.agenda = Fake(); await q.loadAgenda(); #expect(q.events.isEmpty)
    }
    @Test func worldClocks() { let d = Date(timeIntervalSince1970: 0); #expect(ProductivityPage.time("Asia/Tokyo", d).contains("9")); #expect(ProductivityPage.offset(TimeZone.current.identifier, d) == "Same time as here") }
    @Test func notesAndTasksPersist() async throws {
        let dir = temp(); defer { try? FileManager.default.removeItem(at: dir) }
        do { let s = try WSCore.Suite(directory: dir, isolated: true); s.host.register([ProductivityModule.self]); s.host.startEnabled(); await s.commands.run("productivity.note", inputs: ["text": "# Title\nbody"]); await s.commands.run("productivity.task", inputs: ["title": "Do it"]) }
        let s = try WSCore.Suite(directory: dir, isolated: true); s.host.register([ProductivityModule.self]); s.host.startEnabled(); let p = s.host.module(ProductivityModule.self)!
        #expect(p.notes.first?.title == "Title"); #expect(p.tasks.first?.title == "Do it"); #expect(await p.search("body").count == 1)
    }
}

@MainActor @Suite struct PrivacyTests {
    @Test func encryptedBackupRoundTrip() async throws {
        let d = temp(); defer { try? FileManager.default.removeItem(at: d) }; let s = shell(), p = s.host.module(PrivacyModule.self)!
        s.settings.set("notes.items", [Note(text: "private words")]); #expect(!(await s.commands.run("privacy.backup", inputs: ["folder": d.path])).succeeded)
        try p.setPassphrase("correct horse battery"); #expect(await s.commands.run("privacy.backup", inputs: ["folder": d.path]).succeeded)
        let f = try FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: nil)[0], raw = try Data(contentsOf: f); #expect(raw.range(of: Data("private words".utf8)) == nil)
        let t = shell(); #expect(throws: (any Error).self) { try Backup.restore(raw, passphrase: "wrong wrong wrong", into: t.settings) }; #expect(t.settings.get("notes.items", [Note]()).isEmpty)
        try t.host.module(PrivacyModule.self)!.setPassphrase("correct horse battery"); guard case .needsConfirmation = await t.commands.run("privacy.restoreBackup", inputs: ["path": f.path]) else { Issue.record("no preview"); return }
        #expect(await t.commands.run("privacy.restoreBackup", inputs: ["path": f.path], confirmed: true).succeeded); #expect(t.settings.get("notes.items", [Note]()).first?.text == "private words")
    }
    @Test func signaturesAndChecksums() async throws {
        let ok = try SignatureInfo.inspect(URL(filePath: "/System/Applications/Calculator.app")); #expect(ok.valid); #expect(ok.signer.contains("Software Signing") || ok.signer.contains("Apple"))
        let d = temp(); defer { try? FileManager.default.removeItem(at: d) }; let f = d.appending(path: "a"); try Data("abc".utf8).write(to: f)
        let want = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"; let s = shell(); #expect(await s.commands.run("privacy.verify", inputs: ["path": f.path, "sha256": want]).succeeded); #expect(!(await s.commands.run("privacy.verify", inputs: ["path": f.path, "sha256": "00"])).succeeded)
        let copy = d.appending(path: "echo"); try FileManager.default.copyItem(at: URL(filePath: "/bin/echo"), to: copy); var b = try Data(contentsOf: copy); b[b.count / 2] ^= 0xFF; try FileManager.default.removeItem(at: copy); try b.write(to: copy)
        #expect((try? SignatureInfo.inspect(copy).valid) != true)
    }
    @Test func privacyModePausesAndReturns() async {
        let s = shell(), p = s.host.module(PrivacyModule.self)!; s.commands.setGrants(["productivity.stopwatch"], for: "agent.local"); s.settings.set("usage.on", true)
        await s.commands.run("privacy.mode"); #expect(s.commands.grants(for: "agent.local").isEmpty); #expect(!s.host.module(ProductivityModule.self)!.usageOn)
        p.setPrivacy(false); #expect(s.commands.grants(for: "agent.local") == ["productivity.stopwatch"]); #expect(s.host.module(ProductivityModule.self)!.usageOn)
    }
    @Test func lockCoversPersonalPages() { let s = shell(), p = s.host.module(PrivacyModule.self)!; #expect(!p.isLocked("clipboard")); s.settings.set("privacy.lock", true); #expect(p.isLocked("clipboard")); #expect(!p.isLocked("monitor")); p.unlocked = true; #expect(!p.isLocked("clipboard")) }
    @Test func diagnosticsHoldNothingPersonal() async { let s = shell(); await s.commands.run("productivity.note", inputs: ["text": "my secret plan"]); s.log.write(.error, "token=abc123def456"); let r = Diagnostics.report(s); #expect(!r.contains("secret plan")); #expect(!r.contains("abc123")); #expect(r.contains("macOS")) }
}

@MainActor @Suite struct ShellTests {
    @Test func releaseFeedRespectsChannels() {
        func r(_ v: String, _ c: String) -> ReleaseFeed.Item { .init(version: v, channel: c, date: "", notes: "", url: "", sha256: String(repeating: "a", count: 64)) }
        let f = ReleaseFeed(releases: [r("1.1.0", "stable"), r("1.2.0-beta.2", "beta"), r("1.2.0-beta.10", "beta")]); #expect(f.update(for: "1.0.0", channel: "stable")?.version == "1.1.0"); #expect(f.update(for: "1.0.0", channel: "beta")?.version == "1.2.0-beta.10"); #expect(f.update(for: "1.1.0", channel: "stable") == nil)
        #expect(ReleaseFeed.newer("1.0.0", than: "1.0.0-rc.1")); #expect(!ReleaseFeed.newer("1.0", than: "1.0.0"))
    }
    @Test func navigationRemembers() { let s = shell(), n = Navigation(suite: s); n.page = "modes"; n.page = "devices"; #expect(n.recent.prefix(2) == ["devices", "modes"]); n.goBack(); #expect(n.page == "modes"); n.favorites = ["privacy"]; #expect(Navigation(suite: s).favorites == ["privacy"]) }
    @Test func pausedWindowsStopSampling() { let r = WSCore.Suite.testing().readings; var changes = 0; r.demandChanged["x"] = { changes += 1 }; r.attach("overview"); #expect(r.isWatched); r.pause(); #expect(!r.isWatched); r.attach("menu.stats", always: true); #expect(r.isWatched); r.resume(); #expect(r.isWatched); #expect(changes == 4) }
    /// The overlay and menu bar outlive the window. This once froze the overlay.
    @Test func overlayKeepsReadingWithTheWindowHidden() async { let s = WSCore.Suite.testing(modules: allModules); s.readings.attach("overview"); s.readings.pause(); #expect(!s.readings.isWatched); _ = await s.commands.run("monitor.toggleOverlay"); #expect(s.readings.isWatched); _ = await s.commands.run("monitor.toggleOverlay"); #expect(!s.readings.isWatched) }
    @Test func automaticModesFollowTheApp() async {
        let s = shell(), m = s.host.module(ModesModule.self)!; var level = "1"; s.controls.register([SettingControl("t.level", "Level", read: { level }, write: { level = $0 })], module: "t")
        s.modes.custom = [ModeDefinition(id: "c", name: "C", symbol: "", summary: "", actions: [.init("a", "a", .set(control: "t.level", value: "5")), .init("b", "b", .run(command: "productivity.pomodoro", inputs: [:]), optIn: true)], isBuiltIn: false, triggerApps: ["com.example.game"])]
        await m.appCameForward("com.example.editor"); #expect(level == "1"); await m.appCameForward("com.example.game"); #expect(level == "5"); #expect(s.host.module(ProductivityModule.self)!.timer == nil)
        await m.appClosed("com.example.editor"); #expect(level == "5"); await m.appClosed("com.example.game"); #expect(level == "1")
    }
}

@MainActor @Suite struct IntegrationTests {
    private func full(_ granted: Set<PermissionKind> = []) -> WSCore.Suite {
        let s = WSCore.Suite.testing(granted: granted); s.host.register(allModules); for i in s.host.infos { s.settings.set("module." + i.id, true) }; s.host.startEnabled(); return s
    }
    /// Every step in every built-in mode names a control or command that exists. Lighting is the one declared exception.
    @Test func builtInModesUseRealControls() async {
        let s = full(); #expect(BuiltInModes.all.count == 11)
        for m in BuiltInModes.all { for a in m.actions { switch a.kind {
            case .set(let c, let v): if c != "lighting.preset" { let k = s.controls.controls[c]; #expect(k != nil, "\(m.id) \(c)"); if let k, !k.choices().isEmpty { #expect(k.choices().contains { $0.value == v } || Double(v) != nil, "\(m.id) \(c)=\(v)") } }
            case .run(let c, _): #expect(s.commands.commands[c] != nil, "\(m.id) \(c)"); #expect(a.optIn) } } }
    }
    /// Finds a real Apple app through the palette and runs the launch command. The isolated suite opens nothing.
    @Test func launchFindsInstalledApps() async throws {
        let s = full(), p = PaletteModel(suite: s); p.query = "calcul"; await p.settle()
        let hit = try #require(p.items.first { $0.title == "Calculator" }); #expect(hit.command == "apps.launch"); #expect(hit.inputs["path"]?.hasSuffix("/Calculator.app") == true)
        #expect(await s.commands.run(hit.command!, inputs: hit.inputs).succeeded)
    }
    @Test func paletteSearchesClipboardOnlyWhenOn() async throws {
        let s = full(), clip = try #require(s.host.module(ClipboardModule.self)); clip.setCapture(true); clip.store.add(kind: .text, text: "harbor invoice 42")
        func titles() async -> [String] { let p = PaletteModel(suite: s); p.query = "harbor inv"; await p.settle(); return p.items.map(\.title) }
        #expect(await titles().contains("harbor invoice 42")); s.host.setOn("clipboard", false); #expect(!(await titles().contains("harbor invoice 42")))
    }
    /// The main scenario, with a disposable Steam folder: find the stale path, preview, say what AI can do, run Gaming, keep a manual change, restore.
    @Test func signatureWorkflowRestores() async throws {
        let s = full(), p = PaletteModel(suite: s); p.query = "half-life"; await p.settle(); #expect(p.items.contains { $0.command == "gaming.repairLibrary" })
        guard case .needsConfirmation(let fix) = await s.commands.run("gaming.repairLibrary") else { Issue.record("no preview"); return }; #expect(fix.changes[0].from?.contains("Games SSD") == true && fix.changes[0].to.contains("Kestrel"))
        #expect(!(await s.commands.run("ai.status").succeeded), "Demo data must not claim that Ollama is running")
        let ids = ["power.wakeSession", "desktop.liveWallpaper", "monitor.interval"]; func now() async -> [String?] { var o: [String?] = []; for i in ids { o.append(try? await s.controls.controls[i]?.read()) }; return o }
        // Something to change and give back.
        try await s.controls.controls["desktop.liveWallpaper"]?.write("on"); let before = await now(), plan = await s.modes.plan(try #require(s.modes.mode("gaming")))
        #expect(plan.steps.contains { $0.action.label == "Unload an idle AI model" }); #expect(!plan.defaultSelection.contains { $0.hasPrefix("ai.unloadIdle") }); #expect(await now() == before)
        await s.modes.activate(plan); #expect(s.modes.active?.id != nil); let during = await now(); #expect(during[0] == "display" && during[2] == "5")
        try await s.controls.controls["monitor.interval"]?.write("10"); await s.modes.restoreAll(); let after = await now()
        #expect(after[0] == before[0] && after[1] == before[1] && after[2] == "10"); #expect(s.modes.sessions.isEmpty)
    }
    /// Devices shows what each module detected, and never says a detected device can be controlled unless it can.
    @Test func devicesListNamesControlHonestly() {
        let s = full(); for id in ["displays", "storage", "peripherals", "audio"] { let l = s.host.active[id]?.deviceLines ?? []; #expect(!l.isEmpty, "\(id)"); #expect(l.allSatisfy { !$0.control.isEmpty }) }
        #expect(s.host.active["peripherals"]!.deviceLines.contains { $0.control == "Detected only" })
    }
    @Test func customModesPersistAndRun() async {
        let s = full(); s.modes.custom = [ModeDefinition(id: "c", name: "Mine", symbol: "", summary: "", actions: [.init("q", "q", .set(control: "suite.notices", value: "quiet"))], isBuiltIn: false)]
        await s.modes.activate(await s.modes.plan(s.modes.mode("c")!)); #expect(s.settings.get("notices.quiet", false)); #expect(s.modes.active?.name == "Mine"); await s.modes.restoreAll(); #expect(!s.settings.get("notices.quiet", true))
    }
    @Test func overviewLayoutPersists() { let s = full(); s.settings.set("home.widgets", ["agenda", "trend"]); #expect(s.settings.get("home.widgets", OverviewPage.standard) == ["agenda", "trend"]); #expect(Set(OverviewPage.standard).isSubset(of: Set(OverviewPage.widgets.map(\.0)))) }
    @Test func noticesCollectAndClear() { let n = Notices(); var sent = 0; n.deliver = { _ in sent += 1 }; for i in 0..<120 { n.post(.info, "\(i)", alert: i == 0) }; #expect(n.items.count == 100); #expect(n.unread == 120); #expect(sent == 1); n.markRead(); n.dismiss(n.items[0].id); #expect(n.items.count == 99); n.clear(); #expect(n.items.isEmpty) }
    @Test func appearanceOptionsResolve() { let t = full().themes; t.monochrome = true; #expect(t.resolve(systemIsDark: true).accent == t.resolve(systemIsDark: true).ink); t.monochrome = false; t.accent = 0x3366CC; let r = t.resolve(systemIsDark: true); #expect(r.palette.accent == 0x3366CC); #expect(Palette.contrast(r.palette.onAccent, r.palette.accent) >= 4); #expect(r.glass); #expect(!t.resolve(systemIsDark: true, reduceTransparency: true).glass); t.glass = false; #expect(!t.resolve(systemIsDark: true).glass); t.compact = true; #expect(t.compact); t.reset(); #expect(t.accent == nil && !t.compact && t.glass) }
    @Test func versionHistoryIsBundled() { #expect(Diagnostics.changelog().contains("1.0.0")) }
    @Test func turningEverythingOffReleasesEverything() { let s = full(), scopes = s.host.active.values.map(\.scope); for i in s.host.infos { s.host.setOn(i.id, false) }; #expect(scopes.allSatisfy { $0.activeCount == 0 }); #expect(s.host.active.isEmpty); #expect(s.commands.commands.isEmpty); #expect(s.controls.controls.isEmpty) }
    /// Loads every page in a real window layout and checks it drew something in both widths.
    @Test func everyPageRenders() async throws {
        let s = full(); Demo.fill(s); let nav = Navigation(suite: s)
        for p in MainView.home.map(\.0) + allModules.map({ $0.info.id }) { nav.page = p
            let v = Themed(suite: s) { PageContent(nav: nav).environment(\.staticLayout, true) }, d = await Render.image(v, size: .init(width: 700, height: 500), dark: true, settle: 0.02)
            let rep = try #require(d.flatMap(NSBitmapImageRep.init(data:))), colors = Set((0..<400).compactMap { i in rep.colorAt(x: 28 + (i * 7) % (rep.pixelsWide - 60), y: 20 + i % 70)?.description }); #expect(colors.count > 2, "\(p) looks blank")
        }
    }
    /// Tabs inside the shell's own pages. Set WS_RENDER_DIR to keep the pictures.
    @Test func everyShellTabRenders() async throws {
        let s = full(); Demo.fill(s); let out = ProcessInfo.processInfo.environment["WS_RENDER_DIR"].map { URL(filePath: $0) }
        let priv = s.host.module(PrivacyModule.self)!, l = s.host.module(LauncherModule.self)!, pr = s.host.module(ProductivityModule.self)!
        var views: [(String, AnyView)] = []
        for t in ["Permissions", "Access", "Backup", "Activity"] { views.append(("privacy-" + t, AnyView(PrivacyPage(module: priv, tab: t)))) }
        for t in ["General", "Appearance", "Tools", "Shortcuts", "About"] { views.append(("settings-" + t, AnyView(SettingsPage(tab: t)))) }
        for t in ["Snippets", "Web", "Aliases", "Calculations", "Extensions"] { views.append(("launcher-" + t, AnyView(LauncherPage(module: l, tab: t)))) }
        for t in ["Today", "Notes", "Tasks", "Timers", "Focus", "Usage"] { views.append(("productivity-" + t, AnyView(ProductivityPage(module: pr, tab: t)))) }
        for (n, v) in views {
            let d = await Render.image(Themed(suite: s) { v.environment(\.staticLayout, true) }, size: .init(width: 900, height: 700), dark: true, settle: 0.02), rep = try #require(d.flatMap(NSBitmapImageRep.init(data:)))
            var tones: Set<Int> = []; for x in stride(from: 20, to: rep.pixelsWide, by: 23) { for y in stride(from: 10, to: rep.pixelsHigh, by: 13) { tones.insert(Int((rep.colorAt(x: x, y: y)?.brightnessComponent ?? 0) * 50)) } }
            #expect(tones.count > 3, "\(n) looks blank"); if let out { try d?.write(to: out.appending(path: n + ".png")) }
        }
    }
    /// With every default tool on, nothing in this process opens an internet socket.
    @Test func idleShellMakesNoRequests() async throws {
        let s = WSCore.Suite.testing(); s.host.register(allModules); s.host.startEnabled(); s.readings.attach("t"); try await Task.sleep(for: .milliseconds(300))
        let out = try await Tool.run("/usr/sbin/lsof", ["-nP", "-a", "-i", "-p", "\(getpid())"]).out; #expect(!out.contains("->") || out.contains("127.0.0.1") && !out.split(separator: "\n").contains { $0.contains("->") && !$0.contains("127.0.0.1") }, "\(out)")
        #expect(s.commands.commands.values.filter { $0.effect == .network }.allSatisfy { !$0.inputs.isEmpty || $0.preview != nil || !$0.subtitle.isEmpty })
    }
}

/// Each of these once failed. Found by a review of the finished code.
@MainActor @Suite struct ShellReviewFindings {
    @Test func theLockCoversSearchAndCommands() async throws {
        let s = shell(), p = s.host.module(PrivacyModule.self)!, n = s.host.module(ProductivityModule.self)!; defer { try? FileManager.default.removeItem(at: s.dataDirectory) }
        n.notes = [Note(text: "Zanzibar plans")]; let m = PaletteModel(suite: s); m.query = "zanzibar"; await m.settle(); #expect(m.items.contains { $0.title.contains("Zanzibar") })
        s.settings.set("privacy.lock", true); p.unlocked = false; m.query = "zanziba"; await m.settle(); #expect(!m.items.contains { $0.title.contains("Zanzibar") })
        #expect(await s.commands.run("productivity.note", inputs: ["text": "x"]).message.contains("locked")); p.unlocked = true; #expect(await s.commands.run("productivity.note", inputs: ["text": "x"]).succeeded)
    }
    @Test func privacyModeKeepsNoCommandHistory() async {
        let s = shell(), p = s.host.module(PrivacyModule.self)!; defer { try? FileManager.default.removeItem(at: s.dataDirectory) }
        p.setPrivacy(true); let n = s.commands.history.count; await s.commands.run("productivity.note", inputs: ["text": "x"]); #expect(s.commands.history.count == n)
        p.setPrivacy(false); await s.commands.run("productivity.note", inputs: ["text": "y"]); #expect(s.commands.history.count == n + 1)
    }
    @Test func deletedNotesAndTasksComeBack() async {
        let s = shell(), n = s.host.module(ProductivityModule.self)!; defer { try? FileManager.default.removeItem(at: s.dataDirectory) }
        let note = Note(text: "Keep me"); n.notes = [note]; n.tasks = [TaskItem(title: "Done", done: true), TaskItem(title: "Open")]
        guard case .needsConfirmation = await s.commands.run("productivity.deleteNote", inputs: ["id": note.id.uuidString]) else { Issue.record("no preview"); return }
        #expect(await s.commands.run("productivity.deleteNote", inputs: ["id": note.id.uuidString], confirmed: true).succeeded); #expect(await s.commands.run("productivity.clearTasks", confirmed: true).succeeded); #expect(n.notes.isEmpty && n.tasks.map(\.title) == ["Open"])
        #expect(await s.commands.run("productivity.restoreDeleted").succeeded); #expect(n.notes == [note] && Set(n.tasks.map(\.title)) == ["Open", "Done"] && n.deleted.isEmpty)
    }
    @Test func stickyNotesReturnToTheirPlace() throws {
        let s = shell(), m = s.host.module(ProductivityModule.self)!, n = Note(text: "Here"); defer { try? FileManager.default.removeItem(at: s.dataDirectory) }; m.notes = [n]
        let area = try #require(NSScreen.main).visibleFrame, f = NSRect(x: area.minX + 40, y: area.minY + 60, width: 300, height: 240)
        m.toggleSticky(n); m.moveSticky(n.id, to: f); m.toggleSticky(n); #expect(m.stickyFrame(n.id) == nil); m.toggleSticky(n); #expect(m.stickyFrame(n.id) == f); m.deactivate()
        s.settings.set("notes.places", [n.id.uuidString: [90000.0, 90000, 260, 220]]); m.toggleSticky(n); #expect(m.stickyFrame(n.id)!.intersects(area)); m.deactivate()
    }
    @Test func workflowsMustShowTerminalCommands() async {
        let s = full(), c = s.commands; defer { try? FileManager.default.removeItem(at: s.dataDirectory) }; c.setGrants(["terminal.run"], for: "workflow.w")
        guard case .needsConfirmation(let p) = await c.run("terminal.run", inputs: ["command": "rm x"], caller: .workflow("w")) else { Issue.record("no preview"); return }; #expect(p.changes.first?.to == "rm x")
    }
    private func full() -> WSCore.Suite { let s = WSCore.Suite.testing(modules: allModules); s.host.setOn("terminal", true); return s }
}

@MainActor @Suite struct LabelAudit {
    /// The label is what a person reads before letting an agent or workflow use a command.
    @Test func nothingThatActsIsLabelledReadsOnly() {
        let s = WSCore.Suite.testing(modules: allModules); for i in s.host.infos { s.host.setOn(i.id, true) }; defer { try? FileManager.default.removeItem(at: s.dataDirectory) }
        let acts = /(copy|paste|run|pin|queue|save|delete|remove|split|watch|import|set|start|stop|toggle|playpause|close|frame|post|collect|transform)/.ignoresCase(), reads: Set = ["productivity.report", "privacy.signature", "monitor.startupItems"]
        for c in s.commands.all where c.effect == .none && !reads.contains(c.id) { #expect(c.id.split(separator: ".").last!.firstMatch(of: acts) == nil, "\(c.id) is labelled “\(c.effect.label)”") }
    }
}
