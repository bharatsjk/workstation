import Foundation

/// One reversible system or suite setting. Values travel as strings so they can be journaled.
@MainActor
public struct SettingControl: Identifiable {
    public let id: String, label: String
    public var choices: @MainActor () -> [(value: String, label: String)]
    public var availability: @MainActor () -> Availability
    public var read: @MainActor () async throws -> String?
    public var write: @MainActor (String) async throws -> Void
    /// Hardware often lands near, not on, the requested value.
    public var matches: @Sendable (String, String) -> Bool
    public init(_ id: String, _ label: String, choices: @escaping @MainActor () -> [(value: String, label: String)] = { [] },
                availability: @escaping @MainActor () -> Availability = { .available },
                read: @escaping @MainActor () async throws -> String?, write: @escaping @MainActor (String) async throws -> Void,
                matches: @escaping @Sendable (String, String) -> Bool = { $0 == $1 }) {
        self.id = id; self.label = label; self.choices = choices; self.availability = availability
        self.read = read; self.write = write; self.matches = matches
    }
    /// Marks a value that holds a whole recorded state, which has no name to show.
    public nonisolated static let snapshotPrefix = "snapshot:"
    public func display(_ value: String?) -> String? {
        guard let value else { return nil }
        if value.hasPrefix(Self.snapshotPrefix) { return "As it is now" }
        return choices().first { $0.value == value }?.label ?? value
    }
    public nonisolated static func near(_ tolerance: Double) -> @Sendable (String, String) -> Bool {
        { a, b in if let x = Double(a), let y = Double(b) { abs(x - y) <= tolerance } else { a == b } }
    }
}

@MainActor @Observable
public final class ControlRegistry {
    public private(set) var controls: [String: SettingControl] = [:]
    @ObservationIgnored private var owners: [String: String] = [:]
    public func register(_ list: [SettingControl], module: String) { for c in list { controls[c.id] = c; owners[c.id] = module } }
    public func unregister(module: String) { for (id, m) in owners where m == module { controls[id] = nil; owners[id] = nil } }
    public var all: [SettingControl] { controls.values.sorted { $0.label < $1.label } }
}

/// Durable record of every setting a mode changed. Written before the change.
@MainActor
public final class Journal {
    public enum Status: String, Sendable { case pending, applied, restored, keptManual, superseded, failed, restoreFailed }
    public struct Entry: Identifiable, Sendable {
        public let id: Int64, session: String, mode: String, control: String, label: String
        public let before: String?, set: String, status: Status, date: Date
        public var isOpen: Bool { [.pending, .applied, .restoreFailed].contains(status) }
    }
    private let db: Database
    public init(db: Database) throws {
        self.db = db
        try db.run("""
        CREATE TABLE IF NOT EXISTS journal(id INTEGER PRIMARY KEY AUTOINCREMENT, session TEXT, mode TEXT, control TEXT, label TEXT,
        before TEXT, value TEXT, status TEXT, t REAL)
        """)
    }
    func begin(session: String, mode: String, control: String, label: String, before: String?, set: String) throws -> Int64 {
        try db.run("INSERT INTO journal(session,mode,control,label,before,value,status,t) VALUES(?,?,?,?,?,?,?,?)",
                   [.text(session), .text(mode), .text(control), .text(label), before.map { .text($0) } ?? .null, .text(set), .text(Status.pending.rawValue), .real(Date.now.timeIntervalSince1970)])
        return db.lastInsertID
    }
    func mark(_ id: Int64, _ status: Status) { _ = try? db.run("UPDATE journal SET status=? WHERE id=?", [.text(status.rawValue), .int(id)]) }
    func setBefore(_ id: Int64, _ before: String?) { _ = try? db.run("UPDATE journal SET before=? WHERE id=?", [before.map { .text($0) } ?? .null, .int(id)]) }
    func setValue(_ id: Int64, _ v: String) { _ = try? db.run("UPDATE journal SET value=? WHERE id=?", [.text(v), .int(id)]) }
    public func entries(openOnly: Bool = false) -> [Entry] {
        ((try? db.run("SELECT * FROM journal ORDER BY id DESC LIMIT 1000")) ?? []).compactMap { r in
            guard let id = r["id"]?.int, let st = r["status"]?.string.flatMap(Status.init) else { return nil }
            let e = Entry(id: id, session: r["session"]?.string ?? "", mode: r["mode"]?.string ?? "", control: r["control"]?.string ?? "",
                          label: r["label"]?.string ?? "", before: r["before"]?.string, set: r["value"]?.string ?? "", status: st,
                          date: Date(timeIntervalSince1970: r["t"]?.double ?? 0))
            return openOnly && !e.isOpen ? nil : e
        }
    }
}

public struct ModeAction: Codable, Identifiable, Hashable, Sendable {
    public enum Kind: Codable, Hashable, Sendable {
        case set(control: String, value: String)
        case run(command: String, inputs: Inputs)
    }
    public var id: String, label: String, kind: Kind
    /// Off until the person ticks it. Always the case for one-way actions.
    public var optIn: Bool
    public init(_ id: String, _ label: String, _ kind: Kind, optIn: Bool = false) { self.id = id; self.label = label; self.kind = kind; self.optIn = optIn }
}

public struct ModeDefinition: Codable, Identifiable, Hashable, Sendable {
    public var id: String, name: String, symbol: String, summary: String, actions: [ModeAction]
    public var isBuiltIn: Bool, triggerApps: [String], minutes: Int?
    public init(id: String, name: String, symbol: String, summary: String, actions: [ModeAction], isBuiltIn: Bool = true, triggerApps: [String] = [], minutes: Int? = nil) {
        self.id = id; self.name = name; self.symbol = symbol; self.summary = summary; self.actions = actions
        self.isBuiltIn = isBuiltIn; self.triggerApps = triggerApps; self.minutes = minutes
    }
}

public struct PlannedStep: Identifiable, Sendable {
    public enum State: Equatable, Sendable { case willChange, alreadySet, oneWay, unavailable(String), conflict(String) }
    public var id: String { action.id }
    public let action: ModeAction, current: String?, target: String, state: State
    public var canRun: Bool { switch state { case .willChange, .oneWay, .conflict: true; default: false } }
    public var selectedByDefault: Bool { !action.optIn && (state == .willChange) }
}
public struct ModePlan: Identifiable, Sendable {
    public var id: String { mode.id }
    public let mode: ModeDefinition, steps: [PlannedStep]
    public var defaultSelection: Set<String> { Set(steps.filter(\.selectedByDefault).map(\.id)) }
    public var conflicts: [PlannedStep] { steps.filter { if case .conflict = $0.state { true } else { false } } }
}
public struct ModeSession: Codable, Identifiable, Equatable, Sendable { public var id: String, mode: String, name: String, started: Date, ends: Date? }
public struct StepReport: Identifiable, Equatable, Sendable {
    public enum Outcome: String, Sendable { case done = "Done", skipped = "Skipped", failed = "Failed", keptManual = "Kept your change", superseded = "Held by another mode" }
    public var id: String; public let label: String, outcome: Outcome, detail: String?
}

@MainActor @Observable
public final class ModeEngine {
    public private(set) var sessions: [ModeSession] = []
    public private(set) var lastReport: [StepReport] = []
    public private(set) var isBusy = false
    public var builtIn: [ModeDefinition] = []
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let controls: ControlRegistry
    @ObservationIgnored private let commands: CommandRegistry
    @ObservationIgnored private let log: ActivityLog
    @ObservationIgnored public let journal: Journal
    @ObservationIgnored private var tail: Task<Void, Never>?
    @ObservationIgnored private var expiry: [String: Task<Void, Never>] = [:]

    init(settings: SettingsStore, controls: ControlRegistry, commands: CommandRegistry, journal: Journal, log: ActivityLog) {
        self.settings = settings; self.controls = controls; self.commands = commands; self.journal = journal; self.log = log
        sessions = settings.get("modes.sessions", [])
    }
    public var active: ModeSession? { sessions.last }
    public var custom: [ModeDefinition] { get { settings.get("modes.custom", []) } set { settings.set("modes.custom", newValue) } }
    public var all: [ModeDefinition] { builtIn.map { b in overrides[b.id] ?? b } + custom }
    /// Edited copies of built-in modes, so Reset can bring the original back.
    public var overrides: [String: ModeDefinition] { get { settings.get("modes.overrides", [:]) } set { settings.set("modes.overrides", newValue) } }
    public func mode(_ id: String) -> ModeDefinition? { all.first { $0.id == id } }

    /// Reads current values only.
    public func plan(_ mode: ModeDefinition) async -> ModePlan {
        var steps: [PlannedStep] = []
        let open = journal.entries(openOnly: true)
        for a in mode.actions {
            switch a.kind {
            case .set(let id, let value):
                guard let c = controls.controls[id] else {
                    steps.append(.init(action: a, current: nil, target: value, state: .unavailable("Needs a module or device that is not available"))); continue
                }
                let target = c.display(value) ?? value
                if case .unavailable(let why) = c.availability() { steps.append(.init(action: a, current: nil, target: target, state: .unavailable(why))); continue }
                do {
                    guard let now = try await c.read() else { steps.append(.init(action: a, current: nil, target: target, state: .unavailable("The current value cannot be read, so it could not be restored"))); continue }
                    let holder = open.first { $0.control == id && $0.mode != mode.id && sessions.map(\.id).contains($0.session) }
                    let state: PlannedStep.State = c.matches(now, value) ? .alreadySet : holder.map { .conflict(self.mode($0.mode)?.name ?? $0.mode) } ?? .willChange
                    steps.append(.init(action: a, current: c.display(now), target: target, state: state))
                } catch { steps.append(.init(action: a, current: nil, target: target, state: .unavailable(error.localizedDescription))) }
            case .run(let id, _):
                guard let c = commands.commands[id] else { steps.append(.init(action: a, current: nil, target: a.label, state: .unavailable("Its module is turned off"))); continue }
                if case .unavailable(let why) = c.availability() { steps.append(.init(action: a, current: nil, target: c.title, state: .unavailable(why))) }
                else { steps.append(.init(action: a, current: nil, target: c.title, state: .oneWay)) }
            }
        }
        return ModePlan(mode: mode, steps: steps)
    }

    /// Applies only the accepted steps. Mode changes are serialized, so quick switches cannot interleave.
    @discardableResult
    public func activate(_ plan: ModePlan, accepting: Set<String>? = nil) async -> [StepReport] {
        await serialized { await self.apply(plan, accepting ?? plan.defaultSelection) }
    }
    /// Leave the current mode, then enter another.
    @discardableResult
    public func switchTo(_ mode: ModeDefinition, accepting: Set<String>? = nil) async -> [StepReport] {
        await restoreAll()
        return await activate(await plan(mode), accepting: accepting)
    }
    @discardableResult
    public func restore(_ session: String) async -> [StepReport] { await serialized { await self.undo([session]) } }
    @discardableResult
    public func restoreAll() async -> [StepReport] {
        await serialized { await self.undo(Array(Set(self.journal.entries(openOnly: true).map(\.session) + self.sessions.map(\.id)))) }
    }
    /// Entries left by a crash or quit. The app offers them, it never restores on its own.
    public var unfinished: [Journal.Entry] { journal.entries(openOnly: true) }
    public func resumeTimers() { for s in sessions { schedule(s) } }

    private func serialized<T: Sendable>(_ body: @escaping @MainActor () async -> T) async -> T {
        let previous = tail
        let task = Task { @MainActor in await previous?.value; isBusy = true; let r = await body(); isBusy = false; return r }
        tail = Task { _ = await task.value }
        // Detached from caller cancellation: a half-applied mode must still finish its bookkeeping.
        return await task.value
    }

    private func apply(_ plan: ModePlan, _ accepted: Set<String>) async -> [StepReport] {
        let session = ModeSession(id: UUID().uuidString, mode: plan.mode.id, name: plan.mode.name, started: .now,
                                  ends: plan.mode.minutes.map { .now.addingTimeInterval(Double($0) * 60) })
        sessions.removeAll { $0.mode == plan.mode.id && !journal.entries(openOnly: true).map(\.session).contains($0.id) }
        sessions.append(session); save()
        var report: [StepReport] = []
        for step in plan.steps {
            let a = step.action
            guard accepted.contains(a.id), step.canRun else {
                let why: String? = if case .unavailable(let w) = step.state { w } else if step.state == .alreadySet { "Already set" } else { nil }
                report.append(.init(id: a.id, label: a.label, outcome: .skipped, detail: why)); continue
            }
            switch a.kind {
            case .set(let id, let value):
                guard let c = controls.controls[id] else { report.append(.init(id: a.id, label: a.label, outcome: .failed, detail: "No longer available")); continue }
                do {
                    guard let before = try await c.read() else { throw Problem("The current value cannot be read") }
                    let entry = try journal.begin(session: session.id, mode: plan.mode.id, control: id, label: c.label, before: before, set: value)
                    do {
                        try await c.write(value)
                        journal.mark(entry, .applied)
                        report.append(.init(id: a.id, label: a.label, outcome: .done, detail: nil))
                    } catch {
                        // Put back a partial change before giving up on it.
                        if let now = try? await c.read(), !c.matches(now, before) { try? await c.write(before) }
                        // Still not back: keep it open for Restore, and remember what was left behind so it is not taken for a manual change.
                        let left = try? await c.read()
                        if let left, c.matches(left, before) { journal.mark(entry, .failed) } else { if let left { journal.setValue(entry, left) }; journal.mark(entry, .restoreFailed) }
                        throw error
                    }
                } catch { report.append(.init(id: a.id, label: a.label, outcome: .failed, detail: error.localizedDescription)) }
            case .run(let id, let inputs):
                // The mode preview is the confirmation. The person ticked this step.
                let out = await commands.run(id, inputs: inputs, confirmed: true)
                report.append(.init(id: a.id, label: a.label, outcome: out.succeeded ? .done : .failed, detail: out.message))
            }
        }
        lastReport = report
        schedule(session)
        log.write(.mode, "\(plan.mode.name) on, \(report.filter { $0.outcome == .done }.count) changed, \(report.filter { $0.outcome == .failed }.count) failed")
        return report
    }

    private func undo(_ ids: [String]) async -> [StepReport] {
        var report: [StepReport] = []
        // Newest first, so nested changes unwind in order.
        for e in journal.entries(openOnly: true) where ids.contains(e.session) {
            func done(_ o: StepReport.Outcome, _ s: Journal.Status, _ d: String? = nil) {
                journal.mark(e.id, s); report.append(.init(id: "\(e.id)", label: e.label, outcome: o, detail: d))
            }
            // A later mode changed the same setting. Hand it our baseline and step aside.
            if let later = journal.entries(openOnly: true).last(where: { $0.control == e.control && $0.id > e.id && !ids.contains($0.session) }) {
                // Unless someone changed it in between. Then that value, which the later mode recorded, is the one to return to.
                let same = later.before.map { controls.controls[e.control]?.matches($0, e.set) ?? ($0 == e.set) } ?? true
                guard same else { done(.keptManual, .keptManual, "It was changed before \(mode(later.mode)?.name ?? later.mode) started"); continue }
                journal.setBefore(later.id, e.before); done(.superseded, .superseded, "\(mode(later.mode)?.name ?? later.mode) will restore it"); continue
            }
            guard let c = controls.controls[e.control] else { done(.failed, .restoreFailed, "Not connected or turned off. Retry when it is back."); continue }
            do {
                guard let now = try await c.read() else { throw Problem("The current value cannot be read") }
                guard let before = e.before else { done(.failed, .restoreFailed, "No earlier value was recorded"); continue }
                if c.matches(now, before) { done(.done, .restored) }
                else if c.matches(now, e.set) { try await c.write(before); done(.done, .restored) }
                else { done(.keptManual, .keptManual, "It was changed after the mode started") }
            } catch { done(.failed, .restoreFailed, error.localizedDescription) }
        }
        for s in ids { expiry.removeValue(forKey: s)?.cancel() }
        sessions.removeAll { ids.contains($0.id) }; save()
        lastReport = report
        if !ids.isEmpty { log.write(.mode, "Restored \(report.filter { $0.outcome == .done }.count), kept \(report.filter { $0.outcome == .keptManual }.count), failed \(report.filter { $0.outcome == .failed }.count)") }
        return report
    }
    private func schedule(_ s: ModeSession) {
        guard let ends = s.ends else { return }
        expiry[s.id]?.cancel()
        expiry[s.id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, ends.timeIntervalSinceNow)), tolerance: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            self.expiry[s.id] = nil
            await self.restore(s.id)
        }
    }
    private func save() { settings.set("modes.sessions", sessions) }
}
