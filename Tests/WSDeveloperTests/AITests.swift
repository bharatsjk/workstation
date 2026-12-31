import Darwin
import Foundation
import Testing
@testable import WSCore
@testable import WSDeveloper

// Every server here is a stub on loopback, except in the opt-in read-only test.
private func ollama(_ s: StubServer) -> Ollama { Ollama(base: s.url, timeout: 0.6) }
@Sendable private func standard(_ r: StubServer.Request) -> StubServer.Reply {
    switch r.path {
    case "/api/version": .json(#"{"version":"9.9"}"#)
    case "/api/tags": .json(#"{"models":[{"name":"m:1","size":1000,"details":{"family":"f"}}]}"#)
    case "/api/ps": .json(#"{"models":[{"name":"m:1","size":1000,"size_vram":900,"expires_at":"2026-12-30T10:00:00.123456789-08:00","context_length":4096}]}"#)
    case "/api/show": .json(#"{"model_info":{"a.block_count":10,"a.attention.head_count":8,"a.attention.head_count_kv":4,"a.embedding_length":64,"a.context_length":8192,"a.name":"x"}}"#)
    case "/api/generate": .json(#"{"response":"It is blue [1].","done":true,"eval_count":100,"eval_duration":2000000000,"prompt_eval_count":10,"prompt_eval_duration":100000000,"load_duration":500000000}"#)
    default: .status(404, #"{"error":"no such thing"}"#)
    }
}

@Suite struct OllamaTests {
    @Test func offlineSlowAndMalformedServersFailQuickly() async throws {
        await #expect(throws: Problem("Ollama is not running")) { try await Ollama(base: URL(string: "http://127.0.0.1:1")!, timeout: 0.6).version() }
        let slow = try await StubServer { _ in .silent }, start = Date.now
        await #expect(throws: Problem("Ollama did not answer in time")) { try await ollama(slow).loaded() }; #expect(Date.now.timeIntervalSince(start) < 3)
        for bad: StubServer.Reply in [.json("<html>"), .json(#"{"models":3}"#), .status(500, "oops"), .raw(Data("garbage\r\n\r\n".utf8))] {
            let s = try await StubServer { _ in bad }; await #expect(throws: Problem.self) { try await ollama(s).models() }
        }
        // Another host is refused before anything is sent.
        await #expect(throws: Problem.self) { try await Ollama(base: URL(string: "http://192.0.2.1:11434")!, timeout: 0.6).version() }
    }
    @Test func readsModelsAndLoadedState() async throws {
        let s = try await StubServer(standard), c = ollama(s); #expect(try await c.version() == "9.9"); #expect(try await c.models().map(\.name) == ["m:1"])
        let l = try await c.loaded()[0]; #expect(l.size == 1000 && l.expires != nil)
        let shape = try await c.shape("m:1"); #expect(shape == .init(layers: 10, heads: 8, kvHeads: 4, embedding: 64, headLength: nil, maxContext: 8192))
        #expect(ModelMemory.estimate(weights: 5, shape: shape, context: 1000).cache == Int64(1_280_000)); #expect(ModelMemory.estimate(weights: 5, shape: .init(), context: 1).cache == nil)
    }
    @Test func loadAndUnloadOnlyChangeKeepAlive() async throws {
        let s = try await StubServer(standard), c = ollama(s); try await c.load("m:1", context: 2048); try await c.unload("m:1"); let r = s.requests.map(\.json)
        #expect(r[0]["keep_alive"] as? String == "5m"); #expect((r[0]["options"] as? [String: Any])?["num_ctx"] as? Int == 2048); #expect(r[1]["keep_alive"] as? Int == 0); #expect(r.allSatisfy { $0["prompt"] == nil })
    }
    @MainActor @Test func pullReportsProgressErrorsAndCancel() async throws {
        let good = try await StubServer { _ in .stream([#"{"status":"pulling","completed":50,"total":100}"#, #"{"status":"success"}"#]) }; var seen: [String] = []
        try await ollama(good).pull("m") { seen.append($0.status ?? "") }; #expect(seen.last == "success")
        let bad = try await StubServer { _ in .stream([#"{"error":"file does not exist"}"#]) }; await #expect(throws: Problem("file does not exist")) { try await ollama(bad).pull("m") { _ in } }
        let cut = try await StubServer { _ in .stream([#"{"status":"pulling"}"#]) }; await #expect(throws: Problem.self) { try await ollama(cut).pull("m") { _ in } }
        let hang = try await StubServer { _ in .silent }, t = Task { try await ollama(hang).pull("m") { _ in } }
        #expect(await eventually { hang.requests.count == 1 }); t.cancel(); await #expect(throws: CancellationError.self) { try await t.value }
    }
    @Test func idleMeansWatchedAndQuiet() {
        func model(_ e: String?) -> Ollama.Loaded { .init(name: "m", size: 1, size_vram: 1, expires_at: e, context_length: nil) }
        func isIdle(_ v: IdleJudge.Verdict) -> Bool { if case .idle = v { true } else { false } }
        let t = Date.now; var j = IdleJudge(); #expect(!isIdle(j.verdict("m", cpu: 0, threshold: 600, now: t)))
        j.observe([model("2026-12-30T10:00:00Z")], at: t); #expect(!isIdle(j.verdict("m", cpu: 0, threshold: 600, now: t + 599))); #expect(isIdle(j.verdict("m", cpu: 0, threshold: 600, now: t + 601)))
        #expect(!isIdle(j.verdict("m", cpu: nil, threshold: 600, now: t + 601))); #expect(j.verdict("m", cpu: 0.5, threshold: 600, now: t + 601) == .active("Ollama is working right now"))
        // A request moves the expiry, which starts the wait again.
        j.observe([model("2026-12-30T10:05:00Z")], at: t + 500); #expect(!isIdle(j.verdict("m", cpu: 0, threshold: 600, now: t + 700)))
        j.observe([model(nil)], at: t + 800); #expect(!isIdle(j.verdict("m", cpu: 0, threshold: 1, now: t + 9999)))
    }
    @Test func storageAndRuntimeDetection() throws {
        let t = TempFolder(); t.file("models/manifests/registry/library/m/1", "{}"); t.file("models/blobs/x", String(repeating: "a", count: 8000))
        let s = ModelStorage.inspect(t.url.appending(path: "models")); #expect(s.exists && s.models == 1 && (s.bytes ?? 0) >= 8000 && !s.isExternal)
        let gone = ModelStorage.inspect(URL(filePath: "/Volumes/NoSuchDrive-\(UUID())/models")); #expect(gone.volumeMissing && gone.isExternal && gone.bytes == nil)
        let f = t.file("bin/mlx_lm.generate"), bin = [t.url.appending(path: "bin")]; #expect(MLXRuntime.find(home: t.url, extra: bin)?.path != f.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path); #expect(MLXRuntime.find(home: t.url, extra: bin)?.path == f.path)
        if let g = GPU.utilization() { #expect((0...1).contains(g)) }
    }
}

@Suite struct LiveOllamaTests {
    /// Reads version, library and loaded models from this Mac's server. Loads nothing. Run with WS_LIVE_OLLAMA=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["WS_LIVE_OLLAMA"] != nil)) func liveServerIsReadable() async throws {
        let c = Ollama(); #expect(!(try await c.version()).isEmpty); #expect(try await c.models().allSatisfy { !$0.name.isEmpty && ($0.size ?? 0) > 0 }); _ = try await c.loaded()
    }
}

@MainActor @Suite struct AIModuleTests {
    private func rig(_ server: StubServer? = nil, cpu: Double? = 0) -> (WSCore.Suite, AIModule) {
        let s = WSCore.Suite.testing(modules: [AIModule.self]), m = s.host.module(AIModule.self)!; m.client = server.map(ollama); m.cpu = { cpu }; return (s, m)
    }
    private func unloads(_ s: StubServer) -> Int { s.requests.filter { $0.json["keep_alive"] as? Int == 0 }.count }

    @Test func demoDataNeverReachesARealServer() async { let (s, m) = rig(); #expect(m.client == nil); #expect(!(await s.commands.run("ai.status").succeeded)); #expect(m.scope.activeCount == 0) }
    @Test func statusReportsLoadedModels() async throws { let v = try await StubServer(standard), (s, _) = rig(v); #expect(await s.commands.run("ai.status").message.contains("m:1")) }
    @Test func unloadIdleRefusesRecentOrUnknownActivity() async throws {
        let v = try await StubServer(standard)
        for c in [0, 0.9, nil] as [Double?] { let (s, m) = rig(v, cpu: c); await m.refresh(); #expect(!(await s.commands.run("ai.unloadIdle", confirmed: true).succeeded)) }
        #expect(unloads(v) == 0); let (s, m) = rig(v); m.idleMinutes = 0; await m.refresh()
        guard case .needsConfirmation = await s.commands.run("ai.unloadIdle") else { Issue.record("no preview"); return }
        #expect(unloads(v) == 0); #expect(await s.commands.run("ai.unloadIdle", confirmed: true).succeeded); #expect(unloads(v) == 1)
    }
    @Test func watchingUnloadsOnlyWhenAsked() async throws {
        let v = try await StubServer(standard), (_, m) = rig(v); m.idleMinutes = 0; await m.watchTick(); #expect(unloads(v) == 0); m.autoUnload = true; await m.watchTick(); #expect(unloads(v) == 1)
        m.setWatching(true); #expect(m.scope.activeCount > 0); m.setWatching(false); #expect(!m.autoUnload)
    }
    @Test func pullShowsASizeWarningFirst() async throws {
        let v = try await StubServer { r in r.path == "/api/pull" ? .stream([#"{"status":"success"}"#]) : standard(r) }, (s, _) = rig(v)
        guard case .needsConfirmation(let p) = await s.commands.run("ai.pull", inputs: ["model": "x:1"]) else { Issue.record("no preview"); return }
        #expect(p.warning?.contains("GB") == true); #expect(v.requests.isEmpty); #expect(await s.commands.run("ai.pull", inputs: ["model": "x:1"], confirmed: true).succeeded); #expect(!(await s.commands.run("ai.pull", inputs: ["model": "--x"], confirmed: true).succeeded))
    }
    @Test func benchmarksAndComparisonAreRecorded() async throws {
        let v = try await StubServer(standard), (s, m) = rig(v); #expect(await s.commands.run("ai.benchmark", inputs: ["model": "m:1"], confirmed: true).message == "50.0 tokens per second")
        #expect(await s.commands.run("ai.compare", inputs: ["models": "m:1, n:2"], confirmed: true).succeeded); #expect(m.benchmarks.map(\.model) == ["n:2", "m:1", "m:1"]); #expect(m.benchmarks[0].promptPerSecond == 100)
    }
    @Test func answersCiteIndexedDocuments() async throws {
        let v = try await StubServer(standard), (s, m) = rig(v), t = TempFolder(); t.file("sky.md", "The sky looks blue because air scatters short wavelengths.")
        #expect(await s.commands.run("ai.index", inputs: ["folder": t.url.path]).succeeded); #expect(m.folders == [t.url.path])
        guard case .success(let r) = await s.commands.run("ai.ask", inputs: ["question": "Why is the sky blue?", "model": "m:1"]) else { Issue.record("failed"); return }
        #expect(r.detail == "[1] sky.md"); #expect((v.requests.last?.json["prompt"] as? String)?.contains("scatters short") == true); try m.forget(t.url.path); #expect(try m.knowledge().counts() == (0, 0))
    }

    // MARK: Agent interface
    private func ask(_ m: AIModule, _ o: [String: Any]) async -> [String: Any] { await m.agent.handle(try! JSONSerialization.data(withJSONObject: o)) }
    @Test func agentsSeeOnlyGrantedCommands() async throws {
        let (s, m) = rig(), spy = Spy(); spy.install(s); #expect(!m.agent.isListening)
        #expect(await ask(m, ["method": "run", "command": "spy.say", "inputs": ["text": "x"]])["error"] != nil); #expect((await ask(m, ["method": "list"])["commands"] as? [Any])?.isEmpty == true); #expect(spy.seen.isEmpty)
        m.agent.setGranted("spy.say", true); #expect((await ask(m, ["id": 4, "method": "list"])["commands"] as? [[String: Any]])?.map { $0["id"] as? String } == ["spy.say"])
        let r = await ask(m, ["id": 5, "method": "run", "command": "spy.say", "inputs": ["text": "x"]]); #expect(r["state"] as? String == "done" && r["value"] as? String == "x!" && r["id"] as? Int == 5)
        // Commands that would open up the whole Mac cannot be granted, even if a grant is forced in.
        s.commands.register([Command("terminal.fake", "Fake", module: "terminal") { _ in CommandResult("no") }]); m.agent.setGranted("terminal.fake", true); #expect(m.agent.granted == ["spy.say"])
        s.commands.setGrants(["terminal.fake"], for: "agent.local"); #expect(await ask(m, ["method": "run", "command": "terminal.fake"])["error"] != nil)
    }
    @Test func agentsCannotConfirmForThePerson() async throws {
        let (s, m) = rig(), spy = Spy(); spy.install(s); m.agent.setGranted("spy.wipe", true)
        func request() async -> String { let r = await ask(m, ["method": "run", "command": "spy.wipe", "inputs": ["what": "x"], "confirmed": true]); #expect(r["state"] as? String == "waiting"); return r["request"] as? String ?? "" }
        func state(_ q: String) async -> String? { await ask(m, ["method": "status", "request": q])["state"] as? String }
        let a = await request(); #expect(spy.seen.isEmpty); #expect(await state(a) == "waiting"); await m.agent.answer(a, allow: false); #expect(await state(a) == "declined"); #expect(spy.seen.isEmpty)
        let b = await request(); await m.agent.answer(b, allow: true); #expect(await state(b) == "done"); #expect(spy.seen == ["wiped x"])
    }
    @Test func agentSocketIsPrivateAndCloses() async throws {
        let (s, m) = rig(), spy = Spy(); spy.install(s); m.agent.setGranted("spy.say", true); let path = NSTemporaryDirectory() + "w\(UInt32.random(in: 0...9_999_999)).sock"; try m.agent.start(at: path)
        var st = stat(); #expect(stat(path, &st) == 0 && st.st_mode & 0o777 == 0o600)
        let reply = try await Task.detached { try Self.talk(path, "{\"id\":1,\"method\":\"run\",\"command\":\"spy.say\",\"inputs\":{\"text\":\"hey\"}}\n") }.value; #expect(reply.contains("\"state\":\"done\"") && reply.contains("hey!"))
        m.agent.stop(); #expect(stat(path, &st) != 0); await #expect(throws: Problem.self) { try await Task.detached { try Self.talk(path, "x\n") }.value }
        #expect(throws: Problem.self) { try m.agent.start(at: NSTemporaryDirectory() + String(repeating: "x", count: 120)) }
    }
    nonisolated static func talk(_ path: String, _ line: String) throws -> String {
        let f = socket(AF_UNIX, SOCK_STREAM, 0); defer { close(f) }; var a = sockaddr_un(); a.sun_family = sa_family_t(AF_UNIX); withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: path.utf8) }
        var tv = timeval(tv_sec: 4, tv_usec: 0); setsockopt(f, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        guard withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(f, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }) == 0 else { throw Problem("refused") }
        _ = line.withCString { write(f, $0, strlen($0)) }; var b = [UInt8](repeating: 0, count: 8192); let n = read(f, &b, b.count); return n > 0 ? String(decoding: b[..<n], as: UTF8.self) : ""
    }
}

@Suite struct KnowledgeTests {
    @Test func findsByMeaningAndKeepsUpWithChanges() throws {
        let t = TempFolder(), k = try Knowledge(url: nil)
        t.file("cooking.md", "Simmer the tomatoes with garlic and olive oil to make a pasta sauce."); t.file("car.txt", "Replace the brake pads and check the tire pressure of the vehicle.")
        t.file("node_modules/x.js", "tomatoes"); t.file(".env", "NAME=1"); t.file("secrets.txt", "tomatoes"); t.file("pic.png", "tomatoes")
        #expect(try k.index(t.url) == .init(added: 2, updated: 0, removed: 0, unchanged: 0, skipped: 1)); #expect(try k.search("tomatoes").first?.name == "cooking.md")
        if k.usesEmbeddings { #expect(try k.search("How do I repair my automobile?").first?.name == "car.txt") }
        #expect(try k.index(t.url).unchanged == 2); t.file("car.txt", "Bicycles only need a pump and a wrench now, nothing else.")
        try FileManager.default.removeItem(at: t.url.appending(path: "cooking.md")); let r = try k.index(t.url); #expect(r.updated == 1 && r.removed == 1)
        #expect(try k.search("tomatoes garlic").allSatisfy { $0.name != "cooking.md" }); try k.forget(t.url.path); #expect(k.counts() == (0, 0))
    }
    @Test func chunksStaySmall() {
        let c = Knowledge.chunks((0..<200).map { "Sentence number \($0) has a few words." }.joined(separator: " ")); #expect(c.count > 5); #expect(c.allSatisfy { $0.split(separator: " ").count <= 140 })
        #expect(Knowledge.chunks(String(repeating: "x", count: 5000)).allSatisfy { $0.count <= 2500 })
    }
}
