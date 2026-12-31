import AppKit
import CryptoKit
import CoreServices
import UniformTypeIdentifiers
import WSCore

/// Deleting always means Trash. Isolated suites and tests use a folder they own instead.
public struct Bin: Sendable {
    let move: @Sendable (URL) throws -> URL
    public static let system = Bin { url in
        var out: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &out)
        return out as URL? ?? url
    }
    public static func folder(_ dir: URL) -> Bin {
        Bin { url in
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let to = Files.unused(dir.appending(path: url.lastPathComponent))
            try FileManager.default.moveItem(at: url, to: to); return to
        }
    }
    @MainActor static func of(_ suite: Suite) -> Bin { suite.isIsolated ? .folder(suite.dataDirectory.appending(path: "Trash")) : .system }
}

public struct Move: Codable, Hashable, Sendable {
    public var from: String, to: String
    public init(_ from: URL, _ to: URL) { self.from = from.path; self.to = to.path }
}

public enum Files {
    static let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey, .isVolumeKey, .fileSizeKey, .totalFileAllocatedSizeKey,
                                            .contentModificationDateKey, .creationDateKey, .addedToDirectoryDateKey, .contentTypeKey, .tagNamesKey, .fileResourceIdentifierKey]
    /// Data belonging to other apps. Reading it brings up a system prompt, so scans leave it out and say so.
    static let guarded = ["/Library/Containers", "/Library/Group Containers"]

    /// Every regular file below `root`. Never follows links or crosses into another volume.
    public static func regular(in root: URL, hidden: Bool = false) throws -> [(url: URL, values: URLResourceValues)] {
        var out: [(URL, URLResourceValues)] = []
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: hidden ? [] : [.skipsHiddenFiles], errorHandler: { _, _ in true })
        else { throw Problem("“\(root.lastPathComponent)” cannot be read") }
        for case let u as URL in e {
            try Task.checkCancellation()
            guard let v = try? u.resourceValues(forKeys: keys) else { continue }
            if v.isDirectory == true, v.isVolume == true || guarded.contains(where: u.path.hasSuffix) { e.skipDescendants(); continue }
            if v.isRegularFile == true { out.append((u, v)) }
        }
        return out
    }
    /// Like `regular`, for copies that are trusted afterward. Throws instead of skipping anything that would be left behind.
    static func complete(in root: URL) throws -> (files: [(url: URL, values: URLResourceValues)], links: [URL]) {
        var out: [(URL, URLResourceValues)] = [], links: [URL] = [], bad: URL?
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { u, _ in bad = u; return false })
        else { throw Problem("“\(root.lastPathComponent)” cannot be read") }
        for case let u as URL in e {
            try Task.checkCancellation()
            let v = try u.resourceValues(forKeys: keys)
            if v.isSymbolicLink == true { links.append(u) }
            else if v.isDirectory == true {
                if v.isVolume == true { throw Problem("“\(u.lastPathComponent)” is another drive inside this folder. Choose a folder without it.") }
                if guarded.contains(where: u.path.hasSuffix) { throw Problem("“\(relative(u, to: root))” holds other apps’ data, which macOS protects. Choose a folder without it.") }
            } else if v.isRegularFile == true { out.append((u, v)) }
            else { throw Problem("“\(relative(u, to: root))” is a special file and cannot be copied") }
        }
        if let bad { throw Problem("“\(bad.lastPathComponent)” cannot be read, so the folder cannot be checked in full") }
        return (out, links)
    }
    public static func size(of url: URL) -> Int64 {
        guard let v = try? url.resourceValues(forKeys: keys) else { return 0 }
        guard v.isDirectory == true else { return Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0) }
        return ((try? regular(in: url, hidden: true)) ?? []).reduce(0) { $0 + Int64($1.values.totalFileAllocatedSize ?? $1.values.fileSize ?? 0) }
    }
    public static func relative(_ url: URL, to root: URL) -> String {
        let r = canonical(root), p = canonical(url)
        return p.hasPrefix(r + "/") ? String(p.dropFirst(r.count + 1)) : p
    }
    /// /tmp and /private/tmp are one place. Enumerators and callers disagree on which to use.
    static func canonical(_ url: URL) -> String {
        let p = url.standardizedFileURL.path
        return ["/var/", "/tmp/", "/etc/"].contains(where: p.hasPrefix) ? "/private" + p : p
    }
    /// True when `url` is `root` or inside it, with links resolved.
    public static func isInside(_ url: URL, _ root: URL) -> Bool {
        let a = canonical(url.resolvingSymlinksInPath()), b = canonical(root.resolvingSymlinksInPath())
        return a == b || a.hasPrefix(b == "/" ? "/" : b + "/")
    }
    public static func exists(_ url: URL) -> Bool { (try? url.checkResourceIsReachable()) == true }
    /// First free name: “a.txt”, “a 2.txt”, “a 3.txt”.
    public static func unused(_ url: URL) -> URL {
        guard (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil else { return url }
        let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension, dir = url.deletingLastPathComponent()
        for n in 2... {
            let u = dir.appending(path: "\(base) \(n)" + (ext.isEmpty ? "" : "." + ext))
            if (try? FileManager.default.attributesOfItem(atPath: u.path)) == nil { return u }
        }
        return url
    }
    /// Splits the newline-separated list a command receives.
    static func list(_ s: String?) -> [URL] {
        (s ?? "").split(whereSeparator: \.isNewline).map { url(String($0)) }
    }
    static func url(_ s: String?) -> URL { URL(filePath: ((s ?? "").trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath) }
    static func existing(_ s: String?) throws -> URL {
        let u = url(s); guard exists(u) else { throw Problem("“\(u.lastPathComponent)” is not there. The drive may be disconnected.") }
        return u
    }

    /// Moves files as one step: refuses to overwrite, and puts everything back if any move fails.
    @discardableResult
    public static func apply(_ moves: [Move]) throws -> [Move] {
        let fm = FileManager.default, moves = moves.filter { $0.from != $0.to }
        let sources = Set(moves.map { $0.from.lowercased() })
        var seen: Set<String> = []
        for m in moves {
            guard seen.insert(m.to.lowercased()).inserted else { throw Problem("Two files would both be named “\((m.to as NSString).lastPathComponent)”") }
            guard !fm.fileExists(atPath: m.to) || sources.contains(m.to.lowercased()) else { throw Problem("“\((m.to as NSString).lastPathComponent)” already exists") }
        }
        // Park first, so swaps and case-only renames work.
        var done: [(String, String)] = []
        do {
            var parked: [(String, String)] = []
            for m in moves {
                let p = ((m.from as NSString).deletingLastPathComponent as NSString).appendingPathComponent(".ws-" + UUID().uuidString)
                try fm.moveItem(atPath: m.from, toPath: p); done.append((m.from, p)); parked.append((p, m.to))
            }
            for (p, to) in parked {
                try fm.createDirectory(atPath: (to as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try fm.moveItem(atPath: p, toPath: to); done.append((p, to))
            }
        } catch { for (a, b) in done.reversed() { try? fm.moveItem(atPath: b, toPath: a) }; throw error }
        return moves
    }
    public static func undo(_ moves: [Move]) throws { try apply(moves.map { Move(URL(filePath: $0.to), URL(filePath: $0.from)) }) }

    static func hexHash<H: HashFunction>(_ url: URL, _ type: H.Type, limit: Int? = nil) throws -> String {
        let f = try FileHandle(forReadingFrom: url); defer { try? f.close() }
        var h = H(), left = limit ?? .max
        while left > 0, let d = try f.read(upToCount: min(1 << 20, left)), !d.isEmpty { try Task.checkCancellation(); h.update(data: d); left -= d.count }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }
    static func sha256(_ url: URL) throws -> String { try hexHash(url, SHA256.self) }
}

public enum Checksum: String, CaseIterable, Sendable {
    case sha256 = "SHA-256", sha512 = "SHA-512", sha1 = "SHA-1", md5 = "MD5"
    public func of(_ url: URL) async throws -> String {
        switch self {
        case .sha256: try Files.hexHash(url, SHA256.self); case .sha512: try Files.hexHash(url, SHA512.self)
        case .sha1: try Files.hexHash(url, Insecure.SHA1.self); case .md5: try Files.hexHash(url, Insecure.MD5.self)
        }
    }
}

/// FSEvents. No polling, nothing held after `stop`.
public final class FolderWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let onChange: @MainActor ([String]) -> Void
    public init?(_ folders: [URL], latency: Double = 1, onChange: @escaping @MainActor ([String]) -> Void) {
        self.onChange = onChange
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        stream = FSEventStreamCreate(nil, { _, info, _, paths, _, _ in
            let me = Unmanaged<FolderWatcher>.fromOpaque(info!).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            MainActor.assumeIsolated { me.onChange(list) }
        }, &ctx, folders.map(\.path) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency,
           FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer))
        guard let stream else { return nil }
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else { stop(); return nil }
    }
    public func stop() {
        guard let s = stream else { return }
        stream = nil; FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s)
    }
    deinit { stop() }
}

// MARK: Drives

public struct Volume: Identifiable, Codable, Equatable, Sendable {
    /// The volume UUID. Names and paths change, this does not.
    public let id: String
    public var name: String, path: String, total: Int64, free: Int64?, isInternal: Bool, isEjectable: Bool, isReadOnly: Bool, format: String
    public init(id: String, name: String, path: String, total: Int64, free: Int64?, isInternal: Bool = false, isEjectable: Bool = true, isReadOnly: Bool = false, format: String = "APFS") {
        self.id = id; self.name = name; self.path = path; self.total = total; self.free = free
        self.isInternal = isInternal; self.isEjectable = isEjectable; self.isReadOnly = isReadOnly; self.format = format
    }
    public var url: URL { URL(filePath: path) }
    public var usedFraction: Double? { free.flatMap { total > 0 ? 1 - Double($0) / Double(total) : nil } }
}
public protocol VolumeSource: Sendable { func volumes() -> [Volume] }
public struct SystemVolumes: VolumeSource {
    public init() {}
    public func volumes() -> [Volume] {
        let keys: Set<URLResourceKey> = [.volumeUUIDStringKey, .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
                                         .volumeIsInternalKey, .volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsReadOnlyKey, .volumeLocalizedFormatDescriptionKey]
        return (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: .skipHiddenVolumes) ?? []).compactMap { u in
            guard let v = try? u.resourceValues(forKeys: keys), let total = v.volumeTotalCapacity else { return nil }
            // The purgeable-aware figure is zero on many external drives.
            let important = v.volumeAvailableCapacityForImportantUsage.flatMap { $0 > 0 ? $0 : nil }
            return Volume(id: v.volumeUUIDString ?? "path:" + u.path, name: v.volumeName ?? u.lastPathComponent, path: u.path, total: Int64(total),
                          free: important ?? v.volumeAvailableCapacity.map(Int64.init), isInternal: v.volumeIsInternal ?? false,
                          isEjectable: u.path != "/" && (v.volumeIsEjectable == true || v.volumeIsRemovable == true || v.volumeIsInternal != true),
                          isReadOnly: v.volumeIsReadOnly ?? false, format: v.volumeLocalizedFormatDescription ?? "")
        }
    }
}
public final class FixedVolumes: VolumeSource, @unchecked Sendable {
    public var list: [Volume]
    public init(_ list: [Volume]) { self.list = list }
    public func volumes() -> [Volume] { list }
    /// Invented drives for isolated runs.
    public static var demo: FixedVolumes {
        .init([Volume(id: "DEMO-STARTUP", name: "Macintosh HD", path: "/", total: 512_000_000_000, free: 174_000_000_000, isInternal: true, isEjectable: false),
               Volume(id: "DEMO-EXTERNAL", name: "Kestrel", path: "/Volumes/Kestrel (demo)", total: 1_000_000_000_000, free: 640_000_000_000)])
    }
}
