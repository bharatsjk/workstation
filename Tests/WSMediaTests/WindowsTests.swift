import AppKit
import Testing
@testable import WSCore
@testable import WSMedia

@MainActor func windowsRig(_ granted: Set<PermissionKind> = [.accessibility]) -> (WSCore.Suite, WindowsModule, SimulatedWindows) {
    let s = WSCore.Suite.testing(granted: granted, modules: [WindowsModule.self]), m = s.host.module(WindowsModule.self)!
    return (s, m, m.backend as! SimulatedWindows)
}

@MainActor @Suite struct WindowGeometryTests {
    let areas = [CGRect(x: 0, y: 25, width: 1440, height: 875), CGRect(x: -1921, y: -300, width: 1921, height: 1055), CGRect(x: 1440, y: 0, width: 3440, height: 1440)]
    /// Every family that should fill the screen does so with no gap or overlap, including on odd sizes.
    @Test func tilesCoverTheScreen() {
        let sets: [[Placement]] = [[.left, .right], [.top, .bottom], [.topLeft, .topRight, .bottomLeft, .bottomRight], [.leftThird, .centerThird, .rightThird], [.leftTwoThirds, .rightThird], [.leftThird, .rightTwoThirds],
            [.topLeftSixth, .topCenterSixth, .topRightSixth, .bottomLeftSixth, .bottomCenterSixth, .bottomRightSixth], [.leftQuarter, .centerHalf, .rightQuarter], [.maximize]]
        for a in areas { for s in sets {
            let f = s.map { Tiling.frame($0.unit, in: a) }
            #expect(f.reduce(0) { $0 + $1.width * $1.height } == a.width * a.height)
            for (i, x) in f.enumerated() { #expect(a.contains(x)); for y in f[(i + 1)...] { let o = x.intersection(y); #expect(o.isNull || o.width * o.height == 0) } }
        } }
    }
    @Test func gapsAreEven() {
        let a = areas[0], l = Tiling.frame(Placement.left.unit, in: a, gap: 10), r = Tiling.frame(Placement.right.unit, in: a, gap: 10)
        #expect(l.minX - a.minX == 10); #expect(r.minX - l.maxX == 10); #expect(a.maxX - r.maxX == 10)
    }
    @Test func movingBetweenDisplaysFits() {
        let a = areas[0], b = areas[1]
        for f in [CGRect(x: 0, y: 25, width: 720, height: 875), CGRect(x: 1300, y: 800, width: 900, height: 700), CGRect(x: 10, y: 30, width: 3000, height: 2000)] { #expect(b.contains(Tiling.move(f, from: a, to: b))) }
        #expect(Tiling.move(.init(x: 0, y: 25, width: 720, height: 875), from: a, to: areas[2]) == .init(x: 1440, y: 0, width: 1720, height: 1440))
        #expect(Tiling.centered(.init(width: 400, height: 300), in: a).midX == a.midX)
    }
    @Test func fractionsParse() {
        #expect(Tiling.fraction("60%") == 0.6); #expect(Tiling.fraction("0.25") == 0.25); #expect(Tiling.fraction("3/5") == 0.6); #expect(Tiling.fraction("1") == 1)
        for bad in ["", "abc", "140", "-5", "1/0", "a/b"] { #expect(Tiling.fraction(bad) == nil, "\(bad)") }
    }
    @Test func edgesAndCornersSnap() {
        let d = DisplayInfo(id: "x", name: "X", frame: .init(x: 1440, y: 0, width: 2000, height: 1000), visible: .init(x: 1440, y: 25, width: 2000, height: 900))
        let cases: [(CGFloat, CGFloat, Placement?)] = [(1441, 500, .left), (3439, 500, .right), (2400, 1, .maximize), (1441, 3, .topLeft), (3438, 40, .topRight), (1442, 990, .bottomLeft), (3438, 960, .bottomRight), (2400, 500, nil), (2400, 999, nil), (100, 500, nil)]
        for (x, y, p) in cases { #expect(Tiling.snap(at: .init(x: x, y: y), on: d) == p, "\(x),\(y)") }
    }
}

@MainActor @Suite struct WindowLayoutTests {
    @Test func tilingAndRestoreThroughCommands() async {
        let (s, _, b) = windowsRig(); let start = b.list[0].frame
        #expect(await s.commands.run("windows.left").succeeded); #expect(b.list[0].frame == .init(x: 0, y: 25, width: 720, height: 805))
        #expect(await s.commands.run("windows.topRightSixth").succeeded); #expect(await s.commands.run("windows.nextDisplay").succeeded)
        #expect(b.screens[1].visible.contains(b.list[0].frame))
        #expect(await s.commands.run("windows.restore").succeeded); #expect(b.list[0].frame == start)
        #expect(await s.commands.run("windows.restore").succeeded == false)
        #expect(await s.commands.run("windows.custom", inputs: ["x": "10%", "y": "0", "width": "60%", "height": "1/2"]).succeeded); #expect(b.list[0].frame.width == 864)
        #expect(await s.commands.run("windows.custom", inputs: ["x": "60%", "y": "0", "width": "60%", "height": "50"]).succeeded == false)
        #expect(await s.commands.run("windows.minimizeOthers").succeeded); #expect(b.list.map(\.minimized) == [false, true, true])
    }
    @Test func deniedAccessibilityChangesNothing() async {
        let (s, m, b) = windowsRig([]); let start = b.list
        for id in ["windows.left", "windows.nextDisplay", "windows.minimizeOthers"] { guard case .denied(let why) = await s.commands.run(id) else { Issue.record("\(id) ran"); return }; #expect(why.contains("Accessibility")) }
        #expect(b.list == start)
        // Permission revoked while running: the engine reports it instead of pretending.
        let (s2, m2, b2) = windowsRig(); _ = try? m2.saveLayout("Desk"); b2.denied = true
        guard case .failed(let why) = await s2.commands.run("windows.restoreLayout") else { Issue.record("restored without access"); return }
        #expect(why.contains("Accessibility")); #expect(m.layouts.isEmpty)
    }
    @Test func twoDisplayRestoreWithAMissingDisplay() async throws {
        let (s, m, b) = windowsRig(); let saved = b.list
        #expect(await s.commands.run("windows.saveLayout", inputs: ["name": "Desk"]).succeeded)
        for i in b.list.indices { b.list[i].frame = .init(x: 5, y: 40, width: 300, height: 200) }
        try m.restore(m.layout(named: "desk")); #expect(b.list.map(\.frame) == saved.map(\.frame))
        // Unplug the external display. Its windows must land fully on the remaining one.
        b.screens.removeLast(); let p = try m.plan(m.layouts[0])
        #expect(p.missingDisplays == ["Studio Monitor"]); #expect(p.steps.filter(\.moved).count == 2)
        guard case .success(let r) = await s.commands.run("windows.restoreLayout", inputs: ["name": "Desk"]) else { Issue.record("no restore"); return }
        #expect(r.detail?.contains("Studio Monitor is not connected") == true); #expect(b.list.allSatisfy { b.screens[0].visible.contains($0.frame) })
        // Plug it back in: the original positions still come back.
        b.screens = SimulatedWindows().screens; try m.restore(m.layouts[0]); #expect(b.list.map(\.frame) == saved.map(\.frame))
    }
    @Test func layoutsMatchTitlesAndReportClosedApps() throws {
        let (_, m, b) = windowsRig()
        b.list.append(.init(id: 9, pid: 11, bundle: "demo.editor", app: "Editor", title: "Second.swift", frame: .init(x: 0, y: 25, width: 400, height: 400), minimized: false)); try m.saveLayout("Two")
        b.list.removeAll { $0.id == 2 }; b.list.reverse()
        let p = try m.plan(m.layouts[0]); #expect(p.missingApps == ["Browser"]); #expect(p.steps.first { $0.window.title == "Second.swift" }?.target.width == 400)
    }
    @Test func automaticRestoreNeedsOptInAndExactDisplays() throws {
        let (_, m, b) = windowsRig(); try m.saveLayout("Desk"); let saved = b.list.map(\.frame); b.list[0].frame.origin.x = 300
        m.displaysChanged(); #expect(b.list[0].frame.origin.x == 300)
        m.autoRestore = true; m.displaysChanged(); #expect(b.list[0].frame.origin.x == 300)
        m.layouts[0].restoresAutomatically = true; let both = b.screens; b.screens.removeLast(); m.displaysChanged(); #expect(b.list[0].frame.origin.x == 300)
        b.screens = both; m.displaysChanged(); #expect(b.list.map(\.frame) == saved)
    }
    @Test func rulesGroupsAndWorkspaces() async throws {
        let (s, m, b) = windowsRig()
        m.rules = [.init(bundle: "demo.terminal", app: "Terminal", placement: .rightThird, display: "UUID-A")]
        #expect(await s.commands.run("windows.applyRules").succeeded); #expect(b.list[2].frame == Tiling.frame(Placement.rightThird.unit, in: b.screens[0].visible))
        m.groups = [.init(name: "Code", bundles: ["demo.terminal", "demo.editor"])]; #expect(await s.commands.run("windows.showGroup", inputs: ["name": "code"]).succeeded); #expect(Set(b.list.prefix(2).map(\.app)) == ["Editor", "Terminal"])
        b.list.removeAll { $0.id == 2 }; try m.saveLayout("Focus"); b.list.append(SimulatedWindows().list[1])
        guard case .needsConfirmation(let p) = await s.commands.run("windows.switchWorkspace", inputs: ["name": "Focus"]) else { Issue.record("no preview"); return }
        #expect(p.changes.last?.to == "Browser"); #expect(await s.commands.run("windows.switchWorkspace", inputs: ["name": "Focus"], confirmed: true).succeeded); #expect(b.list.filter(\.minimized).map(\.app) == ["Browser"])
    }
    @Test func layoutControlRestoresAfterAMode() async throws {
        let (s, m, b) = windowsRig(); try m.saveLayout("Desk"); for i in b.list.indices { b.list[i].frame = .init(x: 5, y: 40, width: 300, height: 200) }; let before = b.list.map(\.frame)
        let mode = ModeDefinition(id: "t", name: "T", symbol: "circle", summary: "", actions: [.init("l", "Layout", .set(control: "windows.layout", value: m.layouts[0].id.uuidString))])
        await s.modes.activate(await s.modes.plan(mode)); #expect(b.list.map(\.frame) != before)
        await s.modes.restoreAll(); #expect(b.list.map(\.frame) == before)
    }
    @Test func switcherFiltersAndWraps() {
        let m = SwitcherModel(SimulatedWindows().list); #expect(m.current?.app == "Browser"); m.move(1); m.move(1); #expect(m.current?.app == "Editor"); m.move(-1); #expect(m.current?.app == "Terminal")
        m.query = "refer"; #expect(m.current?.app == "Browser"); m.query = "zzz"; #expect(m.current == nil)
    }
    @Test func pinsClampOpacityAndClose() {
        let b = PinBoard(); b.shows = false; let p = b.pin(nil, title: "t", size: .init(width: 1000, height: 500)); p.opacity = 0.01
        #expect(p.opacity == 0.2); #expect(abs((p.panel?.alphaValue ?? 0) - 0.2) < 0.01); #expect(p.panel?.level == .floating); b.closeAll(); #expect(b.pins.isEmpty); #expect(p.panel == nil)
    }
}

@MainActor @Suite struct WindowReviewFindings {
    /// Reading used to overwrite the saved arrangement, so moving a window during a mode lost it.
    @Test func readingTheLayoutNeverChangesTheBaseline() async throws {
        let (s, m, b) = windowsRig(); try m.saveLayout("Desk"); for i in b.list.indices { b.list[i].frame = .init(x: 5, y: 40, width: 300, height: 200) }; let before = b.list.map(\.frame)
        let mode = ModeDefinition(id: "t", name: "T", symbol: "circle", summary: "", actions: [.init("l", "Layout", .set(control: "windows.layout", value: m.layouts[0].id.uuidString))])
        await s.modes.activate(await s.modes.plan(mode)); #expect(m.layouts.map(\.name) == ["Desk"]); b.list[0].frame.origin.x += 60; let moved = b.list.map(\.frame)
        let r = await s.modes.restoreAll(); #expect(r.map(\.outcome) == [.keptManual]); #expect(b.list.map(\.frame) == moved)
        let kept = try #require(s.modes.journal.entries().first?.before.flatMap(WindowsModule.unpack)); try m.restore(kept); #expect(b.list.map(\.frame) == before)
    }
}
