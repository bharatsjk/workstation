import CryptoKit
import Foundation
import WSCore

public struct Workflow: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID().uuidString
    public var name: String
    public var summary = ""
    public var isEnabled = false
    public var trigger: Trigger = .manual
    public var steps: [Step] = []
    public init(name: String, summary: String = "", trigger: Trigger = .manual, steps: [Step] = []) {
        self.name = name; self.summary = summary; self.trigger = trigger; self.steps = steps
    }
    /// Every command it can call, including ones inside conditions and loops.
    public var commandIDs: Set<String> { Set(steps.flattened.compactMap { if case .command(let id, _) = $0.kind { id } else { nil } }) }
    public var scripts: [Script] { steps.flattened.compactMap { if case .script(let s) = $0.kind { s } else { nil } } }
}

public enum Trigger: Codable, Hashable, Sendable {
    case manual, shortcut
    case appLaunch(bundleID: String), appQuit(bundleID: String)
    /// Minutes after midnight. Weekdays use Calendar numbering, 1 is Sunday. Empty means every day.
    case daily(minute: Int, weekdays: Set<Int>), every(minutes: Int)
    case batteryBelow(percent: Int), charger(connected: Bool)
    case device(name: String, connected: Bool), display(connected: Bool)
    case folder(path: String), network(online: Bool), wifi(name: String)

    public var isBackground: Bool { self != .manual && self != .shortcut }
    public var label: String {
        switch self {
        case .manual: "Only when you run it"
        case .shortcut: "When you press its shortcut"
        case .appLaunch(let b): "When \(b) opens"
        case .appQuit(let b): "When \(b) quits"
        case .daily(let m, let d): "At \(String(format: "%02d:%02d", m / 60, m % 60))" + (d.isEmpty ? " every day" : " on " + d.sorted().map { Calendar.current.shortWeekdaySymbols[($0 - 1) % 7] }.joined(separator: ", "))
        case .every(let m): "Every \(m) minutes"
        case .batteryBelow(let p): "When the battery drops below \(p)%"
        case .charger(let c): c ? "When the charger is connected" : "When the charger is disconnected"
        case .device(let n, let c): "When \(n.isEmpty ? "any USB device" : n) is \(c ? "connected" : "disconnected")"
        case .display(let c): c ? "When a display is connected" : "When a display is disconnected"
        case .folder(let p): p.isEmpty ? "When files arrive in a folder you choose" : "When files arrive in \((p as NSString).lastPathComponent)"
        case .network(let on): on ? "When the network comes back" : "When the network drops"
        case .wifi(let n): n.isEmpty ? "When Wi-Fi connects" : "When Wi-Fi joins \(n)"
        }
    }
    public func matches(_ e: TriggerEvent) -> Bool {
        switch (self, e) {
        case (.appLaunch(let b), .appLaunched(let x)), (.appQuit(let b), .appQuit(let x)): b == x
        case (.batteryBelow(let p), .battery(let from, let to)): from >= p && to < p
        case (.charger(let c), .charger(let x)): c == x
        case (.device(let n, let c), .device(let x, let on)): c == on && (n.isEmpty || x.localizedCaseInsensitiveContains(n))
        case (.display(let c), .displays(let from, let to)): c ? to > from : to < from
        case (.folder(let p), .folder(let x, let added)): p == x && !added.isEmpty
        case (.network(let on), .network(let x, _)): on == x
        case (.wifi(let n), .wifiJoined(let x)): n.isEmpty || n == x
        default: false
        }
    }
    /// Next clock time for time triggers, nil for the rest.
    public func nextFire(after now: Date, last: Date?, calendar: Calendar = .current) -> Date? {
        switch self {
        case .every(let m): return max(now, (last ?? now).addingTimeInterval(Double(max(m, 1)) * 60))
        case .daily(let m, let days):
            let parts = DateComponents(hour: m / 60, minute: m % 60, second: 0)
            var from = now
            for _ in 0..<8 {
                guard let next = calendar.nextDate(after: from, matching: parts, matchingPolicy: .nextTime) else { return nil }
                if days.isEmpty || days.contains(calendar.component(.weekday, from: next)) { return next }
                from = next
            }
            return nil
        default: return nil
        }
    }
}

public enum TriggerEvent: Equatable, Sendable {
    case appLaunched(String), appQuit(String), battery(from: Int, to: Int), charger(Bool), device(String, Bool)
    case displays(from: Int, to: Int), folder(String, added: [String]), network(Bool, wifi: Bool), wifiJoined(String?)
    var variables: [String: String] {
        switch self {
        case .folder(let p, let added): ["folder": p, "file": added.first.map { p + "/" + $0 } ?? ""]
        case .device(let n, _): ["device": n]
        case .appLaunched(let b), .appQuit(let b): ["app": b]
        case .battery(_, let to): ["battery": "\(to)"]
        default: [:]
        }
    }
}

public struct Script: Codable, Hashable, Sendable {
    public enum Language: String, Codable, CaseIterable, Sendable {
        case shell = "Shell", python = "Python", appleScript = "AppleScript"
        var tool: (path: String, flag: String) { switch self { case .shell: ("/bin/zsh", "-c"); case .python: ("/usr/bin/python3", "-c"); case .appleScript: ("/usr/bin/osascript", "-e") } }
    }
    public var language: Language = .shell
    public var source = ""
    public var timeout = 60
    public init(language: Language = .shell, source: String = "", timeout: Int = 60) { self.language = language; self.source = source; self.timeout = timeout }
    /// Approval covers this exact text. Any edit needs a new one.
    var approval: String { "script:" + Approvals.digest([language.rawValue, source]) }
}

public struct Step: Codable, Identifiable, Hashable, Sendable {
    public enum ErrorPolicy: String, Codable, CaseIterable, Sendable { case stop = "Stop the workflow", carryOn = "Carry on", retry = "Retry twice, then stop" }
    public indirect enum Kind: Codable, Hashable, Sendable {
        case command(id: String, inputs: Inputs), delay(seconds: Double), condition(Condition, then: [Step], otherwise: [Step])
        case loop(times: Int, steps: [Step]), setVariable(name: String, value: String), script(Script)
    }
    public var id = UUID().uuidString
    public var kind: Kind
    public var onError: ErrorPolicy = .stop
    public init(_ kind: Kind, onError: ErrorPolicy = .stop) { self.kind = kind; self.onError = onError }
    public var symbol: String {
        switch kind { case .command: "command"; case .delay: "clock"; case .condition: "arrow.triangle.branch"; case .loop: "repeat"; case .setVariable: "equal.square"; case .script: "chevron.left.forwardslash.chevron.right" }
    }
    public var label: String {
        switch kind {
        case .command(let id, _): id.isEmpty ? "Choose a command" : id
        case .delay(let s): "Wait \(s.formatted()) seconds"
        case .condition(let c, _, _): "If " + c.label
        case .loop(let n, _): "Repeat \(n) times"
        case .setVariable(let n, let v): "Set \(n.isEmpty ? "a variable" : n)" + (v.isEmpty ? "" : " to \(v)")
        case .script(let s): "Run \(s.language.rawValue) script"
        }
    }
}

public enum Condition: Codable, Hashable, Sendable {
    case variable(name: String, equals: String), variableContains(name: String, text: String)
    case batteryBelow(Int), onCharger, online, appRunning(bundleID: String), fileExists(path: String), between(fromMinute: Int, toMinute: Int), lastStepWorked
    public var label: String {
        switch self {
        case .variable(let n, let v): "\(n) is \(v)"; case .variableContains(let n, let t): "\(n) contains \(t)"
        case .batteryBelow(let p): "battery is below \(p)%"; case .onCharger: "the charger is connected"; case .online: "the Mac is online"
        case .appRunning(let b): "\(b) is running"; case .fileExists(let p): "\((p as NSString).lastPathComponent) exists"
        case .between(let a, let b): String(format: "it is between %02d:%02d and %02d:%02d", a / 60, a % 60, b / 60, b % 60)
        case .lastStepWorked: "the last step worked"
        }
    }
}

/// Things a person approved for one workflow. Kept outside the workflow so a file can never carry them in.
enum Approvals {
    static func digest(_ parts: [String]) -> String { SHA256.hash(data: Data(parts.joined(separator: "\u{0}").utf8)).map { String(format: "%02x", $0) }.joined() }
    static func unattended(_ command: String, _ inputs: Inputs) -> String { "unattended:" + digest([command] + inputs.sorted { $0.key < $1.key }.flatMap { [$0.key, $0.value] }) }
}

// MARK: Step tree editing

public extension [Step] {
    var flattened: [Step] { flatMap { s -> [Step] in
        switch s.kind { case .condition(_, let a, let b): [s] + a.flattened + b.flattened; case .loop(_, let a): [s] + a.flattened; default: [s] }
    } }
    /// Applies `edit` to the list that directly contains the step.
    private mutating func inList(of id: String, _ edit: (inout [Step], Int) -> Void) -> Bool {
        if let i = firstIndex(where: { $0.id == id }) { edit(&self, i); return true }
        for i in indices {
            switch self[i].kind {
            case .condition(let c, var a, var b): if a.inList(of: id, edit) || b.inList(of: id, edit) { self[i].kind = .condition(c, then: a, otherwise: b); return true }
            case .loop(let n, var a): if a.inList(of: id, edit) { self[i].kind = .loop(times: n, steps: a); return true }
            default: break
            }
        }
        return false
    }
    mutating func update(_ step: Step) { _ = inList(of: step.id) { $0[$1] = step } }
    mutating func delete(_ id: String) { _ = inList(of: id) { l, i in l.remove(at: i) } }
    /// Moves within its own list. Stops at the ends.
    mutating func move(_ id: String, by offset: Int) { _ = inList(of: id) { l, i in let s = l.remove(at: i); l.insert(s, at: Swift.min(Swift.max(i + offset, 0), l.count)) } }
    /// Drag and drop: places one step before another, across nesting levels. A step cannot move inside itself.
    mutating func place(_ id: String, before target: String) {
        guard id != target, let s = flattened.first(where: { $0.id == id }), ![s].flattened.contains(where: { $0.id == target }), flattened.contains(where: { $0.id == target }) else { return }
        delete(id); _ = inList(of: target) { l, i in l.insert(s, at: i) }
    }
    enum Branch { case then, otherwise }
    /// Adds to the end, or inside a condition or loop.
    mutating func add(_ step: Step, into parent: String? = nil, branch: Branch = .then) {
        guard let parent else { append(step); return }
        _ = inList(of: parent) { l, i in
            switch l[i].kind {
            case .condition(let c, let a, let b): l[i].kind = branch == .then ? .condition(c, then: a + [step], otherwise: b) : .condition(c, then: a, otherwise: b + [step])
            case .loop(let n, let a): l[i].kind = .loop(times: n, steps: a + [step])
            default: l.insert(step, at: i + 1)
            }
        }
    }
    /// Fresh identifiers at every level.
    var renewed: [Step] { map { s in
        var s = s; s.id = UUID().uuidString
        switch s.kind { case .condition(let c, let a, let b): s.kind = .condition(c, then: a.renewed, otherwise: b.renewed); case .loop(let n, let a): s.kind = .loop(times: n, steps: a.renewed); default: break }
        return s
    } }
}

// MARK: Import and export

struct WorkflowFile: Codable { var format = "workstation.workflow", version = 1; var workflow: Workflow }
extension Workflow {
    func exported() throws -> Data {
        var w = self; w.isEnabled = false
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; return try e.encode(WorkflowFile(workflow: w))
    }
    /// Always disabled, always with a new identity, so it cannot inherit approvals.
    static func imported(_ data: Data) throws -> Workflow {
        guard data.count < 1_000_000, let f = try? JSONDecoder().decode(WorkflowFile.self, from: data), f.format == "workstation.workflow" else { throw Problem("This is not a Workstation workflow") }
        guard f.version == 1 else { throw Problem("This workflow was made by a newer version") }
        var w = f.workflow
        guard w.steps.flattened.count <= 200 else { throw Problem("This workflow has more than 200 steps") }
        w.id = UUID().uuidString; w.isEnabled = false; w.steps = w.steps.renewed
        return w
    }
    static let templates: [Workflow] = [
        Workflow(name: "Low battery reminder", summary: "Posts a note when the battery drops below 20% away from the charger.", trigger: .batteryBelow(percent: 20),
                 steps: [Step(.condition(.onCharger, then: [], otherwise: [Step(.command(id: "automation.notify", inputs: ["text": "Battery is at {{battery}}%. Time to plug in."]))]))]),
        Workflow(name: "Watch a drop folder", summary: "Tells you which file arrived.", trigger: .folder(path: ""),
                 steps: [Step(.command(id: "automation.notify", inputs: ["text": "New file: {{file}}"]))]),
        Workflow(name: "Break timer", summary: "Four rounds of 25 minutes with a note after each.",
                 steps: [Step(.loop(times: 4, steps: [Step(.delay(seconds: 1500)), Step(.command(id: "automation.notify", inputs: ["text": "Round {{round}} done. Stand up for a minute."]))]))]),
        Workflow(name: "Morning project check", summary: "Runs the tests of a project each weekday at 09:00.", trigger: .daily(minute: 540, weekdays: [2, 3, 4, 5, 6]),
                 steps: [Step(.command(id: "developer.test", inputs: ["project": ""]), onError: .carryOn), Step(.condition(.lastStepWorked, then: [], otherwise: [Step(.command(id: "automation.notify", inputs: ["text": "The morning tests need a look."]))]))]),
    ]
}
