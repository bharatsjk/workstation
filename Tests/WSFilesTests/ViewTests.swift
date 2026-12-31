import SwiftUI
import Testing
@testable import WSCore
@testable import WSFiles

@MainActor @Suite struct ViewTests {
    func render<V: View>(_ v: V, _ s: WSCore.Suite, width: CGFloat, dark: Bool, height: CGFloat = 900) async -> NSBitmapImageRep {
        let h = NSHostingView(rootView: v.environment(s).environment(\.theme, s.themes.resolve(systemIsDark: dark)).environment(\.colorScheme, dark ? .dark : .light).frame(width: width, height: height))
        let w = NSWindow(contentRect: .init(x: -5000, y: -5000, width: width, height: height), styleMask: .borderless, backing: .buffered, defer: false); w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua); w.contentView = h; h.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(150)); h.layoutSubtreeIfNeeded()
        let r = h.bitmapImageRepForCachingDisplay(in: h.bounds)!; h.cacheDisplay(in: h.bounds, to: r); return r
    }
    /// Set WSFILES_RENDER to a folder to keep the pictures.
    @Test func pagesRenderInIsolatedSuites() async throws {
        let out = ProcessInfo.processInfo.environment["WSFILES_RENDER"].map { URL(filePath: $0) }
        let s = WSCore.Suite.testing(modules: WSFilesModules); s.host.setOn("clipboard", true); let clip = s.host.module(ClipboardModule.self)!, st = s.host.module(StorageModule.self)!
        clip.setCapture(true); for t in ["Meeting moved to Thursday at 10:30", "https://example.com/reference/typography", "let total = rows.reduce(0, +)"] { clip.store.add(kind: .text, text: t) }; clip.store.update(clip.store.clips[1].id) { $0.pinned = true }; clip.setCapture(false); clip.store.open()
        st.prepareSample(); _ = await s.commands.run("storage.scan"); _ = await s.commands.run("storage.duplicates"); await s.host.module(GamingModule.self)!.load()
        for id in ["clipboard", "storage", "apps", "archives", "gaming"] { for (width, dark) in out == nil ? [(CGFloat(700), true)] : [(700, true), (700, false), (1200, true), (1200, false)] {
            let r = await render(s.host.active[id]!.makeView(), s, width: width, dark: dark); #expect(r.pixelsWide >= Int(width))
            // A page that failed to draw is one flat color.
            var colors: Set<String> = []; for x in stride(from: 20, to: r.pixelsWide, by: 37) { for y in stride(from: 10, to: r.pixelsHigh, by: 23) { colors.insert(r.colorAt(x: x, y: y)?.description ?? "") } }; #expect(colors.count > 3, "\(id) looks empty")
            if let out { try r.representation(using: .png, properties: [:])?.write(to: out.appending(path: "\(id)-\(Int(width))-\(dark ? "dark" : "light").png")) }
        } }
        let ap = s.host.module(AppsModule.self)!, ar = s.host.module(ArchivesModule.self)!, g = s.host.module(GamingModule.self)!
        let tabs: [(String, AnyView)] = StorageView.Tab.allCases.map { ("storage-\($0)", AnyView(StorageView(m: st, tab: $0))) } + AppsView.Tab.allCases.map { ("apps-\($0)", AnyView(AppsView(m: ap, tab: $0))) }
            + ArchivesView.Tab.allCases.map { ("archives-\($0)", AnyView(ArchivesView(m: ar, tab: $0))) } + GamingView.Tab.allCases.map { ("gaming-\($0)", AnyView(GamingView(m: g, tab: $0))) }
        for (n, v) in tabs { let r = await render(v, s, width: 900, dark: true); var tones: Set<Int> = []; for x in stride(from: 20, to: r.pixelsWide, by: 23) { for y in stride(from: 10, to: r.pixelsHigh, by: 13) { tones.insert(Int((r.colorAt(x: x, y: y)?.brightnessComponent ?? 0) * 50)) } }
            #expect(tones.count > 3, "\(n) looks empty"); if let out { try r.representation(using: .png, properties: [:])?.write(to: out.appending(path: "\(n).png")) } }
        guard let out else { return }
        for (n, v) in [("map", AnyView(ScrollView { MapTab(m: st).padding() })), ("clean", AnyView(ScrollView { CleanTab(m: st).padding() })), ("tools", AnyView(ScrollView { ToolsTab(m: st).padding() })), ("saved", AnyView(ScrollView { SavedTab(m: st).padding() })), ("profile", AnyView(ScrollView { ProfileEditor(m: s.host.module(GamingModule.self)!, game: Game(id: "steam:1", name: "Portal 2", source: .steam, path: "/x", appID: "620", size: nil, drive: nil, isPresent: true)) {}.padding() }))] {
            let r = await render(v.background(s.themes.resolve(systemIsDark: true).base), s, width: 700, dark: true); try r.representation(using: .png, properties: [:])?.write(to: out.appending(path: "tab-\(n).png"))
        }
    }
}
