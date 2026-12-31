import Foundation

public enum SideEffect: String, Codable, Sendable {
    case none, clipboard, suiteOnly, opensInterface, changesSetting, writesFiles, network, irreversible
    public var label: String {
        switch self {
        case .none: "Reads only"; case .clipboard: "Uses the clipboard"; case .suiteOnly: "Changes Workstation only"; case .opensInterface: "Opens something"; case .changesSetting: "Changes a setting"
        case .writesFiles: "Writes files"; case .network: "Uses the network"; case .irreversible: "Cannot be undone"
        }
    }
}

public enum Availability: Equatable, Sendable {
    case available, unavailable(String)
    public var reason: String? { if case .unavailable(let r) = self { r } else { nil } }
    public var isAvailable: Bool { self == .available }
}

public struct CommandInput: Identifiable, Sendable {
    public enum Kind: Sendable { case text, multiline, number, file, folder, choice([String]) }
    public let id: String, label: String, kind: Kind, placeholder: String, optional: Bool
    public init(_ id: String, _ label: String, kind: Kind = .text, placeholder: String = "", optional: Bool = false) {
        self.id = id; self.label = label; self.kind = kind; self.placeholder = placeholder; self.optional = optional
    }
}

public struct Change: Identifiable, Equatable, Sendable {
    public var id: String { label }
    public let label: String, from: String?, to: String, reversible: Bool
    public init(_ label: String, from: String? = nil, to: String, reversible: Bool = true) {
        self.label = label; self.from = from; self.to = to; self.reversible = reversible
    }
}

public struct CommandPreview: Sendable {
    public var title: String, changes: [Change], warning: String?, confirmLabel: String
    public init(_ title: String, changes: [Change] = [], warning: String? = nil, confirmLabel: String = "Continue") {
        self.title = title; self.changes = changes; self.warning = warning; self.confirmLabel = confirmLabel
    }
}

public struct CommandResult: Sendable, Equatable {
    public var message: String, detail: String?, copyable: String?
    public init(_ message: String, detail: String? = nil, copyable: String? = nil) {
        self.message = message; self.detail = detail; self.copyable = copyable
    }
}

public struct Problem: LocalizedError, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Who asked for a command. Anyone but the user needs an explicit grant.
public enum Caller: Equatable, Sendable {
    case user, workflow(String), agent(String)
    public var key: String? { switch self { case .user: nil; case .workflow(let id): "workflow.\(id)"; case .agent(let id): "agent.\(id)" } }
}

public typealias Inputs = [String: String]

@MainActor
public struct Command: Identifiable {
    public let id: String, title: String, subtitle: String, symbol: String, module: String
    public var keywords: [String]
    public var inputs: [CommandInput]
    public var permissions: [PermissionKind]
    public var effect: SideEffect
    /// How to get back, in plain words. Required reading for anything that changes state.
    public var recovery: String?
    public var availability: @MainActor () -> Availability
    /// A command with a preview always shows it first. Irreversible commands must have one.
    public var preview: (@MainActor (Inputs) async throws -> CommandPreview)?
    /// Set when the person has just typed or picked exactly what will run. Workflows and agents still get the preview.
    public var previewsForUser = true
    public var run: @MainActor (Inputs) async throws -> CommandResult

    public init(_ id: String, _ title: String, subtitle: String = "", symbol: String = "command", module: String,
                keywords: [String] = [], inputs: [CommandInput] = [], permissions: [PermissionKind] = [],
                effect: SideEffect = .none, recovery: String? = nil,
                availability: @escaping @MainActor () -> Availability = { .available },
                preview: (@MainActor (Inputs) async throws -> CommandPreview)? = nil,
                run: @escaping @MainActor (Inputs) async throws -> CommandResult) {
        self.id = id; self.title = title; self.subtitle = subtitle; self.symbol = symbol; self.module = module
        self.keywords = keywords; self.inputs = inputs; self.permissions = permissions; self.effect = effect
        self.recovery = recovery; self.availability = availability; self.preview = preview; self.run = run
    }
}

public enum CommandOutcome: Sendable {
    case success(CommandResult), needsInput([CommandInput]), needsConfirmation(CommandPreview)
    case unavailable(String), denied(String), failed(String), cancelled
    public var message: String {
        switch self {
        case .success(let r): r.message
        case .needsInput(let i): "Needs " + i.map(\.label).joined(separator: ", ")
        case .needsConfirmation(let p): p.title
        case .unavailable(let m), .denied(let m), .failed(let m): m
        case .cancelled: "Cancelled"
        }
    }
    public var succeeded: Bool { if case .success = self { true } else { false } }
}

public struct CommandUse: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID(); public let command: String, title: String, date: Date, succeeded: Bool
}

/// The single registry behind the palette, menus, shortcuts, workflows and the local agent link.
@MainActor @Observable
public final class CommandRegistry {
    public private(set) var commands: [String: Command] = [:]
    /// Gives a reason to refuse a command, such as a locked page. Applies to every caller.
    @ObservationIgnored public var gate: @MainActor (Command) -> String? = { _ in nil }
    public private(set) var running: [String: Task<CommandResult, Error>] = [:]
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let permissions: Permissions
    @ObservationIgnored private let log: ActivityLog

    public init(settings: SettingsStore, permissions: Permissions, log: ActivityLog) {
        self.settings = settings; self.permissions = permissions; self.log = log
    }

    public func register(_ list: [Command]) {
        for c in list {
            assert(c.effect != .irreversible || c.preview != nil, "\(c.id) is irreversible and needs a preview")
            assert(commands[c.id] == nil, "duplicate command \(c.id)")
            commands[c.id] = c
        }
    }
    public func unregister(module: String) {
        for c in commands.values where c.module == module { running[c.id]?.cancel(); commands[c.id] = nil }
    }
    public var all: [Command] { commands.values.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending } }

    /// Same checks for every caller: exists, granted, available, inputs, permission, confirmation.
    @discardableResult
    public func run(_ id: String, inputs: Inputs = [:], confirmed: Bool = false, caller: Caller = .user) async -> CommandOutcome {
        guard let c = commands[id] else { return .unavailable("“\(id)” is not available. Its module may be turned off.") }
        if let key = caller.key, !grants(for: key).contains(id) {
            log.write(.security, "Blocked \(id) for \(key)")
            return .denied("\(c.title) has not been approved for this \(key.hasPrefix("agent") ? "agent" : "workflow").")
        }
        if let why = gate(c) { return .denied(why) }
        if case .unavailable(let why) = c.availability() { return .unavailable(why) }
        let missing = c.inputs.filter { !$0.optional && (inputs[$0.id] ?? "").isEmpty }
        if !missing.isEmpty { return .needsInput(c.inputs) }
        for p in c.permissions where !permissions.isGranted(p) {
            // Only a person can bring up a system permission prompt.
            guard caller == .user, await permissions.request(p) else {
                return .denied("\(c.title) needs \(p.title). \(p.howToGrant)")
            }
        }
        if let preview = c.preview, !confirmed, c.previewsForUser || caller != .user {
            do { return .needsConfirmation(try await preview(inputs)) }
            catch is CancellationError { return .cancelled }
            catch { return .failed(error.localizedDescription) }
        }
        running[id]?.cancel()
        let task = Task { try await c.run(inputs) }
        running[id] = task
        let result: CommandOutcome
        do { result = .success(try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }) }
        catch is CancellationError { result = .cancelled }
        catch { result = .failed(error.localizedDescription) }
        if running[id] == task { running[id] = nil }
        record(c, succeeded: result.succeeded)
        log.write(.command, "\(id) \(result.succeeded ? "finished" : "did not finish")")
        return result
    }
    public func cancel(_ id: String) { running[id]?.cancel() }
    public func cancelAll() { running.values.forEach { $0.cancel() } }

    // MARK: Grants
    public func grants(for key: String) -> Set<String> { Set(settings.get("grants." + key, [String]())) }
    public func setGrants(_ ids: Set<String>, for key: String) { settings.set("grants." + key, ids.sorted()) }

    // MARK: History, favorites, frequency
    public var history: [CommandUse] { settings.get("commands.history", []) }
    public var favorites: [String] { settings.get("commands.favorites", []) }
    public func toggleFavorite(_ id: String) {
        var f = favorites
        if let i = f.firstIndex(of: id) { f.remove(at: i) } else { f.append(id) }
        settings.set("commands.favorites", f)
    }
    public func clearHistory() { settings.set("commands.history", [CommandUse]()) }
    private func record(_ c: Command, succeeded: Bool) {
        guard !settings.get("privacy.mode", false) else { return }
        settings.set("commands.history", Array(([CommandUse(command: c.id, title: c.title, date: .now, succeeded: succeeded)] + history).prefix(300)))
    }
    /// Use count with a one-week half-life, so old habits fade.
    public func frequency(now: Date = .now) -> [String: Double] {
        history.reduce(into: [:]) { $0[$1.command, default: 0] += pow(0.5, now.timeIntervalSince($1.date) / 604_800) }
    }
}
