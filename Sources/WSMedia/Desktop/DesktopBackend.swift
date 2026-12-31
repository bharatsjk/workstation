import AppKit
import IOKit.ps
import WSCore

struct DockState: Equatable, Sendable { var autohide = false, size = 0.4, magnification = false, edge = "bottom", menuBarAutohide = false }

@MainActor protocol DesktopBackend: AnyObject {
    func displays() -> [DisplayInfo]
    func wallpaper(_ uuid: String) -> URL?
    func setWallpaper(_ u: URL, _ uuid: String) throws
    var isDark: Bool { get }
    func setDark(_ on: Bool) async throws
    var dock: DockState { get }
    /// Only the fields that differ are sent.
    func setDock(_ s: DockState) async throws
    func setFinderIcons(_ shown: Bool) async throws
    var onBattery: Bool { get }
}

@MainActor final class SystemDesktop: DesktopBackend {
    func displays() -> [DisplayInfo] { Displays.current() }
    func wallpaper(_ uuid: String) -> URL? { Displays.screen(uuid).flatMap { NSWorkspace.shared.desktopImageURL(for: $0) } }
    func setWallpaper(_ u: URL, _ uuid: String) throws {
        guard let s = Displays.screen(uuid) else { throw Problem("That display is not connected") }
        try NSWorkspace.shared.setDesktopImageURL(u, for: s, options: NSWorkspace.shared.desktopImageOptions(for: s) ?? [:])
    }
    var isDark: Bool { UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleInterfaceStyle"] as? String == "Dark" }
    /// Values travel as arguments. Nothing is spliced into a script.
    nonisolated static func script(_ container: String, _ property: String, _ value: String) -> String { "on run argv\ntell application \"System Events\" to tell \(container) preferences to set \(property) to \(value)\nend run" }
    nonisolated static let dark = script("appearance", "dark mode", "((item 1 of argv) is \"true\")"), hide = script("dock", "autohide", "((item 1 of argv) is \"true\")"), magnify = script("dock", "magnification", "((item 1 of argv) is \"true\")")
    nonisolated static let menuBar = script("dock", "autohide menu bar", "((item 1 of argv) is \"true\")"), size = script("dock", "dock size", "((item 1 of argv) as real)")
    nonisolated static let edges = ["left", "bottom", "right"].reduce(into: [String: String]()) { $0[$1] = script("dock", "screen edge", $1) }
    private func send(_ script: String, _ value: String = "") async throws {
        let r = try await Tool.run("/usr/bin/osascript", ["-e", script, value], timeout: 60)
        guard r.ok else { throw Problem(r.err.contains("-1743") ? "macOS did not allow Workstation to control System Events. Allow it in System Settings, Privacy & Security, Automation." : "System Events refused the change") }
    }
    func setDark(_ on: Bool) async throws { try await send(Self.dark, "\(on)") }
    var dock: DockState {
        func v(_ k: String) -> Any? { CFPreferencesAppSynchronize("com.apple.dock" as CFString); return CFPreferencesCopyAppValue(k as CFString, "com.apple.dock" as CFString) }
        // A missing key means the macOS default.
        return .init(autohide: v("autohide") as? Bool ?? false, size: ((v("tilesize") as? Double ?? 48) - 16) / 112, magnification: v("magnification") as? Bool ?? false, edge: v("orientation") as? String ?? "bottom",
                     menuBarAutohide: UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["_HIHideMenuBar"] as? Bool ?? false)
    }
    func setDock(_ s: DockState) async throws {
        let now = dock
        if s.autohide != now.autohide { try await send(Self.hide, "\(s.autohide)") }
        if abs(s.size - now.size) > 0.01 { try await send(Self.size, String(format: "%.3f", min(max(s.size, 0), 1))) }
        if s.magnification != now.magnification { try await send(Self.magnify, "\(s.magnification)") }
        if s.edge != now.edge, let e = Self.edges[s.edge] { try await send(e) }
        if s.menuBarAutohide != now.menuBarAutohide { try await send(Self.menuBar, "\(s.menuBarAutohide)") }
    }
    func setFinderIcons(_ shown: Bool) async throws {
        guard try await Tool.run("/usr/bin/defaults", ["write", "com.apple.finder", "CreateDesktop", "-bool", shown ? "true" : "false"]).ok else { throw Problem("The Finder setting could not be written") }
        _ = try await Tool.run("/usr/bin/killall", ["Finder"])
    }
    var onBattery: Bool {
        guard let i = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return false }
        return IOPSGetProvidingPowerSourceType(i)?.takeUnretainedValue() as String? == kIOPSBatteryPowerValue
    }
}

@MainActor final class SimulatedDesktop: DesktopBackend {
    var screens = SimulatedWindows().screens, walls = ["UUID-A": URL(filePath: "/demo/Parchment.png"), "UUID-B": URL(filePath: "/demo/Harbor.png")], battery = false, finderIcons = true
    var isDark = false, dock = DockState()
    func displays() -> [DisplayInfo] { screens }
    func wallpaper(_ uuid: String) -> URL? { walls[uuid] }
    func setWallpaper(_ u: URL, _ uuid: String) throws { guard screens.contains(where: { $0.id == uuid }) else { throw Problem("That display is not connected") }; walls[uuid] = u }
    func setDark(_ on: Bool) async throws { isDark = on }
    func setDock(_ s: DockState) async throws { dock = s }
    func setFinderIcons(_ shown: Bool) async throws { finderIcons = shown }
    var onBattery: Bool { battery }
}

// MARK: Schedules

struct AppearanceSchedule: Codable, Equatable, Sendable {
    /// Minutes after midnight.
    var light = 7 * 60, dark = 19 * 60
    func isDark(at m: Int) -> Bool { light == dark ? false : dark > light ? m >= dark || m < light : m >= dark && m < light }
    func next(after d: Date, calendar: Calendar = .current) -> Date? {
        [light, dark].compactMap { calendar.nextDate(after: d, matching: DateComponents(hour: $0 / 60, minute: $0 % 60, second: 0), matchingPolicy: .nextTime) }.min()
    }
    static func minutes(_ d: Date, calendar: Calendar = .current) -> Int { let c = calendar.dateComponents([.hour, .minute], from: d); return (c.hour ?? 0) * 60 + (c.minute ?? 0) }
}
struct WallpaperRotation: Codable, Equatable, Sendable {
    var files: [String] = [], minutes = 60
    private var step: Double { Double(max(minutes, 1) * 60) }
    /// Follows the clock, so sleeping through a change lands on the right picture.
    func file(at d: Date) -> String? { files.isEmpty ? nil : files[Int(d.timeIntervalSince1970 / step) % files.count] }
    func next(after d: Date) -> Date { Date(timeIntervalSince1970: (floor(d.timeIntervalSince1970 / step) + 1) * step) }
}

enum MonthGrid {
    /// Weeks of day numbers, nil outside the month, starting on the calendar's first weekday.
    static func weeks(of d: Date, calendar: Calendar = .current) -> [[Int?]] {
        guard let r = calendar.range(of: .day, in: .month, for: d), let first = calendar.date(from: calendar.dateComponents([.year, .month], from: d)) else { return [] }
        let lead = (calendar.component(.weekday, from: first) - calendar.firstWeekday + 7) % 7
        var cells = [Int?](repeating: nil, count: lead) + r.map { Optional($0) }; while cells.count % 7 != 0 { cells.append(nil) }
        return Swift.stride(from: 0, to: cells.count, by: 7).map { Array(cells[$0..<$0 + 7]) }
    }
}
