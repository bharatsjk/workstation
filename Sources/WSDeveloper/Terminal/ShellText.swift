import Foundation
import WSCore

/// Pure helpers around command lines. None of this executes anything.
enum ShellText {
    /// Splits like a shell would for plain words and quotes. No expansion, no operators.
    static func words(_ line: String) throws -> [String] {
        var out: [String] = [], cur = "", open = false, quote: Character?, escaped = false
        for c in line {
            if escaped { cur.append(c); escaped = false; open = true; continue }
            if c == "\\", quote != "'" { escaped = true; continue }
            if let q = quote { if c == q { quote = nil } else { cur.append(c) }; continue }
            if c == "\"" || c == "'" { quote = c; open = true } else if c.isWhitespace { if open || !cur.isEmpty { out.append(cur) }; cur = ""; open = false } else { cur.append(c) }
        }
        guard quote == nil, !escaped else { throw Problem("The command has an unfinished quote") }
        if open || !cur.isEmpty { out.append(cur) }
        return out
    }
    static func quoted(_ s: String) -> String { s.wholeMatch(of: #/[A-Za-z0-9_@%+=:,.\/-]+/#) != nil ? s : "'" + s.replacing("'", with: "'\\''") + "'" }

    enum Kind: Equatable { case command, argument, flag, string, variable, comment, op }
    struct Token: Equatable { let text: String, kind: Kind }
    /// Splits a line into colored runs. Joined, the runs always equal the input.
    static func tokens(_ line: String) -> [Token] {
        var out: [Token] = [], rest = Substring(line), expectCommand = true
        func take(_ n: Int, _ k: Kind) { out.append(Token(text: String(rest.prefix(n)), kind: k)); rest = rest.dropFirst(n) }
        while let c = rest.first {
            if c.isWhitespace { take(rest.prefix(while: \.isWhitespace).count, .argument); continue }
            if c == "#" { take(rest.count, .comment); break }
            if "|&;<>()".contains(c) { let n = rest.prefix { "|&;<>()".contains($0) }.count; take(n, .op); expectCommand = !"<>".contains(c); continue }
            if c == "\"" || c == "'" {
                var n = 1, esc = false
                for x in rest.dropFirst() { n += 1; if esc { esc = false } else if x == "\\", c == "\"" { esc = true } else if x == c { break } }
                take(n, .string); expectCommand = false; continue
            }
            if c == "$" { let n = rest.dropFirst().prefix { $0.isLetter || $0.isNumber || "_{}?@#".contains($0) }.count; take(n + 1, .variable); expectCommand = false; continue }
            let word = rest.prefix { !$0.isWhitespace && !"|&;<>()\"'$".contains($0) }
            if expectCommand, word.contains("=") { take(word.count, .variable); continue }
            take(word.count, expectCommand ? .command : word.hasPrefix("-") ? .flag : .argument); expectCommand = false
        }
        return out
    }

    /// Reads a zsh or bash history file. Newest first, without repeats.
    static func history(_ data: Data) -> [String] {
        // zsh stores some bytes as 0x83 followed by the byte with bit 5 flipped.
        var bytes: [UInt8] = [], meta = false
        for b in data { if meta { bytes.append(b ^ 32); meta = false } else if b == 0x83 { meta = true } else { bytes.append(b) } }
        var entries: [String] = [], joining = false
        for raw in String(decoding: bytes, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false) {
            var line = raw
            if !joining, let m = line.firstMatch(of: #/^: \d+:\d+;/#) { line = line[m.range.upperBound...] }
            let more = line.hasSuffix("\\"); if more { line = line.dropLast() }
            if joining { entries[entries.count - 1] += "\n" + line } else { entries.append(String(line)) }
            joining = more
        }
        var seen = Set<String>(); return entries.reversed().map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#1") && seen.insert($0).inserted }
    }
    static func search(_ query: String, in history: [String], limit: Int = 60) -> [String] {
        let terms = query.lowercased().split(separator: " "); guard !terms.isEmpty else { return Array(history.prefix(limit)) }
        return Array(history.lazy.filter { h in let l = h.lowercased(); return terms.allSatisfy { l.contains($0) } }.prefix(limit))
    }
    /// Whole-line suggestions from saved commands and history, then files for the last word.
    static func suggest(_ line: String, history: [String], saved: [String], directory: String?, limit: Int = 6) -> [String] {
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        var out = (saved + history).filter { $0.hasPrefix(line) && $0 != line }
        let last = line.split(separator: " ", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        if let directory, line.contains(" "), !last.hasPrefix("-") {
            let full = (last as NSString).expandingTildeInPath, base = full.hasPrefix("/") ? full : directory + "/" + full
            let folder = last.isEmpty || last.hasSuffix("/") ? base : (base as NSString).deletingLastPathComponent, stem = last.hasSuffix("/") ? "" : (last as NSString).lastPathComponent
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasPrefix(stem) && $0 != stem && (stem.hasPrefix(".") || !$0.hasPrefix(".")) }.sorted()
            out += names.prefix(limit).map { String(line.dropLast(stem.count)) + quoted($0) }
        }
        var seen = Set<String>(); return Array(out.filter { seen.insert($0).inserted }.prefix(limit))
    }
}

struct TerminalTheme: Identifiable, Hashable, Sendable {
    let id: String, name: String, background: UInt32, text: UInt32, cursor: UInt32, ansi: [UInt32]
    static let dark: [UInt32] = [0x2B2A28, 0xD9806C, 0x9DB38A, 0xD6B77A, 0x86A5C4, 0xBF97B8, 0x86B5AE, 0xD8D2C6, 0x77726A, 0xF0A18F, 0xB9CFA5, 0xECD198, 0xA6C2DE, 0xD7B3D1, 0xA6D1CA, 0xF7F2E8]
    static let light: [UInt32] = [0x2E2118, 0x97321E, 0x4A6529, 0x7D5A10, 0x2C5580, 0x7A3F70, 0x1F6660, 0x6E6255, 0x5A4C40, 0xAD4028, 0x55732F, 0x8A6516, 0x35649A, 0x8B4A80, 0x27766F, 0x3A2C20]
    static let all: [TerminalTheme] = [
        .init(id: "app", name: "Match the app", background: 0, text: 0, cursor: 0, ansi: []),
        .init(id: "noir", name: "Noir", background: 0x101010, text: 0xF2EDE3, cursor: 0xC6AD82, ansi: dark),
        .init(id: "heritage", name: "Heritage", background: 0x10332A, text: 0xF4ECD8, cursor: 0xD9BC7C, ansi: dark),
        .init(id: "bordeaux", name: "Bordeaux", background: 0x3E1920, text: 0xF2EDE3, cursor: 0xE0BF8A, ansi: dark),
        .init(id: "ivory", name: "Ivory", background: 0xF8F2E6, text: 0x2E2118, cursor: 0x7A5A34, ansi: light),
        .init(id: "classic", name: "Classic", background: 0x000000, text: 0xE5E5E5, cursor: 0xE5E5E5, ansi: [0x000000, 0xCD3131, 0x0DBC79, 0xE5E510, 0x3B8EEA, 0xBC3FBC, 0x11A8CD, 0xE5E5E5, 0x7F7F7F, 0xF14C4C, 0x23D18B, 0xF5F543, 0x6CB6FF, 0xD670D6, 0x29B8DB, 0xFFFFFF]),
    ]
    static func resolve(_ id: String, app: Palette) -> TerminalTheme {
        if id != "app", let t = all.first(where: { $0.id == id }) { return t }
        return .init(id: "app", name: "Match the app", background: app.raised, text: app.ink, cursor: app.accent, ansi: app.isLight ? light : dark)
    }
    /// 256-color cube and gray ramp beyond the 16 themed entries.
    func color(_ c: TermColor, standard: UInt32) -> UInt32 {
        switch c {
        case .standard: return standard
        case .rgb(let r, let g, let b): return UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b)
        case .indexed(let n) where n < 16: return ansi[Int(n)]
        case .indexed(let n) where n < 232: let i = Int(n) - 16, l = [0, 95, 135, 175, 215, 255]; return UInt32(l[i / 36] << 16 | l[i / 6 % 6] << 8 | l[i % 6])
        case .indexed(let n): let v = UInt32(8 + (Int(n) - 232) * 10); return v << 16 | v << 8 | v
        }
    }
}
