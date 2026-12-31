import Foundation
import IOKit
import WSCore

/// Talks to an Ollama server on this Mac. Short timeouts, no retries, never another host.
struct Ollama: Sendable {
    var base = URL(string: "http://127.0.0.1:11434")!
    var timeout: TimeInterval = 3

    struct Model: Decodable, Sendable, Identifiable, Equatable { var id: String { name }; let name: String, size: Int64?, digest: String?, details: Details?, capabilities: [String]?
        struct Details: Decodable, Sendable, Equatable { let family: String?, parameter_size: String?, quantization_level: String?, format: String?, runner: String? }
    }
    struct Loaded: Decodable, Sendable, Identifiable, Equatable { var id: String { name }; let name: String, size: Int64?, size_vram: Int64?, expires_at: String?, context_length: Int?
        var expires: Date? { expires_at.flatMap(Ollama.date) }
    }
    struct Benchmark: Codable, Sendable, Identifiable, Equatable { var id = UUID(); let model: String, date: Date, tokens: Int, tokensPerSecond: Double, promptPerSecond: Double?, loadSeconds: Double, context: Int? }
    /// What a model needs to know for a memory estimate. Missing fields stay missing.
    struct Shape: Sendable, Equatable { var layers: Int?, heads: Int?, kvHeads: Int?, embedding: Int?, headLength: Int?, maxContext: Int? }

    /// Server dates have nanoseconds, which the ISO formatter rejects.
    static func date(_ s: String) -> Date? { let f = ISO8601DateFormatter(); return f.date(from: s.replacing(#/\.\d+/#, with: "")) }

    static func explain(_ e: Error) -> Problem {
        if let p = e as? Problem { return p }
        switch (e as? URLError)?.code {
        case .cannotConnectToHost, .networkConnectionLost, .cannotFindHost, .notConnectedToInternet: return Problem("Ollama is not running")
        case .timedOut: return Problem("Ollama did not answer in time")
        default: return Problem(e is DecodingError ? "Ollama sent an answer Workstation does not understand" : "Ollama could not be reached")
        }
    }
    private static let session: URLSession = { let c = URLSessionConfiguration.ephemeral; c.connectionProxyDictionary = [:]; c.urlCache = nil; c.httpCookieStorage = nil; return URLSession(configuration: c) }()
    private func request(_ path: String, _ body: [String: Any]?, timeout: TimeInterval?) throws -> URLRequest {
        guard ["127.0.0.1", "localhost", "::1"].contains(base.host() ?? "") else { throw Problem("Only a server on this Mac can be used") }
        var r = URLRequest(url: base.appending(path: path), timeoutInterval: timeout ?? self.timeout)
        if let body { r.httpMethod = "POST"; r.httpBody = try JSONSerialization.data(withJSONObject: body); r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return r
    }
    private func call<T: Decodable>(_ path: String, _ body: [String: Any]? = nil, timeout: TimeInterval? = nil) async throws -> T {
        do {
            let (d, resp) = try await Self.session.data(for: try request(path, body, timeout: timeout)), code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { throw Problem((try? JSONDecoder().decode(Refusal.self, from: d)).map { String($0.error.prefix(200)) } ?? "Ollama answered with status \(code)") }
            return try JSONDecoder().decode(T.self, from: d)
        } catch let e as URLError where e.code == .cancelled { throw CancellationError() } catch is CancellationError { throw CancellationError() } catch { throw Self.explain(error) }
    }
    private struct Refusal: Decodable { let error: String }
    func version() async throws -> String { struct V: Decodable { let version: String }; return (try await call("api/version") as V).version }
    func models() async throws -> [Model] { struct L: Decodable { let models: [Model] }; return (try await call("api/tags") as L).models.sorted { $0.name < $1.name } }
    func loaded() async throws -> [Loaded] { struct L: Decodable { let models: [Loaded] }; return (try await call("api/ps") as L).models }
    func shape(_ model: String) async throws -> Shape {
        struct S: Decodable { let model_info: [String: Any?]
            enum K: CodingKey { case model_info }; struct Any_: Decodable { let v: Int?; init(from d: Decoder) throws { v = try? d.singleValueContainer().decode(Int.self) } }
            init(from d: Decoder) throws { model_info = (try d.container(keyedBy: K.self).decodeIfPresent([String: Any_].self, forKey: .model_info) ?? [:]).mapValues { $0.v } } }
        let info = (try await call("api/show", ["model": model]) as S).model_info
        func n(_ suffix: String) -> Int? { info.first { $0.key.hasSuffix(suffix) && !$0.key.contains("vision") }?.value as? Int }
        return Shape(layers: n(".block_count"), heads: n(".attention.head_count"), kvHeads: n(".attention.head_count_kv"), embedding: n(".embedding_length"), headLength: n(".attention.key_length"), maxContext: n(".context_length"))
    }
    /// Loading and unloading are both an empty request with a different keep-alive.
    private struct Done: Decodable { let done: Bool? }
    func load(_ model: String, context: Int?, keepAlive: String = "5m") async throws {
        var b: [String: Any] = ["model": model, "keep_alive": keepAlive, "stream": false]; if let context { b["options"] = ["num_ctx": context] }
        let _: Done = try await call("api/generate", b, timeout: 180)
    }
    func unload(_ model: String) async throws { let _: Done = try await call("api/generate", ["model": model, "keep_alive": 0, "stream": false], timeout: 20) }

    struct Answer: Sendable { let text: String, benchmark: Benchmark }
    func generate(_ model: String, prompt: String, tokens: Int, context: Int?) async throws -> Answer {
        struct G: Decodable { let response: String?, eval_count: Int?, eval_duration: Int64?, prompt_eval_count: Int?, prompt_eval_duration: Int64?, load_duration: Int64? }
        var o: [String: Any] = ["num_predict": tokens, "temperature": 0, "seed": 1]; if let context { o["num_ctx"] = context }
        let g: G = try await call("api/generate", ["model": model, "prompt": prompt, "stream": false, "options": o], timeout: 300)
        guard let n = g.eval_count, let ns = g.eval_duration, n > 0, ns > 0 else { throw Problem("Ollama did not report timings") }
        let p = g.prompt_eval_count.flatMap { c in g.prompt_eval_duration.flatMap { $0 > 0 ? Double(c) / Double($0) * 1e9 : nil } }
        return Answer(text: g.response ?? "", benchmark: Benchmark(model: model, date: .now, tokens: n, tokensPerSecond: Double(n) / Double(ns) * 1e9, promptPerSecond: p, loadSeconds: Double(g.load_duration ?? 0) / 1e9, context: context))
    }
    struct Progress: Decodable, Sendable { let status: String?, completed: Int64?, total: Int64?, error: String? }
    func pull(_ model: String, onProgress: @escaping @MainActor (Progress) -> Void) async throws {
        do {
            let (bytes, resp) = try await Self.session.bytes(for: try request("api/pull", ["model": model, "stream": true], timeout: 120))
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Problem("Ollama refused the download") }
            var ok = false, last = ContinuousClock.now - .seconds(1)
            for try await l in bytes.lines {
                guard let p = try? JSONDecoder().decode(Progress.self, from: Data(l.utf8)) else { continue }
                if let e = p.error { throw Problem(String(e.prefix(200))) }
                ok = p.status == "success"; if ok || last.duration(to: .now) > .milliseconds(100) { last = .now; await onProgress(p) }
            }
            guard ok else { throw Problem("The download stopped before it finished") }
        } catch let e as URLError where e.code == .cancelled { throw CancellationError() } catch is CancellationError { throw CancellationError() } catch { throw Self.explain(error) }
    }
}

enum ModelMemory {
    /// Weights plus a 16-bit key-value cache. Nil cache when the model does not describe itself.
    static func estimate(weights: Int64, shape: Ollama.Shape?, context: Int) -> (weights: Int64, cache: Int64?) {
        guard let s = shape, let layers = s.layers, let head = s.headLength ?? s.heads.flatMap({ h in s.embedding.map { $0 / max(h, 1) } }), let kv = s.kvHeads ?? s.heads else { return (weights, nil) }
        return (weights, Int64(2 * layers * kv * head) * Int64(context) * 2)
    }
    static func fits(_ need: Int64, physical: UInt64 = ProcessInfo.processInfo.physicalMemory) -> String {
        // macOS lets the GPU use roughly two thirds of unified memory on smaller Macs.
        let room = Double(physical) * 0.66; return Double(need) < room * 0.75 ? "Fits comfortably" : Double(need) < room ? "Tight on this Mac" : "Larger than this Mac can hold in memory"
    }
}

/// Decides whether a loaded model has been left alone. Unknown is never treated as idle.
struct IdleJudge: Sendable {
    enum Verdict: Equatable, Sendable { case idle(TimeInterval), active(String), unknown(String) }
    private var seen: [String: (expires: Date?, since: Date)] = [:]
    /// Ollama pushes `expires_at` forward after every request, so a value that stays put means no request finished.
    mutating func observe(_ loaded: [Ollama.Loaded], at now: Date = .now) {
        let names = Set(loaded.map(\.name)); seen = seen.filter { names.contains($0.key) }
        for m in loaded { if let s = seen[m.name], s.expires == m.expires { continue }; seen[m.name] = (m.expires, now) }
    }
    /// `cpu` is the share of one core the server used just now. It catches a request still in progress.
    func verdict(_ model: String, cpu: Double?, threshold: TimeInterval, now: Date = .now) -> Verdict {
        guard let s = seen[model] else { return .unknown("\(model) has not been watched yet") }
        guard s.expires != nil else { return .unknown("Ollama does not say when \(model) was last used") }
        guard let cpu else { return .unknown("Ollama's activity could not be measured") }
        if cpu > 0.02 { return .active("Ollama is working right now") }
        let quiet = now.timeIntervalSince(s.since)
        guard quiet >= threshold else { return .unknown("\(model) has only been watched for \(Format.duration(quiet)). It needs \(Format.duration(threshold)) without a request.") }
        return .idle(quiet)
    }
}
enum OllamaProcess {
    /// Share of one core used by every Ollama process over a short window. Nil when none is visible.
    static func cpu(window: Double = 1.0) async -> Double? {
        func total() -> (Double, Int) {
            var pids = [pid_t](repeating: 0, count: 8192); let n = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))); var sum = 0.0, count = 0
            var base = mach_timebase_info(); mach_timebase_info(&base)
            for p in pids.prefix(max(n, 0)) where TerminalProcess.name(of: p)?.lowercased().hasPrefix("ollama") == true {
                var i = proc_taskinfo(); let s = Int32(MemoryLayout<proc_taskinfo>.size)
                if proc_pidinfo(p, PROC_PIDTASKINFO, 0, &i, s) == s { sum += Double(i.pti_total_user + i.pti_total_system) * Double(base.numer) / Double(base.denom) / 1e9; count += 1 }
            }
            return (sum, count)
        }
        let a = total(); try? await Task.sleep(for: .seconds(window)); let b = total()
        // A runner that appeared or went away in between makes the difference meaningless.
        return a.1 > 0 && a.1 == b.1 ? max(0, b.0 - a.0) / window : nil
    }
}
enum GPU {
    /// Device utilisation from the graphics driver's registry entry. Nil when the driver does not publish it.
    static func utilization() -> Double? {
        var it: io_iterator_t = 0; guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }; var best: Double?
        while case let s = IOIteratorNext(it), s != 0 {
            defer { IOObjectRelease(s) }
            if let d = IORegistryEntryCreateCFProperty(s, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any], let v = d["Device Utilization %"] as? Double { best = max(best ?? 0, v / 100) }
        }
        return best
    }
}

/// Where model files live, checked without starting Ollama.
struct ModelStorage: Sendable, Equatable {
    let url: URL, exists: Bool, isExternal: Bool, volumeMissing: Bool, models: Int, bytes: Int64?, free: Int64?
    static func inspect(_ url: URL) -> ModelStorage {
        let fm = FileManager.default, parts = url.standardizedFileURL.pathComponents, onVolume = parts.count > 2 && parts[1] == "Volumes"
        let missing = onVolume && !fm.fileExists(atPath: "/Volumes/" + parts[2]), exists = fm.fileExists(atPath: url.path)
        var tags = 0
        for case let f as URL in fm.enumerator(at: url.appending(path: "manifests"), includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles) ?? .init() where (try? f.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true { tags += 1 }
        return ModelStorage(url: url, exists: exists, isExternal: onVolume, volumeMissing: missing, models: tags, bytes: exists ? XcodeStorage.size(url.appending(path: "blobs")) : nil,
                            free: (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage)
    }
    /// The folder Ollama was told to use, or its default.
    static func current(home: URL) async -> URL {
        if let o = try? await Tool.run("/bin/launchctl", ["getenv", "OLLAMA_MODELS"], timeout: 3), case let p = o.out.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty { return URL(filePath: p) }
        return home.appending(path: ".ollama/models")
    }
}
/// MLX needs its own Python package. This only looks for it.
enum MLXRuntime {
    static func find(home: URL, extra: [URL] = []) -> URL? {
        let bins = extra + ToolPath.folders.map { URL(filePath: $0) } + [home.appending(path: ".venv/bin"), home.appending(path: "mlx/bin")]
        return bins.map { $0.appending(path: "mlx_lm.generate") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}
