import AppKit
import SwiftUI
import WSCore

@MainActor @Observable
final class DeveloperModule: WorkstationModule {
    static let info = ModuleInfo("developer", "Developer", group: .developer, symbol: "hammer", summary: "Projects, Git, builds, tools and coding agents.", background: "Only builds and servers you start.")
    @ObservationIgnored let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    @ObservationIgnored var github = GitHubClient()
    let jobs: JobRunner
    init(suite: Suite) { self.suite = suite; jobs = JobRunner(suite: suite) }

    var projects: [Project] { get { suite.settings.get("developer.projects", []) } set { suite.settings.set("developer.projects", newValue) } }
    var prompts: [Prompt] { get { suite.settings.get("private.developer.prompts", []) } set { suite.settings.set("private.developer.prompts", newValue) } }
    var tasks: [DevTask] { get { suite.settings.get("private.developer.tasks", []) } set { suite.settings.set("private.developer.tasks", newValue) } }
    var requests: [APIRequest] { get { suite.settings.get("private.developer.requests", []) } set { suite.settings.set("private.developer.requests", newValue.map(\.withoutSecrets)) } }
    var githubOnline: Bool { get { suite.settings.get("developer.github.online", false) } set { suite.settings.set("developer.github.online", newValue) } }
    var environments: EnvironmentProfiles { EnvironmentProfiles(suite: suite) }
    var sessionRoot: URL { suite.home.appending(path: ".claude/projects") }

    func project(_ key: String?) throws -> Project {
        let key = key ?? ""
        guard let p = projects.first(where: { $0.id == key }) ?? projects.first(where: { $0.name.localizedCaseInsensitiveCompare(key) == .orderedSame }) else { throw Problem("No project is called “\(key)”") }
        return p
    }
    private func available(_ key: String?) throws -> Project { let p = try project(key); guard p.isAvailable else { throw Problem("\(p.name) is not available at \(p.path). Is its drive connected?") }; return p }
    func update(_ p: Project) { if let i = projects.firstIndex(where: { $0.id == p.id }) { projects[i] = p } }
    func activate() {}
    func deactivate() { jobs.stopAll() }

    /// The part of the command line that reopens a session. Only plain identifiers pass, so nothing else can reach the shell.
    static func resume(_ agent: String, _ session: String?) throws -> String {
        guard let s = session, !s.isEmpty else { return "" }
        guard s.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9-]{0,63}/#) != nil else { throw Problem("That is not a session") }
        return agent == "codex" ? " resume \(s)" : " --resume \(s)"
    }
    /// Where each agent's command line tool is, if installed.
    static func agentPath(_ name: String) -> String? { ToolPath.find(name) }

    private func job(_ i: Inputs, _ kind: JobRecord.Kind, _ command: (Project) -> String) async throws -> CommandResult {
        let p = try available(i["project"]), started = try jobs.start(p, kind, command: command(p)), r = try await jobs.finish(started.id)
        let counts = "\(r.errors) errors, \(r.warnings) warnings"
        switch r.state { case .passed: return CommandResult("\(p.name): \(kind.rawValue.lowercased()) passed", detail: counts); case .stopped: throw CancellationError(); default: throw Problem("\(p.name): \(kind.rawValue.lowercased()) failed. \(counts).") }
    }
    private func pure(_ id: String, _ title: String, _ symbol: String, _ inputs: [CommandInput], _ keywords: [String] = [], _ f: @escaping (Inputs) throws -> String) -> Command {
        Command("developer." + id, title, symbol: symbol, module: "developer", keywords: keywords, inputs: inputs) { i in let s = try f(i); return CommandResult(String(s.prefix(160)), copyable: s) }
    }

    var commands: [Command] {
        let which = CommandInput("project", "Project", placeholder: "Name"), text = CommandInput("text", "Text", kind: .multiline)
        let agent: (String, String) -> Command = { id, name in
            Command("developer.\(id).launch", "Start \(name)", subtitle: "Opens it in a terminal tab", symbol: "sparkles.rectangle.stack", module: "developer", keywords: ["agent", "ai", "session"], inputs: [which, CommandInput("session", "Session to resume", optional: true)], effect: .opensInterface, recovery: "Close the tab.",
                    availability: { Self.agentPath(id) == nil ? .unavailable("\(name) is not installed on this Mac") : .available }) { i in
                let p = try self.available(i["project"]); guard let tool = Self.agentPath(id) else { throw Problem("\(name) is not installed") }
                var line = ShellText.quoted(tool)
                line += try Self.resume(id, i["session"])
                let o = await self.suite.commands.run("terminal.run", inputs: ["command": line, "directory": p.path, "environment": p.environment]); guard o.succeeded else { throw Problem(o.message) }
                return CommandResult("\(name) started in \(p.name)")
            }
        }
        return [
            Command("developer.addProject", "Add project", symbol: "folder.badge.plus", module: "developer", inputs: [CommandInput("folder", "Project folder", kind: .folder)], effect: .changesSetting, recovery: "Remove it from the list. The folder is never touched.") { i in
                let u = URL(filePath: (i["folder"]! as NSString).expandingTildeInPath).standardizedFileURL; var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue else { throw Problem("That folder does not exist") }
                guard !self.projects.contains(where: { $0.path == u.path }) else { throw Problem("That project is already in the list") }
                let p = Project.detect(u); self.projects.append(p); return CommandResult("Added \(p.name)") },
            Command("developer.openProject", "Open project", symbol: "folder", module: "developer", inputs: [which, CommandInput("in", "Open in", kind: .choice(["Terminal", "Finder", "Editor"]), optional: true)], effect: .opensInterface) { i in
                let p = try self.available(i["project"])
                switch i["in"] ?? "" {
                case "Finder": guard !self.suite.isIsolated else { throw Problem("Not available with demo data") }; NSWorkspace.shared.open(p.url)
                case "Editor":
                    guard !self.suite.isIsolated else { throw Problem("Not available with demo data") }
                    let ids = ["com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "dev.zed.Zed", "com.apple.dt.Xcode"]
                    guard let app = ids.lazy.compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first else { throw Problem("No supported editor is installed") }
                    try await NSWorkspace.shared.open([p.url], withApplicationAt: app, configuration: .init())
                default: let o = await self.suite.commands.run("terminal.new", inputs: ["directory": p.path]); guard o.succeeded else { throw Problem(o.message) }
                }
                return CommandResult("Opened \(p.name)") },
            Command("developer.build", "Build project", symbol: "hammer", module: "developer", inputs: [which], effect: .writesFiles, recovery: "Build products can be deleted.") { try await self.job($0, .build) { $0.build } },
            Command("developer.test", "Test project", symbol: "checkmark.seal", module: "developer", inputs: [which], effect: .writesFiles, recovery: "Build products can be deleted.") { try await self.job($0, .test) { $0.test } },
            Command("developer.check", "Build and test project", subtitle: "Stops at the first failure", symbol: "checklist", module: "developer", inputs: [which], effect: .writesFiles, recovery: "Build products can be deleted.") { i in
                let p = try self.available(i["project"]); if !p.build.isEmpty { _ = try await self.job(i, .build) { $0.build } }; return try await self.job(i, .test) { $0.test } },
            Command("developer.serve", "Start local server", symbol: "server.rack", module: "developer", inputs: [which], effect: .network, recovery: "Stop it from Developer, or run Stop local servers.") { i in
                let p = try self.available(i["project"]); _ = try self.jobs.start(p, .server, command: p.serve); return CommandResult("\(p.name) server started", detail: p.serve) },
            Command("developer.stopServers", "Stop local servers", subtitle: "Only the ones started here", symbol: "stop", module: "developer", effect: .changesSetting, recovery: "Start them again.") { _ in
                let s = self.jobs.running.filter { $0.kind == .server }; s.forEach { self.jobs.stop($0.id) }; return CommandResult(s.isEmpty ? "No server was running" : "Stopped \(s.count)") },
            Command("developer.dependencies.install", "Install dependencies", symbol: "shippingbox", module: "developer", inputs: [which, CommandInput("manager", "Package tool")], effect: .network, recovery: "Delete the installed packages.", preview: { i in
                let p = try self.available(i["project"]), m = try self.manager(i, p)
                return CommandPreview("Install \(m.name) dependencies for \(p.name)?", changes: [Change("Runs", to: ([m.tool] + m.install).joined(separator: " "), reversible: false), Change("In", to: p.path, reversible: false)], warning: "This downloads packages, and packages can run their own install scripts.", confirmLabel: "Install")
            }) { i in
                let p = try self.available(i["project"]), m = try self.manager(i, p); let r = try await self.jobs.finish(try self.jobs.start(p, .install, command: ([m.tool] + m.install).joined(separator: " "), arguments: [m.tool] + m.install).id)
                guard r.state == .passed else { throw Problem("\(m.name) did not finish. See the log.") }; return CommandResult("\(m.name) finished for \(p.name)") },
            Command("developer.checkpoint", "Save Git checkpoint", subtitle: "Private snapshot. Your branch and staged files stay as they are.", symbol: "clock.badge.checkmark", module: "developer", keywords: ["git", "snapshot", "backup"], inputs: [which, CommandInput("note", "Note", optional: true)], effect: .writesFiles, recovery: "Delete the checkpoint.") { i in
                let p = try self.available(i["project"]), c = try await GitRepo(p.url).checkpoint(i["note"] ?? ""); return CommandResult("Checkpoint saved for \(p.name)", detail: String(c.commit.prefix(8))) },
            Command("developer.checkpoint.branch", "Bring back a checkpoint", subtitle: "As a new branch. Files do not change.", symbol: "arrow.uturn.backward", module: "developer", inputs: [which, CommandInput("checkpoint", "Checkpoint")], effect: .writesFiles, recovery: "Delete the new branch.") { i in
                let b = try await GitRepo(try self.available(i["project"]).url).branch(from: i["checkpoint"]!); return CommandResult("Created \(b)", detail: "Switch to it when you are ready.") },
            Command("developer.checkpoint.delete", "Delete checkpoint", symbol: "trash", module: "developer", inputs: [which, CommandInput("checkpoint", "Checkpoint")], effect: .irreversible, preview: { i in
                CommandPreview("Delete this checkpoint?", changes: [Change("Checkpoint", to: i["checkpoint"]!, reversible: false)], warning: "Git may discard its files later.", confirmLabel: "Delete") }) { i in
                try await GitRepo(try self.available(i["project"]).url).deleteCheckpoint(i["checkpoint"]!); return CommandResult("Checkpoint deleted") },
            Command("developer.workspace.add", "Create agent workspace", subtitle: "A separate Git worktree and branch", symbol: "square.split.bottomrightquarter", module: "developer", inputs: [which, CommandInput("name", "Name")], effect: .writesFiles, recovery: "Remove the workspace.") { i in
                let u = try await GitRepo(try self.available(i["project"]).url).addWorktree(i["name"]!); return CommandResult("Workspace ready", detail: u.path) },
            Command("developer.workspace.remove", "Remove agent workspace", symbol: "trash", module: "developer", inputs: [which, CommandInput("path", "Workspace")], effect: .writesFiles, recovery: "Take the folder out of the Trash. Its branch is kept.", preview: { i in
                let ignored = try await GitRepo(try self.available(i["project"]).url).ignoredFiles(i["path"]!)
                return CommandPreview("Move this workspace to the Trash?", changes: [Change("Folder", from: i["path"]!, to: "Trash")] + (ignored.isEmpty ? [] : [Change("Files Git ignores", to: ignored.prefix(6).joined(separator: ", ") + (ignored.count > 6 ? " and \(ignored.count - 6) more" : ""))]), warning: "It stops if there are unsaved changes. The branch is kept.", confirmLabel: "Move to Trash") }) { i in
                try await GitRepo(try self.available(i["project"]).url).removeWorktree(i["path"]!, trash: { u in if self.suite.isIsolated { try FileManager.default.removeItem(at: u) } else { try FileManager.default.trashItem(at: u, resultingItemURL: nil) } }); return CommandResult("Workspace moved to the Trash", detail: "Its branch is still there.") },
            Command("developer.release.tag", "Tag a release", subtitle: "Local only. Nothing is pushed.", symbol: "tag", module: "developer", inputs: [which, CommandInput("tag", "Tag", placeholder: "v1.0.0"), CommandInput("notes", "Notes", kind: .multiline, optional: true)], effect: .writesFiles, recovery: "Delete the tag with git tag -d.", preview: { i in
                let p = try self.available(i["project"]), s = try await GitRepo(p.url).status()
                return CommandPreview("Tag \(p.name) as \(i["tag"]!)?", changes: [Change("Tag", to: i["tag"]!), Change("Commit", to: String((s.head ?? "none").prefix(8)))], warning: s.isClean ? nil : "\(s.files.count) changed files are not part of this commit.", confirmLabel: "Create tag")
            }) { i in try await GitRepo(try self.available(i["project"]).url).tag(i["tag"]!, message: i["notes"] ?? ""); return CommandResult("Tagged \(i["tag"]!)", detail: "It exists on this Mac only.") },
            Command("developer.instructions.save", "Save project instructions", symbol: "doc.text", module: "developer", inputs: [which, CommandInput("file", "File", kind: .choice(Instructions.names)), CommandInput("text", "Text", kind: .multiline)], effect: .writesFiles, recovery: "The previous version is kept in Workstation's data folder.", preview: { i in
                let p = try self.available(i["project"]), old = try Instructions(project: p.url).read(i["file"]!)
                return CommandPreview("Save \(i["file"]!) in \(p.name)?", changes: [Change(i["file"]!, from: old.map { "\($0.count) characters" } ?? "Does not exist", to: "\(i["text"]!.count) characters")], confirmLabel: "Save")
            }) { i in try Instructions(project: try self.available(i["project"]).url).write(i["file"]!, i["text"]!, backups: self.suite.dataDirectory.appending(path: "InstructionBackups")); return CommandResult("Saved \(i["file"]!)") },
            Command("developer.ports", "Show listening ports", symbol: "point.3.filled.connected.trianglepath.dotted", module: "developer", keywords: ["lsof", "server"]) { _ in
                guard !self.suite.isIsolated else { throw Problem("Not available with demo data") }
                let p = try await Port.listening(); return CommandResult("\(p.count) ports are open", detail: p.prefix(12).map { "\($0.port)  \($0.process)" }.joined(separator: "\n"), copyable: p.map { "\($0.port)\t\($0.process)\t\($0.pid)\t\($0.address)" }.joined(separator: "\n")) },
            Command("developer.ports.stop", "Stop the process on a port", symbol: "xmark.circle", module: "developer", inputs: [CommandInput("pid", "Process number", kind: .number), CommandInput("port", "Port", kind: .number)], effect: .irreversible, preview: { i in
                let t = try await self.owner(i); return CommandPreview("Ask \(t.process) to quit?", changes: [Change("Process", to: "\(t.process) (\(t.pid))", reversible: false), Change("Port", to: "\(t.port)", reversible: false)], warning: "Unsaved work in that process may be lost.", confirmLabel: "Quit process")
            }) { i in let t = try await self.owner(i); guard kill(t.pid, SIGTERM) == 0 else { throw Problem("macOS did not allow that") }; return CommandResult("Asked \(t.process) to quit") },
            agent("claude", "Claude Code"), agent("codex", "Codex"),
            Command("developer.pickColor", "Pick a color from the screen", symbol: "eyedropper", module: "developer", effect: .opensInterface, availability: { [suite] in suite.isIsolated ? .unavailable("Not available with demo data") : .available }) { _ in
                guard let c = await NSColorSampler().sample()?.usingColorSpace(.sRGB) else { throw CancellationError() }
                let r = DevTools.RGB(r: min(max(c.redComponent, 0), 1), g: min(max(c.greenComponent, 0), 1), b: min(max(c.blueComponent, 0), 1)); self.pickedColor = r; return CommandResult(r.hex, copyable: r.hex) },
            pure("json", "Format JSON", "curlybraces", [text]) { try DevTools.json($0["text"]!) }, pure("base64.encode", "Encode Base64", "arrow.right.square", [text]) { DevTools.encode64($0["text"]!) },
            pure("base64.decode", "Decode Base64", "arrow.left.square", [text]) { try DevTools.decode64($0["text"]!) }, pure("uuid", "Generate UUID", "number", []) { _ in DevTools.uuids(1)[0] },
            pure("timestamp", "Convert timestamp", "calendar.badge.clock", [CommandInput("time", "Time", placeholder: "1767000000 or 2026-12-29T09:30:00Z")], ["epoch", "unix"]) { DevTools.times(try DevTools.date($0["time"]!)).map { "\($0.0): \($0.1)" }.joined(separator: "\n") },
        ]
    }
    var pickedColor: DevTools.RGB?
    private func manager(_ i: Inputs, _ p: Project) throws -> DependencyManager {
        guard let m = DependencyManager.detect(p.url).first(where: { $0.id == i["manager"] }), !m.install.isEmpty else { throw Problem("\(p.name) does not use that package tool") }
        guard ToolPath.find(m.tool) != nil else { throw Problem("\(m.tool) is not installed") }; return m
    }
    /// The port must still belong to that process, and to this user.
    private func owner(_ i: Inputs) async throws -> Port {
        guard let p = try await Port.listening().first(where: { "\($0.pid)" == i["pid"] && "\($0.port)" == i["port"] }) else { throw Problem("That process no longer uses the port") }
        guard p.user == NSUserName(), p.pid != getpid(), p.pid > 1 else { throw Problem("\(p.process) belongs to macOS or another user") }; return p
    }

    func search(_ query: String) async -> [SearchHit] {
        let saved: [SavedCommand] = suite.settings.get("terminal.saved", [])
        return projects.compactMap { p in
            let s = Fuzzy.score(query, p.name); return s > 0 ? SearchHit(id: "project." + p.id, title: p.name, subtitle: p.isAvailable ? p.path : "Not available", symbol: "folder", group: "Projects", score: s, command: "developer.openProject", inputs: ["project": p.id]) : nil
        } + saved.compactMap { c in
            let s = max(Fuzzy.score(query, c.name), Fuzzy.score(query, c.command) * 0.9); return s > 0 ? SearchHit(id: "saved." + c.id, title: c.name, subtitle: c.command, symbol: "terminal", group: "Saved commands", score: s, command: "terminal.run", inputs: ["command": c.command, "directory": c.directory]) : nil
        }
    }
    func makeView() -> AnyView { AnyView(DeveloperPage(module: self)) }
}
