import AppKit
import CryptoKit
import Foundation
import WSCore

/// Text and value tools. Pure functions, no storage, no network.
enum DevTools {
    // MARK: JSON
    /// Reflows JSON without touching key order or number spelling.
    static func json(_ text: String, indent: Int? = 2) throws -> String {
        do { _ = try JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed) }
        catch let e as NSError {
            let why = (e.userInfo["NSDebugDescription"] as? String ?? "Not valid JSON"); let at = e.userInfo["NSJSONSerializationErrorIndex"] as? Int
            let place = at.map { i -> String in let head = Data(text.utf8).prefix(i), lines = head.split(separator: 10, omittingEmptySubsequences: false); return " Line \(lines.count), column \((lines.last?.count ?? 0) + 1)." } ?? ""
            throw Problem(why + place)
        }
        var out = "", depth = 0, quoted = false, escaped = false, chars = Array(text.unicodeScalars)[...]
        func newline() { if let indent { out += "\n" + String(repeating: " ", count: depth * indent) } }
        while let c = chars.popFirst() {
            if quoted { out.unicodeScalars.append(c); if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { quoted = false }; continue }
            switch c {
            case "\"": quoted = true; out += "\""
            case "{", "[":
                out.unicodeScalars.append(c); let rest = chars.drop { $0.properties.isWhitespace }
                if let n = rest.first, n == "}" || n == "]" { chars = rest.dropFirst(); out.unicodeScalars.append(n) } else { depth += 1; newline() }
            case "}", "]": depth -= 1; newline(); out.unicodeScalars.append(c)
            case ",": out += ","; newline()
            case ":": out += indent == nil ? ":" : ": "
            default: if !c.properties.isWhitespace { out.unicodeScalars.append(c) }
            }
        }
        return out
    }
    // MARK: Base64
    static func encode64(_ s: String, urlSafe: Bool = false) -> String {
        let b = Data(s.utf8).base64EncodedString(); return urlSafe ? b.replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "") : b
    }
    static func decode64(_ s: String) throws -> String {
        var t = s.filter { !$0.isWhitespace }.replacing("-", with: "+").replacing("_", with: "/"); while t.count % 4 != 0 { t += "=" }
        guard let d = Data(base64Encoded: t) else { throw Problem("This is not Base64") }
        guard let out = String(data: d, encoding: .utf8) else { throw Problem("Decoded to \(d.count) bytes that are not text") }
        return out
    }
    // MARK: Regex
    struct Match: Equatable, Sendable { let text: String, location: Int, groups: [String?] }
    /// Stops after half a second, so a runaway pattern cannot hang the app.
    static func matches(_ pattern: String, in text: String, ignoreCase: Bool = false, multiline: Bool = false, limit: Int = 500, budget: TimeInterval = 0.5) throws -> [Match] {
        var o: NSRegularExpression.Options = []; if ignoreCase { o.insert(.caseInsensitive) }; if multiline { o.insert(.anchorsMatchLines) }
        let re: NSRegularExpression
        do { re = try NSRegularExpression(pattern: pattern, options: o) } catch { throw Problem("This pattern is not valid") }
        let ns = text as NSString, end = Date.now.addingTimeInterval(budget); var out: [Match] = [], slow = false
        re.enumerateMatches(in: text, options: .reportProgress, range: NSRange(location: 0, length: ns.length)) { m, _, stop in
            if Date.now > end { slow = true; stop.pointee = true; return }
            guard let m else { return }
            out.append(Match(text: ns.substring(with: m.range), location: m.range.location, groups: (1..<max(1, m.numberOfRanges)).map { m.range(at: $0).location == NSNotFound ? nil : ns.substring(with: m.range(at: $0)) }))
            if out.count >= limit { stop.pointee = true }
        }
        if slow { throw Problem("This pattern takes too long on this text") }
        return out
    }
    // MARK: UUID
    static func uuids(_ n: Int, version7: Bool = false, now: Date = .now) -> [String] {
        (0..<min(max(n, 1), 1000)).map { _ in
            guard version7 else { return UUID().uuidString.lowercased() }
            var b = withUnsafeBytes(of: UUID().uuid) { Array($0) }; let ms = UInt64(now.timeIntervalSince1970 * 1000)
            for i in 0..<6 { b[i] = UInt8(truncatingIfNeeded: ms >> UInt64(40 - i * 8)) }
            b[6] = b[6] & 0x0F | 0x70; b[8] = b[8] & 0x3F | 0x80
            return b.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }.uuidString.lowercased()
        }
    }
    // MARK: Time
    /// Seconds, milliseconds, microseconds or nanoseconds since 1970, or an ISO 8601 date.
    static func date(_ s: String) throws -> Date {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if let n = Double(t) { let a = abs(n); return Date(timeIntervalSince1970: a >= 1e17 ? n / 1e9 : a >= 1e14 ? n / 1e6 : a >= 1e11 ? n / 1e3 : n) }
        let f = ISO8601DateFormatter()
        for o: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds], [.withFullDate]] { f.formatOptions = o; if let d = f.date(from: t) { return d } }
        throw Problem("Enter a number of seconds or milliseconds, or a date like 2026-12-29T09:30:00Z")
    }
    static func times(_ d: Date, zone: TimeZone = .current) -> [(String, String)] {
        let iso = ISO8601DateFormatter(), local = ISO8601DateFormatter(); local.timeZone = zone
        return [("Seconds", String(Int64(d.timeIntervalSince1970.rounded(.down)))), ("Milliseconds", String(Int64((d.timeIntervalSince1970 * 1000).rounded(.down)))), ("UTC", iso.string(from: d)), ("Local", local.string(from: d))]
    }
    // MARK: Color
    struct RGB: Equatable, Sendable { var r: Double, g: Double, b: Double
        var hex: String { String(format: "#%02X%02X%02X", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded())) }
        var value: UInt32 { UInt32((r * 255).rounded()) << 16 | UInt32((g * 255).rounded()) << 8 | UInt32((b * 255).rounded()) }
        var hsl: (h: Double, s: Double, l: Double) {
            let hi = max(r, g, b), lo = min(r, g, b), l = (hi + lo) / 2, d = hi - lo; guard d > 0 else { return (0, 0, l) }
            let h = hi == r ? ((g - b) / d).truncatingRemainder(dividingBy: 6) : hi == g ? (b - r) / d + 2 : (r - g) / d + 4
            return ((h * 60 + 360).truncatingRemainder(dividingBy: 360), d / (1 - abs(2 * l - 1)), l)
        }
        var formats: [(String, String)] {
            let c = hsl; return [("Hex", hex), ("RGB", "rgb(\(Int((r * 255).rounded())), \(Int((g * 255).rounded())), \(Int((b * 255).rounded())))"), ("HSL", "hsl(\(Int(c.h.rounded())), \(Int((c.s * 100).rounded()))%, \(Int((c.l * 100).rounded()))%)"),
                ("SwiftUI", String(format: "Color(red: %.3f, green: %.3f, blue: %.3f)", r, g, b))]
        }
    }
    static func color(_ s: String) throws -> RGB {
        var h = s.trimmingCharacters(in: .whitespaces); if h.hasPrefix("#") { h.removeFirst() }
        if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        if h.count == 6, let v = UInt32(h, radix: 16) { return RGB(r: Double(v >> 16) / 255, g: Double(v >> 8 & 255) / 255, b: Double(v & 255) / 255) }
        let n = s.matches(of: #/\d+(\.\d+)?/#).compactMap { Double($0.0) }
        if s.lowercased().hasPrefix("rgb"), n.count >= 3, n.prefix(3).allSatisfy({ $0 <= 255 }) { return RGB(r: n[0] / 255, g: n[1] / 255, b: n[2] / 255) }
        throw Problem("Enter a color like #C6AD82 or rgb(198, 173, 130)")
    }
    // MARK: Hash
    static func sha256(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined() }

    // MARK: Markdown
    enum Markdown: Equatable { case heading(Int, String), paragraph(String), item(Int, String, String), code(String, String), quote(String), rule, table([[String]]) }
    static func markdown(_ text: String) -> [Markdown] {
        var out: [Markdown] = [], para: [String] = [], lines = text.replacing("\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)[...]
        func flush() { if !para.isEmpty { out.append(.paragraph(para.joined(separator: " "))); para = [] } }
        func cells(_ l: String) -> [String] { l.trimmingCharacters(in: .init(charactersIn: "| ")).split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) } }
        while let l = lines.popFirst() {
            let t = l.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") {
                flush(); var body: [String] = []; while let c = lines.popFirst(), !c.trimmingCharacters(in: .whitespaces).hasPrefix("```") { body.append(c) }
                out.append(.code(String(t.dropFirst(3)), body.joined(separator: "\n")))
            } else if t.isEmpty { flush() }
            else if let m = t.wholeMatch(of: #/(#{1,6})\s+(.*?)\s*#*/#) { flush(); out.append(.heading(m.1.count, String(m.2))) }
            else if t.wholeMatch(of: #/(-\s*){3,}|(\*\s*){3,}|(_\s*){3,}/#) != nil { flush(); out.append(.rule) }
            else if let m = l.wholeMatch(of: #/(\s*)([-*+]|\d+[.)])\s+(.*)/#) { flush(); out.append(.item(m.1.count / 2, m.2.first!.isNumber ? String(m.2) : "•", String(m.3))) }
            else if t.hasPrefix(">") { flush(); let q = String(t.drop { $0 == ">" || $0 == " " }); if case .quote(let p) = out.last { out[out.count - 1] = .quote(p + " " + q) } else { out.append(.quote(q)) } }
            else if t.contains("|"), let next = lines.first, next.contains("-"), next.allSatisfy({ "|-: ".contains($0) }) {
                flush(); lines.removeFirst(); var rows = [cells(t)]; while let r = lines.first, r.contains("|") { rows.append(cells(r)); lines.removeFirst() }; out.append(.table(rows))
            } else { para.append(t) }
        }
        flush(); return out
    }
}

/// Request tester. Nothing leaves the Mac until Send.
struct APIRequest: Codable, Hashable, Identifiable, Sendable {
    var id = UUID().uuidString
    var name = ""
    var method = "GET"
    var url = ""
    var headers = ""
    var body = ""
    static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD"]
    /// Credentials are dropped before a request is saved.
    var withoutSecrets: APIRequest {
        var r = self; r.headers = headers.split(separator: "\n").filter { l in !["authorization", "cookie", "api-key", "x-api-key", "x-auth-token"].contains(l.split(separator: ":").first.map { $0.lowercased().trimmingCharacters(in: .whitespaces) } ?? "") }.joined(separator: "\n"); return r
    }
    func build() throws -> URLRequest {
        guard let u = URL(string: url.trimmingCharacters(in: .whitespaces)), ["http", "https"].contains(u.scheme?.lowercased()), u.host() != nil else { throw Problem("Enter a full address that starts with http or https") }
        var r = URLRequest(url: u, timeoutInterval: 30); r.httpMethod = method
        for l in headers.split(separator: "\n") {
            guard let c = l.firstIndex(of: ":") else { throw Problem("Header “\(l.prefix(40))” needs a colon") }
            r.addValue(l[l.index(after: c)...].trimmingCharacters(in: .whitespaces), forHTTPHeaderField: l[..<c].trimmingCharacters(in: .whitespaces))
        }
        if !body.isEmpty, method != "GET", method != "HEAD" { r.httpBody = Data(body.utf8) }
        return r
    }
    struct Reply: Sendable { let status: Int, headers: [(String, String)], body: String, bytes: Int, seconds: Double }
    func send() async throws -> Reply {
        let r = try build(), c = URLSessionConfiguration.ephemeral; c.httpCookieStorage = nil; c.urlCache = nil
        let session = URLSession(configuration: c); defer { session.finishTasksAndInvalidate() }
        let start = ContinuousClock.now
        let (data, response) = try await session.data(for: r)
        let took = start.duration(to: .now), http = response as? HTTPURLResponse
        let text = String(data: data.prefix(2_000_000), encoding: .utf8) ?? "\(data.count) bytes that are not text"
        return Reply(status: http?.statusCode ?? 0, headers: (http?.allHeaderFields ?? [:]).map { ("\($0.key)", "\($0.value)") }.sorted { $0.0 < $1.0 }, body: (try? DevTools.json(text)) ?? text, bytes: data.count,
                     seconds: Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18)
    }
}
