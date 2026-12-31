import CryptoKit
import Foundation
import Network
import Testing
@testable import WSCore
@testable import WSDeveloper

// Loopback only. Nothing here announces or looks for a service.
@Suite struct NetworkInfoTests {
    @Test func loopbackIsListedWithCounters() throws {
        let l = try #require(NetworkInfo.interfaces().first { $0.device == "lo0" }); #expect(l.ipv4.contains("127.0.0.1") && l.isUp); #expect(NetworkInfo.counters()["lo0"] != nil)
    }
    @Test func pingAndConnectOnLoopback() async throws {
        let p = try await NetworkInfo.ping("127.0.0.1", count: 3); #expect(p.received == 3 && (p.average ?? 999) < 100 && p.jitter != nil)
        let s = try await StubServer { _ in .silent }; #expect(try await NetworkInfo.connectTime("127.0.0.1", port: s.url.port!) < 1); await #expect(throws: Problem.self) { try await NetworkInfo.connectTime("127.0.0.1", port: 1) }
        #expect(try await NetworkInfo.resolve("localhost").contains("127.0.0.1")); for bad in ["-f", "a b", "", "x;ls"] { #expect(throws: Problem.self) { try NetworkInfo.validHost(bad) } }
    }
    @Test func parsesToolOutput() throws {
        let p = try #require(NetworkInfo.parsePing("64 bytes: time=10.0 ms\n64 bytes: time=14.0 ms\n3 packets transmitted, 2 packets received, 33.3% packet loss")); #expect(p.average == 12 && p.jitter == 4 && abs(p.loss - 1.0 / 3) < 0.001); #expect(NetworkInfo.parsePing("nope") == nil)
        let s = try NetworkInfo.parseSpeed(#"{"dl_throughput":100000000.5,"ul_throughput":20000000,"base_rtt":12.5}"#); #expect(s.down == 100_000_000.5 && s.latency == 12.5 && s.responsiveness == nil); #expect(throws: Problem.self) { try NetworkInfo.parseSpeed("{}") }
        #expect(NetworkInfo.parseNettop(",bytes_in,bytes_out,\nSafari.5,10,20,\nSafari.6,1,2,\ncom.x.y.9,100,0,\nidle.1,0,0,\n") == [.init(name: "com.x.y", received: 100, sent: 0), .init(name: "Safari", received: 11, sent: 22)])
        #expect(NetworkInfo.parseARP("? (192.168.1.1) at a:b:c:d:e:f on en0 ifscope [ethernet]\n? (224.0.0.251) at 1:0:5e:0:0:fb on en0\n? (192.168.1.9) at (incomplete) on en0") == [.init(address: "192.168.1.1", hardware: "0a:0b:0c:0d:0e:0f", device: "en0")])
    }
    /// Reads this Mac's own tables. Sends nothing.
    @Test func routeDnsAndNeighborsAreReadLocally() async throws {
        if let r = NetworkInfo.primary() { #expect(NetworkInfo.interfaces().contains { $0.device == r.device }) }
        if let d = NetworkInfo.dns() { #expect(!d.servers.isEmpty || !d.search.isEmpty || d.domain != nil) }
        #expect(try await NetworkInfo.neighbors().allSatisfy { $0.hardware.count == 17 })
    }
    @Test func usageLedgerSurvivesRestarts() {
        var l = UsageLedger(); let d = Date.now, k = UsageLedger.day(d); l.record(["en0": (1000, 100), "lo0": (9, 9)], at: d); #expect(l.days[k] == [0, 0])
        l.record(["en0": (1500, 150), "lo0": (99, 99)], at: d); #expect(l.days[k] == [500, 50]); l.record(["en0": (70, 7)], at: d); #expect(l.days[k] == [570, 57])
    }
    @MainActor @Test func networkModuleIsQuietByDefault() async {
        let s = WSCore.Suite.testing(modules: [NetworkModule.self]), m = s.host.module(NetworkModule.self)!; #expect(m.scope.activeCount == 0)
        m.pathChanged(false, "Wi-Fi"); #expect(s.notices.items.isEmpty); m.pathChanged(true, "Wi-Fi"); #expect(s.notices.items.first?.title == "Back online over Wi-Fi")
        guard case .needsConfirmation = await s.commands.run("network.speedTest") else { Issue.record("no preview"); return }
    }
}

@MainActor @Suite struct TransferTests {
    @MainActor private struct Side {
        let folder = TempFolder(), suite = WSCore.Suite.testing()
        let node: TransferNode
        init(_ name: String) throws { node = try TransferNode(settings: suite.settings, secrets: suite.secrets, directory: folder.url.appending(path: "data"), name: name, destination: folder.url.appending(path: "in"), loopbackOnly: true) }
        var end: NWEndpoint { .hostPort(host: "127.0.0.1", port: .init(rawValue: node.port!)!) }
        func got(_ p: String) -> String? { try? String(contentsOf: folder.url.appending(path: "in/" + p), encoding: .utf8) }
    }
    private func pair() async throws -> (Side, Side, TrustedDevice) {
        let a = try Side("A"), b = try Side("B"); try await b.node.start(); b.node.showCode(); let d = try await a.node.pair(b.end, code: b.node.code!); #expect(await eventually { b.node.trusted.count == 1 }); return (a, b, d)
    }
    private func answer(_ n: TransferNode, _ yes: Bool = true) -> Task<Void, Never> { Task { if await eventually(5, { !n.offers.isEmpty }) { n.offers.first?.answer(yes) } } }

    @Test func pairingNeedsTheRightCodeOnce() async throws {
        let (a, b, d) = try await pair(); #expect(d.name == "B"); #expect(b.node.trusted[0].name == "A"); #expect(await eventually { b.node.code == nil }); #expect(a.node.trusted[0].fingerprint.count == 17)
        let c = try Side("C"); await #expect(throws: Problem.self) { try await c.node.pair(b.end, code: .make()) }
        b.node.showCode(); for _ in 0..<6 { _ = try? await c.node.pair(b.end, code: .make()) }
        #expect(b.node.trusted.count == 1 && c.node.trusted.isEmpty); #expect(await eventually { b.node.code == nil })
    }
    @Test func sendsFoldersAndNeverOverwrites() async throws {
        let (a, b, d) = try await pair(); a.folder.file("out/Set/one.txt", "1"); a.folder.file("out/Set/deep/two.txt", "2"); a.folder.file("out/Set/empty")
        try FileManager.default.createSymbolicLink(at: a.folder.url.appending(path: "out/Set/link"), withDestinationURL: a.folder.url); b.folder.file("in/Set/mine.txt", "keep")
        let t = answer(b.node); try await a.node.send([a.folder.url.appending(path: "out/Set")], to: d, at: b.end); await t.value
        #expect(b.got("Set 2/one.txt") == "1" && b.got("Set 2/deep/two.txt") == "2" && b.got("Set 2/empty") == ""); #expect(!FileManager.default.fileExists(atPath: b.folder.url.appending(path: "in/Set 2/link").path)); #expect(b.got("Set/mine.txt") == "keep")
        #expect(a.node.history[0].state == .done && a.node.history[0].files == 3); #expect(await eventually { b.node.history.first?.state == .done }); #expect(b.node.active.isEmpty)
    }
    @Test func declinedOffersMoveNothing() async throws {
        let (a, b, d) = try await pair(), f = a.folder.file("x.txt", "x"), t = answer(b.node, false)
        await #expect(throws: Problem.self) { try await a.node.send([f], to: d, at: b.end) }; await t.value; #expect(b.got("x.txt") == nil); #expect(a.node.history[0].state == .declined)
    }
    @Test func interruptedTransfersResume() async throws {
        let (a, b, d) = try await pair(); b.node.trusted[0].acceptsWithoutAsking = true
        let big = a.folder.url.appending(path: "big.bin"), data = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) }); try data.write(to: big)
        a.node.stopAfter = 1_000_000; await #expect(throws: CancellationError.self) { try await a.node.send([big], to: d, at: b.end) }
        #expect(a.node.history[0].state == .cancelled); #expect(await eventually { b.node.active.isEmpty && b.node.history.first?.state == .failed }); #expect(!FileManager.default.fileExists(atPath: b.folder.url.appending(path: "in/big.bin").path))
        // Two thirds is enough only if the first third was kept.
        a.node.stopAfter = 2_100_000; try await a.node.send([big], to: d, at: b.end); #expect(try Data(contentsOf: b.folder.url.appending(path: "in/big.bin")) == data)
    }
    @Test func progressIsReportedWhileMoving() async throws {
        let (a, b, d) = try await pair(); b.node.trusted[0].acceptsWithoutAsking = true; let big = a.folder.url.appending(path: "big.bin"); try Data(count: 48_000_000).write(to: big)
        let t = Task { try await a.node.send([big], to: d, at: b.end) }; var seen: [Int64] = []; while a.node.history.isEmpty { if let i = a.node.active.first, i.state == .moving { seen.append(i.moved) }; try await Task.sleep(for: .milliseconds(5)) }
        try await t.value; #expect(seen.contains { $0 > 0 && $0 < 48_000_000 }); #expect(seen == seen.sorted()); #expect(a.node.history[0].moved == 48_000_000)
    }
    @Test func cancelStopsTheTransfer() async throws {
        let (a, b, d) = try await pair(), f = a.folder.file("x.txt", "x"), t = Task { try await a.node.send([f], to: d, at: b.end) }; #expect(await eventually { !b.node.offers.isEmpty })
        a.node.cancel(a.node.active[0].id); await #expect(throws: CancellationError.self) { try await t.value }; #expect(a.node.history[0].state == .cancelled); b.node.stop(); #expect(b.node.offers.isEmpty && !b.node.isOn)
    }
    @Test func forgottenDevicesAreRefused() async throws {
        let (a, b, d) = try await pair(), f = a.folder.file("x.txt", "x"); b.node.forget(b.node.trusted[0]); await #expect(throws: Problem.self) { try await a.node.send([f], to: d, at: b.end) }; #expect(b.node.offers.isEmpty && b.got("x.txt") == nil)
    }
    @Test func clipboardTextAlwaysAsks() async throws {
        let (a, b, d) = try await pair(); b.node.trusted[0].acceptsWithoutAsking = true; let t = answer(b.node); try await a.node.send(text: "hello", to: d, at: b.end); await t.value
        #expect(b.node.notes.map(\.text) == ["hello"]); #expect(!b.node.history.contains { ($0.title + ($0.note ?? "")).contains("hello") })
    }
    @Test func unsafeOffersAreRejectedWhole() throws {
        func m(_ p: [String], size: Int64 = 1, hash: String = String(repeating: "a", count: 64)) -> Manifest { Manifest(files: p.map { .init(path: $0, size: size, sha256: hash) }) }
        for p in ["../x", "/etc/x", "a/../../x", "a//b", ".", "a/.", "a\\b", "a\nb", ""] { #expect(throws: Problem.self) { try m(["ok", p]).validate(free: nil) } }
        for bad in [m(["A.txt", "a.txt"]), m(["a"], size: -1), m(["a", "b"], size: .max), m(["a"], hash: "x"), m([])] { #expect(throws: Problem.self) { try bad.validate(free: nil) } }
        #expect(throws: Problem.self) { try m(["a"], size: 1 << 50).validate(free: 1 << 40) }; try m(["a/b.txt", "a/c"]).validate(free: 1 << 40); #expect(m(["a"]).id == m(["a"]).id && m(["a"]).id != m(["b"]).id)
    }
    @Test func damagedFilesAreDiscarded() throws {
        let t = TempFolder(), hash = SHA256.hash(data: Data("abc".utf8)).map { String(format: "%02x", $0) }.joined(), box = Inbox(staging: t.url.appending(path: "s"), manifest: Manifest(files: [.init(path: "a/x", size: 3, sha256: hash)]))
        var h = try box.open(0); try h.write(contentsOf: Data("abX".utf8)); try h.close(); #expect(throws: Problem.self) { try box.finish(0) }; #expect(box.offsets() == [0])
        h = try box.open(0); try h.write(contentsOf: Data("abc".utf8)); try h.close(); #expect(box.offsets() == [3]); try box.finish(0)
        let out = try box.deliver(to: t.url.appending(path: "d")); #expect(try String(contentsOf: out[0].appending(path: "x"), encoding: .utf8) == "abc"); #expect(!FileManager.default.fileExists(atPath: box.staging.path))
    }
    /// Two channels joined by a relay that flips one bit after the handshake.
    @Test func tamperingClosesTheChannel() async throws {
        let relay = try await Relay(), code = Data("code".utf8), ka = Curve25519.Signing.PrivateKey(), kb = Curve25519.Signing.PrivateKey()
        let server = Task {
            let c = SecureChannel(try await relay.accepted()); try await c.open(); _ = try await c.handshake(.server, identity: kb, name: "b", secret: code) { _ in false }
            let one = try await c.receive().body, two = try? await c.receive().body; return (one, two)
        }
        let c = SecureChannel(NWConnection(host: "127.0.0.1", port: relay.front, using: .tcp)); try await c.open()
        let p = try await c.handshake(.client, identity: ka, name: "a", secret: code) { _ in false }; #expect(p.pairedNow && p.name == "b" && p.key == kb.publicKey.rawRepresentation)
        try await c.send(1, Data("plain words".utf8)); try await Task.sleep(for: .milliseconds(100)); #expect(relay.seen.count > 100 && relay.seen.range(of: Data("plain words".utf8)) == nil)
        relay.corrupt = true; try await c.send(1, Data("second".utf8)); let (one, two) = try await server.value; #expect(one == Data("plain words".utf8)); #expect(two == nil); c.close()
    }
    @Test func pairingCodesSurviveTypingAndScanning() throws {
        let c = PairingCode.make(host: "10.0.0.2", port: 5000); #expect(try PairingCode.parse(c.payload) == c); #expect(try PairingCode.parse(" " + c.display.lowercased() + "\n").text == c.text); #expect(throws: Problem.self) { try PairingCode.parse("ABC") }
        #expect(QR.read(try #require(QR.image(c.payload))) == c.payload)
    }
    @Test func transferIsOffUntilStarted() async throws {
        let s = WSCore.Suite.testing(modules: [TransferModule.self]); #expect(!TransferModule.info.defaultOn); s.host.setOn("transfer", true); let m = s.host.module(TransferModule.self)!; #expect(m.node?.isOn == false)
        #expect(!(await s.commands.run("transfer.send", inputs: ["device": "x", "path": "/tmp"]).succeeded)); #expect(await s.commands.run("transfer.start").succeeded); #expect(m.node?.port != nil); s.host.setOn("transfer", false); #expect(m.node?.isOn == false)
    }
}

/// Man in the middle on loopback.
final class Relay: @unchecked Sendable {
    private let listener: NWListener, back: NWListener, lock = NSLock()
    private var _seen = Data(), _corrupt = false, inner: NWConnection?, open: [NWConnection] = []
    var front: NWEndpoint.Port { listener.port! }
    var seen: Data { lock.withLock { _seen } }
    var corrupt: Bool { get { lock.withLock { _corrupt } } set { lock.withLock { _corrupt = newValue } } }
    init() async throws {
        func make() throws -> NWListener { let p = NWParameters.tcp; p.requiredInterfaceType = .loopback; return try NWListener(using: p) }
        listener = try make(); back = try make(); back.newConnectionHandler = { [weak self] c in self?.lock.withLock { self?.inner = c } }
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return }; let o = NWConnection(host: "127.0.0.1", port: self.back.port!, using: .tcp); self.lock.withLock { self.open = [c, o] }
            c.start(queue: .global()); o.start(queue: .global()); self.pump(c, o, true); self.pump(o, c, false)
        }
        for l in [listener, back] { let once = Once(); await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in l.stateUpdateHandler = { if case .ready = $0 { once.run { k.resume() } } }; l.start(queue: .global()) } }
    }
    func accepted() async throws -> NWConnection { for _ in 0..<300 { if let c = lock.withLock({ inner }) { return c }; try await Task.sleep(for: .milliseconds(10)) }; throw Problem("no connection") }
    private func pump(_ a: NWConnection, _ b: NWConnection, _ watch: Bool) {
        a.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] d, _, _, _ in
            guard let self, var d else { b.cancel(); return }
            if watch { self.lock.withLock { self._seen.append(d); if self._corrupt { d[d.endIndex - 1] ^= 1 } } }
            b.send(content: d, completion: .contentProcessed { _ in }); self.pump(a, b, watch)
        }
    }
    deinit { listener.cancel(); back.cancel(); open.forEach { $0.cancel() } }
}
