import AppKit
import WSCore

public enum ArchiveFormat: String, CaseIterable, Sendable, Identifiable {
    case zip, sevenZip = "7z", tarGz = "tar.gz", tarXz = "tar.xz", tarBz2 = "tar.bz2", tar, cpio
    public var id: String { rawValue }
    public var title: String { switch self { case .zip: "ZIP"; case .sevenZip: "7Z"; default: rawValue.uppercased() } }
    var flags: [String] {
        switch self {
        case .zip: ["--format", "zip"]; case .sevenZip: ["--format", "7zip"]; case .tar: ["--format", "pax"]; case .cpio: ["--format", "cpio"]
        case .tarGz: ["--format", "pax", "-z"]; case .tarXz: ["--format", "pax", "-J"]; case .tarBz2: ["--format", "pax", "-j"]
        }
    }
    var levelOption: String? { switch self { case .zip: "zip"; case .sevenZip: "7zip"; case .tarGz: "gzip"; case .tarXz: "xz"; case .tarBz2: "bzip2"; default: nil } }
    /// Everything macOS can open, including formats it cannot create.
    static let readable: Set<String> = ["zip", "7z", "rar", "tar", "gz", "tgz", "xz", "txz", "bz2", "tbz", "tbz2", "cpio", "iso", "cab", "xar", "lha", "lzh", "jar", "cbz", "cbr", "ar", "deb"]
    public static func canOpen(_ url: URL) -> Bool { readable.contains(url.pathExtension.lowercased()) }
}

public struct ArchiveEntry: Identifiable, Equatable, Sendable {
    public enum Kind: Sendable { case file, folder, link, hardLink, other }
    public var id: String { path }
    public let path: String, size: Int64, kind: Kind, target: String?
}
public struct ArchiveLimits: Sendable {
    public var bytes: Int64 = 100_000_000_000, entries = 500_000
    /// Expansion beyond this ratio is refused once it also passes 1 GB (`ratioFloor`).
    public var ratio = 1000.0, ratioFloor: Int64 = 1_000_000_000
    public init() {}
}

public enum Archive {
    /// Without this, bsdtar asks an absent terminal for a password forever. A wrong answer makes it stop at once.
    static let noPassword = ["--passphrase", "none"]
    static let bsdtar = "/usr/bin/bsdtar", locale = ["LC_ALL": "en_US.UTF-8"]

    // MARK: Reading
    public static func parseListing(_ text: String) throws -> [ArchiveEntry] {
        let re = #/^(.)[rwxsStTl-]{9}\S*\s+\d+\s+\S+\s+\S+\s+(\d+|\d+,\s*\d+)\s+\w{3}\s+\d+\s+[\d:]+\s(.*)$/#
        return try text.split(separator: "\n").map { line in
            guard let m = line.wholeMatch(of: re) else { throw Problem("This archive has an entry that cannot be read safely") }
            var path = String(m.3), target: String?, kind: ArchiveEntry.Kind = switch m.1 { case "-": .file; case "d": .folder; case "l": .link; case "h": .hardLink; default: .other }
            for (mark, k) in [(" -> ", ArchiveEntry.Kind.link), (" link to ", .hardLink)] where kind == k || (k == .hardLink && kind == .file) {
                let parts = path.components(separatedBy: mark)
                if parts.count == 2 { path = parts[0]; target = parts[1]; kind = k } else if parts.count > 2 { throw Problem("This archive has a link that cannot be read safely") }
            }
            return ArchiveEntry(path: path, size: Int64(m.2) ?? 0, kind: kind, target: target)
        }
    }
    public static func list(_ archive: URL) async throws -> [ArchiveEntry] {
        guard Files.exists(archive) else { throw Problem("“\(archive.lastPathComponent)” is not there") }
        let r = try await Tool.run(bsdtar, ["-tvf", archive.path], environment: locale, timeout: 120)
        guard r.ok else { throw Problem(reason(r.err, "This archive is damaged or in a format macOS cannot read")) }
        guard r.out.utf8.count < 7_900_000 else { throw Problem("This archive lists too many files to check safely") }
        return try parseListing(r.out)
    }
    static func reason(_ err: String, _ fallback: String) -> String {
        if err.localizedCaseInsensitiveContains("passphrase") || err.localizedCaseInsensitiveContains("encrypt") { return "The password is missing or wrong, or this format’s encryption is not supported" }
        let line = err.split(separator: "\n").first.map { $0.replacingOccurrences(of: "bsdtar: ", with: "") }
        return line.map { "\(fallback): \($0)" } ?? fallback
    }

    /// Nil when safe. Checked before anything is written.
    public static func danger(_ entries: [ArchiveEntry], archiveSize: Int64, limits: ArchiveLimits = .init()) -> String? {
        func escapes(_ path: String) -> Bool { path.hasPrefix("/") || path.hasPrefix("~") || path.components(separatedBy: "/").contains("..") || path.contains("\\..") }
        func resolves(_ target: String, from path: String) -> Bool {
            guard !target.hasPrefix("/"), !target.hasPrefix("~") else { return false }
            var depth = path.split(separator: "/").filter { $0 != "." }.count - 1
            for c in target.split(separator: "/") where c != "." { depth += c == ".." ? -1 : 1; if depth < 0 { return false } }
            return true
        }
        guard entries.count <= limits.entries else { return "It holds \(entries.count) entries, more than the limit of \(limits.entries)" }
        // A file written through a link the archive created itself is the classic escape.
        let links = Set(entries.filter { $0.kind == .link }.map { $0.path })
        var total: Int64 = 0
        for e in entries {
            if escapes(e.path) { return "“\(e.path)” would be written outside the destination" }
            if e.kind == .other { return "“\(e.path)” is a device or special file" }
            if e.kind == .link, !resolves(e.target ?? "/", from: e.path) { return "The link “\(e.path)” points outside the destination" }
            if e.kind == .hardLink, escapes(e.target ?? "/") { return "The link “\(e.path)” points outside the destination" }
            var parent = (e.path as NSString).deletingLastPathComponent
            while !links.isEmpty, !parent.isEmpty, parent != "." { if links.contains(parent) { return "“\(e.path)” would be written through a link" }; parent = (parent as NSString).deletingLastPathComponent }
            total += e.size
            if total > limits.bytes { return "It expands to more than \(Format.bytes(limits.bytes))" }
        }
        if total > limits.ratioFloor, Double(total) / Double(max(archiveSize, 1)) > limits.ratio { return "It expands \(Int(Double(total) / Double(max(archiveSize, 1)))) times, which looks like an archive bomb" }
        return nil
    }

    // MARK: Extracting
    /// Checks the listing, extracts into a private folder, checks the result, then moves it into place.
    /// The download mark is passed on, so Gatekeeper still checks what comes out.
    @discardableResult
    public static func extract(_ archive: URL, into folder: URL, password: String? = nil, limits: ArchiveLimits = .init(), progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        let entries = try await list(archive), size = Int64((try? archive.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        if let why = danger(entries, archiveSize: size, limits: limits) { throw Problem("Not extracted. \(why).") }
        let expected = entries.reduce(0) { $0 + $1.size }, fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        if let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity, Int64(free) < expected { throw Problem("Extracting needs \(Format.bytes(expected)), and only \(Format.bytes(Int64(free))) is free") }
        let staging = folder.appending(path: ".ws-extract-" + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let counter = Counter(entries.count, progress), args = ["-xvf", archive.path, "-C", staging.path, "--no-same-owner"]
        // Sizes in a listing can lie, so the folder is measured while it grows.
        let overrun = Mark()
        let work = Task {
            if let password { return try await PasswordTool.run(bsdtar, args, password: password, onLine: { counter.line($0) }) }
            return try await Tool.run(bsdtar, args + noPassword, environment: locale, timeout: 6 * 3600, onLine: { counter.line($0) }).asPair
        }
        let guardian = Task.detached {
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(1))
                if Files.size(of: staging) > max(expected * 2, 50_000_000) + 50_000_000 { overrun.set(); work.cancel(); return }
            }
        }
        defer { guardian.cancel() }
        let r: (status: Int32, err: String)
        do { r = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() } }
        catch { if overrun.isSet { throw Problem("Stopped. The archive wrote far more than it declared.") }; throw error }
        guard r.status == 0 else { throw Problem(reason(r.err, "The archive could not be extracted")) }
        if let e = fm.enumerator(at: staging, includingPropertiesForKeys: nil) {
            while let u = e.nextObject() as? URL {
                if let t = try? fm.destinationOfSymbolicLink(atPath: u.path) {
                    let to = URL(filePath: t, relativeTo: u.deletingLastPathComponent()).standardizedFileURL
                    guard !t.hasPrefix("/"), Files.canonical(to).hasPrefix(Files.canonical(staging)) else { throw Problem("Not extracted. A link points outside the destination.") }
                } else { copyQuarantine(from: archive, to: u) }
            }
        }
        // One top-level item keeps its name. Several get a folder of their own.
        let top = try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
        let single = top.count == 1 ? top.first : nil
        let final = Files.unused(folder.appending(path: single?.lastPathComponent ?? baseName(archive)))
        try fm.moveItem(at: single ?? staging, to: final)
        return final
    }
    static func baseName(_ u: URL) -> String { let b = u.deletingPathExtension(); return b.pathExtension == "tar" ? b.deletingPathExtension().lastPathComponent : b.lastPathComponent }
    static func copyQuarantine(from: URL, to: URL) {
        let n = "com.apple.quarantine"; var buf = [UInt8](repeating: 0, count: 1024)
        let len = getxattr(from.path, n, &buf, buf.count, 0, XATTR_NOFOLLOW)
        if len > 0 { setxattr(to.path, n, buf, len, 0, XATTR_NOFOLLOW) }
    }

    /// Reads every byte and checks the stored checksums without writing files.
    public static func verify(_ archive: URL, password: String? = nil) async throws -> Int {
        let entries = try await list(archive)
        // bsdtar writes contents to stdout. Tool keeps 8 MB of it and drops the rest.
        let args = ["-xOf", archive.path]
        let r = if let password { try await PasswordTool.run(bsdtar, args, password: password) } else { try await Tool.run(bsdtar, args + noPassword, environment: locale, timeout: 3600).asPair }
        guard r.status == 0 else { throw Problem(reason(r.err, "This archive is damaged")) }
        return entries.filter { $0.kind == .file }.count
    }

    // MARK: Creating
    /// Level 0 stores, 9 is smallest. A cancelled or failed archive is removed.
    @discardableResult
    public static func create(_ items: [URL], to out: URL, format: ArchiveFormat, level: Int? = nil, password: String? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        guard !items.isEmpty else { throw Problem("Choose something to compress") }
        for i in items { guard Files.exists(i) else { throw Problem("“\(i.lastPathComponent)” is not there") }
            guard !Files.isInside(out, i) else { throw Problem("The archive cannot be saved inside the folder being compressed") } }
        guard Set(items.map(\.lastPathComponent)).count == items.count else { throw Problem("Two items have the same name. Compress them separately.") }
        if password != nil, format != .zip { throw Problem("Passwords work with ZIP. macOS has no tool that encrypts \(format.title).") }
        let out = Files.unused(out), tmp = out.deletingLastPathComponent().appending(path: ".ws-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        var options: [String] = []
        if let level, let f = format.levelOption {
            // 7Z and BZIP2 have no level 0.
            options.append(format == .zip && level == 0 ? "zip:compression=store" : "\(f):compression-level=\(max(format == .zip || format == .tarGz || format == .tarXz ? 0 : 1, min(level, 9)))")
        }
        if password != nil { options.append("zip:encryption=aes256") }
        var args = ["-cvf", tmp.path, "--no-mac-metadata"] + format.flags + (options.isEmpty ? [] : ["--options", options.joined(separator: ",")])
        // “./” keeps names that start with - or @ from being read as options.
        for i in items { args += ["-C", i.deletingLastPathComponent().path, i.lastPathComponent.hasPrefix("-") || i.lastPathComponent.hasPrefix("@") ? "./" + i.lastPathComponent : i.lastPathComponent] }
        let total = items.reduce(0) { n, u in n + 1 + (FileManager.default.enumerator(at: u, includingPropertiesForKeys: nil)?.reduce(0) { c, _ in c + 1 } ?? 0) }
        let counter = Counter(total, progress)
        let r = if let password { try await PasswordTool.run(bsdtar, args, password: password, onLine: { counter.line($0) }) }
                else { try await Tool.run(bsdtar, args, environment: locale, timeout: 6 * 3600, onLine: { counter.line($0) }).asPair }
        guard r.status == 0 else { throw Problem(reason(r.err, "The archive could not be created")) }
        try FileManager.default.moveItem(at: tmp, to: out)
        return out
    }

    // MARK: Parts
    /// Plain numbered parts: name.zip.001, name.zip.002. Other tools can join them too.
    public static func split(_ file: URL, partSize: Int) async throws -> [URL] {
        guard partSize > 0 else { throw Problem("Choose a part size") }
        let size = (try file.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
        guard size > partSize else { throw Problem("The file is already smaller than one part") }
        guard size / partSize < 999 else { throw Problem("That would make more than 999 parts") }
        let f = try FileHandle(forReadingFrom: file); defer { try? f.close() }
        var parts: [URL] = []
        do {
            while try f.offset() < UInt64(size) {
                let u = URL(filePath: file.path + String(format: ".%03d", parts.count + 1))
                guard !Files.exists(u), FileManager.default.createFile(atPath: u.path, contents: nil) else { throw Problem("“\(u.lastPathComponent)” already exists") }
                parts.append(u)
                let w = try FileHandle(forWritingTo: u); defer { try? w.close() }
                var left = partSize
                while left > 0, let d = try f.read(upToCount: min(left, 1 << 20)), !d.isEmpty { try Task.checkCancellation(); try w.write(contentsOf: d); left -= d.count }
            }
        } catch { parts.forEach { try? FileManager.default.removeItem(at: $0) }; throw error }
        return parts
    }
    public static func join(_ first: URL) async throws -> URL {
        guard first.pathExtension == "001" else { throw Problem("Choose the first part, which ends in .001") }
        let base = first.deletingPathExtension(); var parts: [URL] = []
        while case let u = URL(filePath: base.path + String(format: ".%03d", parts.count + 1)), Files.exists(u) { parts.append(u) }
        let sizes = parts.map { (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
        guard sizes.dropLast().allSatisfy({ $0 == sizes[0] }), (sizes.last ?? 0) <= sizes[0] else { throw Problem("A part is missing or incomplete") }
        let siblings = ((try? FileManager.default.contentsOfDirectory(atPath: first.deletingLastPathComponent().path)) ?? []).filter { $0.hasPrefix(base.lastPathComponent + ".") && Int($0.suffix(3)) != nil && $0.count == base.lastPathComponent.count + 4 }
        guard siblings.count == parts.count else { throw Problem("Part \(parts.count + 1) is missing") }
        let out = Files.unused(base), tmp = base.deletingLastPathComponent().appending(path: ".ws-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        let w = try FileHandle(forWritingTo: tmp)
        for p in parts { let r = try FileHandle(forReadingFrom: p); defer { try? r.close() }; while let d = try r.read(upToCount: 1 << 20), !d.isEmpty { try Task.checkCancellation(); try w.write(contentsOf: d) } }
        try w.close(); try FileManager.default.moveItem(at: tmp, to: out)
        return out
    }
}

private extension Tool.Output { var asPair: (status: Int32, err: String) { (status, err) } }
private final class Mark: @unchecked Sendable { private let l = NSLock(); private var v = false; func set() { l.withLock { v = true } }; var isSet: Bool { l.withLock { v } } }
private final class Counter: @unchecked Sendable {
    private let lock = NSLock(), total: Int, report: (@Sendable (Double) -> Void)?; private var n = 0
    init(_ total: Int, _ report: (@Sendable (Double) -> Void)?) { self.total = max(total, 1); self.report = report }
    func line(_ s: String) {
        guard let report, s.hasPrefix("a ") || s.hasPrefix("x ") else { return }
        let v = lock.withLock { n += 1; return n }; report(min(1, Double(v) / Double(total)))
    }
}

/// Runs a tool that asks for a password on its own terminal, and answers there.
/// The password never appears in the process arguments, environment or on disk.
enum PasswordTool {
    static func run(_ path: String, _ args: [String], password: String, timeout: TimeInterval = 6 * 3600, onLine: (@Sendable (String) -> Void)? = nil) async throws -> (status: Int32, err: String) {
        guard !password.contains(where: \.isNewline), password.utf8.count < 128 else { throw Problem("Use a password of one line, under 128 characters") }
        let master = posix_openpt(O_RDWR | O_NOCTTY)
        guard master >= 0, grantpt(master) == 0, unlockpt(master) == 0, let name = ptsname(master).map({ String(cString: $0) }) else { throw Problem("No terminal is available for the password") }
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        var actions: posix_spawn_file_actions_t?, attr: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions); posix_spawnattr_init(&attr)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attr) }
        // A new session whose first opened terminal becomes the controlling one.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawn_file_actions_addopen(&actions, 0, name, O_RDWR, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, 0, 2)
        var argv: [UnsafeMutablePointer<CChar>?] = ([path] + args).map { (s: String) in strdup(s) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = ["LC_ALL=en_US.UTF-8", "PATH=/usr/bin:/bin"].map { (s: String) in strdup(s) } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, path, &actions, &attr, &argv, &envp) == 0 else { close(master); throw Problem("\((path as NSString).lastPathComponent) could not start") }
        let child = pid
        return try await withTaskCancellationHandler {
            let r: (Int32, String) = await withCheckedContinuation { c in DispatchQueue.global().async {
                var text = "", line = "", answers = 0, buf = [UInt8](repeating: 0, count: 4096), status: Int32 = 0; let end = Date.now.addingTimeInterval(timeout)
                var exited = false
                while true {
                    var p = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
                    if poll(&p, 1, 100) > 0 {
                        let n = read(master, &buf, buf.count)
                        if n <= 0 { break }
                        for ch in String(decoding: buf[0..<n], as: UTF8.self) {
                            if ch.isNewline { if !line.isEmpty { onLine?(line); if text.utf8.count < 100_000 { text += line + "\n" } }; line = "" } else { line.append(ch) }
                        }
                        let ask = line.lowercased()
                        if ask.hasSuffix(":") || ask.hasSuffix(": "), ask.contains("passphrase") || ask.contains("password") {
                            // Create asks twice at most. More than that means it was wrong.
                            answers += 1; line = ""
                            if answers > 2 { kill(child, SIGKILL); text = "Incorrect passphrase\n" + text } else { _ = Array((password + "\n").utf8).withUnsafeBytes { write(master, $0.baseAddress, $0.count) } }
                        }
                    } else if exited { break }
                    if !exited, waitpid(child, &status, WNOHANG) == child { exited = true }
                    if Date.now > end { kill(child, SIGKILL) }
                }
                if !exited { waitpid(child, &status, 0) }
                close(master)
                c.resume(returning: (status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f), text + line))
            } }
            try Task.checkCancellation()
            return r
        } onCancel: { kill(child, SIGKILL) }
    }
}

/// Target for Finder’s Services menu. The app sets `NSApp.servicesProvider` and declares the two services in Info.plist.
@MainActor public final class ArchiveServices: NSObject {
    let handle: ([URL], Bool) -> Void
    /// Second argument is true to extract, false to compress.
    public init(_ handle: @escaping ([URL], Bool) -> Void) { self.handle = handle }
    @objc public func compressFiles(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) { take(pboard, false, error) }
    @objc public func extractArchives(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) { take(pboard, true, error) }
    private func take(_ p: NSPasteboard, _ extract: Bool, _ error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = (p.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []).filter { !extract || ArchiveFormat.canOpen($0) }
        urls.isEmpty ? (error.pointee = "No usable files were selected") : handle(urls, extract)
    }
}
