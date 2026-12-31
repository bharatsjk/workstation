import AppKit
import ApplicationServices

struct WindowInfo: Equatable, Identifiable, Sendable {
    var id: Int, pid: pid_t, bundle: String, app: String, title: String, frame: CGRect, minimized: Bool
}

@MainActor protocol WindowBackend: AnyObject {
    func displays() -> [DisplayInfo]
    /// Standard windows, frontmost app first.
    func windows() throws -> [WindowInfo]
    func focused() throws -> WindowInfo?
    func setFrame(_ id: Int, _ frame: CGRect) throws
    func setMinimized(_ id: Int, _ on: Bool) throws
    func raise(_ id: Int) throws
}

enum Displays {
    static func uuid(_ id: CGDirectDisplayID) -> String {
        CGDisplayCreateUUIDFromDisplayID(id).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String } ?? "display-\(id)"
    }
    @MainActor static func id(of s: NSScreen) -> CGDirectDisplayID { s.deviceDescription[.init("NSScreenNumber")] as? CGDirectDisplayID ?? 0 }
    @MainActor static func current() -> [DisplayInfo] {
        let h = NSScreen.screens.first?.frame.height ?? 0
        return NSScreen.screens.map { .init(id: uuid(id(of: $0)), name: $0.localizedName, frame: Tiling.flip($0.frame, mainHeight: h), visible: Tiling.flip($0.visibleFrame, mainHeight: h)) }
    }
    @MainActor static func screen(_ uuid: String) -> NSScreen? { NSScreen.screens.first { self.uuid(id(of: $0)) == uuid } }
}

/// Accessibility. Works only after the user allows it in System Settings.
@MainActor final class AXWindows: WindowBackend {
    private var elements: [Int: AXUIElement] = [:]
    func displays() -> [DisplayInfo] { Displays.current() }

    func windows() throws -> [WindowInfo] {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && !$0.isHidden && $0.processIdentifier != getpid() }.sorted { a, b in a.processIdentifier == front && b.processIdentifier != front }
        elements = [:]
        return try apps.flatMap { try list($0) }
    }
    private func list(_ app: NSRunningApplication) throws -> [WindowInfo] {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.5)
        var raw: CFTypeRef?
        let e = AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &raw)
        if e == .apiDisabled { throw WindowProblem.denied }
        return ((raw as? [AXUIElement]) ?? []).compactMap { info($0, app) }
    }
    private func info(_ w: AXUIElement, _ app: NSRunningApplication) -> WindowInfo? {
        guard let sub: String = get(w, kAXSubroleAttribute), sub == kAXStandardWindowSubrole, let f = frame(w) else { return nil }
        let id = Int(CFHash(w)); elements[id] = w
        return .init(id: id, pid: app.processIdentifier, bundle: app.bundleIdentifier ?? app.localizedName ?? "", app: app.localizedName ?? "App", title: get(w, kAXTitleAttribute) ?? "", frame: f, minimized: get(w, kAXMinimizedAttribute) ?? false)
    }
    func focused() throws -> WindowInfo? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let ax = AXUIElementCreateApplication(app.processIdentifier); AXUIElementSetMessagingTimeout(ax, 0.5)
        var raw: CFTypeRef?
        let e = AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &raw)
        if e == .apiDisabled { throw WindowProblem.denied }
        guard e == .success, let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return info(raw as! AXUIElement, app)
    }
    func setFrame(_ id: Int, _ f: CGRect) throws {
        let w = try element(id)
        var p = f.origin, s = f.size
        let point = AXValueCreate(.cgPoint, &p)!, size = AXValueCreate(.cgSize, &s)!
        // Size, position, size: the first may be limited by the old screen.
        AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, size)
        try check(AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, point))
        AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, size)
    }
    func setMinimized(_ id: Int, _ on: Bool) throws { try check(AXUIElementSetAttributeValue(element(id), kAXMinimizedAttribute as CFString, on as CFBoolean)) }
    func raise(_ id: Int) throws {
        let w = try element(id); var pid: pid_t = 0
        AXUIElementGetPid(w, &pid)
        AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        try check(AXUIElementPerformAction(w, kAXRaiseAction as CFString))
        NSRunningApplication(processIdentifier: pid)?.activate()
    }
    private func element(_ id: Int) throws -> AXUIElement { guard let e = elements[id] else { throw WindowProblem.gone }; return e }
    private func check(_ e: AXError) throws {
        switch e {
        case .success: return
        case .apiDisabled: throw WindowProblem.denied
        case .invalidUIElement, .cannotComplete: throw WindowProblem.gone
        default: throw WindowProblem.fixed
        }
    }
    private func get<T>(_ e: AXUIElement, _ a: String) -> T? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v as? T : nil }
    private func frame(_ w: AXUIElement) -> CGRect? {
        var p: CFTypeRef?, s: CFTypeRef?, o = CGPoint.zero, z = CGSize.zero
        guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &p) == .success, AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &s) == .success, let p, let s,
              AXValueGetValue(p as! AXValue, .cgPoint, &o), AXValueGetValue(s as! AXValue, .cgSize, &z) else { return nil }
        return CGRect(origin: o, size: z)
    }
}

enum WindowProblem: LocalizedError, Equatable {
    case denied, gone, fixed, noWindow, noDisplay
    var errorDescription: String? {
        switch self {
        case .denied: "Accessibility is not allowed, so windows cannot be moved. Allow it in System Settings, Privacy & Security, Accessibility."
        case .gone: "That window closed or its app is not responding"
        case .fixed: "This window does not allow resizing or moving"
        case .noWindow: "There is no window in front to move"
        case .noDisplay: "No display is available"
        }
    }
}

/// Two pretend displays and a few pretend windows for tests and demo data.
@MainActor final class SimulatedWindows: WindowBackend {
    var screens: [DisplayInfo], list: [WindowInfo], denied = false
    init() {
        let a = DisplayInfo(id: "UUID-A", name: "Built-in Display", frame: .init(x: 0, y: 0, width: 1440, height: 900), visible: .init(x: 0, y: 25, width: 1440, height: 805))
        let b = DisplayInfo(id: "UUID-B", name: "Studio Monitor", frame: .init(x: 1440, y: 0, width: 2560, height: 1440), visible: .init(x: 1440, y: 25, width: 2560, height: 1415))
        screens = [a, b]
        list = [.init(id: 1, pid: 11, bundle: "demo.editor", app: "Editor", title: "Notes.swift", frame: .init(x: 100, y: 100, width: 900, height: 600), minimized: false),
                .init(id: 2, pid: 12, bundle: "demo.browser", app: "Browser", title: "Reference", frame: .init(x: 1500, y: 100, width: 1200, height: 900), minimized: false),
                .init(id: 3, pid: 13, bundle: "demo.terminal", app: "Terminal", title: "zsh", frame: .init(x: 2800, y: 200, width: 700, height: 500), minimized: false)]
    }
    private func gate() throws { if denied { throw WindowProblem.denied } }
    private func index(_ id: Int) throws -> Int { try gate(); guard let i = list.firstIndex(where: { $0.id == id }) else { throw WindowProblem.gone }; return i }
    func displays() -> [DisplayInfo] { screens }
    func windows() throws -> [WindowInfo] { try gate(); return list }
    func focused() throws -> WindowInfo? { try gate(); return list.first { !$0.minimized } }
    func setFrame(_ id: Int, _ f: CGRect) throws { list[try index(id)].frame = f }
    func setMinimized(_ id: Int, _ on: Bool) throws { list[try index(id)].minimized = on }
    func raise(_ id: Int) throws { let i = try index(id); var w = list.remove(at: i); w.minimized = false; list.insert(w, at: 0) }
}
