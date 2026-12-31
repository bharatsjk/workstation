import AppKit
import SwiftUI

public enum ThemeName: String, CaseIterable, Codable, Sendable, Identifiable {
    case system, noir, oled, heritage, bordeaux, ivory
    public var id: String { rawValue }
    public var title: String { switch self { case .system: "System"; case .noir: "Noir"; case .oled: "Noir, true black"; case .heritage: "Heritage"; case .bordeaux: "Bordeaux"; case .ivory: "Ivory" } }
}

public struct Palette: Codable, Equatable, Sendable {
    public var base, raised, lifted, ink, inkSoft, accent, onAccent, danger: UInt32
    public var isLight: Bool
    static let noir = Palette(base: 0x101010, raised: 0x191919, lifted: 0x242322, ink: 0xF2EDE3, inkSoft: 0xB4AEA3, accent: 0xC6AD82, onAccent: 0x17130C, danger: 0xE59A86, isLight: false)
    static let oled = Palette(base: 0x000000, raised: 0x101010, lifted: 0x1C1B1A, ink: 0xF2EDE3, inkSoft: 0xB4AEA3, accent: 0xC6AD82, onAccent: 0x17130C, danger: 0xE59A86, isLight: false)
    static let heritage = Palette(base: 0x153D32, raised: 0x1B483B, lifted: 0x235546, ink: 0xF4ECD8, inkSoft: 0xC3CDBB, accent: 0xD9BC7C, onAccent: 0x14261D, danger: 0xF2B4A2, isLight: false)
    static let bordeaux = Palette(base: 0x57232D, raised: 0x622A35, lifted: 0x6D323E, ink: 0xF2EDE3, inkSoft: 0xDCC8C3, accent: 0xE0BF8A, onAccent: 0x2B0F15, danger: 0xFFC1AE, isLight: false)
    static let ivory = Palette(base: 0xEFE7D6, raised: 0xF8F2E6, lifted: 0xFFFBF2, ink: 0x2E2118, inkSoft: 0x66564A, accent: 0x7A5A34, onAccent: 0xFFFBF2, danger: 0x97321E, isLight: true)
    /// WCAG contrast ratio.
    public static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        func lum(_ c: UInt32) -> Double {
            func ch(_ v: UInt32) -> Double { let s = Double(v & 255) / 255; return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4) }
            return 0.2126 * ch(c >> 16) + 0.7152 * ch(c >> 8) + 0.0722 * ch(c)
        }
        let (x, y) = (lum(a), lum(b)); return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
}
public extension Color { init(hex: UInt32) { self.init(.sRGB, red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255) } }

/// Resolved tokens. Views read `@Environment(\.theme)`.
public struct Theme: Equatable, Sendable {
    public var palette: Palette, monochrome = false, highContrast = false, glass = true
    public var base: Color { .init(hex: palette.base) }
    public var raised: Color { .init(hex: palette.raised) }
    public var lifted: Color { .init(hex: palette.lifted) }
    public var ink: Color { .init(hex: palette.ink) }
    public var inkSoft: Color { highContrast ? ink : .init(hex: palette.inkSoft) }
    public var accent: Color { monochrome ? ink : .init(hex: palette.accent) }
    public var onAccent: Color { monochrome ? base : .init(hex: palette.onAccent) }
    public var danger: Color { monochrome ? ink : .init(hex: palette.danger) }
    public var line: Color { ink.opacity(highContrast ? 0.6 : 0.13) }
    public var hover: Color { ink.opacity(0.06) }
}
public extension EnvironmentValues {
    private struct Key: EnvironmentKey { static let defaultValue = Theme(palette: .noir) }
    private struct StaticKey: EnvironmentKey { static let defaultValue = false }
    /// Set by the offscreen renderer, which cannot draw scroll views.
    var staticLayout: Bool { get { self[StaticKey.self] } set { self[StaticKey.self] = newValue } }
    var theme: Theme { get { self[Key.self] } set { self[Key.self] = newValue } }
}

public enum Space { public static let xs: CGFloat = 4, s: CGFloat = 8, m: CGFloat = 12, l: CGFloat = 20, xl: CGFloat = 32; public static let radius: CGFloat = 8 }

public enum Typeface {
    /// Registers the bundled Bodoni Moda for this process only.
    nonisolated(unsafe) public private(set) static var hasBodoni = false
    public static func register(resources: URL?) {
        guard let url = resources?.appending(path: "Fonts/BodoniModa.ttf"), FileManager.default.fileExists(atPath: url.path) else { return }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        hasBodoni = NSFont(name: "Bodoni Moda", size: 12) != nil || NSFontManager.shared.availableFontFamilies.contains("Bodoni Moda")
    }
    /// Page and mode names only.
    public static func display(_ size: CGFloat) -> Font { hasBodoni ? .custom("Bodoni Moda", size: size) : .system(size: size, design: .serif) }
}

@MainActor @Observable
public final class ThemeStore {
    @ObservationIgnored private let settings: SettingsStore
    public init(settings: SettingsStore) { self.settings = settings }
    public var name: ThemeName { get { settings.get("theme.name", .system) } set { settings.set("theme.name", newValue) } }
    public var accent: UInt32? { get { settings.get("theme.accent", nil) } set { settings.set("theme.accent", newValue) } }
    public var monochrome: Bool { get { settings.get("theme.mono", false) } set { settings.set("theme.mono", newValue) } }
    public var glass: Bool { get { settings.get("theme.glass", true) } set { settings.set("theme.glass", newValue) } }
    public var compact: Bool { get { settings.get("theme.compact", false) } set { settings.set("theme.compact", newValue) } }
    public var imported: Palette? { get { settings.get("theme.imported", nil) } set { settings.set("theme.imported", newValue) } }
    public func reset() { for k in ["name", "accent", "mono", "glass", "compact", "imported"] { settings.remove("theme." + k) } }
    public func resolve(systemIsDark: Bool, highContrast: Bool = false, reduceTransparency: Bool = false) -> Theme {
        var p: Palette = switch name { case .system: systemIsDark ? .noir : .ivory; case .noir: .noir; case .oled: .oled; case .heritage: .heritage; case .bordeaux: .bordeaux; case .ivory: .ivory }
        if let imported { p = imported }
        if let accent { p.accent = accent; p.onAccent = Palette.contrast(accent, 0x101010) >= Palette.contrast(accent, 0xFFFBF2) ? 0x101010 : 0xFFFBF2 }
        return Theme(palette: p, monochrome: monochrome, highContrast: highContrast, glass: glass && !reduceTransparency)
    }
    /// Accepts the JSON written by Export theme. Rejects unreadable combinations.
    public func importTheme(_ data: Data) throws {
        let p = try JSONDecoder().decode(Palette.self, from: data)
        guard Palette.contrast(p.ink, p.base) >= 4.5 else { throw Problem("Text in this theme is too faint to read (needs 4.5:1)") }
        imported = p
    }
    public func exportTheme(systemIsDark: Bool) throws -> Data {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; return try e.encode(resolve(systemIsDark: systemIsDark).palette)
    }
}
