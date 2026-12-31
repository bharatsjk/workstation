import SwiftUI
import WSCore

struct DeveloperPage: View {
    enum Tab: String, CaseIterable { case projects = "Projects", runs = "Runs", ports = "Ports", tools = "Tools", agents = "Agents", environments = "Environments" }
    @Environment(\.theme) private var theme
    let module: DeveloperModule
    @State var tab = Tab.projects
    @State var open: String?
    var body: some View {
        if let p = module.projects.first(where: { $0.id == open }) { ProjectPage(module: module, project: p) { open = nil } }
        else {
            Page("Developer", subtitle: "Projects, builds and small tools. Nothing here pushes or installs without asking.") {
                if tab == .projects { CommandButton("developer.addProject", title: "Add project", style: .primary) }
            } content: {
                Sections(selection: $tab)
                switch tab {
                case .projects: projects
                case .runs: RunsView(module: module)
                case .ports: PortsView(module: module)
                case .tools: ToolsView(module: module)
                case .agents: AgentsView(module: module)
                case .environments: EnvironmentsView(module: module)
                }
            }
        }
    }
    @ViewBuilder private var projects: some View {
        if module.projects.isEmpty { EmptyNote("No projects yet", "Add a folder to see its Git state, build it, start an agent in it and keep its tasks.") }
        else { VStack(spacing: 0) { ForEach(module.projects) { p in ProjectRow(module: module, project: p) { open = p.id } } } }
    }
}

private struct ProjectRow: View {
    let module: DeveloperModule, project: Project, open: () -> Void
    @State private var status: GitRepo.Status?
    var body: some View {
        Row(project.name, detail: project.isAvailable ? project.path : "Not available. Is its drive connected?", symbol: "folder") {
            HStack(spacing: Space.s) {
                if let s = status { Text(s.branch).font(.callout).lineLimit(1).truncationMode(.middle).frame(maxWidth: 160); Tag(s.summary) }
                CommandButton("developer.openProject", title: "Terminal", inputs: ["project": project.id]).disabled(!project.isAvailable)
                Button("Details", action: open).buttonStyle(.ws)
            }
        }.task(id: project.path) { if GitRepo.isRepo(project.url) { status = try? await GitRepo(project.url).status() } }
    }
}

struct ProjectPage: View {
    enum Tab: String, CaseIterable { case overview = "Overview", git = "Git", checkpoints = "Checkpoints", releases = "Releases", tasks = "Tasks" }
    @Environment(\.theme) private var theme
    let module: DeveloperModule, project: Project, back: () -> Void
    @State var tab = Tab.overview
    var body: some View {
        Page(project.name, subtitle: project.path) {
            Button("All projects", action: back).buttonStyle(.ws)
            CommandButton("developer.claude.launch", title: "Start Claude Code", inputs: ["project": project.id], style: .primary)
        } content: {
            Sections(selection: $tab)
            if !project.isAvailable { EmptyNote("This folder is not available", "Reconnect its drive, or remove the project. Removing it never touches files.") }
            switch tab {
            case .overview: ProjectOverview(module: module, project: project, removed: back)
            case .git: GitView(module: module, project: project)
            case .checkpoints: CheckpointsView(module: module, project: project)
            case .releases: ReleasesView(module: module, project: project)
            case .tasks: TasksView(module: module, project: project)
            }
        }
    }
}

private struct ProjectOverview: View {
    @Environment(\.theme) private var theme
    let module: DeveloperModule, project: Project, removed: () -> Void
    @State private var file = Instructions.names[0]
    @State private var text = ""
    @State private var loaded: String? = nil
    private func edit(_ key: WritableKeyPath<Project, String>) -> Binding<String> { .init(get: { project[keyPath: key] }, set: { var p = project; p[keyPath: key] = $0; module.update(p) }) }
    var body: some View {
        Block("Commands", note: "Run directly, without a shell", trailing: { CommandButton("developer.check", title: "Build and test", inputs: ["project": project.id]) }) {
            line("Build", \.build, "developer.build"); line("Test", \.test, "developer.test"); line("Server", \.serve, "developer.serve")
            Row("Environment", detail: "Applied to these commands and to agents") { Picker("Environment", selection: edit(\.environment)) { Text("None").tag(""); ForEach(module.environments.all) { Text($0.name).tag($0.id) } }.labelsHidden().fixedSize() }
        }
        Block("Dependencies") {
            let found = DependencyManager.detect(project.url)
            if found.isEmpty { Text("No package manifest was found.").foregroundStyle(theme.inkSoft) }
            ForEach(found) { m in
                let deps = m.direct(project.url), installed = ToolPath.find(m.tool) != nil
                Row(m.name, detail: [deps.isEmpty ? nil : "\(deps.count) direct: " + deps.prefix(8).joined(separator: ", "), m.hasLock(project.url) == false ? "No lock file" : nil, installed ? nil : "\(m.tool) is not installed"].compactMap { $0 }.joined(separator: " · ")) {
                    if !m.install.isEmpty { CommandButton("developer.dependencies.install", title: "Install…", inputs: ["project": project.id, "manager": m.id]).disabled(!installed) }
                }
            }
        }
        Block("Agent instructions", trailing: { Picker("File", selection: $file) { ForEach(Instructions.names, id: \.self) { Text($0).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize() }) {
            CodeBox(file, text: $text, height: 180)
            HStack { Text(loaded == nil ? "This file does not exist yet." : text == loaded ? "Saved" : "Edited").font(.caption).foregroundStyle(theme.inkSoft); Spacer()
                CommandButton("developer.instructions.save", title: "Save…", inputs: ["project": project.id, "file": file, "text": text]) { if $0.succeeded { loaded = text } }.disabled(text == (loaded ?? "")) }
        }.task(id: file) { loaded = try? Instructions(project: project.url).read(file); text = loaded ?? "" }
        Button("Remove from list") { module.projects.removeAll { $0.id == project.id }; removed() }.buttonStyle(.wsDanger).help("Files are not touched")
    }
    private func line(_ t: String, _ key: WritableKeyPath<Project, String>, _ cmd: String) -> some View {
        Row(t) { HStack { Field(t + " command", text: edit(key), prompt: "Not set").font(.callout.monospaced()).frame(minWidth: 160, maxWidth: 320); CommandButton(cmd, title: "Run", inputs: ["project": project.id]).disabled(project[keyPath: key].isEmpty) } }
    }
}

/// Loads once, shows the failure in words.
private struct Loaded<T, Content: View>: View {
    let key: String, load: () async throws -> T; @ViewBuilder let content: (T) -> Content
    @State private var value: T? = nil
    @State private var error: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            if let value { content(value) } else if let error { EmptyNote("Nothing to show", error) } else { ProgressView().controlSize(.small) }
        }.task(id: key) { do { value = try await load(); error = nil } catch is CancellationError {} catch { self.error = error.localizedDescription } }
    }
}

private struct GitView: View {
    @Environment(\.theme) private var theme
    let module: DeveloperModule, project: Project
    @State private var turn = 0
    struct State_: Sendable { var status: GitRepo.Status, branches: [GitRepo.Branch], log: [GitRepo.Commit], trees: [GitRepo.Worktree], github: GitRepo.GitHub? }
    var body: some View {
        let g = GitRepo(project.url)
        Loaded(key: "\(project.id)-\(turn)", load: { State_(status: try await g.status(), branches: try await g.branches(), log: try await g.log(30), trees: try await g.worktrees(), github: await g.github()) }) { s in
            Block(s.status.branch, note: s.status.summary, trailing: { Button("Refresh") { turn += 1 }.buttonStyle(.ws) }) {
                ForEach(s.status.files.prefix(12)) { Row($0.path) { [f = $0] in Tag(f.state) } }
                if s.status.files.count > 12 { Text("and \(s.status.files.count - 12) more").font(.caption).foregroundStyle(theme.inkSoft) }
            }
            if let h = s.github { GitHubBlock(module: module, repo: h) }
            Block("Branches") { ForEach(s.branches.prefix(20)) { b in Row(b.name, detail: b.subject) { HStack { if b.isCurrent { Tag("Current", symbol: "checkmark", strong: true) }; if !b.track.isEmpty { Tag(b.track) }; Text(b.date?.formatted(date: .abbreviated, time: .omitted) ?? "").foregroundStyle(theme.inkSoft) } } } }
            Block("Agent workspaces", note: "Separate folders on their own branches", trailing: { CommandButton("developer.workspace.add", title: "New workspace…", inputs: ["project": project.id]) { if $0.succeeded { turn += 1 } } }) {
                if s.trees.count < 2 { Text("Give each agent its own copy of the files, so parallel work never collides.").foregroundStyle(theme.inkSoft).font(.callout) }
                ForEach(s.trees.filter { !$0.isMain }) { t in Row((t.path as NSString).lastPathComponent, detail: t.branch) { HStack { CommandButton("terminal.new", title: "Terminal", inputs: ["directory": t.path]); CommandButton("developer.workspace.remove", title: "Remove…", inputs: ["project": project.id, "path": t.path]) { if $0.succeeded { turn += 1 } } } } }
            }
            Block("History") { ForEach(s.log) { c in Row(c.subject, detail: c.author + " · " + c.date.formatted(date: .abbreviated, time: .shortened)) { Text(c.short).font(.callout.monospaced()).foregroundStyle(theme.inkSoft).textSelection(.enabled) } } }
        }
    }
}

private struct GitHubBlock: View {
    let module: DeveloperModule, repo: GitRepo.GitHub
    @State private var info: GitHubClient.Repo? = nil
    @State private var release: GitHubClient.Release? = nil
    @State private var error: String? = nil
    var body: some View {
        Block("GitHub", note: repo.owner + "/" + repo.repo, trailing: { ForEach(["pulls", "issues", "actions"], id: \.self) { Link($0.capitalized, destination: repo.link($0)).padding(.leading, 6) } }) {
            Row("Look up public details", detail: "Sends the repository name to api.github.com. Off by default.") { Toggle("Public details", isOn: .init(get: { module.githubOnline }, set: { module.githubOnline = $0 })).labelsHidden() }
            if module.githubOnline { Row(info.map { "\($0.open_issues_count) open issues, \($0.stargazers_count) stars" } ?? error ?? "Not loaded", detail: release.map { "Latest release \($0.tag_name)" }) { Button("Load") { load() }.buttonStyle(.ws).disabled(module.suite.isIsolated) } }
        }
    }
    private func load() { Task { do { info = try await module.github.repo(repo); release = try? await module.github.latestRelease(repo); error = nil } catch { self.error = error.localizedDescription } } }
}

private struct CheckpointsView: View {
    let module: DeveloperModule, project: Project
    @State private var turn = 0
    var body: some View {
        Loaded(key: "\(project.id)-\(turn)", load: { try await GitRepo(project.url).listCheckpoints() }) { list in
            Block("Checkpoints", note: "Kept on a private Git reference", trailing: { CommandButton("developer.checkpoint", title: "Save checkpoint", inputs: ["project": project.id]) { _ in turn += 1 } }) {
                if list.isEmpty { EmptyNote("No checkpoints", "Take one before an agent or a risky change. It holds every file Git does not ignore, and leaves your branch alone.") }
                ForEach(list) { c in Row(c.note, detail: c.date.formatted(date: .abbreviated, time: .standard) + " · " + c.commit.prefix(8)) { HStack {
                    CommandButton("developer.checkpoint.branch", title: "Bring back", inputs: ["project": project.id, "checkpoint": c.id]); CommandButton("developer.checkpoint.delete", title: "Delete…", inputs: ["project": project.id, "checkpoint": c.id]) { _ in turn += 1 } } } }
            }
        }
    }
}

private struct ReleasesView: View {
    @Environment(\.theme) private var theme
    let module: DeveloperModule, project: Project
    @State private var turn = 0
    @State private var bump = GitRepo.Bump.patch
    var body: some View {
        let g = GitRepo(project.url)
        Loaded(key: "\(project.id)-\(turn)", load: { let t = try await g.tags(); return (t, try await g.notes(since: t.first?.name)) }) { (tags: [GitRepo.TagInfo], notes: String) in
            let next = GitRepo.next(after: tags.first?.name, bump)
            Block("Next release", note: tags.first.map { "After \($0.name)" }) {
                Row("Version") { HStack { Picker("Kind", selection: $bump) { ForEach(GitRepo.Bump.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize(); Text(next).monospaced() } }
                CodeBox("Changes since the last release", output: notes.isEmpty ? "No commits since the last release." : notes, height: 150)
                HStack { Text("Tags stay on this Mac until you push them yourself.").font(.caption).foregroundStyle(theme.inkSoft); Spacer(); CommandButton("developer.release.tag", title: "Tag \(next)…", inputs: ["project": project.id, "tag": next, "notes": notes]) { if $0.succeeded { turn += 1 } }.disabled(notes.isEmpty) }
            }
            if !tags.isEmpty { Block("Tags") { ForEach(tags.prefix(20)) { t in Row(t.name, detail: t.subject) { Text(t.date?.formatted(date: .abbreviated, time: .omitted) ?? "").foregroundStyle(theme.inkSoft) } } } }
        }
    }
}

private struct TasksView: View {
    let module: DeveloperModule, project: Project
    @State private var title = ""
    var body: some View {
        let mine = module.tasks.filter { $0.project == project.id }
        Block("Tasks", note: "\(mine.filter { !$0.done }.count) open") {
            HStack { Field("New task", text: $title).onSubmit(add); Button("Add", action: add).buttonStyle(.ws).disabled(title.isEmpty) }
            ForEach(mine.sorted { !$0.done && $1.done }) { t in
                HStack { Toggle(t.title, isOn: .init(get: { t.done }, set: { on in if let i = module.tasks.firstIndex(where: { $0.id == t.id }) { module.tasks[i].done = on } })).toggleStyle(.checkbox).strikethrough(t.done); Spacer(); IconButton("Delete task", "trash") { module.tasks.removeAll { $0.id == t.id } } }.padding(.vertical, 3)
            }
        }
    }
    private func add() { guard !title.isEmpty else { return }; module.tasks.append(DevTask(project: project.id, title: title)); title = "" }
}

private struct RunsView: View {
    @Environment(\.theme) private var theme
    let module: DeveloperModule
    @State private var open: String?
    var body: some View {
        Block("Builds, tests and servers", note: "Last \(JobRunner.kept)", trailing: { if module.jobs.running.contains(where: { $0.kind == .server }) { CommandButton("developer.stopServers") } }) {
            if module.jobs.records.isEmpty { EmptyNote("Nothing has run yet", "Open a project and run its build or tests. The full log stays here.") }
            ForEach(module.jobs.records) { r in
                Row("\(r.projectName) · \(r.kind.rawValue)", detail: r.command + " · " + r.started.formatted(date: .abbreviated, time: .shortened)) { HStack {
                    if r.errors + r.warnings > 0 { Text("\(r.errors) errors, \(r.warnings) warnings").font(.callout).foregroundStyle(theme.inkSoft) }
                    Tag(r.state.rawValue, symbol: r.state == .passed ? "checkmark" : r.state == .running ? "play.fill" : "xmark", strong: r.state == .running)
                    if r.state == .running { Button("Stop") { module.jobs.stop(r.id) }.buttonStyle(.ws) }
                    Button(open == r.id ? "Hide log" : "Log") { open = open == r.id ? nil : r.id }.buttonStyle(.ws)
                } }
                if open == r.id { let t = module.jobs.log(r.id); CodeBox("Log", output: t.isEmpty ? "No output yet" : t, height: 260); Button("Copy log") { Clipboard.copy(t) }.buttonStyle(.ws) }
            }
        }
    }
}

private struct PortsView: View {
    @Environment(\.theme) private var theme
    let module: DeveloperModule
    @State private var ports: [Port]? = nil
    @State private var error: String? = nil
    @State private var storage: [XcodeStorage.Item]? = nil
    @State private var sims: [Simulator]? = nil
    @State private var simError: String? = nil
    var body: some View {
        Block("Listening ports", note: "Read once, when you ask", trailing: { Button(ports == nil ? "Show" : "Refresh") { load() }.buttonStyle(.ws).disabled(module.suite.isIsolated) }) {
            if let error { EmptyNote("Ports could not be read", error) }
            if ports == nil, error == nil { EmptyNote("See which app holds a port", "Lists programs on this Mac that accept connections.") }
            ForEach(ports ?? []) { p in Row("\(p.port)", detail: "\(p.process) · process \(p.pid)") { HStack { Tag(p.isLocalOnly ? "This Mac only" : "Open to the network"); if p.user == NSUserName() { CommandButton("developer.ports.stop", title: "Quit…", inputs: ["pid": "\(p.pid)", "port": "\(p.port)"]) { if $0.succeeded { load() } } } } } }
        }
        Block("Xcode storage", trailing: { Button("Measure") { Task { storage = await XcodeStorage.scan(library: module.suite.home.appending(path: "Library")) } }.buttonStyle(.ws) }) {
            if let storage { ForEach(storage) { i in Row(i.name, detail: i.note) { Text(i.bytes.map(Format.bytes) ?? "Not found").foregroundStyle(i.bytes == nil ? theme.inkSoft : theme.ink) } } } else { Text("Measures build products, archives and simulators. Nothing is deleted here.").font(.callout).foregroundStyle(theme.inkSoft) }
        }
        Block("Simulators", trailing: { Button("Load") { Task { do { sims = try await Simulator.list(); simError = nil } catch { simError = error.localizedDescription } } }.buttonStyle(.ws).disabled(module.suite.isIsolated) }) {
            if let simError { Text(simError).font(.callout).foregroundStyle(theme.inkSoft) } else if sims == nil { Text("Needs Xcode.").font(.callout).foregroundStyle(theme.inkSoft) }
            ForEach(sims ?? []) { s in Row(s.name, detail: s.runtime) { Tag(s.state) } }
        }
    }
    private func load() { Task { do { ports = try await Port.listening(); error = nil } catch { self.error = error.localizedDescription } } }
}

private struct ToolsView: View {
    enum Kind: String, CaseIterable { case json = "JSON", base64 = "Base64", regex = "Regex", color = "Color", uuid = "UUID", time = "Timestamp", markdown = "Markdown", api = "API request" }
    @Environment(\.theme) private var theme
    let module: DeveloperModule
    @State private var kind = Kind.json
    @State private var input = ""
    @State private var second = ""
    @State private var flag = false
    @State private var count = 1
    @State private var uuids: [String] = []
    private func result(_ f: () throws -> String) -> (String, String?) { do { return (try f(), nil) } catch { return ("", error.localizedDescription) } }
    var body: some View {
        Picker("Tool", selection: $kind) { ForEach(Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.fixedSize().onChange(of: kind) { input = ""; second = ""; flag = false }
        switch kind {
        case .json: twoBoxes("Paste JSON", toggle: "Compact") { try DevTools.json(input, indent: flag ? nil : 2) }
        case .base64: twoBoxes("Text or Base64", toggle: "Decode") { flag ? try DevTools.decode64(input) : DevTools.encode64(input) }
        case .regex: regex
        case .color: color
        case .uuid:
            Block("UUID", trailing: { Button("Generate") { uuids = DevTools.uuids(count, version7: flag) }.buttonStyle(.ws) }) {
                HStack { Stepper("\(count)", value: $count, in: 1...100); Toggle("Time-ordered (version 7)", isOn: $flag) }
                if !uuids.isEmpty { output(uuids.joined(separator: "\n")) }
            }
        case .time:
            Block("Timestamp", trailing: { Button("Now") { input = String(Int(Date.now.timeIntervalSince1970)) }.buttonStyle(.ws) }) {
                Field("Time", text: $input, prompt: "1767000000 or 2026-12-29T09:30:00Z")
                if !input.isEmpty { if let d = try? DevTools.date(input) { ForEach(DevTools.times(d), id: \.0) { copyRow($0.0, $0.1) } } else { problem("That is not a time I can read.") } }
            }
        case .markdown: Block("Markdown") { ViewThatFits(in: .horizontal) { HStack(alignment: .top) { md.frame(minWidth: 380) }; VStack { md } } }
        case .api: APIView(module: module)
        }
    }
    @ViewBuilder private var md: some View { CodeBox("Markdown", text: $input, height: 340); ScrollView { MarkdownView(text: input).padding(10) }.frame(maxWidth: .infinity).frame(height: 340).background(theme.raised, in: .rect(cornerRadius: 6)) }
    @ViewBuilder private func twoBoxes(_ prompt: String, toggle: String, _ f: () throws -> String) -> some View {
        let (out, error) = input.isEmpty ? ("", nil) : result(f)
        Block(kind.rawValue, note: prompt, trailing: { Toggle(toggle, isOn: $flag).toggleStyle(.checkbox) }) { CodeBox(prompt, text: $input, height: 170); if let error { problem(error) } else { output(out) } }
    }
    private func output(_ s: String) -> some View { VStack(alignment: .trailing) { CodeBox("Result", output: s, height: 170); Button("Copy") { Clipboard.copy(s) }.buttonStyle(.ws).disabled(s.isEmpty) } }
    private func problem(_ s: String) -> some View { Label(s, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(theme.danger) }
    private func copyRow(_ t: String, _ v: String) -> some View { Row(t) { HStack { Text(v).textSelection(.enabled); IconButton("Copy \(t)", "doc.on.doc") { Clipboard.copy(v) } } } }
    @ViewBuilder private var regex: some View {
        let found = second.isEmpty ? nil : Result { try DevTools.matches(second, in: input, ignoreCase: flag) }
        Block("Regex", trailing: { Toggle("Ignore case", isOn: $flag).toggleStyle(.checkbox) }) {
            Field("Pattern", text: $second).font(.body.monospaced()); CodeBox("Text to search", text: $input, height: 140)
            switch found {
            case .success(let m): Text(m.isEmpty ? "No matches" : "\(m.count) matches").font(.callout)
                ForEach(Array(m.prefix(40).enumerated()), id: \.offset) { _, x in Row(x.text, detail: x.groups.isEmpty ? nil : x.groups.enumerated().map { "\($0.offset + 1): \($0.element ?? "none")" }.joined(separator: "  ")) { Text("at \(x.location)").foregroundStyle(theme.inkSoft) } }
            case .failure(let e): problem(e.localizedDescription)
            case nil: EmptyView()
            }
        }
    }
    @ViewBuilder private var color: some View {
        let c = input.isEmpty ? module.pickedColor : try? DevTools.color(input)
        Block("Color", trailing: { CommandButton("developer.pickColor", title: "Pick from screen") { _ in input = "" } }) {
            Field("Color", text: $input, prompt: "#C6AD82 or rgb(198, 173, 130)")
            if let c { RoundedRectangle(cornerRadius: 6).fill(Color(hex: c.value)).frame(height: 44).accessibilityLabel("Swatch \(c.hex)"); ForEach(c.formats, id: \.0) { copyRow($0.0, $0.1) }
                Row("Contrast", detail: "WCAG ratio. 4.5 is the minimum for text.") { Text(String(format: "%.1f on white, %.1f on black", Palette.contrast(c.value, 0xFFFFFF), Palette.contrast(c.value, 0))) }
            } else if !input.isEmpty { problem("Enter a color like #C6AD82.") }
        }
    }
}

struct MarkdownView: View {
    @Environment(\.theme) private var theme
    let text: String
    private func inline(_ s: String) -> Text { Text((try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)) }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(DevTools.markdown(text).enumerated()), id: \.offset) { _, b in
                switch b {
                case .heading(let n, let s): inline(s).font(n == 1 ? .title2.weight(.semibold) : n == 2 ? .title3.weight(.semibold) : .headline).padding(.top, 4)
                case .paragraph(let s): inline(s)
                case .item(let d, let mark, let s): HStack(alignment: .firstTextBaseline) { Text(mark).foregroundStyle(theme.inkSoft); inline(s) }.padding(.leading, CGFloat(d) * 16)
                case .code(_, let s): Text(s).font(.system(size: 12, design: .monospaced)).padding(8).frame(maxWidth: .infinity, alignment: .leading).background(theme.lifted, in: .rect(cornerRadius: 4))
                case .quote(let s): inline(s).foregroundStyle(theme.inkSoft).padding(.leading, 10).overlay(alignment: .leading) { Rectangle().fill(theme.line).frame(width: 2) }
                case .rule: Rectangle().fill(theme.line).frame(height: 1)
                case .table(let rows): Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) { ForEach(Array(rows.enumerated()), id: \.offset) { i, r in GridRow { ForEach(Array(r.enumerated()), id: \.offset) { inline($0.element).fontWeight(i == 0 ? .semibold : .regular) } } } }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
    }
}

private struct APIView: View {
    @Environment(\.theme) private var theme
    let module: DeveloperModule
    @State private var r = APIRequest(url: "")
    @State private var reply: APIRequest.Reply? = nil
    @State private var error: String? = nil
    @State private var task: Task<Void, Never>? = nil
    var body: some View {
        Block("API request", note: "Sent only when you press Send", trailing: {
            if !module.requests.isEmpty { Menu("Saved") { ForEach(module.requests) { s in Button(s.name) { r = s } }; Divider(); Button("Clear saved") { module.requests = [] } }.fixedSize() }
            Button("Save") { var s = r; s.id = UUID().uuidString; s.name = "\(r.method) \(r.url)"; module.requests.append(s) }.buttonStyle(.ws).disabled(r.url.isEmpty).help("Authorization and cookie headers are not saved")
        }) {
            HStack { Picker("Method", selection: $r.method) { ForEach(APIRequest.methods, id: \.self) { Text($0).tag($0) } }.labelsHidden().fixedSize(); Field("Address", text: $r.url, prompt: "http://localhost:3000/api")
                Button(task == nil ? "Send" : "Cancel") { task == nil ? send() : task?.cancel() }.buttonStyle(.wsPrimary).disabled(r.url.isEmpty || module.suite.isIsolated) }
            DisclosureGroup("Headers and body") { CodeBox("Headers, one per line", text: $r.headers, height: 70); CodeBox("Body", text: $r.body, height: 110) }
            if let error { Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(theme.danger) }
            if let reply {
                Row("Status \(reply.status)", detail: "\(Format.bytes(Int64(reply.bytes))) in \(Int(reply.seconds * 1000)) ms") { Button("Copy body") { Clipboard.copy(reply.body) }.buttonStyle(.ws) }
                CodeBox("Response", output: reply.body, height: 260)
                DisclosureGroup("Response headers") { ForEach(Array(reply.headers.enumerated()), id: \.offset) { Row($0.element.0, value: $0.element.1) } }
            }
        }
    }
    private func send() { task = Task { defer { task = nil }; do { reply = try await r.send(); error = nil } catch { reply = nil; self.error = error.localizedDescription } } }
}

private struct AgentsView: View {
    @Environment(\.theme) private var theme
    let module: DeveloperModule
    @State private var sessions: [AgentSession]? = nil
    @State private var running: [AgentSessions.Running] = []
    @State private var usage: [String: AgentSessions.Usage]? = nil
    @State private var usageError: String? = nil
    @State private var editing: Prompt? = nil
    @State private var filling: Prompt? = nil
    private var names: [String: Project] { Dictionary(module.projects.map { (AgentSessions.folder(for: $0.path), $0) }, uniquingKeysWith: { a, _ in a }) }
    var body: some View {
        Block("Sessions", note: "Names, sizes and dates only", trailing: { Button(sessions == nil ? "Show" : "Refresh") { load() }.buttonStyle(.ws) }) {
            Row("Claude Code", detail: DeveloperModule.agentPath("claude") == nil ? "Not installed" : "Installed. Start it from a project."); Row("Codex", detail: DeveloperModule.agentPath("codex") == nil ? "Not installed on this Mac" : "Installed. Start it from a project.") { if DeveloperModule.agentPath("codex") != nil { CommandButton("developer.codex.launch", title: "Start…") } }
            if let sessions {
                Row("Running now") { Text(running.isEmpty ? "None" : running.map { "\($0.name) (\($0.elapsed))" }.joined(separator: ", ")) }
                if sessions.isEmpty { EmptyNote("No sessions", "Claude Code has not saved any sessions for this user.") }
                ForEach(sessions.prefix(20)) { s in
                    let p = names[s.folder]
                    Row(p?.name ?? s.folder, detail: Format.bytes(s.bytes) + " · " + Format.age(s.modified)) { HStack { if s.isActive() { Tag("Active", symbol: "bolt", strong: true) }; if let p { CommandButton("developer.claude.launch", title: "Resume", inputs: ["project": p.id, "session": s.id]) } } }
                }
                Row("Token use", detail: usageError ?? "Reads only the counters inside these sessions, on this Mac.") { Button("Count tokens") { count(sessions) }.buttonStyle(.ws).disabled(sessions.isEmpty) }
                ForEach((usage ?? [:]).sorted { $0.value.total > $1.value.total }, id: \.key) { m, u in Row(m, detail: "\(u.input.formatted()) in, \(u.output.formatted()) out, \(u.cacheRead.formatted()) from cache, \(u.replies) replies") { Text(u.cost.map { String(format: "$%.2f", $0) } ?? "Cost not recorded").foregroundStyle(theme.inkSoft) } }
            }
        }
        Block("Prompt library", trailing: { Button("New prompt") { editing = Prompt(title: "", body: "") }.buttonStyle(.ws) }) {
            if module.prompts.isEmpty { EmptyNote("No prompts saved", "Keep the ones you reuse. {{blanks}} are filled in when you copy.") }
            ForEach(module.prompts) { p in Row(p.title, detail: p.body) { HStack { Button("Copy") { p.blanks.isEmpty ? Clipboard.copy(p.body) : (filling = p) }.buttonStyle(.ws); Button("Edit") { editing = p }.buttonStyle(.ws) } } }
        }
        .sheet(item: $editing) { p in PromptEditor(module: module, prompt: p) { editing = nil } }
        .sheet(item: $filling) { p in InputSheet(title: p.title, fields: p.blanks.map { CommandInput($0, $0) }) { v in if let v { Clipboard.copy(p.filled(v)) }; filling = nil } }
    }
    private func load() { Task { let root = module.sessionRoot; sessions = await Task.detached { AgentSessions.list(root: root) }.value; if !module.suite.isIsolated { running = (try? await AgentSessions.processes()) ?? [] } } }
    private func count(_ s: [AgentSession]) { Task {
        let r = await Task.detached(priority: .utility) { () -> ([String: AgentSessions.Usage], Int) in
            var all: [String: AgentSessions.Usage] = [:], skipped = 0
            for f in s.prefix(20) { guard let one = try? AgentSessions.usage(f.file) else { skipped += 1; continue }
                for (m, u) in one { var t = all[m] ?? .init(); t.input += u.input; t.output += u.output; t.cacheRead += u.cacheRead; t.cacheWrite += u.cacheWrite; t.replies += u.replies; if let c = u.cost { t.cost = (t.cost ?? 0) + c }; all[m] = t } }
            return (all, skipped)
        }.value
        usage = r.0; usageError = r.1 > 0 ? "\(r.1) sessions could not be counted." : r.0.isEmpty ? "These sessions hold no counters." : "The 20 most recent sessions."
    } }
}
private struct PromptEditor: View {
    @Environment(\.theme) private var theme
    let module: DeveloperModule; @State var prompt: Prompt; let done: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Field("Title", text: $prompt.title); CodeBox("Prompt", text: $prompt.body, height: 220)
            HStack { if module.prompts.contains(where: { $0.id == prompt.id }) { Button("Delete") { module.prompts.removeAll { $0.id == prompt.id }; done() }.buttonStyle(.wsDanger) }; Spacer(); Button("Cancel", action: done).buttonStyle(.ws).keyboardShortcut(.cancelAction)
                Button("Save") { if let i = module.prompts.firstIndex(where: { $0.id == prompt.id }) { module.prompts[i] = prompt } else { module.prompts.append(prompt) }; done() }.buttonStyle(.wsPrimary).disabled(prompt.title.isEmpty) }
        }.padding(22).frame(width: 520).background(theme.raised).foregroundStyle(theme.ink)
    }
}

private struct EnvironmentsView: View {
    let module: DeveloperModule
    @State private var editing: EnvironmentProfile?
    var body: some View {
        Block("Environment profiles", note: "Secrets stay in the Keychain", trailing: { Button("New profile") { editing = .init(name: "") }.buttonStyle(.ws) }) {
            if module.environments.all.isEmpty { EmptyNote("No profiles", "Group the variables a project needs. Builds, servers and agents receive them. Secret values are hidden in logs.") }
            ForEach(module.environments.all) { p in Row(p.name, detail: p.entries.map(\.name).joined(separator: ", ")) { Button("Edit") { editing = p }.buttonStyle(.ws) } }
        }.sheet(item: $editing) { p in ProfileEditor(module: module, profile: p) { editing = nil } }
    }
}
private struct ProfileEditor: View {
    @Environment(\.theme) private var theme
    let module: DeveloperModule; @State var profile: EnvironmentProfile; let done: () -> Void
    @State private var paste = ""
    @State private var error: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Field("Profile name", text: $profile.name)
            ScrollView { VStack { ForEach($profile.entries) { $e in HStack {
                Field("Name", text: $e.name).frame(width: 170)
                if e.isSecret { SecureField("Unchanged", text: $e.value).textFieldStyle(.roundedBorder).accessibilityLabel("Secret value") } else { Field("Value", text: $e.value) }
                Toggle("Secret", isOn: $e.isSecret).toggleStyle(.checkbox); IconButton("Remove variable", "trash") { profile.entries.removeAll { $0.id == e.id } }
            } } } }.frame(maxHeight: 240)
            HStack { Button("Add variable") { profile.entries.append(.init(name: "", value: "", isSecret: false)) }.buttonStyle(.ws)
                Button("Import .env…") { let p = NSOpenPanel(); p.showsHiddenFiles = true; if p.runModal() == .OK, let u = p.url, let s = try? String(contentsOf: u, encoding: .utf8) { profile.entries += EnvironmentProfiles.parse(s) } }.buttonStyle(.ws) }
            if let error { Text(error).foregroundStyle(theme.danger).font(.callout) }
            HStack { if module.environments.all.contains(where: { $0.id == profile.id }) { Button("Delete") { try? module.environments.delete(profile.id); done() }.buttonStyle(.wsDanger) }; Spacer(); Button("Cancel", action: done).buttonStyle(.ws).keyboardShortcut(.cancelAction)
                Button("Save") { do { try module.environments.save(profile); done() } catch { self.error = error.localizedDescription } }.buttonStyle(.wsPrimary).disabled(profile.name.isEmpty) }
        }.padding(22).frame(width: 560).background(theme.raised).foregroundStyle(theme.ink)
    }
}
