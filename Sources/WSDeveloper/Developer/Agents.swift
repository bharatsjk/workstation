import Foundation
import WSCore

/// Coding agent sessions, from file names, sizes and dates. Conversation text is never read here.
struct AgentSession: Identifiable, Hashable, Sendable { let id: String, folder: String, file: URL, bytes: Int64, modified: Date
    func isActive(now: Date = .now) -> Bool { now.timeIntervalSince(modified) < 120 }
}
enum AgentSessions {
    static func list(root: URL, limit: Int = 200) -> [AgentSession] {
        let fm = FileManager.default, keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        return ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []).flatMap { dir in
            ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? []).filter { $0.pathExtension == "jsonl" }.compactMap { f -> AgentSession? in
                guard let v = try? f.resourceValues(forKeys: Set(keys)), let d = v.contentModificationDate else { return nil }
                return AgentSession(id: f.deletingPathExtension().lastPathComponent, folder: dir.lastPathComponent, file: f, bytes: Int64(v.fileSize ?? 0), modified: d)
            }
        }.sorted { $0.modified > $1.modified }.prefix(limit).map { $0 }
    }
    /// Claude Code names a project's folder after its path.
    static func folder(for path: String) -> String { String(path.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }) }

    struct Usage: Equatable, Sendable { var input = 0, output = 0, cacheRead = 0, cacheWrite = 0, replies = 0, cost: Double?
        var total: Int { input + output + cacheRead + cacheWrite }
    }
    /// Decodes counters only. Message text is skipped by the decoder and never kept.
    /// A reply that was written in several lines is counted once.
    static func usage(_ file: URL, limit: Int = 200_000_000) throws -> [String: Usage] {
        struct Line: Decodable { struct Message: Decodable { let id: String?, model: String?, usage: Counts? }; struct Counts: Decodable { let input_tokens: Int?, output_tokens: Int?, cache_read_input_tokens: Int?, cache_creation_input_tokens: Int? }
            let message: Message?, costUSD: Double? }
        let data = try Data(contentsOf: file, options: .mappedIfSafe); guard data.count <= limit else { throw Problem("This session is too large to count") }
        var last: [String: (String, Line)] = [:], n = 0
        for l in data.split(separator: 10) where l.range(of: Data("\"usage\"".utf8)) != nil {
            guard let x = try? JSONDecoder().decode(Line.self, from: l), let m = x.message, m.usage != nil else { continue }
            n += 1; last[m.id ?? "line-\(n)"] = (m.model ?? "Unknown model", x)
        }
        return last.values.reduce(into: [:]) { out, e in
            var u = out[e.0] ?? Usage(); let c = e.1.message!.usage!
            u.input += c.input_tokens ?? 0; u.output += c.output_tokens ?? 0; u.cacheRead += c.cache_read_input_tokens ?? 0; u.cacheWrite += c.cache_creation_input_tokens ?? 0; u.replies += 1
            // Only a cost the tool itself recorded. No price list, no estimate.
            if let d = e.1.costUSD { u.cost = (u.cost ?? 0) + d }
            out[e.0] = u
        }
    }

    struct Running: Identifiable, Hashable, Sendable { var id: Int32 { pid }; let pid: Int32, elapsed: String, name: String }
    static func parseProcesses(_ out: String) -> [Running] {
        out.split(separator: "\n").compactMap { l in
            let f = l.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true); guard f.count == 3, let pid = Int32(f[0]) else { return nil }
            let name = (f[2].trimmingCharacters(in: .whitespaces) as NSString).lastPathComponent
            return ["claude", "codex"].contains(name) ? Running(pid: pid, elapsed: String(f[1]), name: name) : nil
        }
    }
    static func processes() async throws -> [Running] { parseProcesses(try await Tool.run("/bin/ps", ["-xo", "pid=,etime=,comm="], timeout: 5).out) }
}

struct Prompt: Codable, Identifiable, Hashable, Sendable { var id = UUID().uuidString; var title: String, body: String
    var blanks: [String] { var seen = Set<String>(); return body.matches(of: #/\{\{\s*([A-Za-z_][A-Za-z0-9_]*)\s*\}\}/#).map { String($0.1) }.filter { seen.insert($0).inserted } }
    func filled(_ v: [String: String]) -> String { WorkflowRunner.expand(body, v) }
}
struct DevTask: Codable, Identifiable, Hashable, Sendable { var id = UUID().uuidString; var project: String, title: String, done = false, created = Date.now }

/// CLAUDE.md and AGENTS.md in a project folder.
struct Instructions: Sendable {
    static let names = ["CLAUDE.md", "AGENTS.md"]
    let project: URL
    func read(_ name: String) throws -> String? {
        let u = project.appending(path: name); guard FileManager.default.fileExists(atPath: u.path) else { return nil }
        return try String(contentsOf: u, encoding: .utf8)
    }
    /// Keeps the previous version in `backups` before writing.
    func write(_ name: String, _ text: String, backups: URL) throws {
        guard Self.names.contains(name) else { throw Problem("Only CLAUDE.md and AGENTS.md can be edited here") }
        let u = project.appending(path: name)
        if let old = try read(name) {
            guard old != text else { return }
            try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
            try old.write(to: backups.appending(path: "\(project.lastPathComponent)-\(Int(Date.now.timeIntervalSince1970 * 1000))-\(name)"), atomically: true, encoding: .utf8)
        }
        try text.write(to: u, atomically: true, encoding: .utf8)
    }
}
