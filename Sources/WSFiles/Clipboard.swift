import AppKit
import CryptoKit
import Vision
import WSCore

public struct Clip: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable { case text = "Text", image = "Image", files = "Files" }
    public var id = UUID().uuidString
    public var date = Date.now
    public var kind: Kind
    public var text: String? = nil
    public var files: [String] = []
    public var app: String? = nil
    public var pinned = false
    public var collection: String? = nil
    public var digest: String
    /// Text found in an image, when asked for.
    public var recognized: String? = nil
    public var title: String {
        switch kind {
        case .text: String((text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        case .image: recognized.map { String($0.prefix(120)) } ?? "Image"
        case .files: files.count == 1 ? (files[0] as NSString).lastPathComponent : "\(files.count) files"
        }
    }
    var searchable: String { [text, recognized, collection, files.joined(separator: " ")].compactMap { $0 }.joined(separator: " ") }
}

/// Encrypted history. Text, file names, app names and images are all sealed before they reach SQLite.
@MainActor @Observable
public final class ClipStore {
    public private(set) var clips: [Clip] = []
    /// Set when the Keychain refuses the key. Nothing is stored then.
    public private(set) var problem: String?
    @ObservationIgnored private let db: Database
    @ObservationIgnored private let secrets: SecretStore
    @ObservationIgnored private var vault: Vault?
    public init(db: Database, secrets: SecretStore) {
        self.db = db; self.secrets = secrets
        _ = try? db.run("CREATE TABLE IF NOT EXISTS clips(id TEXT PRIMARY KEY, t REAL, body BLOB, image BLOB)")
    }
    /// Opens the key on first real use, so a Mac that never turns this on never sees a Keychain request.
    public func open() {
        guard vault == nil else { return }
        do {
            let v = try Vault(secrets: secrets, name: "clipboard"); vault = v; problem = nil
            clips = try db.run("SELECT body FROM clips ORDER BY t DESC").compactMap { r in r["body"]?.data.flatMap { try? v.open($0) }.flatMap { try? JSONDecoder().decode(Clip.self, from: $0) } }
        } catch { problem = error.localizedDescription }
    }
    public func image(_ c: Clip) -> Data? { (try? db.run("SELECT image FROM clips WHERE id=?", [.text(c.id)]).first?["image"]?.data).flatMap { $0 }.flatMap { try? vault?.open($0) } }
    private func write(_ c: Clip, image: Data?) {
        guard let vault, let body = try? vault.seal(JSONEncoder().encode(c)) else { return }
        _ = try? db.run("INSERT INTO clips(id,t,body,image) VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET t=excluded.t, body=excluded.body, image=COALESCE(excluded.image,image)",
                        [.text(c.id), .real(c.date.timeIntervalSince1970), .blob(body), image.flatMap { try? vault.seal($0) }.map { .blob($0) } ?? .null])
    }
    static func digest(_ kind: Clip.Kind, _ d: Data) -> String { SHA256.hash(data: Data(kind.rawValue.utf8) + d).map { String(format: "%02x", $0) }.joined() }

    /// The same content moves to the top instead of appearing twice.
    @discardableResult
    public func add(kind: Clip.Kind, text: String? = nil, files: [String] = [], image: Data? = nil, app: String? = nil, date: Date = .now) -> Clip? {
        open(); guard vault != nil else { return nil }
        let digest = Self.digest(kind, image ?? Data((text ?? files.joined(separator: "\n")).utf8))
        if let i = clips.firstIndex(where: { $0.digest == digest }) {
            var c = clips.remove(at: i); c.date = date; clips.insert(c, at: 0); write(c, image: nil); return c
        }
        let c = Clip(date: date, kind: kind, text: text, files: files, app: app, digest: digest)
        clips.insert(c, at: 0); write(c, image: image); return c
    }
    func merge(_ c: Clip, image: Data?) { open(); guard vault != nil, !clips.contains(where: { $0.digest == c.digest }) else { return }
        clips.append(c); clips.sort { $0.date > $1.date }; write(c, image: image) }
    public func update(_ id: String, _ edit: (inout Clip) -> Void) {
        guard let i = clips.firstIndex(where: { $0.id == id }) else { return }
        edit(&clips[i]); write(clips[i], image: nil)
    }
    public func remove(_ ids: Set<String>) { clips.removeAll { ids.contains($0.id) }; for i in ids { _ = try? db.run("DELETE FROM clips WHERE id=?", [.text(i)]) } }
    /// Pins and collections are kept.
    public func clear() { remove(Set(clips.filter { !$0.pinned && $0.collection == nil }.map(\.id))) }
    public func prune(limit: Int, days: Int, now: Date = .now) {
        let loose = clips.filter { !$0.pinned && $0.collection == nil }
        let old = loose.filter { now.timeIntervalSince($0.date) > Double(days) * 86400 }, extra = loose.dropFirst(max(1, limit))
        remove(Set(old.map(\.id)).union(extra.map(\.id)))
    }
    public func search(_ q: String) -> [Clip] {
        let q = q.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? clips : clips.filter { $0.searchable.localizedCaseInsensitiveContains(q) || Fuzzy.score(q, String($0.title.prefix(60))) > 0.6 }
    }
    public var collections: [String] { Set(clips.compactMap(\.collection)).sorted() }
}

public enum TextChange: String, CaseIterable, Sendable {
    case upper = "UPPERCASE", lower = "lowercase", title = "Title Case", trim = "Trim spaces", oneLine = "Join lines", sort = "Sort lines", unique = "Remove repeated lines", slug = "Slug",
         json = "Format JSON", urlEncode = "URL encode", urlDecode = "URL decode", base64 = "Base64 encode", unbase64 = "Base64 decode", cleanLink = "Remove link tracking"
    public func apply(_ s: String) throws -> String {
        let lines = s.components(separatedBy: .newlines)
        switch self {
        case .upper: return s.uppercased(); case .lower: return s.lowercased(); case .title: return s.capitalized
        case .trim: return lines.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        case .oneLine: return lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        case .sort: return lines.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.joined(separator: "\n")
        case .unique: var seen: Set<String> = []; return lines.filter { seen.insert($0).inserted }.joined(separator: "\n")
        case .slug: return s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: "-")
        case .json:
            guard let o = try? JSONSerialization.jsonObject(with: Data(s.utf8), options: .fragmentsAllowed) else { throw Problem("This is not valid JSON") }
            return String(decoding: try JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]), as: UTF8.self)
        case .urlEncode: return s.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._~"))) ?? s
        case .urlDecode: guard let r = s.removingPercentEncoding else { throw Problem("This is not URL-encoded text") }; return r
        case .base64: return Data(s.utf8).base64EncodedString()
        case .unbase64: guard let d = Data(base64Encoded: s.trimmingCharacters(in: .whitespacesAndNewlines)), let r = String(data: d, encoding: .utf8) else { throw Problem("This is not Base64 text") }; return r
        case .cleanLink:
            guard var c = URLComponents(string: s.trimmingCharacters(in: .whitespacesAndNewlines)), c.host != nil else { throw Problem("This is not a link") }
            let bad: Set<String> = ["fbclid", "gclid", "igshid", "mc_cid", "mc_eid", "msclkid", "si", "ref_src"]
            let kept = c.queryItems?.filter { !$0.name.lowercased().hasPrefix("utm_") && !bad.contains($0.name.lowercased()) }
            c.queryItems = kept?.isEmpty == false ? kept : nil; return c.string ?? s
        }
    }
}

public enum OCR {
    public static func text(in image: Data) async throws -> String {
        let r = VNRecognizeTextRequest(); r.recognitionLevel = .accurate; r.usesLanguageCorrection = true
        try VNImageRequestHandler(data: image).perform([r])
        return (r.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}

/// Decides what may be kept, and reads one pasteboard. Never runs unless told to.
@MainActor
public final class ClipReader {
    static let own = NSPasteboard.PasteboardType("app.workstation.clip")
    static let forbidden = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword", "de.petermaurer.TransientPasteboardType", "com.typeit4me.clipping", "Pasteboard generator type"].map { NSPasteboard.PasteboardType(rawValue: $0) }
    static let source = NSPasteboard.PasteboardType("org.nspasteboard.source")
    public static let passwordManagers = ["com.apple.Passwords", "com.apple.keychainaccess", "com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop", "org.keepassxc.keepassxc", "com.dashlane.dashlanephonefinal", "com.lastpass.LastPass", "me.proton.pass.electron", "in.sinew.Enpass-Desktop", "com.nordpass.macos", "com.markmcguill.strongbox.mac", "com.markmcguill.strongbox"]
    private let board: NSPasteboard
    private var seen: Int, previousApp: String?
    /// Starts from now. What was on the clipboard before stays unread.
    public init(_ board: NSPasteboard) { self.board = board; seen = board.changeCount }
    public enum Outcome: Equatable { case nothing, skipped(String), kept(String) }

    public func poll(into store: ClipStore, front: String?, excluded: Set<String>, maxBytes: Int = 10_000_000) -> Outcome {
        defer { previousApp = front }
        guard board.changeCount != seen else { return .nothing }
        seen = board.changeCount
        let types = board.types ?? []
        if types.contains(Self.own) { return .skipped("Copied by Workstation") }
        if types.contains(where: Self.forbidden.contains) { return .skipped("Marked private by its app") }
        let app = board.string(forType: Self.source) ?? front
        // The person may have switched away between two checks, so the previous app counts too.
        let hidden = excluded.union(Self.passwordManagers).map { $0.lowercased() }
        if [app, front, previousApp].compactMap({ $0?.lowercased() }).contains(where: hidden.contains) { return .skipped("Excluded app") }
        var clip: Clip?
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty { clip = store.add(kind: .files, files: urls.map(\.path), app: app) }
        else if let s = board.string(forType: .string), !s.isEmpty { guard s.utf8.count <= maxBytes else { return .skipped("Too large") }; clip = store.add(kind: .text, text: s, app: app) }
        else if let d = board.data(forType: .png) ?? board.data(forType: .tiff).flatMap({ NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }) { guard d.count <= maxBytes else { return .skipped("Too large") }; clip = store.add(kind: .image, image: d, app: app) }
        return clip.map { .kept($0.id) } ?? .skipped("Nothing usable")
    }
    /// Puts a clip back. Plain text drops fonts, links and file references.
    public func put(_ c: Clip, image: Data?, plain: Bool = false) {
        board.clearContents()
        switch c.kind {
        case .text: board.setString(c.text ?? "", forType: .string)
        case .files where !plain: board.writeObjects(c.files.map { URL(filePath: $0) as NSURL })
        case .files: board.setString(c.files.joined(separator: "\n"), forType: .string)
        case .image where plain: board.setString(c.recognized ?? "", forType: .string)
        case .image: if let image { board.setData(image, forType: .png) }
        }
        board.addTypes([Self.own], owner: nil); board.setData(Data(), forType: Self.own)
        seen = board.changeCount
    }
}

/// Pinned clips and collections in one passphrase-encrypted file inside a folder the person already syncs.
@MainActor
public enum ClipSync {
    struct Entry: Codable { let clip: Clip, image: Data? }
    static let fileName = "Workstation Clips.wsclips"
    public static func run(_ store: ClipStore, folder: URL, passphrase: String) throws -> (sent: Int, received: Int) {
        guard passphrase.count >= 8 else { throw Problem("Use a passphrase of at least 8 characters") }
        guard Files.exists(folder) else { throw Problem("The sync folder is not there") }
        store.open(); if let p = store.problem { throw Problem(p) }
        let file = folder.appending(path: fileName); var received = 0
        // An unreadable file is not a missing one. Writing over it would lose the other Mac's clips.
        if (try? FileManager.default.attributesOfItem(atPath: file.path)) != nil {
            let d: Data
            do { d = try Data(contentsOf: file) } catch { throw Problem("The synced clips cannot be read right now. Nothing was changed. \(error.localizedDescription)") }
            guard d.count > 16, let plain = try? Vault(passphrase: passphrase, salt: Data(d.prefix(16))).open(Data(d.dropFirst(16))), let list = try? JSONDecoder().decode([Entry].self, from: plain) else { throw Problem("The passphrase does not open the synced clips") }
            for e in list where !store.clips.contains(where: { $0.digest == e.clip.digest }) { store.merge(e.clip, image: e.image); received += 1 }
        }
        let mine = store.clips.filter { $0.pinned || $0.collection != nil }.map { Entry(clip: $0, image: store.image($0)) }
        let salt = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        try (salt + Vault(passphrase: passphrase, salt: salt).seal(JSONEncoder().encode(mine))).write(to: file, options: .atomic)
        return (mine.count, received)
    }
}
