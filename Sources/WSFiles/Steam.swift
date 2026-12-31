import Foundation
import WSCore

/// Valve's KeyValues text format. Order is kept.
public indirect enum VDF: Equatable, Sendable {
    case text(String), object([Pair])
    public struct Pair: Equatable, Sendable { public let key: String, value: VDF }
    public var string: String? { if case .text(let s) = self { s } else { nil } }
    public var pairs: [Pair] { if case .object(let p) = self { p } else { [] } }
    public subscript(_ key: String) -> VDF? { pairs.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value }

    public static func parse(_ text: String) throws -> VDF {
        enum Token: Equatable { case word(String), open, close }
        var tokens: [Token] = [], i = text.unicodeScalars.startIndex; let s = text.unicodeScalars, end = s.endIndex
        while i < end {
            let c = s[i]
            if CharacterSet.whitespacesAndNewlines.contains(c) || c == "\u{FEFF}" { i = s.index(after: i) }
            else if c == "/", s.index(after: i) < end, s[s.index(after: i)] == "/" { while i < end, s[i] != "\n" { i = s.index(after: i) } }
            else if c == "{" { tokens.append(.open); i = s.index(after: i) }
            else if c == "}" { tokens.append(.close); i = s.index(after: i) }
            else if c == "\"" {
                var w = String.UnicodeScalarView(); i = s.index(after: i)
                while true {
                    guard i < end else { throw Problem("The Steam file ends inside a quoted value") }
                    if s[i] == "\"" { i = s.index(after: i); break }
                    if s[i] == "\\", s.index(after: i) < end { i = s.index(after: i); w.append(s[i] == "n" ? "\n" : s[i] == "t" ? "\t" : s[i]) } else { w.append(s[i]) }
                    i = s.index(after: i)
                }
                tokens.append(.word(String(w)))
            } else {
                var w = String.UnicodeScalarView()
                while i < end, !CharacterSet.whitespacesAndNewlines.contains(s[i]), !["{", "}", "\""].contains(s[i]) { w.append(s[i]); i = s.index(after: i) }
                tokens.append(.word(String(w)))
            }
        }
        var at = 0
        func object(_ nested: Bool, _ depth: Int) throws -> VDF {
            guard depth < 64 else { throw Problem("The Steam file is nested too deeply") }
            var out: [Pair] = []
            while at < tokens.count {
                switch tokens[at] {
                case .close: guard nested else { throw Problem("The Steam file has an unexpected }") }; at += 1; return .object(out)
                case .open: throw Problem("The Steam file has a { without a name")
                case .word(let key):
                    at += 1; guard at < tokens.count else { throw Problem("“\(key)” has no value in the Steam file") }
                    switch tokens[at] {
                    case .word(let v): at += 1; out.append(.init(key: key, value: .text(v)))
                    case .open: at += 1; out.append(.init(key: key, value: try object(true, depth + 1)))
                    case .close: throw Problem("“\(key)” has no value in the Steam file")
                    }
                }
            }
            guard !nested else { throw Problem("The Steam file is missing a }") }
            return .object(out)
        }
        return try object(false, 0)
    }
    static func quoted(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
}

/// Finds Steam libraries whose recorded path is gone, and the same library on a renamed drive.
/// `run` only reads. `repair` is a separate, explicit step.
public enum SteamLibraryCheck {
    public struct Library: Identifiable, Equatable, Sendable {
        public var id: String { path }
        public let path: String, contentID: String?, appIDs: [String]; public var isPresent: Bool
    }
    public struct Match: Identifiable, Equatable, Sendable {
        public var id: String { old + "→" + new }
        public let old: String, new: String, volume: Volume, apps: [String], missingApps: [String], evidence: [String]
    }
    public struct Report: Equatable, Sendable {
        public let files: [URL], libraries: [Library], matches: [Match]
        /// Missing and not found anywhere. Reconnect the drive.
        public let unresolved: [Library]
        public var missing: [Library] { libraries.filter { !$0.isPresent } }
        public var summary: String {
            if libraries.isEmpty { return "Steam lists no libraries" }
            if missing.isEmpty { return "All \(libraries.count) Steam libraries are where Steam expects them" }
            if let m = matches.first { return "Steam looks in “\(m.old)”. The library is now in “\(m.new)”." }
            return "Steam looks in “\(missing[0].path)”, which is not there. Connect that drive."
        }
    }

    public static func parse(_ text: String) throws -> [Library] {
        guard let root = try VDF.parse(text)["libraryfolders"] else { throw Problem("This is not a Steam library list") }
        return root.pairs.filter { Int($0.key) != nil }.compactMap { p in
            // Old Steam versions stored the path directly.
            if let s = p.value.string { return Library(path: s, contentID: nil, appIDs: [], isPresent: false) }
            guard let path = p.value["path"]?.string else { return nil }
            return Library(path: path, contentID: p.value["contentid"]?.string, appIDs: p.value["apps"]?.pairs.map(\.key) ?? [], isPresent: false)
        }
    }
    /// The copies of the list inside a Steam folder, current one first.
    public static func files(in steam: URL) -> [URL] { ["config/libraryfolders.vdf", "steamapps/libraryfolders.vdf"].map { steam.appending(path: $0) }.filter(Files.exists) }
    public static func manifests(in library: String) -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: library + "/steamapps")) ?? []
        return Set(names.compactMap { $0.hasPrefix("appmanifest_") && $0.hasSuffix(".acf") ? String($0.dropFirst(12).dropLast(4)) : nil })
    }
    static func contentID(of library: String) -> String? {
        (try? String(contentsOfFile: library + "/libraryfolder.vdf", encoding: .utf8)).flatMap { try? VDF.parse($0) }?["libraryfolder"]?["contentid"]?.string
    }

    /// `known` maps an old library path to the UUID of the volume it was last seen on.
    public static func run(files: [URL], volumes: [Volume], known: [String: String] = [:]) throws -> Report {
        guard let file = files.first else { throw Problem("Steam’s library list was not found. Steam may not be installed.") }
        var libs = try parse(try String(contentsOf: file, encoding: .utf8))
        for i in libs.indices { libs[i].isPresent = FileManager.default.fileExists(atPath: libs[i].path + "/steamapps") }
        let taken = Set(libs.filter(\.isPresent).map(\.path))
        var matches: [Match] = [], unresolved: [Library] = []
        for lib in libs where !lib.isPresent {
            var found: [(Match, Int)] = []
            for v in volumes where !v.isReadOnly {
                var candidates = [String](), base = v.path == "/" ? "" : v.path
                if base.hasSuffix("/") { base.removeLast() }
                // The same folder below a drive with another name, then any library at the top of the drive.
                let parent = (v.path as NSString).deletingLastPathComponent
                if v.path != "/", lib.path.hasPrefix(parent + "/") {
                    let rest = lib.path.dropFirst(parent.count + 1).split(separator: "/", maxSplits: 1)
                    candidates.append(rest.count > 1 ? base + "/" + rest[1] : base)
                }
                if v.path != "/" { candidates += ((try? FileManager.default.contentsOfDirectory(atPath: base)) ?? []).filter { !$0.hasPrefix(".") }.sorted().map { base + "/" + $0 } }
                for c in candidates where !taken.contains(c) && !found.contains(where: { $0.0.new == c }) && FileManager.default.fileExists(atPath: c + "/steamapps") {
                    let here = manifests(in: c), shared = lib.appIDs.filter(here.contains)
                    let sameVolume = known[lib.path] == v.id, sameContent = lib.contentID != nil && contentID(of: c) == lib.contentID
                    var evidence: [String] = []
                    if sameContent { evidence.append("Same Steam library ID") }
                    if sameVolume { evidence.append("Same drive, recognised by its volume ID") }
                    if !shared.isEmpty { evidence.append("\(shared.count) of \(lib.appIDs.count) listed games found") }
                    // A folder that merely looks like a library is not enough.
                    guard !evidence.isEmpty else { continue }
                    found.append((Match(old: lib.path, new: c, volume: v, apps: shared, missingApps: lib.appIDs.filter { !here.contains($0) }, evidence: evidence),
                                  (sameContent ? 10_000 : 0) + (sameVolume ? 5_000 : 0) + shared.count))
                }
            }
            found.sort { $0.1 > $1.1 }
            // Two equally good answers means a person has to look.
            if let best = found.first, found.count == 1 || best.1 > found[1].1 { matches.append(best.0) } else { unresolved.append(lib) }
        }
        return Report(files: files, libraries: libs, matches: matches, unresolved: unresolved)
    }

    public static func preview(_ m: Match, files: [URL], backups: URL, names: [String: String] = [:]) -> CommandPreview {
        let games = m.apps.prefix(4).map { names[$0] ?? "App \($0)" }.joined(separator: ", ")
        return CommandPreview("Point Steam at “\(m.volume.name)”?", changes: [
            Change("Steam library path", from: m.old, to: m.new),
            Change("Backup, written first", to: backups.path),
        ] + (games.isEmpty ? [] : [Change("Games found there", to: games)]) + [Change("Evidence", to: m.evidence.joined(separator: ". "))],
            warning: m.missingApps.isEmpty ? nil : "\(m.missingApps.count) games Steam lists were not found there. Steam will show them as not installed.", confirmLabel: "Back up and repair")
    }

    /// Changes one quoted path in each list and nothing else. Returns the backups.
    public static func repair(_ m: Match, files: [URL], backups: URL, steamIsRunning: Bool) throws -> [URL] {
        guard !steamIsRunning else { throw Problem("Quit Steam first. It rewrites this file when it closes, which would undo the repair.") }
        guard FileManager.default.fileExists(atPath: m.new + "/steamapps") else { throw Problem("The library is no longer at “\(m.new)”. Check again.") }
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        let stamp = Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.omitted))
        var saved: [(URL, URL)] = [], changed = 0
        do {
            for f in files {
                let text = try String(contentsOf: f, encoding: .utf8), before = try parse(text)
                guard before.contains(where: { $0.path == m.old }) else { continue }
                let backup = Files.unused(backups.appending(path: "\(f.deletingLastPathComponent().lastPathComponent)-libraryfolders-\(stamp).vdf"))
                try FileManager.default.copyItem(at: f, to: backup)
                guard try Files.sha256(f) == Files.sha256(backup) else { throw Problem("The backup could not be verified, so nothing was changed") }
                saved.append((f, backup))
                let old = NSRegularExpression.escapedPattern(for: VDF.quoted(m.old))
                let re = try NSRegularExpression(pattern: "(\"(?:path|\\d+)\"\\s+)" + old, options: .caseInsensitive)
                let new = re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1" + NSRegularExpression.escapedTemplate(for: VDF.quoted(m.new)))
                let after = try parse(new)
                guard after.map(\.path) == before.map({ $0.path == m.old ? m.new : $0.path }), after.map(\.appIDs) == before.map(\.appIDs) else { throw Problem("The edited file would not match the original, so nothing was changed") }
                try Data(new.utf8).write(to: f, options: .atomic); changed += 1
            }
        } catch {
            for (f, b) in saved { if let d = try? Data(contentsOf: b) { try? d.write(to: f, options: .atomic) } }
            throw error
        }
        guard changed > 0 else { throw Problem("Steam’s list no longer contains the old path. Check again.") }
        return saved.map(\.1)
    }
}

/// Disposable Steam folders for tests and demonstrations. Everything lives under `root`.
public struct SteamFixture: Sendable {
    public let root: URL, volumeID = "FIXTURE-GAMES-VOLUME"
    public private(set) var volumeName: String
    public var steam: URL { root.appending(path: "Steam") }
    public var volumesRoot: URL { root.appending(path: "Volumes") }
    public var library: URL { volumesRoot.appending(path: volumeName).appending(path: "SteamLibrary") }
    public var volumes: [Volume] {
        [Volume(id: "FIXTURE-STARTUP", name: "Macintosh HD", path: "/", total: 512_000_000_000, free: 174_000_000_000, isInternal: true, isEjectable: false),
         Volume(id: volumeID, name: volumeName, path: volumesRoot.appending(path: volumeName).path, total: 1_000_000_000_000, free: 640_000_000_000)]
    }
    /// Writes a Steam folder that expects its games on “Games SSD”.
    public init(at root: URL) throws {
        self.root = root; volumeName = "Games SSD"
        let fm = FileManager.default
        for d in [steam.appending(path: "config"), steam.appending(path: "steamapps"), library.appending(path: "steamapps/common/Half-Life 2"), library.appending(path: "steamapps/common/Portal 2")] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        func write(_ s: String, _ u: URL) throws { try Data(s.utf8).write(to: u) }
        let list = """
        "libraryfolders"
        {
        \t"0"
        \t{
        \t\t"path"\t\t\(VDF.quoted(steam.path))
        \t\t"label"\t\t""
        \t\t"contentid"\t\t"1111111111111111111"
        \t\t"apps"
        \t\t{
        \t\t\t"228980"\t\t"1048576"
        \t\t}
        \t}
        \t"1"
        \t{
        \t\t"path"\t\t\(VDF.quoted(library.path))
        \t\t"label"\t\t""
        \t\t"contentid"\t\t"2222222222222222222"
        \t\t"apps"
        \t\t{
        \t\t\t"220"\t\t"42000000000"
        \t\t\t"620"\t\t"12884901888"
        \t\t}
        \t}
        }

        """
        try write(list, steam.appending(path: "config/libraryfolders.vdf")); try write(list, steam.appending(path: "steamapps/libraryfolders.vdf"))
        try write(Self.manifest("228980", "Steamworks Common Redistributables", "Steamworks Shared", 1_048_576), steam.appending(path: "steamapps/appmanifest_228980.acf"))
        try write(Self.manifest("220", "Half-Life 2", "Half-Life 2", 42_000_000_000), library.appending(path: "steamapps/appmanifest_220.acf"))
        try write(Self.manifest("620", "Portal 2", "Portal 2", 12_884_901_888), library.appending(path: "steamapps/appmanifest_620.acf"))
        try write("\"libraryfolder\"\n{\n\t\"contentid\"\t\t\"2222222222222222222\"\n\t\"label\"\t\t\"\"\n}\n", library.appending(path: "libraryfolder.vdf"))
    }
    static func manifest(_ id: String, _ name: String, _ dir: String, _ size: Int64) -> String {
        "\"AppState\"\n{\n\t\"appid\"\t\t\"\(id)\"\n\t\"name\"\t\t\"\(name)\"\n\t\"StateFlags\"\t\t\"4\"\n\t\"installdir\"\t\t\"\(dir)\"\n\t\"SizeOnDisk\"\t\t\"\(size)\"\n}\n"
    }
    /// Same drive, new name. Steam's list still holds the old path.
    public mutating func renameVolume(to name: String) throws {
        try FileManager.default.moveItem(at: volumesRoot.appending(path: volumeName), to: volumesRoot.appending(path: name)); volumeName = name
    }
}
