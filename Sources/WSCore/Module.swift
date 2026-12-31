import Foundation
import SwiftUI

public enum ModuleGroup: String, CaseIterable, Codable, Sendable {
    case home = "Home", system = "System", workspace = "Workspace", files = "Files", media = "Media", developer = "Developer", play = "Play"
}

public struct ModuleInfo: Identifiable, Sendable {
    public let id: String, name: String, group: ModuleGroup, symbol: String, summary: String, defaultOn: Bool
    /// What it does in the background when on, in plain words. Shown next to the toggle.
    public let background: String
    public init(_ id: String, _ name: String, group: ModuleGroup, symbol: String, summary: String, defaultOn: Bool = true, background: String = "Nothing") {
        self.id = id; self.name = name; self.group = group; self.symbol = symbol; self.summary = summary; self.defaultOn = defaultOn; self.background = background
    }
}

/// Owns everything a module starts. Closing the scope releases all of it.
@MainActor
public final class ModuleScope {
    private var releases: [UUID: () -> Void] = [:]
    public init() {}
    public var activeCount: Int { releases.count }

    @discardableResult
    public func hold(_ release: @escaping () -> Void) -> UUID { let id = UUID(); releases[id] = release; return id }
    public func release(_ id: UUID?) { if let id, let r = releases.removeValue(forKey: id) { r() } }
    public func releaseAll() { let r = releases; releases = [:]; r.values.forEach { $0() } }

    /// Repeating work. Tolerance lets macOS coalesce wakeups.
    @discardableResult
    public func every(_ seconds: TimeInterval, tolerance: Double = 0.2, fireNow: Bool = false, _ body: @escaping @MainActor () -> Void) -> UUID {
        let timer = Timer(timeInterval: seconds, repeats: true) { _ in MainActor.assumeIsolated { body() } }
        timer.tolerance = seconds * tolerance
        RunLoop.main.add(timer, forMode: .common)
        if fireNow { body() }
        return hold { timer.invalidate() }
    }
    @discardableResult
    public func observe(_ name: Notification.Name, center: NotificationCenter = .default, _ body: @escaping @MainActor (Notification) -> Void) -> UUID {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { n in
            nonisolated(unsafe) let n = n
            MainActor.assumeIsolated { body(n) }
        }
        return hold { center.removeObserver(token) }
    }
    @discardableResult
    public func task(_ body: @escaping @MainActor () async -> Void) -> UUID {
        let id = UUID()
        let t = Task { @MainActor [weak self] in await body(); self?.releases[id] = nil }
        releases[id] = { t.cancel() }
        return id
    }
}

public struct SearchHit: Identifiable {
    public let id: String, title: String, subtitle: String, symbol: String, group: String
    public var icon: (() -> NSImage?)?
    /// Higher sorts first. 0...1 for ordinary matches.
    public var score: Double
    public var command: String?, inputs: Inputs
    public init(id: String, title: String, subtitle: String = "", symbol: String = "doc", group: String, score: Double = 0.5,
                icon: (() -> NSImage?)? = nil, command: String, inputs: Inputs = [:]) {
        self.id = id; self.title = title; self.subtitle = subtitle; self.symbol = symbol; self.group = group
        self.score = score; self.icon = icon; self.command = command; self.inputs = inputs
    }
}

/// One detected device. `control` says what was verified, so detection is never presented as control.
public struct DeviceLine: Identifiable, Equatable, Sendable {
    public let id: String, name: String, detail: String, control: String, symbol: String
    public init(_ id: String, _ name: String, detail: String, control: String, symbol: String) { self.id = id; self.name = name; self.detail = detail; self.control = control; self.symbol = symbol }
}

/// A tool group. Everything it does while on must be held by `scope`.
@MainActor
public protocol WorkstationModule: AnyObject {
    static var info: ModuleInfo { get }
    init(suite: Suite)
    var scope: ModuleScope { get }
    var commands: [Command] { get }
    /// Reversible system settings this module can read and write for modes.
    var controls: [SettingControl] { get }
    /// Start observers. Expensive sampling should wait for demand.
    func activate()
    /// Called before `scope.releaseAll()`. Cancel anything not in the scope.
    func deactivate()
    /// Hardware this module can see, for the Devices page.
    var deviceLines: [DeviceLine] { get }
    func search(_ query: String) async -> [SearchHit]
    func makeView() -> AnyView
}
public extension WorkstationModule {
    var info: ModuleInfo { Self.info }
    var controls: [SettingControl] { [] }
    func deactivate() {}
    var deviceLines: [DeviceLine] { [] }
    func search(_ query: String) async -> [SearchHit] { [] }
}

@MainActor @Observable
public final class ModuleHost {
    @ObservationIgnored private unowned let suite: Suite
    @ObservationIgnored private var types: [String: WorkstationModule.Type] = [:]
    public private(set) var infos: [ModuleInfo] = []
    public private(set) var active: [String: WorkstationModule] = [:]
    init(suite: Suite) { self.suite = suite }

    public func register(_ list: [WorkstationModule.Type]) {
        for t in list { types[t.info.id] = t; infos.append(t.info) }
    }
    public func isOn(_ id: String) -> Bool {
        guard let info = infos.first(where: { $0.id == id }) else { return false }
        return suite.settings.get("module." + id, info.defaultOn)
    }
    public func startEnabled() { for i in infos where isOn(i.id) { start(i.id) } }
    public func setOn(_ id: String, _ on: Bool) {
        suite.settings.set("module." + id, on)
        on ? start(id) : stop(id)
        suite.log.write(.module, "\(id) turned \(on ? "on" : "off")")
    }
    public func module<T: WorkstationModule>(_ type: T.Type) -> T? { active[T.info.id] as? T }
    private func start(_ id: String) {
        guard active[id] == nil, let type = types[id] else { return }
        let m = type.init(suite: suite)
        active[id] = m
        suite.commands.register(m.commands)
        suite.controls.register(m.controls, module: id)
        m.activate()
    }
    private func stop(_ id: String) {
        guard let m = active.removeValue(forKey: id) else { return }
        m.deactivate(); m.scope.releaseAll()
        suite.commands.unregister(module: id)
        suite.controls.unregister(module: id)
        suite.readings.removeAll(module: id)
    }
    public func stopAll() { for id in active.keys.sorted() { stop(id) } }
}

public struct Reading: Identifiable, Equatable, Sendable {
    public let id: String, module: String, label: String
    /// Nil means unavailable. Never substitute zero.
    public var value: String?, detail: String?, fraction: Double?, sampledAt: Date?, unavailableReason: String?
    public init(_ id: String, module: String, label: String, value: String?, detail: String? = nil, fraction: Double? = nil, sampledAt: Date? = .now, unavailableReason: String? = nil) {
        self.id = id; self.module = module; self.label = label; self.value = value; self.detail = detail
        self.fraction = fraction; self.sampledAt = sampledAt; self.unavailableReason = unavailableReason
    }
}

/// Live values and who is looking at them. No viewers means no sampling.
@MainActor @Observable
public final class Readings {
    public private(set) var values: [String: Reading] = [:]
    public private(set) var series: [String: [Double]] = [:]
    public private(set) var viewers: Set<String> = []
    @ObservationIgnored public var demandChanged: [String: () -> Void] = [:]
    public static let seriesLimit = 120
    public init() {}
    public func publish(_ r: Reading) { values[r.id] = r }
    public func push(_ id: String, _ v: Double) { series[id] = Array(((series[id] ?? []) + [v]).suffix(Self.seriesLimit)) }
    /// `always` is for the menu bar, overlay and desktop widgets, which stay visible while the main window is hidden.
    public func attach(_ viewer: String, always: Bool = false) { if always { lasting.insert(viewer) }; if viewers.insert(viewer).inserted { demandChanged.values.forEach { $0() } } }
    public func detach(_ viewer: String) { lasting.remove(viewer); if viewers.remove(viewer) != nil { demandChanged.values.forEach { $0() } } }
    @ObservationIgnored private var lasting: Set<String> = []
    /// Set while the main window is hidden.
    public private(set) var isPaused = false
    public func pause() { if !isPaused { isPaused = true; demandChanged.values.forEach { $0() } } }
    public func resume() { if isPaused { isPaused = false; demandChanged.values.forEach { $0() } } }
    public var isWatched: Bool { isPaused ? !lasting.isEmpty : !viewers.isEmpty }
    func removeAll(module: String) {
        let ids = values.values.filter { $0.module == module }.map(\.id)
        for id in ids { values[id] = nil; series[id] = nil }
        demandChanged[module] = nil
    }
}
