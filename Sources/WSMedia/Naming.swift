import Foundation

/// File names for everything this group writes.
enum Naming {
    static let tokens = ["{date}", "{time}", "{app}", "{type}", "{n}"]
    static func expand(_ template: String, app: String = "", type: String = "", number: Int = 1, date: Date = .now, zone: TimeZone = .current) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = zone
        func d(_ s: String) -> String { f.dateFormat = s; return f.string(from: date) }
        var s = template
        for (k, v) in [("{date}", d("yyyy-MM-dd")), ("{time}", d("HH.mm.ss")), ("{type}", type), ("{n}", String(number)), ("{app}", app)] { s = s.replacingOccurrences(of: k, with: v) }
        return clean(s)
    }
    /// Safe on APFS and FAT drives, never hidden, never a path.
    static func clean(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?*\"<>|").union(.controlCharacters).union(.newlines)
        var t = s.components(separatedBy: bad).joined(separator: "-").split(separator: " ").joined(separator: " ")
        while t.hasPrefix(".") { t.removeFirst() }
        while t.utf8.count > 200 { t.removeLast() }
        t = t.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? "Untitled" : t
    }
    /// First free name. Existing files are never replaced.
    static func unique(_ url: URL) -> URL {
        var u = url, n = 2
        while FileManager.default.fileExists(atPath: u.path) { u = url.deletingPathExtension().deletingLastPathComponent().appending(path: "\(url.deletingPathExtension().lastPathComponent) \(n)" + (url.pathExtension.isEmpty ? "" : ".\(url.pathExtension)")); n += 1 }
        return u
    }
    static func output(for input: URL, suffix: String, ext: String? = nil, folder: URL? = nil) -> URL {
        unique((folder ?? input.deletingLastPathComponent()).appending(path: input.deletingPathExtension().lastPathComponent + suffix + "." + (ext ?? input.pathExtension)))
    }
}
