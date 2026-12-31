import CoreImage
import CryptoKit
import Foundation
import Network
import UniformTypeIdentifiers
import WSCore

struct TrustedDevice: Codable, Identifiable, Hashable, Sendable { var id: String { key.base64EncodedString() }; let key: Data; var name: String, added: Date, acceptsWithoutAsking = false
    var fingerprint: String { SHA256.hash(data: key).prefix(6).map { String(format: "%02X", $0) }.joined(separator: " ") } }
struct TransferItem: Codable, Identifiable, Hashable, Sendable {
    enum State: String, Codable, Sendable { case waiting = "Waiting", moving = "Moving", done = "Done", failed = "Failed", cancelled = "Cancelled", declined = "Declined" }
    var id = UUID()
    var peer: String
    var incoming: Bool
    var title: String
    var files: Int
    var bytes: Int64
    var moved: Int64 = 0
    var state = State.waiting
    var date = Date.now
    var note: String? = nil
}

/// Files on offer. Paths are relative and always use forward slashes.
struct Manifest: Codable, Sendable, Equatable {
    struct Entry: Codable, Sendable, Equatable { let path: String, size: Int64, sha256: String }
    var files: [Entry] = []
    var text: String? = nil
    var total: Int64 { files.reduce(0) { $0 &+ $1.size } }
    var title: String { text != nil ? "Clipboard text" : files.count == 1 ? files[0].path : "\(files.first?.path.split(separator: "/").first.map(String.init) ?? "Files") (\(files.count) files)" }
    /// The same files always get the same ID, which is what makes resuming possible.
    var id: String { let e = JSONEncoder(); e.outputFormatting = .sortedKeys; return SHA256.hash(data: (try? e.encode(self)) ?? Data()).prefix(16).map { String(format: "%02x", $0) }.joined() }

    static func hash(_ u: URL, upTo limit: Int64? = nil) throws -> String {
        let f = try FileHandle(forReadingFrom: u); defer { try? f.close() }; var h = SHA256()
        while let d = try f.read(upToCount: 1 << 20), !d.isEmpty { try Task.checkCancellation(); h.update(data: d) }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }
    /// Files and folders. Links are skipped, so nothing outside the selection is sent.
    static func build(_ urls: [URL]) throws -> (Manifest, [URL]) {
        var m = Manifest(), sources: [URL] = []; let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        func add(_ u: URL, _ path: String) throws { let v = try u.resourceValues(forKeys: keys); guard v.isRegularFile == true, v.isSymbolicLink != true else { return }; m.files.append(.init(path: path, size: Int64(v.fileSize ?? 0), sha256: try hash(u))); sources.append(u) }
        for u in urls {
            let v = try u.resourceValues(forKeys: keys), root = u.lastPathComponent
            guard v.isSymbolicLink != true else { throw Problem("\(root) is a link. Choose the original.") }
            if v.isDirectory != true { try add(u, root); continue }
            let base = u.standardizedFileURL.pathComponents.count
            for case let f as URL in FileManager.default.enumerator(at: u, includingPropertiesForKeys: Array(keys)) ?? .init() where f.lastPathComponent != ".DS_Store" { try Task.checkCancellation(); try add(f, ([root] + f.standardizedFileURL.pathComponents.dropFirst(base)).joined(separator: "/")) }
        }
        guard !m.files.isEmpty else { throw Problem("There are no files to send") }; return (m, sources)
    }
    /// Rejects the whole offer if any path could leave the folder or collide with another.
    func validate(free: Int64?) throws {
        guard files.count <= 20_000, text.map({ $0.utf8.count <= 1_000_000 }) ?? true, !files.isEmpty || text != nil else { throw Problem("The offer is not valid") }
        var seen = Set<String>(), sum: Int64 = 0
        for f in files {
            let parts = f.path.split(separator: "/", omittingEmptySubsequences: false)
            guard !f.path.isEmpty, f.path.utf8.count < 900, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count < 256 }), !f.path.unicodeScalars.contains(where: { $0.value < 32 || $0 == "\\" }) else { throw Problem("The offer contains an unsafe file name") }
            guard f.size >= 0, f.sha256.wholeMatch(of: #/[0-9a-f]{64}/#) != nil, seen.insert(f.path.precomposedStringWithCanonicalMapping.lowercased()).inserted else { throw Problem("The offer is not valid") }
            let (s, over) = sum.addingReportingOverflow(f.size); guard !over else { throw Problem("The offer is not valid") }; sum = s
        }
        if let free, sum > free - 500_000_000 { throw Problem("There is not enough free space for \(Format.bytes(sum))") }
    }
}

/// Receives into a private staging folder. Nothing reaches the destination until every file matches its hash.
struct Inbox: Sendable {
    let staging: URL, manifest: Manifest
    private func part(_ i: Int) -> URL { staging.appending(path: "\(i).part") }
    private func ready(_ i: Int) -> URL { staging.appending(path: "files/" + manifest.files[i].path) }
    private static func size(_ u: URL) -> Int64? { ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? NSNumber)?.int64Value }
    func offsets() -> [Int64] { manifest.files.indices.map { i in
        if Self.size(ready(i)) == manifest.files[i].size { return manifest.files[i].size }
        let n = Self.size(part(i)) ?? 0; return n <= manifest.files[i].size ? n : { try? FileManager.default.removeItem(at: part(i)); return 0 }()
    } }
    func open(_ i: Int) throws -> FileHandle {
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !FileManager.default.fileExists(atPath: part(i).path) { FileManager.default.createFile(atPath: part(i).path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        let h = try FileHandle(forWritingTo: part(i)); try h.seekToEnd(); return h
    }
    func finish(_ i: Int) throws {
        guard Self.size(part(i)) == manifest.files[i].size, try Manifest.hash(part(i)) == manifest.files[i].sha256 else { try? FileManager.default.removeItem(at: part(i)); throw Problem("\(manifest.files[i].path) arrived damaged. Send it again.") }
        try FileManager.default.createDirectory(at: ready(i).deletingLastPathComponent(), withIntermediateDirectories: true); try FileManager.default.moveItem(at: part(i), to: ready(i))
    }
    /// Moves top-level items out, renaming instead of replacing. Marks them as received, like a download.
    func deliver(to folder: URL) throws -> [URL] {
        let fm = FileManager.default; try fm.createDirectory(at: folder, withIntermediateDirectories: true); var out: [URL] = []
        for var item in try fm.contentsOfDirectory(at: staging.appending(path: "files"), includingPropertiesForKeys: nil) {
            var v = URLResourceValues(); v.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Workstation", kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
            for case let f as URL in fm.enumerator(at: item, includingPropertiesForKeys: nil) ?? .init() { var f = f; try? f.setResourceValues(v) }; try? item.setResourceValues(v)
            let ext = item.pathExtension, stem = item.deletingPathExtension().lastPathComponent; var dest = folder.appending(path: item.lastPathComponent), n = 2
            while fm.fileExists(atPath: dest.path) { dest = folder.appending(path: "\(stem) \(n)" + (ext.isEmpty ? "" : "." + ext)); n += 1 }
            try fm.moveItem(at: item, to: dest); out.append(dest)
        }
        try? fm.removeItem(at: staging); return out
    }
}

/// One Mac's side of sharing. Silent until `start`.
@MainActor @Observable
final class TransferNode {
    struct Offer: Identifiable { let id = UUID(); let device: TrustedDevice, title: String, bytes: Int64, answer: (Bool) -> Void }
    struct Found: Identifiable, Hashable { var id: String { name }; let name: String, endpoint: NWEndpoint }
    struct Note: Identifiable { let id = UUID(); let from: String, text: String, date = Date.now }
    static let service = "_wsxfer._tcp"
    nonisolated static let chunk = 256 * 1024
    private let settings: SettingsStore, secrets: SecretStore, staging: URL
    let name: String, loopbackOnly: Bool
    @ObservationIgnored private(set) var identity: Curve25519.Signing.PrivateKey
    @ObservationIgnored private var listener: NWListener? = nil
    @ObservationIgnored private var browser: NWBrowser? = nil
    @ObservationIgnored private var tasks: [UUID: Task<Void, Error>] = [:]
    @ObservationIgnored private var serving: [UUID: SecureChannel] = [:]
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var codeExpiry: Task<Void, Never>? = nil
    private(set) var port: UInt16? = nil
    private(set) var found: [Found] = []
    private(set) var offers: [Offer] = []
    private(set) var notes: [Note] = []
    private(set) var active: [TransferItem] = []
    private(set) var code: PairingCode? = nil
    private(set) var problem: String? = nil
    @ObservationIgnored var destination: URL
    /// Lets a test stop a transfer half way. Bytes after which the sender gives up.
    @ObservationIgnored var stopAfter: Int64?

    init(settings: SettingsStore, secrets: SecretStore, directory: URL, name: String, destination: URL, loopbackOnly: Bool) throws {
        self.settings = settings; self.secrets = secrets; staging = directory.appending(path: "Incoming"); self.name = name; self.destination = destination; self.loopbackOnly = loopbackOnly
        if let d = try secrets.read("transfer.identity") { identity = try .init(rawRepresentation: d) } else { identity = .init(); try secrets.write("transfer.identity", identity.rawRepresentation) }
    }
    var trusted: [TrustedDevice] { get { settings.get("private.transfer.trusted", []) } set { settings.set("private.transfer.trusted", newValue) } }
    var history: [TransferItem] { get { settings.get("private.transfer.history", []) } set { settings.set("private.transfer.history", Array(newValue.prefix(200))) } }
    var isOn: Bool { listener != nil }

    func start() async throws {
        guard listener == nil else { return }
        // Interrupted transfers can resume for a week.
        for u in (try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] { if let d = try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, d < .now.addingTimeInterval(-604_800) { try? FileManager.default.removeItem(at: u) } }
        let p = NWParameters.tcp; if loopbackOnly { p.requiredInterfaceType = .loopback }
        let l = try NWListener(using: p); if !loopbackOnly { l.service = .init(name: name, type: Self.service) }
        l.newConnectionHandler = { [weak self] c in Task { @MainActor in if let self, self.serving.count < 8 { await self.serve(SecureChannel(c)) } else { c.cancel() } } }
        listener = l; problem = nil
        let once = Once()
        do {
            port = try await withCheckedThrowingContinuation { k in
                l.stateUpdateHandler = { [weak self] s in switch s {
                    case .ready: once.run { k.resume(returning: l.port?.rawValue) }
                    case .failed(let e): once.run { k.resume(throwing: Problem("Sharing could not start: \(e.localizedDescription)")) }; Task { @MainActor in self?.stop() }
                    case .cancelled: once.run { k.resume(throwing: CancellationError()) }
                    default: break } }
                l.start(queue: .global(qos: .userInitiated))
            }
        } catch { stop(); throw error }
        guard !loopbackOnly else { return }
        let b = NWBrowser(for: .bonjour(type: Self.service, domain: nil), using: .init())
        b.browseResultsChangedHandler = { [weak self] r, _ in let list = r.compactMap { x -> Found? in if case .service(let n, _, _, _) = x.endpoint { Found(name: n, endpoint: x.endpoint) } else { nil } }; Task { @MainActor in guard let self else { return }; self.found = list.filter { $0.name != self.name }.sorted { $0.name < $1.name } } }
        b.stateUpdateHandler = { [weak self] s in if case .waiting = s { Task { @MainActor in self?.problem = "macOS is blocking local network access. Allow Workstation in System Settings, Privacy & Security, Local Network." } } }
        b.start(queue: .global(qos: .utility)); browser = b
    }
    func stop() {
        listener?.cancel(); listener = nil; browser?.cancel(); browser = nil; port = nil; found = []; closeCode()
        tasks.values.forEach { $0.cancel() }; serving.values.forEach { $0.close() }; offers.forEach { $0.answer(false) }; offers = []
    }

    // MARK: Pairing
    /// Shown for five minutes, used once.
    func showCode(host: String? = nil) { failures = 0; code = .make(host: host, port: port); codeExpiry?.cancel(); codeExpiry = Task { [weak self] in try? await Task.sleep(for: .seconds(300)); if !Task.isCancelled { self?.code = nil } } }
    func closeCode() { code = nil; codeExpiry?.cancel(); codeExpiry = nil }
    private func trust(_ p: SecureChannel.Peer) { var l = trusted; if let i = l.firstIndex(where: { $0.key == p.key }) { l[i].name = p.name } else { l.append(.init(key: p.key, name: p.name, added: .now)) }; trusted = l }
    func forget(_ d: TrustedDevice) { trusted.removeAll { $0.key == d.key } }
    private func isTrusted(_ k: Data) -> Bool { trusted.contains { $0.key == k } }

    private struct Request: Codable { var pairOnly = false, manifest: Manifest? }
    private struct Reply: Codable { var accepted: Bool, offsets: [Int64] = [], reason: String? = nil }

    @discardableResult
    func pair(_ endpoint: NWEndpoint, code: PairingCode) async throws -> TrustedDevice {
        let ch = SecureChannel(NWConnection(to: endpoint, using: .tcp)); defer { ch.close() }
        try await ch.open(); let peer = try await ch.handshake(.client, identity: identity, name: name, secret: code.secret) { _ in false }
        try await ch.send(json: Request(pairOnly: true)); _ = try await ch.receive(json: Reply.self)
        trust(peer); return trusted.first { $0.key == peer.key }!
    }

    // MARK: Sending
    func send(_ urls: [URL], to device: TrustedDevice, at endpoint: NWEndpoint) async throws {
        var item = TransferItem(peer: device.name, incoming: false, title: urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) items", files: 0, bytes: 0); item.note = "Checking files"
        try await run(item) { id in
            let (m, sources) = try await Task.detached { try Manifest.build(urls) }.value
            self.edit(id) { $0.title = m.title; $0.files = m.files.count; $0.bytes = m.total; $0.note = "Waiting for \(device.name)" }
            try await self.deliver(m, sources, device, endpoint, id)
        }
    }
    func send(text: String, to device: TrustedDevice, at endpoint: NWEndpoint) async throws {
        guard !text.isEmpty, text.utf8.count <= 1_000_000 else { throw Problem("Only text up to 1 MB can be sent") }
        let m = Manifest(text: text); try await run(TransferItem(peer: device.name, incoming: false, title: m.title, files: 0, bytes: Int64(text.utf8.count))) { try await self.deliver(m, [], device, endpoint, $0) }
    }
    private func run(_ item: TransferItem, _ body: @escaping @MainActor (UUID) async throws -> Void) async throws {
        active.insert(item, at: 0); let t = Task { try await body(item.id) }; tasks[item.id] = t
        do { try await withTaskCancellationHandler { try await t.value } onCancel: { t.cancel() }; close(item.id, .done, nil) }
        catch { let stopped = t.isCancelled || error is CancellationError; close(item.id, stopped ? .cancelled : error as? Problem == Self.declined ? .declined : .failed, stopped ? "Send it again to continue where it stopped." : error.localizedDescription); throw stopped ? CancellationError() : error }
    }
    private static let declined = Problem("The other person declined")
    private func edit(_ id: UUID, _ f: (inout TransferItem) -> Void) { if let i = active.firstIndex(where: { $0.id == id }) { f(&active[i]) } }
    private func close(_ id: UUID, _ s: TransferItem.State, _ note: String?) {
        tasks[id] = nil; guard let i = active.firstIndex(where: { $0.id == id }) else { return }
        var x = active.remove(at: i); x.state = s; x.note = note; if s == .done { x.moved = x.bytes }; history.insert(x, at: 0)
    }
    func cancel(_ id: UUID) { tasks[id]?.cancel() }

    private func deliver(_ m: Manifest, _ sources: [URL], _ device: TrustedDevice, _ endpoint: NWEndpoint, _ id: UUID) async throws {
        let ch = SecureChannel(NWConnection(to: endpoint, using: .tcp)); defer { ch.close() }
        try await ch.open(); let key = device.key
        _ = try await ch.handshake(.client, identity: identity, name: name, secret: nil) { $0 == key }
        try await ch.send(json: Request(manifest: m)); let r = try await ch.receive(json: Reply.self)
        guard r.accepted else { throw r.reason.map(Problem.init) ?? Self.declined }
        guard r.offsets.count == m.files.count, zip(r.offsets, m.files).allSatisfy({ $0 >= 0 && $0 <= $1.size }) else { throw Problem("The other device sent something unexpected") }
        let resumed = r.offsets.reduce(0, +); edit(id) { $0.state = .moving; $0.moved = resumed; $0.note = resumed > 0 ? "Continuing" : nil }
        let limit = stopAfter
        try await Self.push(ch, m, sources, r.offsets, limit) { [weak self] n in Task { @MainActor in self?.edit(id) { $0.moved = max($0.moved, n) } } }
        let end = try await ch.receive(json: Reply.self); guard end.accepted else { throw Problem(end.reason ?? "The other device could not save the files") }
    }
    private nonisolated static func push(_ ch: SecureChannel, _ m: Manifest, _ sources: [URL], _ offsets: [Int64], _ limit: Int64?, _ progress: @Sendable (Int64) -> Void) async throws {
        var moved = offsets.reduce(0, +), sent: Int64 = 0, shown = ContinuousClock.now
        for (i, f) in m.files.enumerated() where offsets[i] < f.size {
            let h = try FileHandle(forReadingFrom: sources[i]); defer { try? h.close() }; try h.seek(toOffset: UInt64(offsets[i])); var left = f.size - offsets[i]
            while left > 0 {
                try Task.checkCancellation(); if let limit, sent >= limit { throw CancellationError() }
                guard let d = try h.read(upToCount: Int(min(left, Int64(chunk)))), !d.isEmpty else { throw Problem("\(f.path) changed while it was being sent") }
                try await ch.send(1, d); left -= Int64(d.count); moved += Int64(d.count); sent += Int64(d.count)
                if shown.duration(to: .now) > .milliseconds(50) { shown = .now; progress(moved) }
            }
        }
    }

    // MARK: Receiving
    private func serve(_ ch: SecureChannel) async {
        let sid = UUID(); serving[sid] = ch; defer { serving[sid] = nil; ch.close() }
        let open = code; var peer: SecureChannel.Peer
        do {
            try await ch.open()
            peer = try await ch.handshake(.server, identity: identity, name: name, secret: open?.secret) { [weak self] k in await self?.isTrusted(k) ?? false }
        } catch {
            // Every failed attempt counts while a code is open, whatever the other side did wrong.
            if open != nil, code == open { failures += 1; if failures >= 5 { closeCode() } }; return
        }
        // The code is spent only if it is still the one on screen.
        if peer.pairedNow, !isTrusted(peer.key) { guard let open, code == open else { return }; trust(peer); closeCode() }
        guard let device = trusted.first(where: { $0.key == peer.key }), let req = try? await ch.receive(json: Request.self) else { return }
        guard !req.pairOnly, let m = req.manifest else { try? await ch.send(json: Reply(accepted: true)); return }
        let free = (try? destination.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        do { try m.validate(free: free) } catch { history.insert(TransferItem(peer: device.name, incoming: true, title: "Rejected offer", files: 0, bytes: 0, state: .failed, note: error.localizedDescription), at: 0); try? await ch.send(json: Reply(accepted: false, reason: error.localizedDescription)); return }
        guard await approve(device, m) else { try? await ch.send(json: Reply(accepted: false)); history.insert(TransferItem(peer: device.name, incoming: true, title: m.title, files: m.files.count, bytes: m.total, state: .declined), at: 0); return }
        if let t = m.text { notes.insert(Note(from: device.name, text: t), at: 0); notes = Array(notes.prefix(20)); history.insert(TransferItem(peer: device.name, incoming: true, title: m.title, files: 0, bytes: Int64(t.utf8.count), moved: Int64(t.utf8.count), state: .done), at: 0); try? await ch.send(json: Reply(accepted: true)); _ = try? await ch.send(json: Reply(accepted: true)); return }
        let who = SHA256.hash(data: peer.key).prefix(6).map { String(format: "%02x", $0) }.joined(), box = Inbox(staging: staging.appending(path: who + "-" + m.id), manifest: m), offsets = box.offsets(), dest = destination
        // Two copies of the same transfer must not write one file.
        guard !active.contains(where: { $0.incoming && $0.note == m.id }) else { try? await ch.send(json: Reply(accepted: false, reason: "This transfer is already running")); return }
        let item = TransferItem(peer: device.name, incoming: true, title: m.title, files: m.files.count, bytes: m.total, moved: offsets.reduce(0, +), state: .moving, note: m.id)
        try? await run(item) { id in
            do {
                try await ch.send(json: Reply(accepted: true, offsets: offsets))
                try await Self.pull(ch, box, offsets) { [weak self] n in Task { @MainActor in self?.edit(id) { $0.moved = max($0.moved, n) } } }
                _ = try await Task.detached { try box.deliver(to: dest) }.value
            } catch { if !(error is CancellationError) { try? await ch.send(json: Reply(accepted: false, reason: error.localizedDescription)) }; throw error }
            try? await ch.send(json: Reply(accepted: true))
        }
    }
    private nonisolated static func pull(_ ch: SecureChannel, _ box: Inbox, _ offsets: [Int64], _ progress: @Sendable (Int64) -> Void) async throws {
        var moved = offsets.reduce(0, +), shown = ContinuousClock.now
        for (i, f) in box.manifest.files.enumerated() {
            // Already verified in an earlier attempt.
            if offsets[i] == f.size, f.size > 0, FileManager.default.fileExists(atPath: box.staging.appending(path: "files/" + f.path).path) { continue }
            let h = try box.open(i); defer { try? h.close() }; var have = offsets[i]
            while have < f.size {
                let (t, d) = try await ch.receive(); guard t == 1, !d.isEmpty, have + Int64(d.count) <= f.size else { throw Problem("The other device sent something unexpected") }
                try h.write(contentsOf: d); have += Int64(d.count); moved += Int64(d.count); if shown.duration(to: .now) > .milliseconds(50) { shown = .now; progress(moved) }
            }
            try h.synchronize(); try box.finish(i)
        }
    }
    private func approve(_ d: TrustedDevice, _ m: Manifest) async -> Bool {
        // Text always asks, since it may be meant for a password field.
        if d.acceptsWithoutAsking, m.text == nil { return true }
        return await withCheckedContinuation { c in
            let once = Once(); var offer: Offer!
            offer = Offer(device: d, title: m.title, bytes: m.text.map { Int64($0.utf8.count) } ?? m.total) { [weak self] ok in once.run { c.resume(returning: ok) }; self?.offers.removeAll { $0.id == offer.id } }
            offers.append(offer); let id = offer.id
            Task { [weak self] in try? await Task.sleep(for: .seconds(300)); self?.offers.first { $0.id == id }?.answer(false) }
        }
    }
    func dismiss(_ n: Note) { notes.removeAll { $0.id == n.id } }
}

enum QR {
    static func image(_ s: String, scale: CGFloat = 6) -> CGImage? {
        guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }; f.setValue(Data(s.utf8), forKey: "inputMessage"); f.setValue("M", forKey: "inputCorrectionLevel")
        guard let o = f.outputImage?.transformed(by: .init(scaleX: scale, y: scale)) else { return nil }
        // A quiet zone, so readers can find the edges.
        let pad = 4 * scale, all = o.extent.insetBy(dx: -pad, dy: -pad), c = CIContext(options: [.useSoftwareRenderer: true]); return c.createCGImage(o.composited(over: CIImage(color: .white).cropped(to: all)), from: all)
    }
    static func read(_ i: CGImage) -> String? { (CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])?.features(in: CIImage(cgImage: i)).first as? CIQRCodeFeature)?.messageString }
}
