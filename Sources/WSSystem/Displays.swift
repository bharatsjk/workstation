import AppKit
import ColorSync
import SwiftUI
import WSCore

// MARK: Values

public struct DisplayMode: Equatable, Hashable, Sendable {
    public var width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, hz: Double, ioID: Int32
    public var isHiDPI: Bool { pixelWidth > width }
    /// Stable text form, "1920x1080@100" with "@2x" for HiDPI.
    public var key: String { "\(width)x\(height)@\(Int(hz.rounded()))" + (isHiDPI ? "@2x" : "") }
    public var title: String { "\(width) × \(height), \(hz > 0 ? "\(Int(hz.rounded())) Hz" : "fixed rate")\(isHiDPI ? ", HiDPI" : "")" }
}
/// Software only. The backlight does not change.
public struct DisplayAdjustment: Codable, Equatable, Sendable {
    public var dim = 1.0
    public var warmth = 0.0
    public var contrast = 1.0
    /// Never dark enough to lose the controls.
    public static let floor = 0.2
    var clamped: DisplayAdjustment { .init(dim: min(1, max(Self.floor, dim)), warmth: min(1, max(0, warmth)), contrast: min(1.3, max(0.6, contrast))) }
    var isNeutral: Bool { clamped == .init() }
}
struct GammaTable: Equatable, Sendable {
    var red: [Float], green: [Float], blue: [Float]
    static let linear = { let r = (0..<256).map { Float($0) / 255 }; return GammaTable(red: r, green: r, blue: r) }()
    func adjusted(_ a: DisplayAdjustment) -> GammaTable {
        let a = a.clamped
        func map(_ c: [Float], _ gain: Double) -> [Float] { c.map { Float(min(1, max(0, (Double($0) - 0.5) * a.contrast + 0.5)) * a.dim * gain) } }
        return .init(red: map(red, 1), green: map(green, 1 - 0.22 * a.warmth), blue: map(blue, 1 - 0.55 * a.warmth))
    }
}
public struct DisplayInfo: Identifiable, Equatable, Sendable {
    public var id: UInt32, uuid: String, name: String, builtIn: Bool, main: Bool, frame: CGRect, millimeters: CGSize
    public var mode: DisplayMode?, modes: [DisplayMode], rotation: Double, profile: String?, mirrored = false
    public var aspect: Double { frame.height > 0 ? frame.width / frame.height : 0 }
    public var isUltrawide: Bool { aspect >= 2.1 }
    var pixelsPerInch: Double? { if let m = mode, millimeters.width > 1 { Double(m.pixelWidth) / (millimeters.width / 25.4) } else { nil } }
}
struct DisplayConfig: Equatable { var mode: DisplayMode?, origin: CGPoint? }

public struct SavedLayout: Codable, Identifiable, Equatable, Sendable {
    public struct Item: Codable, Equatable, Sendable { public var uuid: String, name: String, x: Double, y: Double, mode: String?, adjustment: DisplayAdjustment }
    public var id = UUID()
    public var name: String
    public var date = Date.now
    public var items: [Item]
    public var signature: String { items.map(\.uuid).sorted().joined(separator: "+") }
}
/// What restoring a layout would do with the displays connected now.
struct LayoutPlan: Equatable {
    var config: [UInt32: DisplayConfig] = [:]
    var changes: [Change] = []
    var missing: [String] = []
    var note: String?
    init(_ layout: SavedLayout, _ now: [DisplayInfo]) {
        let pairs = layout.items.compactMap { i in now.first { $0.uuid == i.uuid }.map { (i, $0) } }
        missing = layout.items.filter { i in !now.contains { $0.uuid == i.uuid } }.map(\.name)
        // Positions are relative to the main display. Without it, or with an unknown one present, moving the rest would overlap them.
        let arrange = pairs.contains { $0.0.x == 0 && $0.0.y == 0 } && pairs.count == now.count
        if !arrange, pairs.count > 0, layout.items.count > 1 || now.count > 1 { note = "Positions are left alone because the connected displays differ from the saved ones." }
        for (i, d) in pairs {
            var c = DisplayConfig()
            if let key = i.mode, key != d.mode?.key {
                if let m = d.modes.first(where: { $0.key == key }) { c.mode = m; changes.append(Change(d.name, from: d.mode?.title, to: m.title)) } else { note = "\(d.name) no longer offers \(key)." }
            }
            if arrange, d.frame.origin != CGPoint(x: i.x, y: i.y) { c.origin = .init(x: i.x, y: i.y); changes.append(Change("\(d.name) position", from: "\(Int(d.frame.minX)), \(Int(d.frame.minY))", to: "\(Int(i.x)), \(Int(i.y))")) }
            if c != DisplayConfig() { config[d.id] = c }
        }
    }
}
public enum WindowZone: String, CaseIterable, Sendable {
    case leftQuarter = "Left quarter", centerHalf = "Center half", rightQuarter = "Right quarter", leftThird = "Left third", centerThird = "Center third", rightThird = "Right third", leftTwoThirds = "Left two thirds", rightTwoThirds = "Right two thirds"
    func frame(in r: CGRect) -> CGRect {
        let (x, w): (Double, Double) = switch self {
        case .leftQuarter: (0, 0.25); case .centerHalf: (0.25, 0.5); case .rightQuarter: (0.75, 0.25); case .leftThird: (0, 1 / 3); case .centerThird: (1 / 3, 1 / 3)
        case .rightThird: (2 / 3, 1 / 3); case .leftTwoThirds: (0, 2 / 3); case .rightTwoThirds: (1 / 3, 2 / 3)
        }
        return CGRect(x: r.minX + r.width * x, y: r.minY, width: r.width * w, height: r.height).integral
    }
}

// MARK: Source

@MainActor protocol DisplaySource: AnyObject {
    func displays() -> [DisplayInfo]
    /// One transaction. `keep` false lasts only while the app runs, so a crash also reverts.
    func configure(_ c: [UInt32: DisplayConfig], keep: Bool) throws
    func baseline(_ id: UInt32) -> GammaTable?
    func setGamma(_ id: UInt32, _ t: GammaTable) throws
    func resetGamma()
    func profiles() -> [(value: String, label: String)]
    func currentProfile(_ uuid: String) -> String?
    func setProfile(_ uuid: String, _ value: String) throws
}

final class LiveDisplays: DisplaySource {
    private var baselines: [UInt32: GammaTable] = [:]
    private func uuidRef(_ id: UInt32) -> CFUUID? { CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() }
    private func modes(_ id: UInt32) -> [(DisplayMode, CGDisplayMode)] {
        ((CGDisplayCopyAllDisplayModes(id, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode]) ?? []).filter { $0.isUsableForDesktopGUI() }.map { (Self.value($0), $0) }
    }
    private static func value(_ m: CGDisplayMode) -> DisplayMode { .init(width: m.width, height: m.height, pixelWidth: m.pixelWidth, pixelHeight: m.pixelHeight, hz: m.refreshRate, ioID: m.ioDisplayModeID) }
    func displays() -> [DisplayInfo] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &n) == .success else { return [] }
        let screens = NSScreen.screens.reduce(into: [UInt32: NSScreen]()) { d, s in if let id = s.deviceDescription[.init("NSScreenNumber")] as? NSNumber { d[id.uint32Value] = s } }
        return ids.prefix(Int(n)).map { id in
            var seen = Set<String>()
            let all = modes(id).map(\.0).filter { seen.insert($0.key).inserted }.sorted { ($0.width, $0.height, $0.hz) > ($1.width, $1.height, $1.hz) }
            return DisplayInfo(id: id, uuid: uuidRef(id).map { CFUUIDCreateString(nil, $0) as String } ?? "\(id)", name: screens[id]?.localizedName ?? "Display \(id)", builtIn: CGDisplayIsBuiltin(id) != 0, main: CGDisplayIsMain(id) != 0,
                               frame: CGDisplayBounds(id), millimeters: CGDisplayScreenSize(id), mode: CGDisplayCopyDisplayMode(id).map(Self.value), modes: all, rotation: CGDisplayRotation(id),
                               profile: screens[id]?.colorSpace?.localizedName, mirrored: CGDisplayIsInMirrorSet(id) != 0)
        }
    }
    func configure(_ c: [UInt32: DisplayConfig], keep: Bool) throws {
        var ref: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&ref) == .success, let ref else { throw Problem("macOS did not start a display change") }
        for (id, d) in c {
            var e = CGError.success
            if let m = d.mode {
                guard let real = modes(id).first(where: { $0.0.key == m.key })?.1 else { CGCancelDisplayConfiguration(ref); throw Problem("That resolution is no longer offered") }
                e = CGConfigureDisplayWithDisplayMode(ref, id, real, nil)
            }
            if e == .success, let o = d.origin { e = CGConfigureDisplayOrigin(ref, id, Int32(o.x), Int32(o.y)) }
            if e != .success { CGCancelDisplayConfiguration(ref); throw Problem("The display refused the change") }
        }
        guard CGCompleteDisplayConfiguration(ref, keep ? .forSession : .forAppOnly) == .success else { throw Problem("macOS could not apply the display change") }
    }
    func baseline(_ id: UInt32) -> GammaTable? {
        if let b = baselines[id] { return b }
        let size = CGDisplayGammaTableCapacity(id); guard size > 0 else { return nil }
        var r = [CGGammaValue](repeating: 0, count: Int(size)), g = r, b = r, n: UInt32 = 0
        guard CGGetDisplayTransferByTable(id, size, &r, &g, &b, &n) == .success, n > 1 else { return nil }
        return .init(red: Array(r.prefix(Int(n))), green: Array(g.prefix(Int(n))), blue: Array(b.prefix(Int(n))))
    }
    func setGamma(_ id: UInt32, _ t: GammaTable) throws {
        if baselines[id] == nil { baselines[id] = baseline(id) }
        guard CGSetDisplayTransferByTable(id, UInt32(t.red.count), t.red, t.green, t.blue) == .success else { throw Problem("This display does not accept software dimming") }
    }
    func resetGamma() { guard !baselines.isEmpty else { return }; baselines = [:]; CGDisplayRestoreColorSyncSettings() }

    // Color profiles through ColorSync, the same store System Settings uses.
    func profiles() -> [(value: String, label: String)] {
        let dirs = ["/System/Library/ColorSync/Profiles", "/Library/ColorSync/Profiles", NSHomeDirectory() + "/Library/ColorSync/Profiles"]
        return [("factory", "Display default")] + dirs.flatMap { d in ((try? FileManager.default.contentsOfDirectory(atPath: d)) ?? []).filter { $0.hasSuffix(".icc") }.map { ("\(d)/\($0)", ($0 as NSString).deletingPathExtension) } }.sorted { $0.1 < $1.1 }
    }
    private func deviceID(_ uuid: String) -> CFUUID { CFUUIDCreateFromString(nil, uuid as CFString) }
    func currentProfile(_ uuid: String) -> String? {
        guard let info = ColorSyncDeviceCopyDeviceInfo(kColorSyncDisplayDeviceClass.takeUnretainedValue(), deviceID(uuid))?.takeRetainedValue() as? [String: Any] else { return nil }
        let custom = info[kColorSyncCustomProfiles.takeUnretainedValue() as String] as? [String: Any]
        return custom?.values.lazy.compactMap { ($0 as? URL)?.path }.first ?? "factory"
    }
    func setProfile(_ uuid: String, _ value: String) throws {
        let key = kColorSyncDeviceDefaultProfileID.takeUnretainedValue() as String
        let d: [String: Any] = [key: value == "factory" ? kCFNull as Any : URL(filePath: value) as CFURL]
        guard value == "factory" || FileManager.default.fileExists(atPath: value) else { throw Problem("That color profile is no longer installed") }
        guard ColorSyncDeviceSetCustomProfiles(kColorSyncDisplayDeviceClass.takeUnretainedValue(), deviceID(uuid), d as CFDictionary) else { throw Problem("macOS did not accept the color profile") }
    }
}

final class SimulatedDisplays: DisplaySource {
    static func mode(_ w: Int, _ h: Int, _ hz: Double, scale: Int = 1) -> DisplayMode { .init(width: w, height: h, pixelWidth: w * scale, pixelHeight: h * scale, hz: hz, ioID: Int32(w + Int(hz))) }
    var list: [DisplayInfo] = [
        .init(id: 1, uuid: "DEMO-A", name: "Desk display", builtIn: false, main: true, frame: .init(x: 0, y: 0, width: 1920, height: 1080), millimeters: .init(width: 530, height: 300), mode: mode(1920, 1080, 100), modes: [mode(1920, 1080, 100), mode(1920, 1080, 60), mode(1280, 720, 60, scale: 2)], rotation: 0, profile: "Desk display"),
        .init(id: 2, uuid: "DEMO-B", name: "Ultrawide display with a long name", builtIn: false, main: false, frame: .init(x: 1920, y: 0, width: 3440, height: 1440), millimeters: .init(width: 800, height: 335), mode: mode(3440, 1440, 60), modes: [mode(3440, 1440, 60), mode(2560, 1080, 60)], rotation: 0, profile: "sRGB")]
    var gamma: [UInt32: GammaTable] = [:], log: [(config: [UInt32: DisplayConfig], keep: Bool)] = [], profile = "factory", refuse = false
    func displays() -> [DisplayInfo] { list }
    func configure(_ c: [UInt32: DisplayConfig], keep: Bool) throws {
        if refuse { throw Problem("The display refused the change") }
        log.append((c, keep))
        for (id, d) in c { guard let i = list.firstIndex(where: { $0.id == id }) else { continue }; if let m = d.mode { list[i].mode = m; list[i].frame.size = .init(width: m.width, height: m.height) }; if let o = d.origin { list[i].frame.origin = o } }
    }
    func baseline(_ id: UInt32) -> GammaTable? { .linear }
    func setGamma(_ id: UInt32, _ t: GammaTable) { gamma[id] = t }
    func resetGamma() { gamma = [:] }
    func profiles() -> [(value: String, label: String)] { [("factory", "Display default"), ("srgb", "sRGB")] }
    func currentProfile(_ uuid: String) -> String? { profile }
    func setProfile(_ uuid: String, _ value: String) { profile = value }
}

// MARK: Module

@MainActor @Observable final class DisplaysModel {
    var displays: [DisplayInfo] = []
    var adjustments: [String: DisplayAdjustment] = [:]
    var pending: (title: String, ends: Date)?
}

@MainActor
public final class DisplaysModule: WorkstationModule {
    public static let info = ModuleInfo("displays", "Displays", group: .system, symbol: "display.2", summary: "Resolution, arrangement, dimming and saved layouts",
                                        background: "Listens for displays being connected or removed.")
    public let scope = ModuleScope()
    let suite: Suite, model = DisplaysModel(), source: DisplaySource
    var confirmSeconds = 15.0
    /// Modes that were in use or saved, so going back to one needs no countdown.
    private var trusted: Set<String> = []
    private var undo: [UInt32: DisplayConfig] = [:], applied: [UInt32: DisplayConfig] = [:], answer: CheckedContinuation<Bool, Never>?, countdown: Task<Void, Never>?, panel: NSPanel?, settling: Task<Void, Never>?
    var pattern: NSWindow?

    public convenience init(suite: Suite) { self.init(suite: suite, source: suite.isIsolated ? SimulatedDisplays() : LiveDisplays()) }
    init(suite: Suite, source: DisplaySource) { self.suite = suite; self.source = source }

    public var layouts: [SavedLayout] { get { suite.settings.get("displays.layouts", []) } set { suite.settings.set("displays.layouts", newValue) } }
    private func trust(_ d: DisplayInfo, _ m: DisplayMode) -> String { d.uuid + "|" + m.key }

    public func activate() {
        model.displays = source.displays(); trustCurrent()
        for l in layouts { for i in l.items { if let m = i.mode { trusted.insert(i.uuid + "|" + m) } } }
        scope.observe(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in
            guard let self else { return }
            // Several notifications arrive for one cable. Wait for them to settle.
            self.settling?.cancel(); self.settling = Task { try? await Task.sleep(for: .milliseconds(700)); if !Task.isCancelled { self.displaysChanged() } }
        }
    }
    public func deactivate() { settling?.cancel(); resolve(keep: false); model.adjustments = [:]; source.resetGamma(); pattern?.close(); pattern = nil }
    private func trustCurrent() { for d in model.displays { if let m = d.mode { trusted.insert(trust(d, m)) } } }

    func displaysChanged() {
        let old = model.displays, now = source.displays(); model.displays = now
        let added = now.filter { d in !old.contains { $0.uuid == d.uuid } }, gone = old.filter { d in !now.contains { $0.uuid == d.uuid } }
        // macOS reloads color settings when displays change.
        applyGamma()
        guard !added.isEmpty || !gone.isEmpty else { return }
        if model.pending == nil { trustCurrent() }
        let what = (added.map { "\($0.name) connected" } + gone.map { "\($0.name) disconnected" }).joined(separator: ", ")
        let match = layouts.last { $0.signature == now.map(\.uuid).sorted().joined(separator: "+") }
        guard let match, !LayoutPlan(match, now).changes.isEmpty else { suite.notices.post(.info, what); return }
        if suite.settings.get("displays.autoRestore", false) {
            do { try restoreTrusted(match); suite.notices.post(.success, what, detail: "Restored the layout “\(match.name)”") } catch { suite.notices.post(.error, what, detail: "“\(match.name)” could not be restored. \(error.localizedDescription)") }
        } else { suite.notices.post(.info, what, detail: "The layout “\(match.name)” fits these displays.", command: "displays.restoreLayout") }
    }

    // MARK: Modes with confirm or revert
    /// Applies for this app only, then keeps it if someone confirms in time.
    func change(_ c: [UInt32: DisplayConfig], title: String) async throws -> Bool {
        resolve(keep: false)
        guard !c.isEmpty else { return true }
        let before = model.displays.filter { c[$0.id] != nil }.reduce(into: [UInt32: DisplayConfig]()) { $0[$1.id] = .init(mode: $1.mode, origin: $1.frame.origin) }
        try source.configure(c, keep: false)
        undo = before; applied = c; model.displays = source.displays(); model.pending = (title, .now.addingTimeInterval(confirmSeconds))
        showPanel()
        countdown = Task { [weak self, confirmSeconds] in try? await Task.sleep(for: .seconds(confirmSeconds)); if !Task.isCancelled { self?.resolve(keep: false) } }
        return await withTaskCancellationHandler { await withCheckedContinuation { answer = $0 } } onCancel: { Task { @MainActor in self.resolve(keep: false) } }
    }
    func resolve(keep: Bool) {
        guard model.pending != nil else { return }
        countdown?.cancel(); countdown = nil; model.pending = nil; panel?.close(); panel = nil
        do { try source.configure(keep ? applied : undo, keep: true) } catch { suite.notices.post(.error, keep ? "The change could not be kept" : "The earlier display settings could not be restored", detail: error.localizedDescription, alert: true) }
        model.displays = source.displays(); if keep { trustCurrent() }
        applyGamma(); undo = [:]; applied = [:]
        answer?.resume(returning: keep); answer = nil
    }
    private func showPanel() {
        guard !suite.isIsolated else { return }
        let p = FloatingPanel.make(ConfirmModeView(module: self).environment(suite), level: .modalPanel); p.center(); p.orderFrontRegardless(); panel = p
    }
    func setMode(_ d: DisplayInfo, key: String) async throws {
        guard let m = d.modes.first(where: { $0.key == key }) else { throw Problem("\(d.name) does not offer \(key)") }
        if m == d.mode { return }
        if trusted.contains(trust(d, m)) { try source.configure([d.id: .init(mode: m)], keep: true); model.displays = source.displays(); applyGamma(); return }
        guard try await change([d.id: .init(mode: m)], title: m.title) else { throw Problem("Not confirmed, so \(d.name) went back to its earlier mode") }
    }
    private func restoreTrusted(_ l: SavedLayout) throws {
        let plan = LayoutPlan(l, model.displays)
        if !plan.config.isEmpty { try source.configure(plan.config, keep: true) }
        model.displays = source.displays()
        for i in l.items where model.displays.contains(where: { $0.uuid == i.uuid }) { model.adjustments[i.uuid] = i.adjustment }
        applyGamma()
    }

    // MARK: Software adjustments
    func adjustment(_ uuid: String) -> DisplayAdjustment { model.adjustments[uuid] ?? .init() }
    func adjust(_ uuids: [String], _ edit: (inout DisplayAdjustment) -> Void) {
        let linked = suite.settings.get("displays.sync", false) ? model.displays.map(\.uuid) : uuids
        for u in linked { var a = adjustment(u); edit(&a); model.adjustments[u] = a.clamped }
        applyGamma()
    }
    private func applyGamma() {
        guard model.displays.contains(where: { !adjustment($0.uuid).isNeutral }) else { source.resetGamma(); return }
        for d in model.displays { if let b = source.baseline(d.id) { do { try source.setGamma(d.id, b.adjusted(adjustment(d.uuid))) } catch { suite.notices.post(.error, "\(d.name) could not be adjusted", detail: error.localizedDescription) } } }
    }
    private var secondary: [DisplayInfo] { model.displays.filter { !$0.main } }
    private var main: DisplayInfo? { model.displays.first { $0.main } }

    func diagnostics() -> String {
        model.displays.map { d in
            ["\(d.name)\(d.main ? ", main" : "")", "  Mode: \(d.mode?.title ?? "Unavailable")", d.mode.map { "  Pixels: \($0.pixelWidth) × \($0.pixelHeight)" },
             "  Offered modes: \(d.modes.count), up to \(Int(d.modes.map(\.hz).max() ?? 0)) Hz, \(d.modes.filter(\.isHiDPI).count) HiDPI", "  Position: \(Int(d.frame.minX)), \(Int(d.frame.minY))", "  Rotation: \(Int(d.rotation))°",
             d.pixelsPerInch.map { "  Density: \(Int($0)) pixels per inch" } ?? "  Density: unavailable, the display reports no size", "  Color profile: \(d.profile ?? "Unavailable")", d.mirrored ? "  Mirrored" : nil].compactMap { $0 }.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    // MARK: Commands
    private func layout(_ i: Inputs) throws -> SavedLayout {
        guard let l = i["name"]?.nonEmpty.map({ n in layouts.last { $0.name.caseInsensitiveCompare(n) == .orderedSame } }) ?? layouts.last else { throw Problem(layouts.isEmpty ? "No layout has been saved" : "There is no layout with that name") }
        return l
    }
    public var commands: [Command] {
        [Command("displays.saveLayout", "Save the display layout", subtitle: "Resolution, position and software adjustments", symbol: "square.and.arrow.down", module: "displays", keywords: ["monitor", "arrangement", "dock"], inputs: [CommandInput("name", "Name", placeholder: "Desk")], effect: .suiteOnly) { [self] i in
             model.displays = source.displays()
             guard !model.displays.isEmpty else { throw Problem("No display is connected") }
             let name = i["name"]!, l = SavedLayout(name: name, items: model.displays.map { .init(uuid: $0.uuid, name: $0.name, x: $0.frame.minX, y: $0.frame.minY, mode: $0.mode?.key, adjustment: adjustment($0.uuid)) })
             layouts = layouts.filter { $0.name != name } + [l]; trustCurrent()
             return CommandResult("Saved “\(name)” with \(l.items.count) \(l.items.count == 1 ? "display" : "displays")")
         },
         Command("displays.restoreLayout", "Restore a display layout", subtitle: "The newest one unless you name another", symbol: "rectangle.3.group", module: "displays", keywords: ["monitor", "arrangement", "dock"], inputs: [CommandInput("name", "Name", optional: true)], effect: .changesSetting, recovery: "The earlier layout returns if you do not confirm within 15 seconds.",
                 availability: { [self] in layouts.isEmpty ? .unavailable("No layout has been saved") : .available }, preview: { [self] i in
             let l = try layout(i), p = LayoutPlan(l, model.displays), notes = [p.missing.isEmpty ? nil : "Not connected: \(p.missing.joined(separator: ", ")).", p.note].compactMap { $0 }
             return CommandPreview(p.changes.isEmpty ? "“\(l.name)” already matches" : "Restore “\(l.name)”?", changes: p.changes, warning: notes.isEmpty ? nil : notes.joined(separator: " "), confirmLabel: "Restore")
         }) { [self] i in
             let l = try layout(i), p = LayoutPlan(l, model.displays)
             guard try await change(p.config, title: "Layout “\(l.name)”") else { throw Problem("Not confirmed, so the earlier layout is back") }
             for x in l.items where model.displays.contains(where: { $0.uuid == x.uuid }) { model.adjustments[x.uuid] = x.adjustment }
             applyGamma()
             return CommandResult(p.missing.isEmpty ? "Restored “\(l.name)”" : "Restored what is connected", detail: p.missing.isEmpty ? nil : "Missing: \(p.missing.joined(separator: ", "))")
         },
         Command("displays.setMode", "Change resolution", subtitle: "Returns to the current one unless you confirm", symbol: "aspectratio", module: "displays", keywords: ["refresh", "hidpi", "resolution"], inputs: [CommandInput("display", "Display"), CommandInput("mode", "Mode", placeholder: "1920x1080@60")], effect: .changesSetting, recovery: "Wait 15 seconds without confirming, or choose the earlier mode.") { [self] i in
             guard let d = model.displays.first(where: { $0.uuid == i["display"] || $0.name == i["display"] }) else { throw Problem("That display is not connected") }
             try await setMode(d, key: i["mode"]!); return CommandResult("\(d.name) is at \(i["mode"]!)")
         },
         Command("displays.confirm", "Keep the new display settings", symbol: "checkmark", module: "displays", effect: .changesSetting, recovery: "Choose the earlier mode.", availability: { [model] in model.pending == nil ? .unavailable("No display change is waiting") : .available }) { [self] _ in resolve(keep: true); return CommandResult("Display settings kept") },
         Command("displays.move", "Move a display", subtitle: "Set its position next to the main display", symbol: "arrow.left.and.right", module: "displays", keywords: ["arrange"], inputs: [CommandInput("display", "Display"), CommandInput("side", "Side of the main display", kind: .choice(["Left", "Right", "Above", "Below"]))], effect: .changesSetting, recovery: "The earlier position returns if you do not confirm.",
                 availability: { [model] in model.displays.count > 1 ? .available : .unavailable("Needs a second display") }) { [self] i in
             guard let m = main, let d = secondary.first(where: { $0.uuid == i["display"] || $0.name == i["display"] }) else { throw Problem("Choose a connected display other than the main one") }
             let o: CGPoint = switch i["side"] { case "Left": .init(x: -d.frame.width, y: 0); case "Above": .init(x: 0, y: -d.frame.height); case "Below": .init(x: 0, y: m.frame.height); default: .init(x: m.frame.width, y: 0) }
             guard try await change([d.id: .init(origin: o)], title: "\(d.name) position") else { throw Problem("Not confirmed, so the earlier position is back") }
             return CommandResult("\(d.name) moved")
         },
         Command("displays.reset", "Remove software dimming and warmth", symbol: "sun.max", module: "displays", keywords: ["gamma", "brightness", "night"], effect: .changesSetting, recovery: "Set the sliders again.") { [self] _ in model.adjustments = [:]; source.resetGamma(); return CommandResult("Displays show their normal colors") },
         Command("displays.diagnose", "Display report", subtitle: "Mode, density, color profile and position", symbol: "stethoscope", module: "displays", keywords: ["monitor", "info"]) { [self] _ in model.displays = source.displays(); return CommandResult("\(model.displays.count) \(model.displays.count == 1 ? "display" : "displays") connected", detail: model.displays.map(\.name).joined(separator: ", "), copyable: diagnostics()) },
         Command("displays.testPattern", "Show display test colors", subtitle: "Click for the next color, Escape to close", symbol: "checkerboard.rectangle", module: "displays", keywords: ["dead pixel", "uniformity"], effect: .opensInterface) { [self] _ in showPattern(); return CommandResult("Test colors shown") },
         Command("displays.placeWindow", "Place the front window in an ultrawide zone", symbol: "rectangle.split.3x1", module: "displays", keywords: ["snap", "third", "quarter"], inputs: [CommandInput("zone", "Zone", kind: .choice(WindowZone.allCases.map(\.rawValue)))], permissions: [.accessibility], effect: .changesSetting, recovery: "Drag the window back.",
                 availability: { [model] in model.displays.contains(where: \.isUltrawide) ? .available : .unavailable("Needs a display at least 2.1 times as wide as it is tall") }) { [self] i in
             guard let z = WindowZone(rawValue: i["zone"]!) else { throw Problem("Choose a zone") }
             if !suite.isIsolated { try placeFrontWindow(z) }
             return CommandResult("Window placed, \(z.rawValue.lowercased())")
         }]
    }
    private func placeFrontWindow(_ z: WindowZone) throws {
        guard let d = model.displays.first(where: \.isUltrawide), let app = NSWorkspace.shared.frontmostApplication, let primary = NSScreen.screens.first,
              let screen = NSScreen.screens.first(where: { ($0.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value == d.id }) else { throw Problem("No window to place") }
        let ax = AXUIElementCreateApplication(app.processIdentifier); AXUIElementSetMessagingTimeout(ax, 1); var w: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &w) == .success, let w else { throw Problem("\(app.localizedName ?? "The front app") has no window to place") }
        let v = screen.visibleFrame, f = z.frame(in: .init(x: v.minX, y: primary.frame.maxY - v.maxY, width: v.width, height: v.height))
        var origin = f.origin, size = f.size; let window = w as! AXUIElement
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &origin)!)
        guard AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!) == .success else { throw Problem("This window cannot be resized") }
    }
    private func showPattern() {
        guard !suite.isIsolated, let s = NSApp.keyWindow?.screen ?? NSScreen.main else { return }
        pattern?.close()
        let w = PatternWindow(contentRect: s.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.level = .screenSaver; w.isReleasedWhenClosed = false; w.contentView = NSHostingView(rootView: PatternView { [weak self] in self?.pattern?.close(); self?.pattern = nil })
        w.setFrame(s.frame, display: true); w.makeKeyAndOrderFront(nil); pattern = w
    }

    public var controls: [SettingControl] {
        let fractions: @MainActor () -> [(value: String, label: String)] = { [("1", "Full"), ("0.8", "80%"), ("0.6", "60%"), ("0.35", "35%")] }
        return [
            SettingControl("display.brightness.main", "Main display brightness", availability: { .unavailable("macOS has no public way to read or set display brightness. Use software dimming.") }, read: { nil }, write: { _ in throw Problem("Brightness is not available") }),
            SettingControl("display.dim.main", "Main display software dimming", choices: fractions, availability: { [self] in main == nil ? .unavailable("No display") : .available }, read: { [self] in main.map { "\(adjustment($0.uuid).dim)" } }, write: { [self] in try dim($0, main.map { [$0] } ?? []) }, matches: SettingControl.near(0.02)),
            SettingControl("display.dim.secondary", "Other displays software dimming", choices: fractions, availability: { [self] in secondary.isEmpty ? .unavailable("Only one display is connected") : .available },
                           read: { [self] in secondary.map { adjustment($0.uuid).dim }.min().map { "\($0)" } }, write: { [self] in try dim($0, secondary) }, matches: SettingControl.near(0.02)),
            SettingControl("display.warmth", "Display warmth", choices: { [("0", "Off"), ("0.3", "Slight"), ("0.6", "Warm"), ("1", "Very warm")] }, availability: { [self] in model.displays.isEmpty ? .unavailable("No display") : .available },
                           read: { [self] in model.displays.map { adjustment($0.uuid).warmth }.max().map { "\($0)" } }, write: { [self] v in guard let w = Double(v) else { throw Problem("Warmth is a number from 0 to 1") }; adjust(model.displays.map(\.uuid)) { $0.warmth = w } }, matches: SettingControl.near(0.02)),
            SettingControl("display.mode.main", "Main display resolution", choices: { [self] in main?.modes.map { ($0.key, $0.title) } ?? [] }, availability: { [self] in main?.mode == nil ? .unavailable("The main display does not report its mode") : .available },
                           read: { [self] in model.displays = source.displays(); return main?.mode?.key }, write: { [self] v in guard let d = main else { throw Problem("No display") }; try await setMode(d, key: v) }),
            SettingControl("display.profile.main", "Main display color profile", choices: { [source] in source.profiles() }, availability: { [self] in main == nil ? .unavailable("No display") : .available },
                           read: { [self] in main.flatMap { source.currentProfile($0.uuid) } }, write: { [self] v in guard let d = main else { throw Problem("No display") }; try source.setProfile(d.uuid, v) }),
        ]
    }
    private func dim(_ v: String, _ list: [DisplayInfo]) throws {
        guard let x = Double(v), !list.isEmpty else { throw Problem("Dimming is a number from \(DisplayAdjustment.floor) to 1") }
        adjust(list.map(\.uuid)) { $0.dim = x }
    }
    public var deviceLines: [DeviceLine] { model.displays.map { d in
        DeviceLine(d.uuid, d.name, detail: [d.mode.map { "\(Int($0.width)) × \(Int($0.height))" }, d.mode.flatMap { $0.hz > 0 ? "\(Int($0.hz.rounded())) Hz" : nil }, d.main ? "main display" : nil].compactMap { $0 }.joined(separator: ", "),
                   control: "Resolution, arrangement and software dimming", symbol: d.builtIn ? "laptopcomputer" : "display")
    } }
    public func makeView() -> AnyView { AnyView(DisplaysPage(module: self)) }
}
private final class PatternWindow: NSWindow { override var canBecomeKey: Bool { true } }
