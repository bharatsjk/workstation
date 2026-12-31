import AppKit
import Testing
@testable import WSCore
@testable import WSFiles

@Suite struct SteamTests {
    @Test func vdfParses() throws {
        let v = try VDF.parse("// note\n\"Root\" { key \"a \\\"b\\\" \\\\c\" \"n\" { \"x\" \"1\" } \"empty\" \"\" }"); #expect(v["root"]?["key"]?.string == "a \"b\" \\c" && v["Root"]?["n"]?["x"]?.string == "1" && v["Root"]?["empty"]?.string == "")
        for bad in ["\"a\" {", "\"a\" \"b", "}", "{ }", "\"a\""] { #expect(throws: Problem.self, "\(bad)") { try VDF.parse(bad) } }
    }
    @Test func findsTheLibraryOnARenamedDrive() throws {
        let t = Temp(); var f = try SteamFixture(at: t.url); let old = f.library.path, files = SteamLibraryCheck.files(in: f.steam); #expect(try SteamLibraryCheck.run(files: files, volumes: f.volumes).missing.isEmpty)
        try f.renameVolume(to: "Kestrel"); let before = try files.map { try Data(contentsOf: $0) }, r = try SteamLibraryCheck.run(files: files, volumes: f.volumes, known: [old: f.volumeID])
        #expect(r.missing.map(\.path) == [old] && r.matches.count == 1 && r.unresolved.isEmpty); let m = r.matches[0]; #expect(m.old == old && m.new == f.library.path && Set(m.apps) == ["220", "620"] && m.missingApps.isEmpty && m.evidence.count == 3)
        let p = SteamLibraryCheck.preview(m, files: files, backups: t.url.appending(path: "b"), names: ["220": "Half-Life 2"]); #expect(p.changes[0].from == old && p.changes[0].to == f.library.path && p.changes.contains { $0.to.contains("Half-Life 2") })
        // Checking wrote nothing.
        #expect(try files.map { try Data(contentsOf: $0) } == before && !Files.exists(t.url.appending(path: "b")))
    }
    @Test func doesNotGuess() throws {
        let t = Temp(); var f = try SteamFixture(at: t.url), files = SteamLibraryCheck.files(in: f.steam); try f.renameVolume(to: "Kestrel")
        // Drive unplugged.
        let none = try SteamLibraryCheck.run(files: files, volumes: [f.volumes[0]]); #expect(none.matches.isEmpty && none.unresolved.count == 1 && none.summary.contains("Connect that drive"))
        // Two identical copies: a person decides, unless the volume ID settles it.
        try FileManager.default.copyItem(at: f.volumesRoot.appending(path: "Kestrel"), to: f.volumesRoot.appending(path: "Copy")); let both = f.volumes + [Volume(id: "OTHER", name: "Copy", path: f.volumesRoot.path + "/Copy", total: 1, free: 1)]
        #expect(try SteamLibraryCheck.run(files: files, volumes: both).matches.isEmpty); files.reverse(); #expect(try SteamLibraryCheck.run(files: files, volumes: both, known: [f.volumesRoot.path + "/Games SSD/SteamLibrary": f.volumeID]).matches.first?.volume.id == f.volumeID)
        // An unrelated library is not a match.
        let u = Temp(); u.file("V/SteamLibrary/steamapps/appmanifest_10.acf"); #expect(try SteamLibraryCheck.run(files: files, volumes: [Volume(id: "U", name: "V", path: u.url.path + "/V", total: 1, free: 1)]).matches.isEmpty)
    }
    @Test func repairBacksUpAndChangesOnePath() throws {
        let t = Temp(); var f = try SteamFixture(at: t.url); try f.renameVolume(to: "Kestrel"); let files = SteamLibraryCheck.files(in: f.steam), b = t.url.appending(path: "backups"), original = try String(contentsOf: files[0], encoding: .utf8), m = try SteamLibraryCheck.run(files: files, volumes: f.volumes).matches[0]
        #expect(throws: Problem.self) { try SteamLibraryCheck.repair(m, files: files, backups: b, steamIsRunning: true) }; #expect(try String(contentsOf: files[0], encoding: .utf8) == original && !Files.exists(b))
        let saved = try SteamLibraryCheck.repair(m, files: files, backups: b, steamIsRunning: false); #expect(saved.count == 2 && text(saved[0]) == original); #expect(text(files[0]) == original.replacingOccurrences(of: m.old, with: m.new) && text(files[1]) == text(files[0]))
        #expect(try SteamLibraryCheck.run(files: files, volumes: f.volumes).missing.isEmpty); #expect(throws: Problem.self) { try SteamLibraryCheck.repair(m, files: files, backups: b, steamIsRunning: false) }
    }
}
@MainActor @Suite struct GamingTests {
    @Test func signatureWorkflowRunsEndToEnd() async throws {
        let (s, m) = module(GamingModule.self); let hits = await m.search("half-life"); #expect(hits.first?.command == "gaming.repairLibrary" && hits.first!.subtitle.contains("Kestrel"))
        #expect(await s.commands.run("gaming.checkLibraries").message.contains("The library is now in")); #expect(!Files.exists(m.backupFolder)); guard case .needsConfirmation(let p) = await s.commands.run("gaming.repairLibrary") else { Issue.record("no preview"); return }; #expect(p.changes[0].from!.contains("Games SSD") && p.changes[0].to.contains("Kestrel") && !Files.exists(m.backupFolder))
        m.steamIsRunning = { true }; guard case .failed(let why) = await s.commands.run("gaming.repairLibrary", confirmed: true) else { Issue.record("wrote while Steam ran"); return }; #expect(why.contains("Quit Steam"))
        m.steamIsRunning = { false }; #expect(await s.commands.run("gaming.repairLibrary", confirmed: true).succeeded); #expect(names(m.backupFolder).count == 2 && m.report?.missing.isEmpty == true)
        let g = m.games.first { $0.appID == "220" }; #expect(g?.name == "Half-Life 2" && g?.drive == "Kestrel" && g?.isPresent == true && g?.size == 42_000_000_000 && !m.games.contains { $0.appID == "228980" }); #expect(await m.search("half-life").first?.command == "gaming.launch")
    }
    func ready() async -> (WSCore.Suite, GamingModule) { let (s, m) = module(GamingModule.self); _ = await s.commands.run("gaming.repairLibrary", confirmed: true); return (s, m) }
    @Test func settingsReturnWhenTheGameCloses() async throws {
        let (s, m) = await ready(); var v = ["display.resolution": "1440", "lamp": "1"]; let ids = v.keys.sorted()
        s.controls.register(ids.map { k in SettingControl(k, k, choices: { [("1440", "1440p"), ("1080", "1080p")] }, read: { v[k] }, write: { v[k] = $0 }) }, module: "x"); s.modes.custom = [ModeDefinition(id: "game", name: "Gaming", symbol: "x", summary: "", actions: [ModeAction("l", "Lamp", .set(control: "lamp", value: "9"))], isBuiltIn: false)]
        var opened: [URL] = []; m.opener.openURL = { opened.append($0) }; let i = ["game": "steam:220", "mode": "game", "settings": "display.resolution=1080", "arguments": "-windowed +fps 60"]
        guard case .needsConfirmation(let p) = await s.commands.run("gaming.saveProfile", inputs: i) else { Issue.record("no preview"); return }; #expect(p.changes.count == 3 && v["lamp"] == "1")
        #expect(await s.commands.run("gaming.saveProfile", inputs: i, confirmed: true).succeeded); #expect(await s.commands.run("gaming.launch", inputs: ["game": "220"]).succeeded)
        #expect(v == ["display.resolution": "1080", "lamp": "9"] && opened.map(\.absoluteString) == ["steam://run/220//-windowed%20%2Bfps%2060/"])
        let path = m.games.first { $0.appID == "220" }!.path; m.appOpened("/Applications/Other.app", pid: 5); #expect(m.playing == nil); m.appOpened(path + "/HalfLife2.app", pid: 77); #expect(m.playing?.game == "steam:220" && s.readings.values["game"]?.value == "Half-Life 2")
        v["lamp"] = "4"; m.appClosed(pid: 5); #expect(m.playing != nil); m.appClosed(pid: 77); #expect(await until { m.playing == nil && s.modes.sessions.isEmpty })
        // Restored, except the lamp the person moved while playing.
        #expect(v == ["display.resolution": "1440", "lamp": "4"])
    }
    @Test func failedLaunchRestoresAtOnce() async {
        let (s, m) = await ready(); var v = "1"; s.controls.register([SettingControl("lamp", "Lamp", read: { v }, write: { v = $0 })], module: "x"); m.opener.openURL = { _ in throw Problem("Steam is not installed") }; m.profiles["steam:620"] = GameProfile(settings: ["lamp": "9"])
        guard case .failed = await s.commands.run("gaming.launch", inputs: ["game": "steam:620"]) else { Issue.record("should fail"); return }; #expect(v == "1" && s.modes.sessions.isEmpty)
    }
    @Test func playtimeAddsUp() async {
        let (s, m) = await ready(), path = m.games.first { $0.appID == "620" }!.path; m.appOpened(path + "/p.app", pid: 9); await m.endSession(now: .now.addingTimeInterval(3600)); m.appOpened(path + "/p.app", pid: 9); await m.endSession(now: .now.addingTimeInterval(1800)); m.appOpened(path + "/p.app", pid: 9); await m.endSession()
        #expect(m.sessions.count == 2 && abs(m.playtime("steam:620") - 5400) < 5 && m.playtime("steam:220") == 0 && m.sessions[0].heat != nil); #expect(await s.commands.run("gaming.clearHistory", confirmed: true).succeeded); #expect(m.sessions.isEmpty)
    }
    @Test func savesBackUpAndRestore() async throws {
        let (s, m) = await ready(), t = Temp(), f = t.file("Saves/slot1.sav", "level 3"); #expect(await s.commands.run("gaming.setSaves", inputs: ["game": "steam:620", "folder": t.url.path + "/Saves"]).succeeded); #expect(await s.commands.run("gaming.backupSaves", inputs: ["game": "steam:620"]).succeeded)
        t.file("Saves/slot1.sav", "overwritten"); let g = m.games.first { $0.appID == "620" }!, b = m.saves(g); #expect(b.count == 1); #expect(await s.commands.run("gaming.restoreSaves", inputs: ["game": g.id, "backup": b[0].path], confirmed: true).succeeded); #expect(text(f) == "level 3" && names(t.url) == ["Saves"] && text(s.dataDirectory.appending(path: "Trash/Saves/slot1.sav")) == "overwritten")
    }
    @Test func argumentsAreSafe() { #expect(GameLibrary.steamURL("220", arguments: "")?.absoluteString == "steam://run/220" && GameLibrary.steamURL("1/../x", arguments: "") == nil && GameLibrary.steamURL("1", arguments: "a/b?c")?.absoluteString == "steam://run/1//a%2Fb%3Fc/"); #expect(GameLibrary.split("-a \"b c\"  d \"\"") == ["-a", "b c", "d", ""]) }
    @Test func appGamesGetTheirArguments() async throws {
        let (_, m) = await ready(), t = Temp(), u = makeApp(t, "Drift", id: "com.example.drift", extra: ["LSApplicationCategoryType": "public.app-category.racing-games"]), e = makeApp(t, "Dolphin", id: "org.dolphin-emu.dolphin"), l = GameLibrary.apps([u, e].compactMap(AppIndex.read), volumes: [Volume(id: "E", name: "Ext", path: t.url.path, total: 1, free: 1)])
        #expect(l.map(\.source) == [.app, .emulator] && l.allSatisfy { $0.drive == "Ext" }); var got: ([String], [String: String])?; m.opener.openApp = { _, a, e in got = (a, e) }; m.profiles[l[0].id] = GameProfile(arguments: "-fast", showsHUD: true); _ = try await m.launch(l[0]); #expect(got?.0 == ["-fast"] && got?.1 == ["MTL_HUD_ENABLED": "1"])
    }
    @Test func bottlesAreListed() { let t = Temp(); t.file("Bottles/Steam/cxbottle.conf"); _ = t.dir("Bottles/junk"); #expect(GameLibrary.bottles(t.url.appending(path: "Bottles")) == ["Steam"]) }
    @Test func appsAreAskedNotForced() async throws { let (_, m) = await ready(); var asked: [String] = []; m.askToQuit = { asked.append($0); return $0 == "com.example.a" }; m.profiles["steam:620"] = GameProfile(quitApps: ["com.example.a", "com.example.b"]); let r = try await m.launch(m.games.first { $0.appID == "620" }!); #expect(asked == ["com.example.a", "com.example.b"] && r.detail == "Asked 1 apps to quit") }
    @Test func modulesReleaseEverything() {
        let s = WSCore.Suite.testing(modules: WSFilesModules); #expect(Set(s.host.active.keys) == ["storage", "apps", "archives", "gaming"]); s.host.setOn("clipboard", true); let all = Array(s.host.active.values); s.host.stopAll(); #expect(all.allSatisfy { $0.scope.activeCount == 0 } && s.commands.commands.isEmpty && s.controls.controls.isEmpty)
    }
}
