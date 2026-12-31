import AppKit
import Testing
@testable import WSCore
@testable import WSFiles

func makeApp(_ t: Temp, _ name: String, id: String, version: String = "1.0", extra: [String: Any] = [:], exe: Data = Data([0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0, 0, 1])) -> URL {
    let i: [String: Any] = ["CFBundleIdentifier": id, "CFBundleShortVersionString": version, "CFBundleExecutable": name, "CFBundlePackageType": "APPL"].merging(extra) { $1 }
    t.data("Apps/\(name).app/Contents/Info.plist", try! PropertyListSerialization.data(fromPropertyList: i, format: .xml, options: 0)); t.data("Apps/\(name).app/Contents/MacOS/\(name)", exe); return t.url.appending(path: "Apps/\(name).app")
}
@MainActor @Suite struct AppTests {
    func rig(_ t: Temp) -> (WSCore.Suite, AppsModule) { let (s, m) = module(AppsModule.self); m.library = t.dir("Library"); return (s, m) }
    @Test func inventoryReadsBundles() async {
        let t = Temp(); _ = makeApp(t, "Atlas", id: "com.example.atlas", version: "2.1"); _ = makeApp(t, "Harbour", id: "com.example.harbour", extra: ["LSApplicationCategoryType": "public.app-category.games"]); _ = t.dir("Apps/Broken.app")
        let i = AppIndex(roots: [t.url]); await i.load(); #expect(i.apps.map(\.name) == ["Atlas", "Harbour"] && i.apps[0].version == "2.1" && i.apps[1].isGame && i.matches("atl").first?.app.bundleID == "com.example.atlas")
    }
    @Test func searchOffersToOpenApps() async {
        let (s, m) = module(AppsModule.self); let h = await m.search("calcul"); #expect(h.first?.command == "apps.launch" && h.first?.inputs["path"]?.hasSuffix("Calculator.app") == true)
        #expect(await s.commands.run("apps.launch", inputs: h.first?.inputs ?? [:]).message == "Calculator would open"); guard case .failed = await s.commands.run("apps.launch", inputs: ["path": "/usr/bin"]) else { Issue.record("opened a folder"); return }
    }
    @Test func architectureComesFromTheBinary() {
        func thin(_ c: [UInt8]) -> Data { Data([0xCF, 0xFA, 0xED, 0xFE] + c) }
        #expect(Binary.describe(Binary.architectures(thin([7, 0, 0, 1]))) == "Intel, needs Rosetta" && Binary.describe(Binary.architectures(thin([0x0C, 0, 0, 1]))) == "Apple silicon" && Binary.architectures(Data("#!/bin/sh".utf8)).isEmpty && Binary.architectures(Data([0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 52])).isEmpty)
        #expect(Binary.architectures(try! Data(contentsOf: URL(filePath: "/bin/ls"))) .contains(.arm64) && Binary.describe(Binary.architectures(of: URL(filePath: "/System/Applications/Calculator.app"))) == "Universal")
    }
    @Test func signaturesAreChecked() async throws {
        let ok = await Signature.check(URL(filePath: "/System/Applications/Calculator.app")); #expect(ok.state == .valid)
        let t = Temp(); #expect(await Signature.check(makeApp(t, "Plain", id: "com.example.plain")).state == .unsigned)
        let c = t.url.appending(path: "ls"); try FileManager.default.copyItem(atPath: "/bin/ls", toPath: c.path); var d = try Data(contentsOf: c); for k in 1..<20 { d[d.count * k / 20] ^= 0xff }; try d.write(to: c); #expect(await Signature.check(c).state == .broken)
    }
    @Test func factsBreakDownSizeAndAccess() async {
        let t = Temp(), u = makeApp(t, "Atlas", id: "com.example.atlas", extra: ["NSCameraUsageDescription": "x", "NSMicrophoneUsageDescription": "y"]); t.data("Apps/Atlas.app/Contents/Resources/big", Data(count: 300_000)); t.file("Apps/Atlas.app/Contents/Library/LoginItems/Helper.app/x")
        let f = await AppTools.facts(AppIndex.read(u)!); #expect(f.parts.first?.name == "Resources" && f.size >= 300_000 && f.size == f.parts.reduce(0) { $0 + $1.size } && f.asksFor == ["Camera", "Microphone"] && f.loginHelpers == ["Helper.app"])
    }
    @Test func leftoversAndOrphans() {
        let t = Temp(), a = AppIndex.read(makeApp(t, "Atlas", id: "com.example.atlas"))!, l = t.dir("Library")
        for p in ["Caches/com.example.atlas/x", "Preferences/com.example.atlas.plist", "Application Support/Atlas/x", "Application Support/Atlas Pro/x", "Preferences/com.example.atlasother.plist", "Caches/org.vanished.tool/x", "Caches/com.apple.Safari/x", "Preferences/net.gone.app.plist"] { t.file("Library/" + p) }
        #expect(Set(AppTools.leftovers(a, library: l).map(\.lastPathComponent)) == ["com.example.atlas", "com.example.atlas.plist", "Atlas"])
        #expect(Set(AppTools.orphans(library: l, installed: [a]).map(\.lastPathComponent)) == ["org.vanished.tool", "net.gone.app.plist"])
    }
    @Test func uninstallMovesAppAndLeftovers() async throws {
        let t = Temp(), u = makeApp(t, "Atlas", id: "com.example.atlas"); t.file("Library/Caches/com.example.atlas/x"); t.file("Library/Caches/com.other/x")
        let s = WSCore.Suite.testing(), m = AppsModule(suite: s, index: AppIndex(roots: [t.url.appending(path: "Apps")])); m.library = t.url.appending(path: "Library"); s.commands.register(m.commands)
        guard case .needsConfirmation(let p) = await s.commands.run("apps.uninstall", inputs: ["path": u.path]) else { Issue.record("no preview"); return }; #expect(p.changes.count == 2 && Files.exists(u))
        m.isRunning = { _ in true }; guard case .failed(let why) = await s.commands.run("apps.uninstall", inputs: ["path": u.path], confirmed: true) else { Issue.record("removed a running app"); return }; #expect(why.contains("Quit"))
        m.isRunning = { _ in false }; #expect(await s.commands.run("apps.uninstall", inputs: ["path": u.path], confirmed: true).succeeded); #expect(!Files.exists(u) && names(t.url.appending(path: "Library/Caches")) == ["com.other"] && names(s.dataDirectory.appending(path: "Trash")).count == 2)
        let (s2, _) = module(AppsModule.self); guard case .failed = await s2.commands.run("apps.uninstall", inputs: ["path": "/System/Applications/Calculator.app"], confirmed: true) else { Issue.record("offered a system app"); return }
    }
    @Test func versionChangesAreLogged() async {
        let t = Temp(); _ = makeApp(t, "Atlas", id: "com.example.atlas", version: "1.0"); let s = WSCore.Suite.testing(), m = AppsModule(suite: s, index: AppIndex(roots: [t.url])); await m.load(); #expect(m.versionLog.isEmpty)
        _ = makeApp(t, "Atlas", id: "com.example.atlas", version: "1.1"); _ = makeApp(t, "New", id: "com.example.new"); await m.load(refresh: true)
        #expect(m.versionLog.first { $0.name == "Atlas" }.map { [$0.from, $0.to] } == ["1.0", "1.1"] && m.versionLog.contains { $0.name == "New" && $0.from == nil })
        try? FileManager.default.removeItem(at: t.url.appending(path: "Apps/New.app")); await m.load(refresh: true); #expect(m.versionLog.first?.to == nil && m.versionLog.first?.name == "New")
    }
    @Test func updatesReadAppcasts() async throws {
        let feed = Data("<rss xmlns:sparkle=\"x\"><channel><item><enclosure sparkle:shortVersionString=\"1.9\"/></item><item><sparkle:shortVersionString>1.10</sparkle:shortVersionString></item></channel></rss>".utf8)
        #expect(AppTools.newestVersion(appcast: feed) == "1.10" && AppTools.isNewer("1.10", than: "1.9") && !AppTools.isNewer("1.9", than: "1.9"))
        let t = Temp(); _ = makeApp(t, "Atlas", id: "com.example.atlas", version: "1.2", extra: ["SUFeedURL": "https://example.invalid/feed.xml"]); _ = makeApp(t, "Plain", id: "com.example.plain", extra: ["SUFeedURL": "http://example.invalid/feed.xml"])
        let s = WSCore.Suite.testing(), m = AppsModule(suite: s, index: AppIndex(roots: [t.url])); var asked: [String] = []; m.fetch = { u in await MainActor.run { asked.append(u.absoluteString) }; return feed }; s.commands.register(m.commands)
        guard case .needsConfirmation = await s.commands.run("apps.checkUpdates") else { Issue.record("contacted without asking"); return }; #expect(asked.isEmpty)
        #expect(await s.commands.run("apps.checkUpdates", confirmed: true).succeeded); #expect(asked == ["https://example.invalid/feed.xml"] && m.updates?.values.first == "1.10")
    }
    @Test func backgroundServicesAreListed() throws {
        let t = Temp(); t.data("LA/a.plist", try PropertyListSerialization.data(fromPropertyList: ["Label": "com.example.sync", "ProgramArguments": ["/no/such/tool", "-x"], "RunAtLoad": true, "KeepAlive": ["SuccessfulExit": false]], format: .xml, options: 0)); t.file("LA/junk.plist", "nope")
        let b = AppTools.backgroundItems([(t.url.appending(path: "LA"), "You")]); #expect(b.count == 1 && b[0].label == "com.example.sync" && b[0].runsAtLogin && b[0].keepsRunning && !b[0].programExists)
    }
    @Test func installHistoryParses() throws {
        let l: [[String: Any]] = [["displayName": "Old", "displayVersion": "1", "date": Date(timeIntervalSince1970: 1), "processName": "installer"], ["displayName": "New", "displayVersion": "2", "date": Date(timeIntervalSince1970: 2), "processName": "softwareupdated"], ["bad": 1]]
        #expect(try AppTools.parseInstallHistory(PropertyListSerialization.data(fromPropertyList: l, format: .xml, options: 0)).map(\.name) == ["New", "Old"])
    }
    @Test func unusedNeedsEvidence() {
        let t = Temp(), a = AppIndex.read(makeApp(t, "Old", id: "com.example.old"))!, b = AppIndex.read(makeApp(t, "Fresh", id: "com.example.fresh"))!, c = AppIndex.read(makeApp(t, "Unknown", id: "com.example.unknown"))!
        let r = AppTools.unused([a, b, c], days: 90) { u in u.path.contains("Old") ? .now.addingTimeInterval(-200 * 86400) : u.path.contains("Fresh") ? .now : nil }; #expect(r.map(\.app.name) == ["Old"])
    }
    @Test func usageIsOptIn() async {
        let (s, m) = module(AppsModule.self), now = Date.now; m.became("com.example.a", at: now); #expect(m.using == nil && m.scope.activeCount == 0)
        #expect(await s.commands.run("apps.trackUsage").succeeded); #expect(m.scope.activeCount == 2); m.became("com.example.a", at: now); m.became("com.example.b", at: now.addingTimeInterval(60)); m.became(nil, at: now.addingTimeInterval(90))
        #expect(m.usageTotals().map(\.id) == ["com.example.a", "com.example.b"] && m.usageTotals()[0].seconds == 60 && !s.settings.exportAll().keys.contains { $0.contains("usage") })
        _ = await s.commands.run("apps.trackUsage"); #expect(m.scope.activeCount == 0)
    }
    @Test func homebrewAbsenceIsExplained() async throws {
        let (s, _) = module(AppsModule.self); guard case .unavailable(let why) = await s.commands.run("apps.installPackage", inputs: ["name": "jq"]) else { Issue.record("ran without Homebrew"); return }; #expect(why.contains("not installed"))
        #expect(try Homebrew.parseOutdated(Data(#"{"formulae":[{"name":"jq","installed_versions":["1.6"],"current_version":"1.7"}],"casks":[]}"#.utf8)) == [.init(name: "jq", installed: "1.6", current: "1.7")]); #expect(!Homebrew.safeName("--force") && !Homebrew.safeName("a b") && Homebrew.safeName("python@3.13"))
    }
    @Test func defaultAppsAreRead() async {
        let (s, _) = module(AppsModule.self); guard case .needsConfirmation(let p) = await s.commands.run("apps.setDefault", inputs: ["ext": "txt", "path": "/System/Applications/TextEdit.app"]) else { Issue.record("no preview"); return }
        #expect(p.changes[0].to == "TextEdit" && p.changes[0].from != nil); #expect(await s.commands.run("apps.setDefault", inputs: ["ext": "txt", "path": "/System/Applications/TextEdit.app"], confirmed: true).message == "The default would change")
    }
}
