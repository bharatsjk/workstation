import SwiftUI
import Testing
@testable import WSCore
@testable import WSDeveloper

@MainActor @Suite(.serialized) struct PageTests {
    @Test func moduleIdsMatchTheShellContract() {
        #expect(Set(WSDeveloperModules.map { $0.info.id }) == ["automation", "terminal", "developer", "ai", "network", "transfer"])
    }
    @Test func everyPageRendersInBothThemesAndWidths() async throws {
        let s = WSCore.Suite.testing(modules: WSDeveloperModules); s.host.setOn("transfer", true); defer { s.host.stopAll() }
        for type in WSDeveloperModules {
            let id = type.info.id, view = try #require(s.host.active[id]?.makeView(), "\(id)")
            for (w, dark) in [(700.0, false), (1200.0, true)] { #expect(render(view, s, width: w, dark: dark, name: id).pixelsWide >= Int(w)) }
        }
    }

    /// Pages with content, for looking at. Set WS_SNAPSHOT_DIR to write the pictures.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["WS_SNAPSHOT_DIR"] != nil)) func filledPagesForInspection() async throws {
        let s = WSCore.Suite.testing(modules: WSDeveloperModules); s.host.setOn("transfer", true); defer { s.host.stopAll() }
        func shot(_ v: some View, _ name: String, _ both: Bool = true, wait: Int = 400) async throws {
            for (w, dark) in both ? [(700.0, false), (1200.0, true)] : [(700.0, false)] { try await renderSettled(v, s, width: w, dark: dark, name: "full-" + name, wait: wait) }
        }
        // Terminal
        let term = s.host.module(TerminalModule.self)!; let t = TempFolder()
        term.customProfiles = [ShellProfile(name: "Demo", path: "/bin/sh")]; let pane = term.open(directory: t.url.path, profile: "Demo"); term.split(sideBySide: true); _ = await eventually { term.current?.panes.count == 2 }
        pane.run("printf '\\033[1;32mgreen\\033[0m \\033[34mblue\\033[0m \\033[7minverse\\033[0m 漢字 ok\\n'; ls -la /usr/share | head -12"); try await shot(term.makeView(), "terminal", wait: 900)
        // Automation
        let auto = s.host.module(AutomationModule.self)!; for w in Workflow.templates { auto.save(w) }
        try await shot(AutomationPage(module: auto), "workflows"); try await shot(AutomationPage(module: auto, editing: Workflow.templates[3]), "editor"); try await shot(ReviewSheet(module: auto, workflow: Workflow.templates[3]) {}, "review", false)
        // Developer
        let dev = s.host.module(DeveloperModule.self)!; let g = GitRepo(t.url); try await g.git(["init", "-q", "-b", "main"]); try await g.git(["config", "user.name", "T"]); try await g.git(["config", "user.email", "t@localhost"])
        t.file("Package.swift", "// demo"); t.file("CLAUDE.md", "# Rules"); try await g.git(["add", "-A"]); try await g.git(["commit", "-qm", "First version"]); _ = try await g.checkpoint("Before the refactor"); t.file("New file.swift")
        _ = await s.commands.run("developer.addProject", inputs: ["folder": t.url.path]); var p = dev.projects[0]; p.name = "Lantern"; p.test = "/usr/bin/true"; dev.update(p); _ = await s.commands.run("developer.test", inputs: ["project": p.id]); dev.tasks = [DevTask(project: p.id, title: "Write the release notes")]
        dev.prompts = [Prompt(title: "Explain a file", body: "Explain {{file}}")]; try dev.environments.save(.init(name: "Local", entries: EnvironmentProfiles.parse("PORT=80\nAPI_KEY=abc")))
        for tab in DeveloperPage.Tab.allCases { try await shot(DeveloperPage(module: dev, tab: tab), "developer-\(tab.rawValue)", tab == .projects) }
        for tab in ProjectPage.Tab.allCases { try await shot(ProjectPage(module: dev, project: p, back: {}, tab: tab), "project-\(tab.rawValue)", false) }
        // Local AI, against a stub
        let ai = s.host.module(AIModule.self)!; let v = try await StubServer { r in
            r.path == "/api/tags" ? .json(#"{"models":[{"name":"demo:4b","size":3300000000,"details":{"family":"demo","parameter_size":"4B","quantization_level":"Q4"}},{"name":"demo:9b","size":6600000000}]}"#)
                : r.path == "/api/ps" ? .json(#"{"models":[{"name":"demo:4b","size":3900000000,"expires_at":"2099-01-01T00:00:00Z"}]}"#) : r.path == "/api/version" ? .json(#"{"version":"1.0"}"#) : .json("{}") }
        ai.client = Ollama(base: v.url, timeout: 1); await ai.refresh(); ai.benchmarks = [.init(model: "demo:4b", date: .now, tokens: 128, tokensPerSecond: 41, promptPerSecond: 200, loadSeconds: 1.2, context: 4096), .init(model: "demo:9b", date: .now, tokens: 128, tokensPerSecond: 19, promptPerSecond: 90, loadSeconds: 2.2, context: 4096)]
        for tab in AIPage.Tab.allCases { ai.page = tab; try await shot(ai.makeView(), "ai-\(tab.rawValue)", tab == .models) }
        // Network and transfer
        let net = s.host.module(NetworkModule.self)!; for tab in NetworkPage.Tab.allCases { try await shot(NetworkPage(module: net, tab: tab), "network-\(tab.rawValue)", false) }
        let tr = s.host.module(TransferModule.self)!; try await tr.node!.start(); tr.node!.trusted = [.init(key: Data([1, 2, 3]), name: "Studio Mac", added: .now)]; tr.node!.showCode(host: "10.0.0.2"); try await shot(tr.makeView(), "transfer")
    }
}
