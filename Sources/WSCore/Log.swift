import Foundation

/// Local activity log. Redacts on write, so sensitive text never reaches disk.
@MainActor @Observable
public final class ActivityLog {
    public enum Kind: String, CaseIterable, Sendable { case command, mode, module, security, error, file }
    public struct Entry: Identifiable, Sendable { public let id: Int64, date: Date, kind: Kind, text: String }
    @ObservationIgnored private let db: Database
    private var revision = 0
    public static let limit = 2000

    public init(db: Database) throws {
        self.db = db
        try db.run("CREATE TABLE IF NOT EXISTS log(id INTEGER PRIMARY KEY AUTOINCREMENT, t REAL, kind TEXT, text TEXT)")
    }
    public func write(_ kind: Kind, _ text: String) {
        _ = try? db.run("INSERT INTO log(t,kind,text) VALUES(?,?,?)", [.real(Date.now.timeIntervalSince1970), .text(kind.rawValue), .text(Self.redact(text))])
        _ = try? db.run("DELETE FROM log WHERE id <= (SELECT MAX(id) FROM log) - \(Self.limit)")
        revision += 1
    }
    public func entries(limit: Int = 200) -> [Entry] {
        _ = revision
        return ((try? db.run("SELECT * FROM log ORDER BY id DESC LIMIT ?", [.int(Int64(limit))])) ?? []).compactMap { r in
            guard let id = r["id"]?.int, let t = r["t"]?.double, let k = r["kind"]?.string.flatMap(Kind.init), let s = r["text"]?.string else { return nil }
            return Entry(id: id, date: Date(timeIntervalSince1970: t), kind: k, text: s)
        }
    }
    public func clear() { _ = try? db.run("DELETE FROM log"); revision += 1 }
    public func export() -> String {
        entries(limit: Self.limit).reversed().map { "\($0.date.ISO8601Format())\t\($0.kind.rawValue)\t\($0.text)" }.joined(separator: "\n")
    }

    private nonisolated static let patterns: [(NSRegularExpression, String)] = [
        (#"(?i)\b(password|passwd|secret|token|api[_-]?key|authorization|bearer)\b\s*[:=]?\s*\S+(\s+[A-Za-z0-9._\-]{16,})?"#, "$1 [redacted]"),
        (#"\b(sk|pk|ghp|gho|ghs|xox[abp]|AKIA)[-_]?[A-Za-z0-9_\-]{10,}"#, "[redacted key]"),
        (#"eyJ[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+"#, "[redacted token]"),
        (#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#, "[redacted address]"),
        (#"/Users/[^/\s]+"#, "~"),
        (#"\b(?:\d[ -]?){13,19}\b"#, "[redacted number]"),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }
    public nonisolated static func redact(_ text: String) -> String {
        patterns.reduce(text) { s, p in
            p.0.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: p.1)
        }
    }
}

/// In-app notification center. System notifications are a separate, permission-gated echo.
@MainActor @Observable
public final class Notices {
    public enum Level: String, Codable, Sendable { case info, success, warning, error
        public var word: String { switch self { case .info: "Note"; case .success: "Done"; case .warning: "Check"; case .error: "Problem" } }
        public var symbol: String { switch self { case .info: "info.circle"; case .success: "checkmark.circle"; case .warning: "exclamationmark.triangle"; case .error: "xmark.octagon" } }
    }
    public struct Notice: Identifiable, Sendable {
        public let id = UUID(); public let level: Level, title: String, detail: String?, date: Date, command: String?
    }
    public private(set) var items: [Notice] = []
    public private(set) var unread = 0
    @ObservationIgnored public var deliver: ((Notice) -> Void)?
    public init() {}
    public func post(_ level: Level, _ title: String, detail: String? = nil, command: String? = nil, alert: Bool = false) {
        let n = Notice(level: level, title: title, detail: detail, date: .now, command: command)
        items = Array(([n] + items).prefix(100)); unread += 1
        if alert { deliver?(n) }
    }
    public func markRead() { unread = 0 }
    public func dismiss(_ id: UUID) { items.removeAll { $0.id == id } }
    public func clear() { items = []; unread = 0 }
}
