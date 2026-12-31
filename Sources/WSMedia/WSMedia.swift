import WSCore

/// Modules this target contributes, in sidebar order.
@MainActor public let WSMediaModules: [WorkstationModule.Type] = [WindowsModule.self, AudioModule.self, MediaModule.self, CaptureModule.self, DesktopModule.self]
