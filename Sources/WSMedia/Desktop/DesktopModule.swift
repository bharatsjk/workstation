import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WSCore

@MainActor @Observable
final class DesktopModule: WorkstationModule {
    static let info = ModuleInfo("desktop", "Desktop", group: .workspace, symbol: "menubar.dock.rectangle", summary: "Wallpapers, widgets, light and dark, Dock and icons", background: "Nothing, unless you turn on a live wallpaper, widget, schedule or pointer effect")
    @ObservationIgnored let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    @ObservationIgnored var backend: DesktopBackend { didSet { stage.backend = backend } }
    let stage: Stage
    @ObservationIgnored let cursor = CursorEffect()
    private(set) var cursorOn = false
    private(set) var revision = 0
    @ObservationIgnored private(set) var widgetWindows: [UUID: FloatingPanel] = [:]
    @ObservationIgnored private var timers: [String: UUID] = [:]
    @ObservationIgnored private var moves: [UUID: NSObjectProtocol] = [:]

    init(suite: Suite) { self.suite = suite; let b: DesktopBackend = suite.isIsolated ? SimulatedDesktop() : SystemDesktop(); backend = b; stage = Stage(backend: b, shows: !suite.isIsolated) }

    // MARK: Preferences
    private func get<T: Codable>(_ k: String, _ d: T) -> T { suite.settings.get(k, d) }
    private(set) var iconsHidden: Bool { get { get("desktop.iconsHidden", false) } set { suite.settings.set("desktop.iconsHidden", newValue) } }
    private(set) var liveOn: Bool { get { get("desktop.live", false) } set { suite.settings.set("desktop.live", newValue) } }
    var style: LiveStyle { get { get("desktop.style", .contours) } set { suite.settings.set("desktop.style", newValue) } }
    var video: URL? { get { get("private.desktop.video", String?.none).map { URL(filePath: $0) } } set { suite.settings.set("private.desktop.video", newValue?.path) } }
    var allowBattery: Bool { get { get("desktop.battery", false) } set { suite.settings.set("desktop.battery", newValue); stage.apply({ var p = stage.policy; p.allowBattery = newValue; return p }()) } }
    var widgets: [DesktopWidget] { get { get("desktop.widgets", []) } set { suite.settings.set("desktop.widgets", newValue) } }
    private(set) var widgetsOn: Bool { get { get("desktop.widgetsOn", true) } set { suite.settings.set("desktop.widgetsOn", newValue) } }
    private(set) var schedule: AppearanceSchedule? { get { get("desktop.schedule", nil) } set { suite.settings.set("desktop.schedule", newValue) } }
    private(set) var rotation: WallpaperRotation? { get { get("private.desktop.rotation", nil) } set { suite.settings.set("private.desktop.rotation", newValue) } }
    private var previous: [String: String] { get { get("private.desktop.previous", [:]) } set { suite.settings.set("private.desktop.previous", newValue) } }

    func activate() {
        if liveOn || iconsHidden { do { try rebuild() } catch { liveOn = false; suite.notices.post(.warning, "The live wallpaper did not start", detail: error.localizedDescription) } }
        showWidgets(); armSchedules()
        if !suite.isIsolated {
            scope.observe(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in guard let self else { return }; self.revision += 1; if self.liveOn || self.iconsHidden { try? self.rebuild() } }
            scope.observe(NSWorkspace.didWakeNotification, center: NSWorkspace.shared.notificationCenter) { [weak self] _ in self?.armSchedules() }
        }
    }
    func deactivate() { stage.tearDown(); closeWidgets(); cursor.stop(); cursorOn = false; timers = [:] }

    // MARK: Wallpaper
    private func rebuild() throws { try stage.set(style: liveOn ? style : nil, video: video, hidesIcons: iconsHidden, allowBattery: allowBattery) }
    func setLive(_ on: Bool, _ s: LiveStyle? = nil) throws {
        let old = (liveOn, style); if let s { style = s }; liveOn = on
        do { try rebuild() } catch { (liveOn, style) = (old.0, old.1); try? rebuild(); throw error }
    }
    func setIcons(hidden: Bool) throws { iconsHidden = hidden; try rebuild() }
    func setWallpaper(_ u: URL, _ uuid: String) throws {
        guard FileManager.default.isReadableFile(atPath: u.path) || suite.isIsolated && u.path.hasPrefix("/demo/") else { throw Problem("\(u.lastPathComponent) is not available") }
        let old = backend.wallpaper(uuid); try backend.setWallpaper(u, uuid); if let old, old != u { previous[uuid] = old.path }; revision += 1
        if iconsHidden, !liveOn { try rebuild() }
    }
    private func targets(_ name: String?) throws -> [DisplayInfo] {
        let all = backend.displays(); guard let name, !name.isEmpty, name != "All displays" else { return all }
        guard let d = all.first(where: { $0.id == name || $0.name.localizedCaseInsensitiveContains(name) }) else { throw Problem("No display is named “\(name)”") }; return [d]
    }
    // MARK: Schedules
    private func arm(_ key: String, at d: Date?, _ body: @escaping @MainActor () async -> Void) {
        scope.release(timers[key]); timers[key] = nil; guard let d, !suite.isIsolated else { return }
        timers[key] = scope.task { try? await Task.sleep(for: .seconds(max(1, d.timeIntervalSinceNow))); if !Task.isCancelled { await body() } }
    }
    /// One timer for the next change. Nothing runs in between.
    private func armSchedules() {
        if schedule != nil || rotation != nil { Task { await runSchedules(at: .now) } }
        arm("appearance", at: schedule?.next(after: .now)) { [weak self] in self?.armSchedules() }; arm("rotation", at: rotation?.next(after: .now)) { [weak self] in self?.armSchedules() }
    }
    func runSchedules(at d: Date) async {
        if let s = schedule { let dark = s.isDark(at: AppearanceSchedule.minutes(d)); if dark != backend.isDark { do { try await backend.setDark(dark); revision += 1 } catch { schedule = nil; suite.notices.post(.error, "The light and dark schedule stopped", detail: error.localizedDescription) } } }
        if let f = rotation?.file(at: d) { for x in backend.displays() where backend.wallpaper(x.id)?.path != f { try? setWallpaper(URL(filePath: f), x.id) } }
    }
    func setSchedule(_ s: AppearanceSchedule?) { schedule = s; armSchedules() }
    func setRotation(_ r: WallpaperRotation?) { rotation = r; armSchedules() }

    // MARK: Widgets
    func setWidgets(_ on: Bool) { widgetsOn = on; showWidgets() }
    func add(_ k: DesktopWidget.Kind) { var w = DesktopWidget(k); w.y += Double(widgets.count) * 40; widgets.append(w); showWidgets() }
    func remove(_ w: DesktopWidget) { widgets.removeAll { $0.id == w.id }; showWidgets() }
    private func closeWidgets() { moves.values.forEach(NotificationCenter.default.removeObserver); moves = [:]; widgetWindows.values.forEach { $0.contentView = nil; $0.close() }; widgetWindows = [:] }
    private func showWidgets() {
        closeWidgets(); guard widgetsOn else { return }
        for w in widgets {
            let area = NSScreen.screens.first?.frame ?? .init(x: 0, y: 0, width: 1440, height: 900), s = w.kind.size, p = FloatingPanel(CGRect(x: area.minX + min(w.x, area.width - s.width), y: area.maxY - min(w.y, area.height - s.height) - s.height, width: s.width, height: s.height), level: .init(Int(CGWindowLevelForKey(.desktopIconWindow)) + 2))
            p.hasShadow = false; p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            let dark = NSApp?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua; p.contentView = NSHostingView(rootView: WidgetView(widget: w).environment(suite).environment(\.theme, suite.themes.resolve(systemIsDark: dark)))
            moves[w.id] = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: p, queue: .main) { [weak self, weak p] _ in MainActor.assumeIsolated { guard let self, let p, let i = self.widgets.firstIndex(where: { $0.id == w.id }) else { return }; self.widgets[i].x = p.frame.minX - area.minX; self.widgets[i].y = area.maxY - p.frame.maxY } }
            widgetWindows[w.id] = p; if !suite.isIsolated { p.orderFrontRegardless() }
        }
    }
    static let minimal = ModeDefinition(id: "desktop.minimal", name: "Minimal desktop", symbol: "rectangle.dashed", summary: "Hides icons and widgets, stops the live wallpaper and hides the Dock", actions: [
        .init("icons", "Hide desktop icons", .set(control: "desktop.icons", value: "hidden")), .init("widgets", "Hide widgets", .set(control: "desktop.widgets", value: "off")), .init("live", "Stop live wallpaper", .set(control: "desktop.liveWallpaper", value: "off")), .init("dock", "Hide the Dock automatically", .set(control: "desktop.dockAutohide", value: "on"))])

    // MARK: Registry
    private var live: Availability { suite.isIsolated ? .unavailable("Not available with demo data") : .available }
    private static let automation = "macOS asks once whether Workstation may control System Events."
    var commands: [Command] {
        func c(_ id: String, _ title: String, _ sub: String, _ symbol: String, inputs: [CommandInput] = [], keywords: [String] = [], effect: SideEffect = .changesSetting, recovery: String? = "Run it again",
               availability: @escaping @MainActor () -> Availability = { .available }, preview: (@MainActor (Inputs) async throws -> CommandPreview)? = nil, _ run: @escaping @MainActor (Inputs) async throws -> CommandResult) -> Command {
            Command("desktop." + id, title, subtitle: sub, symbol: symbol, module: "desktop", keywords: ["desktop"] + keywords, inputs: inputs, effect: effect, recovery: recovery, availability: availability, preview: preview, run: run)
        }
        func on(_ b: Bool) -> String { b ? "On" : "Off" }
        func dockGoal(_ i: Inputs) throws -> DockState {
            var d = self.backend.dock
            if let v = i["autohide"], !v.isEmpty { d.autohide = v == "On" }; if let v = i["magnification"], !v.isEmpty { d.magnification = v == "On" }; if let v = i["menuBar"], !v.isEmpty { d.menuBarAutohide = v == "On" }
            if let v = i["edge"], !v.isEmpty { d.edge = v.lowercased() }; if let v = i["size"], !v.isEmpty { guard let f = Tiling.fraction(v) else { throw Problem("Use a size from 0 to 100") }; d.size = f }; return d
        }
        let onOff = CommandInput.Kind.choice(["On", "Off"])
        return [
            c("setWallpaper", "Set wallpaper", "One display or all of them", "photo", inputs: [.init("file", "Picture", kind: .file), .init("display", "Display", placeholder: "All displays", optional: true)], keywords: ["background"], recovery: "Use Previous wallpaper", preview: { i in
                let u = URL(filePath: i["file"]!); return .init("Change the wallpaper?", changes: try self.targets(i["display"]).map { .init($0.name, from: self.backend.wallpaper($0.id)?.lastPathComponent, to: u.lastPathComponent) }, confirmLabel: "Change")
            }) { i in let u = URL(filePath: i["file"]!); _ = try ImageTools.load(u, maxPixels: 64); let t = try self.targets(i["display"]); for d in t { try self.setWallpaper(u, d.id) }; return .init("Wallpaper changed on \(t.count) display\(t.count == 1 ? "" : "s")") },
            c("previousWallpaper", "Previous wallpaper", "Return to the picture before the last change", "arrow.uturn.backward", availability: { self.previous.isEmpty ? .unavailable("Workstation has not changed the wallpaper") : .available }) { _ in
                var n = 0; for d in self.backend.displays() { if let p = self.previous[d.id] { try self.setWallpaper(URL(filePath: p), d.id); n += 1 } }; guard n > 0 else { throw Problem("Those displays are not connected") }; return .init("Previous wallpaper restored")
            },
            c("liveWallpaper", "Start or stop live wallpaper", "Pauses on battery and when covered", "sparkles.rectangle.stack", keywords: ["video", "animated"]) { _ in try self.setLive(!self.liveOn); return .init(self.liveOn ? "Live wallpaper on" : "Live wallpaper off") },
            c("icons", "Hide or show desktop icons", "Covers them with a picture of the wallpaper. Files stay put", "eye.slash", keywords: ["finder"]) { _ in try self.setIcons(hidden: !self.iconsHidden); return .init(self.iconsHidden ? "Desktop icons hidden" : "Desktop icons shown") },
            c("finderIcons", "Set Finder desktop icons", "Changes Finder itself and restarts it", "folder.badge.gearshape", inputs: [.init("icons", "Desktop icons", kind: .choice(["Shown", "Hidden"]))], recovery: "Run it again with the other choice", preview: { i in .init("Change Finder?", changes: [.init("Finder desktop icons", to: i["icons"]!)], warning: "Finder closes and reopens its windows. This stays in effect after Workstation quits.", confirmLabel: "Change Finder") }) { i in try await self.backend.setFinderIcons(i["icons"] == "Shown"); return .init("Finder restarted with desktop icons \(i["icons"]!.lowercased())") },
            c("widgets", "Show or hide desktop widgets", "Clock, calendar and readings", "widget.small", availability: { self.widgets.isEmpty ? .unavailable("Add a widget on the Desktop page first") : .available }) { _ in self.setWidgets(!self.widgetsOn); return .init(self.widgetsOn ? "Widgets shown" : "Widgets hidden") },
            c("appearance", "Switch light or dark", "For the whole Mac", "circle.lefthalf.filled", keywords: ["dark mode", "theme"], preview: { _ in .init("Switch appearance?", changes: [.init("Appearance", from: self.backend.isDark ? "Dark" : "Light", to: self.backend.isDark ? "Light" : "Dark")], warning: Self.automation, confirmLabel: "Switch") }) { _ in let d = !self.backend.isDark; try await self.backend.setDark(d); self.revision += 1; return .init(d ? "Dark appearance" : "Light appearance") },
            c("scheduleAppearance", "Schedule light and dark", "Switch at two times each day", "clock.badge", inputs: [.init("light", "Light at", placeholder: "7:00"), .init("dark", "Dark at", placeholder: "19:00")], recovery: "Stop the schedule on the Desktop page", preview: { i in .init("Follow this schedule?", changes: [.init("Light", to: i["light"]!), .init("Dark", to: i["dark"]!)], warning: Self.automation, confirmLabel: "Start schedule") }) { i in
                guard let l = Self.clock(i["light"]), let d = Self.clock(i["dark"]), l != d else { throw Problem("Enter two different times such as 7:00 and 19:30") }; self.setSchedule(.init(light: l, dark: d)); return .init("Light at \(i["light"]!), dark at \(i["dark"]!)")
            },
            c("dock", "Change the Dock", "Size, edge, hiding and magnification", "dock.rectangle", inputs: [.init("autohide", "Hide automatically", kind: onOff, optional: true), .init("magnification", "Magnification", kind: onOff, optional: true), .init("size", "Size", kind: .number, placeholder: "40%", optional: true), .init("edge", "Edge", kind: .choice(["Left", "Bottom", "Right"]), optional: true), .init("menuBar", "Hide menu bar automatically", kind: onOff, optional: true)], preview: { i in
                let a = self.backend.dock, b = try dockGoal(i); var ch: [Change] = []
                if a.autohide != b.autohide { ch.append(.init("Hide automatically", from: on(a.autohide), to: on(b.autohide))) }; if a.magnification != b.magnification { ch.append(.init("Magnification", from: on(a.magnification), to: on(b.magnification))) }
                if abs(a.size - b.size) > 0.01 { ch.append(.init("Size", from: Format.percent(a.size), to: Format.percent(b.size))) }; if a.edge != b.edge { ch.append(.init("Edge", from: a.edge.capitalized, to: b.edge.capitalized)) }; if a.menuBarAutohide != b.menuBarAutohide { ch.append(.init("Hide menu bar automatically", from: on(a.menuBarAutohide), to: on(b.menuBarAutohide))) }
                guard !ch.isEmpty else { throw Problem("The Dock is already set that way") }; return .init("Change the Dock?", changes: ch, warning: Self.automation, confirmLabel: "Change")
            }) { i in try await self.backend.setDock(dockGoal(i)); self.revision += 1; return .init("Dock changed") },
            c("cursor", "Turn pointer ring on or off", "A ring around the pointer that pulses on click", "cursorarrow.rays", keywords: ["mouse", "highlight"], effect: .opensInterface, availability: { self.live }) { _ in self.cursorOn ? self.cursor.stop() : self.cursor.start(); self.cursorOn.toggle(); return .init(self.cursorOn ? "Pointer ring on" : "Pointer ring off") },
            c("findCursor", "Find the pointer", "Flashes a ring around it", "scope", keywords: ["mouse", "lost"], effect: .opensInterface, recovery: nil, availability: { self.live }) { _ in self.cursor.find(); return .init("Pointer shown") },
            c("accent", "Set Workstation accent color", "Hex value, or default", "paintpalette", inputs: [.init("color", "Color", placeholder: "#C6AD82")], keywords: ["theme"], recovery: "Run it with “default”") { i in
                let v = i["color"]!.trimmingCharacters(in: .init(charactersIn: "# ")); if v.lowercased() == "default" { self.suite.themes.accent = nil; return .init("Default accent restored") }
                guard v.count == 6, let n = UInt32(v, radix: 16) else { throw Problem("Use six hex digits such as #C6AD82") }; self.suite.themes.accent = n; return .init("Accent is #\(v.uppercased())")
            },
            c("importTheme", "Import theme", "A JSON file exported from Workstation", "square.and.arrow.down", inputs: [.init("file", "Theme file", kind: .file)], recovery: "Reset the theme in Settings", preview: { i in let p = try JSONDecoder().decode(Palette.self, from: Data(contentsOf: URL(filePath: i["file"]!))); return .init("Use this theme?", changes: [.init("Background", to: String(format: "#%06X", p.base)), .init("Text", to: String(format: "#%06X", p.ink)), .init("Accent", to: String(format: "#%06X", p.accent))], confirmLabel: "Use theme") }) { i in try self.suite.themes.importTheme(Data(contentsOf: URL(filePath: i["file"]!))); return .init("Theme imported") },
            c("exportTheme", "Export theme", "Saves the current colors as JSON", "square.and.arrow.up", inputs: [.init("folder", "Folder", kind: .folder)], effect: .writesFiles, recovery: "Move the file to the Trash") { i in let u = Naming.unique(URL(filePath: i["folder"]!).appending(path: "Workstation theme.json")); try self.suite.themes.exportTheme(systemIsDark: self.backend.isDark).write(to: u); return .init("Saved \(u.lastPathComponent)", copyable: u.path) },
            c("minimal", "Minimal desktop on or off", "Hides icons, widgets, live wallpaper and the Dock", "rectangle.dashed", keywords: ["focus", "clean"], preview: { _ in
                if self.minimalSession != nil { return .init("Restore your desktop?", changes: [.init("Minimal desktop", from: "On", to: "Off")], confirmLabel: "Restore") }
                let p = await self.suite.modes.plan(Self.minimal), run = p.steps.filter { p.defaultSelection.contains($0.id) }; guard !run.isEmpty else { throw Problem("Your desktop is already minimal") }
                return .init("Turn on Minimal desktop?", changes: run.map { .init($0.action.label, from: $0.current, to: $0.target) }, warning: run.contains { $0.id == "dock" } ? Self.automation : nil, confirmLabel: "Turn on")
            }) { _ in
                if let s = self.minimalSession { await self.suite.modes.restore(s); return .init("Desktop restored") }
                let r = await self.suite.modes.activate(self.suite.modes.plan(Self.minimal)); return .init("Minimal desktop on", detail: r.filter { $0.outcome == .failed }.compactMap(\.detail).first)
            },
        ]
    }
    var minimalSession: String? { suite.modes.sessions.last { $0.mode == Self.minimal.id }?.id }
    static func clock(_ s: String?) -> Int? { let p = (s ?? "").split(separator: ":").map { Int($0) }; guard p.count == 2, let h = p[0], let m = p[1], (0..<24).contains(h), (0..<60).contains(m) else { return nil }; return h * 60 + m }

    var controls: [SettingControl] {
        func onOff(_ id: String, _ label: String, _ read: @escaping @MainActor () -> Bool, _ write: @escaping @MainActor (Bool) async throws -> Void) -> SettingControl {
            .init(id, label, choices: { [("on", "On"), ("off", "Off")] }, read: { read() ? "on" : "off" }, write: { try await write($0 == "on") })
        }
        func wall(_ id: String, _ label: String, _ uuid: @escaping @MainActor () -> String?) -> SettingControl {
            .init(id, label, availability: { uuid() == nil ? .unavailable("That display is not connected") : .available }, read: { uuid().flatMap(self.backend.wallpaper)?.path }, write: { v in guard let u = uuid() else { throw Problem("That display is not connected") }; try self.setWallpaper(URL(filePath: v), u) })
        }
        return [
            .init("desktop.icons", "Desktop icons", choices: { [("shown", "Shown"), ("hidden", "Hidden")] }, read: { self.iconsHidden ? "hidden" : "shown" }, write: { try self.setIcons(hidden: $0 == "hidden") }),
            .init("desktop.appearance", "Appearance", choices: { [("light", "Light"), ("dark", "Dark")] }, read: { self.backend.isDark ? "dark" : "light" }, write: { try await self.backend.setDark($0 == "dark"); self.revision += 1 }),
            onOff("desktop.dockAutohide", "Hide the Dock automatically", { self.backend.dock.autohide }) { var d = self.backend.dock; d.autohide = $0; try await self.backend.setDock(d); self.revision += 1 },
            onOff("desktop.menuBarAutohide", "Hide the menu bar automatically", { self.backend.dock.menuBarAutohide }) { var d = self.backend.dock; d.menuBarAutohide = $0; try await self.backend.setDock(d); self.revision += 1 },
            onOff("desktop.liveWallpaper", "Live wallpaper", { self.liveOn }) { try self.setLive($0) },
            onOff("desktop.widgets", "Desktop widgets", { self.widgetsOn && !self.widgets.isEmpty }) { self.setWidgets($0) },
            wall("desktop.wallpaper", "Wallpaper, main display") { self.backend.displays().first?.id },
        ] + backend.displays().map { d in wall("desktop.wallpaper." + d.id, "Wallpaper, \(d.name)") { self.backend.displays().first { $0.id == d.id }?.id } }
    }
    func makeView() -> AnyView { AnyView(DesktopPage(module: self)) }
}
