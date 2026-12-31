import AppKit
import GameController
import WSCore

public struct Game: Identifiable, Equatable, Sendable {
    public enum Source: String, Sendable { case steam = "Steam", app = "App", crossover = "CrossOver", emulator = "Emulator" }
    public let id: String, name: String, source: Source, path: String, appID: String?, size: Int64?, drive: String?, isPresent: Bool
}
public struct GameProfile: Codable, Equatable, Sendable {
    public var mode: String?, settings: [String: String] = [:], arguments = "", showsHUD = false, quitApps: [String] = [], saves: String?, light: String?
    public init(mode: String? = nil, settings: [String: String] = [:], arguments: String = "", showsHUD: Bool = false, quitApps: [String] = [], saves: String? = nil, light: String? = nil) {
        self.mode = mode; self.settings = settings; self.arguments = arguments; self.showsHUD = showsHUD; self.quitApps = quitApps; self.saves = saves; self.light = light
    }
}
public struct PlaySession: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID().uuidString; public let game: String, name: String, start: Date; public var end: Date?, heat: String?
    public var seconds: Double { (end ?? .now).timeIntervalSince(start) }
}

public enum GameLibrary {
    /// Reads Steam's own manifests. Runtimes and tools are left out.
    public static func steam(_ libraries: [SteamLibraryCheck.Library], volumes: [Volume]) -> [Game] {
        libraries.filter(\.isPresent).flatMap { lib in
            SteamLibraryCheck.manifests(in: lib.path).compactMap { id -> Game? in
                guard let t = try? String(contentsOfFile: "\(lib.path)/steamapps/appmanifest_\(id).acf", encoding: .utf8), let a = try? VDF.parse(t)["AppState"], let name = a["name"]?.string, let dir = a["installdir"]?.string,
                      !dir.contains("/"), dir != "..", id != "228980", !name.hasPrefix("Steam Linux Runtime"), !name.hasPrefix("Proton ") else { return nil }
                let path = "\(lib.path)/steamapps/common/\(dir)"
                return Game(id: "steam:" + id, name: name, source: .steam, path: path, appID: id, size: a["SizeOnDisk"]?.string.flatMap { Int64($0) }, drive: SavedPlace.volume(of: lib.path, in: volumes)?.name, isPresent: FileManager.default.fileExists(atPath: path))
            }
        }.sorted { $0.name < $1.name }
    }
    public static let emulators: Set<String> = ["org.openemu.openemu", "com.libretro.dist.retroarch", "com.libretro.retroarch", "org.dolphin-emu.dolphin", "net.pcsx2.pcsx2", "net.rpcs3.rpcs3", "org.ppsspp.ppsspp", "org.ppsspp.ppssppsdl", "io.mgba.mgba", "info.cemu.cemu", "org.duckstation.duckstation"]
    static let crossOver = "com.codeweavers.CrossOver"
    public static func apps(_ installed: [InstalledApp], volumes: [Volume]) -> [Game] {
        installed.compactMap { a in
            let id = a.bundleID.lowercased()
            let source: Game.Source? = emulators.contains(id) ? .emulator : id.hasPrefix("com.codeweavers.crossoverhelper") ? .crossover : a.isGame ? .app : nil
            return source.map { Game(id: "app:" + a.url.path, name: a.name, source: $0, path: a.url.path, appID: nil, size: nil, drive: SavedPlace.volume(of: a.url.path, in: volumes)?.name, isPresent: true) }
        }
    }
    public static func bottles(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { FileManager.default.fileExists(atPath: folder.path + "/\($0)/cxbottle.conf") }.sorted()
    }
    /// steam://run/<id>, or steam://run/<id>//<arguments>/ when there are any. Steam asks before passing arguments on.
    public static func steamURL(_ appID: String, arguments: String) -> URL? {
        guard !appID.isEmpty, appID.allSatisfy(\.isNumber) else { return nil }
        let a = arguments.trimmingCharacters(in: .whitespaces)
        guard !a.isEmpty else { return URL(string: "steam://run/\(appID)") }
        return a.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._"))).flatMap { URL(string: "steam://run/\(appID)//\($0)/") }
    }
    /// Splits on spaces outside double quotes.
    public static func split(_ s: String) -> [String] {
        var out: [String] = [], cur = "", quoted = false, any = false
        for c in s { if c == "\"" { quoted.toggle(); any = true } else if c == " ", !quoted { if any || !cur.isEmpty { out.append(cur) }; cur = ""; any = false } else { cur.append(c) } }
        if any || !cur.isEmpty { out.append(cur) }
        return out
    }
}

public extension ProcessInfo.ThermalState {
    var word: String { switch self { case .nominal: "Normal"; case .fair: "Warm"; case .serious: "Hot, slowing down"; case .critical: "Very hot, slowed down"; @unknown default: "Unknown" } }
}

/// Opening things, kept behind closures so tests never start a game.
public struct GameOpener {
    public var openURL: @MainActor (URL) async throws -> Void
    public var openApp: @MainActor (URL, [String], [String: String]) async throws -> Void
    public var openFile: @MainActor (URL, URL) async throws -> Void
    @MainActor public static let system = GameOpener(
        openURL: { u in guard NSWorkspace.shared.open(u) else { throw Problem("Steam is not installed, or refused the request") } },
        openApp: { u, args, env in let c = NSWorkspace.OpenConfiguration(); c.arguments = args; c.environment = env; _ = try await NSWorkspace.shared.openApplication(at: u, configuration: c) },
        openFile: { f, app in _ = try await NSWorkspace.shared.open([f], withApplicationAt: app, configuration: .init()) })
    @MainActor public static let none = GameOpener(openURL: { _ in }, openApp: { _, _, _ in }, openFile: { _, _ in })
}

/// Reads controllers only while its view is on screen.
@MainActor @Observable
final class ControllerMonitor {
    struct Pad: Identifiable { let id: ObjectIdentifier, name: String, kind: String, battery: Double?, charging: Bool, hasLight: Bool, hasRumble: Bool }
    private(set) var pads: [Pad] = []
    private(set) var pressed: Set<String> = []
    private(set) var left = CGPoint.zero
    private(set) var right = CGPoint.zero
    private(set) var triggers = (0.0, 0.0)
    private let scope = ModuleScope()
    var isOn: Bool { scope.activeCount > 0 }
    func start() {
        guard !isOn else { return }
        for n in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] { scope.observe(n) { [weak self] _ in self?.refresh() } }
        refresh()
    }
    func stop() { scope.releaseAll(); GCController.controllers().forEach { $0.extendedGamepad?.valueChangedHandler = nil }; pads = []; pressed = [] }
    private func refresh() {
        pads = GCController.controllers().map { c in
            c.extendedGamepad?.valueChangedHandler = { [weak self] g, _ in MainActor.assumeIsolated { self?.read(g) } }
            return Pad(id: .init(c), name: c.vendorName ?? "Controller", kind: c.productCategory, battery: c.battery.map { Double($0.batteryLevel) }, charging: c.battery?.batteryState == .charging, hasLight: c.light != nil, hasRumble: c.haptics != nil)
        }
    }
    private func read(_ g: GCExtendedGamepad) {
        pressed = Set(g.allButtons.filter(\.isPressed).map { $0.localizedName ?? "Button" })
        left = .init(x: CGFloat(g.leftThumbstick.xAxis.value), y: CGFloat(g.leftThumbstick.yAxis.value)); right = .init(x: CGFloat(g.rightThumbstick.xAxis.value), y: CGFloat(g.rightThumbstick.yAxis.value))
        triggers = (Double(g.leftTrigger.value), Double(g.rightTrigger.value))
    }
    static func setLight(_ hex: String) {
        guard let v = UInt32(hex.replacingOccurrences(of: "#", with: ""), radix: 16) else { return }
        for c in GCController.controllers() { c.light?.color = GCColor(red: Float(v >> 16 & 255) / 255, green: Float(v >> 8 & 255) / 255, blue: Float(v & 255) / 255) }
    }
}
