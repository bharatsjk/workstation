import Foundation
import SQLite3

/// Small SQLite wrapper. One serial queue, prepared per call, no ORM.
public final class Database: @unchecked Sendable {
    public enum Value: Equatable, Sendable {
        case null, int(Int64), real(Double), text(String), blob(Data)
        public var string: String? { if case .text(let s) = self { s } else { nil } }
        public var int: Int64? { switch self { case .int(let i): i; case .real(let d): Int64(d); default: nil } }
        public var double: Double? { switch self { case .int(let i): Double(i); case .real(let d): d; default: nil } }
        public var data: Data? { if case .blob(let d) = self { d } else { nil } }
    }
    public struct Failure: LocalizedError { public let message: String; public var errorDescription: String? { message } }
    public typealias Row = [String: Value]

    private var handle: OpaquePointer?
    private let lock = NSRecursiveLock()
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Pass nil for an in-memory database.
    public init(url: URL?) throws {
        if let url { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
        guard sqlite3_open(url?.path ?? ":memory:", &handle) == SQLITE_OK else {
            throw Failure(message: "Could not open the local database")
        }
        sqlite3_busy_timeout(handle, 2000)
        try run("PRAGMA journal_mode=WAL"); try run("PRAGMA synchronous=NORMAL"); try run("PRAGMA cache_size=-512")
    }
    deinit { sqlite3_close_v2(handle) }

    @discardableResult
    public func run(_ sql: String, _ args: [Value] = []) throws -> [Row] {
        lock.lock(); defer { lock.unlock() }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw failure() }
        defer { sqlite3_finalize(statement) }
        for (i, arg) in args.enumerated() {
            let n = Int32(i + 1)
            switch arg {
            case .null: sqlite3_bind_null(statement, n)
            case .int(let v): sqlite3_bind_int64(statement, n, v)
            case .real(let v): sqlite3_bind_double(statement, n, v)
            case .text(let v): sqlite3_bind_text(statement, n, v, -1, Self.transient)
            case .blob(let v): _ = v.withUnsafeBytes { sqlite3_bind_blob(statement, n, $0.baseAddress, Int32(v.count), Self.transient) }
            }
        }
        var rows: [Row] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return rows }
            guard code == SQLITE_ROW else { throw failure() }
            var row: Row = [:]
            for c in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, c))
                switch sqlite3_column_type(statement, c) {
                case SQLITE_INTEGER: row[name] = .int(sqlite3_column_int64(statement, c))
                case SQLITE_FLOAT: row[name] = .real(sqlite3_column_double(statement, c))
                case SQLITE_TEXT: row[name] = .text(String(cString: sqlite3_column_text(statement, c)))
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, c))
                    row[name] = .blob(count == 0 ? Data() : Data(bytes: sqlite3_column_blob(statement, c), count: count))
                default: row[name] = .null
                }
            }
            rows.append(row)
        }
    }
    public var lastInsertID: Int64 { lock.withLock { sqlite3_last_insert_rowid(handle) } }
    private func failure() -> Failure { Failure(message: String(cString: sqlite3_errmsg(handle))) }
}

/// Codable preferences and small documents, stored as JSON in SQLite.
@MainActor @Observable
public final class SettingsStore {
    @ObservationIgnored private let db: Database
    @ObservationIgnored private var cache: [String: Any] = [:]
    private var revision = 0
    public init(db: Database) throws {
        self.db = db
        try db.run("CREATE TABLE IF NOT EXISTS kv(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
    }
    public func get<T: Codable>(_ key: String, _ fallback: T) -> T {
        _ = revision
        if let hit = cache[key] as? T { return hit }
        guard let text = try? db.run("SELECT value FROM kv WHERE key=?", [.text(key)]).first?["value"]?.string,
              let box = try? JSONDecoder().decode([T].self, from: Data(text.utf8)), let v = box.first else { return fallback }
        cache[key] = v
        return v
    }
    public func set<T: Codable>(_ key: String, _ value: T) {
        cache[key] = value
        if let data = try? JSONEncoder().encode([value]) {
            _ = try? db.run("INSERT INTO kv VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                            [.text(key), .text(String(decoding: data, as: UTF8.self))])
        }
        revision += 1
    }
    public func remove(_ key: String) {
        cache[key] = nil; _ = try? db.run("DELETE FROM kv WHERE key=?", [.text(key)]); revision += 1
    }
    /// Raw JSON for export. Keys marked private by prefix never leave the Mac in a settings export.
    public static let privatePrefixes = ["private.", "clipboard.items", "notes."]
    public func exportAll() -> [String: String] {
        let rows = (try? db.run("SELECT key,value FROM kv ORDER BY key")) ?? []
        return Dictionary(uniqueKeysWithValues: rows.compactMap { r in
            guard let k = r["key"]?.string, let v = r["value"]?.string,
                  !Self.privatePrefixes.contains(where: k.hasPrefix) else { return nil }
            return (k, v)
        })
    }
    /// The only settings a file from someone else may change: looks, names and saved definitions.
    /// Approvals, tool switches, capture, triggers, agents, folders and shell setup always stay as they are on this Mac.
    static let shareable = ["theme.", "home.", "nav.favorites", "commands.favorites", "shortcuts.", "clock.zones", "snippets", "aliases", "web.shortcuts", "updates.channel",
                            "windows.gap", "windows.groups", "windows.rules", "desktop.style", "desktop.widgets", "capture.name", "capture.format", "capture.copy", "capture.float",
                            "audio.step", "audio.profiles", "audio.eq", "monitor.interval", "monitor.widgets", "displays.layouts", "gaming.profiles", "modes.custom", "power.presets",
                            "peripherals.profiles", "focus.blockedApps", "storage.smart", "storage.sortRules", "terminal.theme", "terminal.font", "terminal.saved", "terminal.bookmarks", "automation.workflows"]
    static func isShareable(_ k: String) -> Bool { shareable.contains { $0.hasSuffix(".") ? k.hasPrefix($0) : k == $0 } }
    /// What `importShared` would take from a file, and what it would leave out.
    public static func review(_ values: [String: String]) -> (taken: [String], left: [String]) {
        let k = values.keys.sorted(); return (k.filter(isShareable), k.filter { !isShareable($0) })
    }
    /// For a plain settings file. Workflows arrive turned off with new identities, so they cannot use an earlier approval.
    public func importShared(_ values: [String: String]) throws {
        var v = values.filter { Self.isShareable($0.key) }
        if let w = v["automation.workflows"] {
            // Every stored value is boxed in an array of one.
            func unbox(_ t: String) throws -> [[String: Any]]? { (try JSONSerialization.jsonObject(with: Data(t.utf8)) as? [[[String: Any]]])?.first }
            guard var list = try unbox(w) else { throw Database.Failure(message: "The workflows in this file cannot be read") }
            for i in list.indices { list[i]["isEnabled"] = false; list[i]["id"] = UUID().uuidString }
            let mine = try raw("automation.workflows").flatMap(unbox) ?? []
            v["automation.workflows"] = String(decoding: try JSONSerialization.data(withJSONObject: [mine + list]), as: UTF8.self)
        }
        try importAll(v)
    }
    private func raw(_ key: String) -> String? { (try? db.run("SELECT value FROM kv WHERE key=?", [.text(key)]))?.first?["value"]?.string }
    /// Validates every value as JSON before writing any of them. Only for this Mac's own encrypted backup.
    public func importAll(_ values: [String: String]) throws {
        for (k, v) in values {
            guard !Self.privatePrefixes.contains(where: k.hasPrefix) else { throw Database.Failure(message: "“\(k)” cannot be imported") }
            _ = try JSONSerialization.jsonObject(with: Data(v.utf8))
        }
        try db.run("BEGIN")
        do {
            for (k, v) in values { try db.run("INSERT INTO kv VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [.text(k), .text(v)]) }
            try db.run("COMMIT")
        } catch { _ = try? db.run("ROLLBACK"); throw error }
        cache = [:]; revision += 1
    }
}

/// Bounded numeric history shared by monitoring, battery, storage and network screens.
@MainActor
public final class HistoryStore {
    private let db: Database
    public init(db: Database) throws {
        self.db = db
        try db.run("CREATE TABLE IF NOT EXISTS history(series TEXT NOT NULL, t REAL NOT NULL, v REAL NOT NULL)")
        try db.run("CREATE INDEX IF NOT EXISTS history_i ON history(series,t)")
    }
    public struct Point: Equatable, Sendable { public let date: Date; public let value: Double
        public init(date: Date, value: Double) { self.date = date; self.value = value } }
    /// Keeps at most `limit` points per series.
    public func append(_ series: String, _ value: Double, at date: Date = .now, limit: Int = 5000) {
        _ = try? db.run("INSERT INTO history VALUES(?,?,?)", [.text(series), .real(date.timeIntervalSince1970), .real(value)])
        if Int.random(in: 0..<50) == 0 || limit < 200 {
            _ = try? db.run("DELETE FROM history WHERE series=? AND t < (SELECT t FROM history WHERE series=? ORDER BY t DESC LIMIT 1 OFFSET ?)",
                            [.text(series), .text(series), .int(Int64(limit - 1))])
        }
    }
    public func points(_ series: String, since: Date = .distantPast) -> [Point] {
        ((try? db.run("SELECT t,v FROM history WHERE series=? AND t>=? ORDER BY t", [.text(series), .real(since.timeIntervalSince1970)])) ?? [])
            .compactMap { r in guard let t = r["t"]?.double, let v = r["v"]?.double else { return nil }
                return Point(date: Date(timeIntervalSince1970: t), value: v) }
    }
    public func clear(_ series: String) { _ = try? db.run("DELETE FROM history WHERE series=?", [.text(series)]) }
}
