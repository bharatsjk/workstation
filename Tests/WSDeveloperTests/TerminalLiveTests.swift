import AppKit
import SwiftUI
import Testing
@testable import WSCore
@testable import WSDeveloper

/// The real page in a window that is never shown, driven with key events the way a person types.
@MainActor @Suite(.serialized) struct TerminalLiveTests {
    private func grid(_ v: NSView) -> TerminalGridView? { v as? TerminalGridView ?? v.subviews.lazy.compactMap { self.grid($0) }.first }
    private func key(_ w: NSWindow, _ s: String, _ code: UInt16 = 0) {
        w.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber, context: nil, characters: s, charactersIgnoringModifiers: s, isARepeat: false, keyCode: code)!)
    }
    private func show(_ m: TerminalModule, _ s: WSCore.Suite) -> (NSView, NSWindow) {
        let h = NSHostingView(rootView: m.makeView().environment(s).environment(\.theme, s.themes.resolve(systemIsDark: true)).frame(width: 1000, height: 700)); h.frame = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let w = NSWindow(contentRect: h.frame, styleMask: [.titled], backing: .buffered, defer: true); w.isReleasedWhenClosed = false; w.contentView = h; h.layoutSubtreeIfNeeded(); return (h, w)
    }
    @Test func openingThePageStartsAShell() async throws {
        let s = WSCore.Suite.testing(modules: [TerminalModule.self]); defer { s.host.stopAll() }
        let m = try #require(s.host.module(TerminalModule.self)); #expect(m.tabs.isEmpty, "Nothing may start before the page is opened")
        let (h, w) = show(m, s); defer { w.contentView = nil }
        #expect(await eventually { m.current?.active?.process?.isRunning == true && self.grid(h) != nil })
        // Closing the last tab is respected while the page stays open.
        if let t = m.current { m.closeTab(t.id) }; try await Task.sleep(for: .milliseconds(200)); #expect(m.tabs.isEmpty)
    }
    @Test func startAgainKeepsThePaneSize() async throws {
        let s = WSCore.Suite.testing(modules: [TerminalModule.self]); defer { s.host.stopAll() }
        let m = try #require(s.host.module(TerminalModule.self)), p = m.open(), (h, w) = show(m, s); defer { w.contentView = nil }
        #expect(await eventually { self.grid(h)?.process != nil }); let size = p.process!.snapshot { [$0.cols, $0.rows] }; #expect(size != [80, 24])
        let old = p.process; p.run("exit"); #expect(await eventually { p.exitCode != nil })
        p.start(environment: m.environment(p.profile)); #expect(await eventually { self.grid(h)?.process !== old })
        #expect(p.process!.snapshot { [$0.cols, $0.rows] } == size)
    }
    @Test func typingInThePageRunsCommands() async throws {
        let s = WSCore.Suite.testing(modules: [TerminalModule.self]); defer { s.host.stopAll() }
        let m = try #require(s.host.module(TerminalModule.self)), home = TempFolder()
        // A login zsh with an empty home, so nobody's own setup is read.
        var z = ShellProfile(name: "Z", path: "/bin/zsh", arguments: ["-l"]); z.environment = ["HOME": home.url.path, "ZDOTDIR": home.url.path]; home.file(".zshrc", "PROMPT='ready> '\n"); m.customProfiles = [z]
        let p = m.open(directory: home.url.path, profile: "Z"), (h, w) = show(m, s); defer { w.contentView = nil }
        #expect(await eventually { self.grid(h) != nil }, "no grid appears"); let g = try #require(grid(h))
        #expect(await eventually { g.process?.snapshot { $0.text.contains("ready>") } == true }, "prompt: \(p.process?.snapshot { $0.text } ?? "none")")
        #expect(await eventually { w.firstResponder === g }, "the terminal does not take the keyboard: \(String(describing: w.firstResponder))")
        let size = p.process!.snapshot { ($0.cols, $0.rows) }; #expect(size.0 > 90 && size.1 > 20, "\(size)")
        for c in "echo $((6*7))" { key(w, String(c)) }; key(w, "\r", 36)
        #expect(await eventually { p.process!.snapshot { $0.text.contains("\n42") } }, "screen: \(p.process!.snapshot { $0.text })")
    }
}
