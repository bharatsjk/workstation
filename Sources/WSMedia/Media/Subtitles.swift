import Foundation

/// External .srt and .vtt files.
struct Subtitles: Equatable, Sendable {
    struct Cue: Equatable, Sendable { var start: Double, end: Double, text: String }
    var cues: [Cue] = []

    init(_ text: String) {
        let lines = text.replacingOccurrences(of: "\u{FEFF}", with: "").replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            guard let (s, e) = Self.timing(lines[i]) else { i += 1; continue }
            var body: [String] = []; i += 1
            while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).isEmpty, Self.timing(lines[i]) == nil { body.append(Self.plain(lines[i])); i += 1 }
            let t = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if e > s, !t.isEmpty { cues.append(.init(start: s, end: e, text: t)) }
        }
        cues.sort { $0.start < $1.start }
    }
    /// Tries UTF-8, UTF-16 by its byte order mark, then Windows Latin.
    init(url: URL) throws {
        let d = try Data(contentsOf: url)
        guard let s = String(data: d, encoding: .utf8) ?? (d.starts(with: [0xFF, 0xFE]) || d.starts(with: [0xFE, 0xFF]) ? String(data: d, encoding: .utf16) : nil) ?? String(data: d, encoding: .windowsCP1252) else { throw CocoaError(.fileReadUnknownStringEncoding) }
        self.init(s)
    }
    static func timing(_ line: String) -> (Double, Double)? {
        let p = line.components(separatedBy: "-->"); guard p.count == 2, let a = seconds(p[0]), let b = seconds(p[1].trimmingCharacters(in: .whitespaces).components(separatedBy: .whitespaces)[0]) else { return nil }
        return (a, b)
    }
    static func seconds(_ s: String) -> Double? {
        let p = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".").split(separator: ":").map { Double($0) }
        guard (2...3).contains(p.count), !p.contains(nil) else { return nil }
        return p.reduce(0) { $0 * 60 + $1! }
    }
    private static func plain(_ s: String) -> String {
        s.replacingOccurrences(of: #"<[^>]+>|\{\\[^}]*\}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&").trimmingCharacters(in: .whitespaces)
    }
    /// Text on screen at a time. Overlapping cues stack.
    func text(at t: Double) -> String? {
        var lo = 0, hi = cues.count
        while lo < hi { let m = (lo + hi) / 2; if cues[m].start <= t { lo = m + 1 } else { hi = m } }
        let on = cues[..<lo].suffix(8).filter { $0.end > t }.map(\.text)
        return on.isEmpty ? nil : on.joined(separator: "\n")
    }
    /// A file beside the video with the same name, optionally with a language code.
    static func beside(_ video: URL) -> URL? {
        let base = video.deletingPathExtension().lastPathComponent
        let all = (try? FileManager.default.contentsOfDirectory(at: video.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
        return all.filter { ["srt", "vtt"].contains($0.pathExtension.lowercased()) && ($0.deletingPathExtension().lastPathComponent == base || $0.lastPathComponent.hasPrefix(base + ".")) }.min { $0.lastPathComponent.count < $1.lastPathComponent.count }
    }
}
