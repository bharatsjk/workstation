import AppKit
import SwiftUI

/// Everything shared. Built once by the app, or in memory by tests.
@MainActor @Observable
public final class Suite {
    @ObservationIgnored public let db: Database
    @ObservationIgnored public let dataDirectory: URL
    /// True for tests and for WORKSTATION_DATA_DIR runs. Modules must not touch the real system when set.
    @ObservationIgnored public let isIsolated: Bool
    public let settings: SettingsStore, permissions: Permissions, log: ActivityLog, notices: Notices
    public let commands: CommandRegistry, controls: ControlRegistry, modes: ModeEngine, readings: Readings
    @ObservationIgnored public let history: HistoryStore
    @ObservationIgnored public let secrets: SecretStore
    @ObservationIgnored public let wake: WakeKeeper
    @ObservationIgnored public let hotKeys: HotKeys
    public private(set) var host: ModuleHost!
    public let themes: ThemeStore
    /// Set by the app. Opens a module page in the main window.
    @ObservationIgnored public var openModule: (String) -> Void = { _ in }

    public init(directory: URL?, isolated: Bool, permissions backend: PermissionBackend? = nil, secrets: SecretStore? = nil, wake: WakeKeeper? = nil, hotKeys: HotKeys? = nil) throws {
        dataDirectory = directory ?? FileManager.default.temporaryDirectory.appending(path: "workstation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        isIsolated = isolated
        db = try Database(url: directory?.appending(path: "Workstation.sqlite"))
        settings = try SettingsStore(db: db); history = try HistoryStore(db: db); log = try ActivityLog(db: db)
        permissions = Permissions(backend: backend ?? (isolated ? FixedPermissions() : SystemPermissions()))
        notices = Notices(); readings = Readings(); controls = ControlRegistry()
        commands = CommandRegistry(settings: settings, permissions: permissions, log: log)
        modes = ModeEngine(settings: settings, controls: controls, commands: commands, journal: try Journal(db: db), log: log)
        self.secrets = secrets ?? (isolated ? MemorySecrets() : KeychainSecrets())
        self.wake = wake ?? WakeKeeper(backend: isolated ? SimulatedWake() : SystemWake())
        self.hotKeys = hotKeys ?? HotKeys(settings: settings, live: !isolated)
        themes = ThemeStore(settings: settings)
        host = ModuleHost(suite: self)
    }
    /// In memory, no permissions, nothing real.
    public static func testing(granted: Set<PermissionKind> = [], modules: [WorkstationModule.Type] = []) -> Suite {
        let s = try! Suite(directory: nil, isolated: true, permissions: FixedPermissions(granted))
        s.host.register(modules); s.host.startEnabled(); return s
    }
}
