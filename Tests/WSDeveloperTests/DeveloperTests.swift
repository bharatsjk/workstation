import Foundation
import Testing
@testable import WSCore
@testable import WSDeveloper

@MainActor @Suite struct DeveloperModuleTests {
    private func rig(_ modules: [any WorkstationModule.Type] = [DeveloperModule.self]) -> (WSCore.Suite, DeveloperModule) {
        let s = WSCore.Suite.testing(modules: modules); return (s, s.host.module(DeveloperModule.self)!)
    }
    private func add(_ s: WSCore.Suite, _ m: DeveloperModule, _ t: TempFolder, _ edit: (inout Project) -> Void = { _ in }) async -> Project {
        _ = await s.commands.run("developer.addProject", inputs: ["folder": t.url.path]); var p = m.projects.last!; edit(&p); m.update(p); return p
    }

    @Test func projectsAreDetectedAndSearchable() async throws {
        let (s, m) = rig(), t = TempFolder(); t.file("Package.swift", ".package(url: \"https://example.test/x.git\", from: \"1.0.0\")"); let p = await add(s, m, t)
        #expect(p.build == "swift build" && p.test == "swift test"); #expect(!(await s.commands.run("developer.addProject", inputs: ["folder": t.url.path]).succeeded))
        s.settings.set("terminal.saved", [SavedCommand(name: "Watch logs", command: "tail -f x")])
        #expect(await m.search(p.name).first?.command == "developer.openProject"); let h = await m.search("watch"); #expect(h.first?.group == "Saved commands" && h.first?.command == "terminal.run")
        #expect(DependencyManager.detect(t.url).map(\.id) == ["swift"]); #expect(DependencyManager.detect(t.url)[0].direct(t.url) == ["https://example.test/x.git"])
    }
    @Test func openProjectUsesTheTerminal() async throws {
        let (s, m) = rig([DeveloperModule.self, TerminalModule.self]), t = TempFolder(), p = await add(s, m, t)
        #expect(await s.commands.run("developer.openProject", inputs: ["project": p.name]).succeeded)
        let term = s.host.module(TerminalModule.self)!; #expect(await eventually { term.current?.active?.process?.workingDirectory == t.url.path }); s.host.stopAll()
    }
    @Test func dependencyManagersReadManifests() {
        let t = TempFolder()
        t.file("package.json", #"{"dependencies":{"react":"^19"},"devDependencies":{"vite":"7"}}"#); t.file("pnpm-lock.yaml"); t.file("requirements.txt", "# c\nnumpy==2\n-r x\n")
        t.file("Cargo.toml", "[package]\nname = \"x\"\n[dependencies]\nserde = \"1\"\n"); t.file("go.mod", "module x\nrequire (\n\tgithub.com/a/b v1.2.3\n)\n")
        let d = Dictionary(uniqueKeysWithValues: DependencyManager.detect(t.url).map { ($0.id, $0) }); #expect(Set(d.keys) == ["pnpm", "pip", "cargo", "go"])
        #expect(d["pnpm"]?.direct(t.url) == ["react ^19", "vite 7"]); #expect(d["pip"]?.direct(t.url) == ["numpy==2"]); #expect(d["cargo"]?.direct(t.url) == ["serde"]); #expect(d["go"]?.direct(t.url) == ["github.com/a/b"])
        #expect(d["cargo"]?.hasLock(t.url) == false)
    }
    @Test func installNeverStartsWithoutAPreview() async {
        let (s, m) = rig(), t = TempFolder(); t.file("requirements.txt", "x"); let p = await add(s, m, t)
        guard case .needsConfirmation(let v) = await s.commands.run("developer.dependencies.install", inputs: ["project": p.id, "manager": "pip"]) else { Issue.record("no preview"); return }
        #expect(v.changes[0].to == "python3 -m pip install -r requirements.txt"); #expect(m.jobs.records.isEmpty)
    }
    @Test func buildsRunAndKeepTheirLogs() async throws {
        let (s, m) = rig(), t = TempFolder(); t.file("b.sh", "echo 'a.c:1: warning: meh'; echo 'a.c:2: error: bad'; exit 3"); let p = await add(s, m, t) { $0.build = "/bin/sh b.sh"; $0.test = "/usr/bin/true" }
        #expect(!(await s.commands.run("developer.build", inputs: ["project": p.id]).succeeded))
        let r = m.jobs.records[0]; #expect(r.state == .failed && r.status == 3 && r.errors == 1 && r.warnings == 1); #expect(m.jobs.log(r.id).contains("error: bad"))
        #expect(await s.commands.run("developer.test", inputs: ["project": p.id]).succeeded)
        // Check stops at the failed build, so no second test run appears.
        #expect(!(await s.commands.run("developer.check", inputs: ["project": p.id]).succeeded)); #expect(m.jobs.records.count == 3)
    }
    @Test func serversStopOnRequestAndOnDisable() async throws {
        let (s, m) = rig(), t = TempFolder(), p = await add(s, m, t) { $0.serve = "/bin/sleep 30" }, i = ["project": p.id]
        #expect(await s.commands.run("developer.serve", inputs: i).succeeded); #expect(m.jobs.running.count == 1); #expect(!(await s.commands.run("developer.serve", inputs: i).succeeded))
        await s.commands.run("developer.stopServers"); #expect(await eventually { m.jobs.records[0].state == .stopped })
        await s.commands.run("developer.serve", inputs: i); #expect(m.jobs.running.count == 1); s.host.setOn("developer", false); #expect(await eventually { m.jobs.records[0].state == .stopped })
    }
    @Test func stoppingAServerEndsWhatItStarted() async throws {
        let (s, m) = rig(), t = TempFolder(); t.file("serve.sh", "sleep 30 & echo child $!; wait"); let p = await add(s, m, t) { $0.serve = "/bin/sh serve.sh" }; await s.commands.run("developer.serve", inputs: ["project": p.id])
        let id = m.jobs.records[0].id; try #require(await eventually { m.jobs.log(id).hasPrefix("child ") }); let child = try #require(Int32(m.jobs.log(id).dropFirst(6))); #expect(kill(child, 0) == 0)
        await s.commands.run("developer.stopServers"); #expect(await eventually { kill(child, 0) != 0 }); #expect(await eventually { m.jobs.records[0].state == .stopped })
    }
    @Test func secretsStayInTheKeychainAndOutOfLogs() async throws {
        let (s, m) = rig(), e = m.environments, entries = EnvironmentProfiles.parse("# c\nexport API_TOKEN=\"example22\"\nPORT=80 # web\nbad line\n1X=2")
        #expect(entries.map(\.name) == ["API_TOKEN", "PORT"]); #expect(entries.map(\.value) == ["example22", "80"]); #expect(entries.map(\.isSecret) == [true, false])
        let prof = EnvironmentProfile(name: "Dev", entries: entries); try e.save(prof); #expect(e.all[0].entries[0].value.isEmpty); #expect(try e.resolve("Dev") == ["API_TOKEN": "example22", "PORT": "80"])
        let t = TempFolder(); t.file("p.sh", "echo token=$API_TOKEN port=$PORT"); let p = await add(s, m, t) { $0.test = "/bin/sh p.sh"; $0.environment = prof.id }
        #expect(await s.commands.run("developer.test", inputs: ["project": p.id]).succeeded); #expect(m.jobs.log(m.jobs.records[0].id) == "token=••• port=80")
        try e.delete(prof.id); #expect(throws: Problem.self) { try e.resolve("Dev") }; #expect(try s.secrets.read("environment.\(prof.id).\(entries[0].id)") == nil)
    }
    @Test func portsShowOurOwnListener() async throws {
        let l = try await StubServer { _ in .silent }, port = l.url.port!, p = try await Port.listening().first { $0.port == port }; #expect(p?.pid == getpid()); #expect(p?.user == NSUserName())
        // Workstation never offers to stop itself.
        let (s, _) = rig(); #expect(!(await s.commands.run("developer.ports.stop", inputs: ["pid": "\(getpid())", "port": "\(port)"]).succeeded))
        #expect(Port.parse("p12\ncnode\nLme\nn*:3000\nn[::1]:3000\np13\ncx\nLyou\nn127.0.0.1:1\n").map(\.port).sorted() == [1, 3000, 3000]); #expect(Port(pid: 1, process: "", user: "", address: "127.0.0.1", port: 1).isLocalOnly)
    }
    /// Uses a listener this test starts itself.
    @Test func portStopWaitsForConfirmation() async throws {
        let (s, _) = rig(), port = 20_000 + Int(getpid()) % 20_000, nc = Process(); nc.executableURL = URL(filePath: "/usr/bin/nc"); nc.arguments = ["-l", "127.0.0.1", "\(port)"]; nc.standardInput = Pipe(); try nc.run(); defer { nc.terminate() }
        var found = false; for _ in 0..<40 where !found { found = try await Port.listening().contains { $0.port == port && $0.pid == nc.processIdentifier }; if !found { try await Task.sleep(for: .milliseconds(50)) } }
        try #require(found); let i = ["pid": "\(nc.processIdentifier)", "port": "\(port)"]
        guard case .needsConfirmation(let p) = await s.commands.run("developer.ports.stop", inputs: i) else { Issue.record("no preview"); return }
        #expect(p.changes[0].to == "nc (\(nc.processIdentifier))"); #expect(nc.isRunning); #expect(await s.commands.run("developer.ports.stop", inputs: i, confirmed: true).succeeded); #expect(await eventually { !nc.isRunning })
    }
    @Test func xcodeStorageAndSimulatorsAreHonest() async throws {
        let t = TempFolder(); t.file("Developer/Xcode/DerivedData/x/y.o", String(repeating: "a", count: 9000)); let i = await XcodeStorage.scan(library: t.url)
        #expect(i.first { $0.name == "Build products" }?.bytes ?? 0 >= 9000); #expect(i.first { $0.name == "Archives" }?.bytes == nil)
        let json = #"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-26-0":[{"udid":"1","name":"iPhone","state":"Shutdown","isAvailable":true},{"udid":"2","name":"Old","state":"Shutdown","isAvailable":false}]}}"#
        #expect(try Simulator.parse(Data(json.utf8)).map(\.name) == ["iPhone"])
    }
    /// Synthetic files only.
    @Test func sessionsAreListedFromMetadata() throws {
        let t = TempFolder(), f = t.file("-a-b/one.jsonl", #"""
        {"type":"user","message":{"role":"user","content":"words that mention \"usage\""}}
        {"message":{"id":"m1","model":"model-x","content":"hi","usage":{"input_tokens":5,"output_tokens":1}},"costUSD":0.5}
        {"message":{"id":"m1","model":"model-x","usage":{"input_tokens":5,"output_tokens":9,"cache_read_input_tokens":100}},"costUSD":0.5}
        {"message":{"id":"m2","model":"model-y","usage":{"input_tokens":2,"output_tokens":3}}}
        """#); t.file("-a-b/notes.txt")
        let l = AgentSessions.list(root: t.url); #expect(l.map(\.id) == ["one"]); #expect(l[0].isActive()); #expect(l[0].folder == AgentSessions.folder(for: "/a/b"))
        let u = try AgentSessions.usage(f); #expect(u["model-x"] == .init(input: 5, output: 9, cacheRead: 100, cacheWrite: 0, replies: 1, cost: 0.5)); #expect(u["model-y"]?.total == 5 && u["model-y"]?.cost == nil)
        #expect(AgentSessions.parseProcesses("  12 01:02 /opt/x/claude\n 13 00:01 /bin/zsh\n").map(\.pid) == [12])
    }
    @Test func onlyPlainSessionNamesReachTheCommandLine() throws {
        #expect(try DeveloperModule.resume("claude", "ab-12") == " --resume ab-12"); #expect(try DeveloperModule.resume("codex", "ab") == " resume ab"); #expect(try DeveloperModule.resume("claude", nil) == "")
        for bad in ["x; true", "$(true)", "a b", "-x", "a\nb"] { #expect(throws: Problem.self) { try DeveloperModule.resume("claude", bad) } }
    }
    @Test func promptsTasksAndInstructions() async throws {
        let (s, m) = rig(), t = TempFolder(), p = await add(s, m, t), q = Prompt(title: "Fix", body: "Fix {{file}} and {{ file }} in {{place}}")
        #expect(q.blanks == ["file", "place"]); #expect(q.filled(["file": "a", "place": "b"]) == "Fix a and a in b"); m.prompts = [q]; m.tasks = [DevTask(project: p.id, title: "Ship")]; m.tasks[0].done = true; #expect(m.tasks[0].done && m.prompts == [q])
        t.file("CLAUDE.md", "old"); let i = ["project": p.id, "file": "CLAUDE.md", "text": "new"]
        guard case .needsConfirmation = await s.commands.run("developer.instructions.save", inputs: i) else { Issue.record("no preview"); return }
        #expect(await s.commands.run("developer.instructions.save", inputs: i, confirmed: true).succeeded); #expect(try Instructions(project: t.url).read("CLAUDE.md") == "new")
        let b = try FileManager.default.contentsOfDirectory(at: s.dataDirectory.appending(path: "InstructionBackups"), includingPropertiesForKeys: nil); #expect(try b.map { try String(contentsOf: $0, encoding: .utf8) } == ["old"])
    }
    @Test func textCommandsReturnCopyableResults() async {
        let (s, _) = rig(); guard case .success(let r) = await s.commands.run("developer.json", inputs: ["text": "{\"a\":1}"]) else { Issue.record("failed"); return }
        #expect(r.copyable == "{\n  \"a\": 1\n}"); #expect(!(await s.commands.run("developer.base64.decode", inputs: ["text": "%"]).succeeded))
    }
}
