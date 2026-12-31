import Foundation
import Testing
@testable import WSCore
@testable import WSDeveloper

@Suite struct DevToolsTests {
    @Test func jsonKeepsOrderAndNumbers() throws {
        #expect(try DevTools.json(#"{"b":1.10,"a":[1,{"x":"a,{b}\""}],"e":[]}"#).contains("\"b\": 1.10"))
        #expect(try DevTools.json("{ \"b\" : 12345678901234567890 , \"a\" : [ 1 , 2 ] }", indent: nil) == #"{"b":12345678901234567890,"a":[1,2]}"#)
        #expect(throws: Problem.self) { try DevTools.json("{\"a\":}") }
        #expect(throws: Problem.self) { try DevTools.json("") }
    }
    @Test func base64HandlesUrlSafeAndPadding() throws {
        #expect(DevTools.encode64("héé?>") == Data("héé?>".utf8).base64EncodedString())
        #expect(try DevTools.decode64(DevTools.encode64("a?>ÿ", urlSafe: true)) == "a?>ÿ")
        #expect(throws: Problem.self) { try DevTools.decode64("%%%") }
    }
    @Test func regexFindsGroupsAndStopsRunaways() throws {
        let m = try DevTools.matches(#"(\w+)@(\w+)"#, in: "a@b, cd@ef")
        #expect(m.map(\.text) == ["a@b", "cd@ef"]); #expect(m[1].groups == ["cd", "ef"]); #expect(throws: Problem.self) { try DevTools.matches("(", in: "x") }
        let start = Date.now; _ = try? DevTools.matches("(a+)+$", in: String(repeating: "a", count: 40) + "b"); #expect(Date.now.timeIntervalSince(start) < 3)
    }
    @Test func uuidVersionsAreValid() {
        let u = DevTools.uuids(50, version7: true)
        #expect(Set(u).count == 50); #expect(u.allSatisfy { Array($0)[14] == "7" && "89ab".contains(Array($0)[19]) && UUID(uuidString: $0) != nil }); #expect(DevTools.uuids(1)[0].count == 36)
    }
    @Test func timestampsParseEveryUnit() throws {
        let d = Date(timeIntervalSince1970: 1_767_000_000)
        for s in ["1767000000", "1767000000000", "1767000000000000", "2025-12-29T09:20:00Z"] { #expect(try DevTools.date(s) == d) }
        #expect(DevTools.times(d, zone: .gmt)[2].1 == "2025-12-29T09:20:00Z"); #expect(throws: Problem.self) { try DevTools.date("soon") }
    }
    @Test func colorsConvert() throws {
        let c = try DevTools.color("#C6AD82")
        #expect(c.hex == "#C6AD82"); #expect(try DevTools.color("rgb(198, 173, 130)") == c); #expect(try DevTools.color("fff").hex == "#FFFFFF"); #expect(try DevTools.color("#0000FF").hsl.h == 240)
        #expect(throws: Problem.self) { try DevTools.color("teal-ish") }
    }
    @Test func markdownBlocks() {
        let b = DevTools.markdown("# Title\n\nOne\ntwo\n\n- a\n  - b\n1. c\n\n> q\n\n```swift\nlet x = 1\n\n```\n---\n| a | b |\n|---|---|\n| 1 | 2 |")
        #expect(b == [.heading(1, "Title"), .paragraph("One two"), .item(0, "•", "a"), .item(1, "•", "b"), .item(0, "1.", "c"), .quote("q"), .code("swift", "let x = 1\n"), .rule, .table([["a", "b"], ["1", "2"]])])
    }
    @Test func requestTesterSendsExactlyWhatWasWritten() async throws {
        let s = try await StubServer { _ in .status(201, #"{"ok":true}"#) }
        var r = APIRequest(); r.method = "POST"; r.url = s.url.absoluteString + "/items?q=1"; r.headers = "X-Test: yes\nAuthorization: Bearer abc"; r.body = "{\"a\":1}"
        #expect(s.requests.isEmpty)
        let a = try await r.send(); #expect(a.status == 201); #expect(a.body.contains("\"ok\": true"))
        let q = s.requests[0]; #expect(q.method == "POST" && q.path == "/items?q=1" && q.body == "{\"a\":1}"); #expect(q.headers.contains("X-Test: yes"))
        #expect(!r.withoutSecrets.headers.contains("abc"))
        r.url = "file:///etc/hosts"; #expect(throws: Problem.self) { try r.build() }
    }
}

/// Every repository here is a new one in a temporary folder.
@Suite struct GitTests {
    private func repo() async throws -> (TempFolder, GitRepo) {
        let t = TempFolder(), u = t.url.appending(path: "proj"); try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); let g = GitRepo(u)
        try await g.git(["init", "-q", "-b", "main"])
        for (k, v) in ["user.name": "T", "user.email": "t@localhost", "commit.gpgsign": "false"] { try await g.git(["config", k, v]) }
        t.file("proj/a.txt", "one\n"); t.file("proj/.gitignore", "ignored\n"); try await g.git(["add", "-A"]); try await g.git(["commit", "-qm", "First"]); return (t, g)
    }
    @Test func readsStatusBranchesAndLog() async throws {
        let (t, g) = try await repo(); #expect(try await g.status().isClean)
        t.file("proj/a.txt", "two\n"); t.file("proj/new file.txt"); t.file("proj/s.txt"); try await g.git(["add", "s.txt"])
        let s = try await g.status(); #expect(s.branch == "main")
        #expect(Dictionary(uniqueKeysWithValues: s.files.map { ($0.path, $0.state) }) == ["a.txt": "Changed", "new file.txt": "New", "s.txt": "Added"])
        try await g.git(["branch", "topic"]); let b = try await g.branches()
        #expect(Set(b.map(\.name)) == ["main", "topic"]); #expect(b.first { $0.isCurrent }?.name == "main"); #expect(try await g.log().map(\.subject) == ["First"])
    }
    @Test func checkpointLeavesHeadIndexAndFilesAlone() async throws {
        let (t, g) = try await repo()
        t.file("proj/a.txt", "staged\n"); try await g.git(["add", "a.txt"]); t.file("proj/a.txt", "working\n"); t.file("proj/untracked.txt", "u"); t.file("proj/ignored", "private")
        func state() async throws -> [String] { [try Data(contentsOf: g.url.appending(path: ".git/index")).base64EncodedString(), try await g.git(["rev-parse", "HEAD"]), try await g.git(["--no-optional-locks", "status", "--porcelain"]), try await g.git(["branch", "-a"])] }
        let before = try await state(), c = try await g.checkpoint("Before the change"); #expect(try await state() == before); #expect(try await g.log().count == 1)
        #expect(try await g.git(["show", c.commit + ":a.txt"]) == "working\n"); #expect(try await g.git(["show", c.commit + ":untracked.txt"]) == "u")
        #expect(try await g.git(["ls-tree", "--name-only", c.commit]).split(separator: "\n").contains("ignored") == false)
        #expect(try await g.listCheckpoints().map(\.note) == ["Before the change"]); t.file("proj/a.txt", "later\n"); #expect(try await g.changes(since: c.id).contains("a.txt"))
        let b = try await g.branch(from: c.id); #expect(try await g.branches().contains { $0.name == b }); #expect(try String(contentsOf: g.url.appending(path: "a.txt"), encoding: .utf8) == "later\n")
        try await g.deleteCheckpoint(c.id); #expect(try await g.listCheckpoints().isEmpty); await #expect(throws: Problem.self) { try await g.deleteCheckpoint("../heads/main") }
    }
    @Test func checkpointWorksBeforeTheFirstCommit() async throws {
        let t = TempFolder(), g = GitRepo(t.url); try await g.git(["init", "-q"]); t.file("x", "1"); let c = try await g.checkpoint(""); #expect(try await g.git(["show", c.commit + ":x"]) == "1")
    }
    @Test func worktreesIsolateAndRefuseToLoseWork() async throws {
        let (t, g) = try await repo(), w = try await g.addWorktree("fix-1")
        #expect(try await g.worktrees().map(\.branch) == ["main", "agent/fix-1"]); #expect(FileManager.default.fileExists(atPath: w.appending(path: "a.txt").path)); await #expect(throws: Problem.self) { try await g.addWorktree("../x") }
        let work = t.file("proj-workspaces/fix-1/work.txt", "x"); await #expect(throws: Problem.self) { try await g.removeWorktree(w.path) { try FileManager.default.removeItem(at: $0) } }
        #expect(FileManager.default.fileExists(atPath: work.path)); try await g.git(["-C", w.path, "add", "-A"]); try await g.git(["-C", w.path, "commit", "-qm", "Work"])
        // Ignored files are named first, and the folder is moved whole instead of deleted.
        t.file("proj-workspaces/fix-1/ignored", "KEY=1"); #expect(try await g.ignoredFiles(w.path) == ["ignored"]); let bin = t.url.appending(path: "bin")
        await #expect(throws: Problem.self) { try await g.removeWorktree(g.url.path) { _ in Issue.record("removed the project itself") } }
        try await g.removeWorktree(w.path) { try FileManager.default.moveItem(at: $0, to: bin) }; #expect(try String(contentsOf: bin.appending(path: "ignored"), encoding: .utf8) == "KEY=1"); #expect(try await g.worktrees().count == 1); #expect(try await g.branches().contains { $0.name == "agent/fix-1" })
    }
    @Test func releaseTagsAndNotes() async throws {
        let (t, g) = try await repo(); try await g.tag("v0.9.0", message: "Nine"); t.file("proj/b.txt"); try await g.git(["add", "-A"]); try await g.git(["commit", "-qm", "Add b"])
        #expect(try await g.notes(since: "v0.9.0") == "- Add b"); try await g.tag("v0.10.0", message: ""); #expect(try await g.tags().map(\.name) == ["v0.10.0", "v0.9.0"])
        #expect(GitRepo.next(after: "v0.10.0", .minor) == "v0.11.0"); #expect(GitRepo.next(after: "1.2.3", .major) == "2.0.0"); #expect(GitRepo.next(after: nil, .patch) == "v0.1.0")
        await #expect(throws: Problem.self) { try await g.tag("--force", message: "") }; await #expect(throws: Problem.self) { try await g.tag("a..b", message: "") }
    }
    @Test func githubLinksAndPublicData() async throws {
        for r in ["https://github.com/a-b/c.d.git", "git@github.com:a-b/c.d.git", "ssh://git@github.com/a-b/c.d", "https://token@github.com/a-b/c.d/"] { #expect(GitRepo.github(remote: r) == .init(owner: "a-b", repo: "c.d")) }
        #expect(GitRepo.github(remote: "https://github.com.evil.test/a/b") == nil)
        let s = try await StubServer { r in r.path.hasSuffix("latest") ? .status(404, "{}") : .json(#"{"stargazers_count":7,"open_issues_count":2,"default_branch":"main","description":null}"#) }
        let c = GitHubClient(base: s.url), g = GitRepo.GitHub(owner: "a", repo: "b")
        #expect(try await c.repo(g).stargazers_count == 7); #expect(s.requests[0].path == "/repos/a/b"); #expect(!s.requests[0].headers.lowercased().contains("authorization"))
        await #expect(throws: Problem.self) { try await c.latestRelease(g) }
    }
}
