import SwiftUI
import WSCore

struct TerminalPage: View {
    @Environment(\.theme) private var theme
    let module: TerminalModule
    @State private var showHistory = false
    @State private var showSettings = false
    @State private var line = ""
    @State private var barOpen = true
    private var look: TerminalTheme { .resolve(module.themeID, app: theme.palette) }
    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Text("Terminal").font(Typeface.display(26)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: Space.m)
                library
                if module.current != nil {
                    IconButton("Split to the right", "rectangle.split.2x1") { module.split(sideBySide: true) }
                    IconButton("Split below", "rectangle.split.1x2") { module.split(sideBySide: false) }
                }
                IconButton("Search command history", "clock.arrow.circlepath") { module.loadHistory(); showHistory = true }
                    .popover(isPresented: $showHistory) { HistorySearch(module: module) { line = $0; barOpen = true; showHistory = false } }
                IconButton("Terminal settings", "slider.horizontal.3") { showSettings = true }.popover(isPresented: $showSettings) { TerminalSettings(module: module) }
                Button("New tab") { module.open() }.buttonStyle(.wsPrimary)
            }
            if module.tabs.isEmpty { empty }
            else {
                tabBar
                if let t = module.current { PaneTree(module: module, tab: t, node: t.root, look: look).id(t.id).clipShape(.rect(cornerRadius: 6)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.line)) }
                if barOpen { CommandBar(module: module, line: $line) }
            }
        }
        .padding(.horizontal, 28).padding(.vertical, 22).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(theme.base).foregroundStyle(theme.ink)
        .onAppear { module.startIfEmpty() }
    }
    @ViewBuilder private var empty: some View {
        let n = module.layout.count
        EmptyNote("No shell is running", n > 0 ? "Your last \(n == 1 ? "tab" : "\(n) tabs") can reopen in the same folders. Programs that were running are not restarted." : "A shell ends when you close its tab or turn this module off.") {
            HStack { Button("Start a shell") { module.open() }.buttonStyle(.ws); if n > 0 { Button("Reopen last folders") { module.restoreLayout() }.buttonStyle(.ws) } }
        }
        if !module.saved.isEmpty { Block("Saved commands") { ForEach(module.saved) { c in Row(c.name, detail: c.command) { CommandButton("terminal.run", title: "Run", inputs: ["command": c.command, "directory": c.directory]) } } } }
        Spacer()
    }
    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) { HStack(spacing: 2) {
            ForEach(module.tabs) { t in
                let on = t.id == module.current?.id, p = t.active
                HStack(spacing: 6) {
                    Button { module.selected = t.id } label: { HStack(spacing: 6) { if p?.jobStarted != nil { Image(systemName: "hourglass").accessibilityLabel("Busy") }; Text(p?.name ?? "Shell").lineLimit(1).frame(maxWidth: 180) }.contentShape(.rect) }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
                    IconButton("Close tab", "xmark") { module.closeTab(t.id) }.font(.caption)
                }.padding(.leading, 12).padding(.trailing, 4).padding(.vertical, 4).background(on ? theme.lifted : .clear, in: .rect(cornerRadius: 6)).foregroundStyle(on ? theme.ink : theme.inkSoft)
            }
        } }
    }
    private var library: some View {
        Menu("Library") {
            Section("Saved commands") {
                ForEach(module.saved) { c in Button(c.name) { line = c.command; barOpen = true } }
                Button("Save the current line") { module.saved.append(SavedCommand(name: String(line.prefix(40)), command: line)) }.disabled(line.isEmpty)
            }
            Section("Folders") {
                ForEach(module.bookmarks) { b in Button(b.name) { module.open(directory: b.path) } }
                Button("Bookmark this folder") { if let d = module.current?.active?.currentDirectory, !module.bookmarks.contains(where: { $0.path == d }) { module.bookmarks.append(Bookmark(name: (d as NSString).lastPathComponent, path: d)) } }.disabled(module.current == nil)
            }
            if !module.saved.isEmpty || !module.bookmarks.isEmpty { Menu("Remove") {
                ForEach(module.saved) { c in Button(c.name) { module.saved.removeAll { $0.id == c.id } } }
                ForEach(module.bookmarks) { b in Button(b.name) { module.bookmarks.removeAll { $0.id == b.id } } }
            } }
        }.menuStyle(.button).buttonStyle(.ws).fixedSize()
    }
}

private struct PaneTree: View {
    @Environment(\.theme) private var theme
    let module: TerminalModule, tab: TerminalTab, node: PaneNode, look: TerminalTheme
    var body: some View {
        switch node {
        case .leaf(let id): if let p = tab.panes[id] { pane(p) }
        case .split(let side, let kids):
            let views = ForEach(kids, id: \.self) { AnyView(PaneTree(module: module, tab: tab, node: $0, look: look).frame(minWidth: 120, maxWidth: .infinity, minHeight: 60, maxHeight: .infinity)) }
            if side { HSplitView { views } } else { VSplitView { views } }
        }
    }
    private func pane(_ p: TerminalPane) -> some View {
        ZStack(alignment: .bottomLeading) {
            TerminalGrid(pane: p, theme: look, fontSize: module.fontSize, focused: tab.focused == p.id) { tab.focused = p.id }
            if let note = p.startError ?? p.exitCode.map({ $0 == 0 ? "The shell ended" : "The shell ended with status \($0)" }) {
                HStack { Text(note).font(.callout); Spacer(); Button("Close") { module.closePane(p.id) }.buttonStyle(.ws); Button("Start again") { p.start(environment: module.environment(p.profile)) }.buttonStyle(.ws) }.padding(10).background(theme.raised)
            }
        }
        .overlay(alignment: .topTrailing) { if tab.panes.count > 1 { IconButton("Close pane", "xmark") { module.closePane(p.id) }.background(theme.raised, in: .rect(cornerRadius: 5)).padding(4) } }
        .overlay { if tab.panes.count > 1, tab.focused == p.id { Rectangle().strokeBorder(theme.accent.opacity(0.7)).allowsHitTesting(false) } }
    }
}

/// Optional line editor with highlighting and suggestions. The shell's own completion still works in the grid.
private struct CommandBar: View {
    @Environment(\.theme) private var theme
    let module: TerminalModule; @Binding var line: String
    @State private var width: CGFloat = 400
    static func paint(_ s: String, _ t: Theme) -> AttributedString {
        ShellText.tokens(s).reduce(into: AttributedString()) { out, k in
            var a = AttributedString(k.text)
            a.foregroundColor = switch k.kind { case .command: t.accent; case .flag, .op, .comment: t.inkSoft; default: t.ink }
            if k.kind == .string { a.inlinePresentationIntent = .emphasized }; if k.kind == .variable { a.underlineStyle = .single }
            out += a
        }
    }
    var body: some View {
        let hints = ShellText.suggest(line, history: module.history ?? [], saved: module.saved.map(\.command), directory: module.current?.active?.directory), fits = CGFloat(line.count) * 7.9 < width - 30
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: Space.s) {
                Image(systemName: "chevron.right").foregroundStyle(theme.inkSoft).accessibilityHidden(true)
                ZStack(alignment: .leading) {
                    if fits { Text(Self.paint(line, theme)).lineLimit(1).accessibilityHidden(true) }
                    TextField("Type a command for the active pane", text: $line).textFieldStyle(.plain).foregroundStyle(fits && !line.isEmpty ? .clear : theme.ink).onSubmit(send)
                }.font(.system(size: 13, design: .monospaced)).onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                Button("Send", action: send).buttonStyle(.ws).disabled(line.isEmpty)
            }.padding(.horizontal, 10).padding(.vertical, 6).background(theme.lifted, in: .rect(cornerRadius: 6)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.line))
            if !hints.isEmpty { ScrollView(.horizontal, showsIndicators: false) { HStack { ForEach(hints, id: \.self) { h in Button(h) { line = h }.buttonStyle(.plain).font(.caption.monospaced()).foregroundStyle(theme.inkSoft).lineLimit(1).padding(.horizontal, 6) } } } }
        }
    }
    private func send() { guard !line.isEmpty, let p = module.current?.active else { return }; p.run(line); line = "" }
}

private struct HistorySearch: View {
    @Environment(\.theme) private var theme
    let module: TerminalModule, pick: (String) -> Void
    @State private var query = ""
    var body: some View {
        let hits = ShellText.search(query, in: module.history ?? [])
        VStack(alignment: .leading, spacing: Space.s) {
            Field("Search history", text: $query, prompt: "Words in any order")
            if hits.isEmpty { EmptyNote("Nothing found", "This reads your shell's own history file. It is not copied or stored.") }
            ScrollView { LazyVStack(alignment: .leading) { ForEach(hits, id: \.self) { h in Button { pick(h) } label: { Text(h).font(.callout.monospaced()).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3).contentShape(.rect) }.buttonStyle(.plain) } } }.frame(maxHeight: 280)
        }.padding(14).frame(width: 440).background(theme.raised).foregroundStyle(theme.ink)
    }
}

private struct TerminalSettings: View {
    @Environment(\.theme) private var theme
    @Bindable var module: TerminalModule
    @State private var draft = ShellProfile(name: "", path: "/bin/zsh")
    @State private var arguments = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Row("Theme") { Picker("Theme", selection: $module.themeID) { ForEach(TerminalTheme.all) { Text($0.name).tag($0.id) } }.labelsHidden().fixedSize() }
            Row("Text size") { Stepper("\(Int(module.fontSize)) pt", value: $module.fontSize, in: 9...24) }
            Row("Default shell") { Picker("Default shell", selection: $module.defaultProfile) { ForEach(module.profiles) { Text($0.name).tag($0.id) } }.labelsHidden().fixedSize() }
            Row("Note when a command takes longer than") { Picker("Long task", selection: $module.longTask) { Text("Never").tag(0.0); Text("10 seconds").tag(10.0); Text("30 seconds").tag(30.0); Text("2 minutes").tag(120.0) }.labelsHidden().fixedSize() }
            Row("Keep the Mac awake", detail: module.isKeepingAwake ? "Active" : "Ends by itself") { CommandButton("terminal.keepAwake", title: "Start…"); if module.isKeepingAwake { CommandButton("terminal.allowSleep", title: "End") } }
            DisclosureGroup("Shell profiles") {
                ForEach(module.customProfiles) { p in Row(p.name, detail: p.path) { Button("Remove") { module.customProfiles.removeAll { $0.id == p.id } }.buttonStyle(.ws) } }
                HStack { Field("Name", text: $draft.name); Field("Program", text: $draft.path); Field("Arguments", text: $arguments)
                    Button("Add") { draft.arguments = (try? ShellText.words(arguments)) ?? []; module.customProfiles.append(draft); draft = ShellProfile(name: "", path: "/bin/zsh"); arguments = "" }.buttonStyle(.ws).disabled(draft.name.isEmpty || !FileManager.default.isExecutableFile(atPath: draft.path)) }
            }
        }.padding(14).frame(width: 460).background(theme.raised).foregroundStyle(theme.ink)
    }
}
