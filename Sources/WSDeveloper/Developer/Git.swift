import Foundation
import WSCore

/// Git through the system binary. Every argument is passed separately and hooks are off for our own writes.
struct GitRepo: Sendable, Hashable {
    let url: URL
    init(_ url: URL) { self.url = url }

    @discardableResult
    func git(_ args: [String], environment: [String: String] = [:], timeout: TimeInterval = 20) async throws -> String {
        let env = ["GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C"].merging(environment) { $1 }
        let o = try await Tool.run("/usr/bin/git", ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "color.ui=false"] + args, in: url, environment: env, timeout: timeout)
        guard o.ok else { throw Problem(o.err.split(separator: "\n").first.map(String.init) ?? "Git failed") }
        return o.out
    }
    private func line(_ args: [String]) async throws -> String { try await git(args).trimmingCharacters(in: .whitespacesAndNewlines) }
    static func isRepo(_ u: URL) -> Bool { FileManager.default.fileExists(atPath: u.appending(path: ".git").path) }

    // MARK: Reading
    struct Status: Equatable, Sendable {
        struct File: Equatable, Sendable, Identifiable { var id: String { path }; let path: String, state: String }
        var branch = "", head: String?, upstream: String?, ahead = 0, behind = 0, files: [File] = []
        var isClean: Bool { files.isEmpty }
        var summary: String {
            [isClean ? "No changes" : "\(files.count) changed", ahead > 0 ? "\(ahead) to push" : nil, behind > 0 ? "\(behind) to pull" : nil].compactMap { $0 }.joined(separator: " · ")
        }
    }
    /// Reads `status --porcelain=v2 --branch -z`.
    static func parseStatus(_ out: String) -> Status {
        var s = Status(), items = out.split(separator: "\0").map(String.init)[...]
        while let l = items.popFirst() {
            if l.hasPrefix("# branch.head ") { s.branch = String(l.dropFirst(14)) }
            else if l.hasPrefix("# branch.oid ") { let o = String(l.dropFirst(13)); s.head = o == "(initial)" ? nil : o }
            else if l.hasPrefix("# branch.upstream ") { s.upstream = String(l.dropFirst(18)) }
            else if l.hasPrefix("# branch.ab ") { let n = l.dropFirst(12).split(separator: " ").compactMap { Int($0) }; if n.count == 2 { s.ahead = n[0]; s.behind = -n[1] } }
            else if l.hasPrefix("? ") { s.files.append(.init(path: String(l.dropFirst(2)), state: "New")) }
            else if let kind = l.first, "12u".contains(kind) {
                let f = l.split(separator: " ", maxSplits: kind == "1" ? 8 : kind == "2" ? 9 : 10, omittingEmptySubsequences: false); guard let path = f.last, f.count > 2 else { continue }
                let xy = f[1]; if kind == "2" { _ = items.popFirst() }
                s.files.append(.init(path: String(path), state: kind == "u" ? "Conflict" : kind == "2" ? "Renamed" : xy.contains("D") ? "Deleted" : xy.contains("A") ? "Added" : xy.hasSuffix(".") ? "Staged" : "Changed"))
            }
        }
        return s
    }
    func status() async throws -> Status { Self.parseStatus(try await git(["status", "--porcelain=v2", "--branch", "-z"])) }

    struct Branch: Equatable, Sendable, Identifiable { var id: String { name }; let name: String, isCurrent: Bool, upstream: String?, track: String, date: Date?, subject: String }
    func branches() async throws -> [Branch] {
        try await git(["for-each-ref", "--sort=-committerdate", "--format=%(refname:short)%1f%(HEAD)%1f%(upstream:short)%1f%(upstream:track,nobracket)%1f%(committerdate:unix)%1f%(subject)", "refs/heads"]).split(separator: "\n").compactMap { l in
            let f = l.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init); guard f.count == 6 else { return nil }
            return Branch(name: f[0], isCurrent: f[1] == "*", upstream: f[2].isEmpty ? nil : f[2], track: f[3], date: Double(f[4]).map(Date.init(timeIntervalSince1970:)), subject: f[5])
        }
    }
    struct Commit: Equatable, Sendable, Identifiable { let id: String, author: String, date: Date, subject: String; var short: String { String(id.prefix(8)) } }
    func log(_ n: Int = 50, range: String? = nil) async throws -> [Commit] {
        guard try await status().head != nil else { return [] }
        return Self.commits(try await git(["log", "-n", "\(n)", "--format=%H%x1f%an%x1f%ct%x1f%s"] + (range.map { [$0] } ?? []) + ["--"]))
    }
    private static func commits(_ out: String) -> [Commit] { out.split(separator: "\n").compactMap { l in
        let f = l.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init); guard f.count == 4, let t = Double(f[2]) else { return nil }
        return Commit(id: f[0], author: f[1], date: Date(timeIntervalSince1970: t), subject: f[3])
    } }

    // MARK: Checkpoints
    static let checkpoints = "refs/workstation/checkpoints/"
    struct Checkpoint: Equatable, Sendable, Identifiable { let id: String, commit: String, date: Date, note: String }
    /// Saves every tracked and untracked file that is not ignored. HEAD, the index, branches and files stay as they are.
    func checkpoint(_ note: String) async throws -> Checkpoint {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "ws-index-" + UUID().uuidString), s = try await status()
        defer { try? FileManager.default.removeItem(at: scratch); try? FileManager.default.removeItem(atPath: scratch.path + ".lock") }
        let real = URL(filePath: try await line(["rev-parse", "--path-format=absolute", "--git-path", "index"]))
        if FileManager.default.fileExists(atPath: real.path) { try FileManager.default.copyItem(at: real, to: scratch) }
        let env = ["GIT_INDEX_FILE": scratch.path, "GIT_AUTHOR_NAME": "Workstation", "GIT_AUTHOR_EMAIL": "checkpoint@localhost", "GIT_COMMITTER_NAME": "Workstation", "GIT_COMMITTER_EMAIL": "checkpoint@localhost"]
        let top = try await line(["rev-parse", "--show-toplevel"])
        try await git(["-C", top, "add", "-A", "--", "."], environment: env, timeout: 120)
        let tree = try await git(["write-tree"], environment: env).trimmingCharacters(in: .whitespacesAndNewlines)
        let commit = try await git(["commit-tree", tree] + (s.head.map { ["-p", $0] } ?? []) + ["-m", note.isEmpty ? "Checkpoint" : note], environment: env).trimmingCharacters(in: .whitespacesAndNewlines)
        let id = "\(Int(Date.now.timeIntervalSince1970 * 1000))"
        try await git(["update-ref", Self.checkpoints + id, commit, ""])
        return Checkpoint(id: id, commit: commit, date: .now, note: note)
    }
    func listCheckpoints() async throws -> [Checkpoint] {
        try await git(["for-each-ref", "--sort=-refname", "--format=%(refname:lstrip=3)%1f%(objectname)%1f%(committerdate:unix)%1f%(subject)", Self.checkpoints]).split(separator: "\n").compactMap { l in
            let f = l.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init); guard f.count == 4, let t = Double(f[2]) else { return nil }
            return Checkpoint(id: f[0], commit: f[1], date: Date(timeIntervalSince1970: t), note: f[3])
        }
    }
    private func ref(_ id: String) throws -> String { guard id.wholeMatch(of: #/\d{8,20}/#) != nil else { throw Problem("That checkpoint does not exist") }; return Self.checkpoints + id }
    /// Brings a checkpoint back as a new branch. The working files do not change.
    func branch(from checkpoint: String) async throws -> String { let name = "restore/" + checkpoint; try await git(["branch", "--no-track", name, try ref(checkpoint)]); return name }
    func deleteCheckpoint(_ id: String) async throws { try await git(["update-ref", "-d", try ref(id)]) }
    func changes(since checkpoint: String) async throws -> String { try await git(["diff", "--stat", try ref(checkpoint)]) }

    // MARK: Worktrees
    struct Worktree: Equatable, Sendable, Identifiable { var id: String { path }; let path: String, branch: String?, isMain: Bool }
    static func parseWorktrees(_ out: String) -> [Worktree] {
        out.components(separatedBy: "\n\n").filter { !$0.isEmpty }.enumerated().compactMap { i, block in
            let l = block.split(separator: "\n"); guard let p = l.first(where: { $0.hasPrefix("worktree ") }) else { return nil }
            return Worktree(path: String(p.dropFirst(9)), branch: l.first { $0.hasPrefix("branch ") }.map { String($0.dropFirst(7)).replacing("refs/heads/", with: "") }, isMain: i == 0)
        }
    }
    func worktrees() async throws -> [Worktree] { Self.parseWorktrees(try await git(["worktree", "list", "--porcelain"])) }
    /// A separate folder next to the project, on its own branch, for one agent or task.
    func addWorktree(_ name: String) async throws -> URL {
        guard name.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._-]{0,60}/#) != nil, !name.contains("..") else { throw Problem("Use letters, numbers, dots and dashes") }
        let dest = url.deletingLastPathComponent().appending(path: url.lastPathComponent + "-workspaces/" + name)
        guard !FileManager.default.fileExists(atPath: dest.path) else { throw Problem("A workspace named \(name) already exists") }
        try await git(["worktree", "add", "-b", "agent/" + name, "--", dest.path], timeout: 120); return dest
    }
    /// Ignored files such as .env and build output, which Git would delete without a word.
    func ignoredFiles(_ path: String) async throws -> [String] {
        try await GitRepo(URL(filePath: path)).git(["status", "--porcelain", "--ignored"]).split(separator: "\n").filter { $0.hasPrefix("!! ") }.map { String($0.dropFirst(3)) }
    }
    /// Refuses when there is unsaved work. The folder goes to the Trash, then Git forgets it.
    func removeWorktree(_ path: String, trash: (URL) throws -> Void) async throws {
        guard let w = try await worktrees().first(where: { $0.path == path }), !w.isMain else { throw Problem("That is not a workspace of this project") }
        guard try await GitRepo(URL(filePath: path)).git(["status", "--porcelain"]).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Problem("This workspace has unsaved changes. Commit or move them first.") }
        try trash(URL(filePath: path)); try await git(["worktree", "remove", "--", path])
    }

    // MARK: Releases
    struct TagInfo: Equatable, Sendable, Identifiable { var id: String { name }; let name: String, date: Date?, subject: String }
    func tags() async throws -> [TagInfo] {
        try await git(["for-each-ref", "--sort=-version:refname", "--format=%(refname:short)%1f%(creatordate:unix)%1f%(subject)", "refs/tags"]).split(separator: "\n").compactMap { l in
            let f = l.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init); guard f.count == 3 else { return nil }
            return TagInfo(name: f[0], date: Double(f[1]).map(Date.init(timeIntervalSince1970:)), subject: f[2])
        }
    }
    enum Bump: String, CaseIterable, Sendable { case major = "Major", minor = "Minor", patch = "Patch" }
    static func next(after tag: String?, _ b: Bump) -> String {
        guard let tag, let m = tag.firstMatch(of: #/^(v?)(\d+)\.(\d+)\.(\d+)/#), let x = Int(m.2), let y = Int(m.3), let z = Int(m.4) else { return "v0.1.0" }
        switch b { case .major: return "\(m.1)\(x + 1).0.0"; case .minor: return "\(m.1)\(x).\(y + 1).0"; case .patch: return "\(m.1)\(x).\(y).\(z + 1)" }
    }
    func notes(since tag: String?) async throws -> String { try await log(200, range: tag.map { "refs/tags/\($0)..HEAD" }).map { "- \($0.subject)" }.joined(separator: "\n") }
    /// Local annotated tag. Nothing is pushed.
    func tag(_ name: String, message: String) async throws {
        guard !name.hasPrefix("-") else { throw Problem("That is not a tag name") }
        try await git(["check-ref-format", "refs/tags/" + name]); try await git(["-c", "tag.gpgSign=false", "tag", "-a", name, "-m", message.isEmpty ? name : message])
    }

    // MARK: GitHub links
    struct GitHub: Equatable, Sendable { let owner: String, repo: String
        var web: URL { URL(string: "https://github.com/\(owner)/\(repo)")! }
        func link(_ page: String) -> URL { web.appending(path: page) }
    }
    static func github(remote: String) -> GitHub? {
        guard let m = remote.trimmingCharacters(in: .whitespacesAndNewlines).wholeMatch(of: #/(?:https:\/\/(?:[^@\/]+@)?github\.com\/|git@github\.com:|ssh:\/\/git@github\.com\/)([A-Za-z0-9-]+)\/([A-Za-z0-9._-]+?)(?:\.git)?\/?/#) else { return nil }
        return GitHub(owner: String(m.1), repo: String(m.2))
    }
    func github() async -> GitHub? { (try? await line(["remote", "get-url", "origin"])).flatMap(Self.github(remote:)) }
}

/// Public GitHub data without an account. Used only after the person opts in.
struct GitHubClient: Sendable {
    var base = URL(string: "https://api.github.com")!
    struct Repo: Codable, Equatable, Sendable { let stargazers_count: Int, open_issues_count: Int, default_branch: String, description: String? }
    struct Release: Codable, Equatable, Sendable { let tag_name: String, name: String?, published_at: String? }
    private func get<T: Decodable>(_ path: String) async throws -> T {
        var r = URLRequest(url: base.appending(path: path), timeoutInterval: 10); r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept"); r.setValue("Workstation", forHTTPHeaderField: "User-Agent")
        let (d, resp) = try await URLSession(configuration: .ephemeral).data(for: r)
        switch (resp as? HTTPURLResponse)?.statusCode { case 200: break; case 404: throw Problem("GitHub has no public page for this"); case 403, 429: throw Problem("GitHub's limit for anonymous requests is used up. Try later."); default: throw Problem("GitHub did not answer as expected") }
        do { return try JSONDecoder().decode(T.self, from: d) } catch { throw Problem("GitHub did not answer as expected") }
    }
    func repo(_ g: GitRepo.GitHub) async throws -> Repo { try await get("repos/\(g.owner)/\(g.repo)") }
    func latestRelease(_ g: GitRepo.GitHub) async throws -> Release { try await get("repos/\(g.owner)/\(g.repo)/releases/latest") }
}
