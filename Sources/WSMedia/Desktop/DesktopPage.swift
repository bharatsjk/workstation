import SwiftUI
import UniformTypeIdentifiers
import WSCore

struct DesktopPage: View {
    @Environment(\.theme) private var theme
    @Environment(Suite.self) private var suite
    @Bindable var module: DesktopModule
    enum Tab: String, CaseIterable { case wallpaper = "Wallpaper", widgets = "Widgets", system = "Dock and appearance" }
    @State private var tab: Tab
    init(module: DesktopModule, tab: Tab = .wallpaper) { self.module = module; _tab = State(initialValue: tab) }

    var body: some View {
        Page("Desktop", subtitle: "Everything here can be put back.") { CommandButton("desktop.minimal", title: module.minimalSession == nil ? "Minimal desktop" : "Restore desktop", style: .primary) } content: {
            Picker("Section", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
            switch tab { case .wallpaper: wallpaper; case .widgets: widgets; case .system: system }
        }
    }
    private func attempt(_ f: () throws -> Void) { do { try f() } catch { suite.notices.post(.error, error.localizedDescription) } }
    private func choose(_ t: UTType, many: Bool = false) -> [URL] { let p = NSOpenPanel(); p.allowedContentTypes = [t]; p.allowsMultipleSelection = many; return p.runModal() == .OK ? p.urls : [] }

    @ViewBuilder private var wallpaper: some View {
        let _ = module.revision
        Block("Displays") {
            CommandButton("desktop.previousWallpaper", title: "Previous")
        } content: {
            ForEach(module.backend.displays()) { d in Row(d.name, detail: module.backend.wallpaper(d.id)?.lastPathComponent ?? "Unavailable", symbol: "display") { CommandButton("desktop.setWallpaper", title: "Change…", inputs: ["display": d.name]) } }
        }
        Block("Live wallpaper", note: module.liveOn ? module.stage.policy.pause ?? "Playing" : nil) {
            Toggle("Live wallpaper", isOn: .init(get: { module.liveOn }, set: { on in attempt { try module.setLive(on) } })).labelsHidden().toggleStyle(.switch)
        } content: {
            HStack(alignment: .top, spacing: Space.m) { ForEach(LiveStyle.allCases) { s in
                Button { if s == .video, module.video == nil { guard let u = choose(.movie).first else { return }; module.video = u }; attempt { module.liveOn ? try module.setLive(true, s) : (module.style = s) } } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Group { if s == .video { ZStack { theme.lifted; Image(systemName: "film").foregroundStyle(theme.inkSoft) } } else { LiveArt(style: s, state: StageState()) { nil } } }.frame(height: 78).clipShape(.rect(cornerRadius: 6)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(module.style == s ? theme.accent : theme.line, lineWidth: module.style == s ? 2 : 1))
                        HStack(spacing: 4) { Text(s.title); if module.style == s { Image(systemName: "checkmark").font(.caption) } }; Text(s.note).font(.caption).foregroundStyle(theme.inkSoft).lineLimit(2, reservesSpace: true)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                }.buttonStyle(.plain).accessibilityAddTraits(module.style == s ? .isSelected : [])
            } }
            if module.style == .video { Row("Video", detail: module.video?.lastPathComponent ?? "None chosen") { Button("Choose…") { if let u = choose(.movie).first { module.video = u; if module.liveOn { attempt { try module.setLive(true) } } } }.buttonStyle(.ws) } }
            Row("Play on battery", detail: "Off saves power. Low Power Mode always pauses it") { Toggle("Play on battery", isOn: $module.allowBattery).labelsHidden().toggleStyle(.switch) }
        }
        Block("Change on a schedule") {
            Row(module.rotation.map { "\($0.files.count) pictures" } ?? "Off", detail: "The same picture on every display") {
                if let r = module.rotation { Picker("Every", selection: .init(get: { r.minutes }, set: { m in var x = r; x.minutes = m; module.setRotation(x) })) { ForEach([15, 60, 240, 1440], id: \.self) { Text($0 < 60 ? "\($0) minutes" : $0 == 60 ? "Hour" : $0 == 1440 ? "Day" : "\($0 / 60) hours").tag($0) } }.fixedSize(); Button("Stop") { module.setRotation(nil) }.buttonStyle(.ws) }
                Button("Choose pictures…") { let f = choose(.image, many: true); if !f.isEmpty { module.setRotation(.init(files: f.map(\.path), minutes: module.rotation?.minutes ?? 60)) } }.buttonStyle(.ws)
            }
        }
    }
    @ViewBuilder private var widgets: some View {
        Block("On your desktop") { Menu("Add widget") { ForEach(DesktopWidget.Kind.allCases, id: \.self) { k in Button(k.title) { module.add(k) } } }.fixedSize() } content: {
            if module.widgets.isEmpty { EmptyNote("No widgets", "Widgets sit on the desktop behind your windows. Drag them where you like.") }
            ForEach(module.widgets) { w in Row(w.kind.title) { Button { module.remove(w) } label: { Image(systemName: "trash") }.buttonStyle(.plain).help("Remove widget").accessibilityLabel("Remove \(w.kind.title)") } }
            if !module.widgets.isEmpty { Row("Show widgets") { Toggle("Show widgets", isOn: .init(get: { module.widgetsOn }, set: { module.setWidgets($0) })).labelsHidden().toggleStyle(.switch) } }
        }
        Block("Desktop icons") {
            Row("Hide icons", detail: "Covers them with a picture of the wallpaper. Your files do not move") { CommandButton("desktop.icons", title: module.iconsHidden ? "Show" : "Hide") }
            Row("Use Finder’s own setting", detail: "Restarts Finder and stays after Workstation quits") { CommandButton("desktop.finderIcons", title: "Change…") }
        }
        Block("Pointer") { Row("Pointer ring", detail: "Pulses when you click") { CommandButton("desktop.cursor", title: module.cursorOn ? "Turn off" : "Turn on"); CommandButton("desktop.findCursor", title: "Find pointer") } }
    }
    @ViewBuilder private var system: some View {
        let _ = module.revision, d = module.backend.dock
        Block("Appearance") {
            Row("Now", value: module.backend.isDark ? "Dark" : "Light")
            Row("Schedule", detail: module.schedule.map { "Light at \(clock($0.light)), dark at \(clock($0.dark))" } ?? "Off") { if module.schedule != nil { Button("Stop") { module.setSchedule(nil) }.buttonStyle(.ws) }; CommandButton("desktop.scheduleAppearance", title: "Set times…"); CommandButton("desktop.appearance", title: "Switch now") }
        }
        Block("Dock and menu bar") { CommandButton("desktop.dock", title: "Change…") } content: {
            Row("Hide automatically", value: d.autohide ? "On" : "Off"); Row("Magnification", value: d.magnification ? "On" : "Off"); Row("Size", value: Format.percent(d.size)); Row("Edge", value: d.edge.capitalized); Row("Hide menu bar automatically", value: d.menuBarAutohide ? "On" : "Off")
        }
        Block("Color and theme") {
            Row("Workstation accent", detail: "macOS offers no way for an app to change the system accent") { CommandButton("desktop.accent", title: "Set color…"); Button("System accent…") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Appearance-Settings.extension")!) }.buttonStyle(.ws).disabled(suite.isIsolated) }
            Row("Theme file") { CommandButton("desktop.importTheme", title: "Import…"); CommandButton("desktop.exportTheme", title: "Export…") }
        }
    }
    private func clock(_ m: Int) -> String { String(format: "%d:%02d", m / 60, m % 60) }
}
