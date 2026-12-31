import AppKit
import Testing
@testable import WSCore
@testable import WSMedia

@MainActor func desktopRig(_ more: [WorkstationModule.Type] = []) -> (WSCore.Suite, DesktopModule, SimulatedDesktop) {
    let s = WSCore.Suite.testing(modules: [DesktopModule.self] + more), m = s.host.module(DesktopModule.self)!; return (s, m, m.backend as! SimulatedDesktop)
}

@MainActor @Suite struct DesktopTests {
    @Test func wallpapersChangePerDisplayAndComeBack() async throws {
        let (s, _, b) = desktopRig(); let d = scratch(), u = d.appending(path: "new.png"), was = b.walls; try ImageTools.write(picture(40, 40), to: u, type: .png)
        guard case .needsConfirmation(let p) = await s.commands.run("desktop.setWallpaper", inputs: ["file": u.path, "display": "studio"]) else { Issue.record("no preview"); return }; #expect(p.changes.map(\.from) == ["Harbor.png"]); #expect(b.walls == was)
        #expect(await s.commands.run("desktop.setWallpaper", inputs: ["file": u.path, "display": "studio"], confirmed: true).succeeded); #expect(b.walls["UUID-B"] == u); #expect(b.walls["UUID-A"] == was["UUID-A"])
        #expect(await s.commands.run("desktop.previousWallpaper").succeeded); #expect(b.walls == was)
        #expect(await s.commands.run("desktop.setWallpaper", inputs: ["file": "/nope.png"], confirmed: true).succeeded == false); #expect(b.walls == was)
    }
    @Test func playbackPausesForBatteryCoverAndSleep() {
        #expect(PlaybackPolicy().plays); #expect(!PlaybackPolicy(onBattery: true).plays); #expect(PlaybackPolicy(onBattery: true, allowBattery: true).plays); #expect(!PlaybackPolicy(onBattery: true, allowBattery: true, lowPower: true).plays); #expect(!PlaybackPolicy(covered: true).plays); #expect(!PlaybackPolicy(asleep: true).plays); #expect(PlaybackPolicy(asleep: true).pause?.contains("sleeps") == true)
    }
    /// A real looping player and real windows, never ordered onto the screen.
    @Test func liveVideoStopsOnBatteryAndReleasesEverything() async throws {
        let (s, m, b) = desktopRig(); let v = scratch().appending(path: "loop.mp4"); try await writeClip(v, seconds: 0.4); #expect(throws: (any Error).self) { try m.setLive(true, .video) }; #expect(!m.liveOn)
        m.video = v; try m.setLive(true, .video); let p = try #require(m.stage.player); #expect(m.stage.windows.count == 2); #expect(m.stage.windows.values.allSatisfy { !$0.isVisible && $0.ignoresMouseEvents && $0.level.rawValue < Int(CGWindowLevelForKey(.desktopIconWindow)) })
        m.stage.apply(PlaybackPolicy()); #expect(p.rate == 1); m.stage.apply(PlaybackPolicy(onBattery: true)); #expect(p.rate == 0); m.stage.apply(PlaybackPolicy(covered: true)); #expect(p.rate == 0); b.battery = true; m.stage.refresh(); #expect(m.stage.policy.onBattery); #expect(p.rate == 0)
        s.host.setOn("desktop", false); #expect(m.stage.player == nil); #expect(m.stage.windows.isEmpty); #expect(p.rate == 0); #expect(m.scope.activeCount == 0)
    }
    /// Renders the real view in an off-screen window and counts frames.
    @Test func pausedArtworkStopsDrawing() async throws {
        let st = StageState(); st.running = true; let w = NSWindow(contentRect: .init(x: 0, y: 0, width: 300, height: 200), styleMask: .borderless, backing: .buffered, defer: false); w.isReleasedWhenClosed = false; let h = NSHostingView(rootView: LiveArt(style: .contours, state: st) { nil }); w.contentView = h
        func spin(_ n: Int) async throws { for _ in 0..<n { h.needsDisplay = true; h.displayIfNeeded(); try await Task.sleep(for: .milliseconds(20)) } }
        try await spin(10); #expect(st.frames > 0); st.running = false; try await spin(5); let t = st.clock; try await spin(10); #expect(st.clock == t); w.contentView = nil
    }
    @Test func tideMovesAwayFromThePointer() {
        let rest = Waves.y(400, line: 0.5, time: 3, height: 800, pointer: nil); #expect(Waves.y(400, line: 0.5, time: 3, height: 800, pointer: .init(x: 400, y: rest - 10)) > rest + 60); #expect(Waves.y(400, line: 0.5, time: 3, height: 800, pointer: .init(x: 400, y: rest + 10)) < rest - 60); #expect(abs(Waves.y(400, line: 0.5, time: 3, height: 800, pointer: .init(x: 1800, y: rest)) - rest) < 0.1); #expect(Waves.y(400, line: 0.5, time: 4, height: 800, pointer: nil) != rest)
    }
    @Test func iconCoverSitsAboveIconsAndLeaves() async throws {
        let (s, m, _) = desktopRig(); #expect(await s.commands.run("desktop.icons").succeeded); #expect(m.stage.windows.count == 2); #expect(m.stage.windows.values.allSatisfy { !$0.ignoresMouseEvents && $0.level.rawValue > Int(CGWindowLevelForKey(.desktopIconWindow)) && $0.level.rawValue < 0 })
        try m.setLive(true, .dial); #expect(m.stage.style == .dial && m.stage.hidesIcons); try m.setLive(false); #expect(m.stage.windows.count == 2); #expect(await s.commands.run("desktop.icons").succeeded); #expect(m.stage.windows.isEmpty)
    }
    @Test func appearanceScheduleCrossesMidnight() async {
        let a = AppearanceSchedule(light: 420, dark: 1140); #expect([0, 419, 420, 1139, 1140, 1439].map(a.isDark) == [true, true, false, false, true, true]); let n = AppearanceSchedule(light: 1200, dark: 60); #expect([0, 60, 1199, 1200].map(n.isDark) == [false, true, true, false])
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; let noon = Date(timeIntervalSince1970: 12 * 3600); #expect(a.next(after: noon, calendar: c) == Date(timeIntervalSince1970: 19 * 3600)); #expect(a.next(after: Date(timeIntervalSince1970: 20 * 3600), calendar: c) == Date(timeIntervalSince1970: 31 * 3600))
        let (s, m, b) = desktopRig(); #expect(await s.commands.run("desktop.scheduleAppearance", inputs: ["light": "7:00", "dark": "25:00"], confirmed: true).succeeded == false); #expect(await s.commands.run("desktop.scheduleAppearance", inputs: ["light": "7:00", "dark": "19:30"], confirmed: true).succeeded); let d = Calendar.current.startOfDay(for: .now)
        await m.runSchedules(at: d.addingTimeInterval(22 * 3600)); #expect(b.isDark); await m.runSchedules(at: d.addingTimeInterval(12 * 3600)); #expect(!b.isDark)
    }
    @Test func wallpaperRotationFollowsTheClock() async {
        let r = WallpaperRotation(files: ["/demo/a", "/demo/b", "/demo/c"], minutes: 60), t = Date(timeIntervalSince1970: 0); #expect([0, 59, 60, 120, 180].map { r.file(at: t.addingTimeInterval($0 * 60)) } == ["/demo/a", "/demo/a", "/demo/b", "/demo/c", "/demo/a"]); #expect(r.next(after: t.addingTimeInterval(90 * 60)) == t.addingTimeInterval(7200)); #expect(WallpaperRotation().file(at: t) == nil)
        let (_, m, b) = desktopRig(); m.setRotation(r); await m.runSchedules(at: t.addingTimeInterval(3600)); #expect(Set(b.walls.values.map(\.path)) == ["/demo/b"])
    }
    @Test func monthGridIsCorrect() {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; c.firstWeekday = 2; let feb = c.date(from: .init(year: 2026, month: 2, day: 10))!, w = MonthGrid.weeks(of: feb, calendar: c)
        #expect(w.count == 5); #expect(w[0] == [nil, nil, nil, nil, nil, nil, 1]); #expect(w[4] == [23, 24, 25, 26, 27, 28, nil]); c.firstWeekday = 1; #expect(MonthGrid.weeks(of: feb, calendar: c).first == [1, 2, 3, 4, 5, 6, 7]); #expect(WidgetView.time(Date(timeIntervalSince1970: 0), TimeZone(identifier: "Asia/Tokyo")!).contains("9"))
    }
    @Test func widgetsPersistAndClose() {
        let (s, m, _) = desktopRig(); m.add(.clock); m.add(.stats); #expect(m.widgetWindows.count == 2); #expect(m.widgetWindows.values.allSatisfy { !$0.isVisible }); #expect(!s.readings.isWatched); m.setWidgets(false); #expect(m.widgetWindows.isEmpty); #expect(m.widgets.count == 2); m.setWidgets(true); m.remove(m.widgets[0]); #expect(m.widgetWindows.count == 1); s.host.setOn("desktop", false); #expect(m.widgetWindows.isEmpty)
    }
    @Test func dockChangesArePreviewedAndMinimalRestores() async {
        let (s, m, b) = desktopRig(); guard case .needsConfirmation(let p) = await s.commands.run("desktop.dock", inputs: ["autohide": "On", "size": "60%", "edge": "Left"]) else { Issue.record("no preview"); return }; #expect(p.changes.map(\.label) == ["Hide automatically", "Size", "Edge"]); #expect(b.dock == DockState())
        #expect(await s.commands.run("desktop.dock", inputs: ["edge": "Left"], confirmed: true).succeeded); #expect(b.dock.edge == "left"); m.add(.clock)
        guard case .needsConfirmation(let q) = await s.commands.run("desktop.minimal") else { Issue.record("no preview"); return }; #expect(q.changes.count == 3)
        #expect(await s.commands.run("desktop.minimal", confirmed: true).succeeded); #expect(m.iconsHidden && !m.widgetsOn && b.dock.autohide); #expect(m.minimalSession != nil); #expect(await s.commands.run("desktop.minimal", confirmed: true).succeeded); #expect(!m.iconsHidden && m.widgetsOn && !b.dock.autohide); #expect(m.minimalSession == nil)
    }
    /// Compiles every script without running it.
    @Test func systemEventsScriptsCompile() async throws {
        let out = scratch(), all: [String] = [SystemDesktop.dark, SystemDesktop.hide, SystemDesktop.magnify, SystemDesktop.menuBar, SystemDesktop.size] + Array(SystemDesktop.edges.values)
        for (n, s) in all.enumerated() { let r = try await Tool.run("/usr/bin/osacompile", ["-o", out.appending(path: "\(n).scpt").path, "-e", s]); #expect(r.ok, "\(r.err)") }
    }
    @Test func accentAndThemeImport() async throws {
        let (s, _, _) = desktopRig(), d = scratch(); #expect(await s.commands.run("desktop.accent", inputs: ["color": "#1F6F54"]).succeeded); #expect(s.themes.accent == 0x1F6F54); #expect(await s.commands.run("desktop.accent", inputs: ["color": "green"]).succeeded == false); _ = await s.commands.run("desktop.accent", inputs: ["color": "default"]); #expect(s.themes.accent == nil)
        s.themes.name = .heritage; guard case .success(let r) = await s.commands.run("desktop.exportTheme", inputs: ["folder": d.path]), let f = r.copyable else { Issue.record("no export"); return }; s.themes.reset(); #expect(await s.commands.run("desktop.importTheme", inputs: ["file": f], confirmed: true).succeeded); #expect(s.themes.resolve(systemIsDark: false).palette == .heritage)
        let bad = d.appending(path: "bad.json"); try Data("{}".utf8).write(to: bad); #expect(await s.commands.run("desktop.importTheme", inputs: ["file": bad.path], confirmed: true).succeeded == false)
    }
    /// Reads only.
    @Test func realDesktopStateIsReadable() { let b = SystemDesktop(), d = b.dock; #expect((0...1).contains(d.size)); #expect(["left", "bottom", "right"].contains(d.edge)); for x in b.displays() { #expect(!x.id.isEmpty) } }
}

import SwiftUI
/// Every page draws something in both widths and appearances. Set WS_RENDER_DIR to keep the pictures.
@MainActor @Suite struct PageTests {
    @Test(arguments: [700.0, 1200.0]) func pagesRender(width: Double) throws {
        let s = WSCore.Suite.testing(modules: WSMediaModules); s.host.setOn("capture", true); let out = ProcessInfo.processInfo.environment["WS_RENDER_DIR"]
        let w = s.host.module(WindowsModule.self)!, a = s.host.module(AudioModule.self)!, m = s.host.module(MediaModule.self)!, c = s.host.module(CaptureModule.self)!, d = s.host.module(DesktopModule.self)!; _ = try w.saveLayout("Desk"); a.refresh(); try c.save((c.source as! SimulatedScreen).picture, kind: "Screenshot"); d.add(.clock)
        var pages: [(String, AnyView)] = [("windows", w.makeView()), ("audio", a.makeView()), ("media", m.makeView()), ("capture", c.makeView()), ("desktop", d.makeView()), ("audio-apps", AnyView(AudioPage(module: a, tab: .apps))), ("capture-saving", AnyView(CapturePage(module: c, tab: .options))), ("windows-layouts", AnyView(WindowsPage(module: w, tab: .layouts))), ("windows-rules", AnyView(WindowsPage(module: w, tab: .rules)))]
        if out != nil { pages += [("audio-eq", AnyView(AudioPage(module: a, tab: .equalizer))), ("audio-profiles", AnyView(AudioPage(module: a, tab: .automatic))), ("media-convert", AnyView(MediaPage(module: m, tab: .convert))), ("capture-record", AnyView(CapturePage(module: c, tab: .record))), ("desktop-widgets", AnyView(DesktopPage(module: d, tab: .widgets))), ("desktop-system", AnyView(DesktopPage(module: d, tab: .system))), ("capture-editor", AnyView(MarkupEditor(module: c, shot: c.history[0])))] }
        for (n, v) in pages { for dark in [true, false] where dark || out != nil {
            let t = s.themes.resolve(systemIsDark: dark), h = NSHostingView(rootView: v.environment(s).environment(\.theme, t).tint(t.accent).preferredColorScheme(dark ? .dark : .light)); h.frame = .init(x: 0, y: 0, width: width, height: 900); h.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let win = NSWindow(contentRect: h.frame, styleMask: .borderless, backing: .buffered, defer: false); win.isReleasedWhenClosed = false; win.appearance = h.appearance; win.contentView = h; h.layoutSubtreeIfNeeded()
            let r = try #require(h.bitmapImageRepForCachingDisplay(in: h.bounds)); h.cacheDisplay(in: h.bounds, to: r); let px = Pixels(try #require(r.cgImage)); #expect(Set(Swift.stride(from: 0, to: px.width * px.height, by: 37).map { px[$0 % px.width, $0 / px.width] }).count > 20, "\(n)")
            if let out { try r.representation(using: .png, properties: [:])!.write(to: URL(filePath: out).appending(path: "\(n)-\(Int(width))-\(dark ? "dark" : "light").png")) }; win.contentView = nil
        } }
    }
}
