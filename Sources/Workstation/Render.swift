import AppKit
import SwiftUI
import WSCore

/// Offscreen renders of real views with an isolated suite. No screen capture and no permission.
@MainActor
enum Render {
    static func image<V: View>(_ v: V, size: CGSize, dark: Bool, settle: Double) async -> Data? {
        let w = NSWindow(contentRect: .init(origin: .init(x: -20000, y: -20000), size: size), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false; w.titlebarAppearsTransparent = true; w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let h = NSHostingView(rootView: v.frame(width: size.width, height: size.height, alignment: .top).clipped()); h.sizingOptions = []; h.frame = .init(origin: .zero, size: size); w.contentView = h; w.setContentSize(size); w.orderFrontRegardless(); w.layoutIfNeeded()
        try? await Task.sleep(for: .seconds(settle)); w.displayIfNeeded()
        guard let rep = h.bitmapImageRepForCachingDisplay(in: h.bounds) else { return nil }
        h.cacheDisplay(in: h.bounds, to: rep); w.orderOut(nil); w.contentView = nil
        return rep.representation(using: .png, properties: [:])
    }
    /// name, page, size, dark, theme
    static func run(to dir: URL, only: String?) async {
        Typeface.register(resources: Diagnostics.resources())
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let s = Suite.testing(modules: []); s.commands.register([Command("app.palette", "Open command palette", module: "app") { _ in CommandResult("") }, Command("app.diagnostics", "Create diagnostics report", module: "app") { _ in CommandResult("") }])
        s.host.register(allModules); for i in allModules where !i.info.defaultOn { s.settings.set("module." + i.info.id, true) }; s.host.startEnabled()
        Demo.fill(s)
        let nav = Navigation(suite: s)
        var shots: [(String, String, CGSize, Bool, ThemeName)] = (MainView.home.map(\.0) + allModules.map { $0.info.id }.filter { $0 != "modes" }).map { ($0, $0, CGSize(width: 1120, height: 800), true, .noir) }
        shots += [("overview-ivory", "overview", .init(width: 1120, height: 800), false, .ivory), ("overview-heritage", "overview", .init(width: 1120, height: 800), true, .heritage), ("overview-bordeaux", "overview", .init(width: 1120, height: 800), true, .bordeaux), ("overview-narrow", "overview", .init(width: 700, height: 800), true, .noir), ("modes-narrow-ivory", "modes", .init(width: 700, height: 800), false, .ivory)]
        for (name, page, size, dark, theme) in shots where only == nil || name.contains(only!) {
            s.themes.name = theme; nav.page = page
            if page == "modes", let m = s.host.module(ModesModule.self) { await m.show(s.modes.mode("gaming")!) }
            let v = Themed(suite: s) { RenderFrame(nav: nav) }.environment(\.colorScheme, dark ? .dark : .light)
            if let d = await image(v, size: size, dark: dark, settle: 0.7) { try? d.write(to: dir.appending(path: name + ".png")) }
        }
        for (name, q, theme, dark) in [("palette", "", ThemeName.noir, true), ("palette-search", "win", .noir, true), ("palette-answer", "48 * 1.15", .ivory, false)] where only == nil || name.contains(only!) {
            s.themes.name = theme; s.themes.glass = false; let m = PaletteModel(suite: s); m.reset(); m.query = q; await m.settle()
            if let d = await image(Themed(suite: s) { PaletteView(model: m).padding(30).frame(width: 680, height: 560, alignment: .top) }, size: .init(width: 680, height: 560), dark: dark, settle: 0.4) { try? d.write(to: dir.appending(path: name + ".png")) }
        }
    }
}

/// Same pages beside a plain sidebar. The system split view uses glass layers that offscreen capture cannot draw.
private struct RenderFrame: View {
    @Environment(Suite.self) private var suite; @Environment(\.theme) private var theme
    let nav: Navigation
    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                ForEach(MainView.home, id: \.0) { row($0.0, $0.1, $0.2) }
                ForEach(ModuleGroup.allCases.filter { $0 != .home }, id: \.self) { g in
                    let l = suite.host.infos.filter { $0.group == g }
                    if !l.isEmpty { Text(g.rawValue).font(.caption).foregroundStyle(theme.inkSoft).padding(.top, 5); ForEach(l) { row($0.id, $0.name, $0.symbol) } }
                }
                Spacer()
            }.padding(14).padding(.top, 20).frame(width: 190, alignment: .leading).background(theme.raised)
            PageContent(nav: nav).environment(\.staticLayout, true).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).background(theme.base)
        }.foregroundStyle(theme.ink)
    }
    private func row(_ id: String, _ name: String, _ symbol: String) -> some View { HStack(spacing: 7) { Image(systemName: symbol).frame(width: 18); Text(name) }.lineLimit(1).foregroundStyle(nav.page == id ? theme.accent : theme.ink) }
}

/// Synthetic content for renders and the demo. Clearly labelled, never used in a normal session.
@MainActor
enum Demo {
    static func fill(_ s: Suite) {
        s.settings.set("welcome.done", true)
        for id in ["power.wake", "productivity.note", "windows.left", "modes.show"] where s.commands.commands[id] != nil { s.commands.toggleFavorite(id) }
        s.settings.set("notes.items", [Note(text: "# Desk setup\n\n- [x] Label the display cable\n- [ ] Compare dock firmware\n\nKeep the **SSD** on the rear port."), Note(text: "Ideas for the weekend build")])
        s.settings.set("private.tasks", [TaskItem(title: "Review window layout presets", due: .now), TaskItem(title: "Measure SSD throughput"), TaskItem(title: "Back up game saves", done: true, finished: .now)])
        s.settings.set("snippets", [Snippet(trigger: ";sig", text: "Best regards"), Snippet(trigger: ";today", text: "{date}")])
        for i in 0..<90 { let x = Double(i); s.readings.push("cpu", 22 + 14 * sin(x / 7) + 9 * sin(x / 2.3)); s.readings.push("memory", 41 + 5 * sin(x / 20)) }
        for (id, label, v, d) in [("cpu", "Processor", "24%", "Demo data"), ("memory", "Memory pressure", "Normal", "9.8 of 16 GB used"), ("disk", "Demo SSD", "640 GB free", "Connected"), ("power", "Power", "82%", "On adapter")] where s.readings.values[id]?.value == nil { s.readings.publish(Reading(id, module: "demo", label: label, value: v, detail: d)) }
        s.notices.post(.info, "Demo session", detail: "Synthetic data. Nothing on this Mac is read or changed.")
    }
}
