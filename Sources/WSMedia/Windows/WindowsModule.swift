import AppKit
import SwiftUI
import WSCore

@MainActor @Observable
final class WindowsModule: WorkstationModule {
    static let info = ModuleInfo("windows", "Windows", group: .workspace, symbol: "rectangle.split.2x1", summary: "Place windows by keyboard and save layouts for each desk",
                                 background: "Nothing, unless you turn on edge snapping, app rules or automatic layouts")
    @ObservationIgnored let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    @ObservationIgnored var backend: WindowBackend
    @ObservationIgnored private var before: [Int: CGRect] = [:]
    @ObservationIgnored private var snapper: EdgeSnapper?
    @ObservationIgnored private var snapHold: UUID?
    @ObservationIgnored private var ruleHold: UUID?
    @ObservationIgnored private var screenHold: UUID?
    @ObservationIgnored private var settle: UUID?
    @ObservationIgnored let pins = PinBoard()
    @ObservationIgnored private lazy var switcher = Switcher(module: self)

    init(suite: Suite) { self.suite = suite; backend = suite.isIsolated ? SimulatedWindows() : AXWindows() }

    // MARK: Preferences
    var layouts: [SavedLayout] { get { suite.settings.get("private.windows.layouts", []) } set { suite.settings.set("private.windows.layouts", newValue) } }
    var rules: [WindowRule] { get { suite.settings.get("windows.rules", []) } set { suite.settings.set("windows.rules", newValue) } }
    var groups: [WindowGroup] { get { suite.settings.get("windows.groups", []) } set { suite.settings.set("windows.groups", newValue) } }
    var gap: Double { get { suite.settings.get("windows.gap", 0) } set { suite.settings.set("windows.gap", newValue) } }
    var snapping: Bool { get { suite.settings.get("windows.snap", false) } set { suite.settings.set("windows.snap", newValue); applyObservers() } }
    var usesRules: Bool { get { suite.settings.get("windows.rulesOn", false) } set { suite.settings.set("windows.rulesOn", newValue); applyObservers() } }
    var autoRestore: Bool { get { suite.settings.get("windows.auto", false) } set { suite.settings.set("windows.auto", newValue); applyObservers() } }
    private(set) var currentLayout: UUID?

    func activate() { applyObservers() }
    func deactivate() { switcher.close(); pins.closeAll(); snapper = nil }

    /// Each observer exists only while its option is on.
    private func applyObservers() {
        scope.release(snapHold); snapHold = nil; snapper = nil
        if snapping, !suite.isIsolated { let s = EdgeSnapper(module: self); snapper = s; snapHold = scope.hold { s.stop() } }
        scope.release(ruleHold); ruleHold = nil
        if usesRules {
            ruleHold = scope.observe(NSWorkspace.didLaunchApplicationNotification, center: NSWorkspace.shared.notificationCenter) { [weak self] n in
                guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, let b = app.bundleIdentifier, self?.rules.contains(where: { $0.bundle == b }) == true else { return }
                self?.scope.task { for _ in 0..<10 { try? await Task.sleep(for: .milliseconds(500)); if Task.isCancelled || (try? self?.applyRules(bundle: b)) ?? 0 > 0 { return } } }
            }
        }
        scope.release(screenHold); screenHold = nil
        if autoRestore { screenHold = scope.observe(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in
            // Displays arrive one at a time. Wait until they settle.
            self?.scope.release(self?.settle); self?.settle = self?.scope.task { try? await Task.sleep(for: .seconds(2)); if !Task.isCancelled { self?.displaysChanged() } }
        } }
    }

    // MARK: Actions
    private func target() throws -> (WindowInfo, DisplayInfo) {
        guard let w = try backend.focused() else { throw WindowProblem.noWindow }
        guard let d = Tiling.display(for: w.frame, in: backend.displays()) else { throw WindowProblem.noDisplay }
        return (w, d)
    }
    private func move(_ w: WindowInfo, to f: CGRect) throws {
        // Keep the frame from before the first placement, so repeated tiling still restores the original.
        if before[w.id] == nil { if before.count > 200 { before = [:] }; before[w.id] = w.frame }
        try backend.setFrame(w.id, f)
    }
    @discardableResult func place(_ p: Placement) throws -> CommandResult {
        let (w, d) = try target(); try move(w, to: Tiling.frame(p.unit, in: d.visible, gap: gap))
        return .init("\(w.app): \(p.title.lowercased())")
    }
    func place(_ w: WindowInfo, _ p: Placement, on d: DisplayInfo) throws { try move(w, to: Tiling.frame(p.unit, in: d.visible, gap: gap)) }
    func placeCustom(_ i: Inputs) throws -> CommandResult {
        guard let x = Tiling.fraction(i["x"] ?? ""), let y = Tiling.fraction(i["y"] ?? ""), let w = Tiling.fraction(i["width"] ?? ""), let h = Tiling.fraction(i["height"] ?? ""), w >= 0.1, h >= 0.1, x + w <= 1.001, y + h <= 1.001
        else { throw Problem("Use percentages that stay on the screen, with a width and height of at least 10%") }
        let (win, d) = try target(); try move(win, to: Tiling.frame(.init(x: x, y: y, width: w, height: h), in: d.visible, gap: gap))
        return .init("\(win.app) placed at \(Format.percent(w)) by \(Format.percent(h))")
    }
    func center() throws -> CommandResult { let (w, d) = try target(); try move(w, to: Tiling.centered(w.frame.size, in: d.visible)); return .init("\(w.app) centered") }
    func nudge(_ dx: CGFloat, _ dy: CGFloat) throws -> CommandResult { let (w, d) = try target(); try move(w, to: Tiling.clamp(w.frame.offsetBy(dx: dx, dy: dy), to: d.visible)); return .init("\(w.app) moved") }
    func restoreFrame() throws -> CommandResult {
        guard let w = try backend.focused() else { throw WindowProblem.noWindow }
        guard let f = before.removeValue(forKey: w.id) else { throw Problem("Workstation has not moved this window") }
        try backend.setFrame(w.id, f); return .init("\(w.app) is back where it was")
    }
    func nextDisplay() throws -> CommandResult {
        let (w, d) = try target(), all = backend.displays()
        guard all.count > 1, let i = all.firstIndex(of: d) else { throw Problem("Only one display is connected") }
        let to = all[(i + 1) % all.count]; try move(w, to: Tiling.move(w.frame, from: d.visible, to: to.visible)); return .init("\(w.app) moved to \(to.name)")
    }
    func minimizeOthers() throws -> CommandResult {
        guard let keep = try backend.focused() else { throw WindowProblem.noWindow }
        var n = 0; for w in try backend.windows() where w.id != keep.id && !w.minimized { if (try? backend.setMinimized(w.id, true)) != nil { n += 1 } }
        return .init(n == 1 ? "1 window minimized" : "\(n) windows minimized")
    }
    /// The windows as they are now, without saving anything.
    func arrangement(_ name: String) throws -> SavedLayout {
        let displays = backend.displays()
        let windows = try backend.windows().filter { !$0.minimized }.enumerated().compactMap { i, w -> SavedWindow? in
            guard let d = Tiling.display(for: w.frame, in: displays) else { return nil }
            return .init(bundle: w.bundle, app: w.app, title: w.title, order: i, display: d.id, unit: Tiling.unit(of: w.frame, in: d.visible))
        }
        guard !windows.isEmpty else { throw Problem("There are no open windows to save") }
        return SavedLayout(name: name, displays: displays, windows: windows)
    }
    @discardableResult func saveLayout(_ name: String) throws -> SavedLayout {
        var l = try arrangement(name)
        if let old = layouts.firstIndex(where: { $0.name == name }) { l.id = layouts[old].id; l.restoresAutomatically = layouts[old].restoresAutomatically; layouts[old] = l } else { layouts.append(l) }
        currentLayout = l.id; return l
    }
    func layout(named name: String?) throws -> SavedLayout {
        guard let name, !name.isEmpty else {
            let here = Set(backend.displays().map(\.id))
            guard let l = layouts.last(where: { $0.fingerprint == here }) ?? layouts.last else { throw Problem("No layout has been saved yet") }
            return l
        }
        guard let l = layouts.first(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else { throw Problem("No layout is named “\(name)”") }
        return l
    }
    func plan(_ l: SavedLayout) throws -> RestorePlan { .make(l, windows: try backend.windows(), displays: backend.displays()) }
    /// `exclusive` also minimizes windows that are not part of the layout, which is how workspaces switch.
    @discardableResult func restore(_ l: SavedLayout, exclusive: Bool = false) throws -> CommandResult {
        let p = try plan(l); var failed = 0
        for s in p.steps.reversed() {
            do { if s.window.minimized { try backend.setMinimized(s.window.id, false) }; try move(s.window, to: s.target) } catch WindowProblem.denied { throw WindowProblem.denied } catch { failed += 1 }
        }
        if exclusive { let keep = Set(p.steps.map(\.window.id)); for w in try backend.windows() where !keep.contains(w.id) && !w.minimized { try? backend.setMinimized(w.id, true) } }
        currentLayout = l.id
        return .init("\(l.name): \(p.steps.count - failed) of \(l.windows.count) windows placed", detail: [p.note, failed > 0 ? "\(failed) would not move." : nil].compactMap { $0 }.joined(separator: " "))
    }
    /// Restores only a layout saved with exactly these displays and marked for it.
    func displaysChanged() {
        let here = Set(backend.displays().map(\.id))
        guard autoRestore, let l = layouts.last(where: { $0.restoresAutomatically && $0.fingerprint == here }) else { return }
        do { let r = try restore(l); suite.notices.post(.info, r.message, detail: r.detail) } catch { suite.notices.post(.error, error.localizedDescription) }
    }
    @discardableResult func applyRules(bundle: String? = nil) throws -> Int {
        let displays = backend.displays(); var n = 0
        for w in try backend.windows() where bundle == nil || w.bundle == bundle {
            guard let r = rules.first(where: { $0.bundle == w.bundle }), let d = displays.first(where: { $0.id == r.display }) ?? Tiling.display(for: w.frame, in: displays) else { continue }
            try place(w, r.placement, on: d); n += 1
        }
        return n
    }
    func showGroup(_ name: String) throws -> CommandResult {
        guard let g = groups.first(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else { throw Problem("No group is named “\(name)”") }
        let mine = try backend.windows().filter { g.bundles.contains($0.bundle) }
        guard !mine.isEmpty else { throw Problem("No app in \(g.name) has an open window") }
        for w in mine.reversed() { try backend.raise(w.id) }
        return .init("\(g.name): \(mine.count) windows brought forward")
    }

    // MARK: Registry
    var commands: [Command] {
        func c(_ id: String, _ title: String, _ sub: String, _ symbol: String, inputs: [CommandInput] = [], keywords: [String] = [], effect: SideEffect = .changesSetting, recovery: String? = "Use Restore window",
               availability: @escaping @MainActor () -> Availability = { .available }, preview: (@MainActor (Inputs) async throws -> CommandPreview)? = nil, _ run: @escaping @MainActor (Inputs) async throws -> CommandResult) -> Command {
            Command("windows." + id, title, subtitle: sub, symbol: symbol, module: "windows", keywords: ["window"] + keywords, inputs: inputs, permissions: [.accessibility], effect: effect, recovery: recovery, availability: availability, preview: preview, run: run)
        }
        let placements = Placement.allCases.map { p in c(p.rawValue, p == .maximize ? "Maximize window" : p.title, "Move the front window", "rectangle.split.2x1", keywords: ["tile", "snap", p.family?.rawValue ?? "full"]) { _ in try self.place(p) } }
        let nudges: [Command] = [("Left", -40.0, 0.0), ("Right", 40, 0), ("Up", 0, -40), ("Down", 0, 40)].map { n, x, y in c("nudge" + n, "Move window \(n.lowercased())", "40 points at a time", "arrow.\(n.lowercased())") { _ in try self.nudge(x, y) } }
        let hasLayout: @MainActor () -> Availability = { self.layouts.isEmpty ? .unavailable("Save a layout first") : .available }
        let pick = CommandInput("name", "Layout", placeholder: "Newest that fits these displays", optional: true)
        return placements + nudges + [
            c("restore", "Restore window", "Return the front window to where it was", "arrow.uturn.backward", recovery: "Place it again") { _ in try self.restoreFrame() },
            c("center", "Center window", "Keep its size", "dot.squareshape") { _ in try self.center() },
            c("custom", "Place window at custom size", "Percent of the screen", "slider.horizontal.below.rectangle", inputs: [.init("x", "Left edge", kind: .number, placeholder: "10%"), .init("y", "Top edge", kind: .number, placeholder: "0%"), .init("width", "Width", kind: .number, placeholder: "60%"), .init("height", "Height", kind: .number, placeholder: "100%")]) { try self.placeCustom($0) },
            c("nextDisplay", "Move window to next display", "Keeps its relative size", "display.2", availability: { self.backend.displays().count > 1 ? .available : .unavailable("Only one display is connected") }) { _ in try self.nextDisplay() },
            c("minimizeOthers", "Minimize other windows", "Keep only the front window", "minus.rectangle", recovery: "Click the windows in the Dock") { _ in try self.minimizeOthers() },
            c("saveLayout", "Save window layout", "Remember every window and display", "square.and.arrow.down", inputs: [.init("name", "Name", placeholder: "Desk")], effect: .writesFiles, recovery: "Delete the layout on the Windows page") { let l = try self.saveLayout($0["name"]!); return .init("Saved \(l.name) with \(l.windows.count) windows on \(l.displays.count) displays") },
            c("restoreLayout", "Restore window layout", "Put saved windows back", "rectangle.3.group", inputs: [pick], availability: hasLayout) { try self.restore(self.layout(named: $0["name"])) },
            c("switchWorkspace", "Switch workspace", "Restore a layout and minimize everything else", "square.stack", inputs: [.init("name", "Layout")], availability: hasLayout, preview: {
                let l = try self.layout(named: $0["name"]), p = try self.plan(l), keep = Set(p.steps.map(\.window.id)), others = try self.backend.windows().filter { !keep.contains($0.id) && !$0.minimized }
                return .init("Switch to \(l.name)?", changes: [.init("Windows placed", to: "\(p.steps.count)")] + (others.isEmpty ? [] : [.init("Windows minimized", to: Set(others.map(\.app)).sorted().joined(separator: ", "))]), warning: p.note, confirmLabel: "Switch")
            }) { try self.restore(self.layout(named: $0["name"]), exclusive: true) },
            c("applyRules", "Apply window rules", "Place open windows by their app rule", "list.bullet.rectangle", availability: { self.rules.isEmpty ? .unavailable("Add a rule on the Windows page first") : .available }) { _ in let n = try self.applyRules(); return .init("\(n) windows placed") },
            c("showGroup", "Show window group", "Bring a group of apps forward", "square.on.square", inputs: [.init("name", "Group")], effect: .opensInterface, recovery: nil, availability: { self.groups.isEmpty ? .unavailable("Create a group on the Windows page first") : .available }) { try self.showGroup($0["name"]!) },
            c("switcher", "Window switcher", "Every window, searchable. Give it a shortcut", "rectangle.on.rectangle", keywords: ["alt tab", "switch"], effect: .opensInterface, recovery: nil, availability: { self.live }) { _ in try self.switcher.open(); return .init("Switcher open") },
            Command("windows.pinWindow", "Pin a live view of a window", subtitle: "A floating picture that stays on top", symbol: "pin", module: "windows", keywords: ["always on top", "picture in picture", "thumbnail"], permissions: [.accessibility, .screenRecording], effect: .opensInterface, availability: { self.live }) { _ in
                guard let w = try self.backend.focused() else { throw WindowProblem.noWindow }
                try await self.pins.pinLive(pid: w.pid, title: w.title, frame: w.frame); return .init("Pinned a live view of \(w.app)")
            },
        ]
    }
    private var live: Availability { suite.isIsolated ? .unavailable("Not available with demo data") : .available }

    var controls: [SettingControl] {
        [SettingControl("windows.layout", "Window layout", choices: { self.layouts.map { ($0.id.uuidString, $0.name) } },
                        availability: { self.layouts.isEmpty ? .unavailable("No layout has been saved") : self.suite.permissions.isGranted(.accessibility) ? .available : .unavailable("Needs Accessibility") },
                        read: {
                            // A mode must be able to put windows back, so an arrangement without a saved layout travels inside the value itself.
                            if let id = self.currentLayout, let l = self.layouts.first(where: { $0.id == id }), try self.plan(l).steps.allSatisfy({ Self.near($0.window.frame, $0.target) }) { return id.uuidString }
                            return try Self.pack(self.arrangement("Before mode"))
                        }, write: { v in
                            guard let l = Self.unpack(v) ?? self.layouts.first(where: { $0.id.uuidString == v }) else { throw Problem("That layout no longer exists") }
                            try self.restore(l)
                        }, matches: { a, b in
                            if a == b { return true }
                            guard let x = Self.unpack(a), let y = Self.unpack(b), x.windows.count == y.windows.count else { return false }
                            let key: (SavedWindow) -> String = { "\($0.bundle)|\($0.title)|\($0.display)" }
                            return zip(x.windows.sorted { key($0) < key($1) }, y.windows.sorted { key($0) < key($1) }).allSatisfy {
                                key($0) == key($1) && abs($0.unit.minX - $1.unit.minX) < 0.01 && abs($0.unit.minY - $1.unit.minY) < 0.01 && abs($0.unit.width - $1.unit.width) < 0.02 && abs($0.unit.height - $1.unit.height) < 0.02 }
                        })]
    }
    nonisolated static func pack(_ l: SavedLayout) throws -> String { SettingControl.snapshotPrefix + (try JSONEncoder().encode(l)).base64EncodedString() }
    nonisolated static func unpack(_ v: String) -> SavedLayout? {
        guard v.hasPrefix(SettingControl.snapshotPrefix) else { return nil }
        return Data(base64Encoded: String(v.dropFirst(SettingControl.snapshotPrefix.count))).flatMap { try? JSONDecoder().decode(SavedLayout.self, from: $0) }
    }
    static func near(_ a: CGRect, _ b: CGRect) -> Bool { abs(a.minX - b.minX) < 12 && abs(a.minY - b.minY) < 12 && abs(a.width - b.width) < 24 && abs(a.height - b.height) < 24 }

    func search(_ query: String) async -> [SearchHit] {
        layouts.compactMap { l in
            let s = Fuzzy.score(query, l.name); guard s > 0 else { return nil }
            return SearchHit(id: "layout.\(l.id)", title: l.name, subtitle: "Restore \(l.windows.count) windows", symbol: "rectangle.3.group", group: "Window layouts", score: s, command: "windows.restoreLayout", inputs: ["name": l.name])
        }
    }
    func makeView() -> AnyView { AnyView(WindowsPage(module: self)) }
}
