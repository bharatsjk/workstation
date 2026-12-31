import AppKit
import ImageIO
import QuickLookThumbnailing
import UniformTypeIdentifiers
import WSCore

// MARK: Rename and organize

public struct RenameRule: Codable, Equatable, Sendable {
    public enum Case: String, CaseIterable, Codable, Sendable { case keep = "Keep", lower = "lowercase", upper = "UPPERCASE", title = "Title Case" }
    public var find = "", replace = "", template = "{name}", start = 1, digits = 2, letters = Case.keep
    public init(find: String = "", replace: String = "", template: String = "{name}", start: Int = 1, digits: Int = 2, letters: Case = .keep) {
        self.find = find; self.replace = replace; self.template = template; self.start = start; self.digits = digits; self.letters = letters
    }
    /// {name} is the old name, {n} the number, {date} the modification day. The extension is kept.
    public func plan(_ files: [URL]) throws -> [Move] {
        try files.enumerated().map { i, u in
            let ext = u.pathExtension; var name = u.deletingPathExtension().lastPathComponent
            if !find.isEmpty { name = name.replacingOccurrences(of: find, with: replace) }
            switch letters { case .keep: break; case .lower: name = name.lowercased(); case .upper: name = name.uppercased(); case .title: name = name.capitalized }
            let date = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .now
            name = (template.isEmpty ? "{name}" : template).replacingOccurrences(of: "{n}", with: String(format: "%0\(max(1, min(digits, 9)))d", start + i))
                .replacingOccurrences(of: "{date}", with: date.formatted(.iso8601.year().month().day())).replacingOccurrences(of: "{name}", with: name)
            guard !name.trimmingCharacters(in: .whitespaces).isEmpty, !name.contains("/"), !name.contains(":"), !name.hasPrefix(".") else { throw Problem("“\(name)” is not a usable file name") }
            return Move(u, u.deletingLastPathComponent().appending(path: ext.isEmpty ? name : name + "." + ext))
        }.filter { $0.from != $0.to }
    }
}

public enum Organizer {
    public enum By: String, CaseIterable, Sendable { case kind = "Kind", month = "Month", ext = "Extension" }
    /// Loose files in the top level of a folder, each into a subfolder.
    public static func plan(_ folder: URL, by: By) throws -> [Move] {
        var taken: Set<String> = []
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(Files.keys), options: .skipsHiddenFiles).sorted { $0.path < $1.path }.compactMap { u in
            guard let v = try? u.resourceValues(forKeys: Files.keys), v.isRegularFile == true, !Finder.temporary.contains(u.pathExtension.lowercased()) else { return nil }
            let sub = switch by {
            case .kind: FileCategory.of(v.contentType, path: u.path).rawValue
            case .month: (v.contentModificationDate ?? .now).formatted(.iso8601.year().month())
            case .ext: u.pathExtension.isEmpty ? "No extension" : u.pathExtension.lowercased()
            }
            var to = Files.unused(folder.appending(path: sub).appending(path: u.lastPathComponent))
            while !taken.insert(to.path).inserted { to = Files.unused(to.deletingLastPathComponent().appending(path: UUID().uuidString.prefix(4) + " " + u.lastPathComponent)) }
            return Move(u, to)
        }
    }
}

// MARK: Compare, convert, metadata

public enum Compare {
    public struct Result: Sendable, Equatable { public let identical: Bool, summary: String, lines: [String] }
    public static func files(_ a: URL, _ b: URL) async throws -> Result {
        let same = try Files.sha256(a) == Files.sha256(b)
        if same { return Result(identical: true, summary: "Identical, byte for byte", lines: []) }
        let sizes = [a, b].map { (try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int64) ?? 0 }
        let bytes = "\(Format.bytes(sizes[0])) and \(Format.bytes(sizes[1]))"
        guard sizes.allSatisfy({ $0 < 2_000_000 }), let x = try? String(contentsOf: a, encoding: .utf8), let y = try? String(contentsOf: b, encoding: .utf8)
        else { return Result(identical: false, summary: "Different contents, \(bytes)", lines: []) }
        let old = x.components(separatedBy: "\n"), new = y.components(separatedBy: "\n")
        guard old.count + new.count < 20_000 else { return Result(identical: false, summary: "Different text, too long to list line by line", lines: []) }
        let d = new.difference(from: old)
        let lines: [(Int, Int, String)] = d.map { switch $0 { case .remove(let o, let e, _): (o, 0, "− \(o + 1)  \(e)"); case .insert(let o, let e, _): (o, 1, "+ \(o + 1)  \(e)") } }
        return Result(identical: false, summary: "\(d.removals.count) lines removed, \(d.insertions.count) added", lines: lines.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2))
    }
}

public enum Convert {
    static let images: [String: UTType] = ["png": .png, "jpg": .jpeg, "heic": .heic, "tiff": .tiff, "gif": .gif, "bmp": .bmp]
    static let documents = ["txt", "rtf", "html", "docx", "odt", "doc", "webarchive"]
    public static var formats: [String] { images.keys.sorted() + documents + ["plist (XML)", "plist (binary)"] }
    /// Writes a new file next to the original. The original is never changed.
    public static func file(_ url: URL, to format: String, quality: Double = 0.9) async throws -> URL {
        let ext = format.hasPrefix("plist") ? "plist" : format
        let out = Files.unused(url.deletingPathExtension().appendingPathExtension(ext)), type = UTType(filenameExtension: url.pathExtension)
        if let target = images[format] {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0 else { throw Problem("This file is not an image macOS can read") }
            guard let dst = CGImageDestinationCreateWithURL(out as CFURL, target.identifier as CFString, 1, nil) else { throw Problem("macOS cannot write \(format.uppercased()) here") }
            CGImageDestinationAddImageFromSource(dst, src, 0, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(dst) else { try? FileManager.default.removeItem(at: out); throw Problem("The image could not be converted to \(format.uppercased())") }
        } else if documents.contains(format) {
            guard type?.conforms(to: .image) != true else { throw Problem("An image cannot become a \(format) document") }
            let r = try await Tool.run("/usr/bin/textutil", ["-convert", format, "-output", out.path, url.path])
            guard r.ok, Files.exists(out) else { throw Problem("This document could not be converted to \(format)") }
        } else if ext == "plist" {
            let r = try await Tool.run("/usr/bin/plutil", ["-convert", format.contains("binary") ? "binary1" : "xml1", "-o", out.path, "--", url.path])
            guard r.ok else { throw Problem("This is not a property list or JSON file") }
        } else { throw Problem("“\(format)” is not supported") }
        return out
    }
}

public enum Metadata {
    public struct Info: Sendable, Equatable { public let description: String?, author: String?, hasLocation: Bool, width: Int?, height: Int? }
    public static func image(_ url: URL) -> Info? {
        guard let s = CGImageSourceCreateWithURL(url as CFURL, nil), let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any] else { return nil }
        // macOS may keep these as EXIF, IPTC or XMP. The metadata view covers all three.
        let m = CGImageSourceCopyMetadataAtIndex(s, 0, nil)
        func text(_ path: String) -> String? { m.flatMap { CGImageMetadataCopyStringValueWithPath($0, nil, path as CFString) as String? } }
        return Info(description: text("dc:description"), author: text("dc:creator[0]"),
                    hasLocation: p[kCGImagePropertyGPSDictionary] != nil, width: p[kCGImagePropertyPixelWidth] as? Int, height: p[kCGImagePropertyPixelHeight] as? Int)
    }
    /// Rewrites the metadata block only. Pixels are copied, not recompressed.
    public static func editImage(_ url: URL, description: String? = nil, author: String? = nil, removeLocation: Bool = false) throws {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let type = CGImageSourceGetType(src) else { throw Problem("This file is not an image macOS can read") }
        let meta = CGImageSourceCopyMetadataAtIndex(src, 0, nil).flatMap(CGImageMetadataCreateMutableCopy) ?? CGImageMetadataCreateMutable()
        if let description { CGImageMetadataSetValueMatchingImageProperty(meta, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFImageDescription, description as CFString) }
        if let author { CGImageMetadataSetValueMatchingImageProperty(meta, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFArtist, author as CFString) }
        let tmp = url.deletingLastPathComponent().appending(path: ".ws-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let dst = CGImageDestinationCreateWithURL(tmp as CFURL, type, 1, nil) else { throw Problem("macOS cannot edit this image type") }
        var options: [CFString: Any] = [kCGImageDestinationMetadata: meta, kCGImageDestinationMergeMetadata: false]
        if removeLocation { options[kCGImageMetadataShouldExcludeGPS] = true }
        var err: Unmanaged<CFError>?
        guard CGImageDestinationCopyImageSource(dst, src, options as CFDictionary, &err) else { throw Problem("macOS cannot edit the metadata of this image type") }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
    }
    public static func setDates(_ url: URL, created: Date?, modified: Date?) throws {
        var a: [FileAttributeKey: Any] = [:]; if let created { a[.creationDate] = created }; if let modified { a[.modificationDate] = modified }
        try FileManager.default.setAttributes(a, ofItemAtPath: url.path)
    }
    public static func tags(_ url: URL) -> [String] { (try? URL(filePath: url.path).resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? [] }
    public static func setTags(_ tags: [String], _ url: URL) throws { try (url as NSURL).setResourceValue(tags as NSArray, forKey: .tagNamesKey) }
    /// Nil image removes the custom icon.
    @MainActor public static func setFolderIcon(_ folder: URL, symbol: String?) throws {
        guard let symbol, !symbol.isEmpty else { guard NSWorkspace.shared.setIcon(nil, forFile: folder.path) else { throw Problem("The icon could not be removed") }; return }
        guard let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 150, weight: .regular).applying(.init(paletteColors: [.white])))
        else { throw Problem("There is no symbol called “\(symbol)”") }
        let base = NSWorkspace.shared.icon(for: .folder)
        let icon = NSImage(size: NSSize(width: 512, height: 512), flipped: false) { r in
            base.draw(in: r)
            let s = min(200 / glyph.size.width, 200 / glyph.size.height), w = glyph.size.width * s, h = glyph.size.height * s
            glyph.draw(in: NSRect(x: (512 - w) / 2, y: 215 - h / 2, width: w, height: h)); return true
        }
        guard NSWorkspace.shared.setIcon(icon, forFile: folder.path) else { throw Problem("macOS could not set this folder’s icon") }
    }
    public static func thumbnail(_ url: URL, side: CGFloat = 256) async throws -> NSImage {
        let r = QLThumbnailGenerator.Request(fileAt: url, size: .init(width: side, height: side), scale: 2, representationTypes: .thumbnail)
        return try await QLThumbnailGenerator.shared.generateBestRepresentation(for: r).nsImage
    }
}

// MARK: Copying

public struct SyncPlan: Sendable {
    public enum Kind: String, Sendable { case add = "Copy", update = "Replace", newerThere = "Newer in destination, kept", extra = "Only in destination" }
    public struct Item: Sendable, Equatable { public let path: String, kind: Kind, size: Int64 }
    public let source: URL, destination: URL, items: [Item]
    public func of(_ k: Kind) -> [Item] { items.filter { $0.kind == k } }

    /// One way. Never overwrites a newer file and never removes anything by itself.
    public static func make(_ source: URL, _ destination: URL) async throws -> SyncPlan {
        guard Files.exists(source) else { throw Problem("The source folder is not there. Its drive may be disconnected.") }
        guard !Files.isInside(destination, source), !Files.isInside(source, destination) else { throw Problem("One of these folders is inside the other") }
        func index(_ root: URL) throws -> [String: URLResourceValues] {
            guard Files.exists(root) else { return [:] }
            return Dictionary(try Files.complete(in: root).files.filter { $0.url.lastPathComponent != ".DS_Store" }.map { (Files.relative($0.url, to: root), $0.values) }) { a, _ in a }
        }
        let a = try index(source), b = try index(destination)
        var items: [Item] = []
        for (path, v) in a {
            let size = Int64(v.fileSize ?? 0)
            guard let w = b[path] else { items.append(.init(path: path, kind: .add, size: size)); continue }
            // Two seconds covers the coarse clocks of FAT and network drives.
            let lead = (v.contentModificationDate ?? .distantPast).timeIntervalSince(w.contentModificationDate ?? .distantPast)
            if lead > 2 || (abs(lead) <= 2 && v.fileSize != w.fileSize) { items.append(.init(path: path, kind: .update, size: size)) }
            else if lead < -2 { items.append(.init(path: path, kind: .newerThere, size: size)) }
        }
        for (path, w) in b where a[path] == nil { items.append(.init(path: path, kind: .extra, size: Int64(w.fileSize ?? 0))) }
        return SyncPlan(source: source, destination: destination, items: items.sorted { $0.path < $1.path })
    }
    /// Each file lands under a temporary name, then takes its place. Cancelling leaves no partial file.
    public func run(removeExtra bin: Bin? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws -> Int {
        let fm = FileManager.default, work = of(.add) + of(.update)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        for (i, item) in work.enumerated() {
            try Task.checkCancellation()
            let from = source.appending(path: item.path), to = destination.appending(path: item.path)
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            let tmp = to.deletingLastPathComponent().appending(path: ".ws-" + UUID().uuidString)
            do {
                try fm.copyItem(at: from, to: tmp)
                if item.kind == .update { _ = try fm.replaceItemAt(to, withItemAt: tmp) } else { try fm.moveItem(at: tmp, to: to) }
            } catch { try? fm.removeItem(at: tmp); throw error }
            progress?(Double(i + 1) / Double(work.count))
        }
        if let bin { for x in of(.extra) { _ = try bin.move(destination.appending(path: x.path)) } }
        return work.count
    }
}

public enum Migration {
    public struct Report: Sendable { public let copy: URL, files: Int, bytes: Int64 }
    /// Copy, then compare every file by SHA-256. The original is not touched. A failed or cancelled copy is removed.
    public static func run(_ source: URL, into folder: URL, progress: (@Sendable (String, Double) -> Void)? = nil) async throws -> Report {
        let fm = FileManager.default, final = folder.appending(path: source.lastPathComponent), partial = folder.appending(path: ".ws-partial-" + UUID().uuidString)
        guard Files.exists(source), Files.exists(folder) else { throw Problem("One of the folders is not there. A drive may be disconnected.") }
        guard !Files.exists(final) else { throw Problem("“\(source.lastPathComponent)” already exists in the destination") }
        guard !Files.isInside(folder, source) else { throw Problem("The destination is inside the folder being moved") }
        let isFolder = (try source.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true
        let files = isFolder ? try Files.complete(in: source).files.map { (Files.relative($0.url, to: source), Int64($0.values.fileSize ?? 0)) }
                             : [("", Int64((try source.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0))]
        let bytes = files.reduce(0) { $0 + $1.1 }
        if let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity, Int64(free) < bytes + 100_000_000 { throw Problem("The destination needs \(Format.bytes(bytes)) free, and has \(Format.bytes(Int64(free)))") }
        do {
            if isFolder {
                try fm.createDirectory(at: partial, withIntermediateDirectories: true)
                // Folders and links first, so empty folders and relative links survive.
                if let e = fm.enumerator(at: source, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
                    while let u = e.nextObject() as? URL {
                        let v = try u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]), to = partial.appending(path: Files.relative(u, to: source))
                        if v.isSymbolicLink == true { try fm.copyItem(at: u, to: to) } else if v.isDirectory == true { try fm.createDirectory(at: to, withIntermediateDirectories: true) }
                    }
                }
            }
            for (i, f) in files.enumerated() {
                try Task.checkCancellation()
                let from = f.0.isEmpty ? source : source.appending(path: f.0), to = f.0.isEmpty ? partial : partial.appending(path: f.0)
                try fm.copyItem(at: from, to: to)
                guard try Files.sha256(from) == Files.sha256(to) else { throw Problem("“\(from.lastPathComponent)” did not copy correctly. Nothing was moved.") }
                progress?(from.lastPathComponent, Double(i + 1) / Double(files.count))
            }
            try Task.checkCancellation()
            try fm.moveItem(at: partial, to: final)
        } catch { try? fm.removeItem(at: partial); throw error }
        return Report(copy: final, files: files.count, bytes: bytes)
    }
    /// Asked again right before the original goes to the Trash.
    public static func matches(_ a: URL, _ b: URL) async throws -> Bool {
        let isFolder = (try a.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true
        guard isFolder else { return try Files.sha256(a) == Files.sha256(b) }
        let all = try Files.complete(in: a), fm = FileManager.default
        for l in all.links { guard try fm.destinationOfSymbolicLink(atPath: l.path) == (try? fm.destinationOfSymbolicLink(atPath: b.appending(path: Files.relative(l, to: a)).path)) else { return false } }
        for f in all.files {
            let other = b.appending(path: Files.relative(f.url, to: a))
            guard Files.exists(other), try Files.sha256(f.url) == Files.sha256(other) else { return false }
        }
        return true
    }
}

// MARK: Drive checks

public enum DriveTools {
    public struct Speed: Sendable, Equatable { public let write: Double, read: Double }
    /// Writes and reads one temporary file with caching off. MB per second.
    public static func benchmark(_ folder: URL, megabytes: Int = 512) async throws -> Speed {
        let file = folder.appending(path: ".workstation-benchmark-" + UUID().uuidString), chunk = 8 << 20, count = max(1, megabytes / 8)
        defer { try? FileManager.default.removeItem(at: file) }
        var data = Data(count: chunk); data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, chunk) }
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw Problem("This location cannot be written to") }
        let clock = ContinuousClock()
        func seconds(_ d: Duration) -> Double { Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 }
        let w = try FileHandle(forWritingTo: file); _ = fcntl(w.fileDescriptor, F_NOCACHE, 1)
        let tw = try clock.measure { for _ in 0..<count { try Task.checkCancellation(); try w.write(contentsOf: data) }; _ = fcntl(w.fileDescriptor, F_FULLFSYNC) }
        try w.close()
        let r = try FileHandle(forReadingFrom: file); _ = fcntl(r.fileDescriptor, F_NOCACHE, 1); defer { try? r.close() }
        let tr = try clock.measure { while let d = try autoreleasepool(invoking: { try r.read(upToCount: chunk) }), !d.isEmpty { try Task.checkCancellation() } }
        let mb = Double(count * chunk) / 1e6
        return Speed(write: mb / seconds(tw), read: mb / seconds(tr))
    }

    public struct Holder: Identifiable, Equatable, Sendable { public var id: Int32 { pid }; public let pid: Int32, name: String; public var files: [String] }
    public static func parseLsof(_ text: String) -> [Holder] {
        var out: [Holder] = [], pid: Int32 = 0, name = ""
        for line in text.split(separator: "\n") {
            let v = String(line.dropFirst())
            switch line.first {
            case "p": pid = Int32(v) ?? 0; name = ""
            case "c": name = v
            case "n": if out.last?.pid == pid { out[out.count - 1].files.append(v) } else { out.append(.init(pid: pid, name: name, files: [v])) }
            default: break
            }
        }
        return out
    }
    /// Only processes owned by this person are visible without administrator rights.
    public static func holders(of url: URL) async throws -> [Holder] {
        let isMount = (try? url.resourceValues(forKeys: [.isVolumeKey]).isVolume) == true
        let r = try await Tool.run("/usr/sbin/lsof", ["-w", "-F", "pcn"] + (isMount ? ["--", url.path] : ["+D", url.path]), timeout: 40)
        return parseLsof(r.out)
    }

    public struct Health: Equatable, Sendable { public let smart: String?, medium: String?, bus: String?, model: String?; public var note: String
        public var isFailing: Bool { smart?.localizedCaseInsensitiveContains("fail") == true } }
    public static func parseHealth(_ plist: Data) throws -> Health {
        guard let d = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any] else { throw Problem("Disk Utility returned nothing readable") }
        let raw = d["SMARTStatus"] as? String, supported = raw != nil && raw != "Not Supported"
        return Health(smart: supported ? raw : nil, medium: (d["SolidState"] as? Bool).map { $0 ? "Solid state" : "Rotational" }, bus: d["BusProtocol"] as? String, model: d["MediaName"] as? String,
                      note: supported ? "Reported by the drive" : "This drive does not report its health to macOS. Many USB enclosures block it.")
    }
    public static func health(_ volume: URL) async throws -> Health {
        let r = try await Tool.run("/usr/sbin/diskutil", ["info", "-plist", volume.path])
        guard r.ok else { throw Problem("macOS has no details for this drive") }
        return try parseHealth(Data(r.out.utf8))
    }
}
