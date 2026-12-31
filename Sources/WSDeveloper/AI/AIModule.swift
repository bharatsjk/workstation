import AppKit
import SwiftUI
import WSCore

@MainActor @Observable
final class AIModule: WorkstationModule {
    static let info = ModuleInfo("ai", "Local AI", group: .developer, symbol: "cpu", summary: "Ollama models, benchmarks, private document search and agent access.", background: "Nothing by default. Idle watching and agent access are separate switches.")
    @ObservationIgnored let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    /// Nil with demo data, so nothing reaches a real server.
    @ObservationIgnored var client: Ollama?
    @ObservationIgnored var cpu: () async -> Double? = { await OllamaProcess.cpu() }
    @ObservationIgnored private(set) var judge = IdleJudge()
    @ObservationIgnored private var watcher: UUID?
    let agent: AgentLink
    private(set) var models: [Ollama.Model] = []
    private(set) var loaded: [Ollama.Loaded] = []
    private(set) var version: String? = nil
    private(set) var problem: String? = nil
    private(set) var checked: Date? = nil
    private(set) var pulling: (model: String, status: String, fraction: Double?)?
    private(set) var indexing: String?

    init(suite: Suite) { self.suite = suite; client = suite.isIsolated ? nil : Ollama(); agent = AgentLink(suite: suite) }

    var idleMinutes: Int { get { suite.settings.get("ai.idleMinutes", 10) } set { suite.settings.set("ai.idleMinutes", newValue) } }
    var watchesIdle: Bool { suite.settings.get("ai.watchIdle", false) }
    /// Unloads by itself once idle. Needs watching.
    var autoUnload: Bool { get { suite.settings.get("ai.autoUnload", false) } set { suite.settings.set("ai.autoUnload", newValue) } }
    var contexts: [String: Int] { get { suite.settings.get("ai.contexts", [:]) } set { suite.settings.set("ai.contexts", newValue) } }
    var benchmarks: [Ollama.Benchmark] { get { suite.settings.get("ai.benchmarks", []) } set { suite.settings.set("ai.benchmarks", Array(newValue.prefix(100))) } }
    var folders: [String] { get { suite.settings.get("private.ai.folders", []) } set { suite.settings.set("private.ai.folders", newValue) } }
    var preferred: String? { get { suite.settings.get("ai.preferred", nil) } set { suite.settings.set("ai.preferred", newValue) } }
    var agentOn: Bool { suite.settings.get("ai.agent.enabled", false) }
    var socketPath: String { suite.dataDirectory.appending(path: "agent.sock").path }
    @ObservationIgnored private var store: Knowledge?
    func knowledge() throws -> Knowledge { if let store { return store }; let k = try Knowledge(url: suite.dataDirectory.appending(path: "Knowledge.sqlite")); store = k; return k }

    func activate() { if watchesIdle { startWatching() }; if agentOn { try? agent.start(at: socketPath) } }
    func deactivate() { agent.stop(); store = nil }
    func setWatching(_ on: Bool) { suite.settings.set("ai.watchIdle", on); on ? startWatching() : { scope.release(watcher); watcher = nil; autoUnload = false }() }
    private func startWatching() { scope.release(watcher); watcher = scope.every(60, fireNow: true) { [weak self] in self?.scope.task { await self?.watchTick() } } }
    func watchTick() async {
        await refresh(full: false)
        if autoUnload, !loaded.isEmpty, let idle = try? await idleModels() { for m in idle { try? await client?.unload(m.name) }
            if !idle.isEmpty { suite.notices.post(.info, "Unloaded \(idle.map(\.name).joined(separator: ", "))", detail: "It had been idle for \(idleMinutes) minutes."); await refresh(full: false) } }
    }
    func setAgent(_ on: Bool) throws { if on { try agent.start(at: socketPath) } else { agent.stop() }; suite.settings.set("ai.agent.enabled", on); suite.log.write(.security, "Agent interface turned \(on ? "on" : "off")") }

    private func server() throws -> Ollama { guard let client else { throw Problem("Not available with demo data") }; return client }
    func refresh(full: Bool = true) async {
        do {
            let c = try server()
            if full || version == nil { version = try await c.version(); models = try await c.models() }
            loaded = try await c.loaded(); judge.observe(loaded); problem = nil
        } catch is CancellationError { return } catch { problem = error.localizedDescription; loaded = []; version = nil; judge.observe([]) }
        checked = .now
        suite.readings.publish(Reading("ai.loaded", module: "ai", label: "Local AI", value: problem == nil ? (loaded.isEmpty ? "No model loaded" : loaded.count == 1 ? loaded[0].name : "\(loaded.count) models") : nil,
                                       detail: loaded.isEmpty ? nil : Format.bytes(loaded.compactMap(\.size).reduce(0, +)), unavailableReason: problem))
    }
    /// Throws with the reason unless every condition for at least one model is met.
    func idleModels() async throws -> [Ollama.Loaded] {
        let c = try server(), before = try await c.loaded(); judge.observe(before)
        guard !before.isEmpty else { throw Problem("No model is loaded") }
        let busy = await cpu(), after = try await c.loaded(); judge.observe(after)
        var idle: [Ollama.Loaded] = [], why = ""
        for m in after { switch judge.verdict(m.name, cpu: busy, threshold: Double(idleMinutes) * 60) { case .idle: idle.append(m); case .active(let r): throw Problem(r); case .unknown(let r): why = r } }
        guard !idle.isEmpty else { throw Problem("Nothing was unloaded. \(why.isEmpty ? "No model is loaded" : why)") }
        return idle
    }

    func estimate(_ m: Ollama.Model) async -> (weights: Int64, cache: Int64?, context: Int)? {
        guard let size = m.size, let c = client else { return nil }
        let context = contexts[m.name] ?? 4096, e = ModelMemory.estimate(weights: size, shape: try? await c.shape(m.name), context: context); return (e.weights, e.cache, context)
    }
    private static let testPrompt = "Write a short, plain explanation of how a tide forms."
    func benchmark(_ model: String) async throws -> Ollama.Benchmark {
        let b = try await server().generate(model, prompt: Self.testPrompt, tokens: 128, context: contexts[model]).benchmark; benchmarks.insert(b, at: 0); await refresh(full: false); return b
    }
    func ask(_ question: String, model: String) async throws -> (String, [Knowledge.Hit]) {
        let k = try knowledge(), hits = try await Task.detached { try k.search(question, limit: 5) }.value
        guard !hits.isEmpty else { throw Problem("Nothing in your indexed folders matches that") }
        return (try await server().generate(model, prompt: Knowledge.prompt(question, hits), tokens: 400, context: contexts[model] ?? 8192).text, hits)
    }
    func reindex(_ paths: [String]) async throws -> Knowledge.Report {
        let k = try knowledge(); var total = Knowledge.Report(); defer { indexing = nil }
        for p in paths {
            indexing = (p as NSString).lastPathComponent
            let work = Task.detached(priority: .utility) { try k.index(URL(filePath: p)) }
            let r = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            total.added += r.added; total.updated += r.updated; total.removed += r.removed; total.unchanged += r.unchanged; total.skipped += r.skipped
        }
        return total
    }
    private var ollamaApp: NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: "com.electron.ollama").first }

    var commands: [Command] {
        let which = CommandInput("model", "Model", placeholder: "Name from your library")
        return [
            Command("ai.status", "Local AI status", symbol: "cpu", module: "ai", keywords: ["ollama", "model"]) { _ in
                await self.refresh(); if let p = self.problem { throw Problem(p) }
                return CommandResult(self.loaded.isEmpty ? "Ollama is running. No model is loaded." : "Loaded: " + self.loaded.map(\.name).joined(separator: ", "), detail: "\(self.models.count) in the library" + (self.loaded.isEmpty ? "" : ", using \(Format.bytes(self.loaded.compactMap(\.size).reduce(0, +)))")) },
            Command("ai.unloadIdle", "Unload idle models", subtitle: "Frees memory. Refuses if a model may be in use.", symbol: "eject", module: "ai", keywords: ["memory", "gaming", "ollama"], effect: .irreversible, recovery: "The model loads again the next time it is used.", preview: { _ in
                let idle = try await self.idleModels(); return CommandPreview("Unload \(idle.map(\.name).joined(separator: ", "))?", changes: idle.map { Change($0.name, from: $0.size.map(Format.bytes) ?? "Loaded", to: "Unloaded", reversible: false) }, warning: "This cannot be undone automatically. The next request has to load the model again.", confirmLabel: "Unload")
            }) { _ in
                let idle = try await self.idleModels(); for m in idle { try await self.server().unload(m.name) }; await self.refresh(full: false)
                return CommandResult("Unloaded \(idle.map(\.name).joined(separator: ", "))") },
            Command("ai.load", "Load model", symbol: "tray.and.arrow.down", module: "ai", inputs: [which], effect: .changesSetting, recovery: "Unload the model.") { i in
                try await self.server().load(i["model"]!, context: self.contexts[i["model"]!]); await self.refresh(full: false); return CommandResult("\(i["model"]!) is loaded") },
            Command("ai.setPreferred", "Choose preferred model", subtitle: "Intelligence mode loads it", symbol: "star", module: "ai", inputs: [which], effect: .changesSetting, recovery: "Choose another model.") { i in
                self.preferred = i["model"]!; return CommandResult("\(i["model"]!) is your preferred model") },
            Command("ai.loadPreferred", "Load preferred model", symbol: "star", module: "ai", effect: .changesSetting, recovery: "Unload the model.", availability: { [weak self] in self?.preferred == nil ? .unavailable("Choose a preferred model in Local AI first") : .available }) { _ in
                guard let m = self.preferred else { throw Problem("Choose a preferred model first") }
                try await self.server().load(m, context: self.contexts[m]); await self.refresh(full: false); return CommandResult("\(m) is loaded") },
            Command("ai.unload", "Unload model", symbol: "eject", module: "ai", inputs: [which], effect: .irreversible, recovery: "Load the model again.", preview: { i in
                let busy = await self.cpu(); return CommandPreview("Unload \(i["model"]!)?", changes: [Change(i["model"]!, from: "Loaded", to: "Unloaded", reversible: false)], warning: busy.map { $0 > 0.02 ? "Ollama is working right now. Unloading may interrupt an answer." : nil } ?? "Workstation cannot tell whether the model is in use. Unloading may interrupt an answer.", confirmLabel: "Unload")
            }) { i in try await self.server().unload(i["model"]!); await self.refresh(full: false); return CommandResult("\(i["model"]!) is unloaded") },
            Command("ai.pull", "Download model", symbol: "arrow.down.circle", module: "ai", inputs: [CommandInput("model", "Model", placeholder: "qwen3.5:4b")], effect: .network, recovery: "Remove the model with Ollama.", preview: { i in
                let name = try Self.modelName(i)
                let place = ModelStorage.inspect(await ModelStorage.current(home: self.suite.home))
                if place.volumeMissing { throw Problem("The drive that holds your models is not connected") }
                return CommandPreview("Download \(name)?", changes: [Change("To", to: place.url.path), Change("Free space", to: place.free.map(Format.bytes) ?? "Unknown")], warning: "Models are often between 2 and 20 GB. Ollama does not report the exact size until the download starts. You can cancel at any time.", confirmLabel: "Download")
            }) { i in
                let name = try Self.modelName(i); self.pulling = (name, "Starting", nil); defer { self.pulling = nil }
                try await self.server().pull(name) { p in self.pulling = (name, p.status ?? "", p.total.flatMap { t in t > 0 ? Double(p.completed ?? 0) / Double(t) : nil }) }
                await self.refresh(); return CommandResult("\(name) is ready") },
            Command("ai.benchmark", "Benchmark model", symbol: "gauge.with.needle", module: "ai", inputs: [which], effect: .changesSetting, recovery: "Unload the model.", preview: { i in
                CommandPreview("Benchmark \(i["model"]!)?", changes: [Change("Loads", to: i["model"]!), Change("Generates", to: "128 tokens, on this Mac")], warning: "The GPU and memory will be busy for a moment.", confirmLabel: "Run")
            }) { i in let b = try await self.benchmark(i["model"]!); return CommandResult(String(format: "%.1f tokens per second", b.tokensPerSecond), detail: b.model) },
            Command("ai.compare", "Compare models", subtitle: "The same benchmark, one after another", symbol: "arrow.left.arrow.right", module: "ai", inputs: [CommandInput("models", "Models", placeholder: "Names, separated by commas")], effect: .changesSetting, recovery: "Unload the models.", preview: { i in
                let l = Self.list(i["models"]!); guard l.count > 1 else { throw Problem("Name at least two models") }
                return CommandPreview("Compare \(l.count) models?", changes: l.map { Change($0, to: "Load and generate 128 tokens") }, warning: "Models run one at a time. This can take a few minutes.", confirmLabel: "Compare")
            }) { i in
                var r: [Ollama.Benchmark] = []; for m in Self.list(i["models"]!) { try Task.checkCancellation(); r.append(try await self.benchmark(m)) }
                return CommandResult("\(r.max { $0.tokensPerSecond < $1.tokensPerSecond }!.model) is fastest", detail: r.map { String(format: "%@  %.1f tokens/s", $0.model, $0.tokensPerSecond) }.joined(separator: "\n")) },
            Command("ai.server.start", "Start Ollama", symbol: "play", module: "ai", effect: .opensInterface, recovery: "Quit Ollama.", availability: { [suite] in suite.isIsolated ? .unavailable("Not available with demo data") : NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.electron.ollama") == nil ? .unavailable("The Ollama app is not installed") : .available }) { _ in
                guard let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.electron.ollama") else { throw Problem("The Ollama app is not installed") }
                let c = NSWorkspace.OpenConfiguration(); c.activates = false; try await NSWorkspace.shared.openApplication(at: u, configuration: c)
                for _ in 0..<20 { try await Task.sleep(for: .milliseconds(500)); await self.refresh(); if self.problem == nil { return CommandResult("Ollama is running") } }
                throw Problem("Ollama opened but its server has not answered yet") },
            Command("ai.server.stop", "Quit Ollama", symbol: "stop", module: "ai", effect: .irreversible, recovery: "Start Ollama again.", availability: { [weak self] in self?.suite.isIsolated == true || self?.ollamaApp == nil ? .unavailable("The Ollama app is not running") : .available }, preview: { _ in
                CommandPreview("Quit Ollama?", changes: [Change("Ollama", from: "Running", to: "Quit", reversible: false)], warning: "Any answer in progress stops, including one another app asked for.", confirmLabel: "Quit Ollama") }) { _ in
                guard self.ollamaApp?.terminate() == true else { throw Problem("Ollama did not accept the request to quit") }; return CommandResult("Asked Ollama to quit") },
            Command("ai.search", "Search my documents", subtitle: "By meaning, in folders you indexed", symbol: "doc.text.magnifyingglass", module: "ai", keywords: ["semantic", "knowledge"], inputs: [CommandInput("query", "Question or words")]) { i in
                let k = try self.knowledge(), q = i["query"]!, hits = try await Task.detached { try k.search(q) }.value
                return CommandResult(hits.isEmpty ? "Nothing matches" : "\(hits.count) documents match", detail: hits.map(\.name).joined(separator: "\n"), copyable: hits.map(\.path).joined(separator: "\n")) },
            Command("ai.index", "Index a folder", subtitle: "Reads documents on this Mac only", symbol: "tray.full", module: "ai", inputs: [CommandInput("folder", "Folder", kind: .folder)], effect: .writesFiles, recovery: "Forget the folder.") { i in
                let p = (i["folder"]! as NSString).expandingTildeInPath, r = try await self.reindex([p]); if !self.folders.contains(p) { self.folders.append(p) }
                return CommandResult("Indexed \((p as NSString).lastPathComponent)", detail: "\(r.added) new, \(r.updated) changed, \(r.removed) removed, \(r.skipped) skipped") },
            Command("ai.ask", "Ask my documents", subtitle: "A local model answers from indexed passages", symbol: "questionmark.bubble", module: "ai", inputs: [CommandInput("question", "Question"), which], effect: .changesSetting, recovery: "Unload the model.") { i in
                let (a, hits) = try await self.ask(i["question"]!, model: i["model"]!); return CommandResult(a.trimmingCharacters(in: .whitespacesAndNewlines), detail: hits.enumerated().map { "[\($0.offset + 1)] \($0.element.name)" }.joined(separator: "\n"), copyable: a) },
            Command("ai.agent.show", "Review agent requests", symbol: "person.badge.key", module: "ai", effect: .opensInterface) { _ in self.page = .agents; self.suite.openModule("ai"); return CommandResult("Opened Local AI") },
        ]
    }
    var page = AIPage.Tab.models
    private static func modelName(_ i: Inputs) throws -> String {
        let n = i["model"]!; guard n.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._\/:-]{0,120}/#) != nil else { throw Problem("That is not a model name") }; return n
    }
    private static func list(_ s: String) -> [String] { s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
    func forget(_ folder: String) throws { try knowledge().forget(folder); folders.removeAll { $0 == folder } }
    func makeView() -> AnyView { AnyView(AIPage(module: self)) }
}
