import WSCore

/// Modules this target contributes, in sidebar order.
@MainActor public let WSFilesModules: [WorkstationModule.Type] = [ClipboardModule.self, StorageModule.self, AppsModule.self, ArchivesModule.self, GamingModule.self]
