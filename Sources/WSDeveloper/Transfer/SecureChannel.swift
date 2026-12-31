import CryptoKit
import Foundation
import Network
import WSCore

/// Encrypted, mutually authenticated link between two Macs.
///
/// Each side sends a fresh X25519 key. Everything after that is ChaCha20-Poly1305 with a separate key and counter per direction.
/// Inside the encrypted part each side signs the exchange with its long-term key, and the other side accepts it only if the key
/// is already trusted or the peer proves it knows the one-time pairing code.
actor SecureChannel {
    struct Peer: Sendable, Equatable { let key: Data, name: String, pairedNow: Bool }
    enum Role: String { case client, server }
    static let frameLimit = 8_000_000
    private let connection: NWConnection
    private var sealKey: SymmetricKey? = nil
    private var openKey: SymmetricKey? = nil
    private var sealed: UInt64 = 0
    private var opened: UInt64 = 0
    init(_ c: NWConnection) { connection = c }
    nonisolated func close() { connection.cancel() }

    func open(timeout: Double = 8) async throws {
        let once = Once(), c = connection
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
                c.stateUpdateHandler = { s in switch s {
                    case .ready: once.run { k.resume() }
                    case .failed, .waiting: once.run { k.resume(throwing: Problem("The other device could not be reached")) }
                    case .cancelled: once.run { k.resume(throwing: CancellationError()) }
                    default: break } }
                c.start(queue: .global(qos: .userInitiated))
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { once.run { c.cancel(); k.resume(throwing: Problem("The other device did not answer")) } }
            }
        } onCancel: { c.cancel() }
    }
    // MARK: Frames
    private func read(_ n: Int) async throws -> Data {
        let c = connection
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { k in
                c.receive(minimumIncompleteLength: n, maximumLength: n) { d, _, _, e in
                    if let d, d.count == n { k.resume(returning: d) } else { k.resume(throwing: e == nil || d != nil ? Problem("The other device closed the connection") : Problem("The connection was lost")) }
                }
            }
        } onCancel: { c.cancel() }
    }
    private func readFrame(limit: Int = SecureChannel.frameLimit) async throws -> Data {
        let n = try await read(4).reduce(0) { $0 << 8 | Int($1) }
        guard n > 0, n <= limit else { connection.cancel(); throw Problem("The other device sent something unexpected") }
        return try await read(n)
    }
    private func writeFrame(_ d: Data) async throws {
        let n = UInt32(d.count), head = Data([UInt8(n >> 24 & 255), UInt8(n >> 16 & 255), UInt8(n >> 8 & 255), UInt8(n & 255)]), c = connection
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in c.send(content: head + d, completion: .contentProcessed { e in if e == nil { k.resume() } else { k.resume(throwing: Problem("The connection was lost")) } }) }
        } onCancel: { c.cancel() }
    }
    private static func nonce(_ n: UInt64) -> ChaChaPoly.Nonce { var b = Data(count: 4); withUnsafeBytes(of: n.bigEndian) { b.append(contentsOf: $0) }; return try! .init(data: b) }

    func send(_ type: UInt8, _ body: Data) async throws {
        guard let sealKey else { throw Problem("The link is not ready") }
        let n = sealed; sealed += 1
        let box = try ChaChaPoly.seal(Data([type]) + body, using: sealKey, nonce: Self.nonce(n)); try await writeFrame(box.ciphertext + box.tag)
    }
    func receive() async throws -> (type: UInt8, body: Data) {
        guard let openKey else { throw Problem("The link is not ready") }
        let f = try await readFrame(); guard f.count >= 17 else { throw Problem("The other device sent something unexpected") }
        let n = opened; opened += 1
        guard let d = try? ChaChaPoly.open(.init(nonce: Self.nonce(n), ciphertext: f.dropLast(16), tag: f.suffix(16)), using: openKey), let t = d.first else { connection.cancel(); throw Problem("The connection was tampered with and has been closed") }
        return (t, Data(d.dropFirst()))
    }
    func send<T: Encodable>(json: T) async throws { try await send(0, try JSONEncoder().encode(json)) }
    func receive<T: Decodable>(json: T.Type) async throws -> T {
        let (t, d) = try await receive(); guard t == 0, let v = try? JSONDecoder().decode(T.self, from: d) else { throw Problem("The other device sent something unexpected") }; return v
    }

    // MARK: Handshake
    private struct Card: Codable { let key: Data, name: String, signature: Data, proof: Data? }
    private struct Verdict: Codable { let ok: Bool, reason: String? }
    static func proof(_ secret: Data, _ transcript: Data, _ role: Role, _ key: Data) -> Data { Data(HMAC<SHA256>.authenticationCode(for: transcript + Data(role.rawValue.utf8) + key, using: SymmetricKey(data: secret))) }

    /// `secret` is the open pairing code, if any. `trusted` answers for keys seen before.
    func handshake(_ role: Role, identity: Curve25519.Signing.PrivateKey, name: String, secret: Data?, trusted: @escaping @Sendable (Data) async -> Bool) async throws -> Peer {
        // Nobody can hold a half-open handshake.
        let c = connection, alarm = DispatchWorkItem { c.cancel() }; DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: alarm); defer { alarm.cancel() }
        let mine = Curve25519.KeyAgreement.PrivateKey(), hello = Data("WSX1".utf8) + mine.publicKey.rawRepresentation, theirs: Data
        if role == .client { try await writeFrame(hello); theirs = try await readFrame(limit: 64) } else { theirs = try await readFrame(limit: 64); try await writeFrame(hello) }
        guard theirs.count == 36, theirs.prefix(4) == Data("WSX1".utf8), let pub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirs.dropFirst(4)), let shared = try? mine.sharedSecretFromKeyAgreement(with: pub) else { throw Problem("The other device uses a different version") }
        let transcript = Data(SHA256.hash(data: role == .client ? hello + theirs : theirs + hello))
        func key(_ r: Role) -> SymmetricKey { shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript, sharedInfo: Data(("workstation " + r.rawValue).utf8), outputByteCount: 32) }
        sealKey = key(role); openKey = key(role == .client ? .server : .client)

        let id = identity.publicKey.rawRepresentation
        let card = Card(key: id, name: String(name.prefix(64)), signature: try identity.signature(for: transcript + Data(role.rawValue.utf8)), proof: secret.map { Self.proof($0, transcript, role, id) })
        func check(_ c: Card, _ r: Role) async throws -> Peer {
            guard let k = try? Curve25519.Signing.PublicKey(rawRepresentation: c.key), k.isValidSignature(c.signature, for: transcript + Data(r.rawValue.utf8)), c.key != id else { throw Problem("The other device could not prove who it is") }
            // Constant-time comparison through HMAC's own verifier.
            let paired = secret.flatMap { s in c.proof.map { HMAC<SHA256>.isValidAuthenticationCode($0, authenticating: transcript + Data(r.rawValue.utf8) + c.key, using: SymmetricKey(data: s)) } } ?? false
            let known = await trusted(c.key); guard paired || known else { throw Problem(secret == nil ? "These devices are not paired" : "The pairing code does not match") }
            return Peer(key: c.key, name: String(c.name.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint && $0.value >= 32 }.prefix(64).map(Character.init)), pairedNow: paired)
        }
        do {
            let peer: Peer
            if role == .server {
                try await send(json: card); peer = try await check(try await receive(json: Card.self), .client); try await send(json: Verdict(ok: true, reason: nil))
            } else {
                peer = try await check(try await receive(json: Card.self), .server); try await send(json: card)
                let v = try await receive(json: Verdict.self); guard v.ok else { throw Problem(v.reason ?? "The other device declined") }
            }
            return peer
        } catch { if role == .server, let p = error as? Problem { try? await send(json: Verdict(ok: false, reason: p.message)) }; throw error }
    }
}

/// One-time code. 100 random bits, so recording the exchange does not help anyone guess it.
struct PairingCode: Equatable, Sendable {
    static let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    let text: String, host: String?, port: UInt16?
    var secret: Data { Data(text.utf8) }
    var display: String { stride(from: 0, to: 20, by: 4).map { i in let s = text.index(text.startIndex, offsetBy: i); return String(text[s..<text.index(s, offsetBy: 4)]) }.joined(separator: "-") }
    static func make(host: String? = nil, port: UInt16? = nil) -> PairingCode { var g = SystemRandomNumberGenerator(); return .init(text: String((0..<20).map { _ in alphabet.randomElement(using: &g)! }), host: host, port: port) }
    /// What the QR image holds.
    var payload: String { "workstation-pair:\(text)" + (host.flatMap { h in port.map { "@\(h):\($0)" } } ?? "") }
    /// Accepts the payload or a typed code.
    static func parse(_ s: String) throws -> PairingCode {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines), host: String?, port: UInt16?
        if t.lowercased().hasPrefix("workstation-pair:") { t = String(t.dropFirst(17)) }
        if let at = t.firstIndex(of: "@") { let tail = t[t.index(after: at)...]; if let c = tail.lastIndex(of: ":") { host = String(tail[..<c]); port = UInt16(tail[tail.index(after: c)...]) }; t = String(t[..<at]) }
        t = t.uppercased().filter { $0 != "-" && !$0.isWhitespace }
        guard t.count == 20, t.allSatisfy(alphabet.contains) else { throw Problem("A pairing code has 20 letters and digits") }
        return .init(text: t, host: host, port: port)
    }
}
