import SwiftUI
import WSCore

struct AIPage: View {
    enum Tab: String, CaseIterable { case models = "Models", speed = "Speed", documents = "Documents", agents = "Agent access" }
    @Environment(\.theme) private var theme
    @Bindable var module: AIModule
    @State private var gpu: Double? = nil
    @State private var storage: ModelStorage? = nil
    var body: some View {
        Page("Local AI", subtitle: "Models and documents stay on this Mac.") {
            if module.page == .models { CommandButton("ai.pull", title: "Download model…", style: .primary) }
        } content: {
            Sections(selection: $module.page)
            switch module.page { case .models: models; case .speed: SpeedView(module: module); case .documents: DocumentsView(module: module); case .agents: AgentAccess(module: module) }
        }
        .task {
            // Reads the server only while this page is open.
            while !Task.isCancelled { await module.refresh(full: module.models.isEmpty); if !module.suite.isIsolated { gpu = GPU.utilization() }; try? await Task.sleep(for: .seconds(10)) }
        }
        .task { if !module.suite.isIsolated { let h = module.suite.home; let u = await ModelStorage.current(home: h); storage = await Task.detached { ModelStorage.inspect(u) }.value } }
    }
    @ViewBuilder private var models: some View {
        ReadingStrip([
            Reading("ai.s", module: "ai", label: "Ollama", value: module.version.map { _ in "Running" }, detail: module.version, sampledAt: module.checked, unavailableReason: module.problem ?? "Checking"),
            Reading("ai.m", module: "ai", label: "Model memory", value: module.version == nil ? nil : Format.bytes(module.loaded.compactMap(\.size).reduce(0, +)), detail: module.loaded.isEmpty ? "Nothing loaded" : "\(module.loaded.count) loaded", sampledAt: nil, unavailableReason: "Ollama is not running"),
            Reading("ai.g", module: "ai", label: "GPU", value: gpu.map { Format.percent($0) }, detail: "All apps", sampledAt: nil, unavailableReason: "Not reported"),
        ])
        if module.problem != nil { EmptyNote("Ollama is not answering", module.problem ?? "") { CommandButton("ai.server.start") } }
        if let p = module.pulling { VStack(alignment: .leading) { Text("Downloading \(p.model): \(p.status)").font(.callout); ProgressView(value: p.fraction); Button("Cancel download") { module.suite.commands.cancel("ai.pull") }.buttonStyle(.ws) } }
        if !module.loaded.isEmpty {
            Block("In memory", trailing: { CommandButton("ai.unloadIdle", title: "Unload idle…") }) {
                ForEach(module.loaded) { m in
                    let gpuShare = m.size.flatMap { s in m.size_vram.map { s > 0 ? Double($0) / Double(s) : 0 } }
                    Row(m.name, detail: [m.size.map(Format.bytes), gpuShare.map { "\(Format.percent($0)) on the GPU" }, m.context_length.map { "\($0.formatted()) token context" }, m.expires.map { $0.timeIntervalSinceNow > 86_400 ? "Stays loaded" : "Unloads \($0.formatted(date: .omitted, time: .shortened))" }].compactMap { $0 }.joined(separator: " · ")) { CommandButton("ai.unload", title: "Unload…", inputs: ["model": m.name]) }
                }
            }
        }
        if !module.models.isEmpty { Block("Library", note: "\(module.models.count) models") { ForEach(module.models) { ModelRow(module: module, model: $0) } } }
        DisclosureGroup("Idle models, server and storage") {
            Row("Watch for idle models", detail: "Checks the server once a minute, even when this page is closed.") { Toggle("Watch", isOn: .init(get: { module.watchesIdle }, set: { module.setWatching($0) })).labelsHidden().toggleStyle(.switch) }
            Row("Unload them automatically") { Toggle("Unload automatically", isOn: $module.autoUnload).labelsHidden().toggleStyle(.switch).disabled(!module.watchesIdle) }
            Row("Idle after") { Stepper("\(module.idleMinutes) minutes", value: $module.idleMinutes, in: 1...240) }
            Row("Server") { HStack { CommandButton("ai.server.start", title: "Start"); CommandButton("ai.server.stop", title: "Quit…") } }
            if let s = storage { Row("Model files", detail: s.url.path) { Text(s.volumeMissing ? "Drive not connected" : !s.exists ? "Folder not found" : [s.bytes.map(Format.bytes), s.isExternal ? "external drive" : "this Mac"].compactMap { $0 }.joined(separator: ", ")) } }
            Row("MLX", detail: "Ollama can run MLX models itself. The separate mlx_lm package is optional.") { Text(module.suite.isIsolated ? "Not checked" : MLXRuntime.find(home: module.suite.home)?.path ?? "Not installed") }
        }
    }
}

private struct ModelRow: View {
    @Environment(\.theme) private var theme
    let module: AIModule, model: Ollama.Model
    @State private var open = false
    @State private var estimate: (weights: Int64, cache: Int64?, context: Int)? = nil
    var body: some View {
        let d = model.details
        Row(model.name, detail: [d?.parameter_size.flatMap { $0.isEmpty ? nil : $0 }, d?.quantization_level.flatMap { $0.isEmpty ? nil : $0 }, d?.runner.map { "runs on \($0.uppercased())" }, model.capabilities?.filter { $0 != "completion" }.joined(separator: ", ")].compactMap { $0 }.joined(separator: " · ")) {
            HStack { Text(model.size.map(Format.bytes) ?? "Size unknown"); if !module.loaded.contains(where: { $0.name == model.name }) { CommandButton("ai.load", title: "Load", inputs: ["model": model.name]) }; Button(open ? "Less" : "More") { open.toggle() }.buttonStyle(.ws) }
        }
        if open {
            VStack(alignment: .leading) {
                Row("Context window", detail: "Larger windows need more memory. Used when loading from here.") { Picker("Context", selection: .init(get: { module.contexts[model.name] ?? 0 }, set: { module.contexts[model.name] = $0 == 0 ? nil : $0 })) { Text("Model default").tag(0); ForEach([2048, 4096, 8192, 16_384, 32_768, 65_536], id: \.self) { Text($0.formatted()).tag($0) } }.labelsHidden().fixedSize() }
                Row("Preferred model", detail: "Intelligence mode loads it") { if module.preferred == model.name { Tag("Preferred", symbol: "checkmark", strong: true) } else { CommandButton("ai.setPreferred", title: "Use this one", inputs: ["model": model.name]) } }
                if let e = estimate { Row("Estimated memory", detail: e.cache.map { "\(Format.bytes(e.weights)) weights and \(Format.bytes($0)) for \(e.context.formatted()) tokens" } ?? "Weights only. This model does not describe its context cache.") { Text(Format.bytes(e.weights + (e.cache ?? 0)) + ", " + ModelMemory.fits(e.weights + (e.cache ?? 0)).lowercased()) } }
            }.padding(.leading, 20).task(id: module.contexts[model.name]) { estimate = await module.estimate(model) }
        }
    }
}

private struct SpeedView: View {
    @Environment(\.theme) private var theme
    let module: AIModule
    @State private var chosen: Set<String> = []
    var body: some View {
        Block("Benchmark", note: "Same prompt, 128 tokens", trailing: {
            if chosen.count > 1 { CommandButton("ai.compare", title: "Compare \(chosen.count)…", inputs: ["models": chosen.sorted().joined(separator: ",")]) } else { CommandButton("ai.benchmark", title: "Run…", inputs: ["model": chosen.first ?? ""]).disabled(chosen.isEmpty) }
        }) {
            if module.models.isEmpty { EmptyNote("No models to measure", module.problem ?? "Download a model first.") }
            ForEach(module.models) { m in Toggle(m.name, isOn: .init(get: { chosen.contains(m.name) }, set: { if $0 { chosen.insert(m.name) } else { chosen.remove(m.name) } })).toggleStyle(.checkbox).padding(.vertical, 2) }
        }
        if !module.benchmarks.isEmpty {
            let top = module.benchmarks.map(\.tokensPerSecond).max() ?? 1
            Block("Results", note: "Measured on this Mac", trailing: { Button("Clear") { module.benchmarks = [] }.buttonStyle(.ws) }) {
                ForEach(module.benchmarks.prefix(30)) { b in
                    VStack(spacing: 2) { Row(b.model, detail: [b.date.formatted(date: .abbreviated, time: .shortened), b.promptPerSecond.map { "reads \(Int($0)) tokens/s" }, b.loadSeconds > 0.05 ? String(format: "loaded in %.1f s", b.loadSeconds) : nil].compactMap { $0 }.joined(separator: " · ")) { Text(String(format: "%.1f tokens/s", b.tokensPerSecond)) }; Meter(b.tokensPerSecond / top) }
                }
            }
        }
    }
}

private struct DocumentsView: View {
    @Environment(\.theme) private var theme
    let module: AIModule
    @State private var query = ""
    @State private var hits: [Knowledge.Hit]? = nil
    @State private var answer = ""
    @State private var model = ""
    @State private var error: String? = nil
    @State private var busy = false
    var body: some View {
        let k = try? module.knowledge(), n = k?.counts() ?? (0, 0)
        Block("Search by meaning", note: n.0 == 0 ? nil : "\(n.0) documents, \(n.1) passages") {
            HStack { Field("Search", text: $query, prompt: "Ask in your own words").onSubmit(search); Button("Search", action: search).buttonStyle(.wsPrimary).disabled(query.isEmpty || n.0 == 0) }
            if n.0 > 0, !module.models.isEmpty { HStack { Picker("Model", selection: $model) { Text("Choose a model").tag(""); ForEach(module.models) { Text($0.name).tag($0.name) } }.labelsHidden().fixedSize(); Button(busy ? "Answering…" : "Answer from my documents", action: ask).buttonStyle(.ws).disabled(busy || model.isEmpty || query.isEmpty) } }
            if let error { Text(error).font(.callout).foregroundStyle(theme.danger) }
            if !answer.isEmpty { MarkdownView(text: answer).padding(.vertical, 6) }
            if let hits { if hits.isEmpty { Text("Nothing matches.").foregroundStyle(theme.inkSoft) }; ForEach(hits) { h in Row(h.name, detail: String(h.text.prefix(260))) { if !module.suite.isIsolated { Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: h.path)]) }.buttonStyle(.ws) } } } }
        }
        Block("Folders", note: k?.usesEmbeddings == false ? "Word search only. The language model is missing." : "Embedded on this Mac", trailing: { CommandButton("ai.index", title: "Add folder…") }) {
            if module.folders.isEmpty { EmptyNote("Nothing is indexed", "Choose folders with notes, documents or code. Hidden files, keys and .env files are always skipped.") }
            ForEach(module.folders, id: \.self) { f in Row((f as NSString).lastPathComponent, detail: f) { HStack { if module.indexing == (f as NSString).lastPathComponent { Tag("Indexing", symbol: "hourglass") }; CommandButton("ai.index", title: "Update", inputs: ["folder": f]); Button("Forget") { do { try module.forget(f) } catch { self.error = error.localizedDescription } }.buttonStyle(.ws) } } }
        }
    }
    private func search() { guard let k = try? module.knowledge() else { return }; let q = query; answer = ""; Task { do { hits = try await Task.detached { try k.search(q) }.value; error = nil } catch { self.error = error.localizedDescription } } }
    private func ask() { busy = true; Task { defer { busy = false }; do { (answer, hits) = try await { ($0.0, Optional($0.1)) }(module.ask(query, model: model)); error = nil } catch { self.error = error.localizedDescription } } }
}

private struct AgentAccess: View {
    @Environment(\.theme) private var theme
    let module: AIModule
    @State private var error: String? = nil
    @State private var filter = ""
    var body: some View {
        let agent = module.agent
        Block("Local agent link", note: "Optional") {
            Row("Allow local agent access", detail: agent.isListening ? "Listening at \(module.socketPath). Only your user account can connect." : "Off. When on, an agent on this Mac can use only the commands you tick below.") {
                Toggle("Agent access", isOn: .init(get: { module.agentOn }, set: { do { try module.setAgent($0); error = nil } catch { self.error = error.localizedDescription } })).labelsHidden().toggleStyle(.switch)
            }
            if let error { Text(error).font(.callout).foregroundStyle(theme.danger) }
        }
        if !agent.pending.isEmpty { Block("Waiting for you") { ForEach(agent.pending) { p in VStack(alignment: .leading) { Text(p.preview.title).font(.body.weight(.medium)); PreviewList(p.preview); HStack { Button("Decline") { Task { await agent.answer(p.id, allow: false) } }.buttonStyle(.ws); Button("Allow once") { Task { await agent.answer(p.id, allow: true) } }.buttonStyle(.wsPrimary) } }.padding(.vertical, 6) } } }
        Block("Commands an agent may use", note: "\(agent.granted.count) approved", trailing: { Field("Filter", text: $filter).frame(width: 160) }) {
            Text("Anything that needs confirmation still waits for you. Terminal, transfers and workflows cannot be shared.").font(.callout).foregroundStyle(theme.inkSoft)
            ForEach(module.suite.commands.all.filter { AgentLink.canExpose($0) && (filter.isEmpty || Fuzzy.score(filter, $0.title) > 0) }) { c in
                Toggle(isOn: .init(get: { agent.granted.contains(c.id) }, set: { agent.setGranted(c.id, $0) })) { HStack { Text(c.title); Spacer(); Text(c.preview != nil ? "Asks first" : c.effect.label).font(.caption).foregroundStyle(theme.inkSoft) } }.toggleStyle(.checkbox).padding(.vertical, 2)
            }
        }
    }
}
