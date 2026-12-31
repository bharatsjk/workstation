import AppKit
import CryptoKit
import UniformTypeIdentifiers
import Vision
import WSCore

public enum FileCategory: String, CaseIterable, Codable, Sendable {
    case images = "Images", video = "Video", audio = "Audio", documents = "Documents", code = "Code", archives = "Archives", apps = "Apps", other = "Other"
    public static func of(_ type: UTType?, path: String) -> FileCategory {
        if path.contains(".app/") { return .apps }
        guard let t = type else { return .other }
        // Order matters: source code is also text, and disk images are also archives.
        if t.conforms(to: .image) { return .images }
        if t.conforms(to: .audio) { return .audio }
        if t.conforms(to: .audiovisualContent) { return .video }
        if t.conforms(to: .sourceCode) || t.conforms(to: .json) || t.conforms(to: .xml) { return .code }
        if t.conforms(to: .archive) || t.conforms(to: .diskImage) { return .archives }
        if t.conforms(to: .application) || t.conforms(to: .executable) { return .apps }
        if t.conforms(to: .text) || t.conforms(to: .pdf) || t.conforms(to: .compositeContent) || t.conforms(to: .spreadsheet) || t.conforms(to: .presentation) { return .documents }
        return .other
    }
}

public final class DiskNode: Identifiable, @unchecked Sendable {
    public let url: URL, name: String, size: Int64, isDirectory: Bool, children: [DiskNode]
    public var id: String { url.path + (isRest ? "#rest" : "") }
    /// Stands for the small items of a folder that are not listed one by one.
    public let isRest: Bool
    init(url: URL, name: String, size: Int64, isDirectory: Bool, children: [DiskNode] = [], isRest: Bool = false) {
        self.url = url; self.name = name; self.size = size; self.isDirectory = isDirectory; self.children = children; self.isRest = isRest
    }
}
public struct SizedFile: Identifiable, Hashable, Sendable { public var id: String { url.path }; public let url: URL, size: Int64, date: Date?, note: String? }

public struct DiskScan: Sendable {
    public let root: DiskNode, categories: [(category: FileCategory, size: Int64)], largestFiles: [SizedFile], largestFolders: [SizedFile], fileCount: Int, skipped: [String]

    /// Reads names and sizes only. Never opens a file.
    public static func run(_ root: URL, keep: Int = 60) async throws -> DiskScan {
        var cats: [FileCategory: Int64] = [:], files: [SizedFile] = [], folders: [SizedFile] = [], count = 0, skipped: [String] = []
        func visit(_ url: URL, _ depth: Int) throws -> DiskNode {
            try Task.checkCancellation()
            var kids: [DiskNode] = [], total: Int64 = 0
            guard let entries = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(Files.keys)) else {
                skipped.append(url.path); return DiskNode(url: url, name: url.lastPathComponent, size: 0, isDirectory: true)
            }
            for u in entries {
                guard let v = try? u.resourceValues(forKeys: Files.keys), v.isSymbolicLink != true else { continue }
                if v.isDirectory == true {
                    if v.isVolume == true || Files.guarded.contains(where: u.path.hasSuffix) { skipped.append(u.path); continue }
                    let n = try visit(u, depth + 1); total += n.size; kids.append(n)
                    if depth > 0 || n.size > 0 { folders.append(.init(url: u, size: n.size, date: v.contentModificationDate, note: nil)) }
                } else {
                    let s = Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0); total += s; count += 1
                    cats[.of(v.contentType, path: u.path), default: 0] += s
                    files.append(.init(url: u, size: s, date: v.contentModificationDate, note: nil))
                    kids.append(DiskNode(url: u, name: u.lastPathComponent, size: s, isDirectory: false))
                }
            }
            if files.count > 4000 { files = top(files) }; if folders.count > 4000 { folders = top(folders) }
            kids.sort { $0.size > $1.size }
            if kids.count > keep {
                let rest = kids[keep...]
                kids = kids.prefix(keep) + [DiskNode(url: url, name: "\(rest.count) smaller items", size: rest.reduce(0) { $0 + $1.size }, isDirectory: false, isRest: true)]
            }
            // The map cannot show more than a few levels at once. Deeper folders rescan when opened.
            return DiskNode(url: url, name: url.lastPathComponent, size: total, isDirectory: true, children: depth > 5 ? [] : kids)
        }
        func top(_ l: [SizedFile]) -> [SizedFile] { Array(l.sorted { $0.size > $1.size }.prefix(100)) }
        let node = try visit(root, 0)
        return DiskScan(root: node, categories: cats.map { ($0.key, $0.value) }.sorted { $0.1 > $1.1 }, largestFiles: top(files), largestFolders: top(folders), fileCount: count, skipped: skipped)
    }
}

public enum Treemap {
    /// Squarified layout. Areas are proportional to weights and fill the rectangle.
    public static func layout(_ weights: [Double], in rect: CGRect) -> [CGRect] {
        let total = weights.reduce(0, +)
        guard total > 0, rect.width > 0, rect.height > 0 else { return weights.map { _ in .zero } }
        let scale = rect.width * rect.height / total, areas = weights.map { $0 * scale }
        var out: [CGRect] = [], free = rect, i = 0
        while i < areas.count {
            let side = min(free.width, free.height)
            var row = [areas[i]], sum = areas[i]
            func worst(_ r: [Double], _ s: Double) -> Double { r.map { a in a <= 0 ? .infinity : max(side * side * a / (s * s), s * s / (side * side * a)) }.max() ?? .infinity }
            while i + row.count < areas.count {
                let a = areas[i + row.count]
                guard worst(row + [a], sum + a) <= worst(row, sum) else { break }
                row.append(a); sum += a
            }
            let depth = side > 0 ? sum / side : 0; var at: CGFloat = 0
            for a in row {
                let len = depth > 0 ? a / depth : 0
                out.append(free.width >= free.height ? CGRect(x: free.minX, y: free.minY + at, width: depth, height: len) : CGRect(x: free.minX + at, y: free.minY, width: len, height: depth))
                at += len
            }
            if free.width >= free.height { free = CGRect(x: free.minX + depth, y: free.minY, width: max(0, free.width - depth), height: free.height) }
            else { free = CGRect(x: free.minX, y: free.minY + depth, width: free.width, height: max(0, free.height - depth)) }
            i += row.count
        }
        return out
    }
}

public struct FileGroup: Identifiable, Sendable { public var id: String { files.first?.id ?? "" }; public let files: [SizedFile]
    public var reclaimable: Int64 { files.dropFirst().reduce(0) { $0 + $1.size } } }

public enum Finder {
    /// Same size, then same first 64 KB, then same SHA-256. Hard links to one file are not duplicates.
    public static func duplicates(in root: URL, minimum: Int64 = 1) async throws -> [FileGroup] {
        let files = try Files.regular(in: root).filter { Int64($0.values.fileSize ?? 0) >= minimum }
        var groups: [FileGroup] = []
        for same in Dictionary(grouping: files, by: { $0.values.fileSize ?? 0 }).values where same.count > 1 {
            var inodes: Set<AnyHashable> = []
            let distinct = same.filter { f in (f.values.fileResourceIdentifier as? NSObject).map { inodes.insert(AnyHashable($0)).inserted } ?? true }
            for head in try split(distinct, { try Files.hexHash($0, SHA256.self, limit: 65536) }) {
                for full in (head.first?.values.fileSize ?? 0) <= 65536 ? [head] : try split(head, Files.sha256) {
                    // Oldest first: it is the one to keep by default.
                    let l = full.map { SizedFile(url: $0.url, size: Int64($0.values.fileSize ?? 0), date: $0.values.creationDate, note: nil) }.sorted { ($0.date ?? .distantFuture, $0.id) < ($1.date ?? .distantFuture, $1.id) }
                    groups.append(FileGroup(files: l))
                }
            }
        }
        return groups.sorted { $0.reclaimable > $1.reclaimable }
    }
    private typealias Entry = (url: URL, values: URLResourceValues)
    private static func split(_ files: [Entry], _ key: (URL) throws -> String) throws -> [[Entry]] {
        var d: [String: [Entry]] = [:]
        for f in files { do { d[try key(f.url), default: []].append(f) } catch is CancellationError { throw CancellationError() } catch { continue } }
        return d.values.filter { $0.count > 1 }
    }

    /// Visual likeness from Vision, on this Mac. Suggests, never decides.
    public static func similarImages(in root: URL, threshold: Float = 0.35, limit: Int = 400) async throws -> [FileGroup] {
        let images = try Files.regular(in: root).filter { $0.values.contentType?.conforms(to: .image) == true }.prefix(limit)
        var prints: [(SizedFile, VNFeaturePrintObservation)] = []
        for i in images {
            try Task.checkCancellation()
            let r = VNGenerateImageFeaturePrintRequest()
            autoreleasepool { try? VNImageRequestHandler(url: i.url).perform([r]) }
            if let o = r.results?.first { prints.append((SizedFile(url: i.url, size: Int64(i.values.fileSize ?? 0), date: i.values.creationDate, note: nil), o)) }
        }
        var groups: [[(SizedFile, VNFeaturePrintObservation)]] = []
        for p in prints {
            var d: Float = 0
            if let g = groups.firstIndex(where: { (try? p.1.computeDistance(&d, to: $0[0].1)) != nil && d < threshold }) { groups[g].append(p) } else { groups.append([p]) }
        }
        return groups.filter { $0.count > 1 }.map { FileGroup(files: $0.map(\.0).sorted { $0.size > $1.size }) }
    }

    static let temporary: Set<String> = ["tmp", "temp", "crdownload", "part", "partial", "download", "bak", "swp", "dmp"]
    public static func temporaryFiles(in root: URL, now: Date = .now) async throws -> [SizedFile] {
        try Files.regular(in: root, hidden: true).compactMap { f in
            let n = f.url.lastPathComponent, d = f.values.contentModificationDate
            guard temporary.contains(f.url.pathExtension.lowercased()) || n.hasSuffix("~") || n.hasPrefix("~$") else { return nil }
            // A recent partial download may still be running.
            guard let d, now.timeIntervalSince(d) > 86400 else { return nil }
            return SizedFile(url: f.url, size: Int64(f.values.fileSize ?? 0), date: d, note: "Temporary file")
        }.sorted { $0.size > $1.size }
    }
    public static func caches(in folder: URL) async throws -> [SizedFile] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles).map {
            try Task.checkCancellation()
            return SizedFile(url: $0, size: Files.size(of: $0), date: try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, note: "Cache, rebuilt when needed")
        }.filter { $0.size > 0 }.sorted { $0.size > $1.size }
    }
    public static func oldItems(in folder: URL, days: Int, now: Date = .now) async throws -> [SizedFile] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(Files.keys), options: .skipsHiddenFiles).compactMap { u in
            try Task.checkCancellation()
            guard let v = try? u.resourceValues(forKeys: Files.keys) else { return nil }
            // Both dates must be old, so a fresh download with an old file date is left alone.
            let d = [v.contentModificationDate, v.addedToDirectoryDate].compactMap { $0 }.max()
            guard let d, now.timeIntervalSince(d) > Double(days) * 86400 else { return nil }
            return SizedFile(url: u, size: Files.size(of: u), date: d, note: "Untouched since \(d.formatted(date: .abbreviated, time: .omitted))")
        }.sorted { $0.size > $1.size }
    }
    /// Links that lead nowhere, with the target they name.
    public static func brokenLinks(in root: URL) async throws -> [(link: URL, target: String)] {
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { return [] }
        var out: [(URL, String)] = []
        while let u = e.nextObject() as? URL {
            try Task.checkCancellation()
            guard let t = try? FileManager.default.destinationOfSymbolicLink(atPath: u.path) else { continue }
            if !FileManager.default.fileExists(atPath: u.path) { out.append((u, t)) }
        }
        return out
    }
}

/// Every part is optional. Saved filters are the smart folders.
public struct FileFilter: Codable, Hashable, Sendable {
    public var name = "", category: FileCategory?, minimum: Int64?, maximum: Int64?, modifiedWithinDays: Int?, olderThanDays: Int?, tag: String?
    public init(name: String = "", category: FileCategory? = nil, minimum: Int64? = nil, maximum: Int64? = nil, modifiedWithinDays: Int? = nil, olderThanDays: Int? = nil, tag: String? = nil) {
        self.name = name; self.category = category; self.minimum = minimum; self.maximum = maximum; self.modifiedWithinDays = modifiedWithinDays; self.olderThanDays = olderThanDays; self.tag = tag
    }
    public func matches(_ url: URL, _ v: URLResourceValues, now: Date = .now) -> Bool {
        let size = Int64(v.fileSize ?? 0), age = v.contentModificationDate.map { now.timeIntervalSince($0) / 86400 }
        return (name.isEmpty || url.lastPathComponent.localizedCaseInsensitiveContains(name))
            && (category == nil || FileCategory.of(v.contentType, path: url.path) == category)
            && (minimum == nil || size >= minimum!) && (maximum == nil || size <= maximum!)
            && (modifiedWithinDays == nil || age.map { $0 <= Double(modifiedWithinDays!) } == true)
            && (olderThanDays == nil || age.map { $0 >= Double(olderThanDays!) } == true)
            && (tag == nil || (v.tagNames ?? []).contains { $0.caseInsensitiveCompare(tag!) == .orderedSame })
    }
    public func find(in root: URL, limit: Int = 1000) async throws -> [SizedFile] {
        Array(try Files.regular(in: root).filter { matches($0.url, $0.values) }.prefix(limit)
            .map { SizedFile(url: $0.url, size: Int64($0.values.fileSize ?? 0), date: $0.values.contentModificationDate, note: nil) })
    }
}
public struct SmartFolder: Codable, Identifiable, Hashable, Sendable { public var id = UUID().uuidString; public var name: String, root: String, filter: FileFilter }
