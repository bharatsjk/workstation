import WSCore

/// Modules this target contributes, in sidebar order.
@MainActor public let WSSystemModules: [WorkstationModule.Type] = [
    MonitorModule.self, PerformanceModule.self, DisplaysModule.self, PeripheralsModule.self, PowerModule.self,
]
