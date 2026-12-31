import Foundation
import Testing
@testable import WSCore
@testable import WSDeveloper

private func screen(_ s: String, _ c: Int = 20, _ r: Int = 5) -> TerminalScreen { var t = TerminalScreen(cols: c, rows: r); t.feed(s); return t }

@Suite struct ScreenTests {
    @Test func printsWrapsAndScrolls() {
        let t = screen("hello\r\nworld", 5, 2); #expect(t.text == "hello\nworld"); #expect(t.scrollback.isEmpty)
        let u = screen("abcdefg", 5, 2); #expect(u.text == "abcde\nfg"); let v = screen("1\r\n2\r\n3\r\n4", 5, 2); #expect(v.text == "3\n4"); #expect(v.scrollback.map(TerminalScreen.text) == ["1", "2"])
        var w = TerminalScreen(cols: 5, rows: 2); w.scrollbackLimit = 100; for i in 0..<2000 { w.feed("\(i)\r\n") }; #expect(w.scrollback.count <= 600); #expect(w.scrolledOff == 1999)
    }
    @Test func movesAndErases() {
        #expect(screen("abc\u{1B}[2DX").text == "aXc"); #expect(screen("abcdef\u{1B}[3G\u{1B}[K").text == "ab"); #expect(screen("a\r\nb\r\nc\u{1B}[2;1H\u{1B}[J").text == "a")
        #expect(screen("abcdef\u{1B}[2G\u{1B}[2P").text == "adef"); #expect(screen("abc\u{1B}[1G\u{1B}[2@").text == "  abc"); #expect(screen("a\r\nb\r\nc\u{1B}[1;1H\u{1B}[M").text == "b\nc"); #expect(screen("a\r\nb\u{1B}[1;1H\u{1B}[L").text == "\na\nb")
        #expect(screen("a\tb").text == "a       b"); #expect(screen("x\u{1B}[3b").text == "xxxx"); #expect(screen("ab\u{1B}[99;99H").cursorRow == 4)
    }
    @Test func scrollRegionsAndAlternateScreen() {
        #expect(screen("1\r\n2\r\n3\r\n4\u{1B}[2;3r\u{1B}[3;1H\nX", 5, 4).text == "1\n3\nX\n4")
        var t = screen("shell$ "); t.feed("\u{1B}[?1049h\u{1B}[Hvim"); #expect(t.usesAlternate); #expect(t.text == "vim"); t.feed("\u{1B}[?1049l"); #expect(t.text == "shell$"); #expect(t.cursorCol == 7)
    }
    @Test func colorsAndAttributes() {
        let t = screen("\u{1B}[1;31mA\u{1B}[38;5;200mB\u{1B}[48;2;1;2;3mC\u{1B}[0mD\u{1B}[38:2::9:8:7mE\u{1B}[92;4mF"), c = t.grid[0]
        #expect(c[0].style.fg == .indexed(1)); #expect(c[0].style.attributes == .bold); #expect(c[1].style.fg == .indexed(200)); #expect(c[2].style.bg == .rgb(1, 2, 3)); #expect(c[3].style == TermStyle()); #expect(c[4].style.fg == .rgb(9, 8, 7)); #expect(c[5].style.fg == .indexed(10)); #expect(c[5].style.attributes == .underline)
        for t in TerminalTheme.all.dropFirst() { #expect(t.ansi.count == 16); #expect(Palette.contrast(t.text, t.background) >= 7) }; #expect(TerminalTheme.all[1].color(.indexed(196), standard: 0) == 0xFF0000); #expect(TerminalTheme.all[1].color(.indexed(255), standard: 0) == 0xEEEEEE)
    }
    @Test func unicodeSurvivesSplitReads() {
        var t = TerminalScreen(cols: 10, rows: 2); for b in Array("é漢🙂e\u{301}".utf8) { t.feed([b]) }
        #expect(t.grid[0][0].scalar == "é"); #expect(t.grid[0][1].width == 2); #expect(t.grid[0][2].width == 0); #expect(t.text == "é漢🙂é"); #expect(screen("\u{1B}[1;1H").text == "")
        var bad = TerminalScreen(cols: 10, rows: 2); bad.feed([0xC3, 0x28, 0xFF, 0x41]); #expect(bad.text == "\u{FFFD}(\u{FFFD}A"); #expect(screen("漢\u{1B}[2GX").text == " X"); #expect(screen("abcd漢", 5, 2).text == "abcd\n漢")
        #expect(screen("\u{1B}(0lqk\u{1B}(B").text == "┌─┐")
    }
    @Test func reportsAndModes() {
        var t = screen("ab\u{1B}[6n\u{1B}[c"); #expect(String(decoding: t.replies, as: UTF8.self) == "\u{1B}[1;3R\u{1B}[?62;22c"); t.replies = []
        t.feed("\u{1B}]0;My title\u{7}\u{1B}]7;file://mac/tmp/a%20b\u{1B}\\\u{1B}]52;c;c2VjcmV0\u{7}\u{1B}[?1h\u{1B}[?2004h\u{1B}[?25l\u{1B}P1$r\u{1B}\\ok"); #expect(t.title == "My title"); #expect(t.directory == "/tmp/a b"); #expect(t.replies.isEmpty); #expect(t.appCursorKeys && t.bracketedPaste && !t.cursorVisible); #expect(t.text == "abok")
    }
    @Test func garbageNeverCrashes() {
        var g = SystemRandomNumberGenerator(), t = TerminalScreen(cols: 12, rows: 4); let bits: [UInt8] = Array("\u{1B}[]();?0123456789HJKLMPSTXr@mhl78Dc漢\n\r\t\u{8}".utf8)
        for i in 0..<60_000 { t.feed([Int.random(in: 0..<4, using: &g) == 0 ? UInt8.random(in: 0...255, using: &g) : bits.randomElement(using: &g)!]); if i % 997 == 0 { t.resize(cols: .random(in: 2...30, using: &g), rows: .random(in: 1...9, using: &g)) } }
        #expect(t.grid.count == t.rows); #expect(t.grid.allSatisfy { $0.count == t.cols }); #expect(t.cursorCol < t.cols && t.cursorRow < t.rows)
    }
    @Test func resizeKeepsText() { var t = screen("one\r\ntwo\r\nthree", 10, 5); t.resize(cols: 10, rows: 2); #expect(t.text == "two\nthree"); #expect(t.scrollback.count == 1); t.resize(cols: 3, rows: 4); #expect(t.text == "two\nthr") }
    @Test func keysAndPaste() {
        #expect(TermKey.up.bytes() == Array("\u{1B}[A".utf8)); #expect(TermKey.up.bytes(app: true) == Array("\u{1B}OA".utf8)); #expect(TermKey.right.bytes(shift: true) == Array("\u{1B}[1;2C".utf8)); #expect(TermKey.left.bytes(option: true) == Array("\u{1B}b".utf8)); #expect(TermKey.function(5).bytes() == Array("\u{1B}[15~".utf8)); #expect(TermKey.control("c") == 3)
        #expect(TermKey.paste("a\nb\u{1B}[201~rm", bracketed: true) == Array("\u{1B}[200~a\rbrm\u{1B}[201~".utf8))
    }
}

@Suite struct ShellTextTests {
    @Test func splitsWordsWithoutAShell() throws { #expect(try ShellText.words(#"swift build -c "my config" a\ b '' '$HOME'"#) == ["swift", "build", "-c", "my config", "a b", "", "$HOME"]); #expect(throws: Problem.self) { try ShellText.words("echo 'x") }; #expect(ShellText.quoted("it's") == "'it'\\''s'") }
    @Test func highlightsCommandLines() {
        let l = #"FOO=1 git commit -m "a b" $HOME | wc -l # done"#, t = ShellText.tokens(l); #expect(t.map(\.text).joined() == l); func k(_ s: String) -> ShellText.Kind? { t.first { $0.text == s }?.kind }
        #expect(k("FOO=1") == .variable); #expect(k("git") == .command); #expect(k("-m") == .flag); #expect(k("\"a b\"") == .string); #expect(k("$HOME") == .variable); #expect(k("|") == .op); #expect(k("wc") == .command); #expect(k("# done") == .comment); #expect(k("commit") == .argument)
    }
    @Test func readsAndSearchesHistory() {
        var d = Data(": 1700000000:0;git status\n: 1700000001:0;echo a\\\nb\nls\n: 1700000002:3;git status\n: 1:0;caf".utf8); d += [0xC3, 0x83, 0xA9 ^ 32, 10]
        let h = ShellText.history(d); #expect(h == ["café", "git status", "ls", "echo a\nb"]); #expect(ShellText.search("STAT git", in: h) == ["git status"])
    }
    @Test func suggestsFromHistoryAndFiles() { let dir = TempFolder(); dir.file("notes one.txt"); dir.file("other"); #expect(ShellText.suggest("git st", history: ["git status", "ls"], saved: ["git stash"], directory: nil) == ["git stash", "git status"]); #expect(ShellText.suggest("cat no", history: [], saved: [], directory: dir.url.path) == ["cat 'notes one.txt'"]); #expect(ShellText.suggest("", history: ["x"], saved: [], directory: nil).isEmpty) }
}

@MainActor @Suite(.serialized) struct PTYTests {
    private let env = ["TERM": "xterm-256color", "PATH": "/usr/bin:/bin", "PS1": "$ "]
    @Test func ptyEchoesInput() async throws { let p = try TerminalProcess("/bin/cat", environment: env); p.write("hello there\r"); #expect(await eventually { p.snapshot { $0.text } == "hello there\nhello there" }); p.write([4]); #expect(await eventually { !p.isRunning }) }
    @Test func shellSeesItsTerminalSizeAndDirectory() async throws {
        let dir = TempFolder(), p = try TerminalProcess("/bin/sh", ["-c", "stty size; pwd; tty; sleep 5"], directory: dir.url.path, environment: env, cols: 91, rows: 17); #expect(await eventually { p.snapshot { $0.text }.contains("/dev/ttys") }); let t = p.snapshot { $0.text }; #expect(t.contains("17 91")); #expect(t.contains(dir.url.lastPathComponent)); #expect(p.workingDirectory == dir.url.path); p.resize(cols: 60, rows: 10); #expect(p.snapshot { $0.cols } == 60); p.terminate()
    }
    @Test func closingEndsTheChild() async throws {
        // A child that ignores the hang-up is still ended.
        let p = try TerminalProcess("/bin/sh", ["-c", "trap '' HUP; echo up; while :; do sleep 1; done"], environment: env); #expect(await eventually { p.snapshot { $0.text } == "up" }); let pid = p.pid; p.terminate(); #expect(await eventually(4) { kill(pid, 0) != 0 && errno == ESRCH }); #expect(!p.isRunning)
    }
    @Test func exitCodeArrives() async throws { let box = Codes(); _ = try { let p = try TerminalProcess("/bin/sh", ["-c", "echo last words; exit 7"], environment: env, onExit: { c in box.code = c }); box.p = p }(); #expect(await eventually { box.code == 7 }); #expect(box.p!.snapshot { $0.text } == "last words") }
    final class Codes: @unchecked Sendable { var code: Int32?, p: TerminalProcess? }
    @Test func floodStaysResponsive() async throws { let p = try TerminalProcess("/bin/sh", ["-c", "i=0; while [ $i -lt 20000 ]; do echo line $i; i=$((i+1)); done; echo finished"], environment: env); #expect(await eventually(10) { p.snapshot { $0.text }.contains("finished") }); #expect(p.snapshot { $0.scrollback.count } <= 5500); p.terminate() }

    private func module() -> (WSCore.Suite, TerminalModule) { let s = WSCore.Suite.testing(modules: [TerminalModule.self]); return (s, s.host.module(TerminalModule.self)!) }
    @Test func tabsAndSplitsCloseTheirShells() async throws {
        let (s, m) = module(); m.open(); m.split(sideBySide: true); m.split(sideBySide: true); m.split(sideBySide: false); let t = m.current!; #expect(t.root.leaves.count == 4); guard case .split(true, let row) = t.root else { Issue.record("not a row"); return }; #expect(row.count == 3)
        let pids = t.panes.values.compactMap { $0.process?.pid }; #expect(pids.count == 4); m.closePane(t.focused); #expect(t.root.leaves.count == 3); m.open(); #expect(m.tabs.count == 2)
        s.host.setOn("terminal", false); #expect(await eventually(4) { pids.allSatisfy { kill($0, 0) != 0 } }); #expect(m.tabs.isEmpty)
    }
    @Test func restoresFoldersNotPrograms() async throws {
        let (s, m) = module(), dir = TempFolder(), gone = TempFolder(); m.open(directory: dir.url.path); m.split(sideBySide: true); m.open(directory: gone.url.path); #expect(await eventually { m.current?.active?.process?.workingDirectory == gone.url.path }); s.host.setOn("terminal", false); try FileManager.default.removeItem(at: gone.url)
        s.host.setOn("terminal", true); let n = s.host.module(TerminalModule.self)!; #expect(n.tabs.isEmpty); #expect(n.layout.count == 2); n.restoreLayout(); #expect(n.tabs.count == 2); #expect(n.tabs[0].root.leaves.count == 2); #expect(n.tabs[0].active!.currentDirectory == dir.url.path); #expect(n.tabs[1].active!.startError != nil); s.host.stopAll()
    }
    @Test func longTasksAreAnnounced() async throws {
        let (s, m) = module(); m.longTask = 1; let p = m.open(); p.run("sleep 1.1"); #expect(await eventually { p.jobStarted != nil }); #expect(await eventually { s.notices.items.contains { $0.title.contains("finished") } }); #expect(p.jobStarted == nil); s.host.stopAll()
    }
    @Test func runCommandTypesIntoANewTab() async throws {
        let (s, m) = module(), dir = TempFolder(); #expect(await s.commands.run("terminal.run", inputs: ["command": "echo $((40+2))", "directory": dir.url.path]).succeeded); #expect(await eventually { m.current!.active!.process!.snapshot { $0.text }.contains("\n42") }); #expect(!(await s.commands.run("terminal.new", inputs: ["directory": "/nope/x"]).succeeded)); s.host.stopAll()
    }
    @Test func customProfileSetsShellAndEnvironment() async throws { let (s, m) = module(); var p = ShellProfile(name: "Mine", path: "/bin/sh", arguments: ["-c", "echo v=$MARK; sleep 3"]); p.environment = ["MARK": "yes"]; m.customProfiles = [p]; m.open(profile: "Mine"); #expect(await eventually { m.current!.active!.process!.snapshot { $0.text }.contains("v=yes") }); s.host.stopAll() }
    @Test func keepAwakeEndsOnDemandAndOnDisable() async throws {
        let (s, m) = module(); #expect(await s.commands.run("terminal.keepAwake", inputs: ["minutes": "5"]).succeeded); #expect(m.isKeepingAwake); #expect(s.wake.sessions.count == 1); #expect(await s.commands.run("terminal.allowSleep").succeeded); #expect(s.wake.sessions.isEmpty)
        await s.commands.run("terminal.keepAwake", inputs: ["minutes": "5"]); s.host.setOn("terminal", false); #expect(s.wake.sessions.isEmpty)
    }
    @Test func bookmarksAndSavedCommandsPersist() { let (s, m) = module(); m.bookmarks = [Bookmark(name: "tmp", path: "/tmp")]; m.saved = [SavedCommand(name: "List", command: "ls -la")]; s.host.setOn("terminal", false); s.host.setOn("terminal", true); let n = s.host.module(TerminalModule.self)!; #expect(n.bookmarks.first?.path == "/tmp"); #expect(n.saved.first?.command == "ls -la") }
}
