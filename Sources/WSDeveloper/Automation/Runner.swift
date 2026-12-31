import AppKit
import Foundation
import IOKit.ps
import WSCore

/// Facts conditions can ask about. Nil means unknown, and an unknown condition is an error, never a guess.
@MainActor
struct Facts {
    var battery: () -> Int? = { nil }
    var onCharger: () -> Bool? = { nil }
    var online: () -> Bool? = { nil }
    var appRunning: (String) -> Bool = { b in !NSRunningApplication.runningApplications(withBundleIdentifier: b).isEmpty }
    var now: () -> Date = { .now }
    static func power() -> (percent: Int?, charger: Bool?) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return (nil, nil) }
        let charger = (IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?).map { $0 == kIOPSACPowerValue }
        let d = list.first.flatMap { IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any] }
        return (d?[kIOPSCurrentCapacityKey] as? Int, charger)
    }
}

struct RunRecord: Codable, Identifiable, Sendable {
    enum Outcome: String, Codable, Sendable { case running = "Running", finished = "Finished", failed = "Failed", stopped = "Stopped" }
    struct Line: Codable, Identifiable, Sendable { var id = UUID(); var step: String, ok: Bool, note: String }
    var id = UUID()
    var workflow: String
    var name: String
    var reason: String
    var started: Date
    var ended: Date? = nil
    var outcome: Outcome = .running
    var lines: [Line] = []
}

@MainActor @Observable
final class WorkflowRunner {
    static let stepLimit = 2000, historyLimit = 100
    @ObservationIgnored private unowned let suite: Suite
    @ObservationIgnored var facts: Facts
    private(set) var active: [String: Task<RunRecord, Never>] = [:]
    var history: [RunRecord] { get { suite.settings.get("automation.history", []) } set { suite.settings.set("automation.history", Array(newValue.prefix(Self.historyLimit))) } }
    init(suite: Suite, facts: Facts) { self.suite = suite; self.facts = facts }

    func approvals(_ id: String) -> Set<String> { Set(suite.settings.get("automation.approvals." + id, [String]())) }
    func setApprovals(_ a: Set<String>, for id: String) { suite.settings.set("automation.approvals." + id, a.sorted()) }

    /// One run per workflow at a time. A second request joins nothing and reports why.
    func run(_ w: Workflow, reason: String, variables: [String: String] = [:]) async throws -> RunRecord {
        guard active[w.id] == nil else { throw Problem("\(w.name) is already running") }
        let task = Task { await execute(w, reason: reason, variables: variables) }
        active[w.id] = task
        let r = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        active[w.id] = nil; history.insert(r, at: 0)
        return r
    }
    func stopAll() { active.values.forEach { $0.cancel() } }

    private struct Context { var vars: [String: String]; var lastOK = true; var steps = 0; var record: RunRecord }
    private func execute(_ w: Workflow, reason: String, variables: [String: String]) async -> RunRecord {
        var c = Context(vars: variables, record: RunRecord(workflow: w.id, name: w.name, reason: reason, started: .now))
        do { try await perform(w.steps, w, &c); c.record.outcome = .finished }
        catch is CancellationError { c.record.outcome = .stopped }
        catch { c.record.outcome = .failed }
        c.record.ended = .now
        return c.record
    }
    private func perform(_ steps: [Step], _ w: Workflow, _ c: inout Context) async throws {
        for s in steps {
            var tries = s.onError == .retry ? 3 : 1
            while true {
                try Task.checkCancellation()
                c.steps += 1
                guard c.steps <= Self.stepLimit else { note(s, false, "Stopped after \(Self.stepLimit) steps", &c); throw Problem("Too many steps") }
                do { try await one(s, w, &c); c.lastOK = true; break }
                catch is CancellationError { throw CancellationError() }
                catch let e as Nested { throw e }
                catch {
                    tries -= 1; c.lastOK = false; note(s, false, error.localizedDescription, &c)
                    if tries > 0 { try await Task.sleep(for: .milliseconds(200)); continue }
                    if s.onError == .carryOn { break }
                    throw Nested()
                }
            }
        }
    }
    /// A failure already recorded by an inner step.
    private struct Nested: Error {}
    private func note(_ s: Step, _ ok: Bool, _ text: String, _ c: inout Context) {
        if c.record.lines.count < 200 { c.record.lines.append(.init(step: s.label, ok: ok, note: text)) }
    }

    private func one(_ s: Step, _ w: Workflow, _ c: inout Context) async throws {
        switch s.kind {
        case .command(let id, let raw):
            let caller = Caller.workflow(w.id), inputs = raw.mapValues { Self.expand($0, c.vars) }
            var out = await suite.commands.run(id, inputs: inputs, caller: caller)
            if case .needsConfirmation(let p) = out {
                // Only fixed inputs can be approved ahead of time. A variable could point somewhere else.
                guard raw == inputs, approvals(w.id).contains(Approvals.unattended(id, raw)) else { throw Problem("Needs your approval first: \(p.title)") }
                out = await suite.commands.run(id, inputs: inputs, confirmed: true, caller: caller)
            }
            switch out {
            case .success(let r): c.vars["result"] = r.copyable ?? r.message; note(s, true, "Done", &c)
            case .cancelled: throw CancellationError()
            default: throw Problem(out.message)
            }
        case .delay(let seconds): try await Task.sleep(for: .seconds(min(max(seconds, 0), 86_400))); note(s, true, "Waited", &c)
        case .condition(let q, let a, let b):
            let yes = try test(q, c); note(s, true, yes ? "Yes" : "No", &c)
            try await perform(yes ? a : b, w, &c)
        case .loop(let n, let inner):
            for i in 0..<min(max(n, 0), 1000) { c.vars["round"] = "\(i + 1)"; try await perform(inner, w, &c) }
        case .setVariable(let name, let value):
            guard name.wholeMatch(of: #/[A-Za-z_][A-Za-z0-9_]*/#) != nil else { throw Problem("“\(name)” is not a valid variable name") }
            c.vars[name] = Self.expand(value, c.vars); note(s, true, "Set", &c)
        case .script(let script):
            guard approvals(w.id).contains(script.approval) else { throw Problem("This script has not been approved") }
            let (tool, flag) = script.language.tool
            // Variables arrive as environment values, never pasted into the source.
            let env = Dictionary(uniqueKeysWithValues: c.vars.map { ("WS_" + $0.key.uppercased(), $0.value) })
            let o = try await Tool.run(tool, [flag, script.source], environment: env, timeout: Double(min(max(script.timeout, 1), 3600)))
            c.vars["output"] = o.out.trimmingCharacters(in: .whitespacesAndNewlines)
            guard o.ok else { throw Problem("Script exited with status \(o.status)") }
            note(s, true, "Exit 0", &c)
        }
    }
    private func test(_ q: Condition, _ c: Context) throws -> Bool {
        func known<T>(_ v: T?, _ what: String) throws -> T { guard let v else { throw Problem("\(what) is not available") }; return v }
        switch q {
        case .variable(let n, let v): return c.vars[n] == Self.expand(v, c.vars)
        case .variableContains(let n, let t): return (c.vars[n] ?? "").localizedCaseInsensitiveContains(Self.expand(t, c.vars))
        case .batteryBelow(let p): return try known(facts.battery(), "Battery level") < p
        case .onCharger: return try known(facts.onCharger(), "Power source")
        case .online: return try known(facts.online(), "Network state")
        case .appRunning(let b): return facts.appRunning(b)
        case .fileExists(let p): return FileManager.default.fileExists(atPath: (Self.expand(p, c.vars) as NSString).expandingTildeInPath)
        case .between(let a, let b):
            let d = Calendar.current.dateComponents([.hour, .minute], from: facts.now()), m = d.hour! * 60 + d.minute!
            return a <= b ? (a..<b).contains(m) : m >= a || m < b
        case .lastStepWorked: return c.lastOK
        }
    }
    /// Replaces {{name}}. One pass, so a value cannot introduce another variable. Unknown names stay visible.
    nonisolated static func expand(_ text: String, _ vars: [String: String]) -> String {
        text.replacing(#/\{\{\s*([A-Za-z_][A-Za-z0-9_]*)\s*\}\}/#) { m in vars[String(m.1)] ?? String(m.0) }
    }
}
