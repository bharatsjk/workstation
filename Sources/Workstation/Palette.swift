import AppKit
import SwiftUI
import WSCore

struct PaletteItem: Identifiable {
    enum Action { case command(String, Inputs), copy(String, saving: String?), module(String) }
    let id: String, title: String, subtitle: String, symbol: String, group: String
    var score: Double, hint: String? = nil, disabled: String? = nil, icon: (() -> NSImage?)? = nil, action: Action
}

@MainActor @Observable
final class PaletteModel {
    enum Stage { case search, input(Command), confirm(Command, Inputs, CommandPreview), running(Command), message(String, copy: String?, problem: Bool) }
    @ObservationIgnored let suite: Suite
    var query = "" { didSet { if query != oldValue { refresh() } } }
    private(set) var items: [PaletteItem] = []
    var selected = 0
    var stage: Stage = .search
    var values: Inputs = [:]
    @ObservationIgnored var close: () -> Void = {}
    @ObservationIgnored private var lookup: Task<Void, Never>?
    init(suite: Suite) { self.suite = suite }

    func reset() { lookup?.cancel(); stage = .search; values = [:]; selected = 0; if query.isEmpty { refresh() } else { query = "" } }
    var selection: PaletteItem? { items.indices.contains(selected) ? items[selected] : nil }
    func move(_ d: Int) { guard !items.isEmpty else { return }; selected = (selected + d + items.count) % items.count }

    /// Local matches appear at once. Slower sources join when they finish.
    func refresh() {
        lookup?.cancel(); selected = 0
        let q = query.trimmingCharacters(in: .whitespaces), local = immediate(q)
        items = Self.arrange(local)
        guard !q.isEmpty else { return }
        lookup = Task { [suite] in
            try? await Task.sleep(for: .milliseconds(60)); guard !Task.isCancelled else { return }
            var all = local
            await withTaskGroup(of: [SearchHit].self) { g in
                let lock = suite.host.module(PrivacyModule.self)
                for (id, m) in suite.host.active where lock?.isLocked(id) != true { g.addTask { await m.search(q) } }
                for await hits in g {
                    guard !Task.isCancelled else { return }
                    all += hits.map { h in PaletteItem(id: h.id, title: h.title, subtitle: h.subtitle, symbol: h.symbol, group: h.group, score: h.score, icon: h.icon, action: .command(h.command ?? "", h.inputs)) }
                    let keep = selection?.id; items = Self.arrange(all)
                    if selected > 0, let keep, let i = items.firstIndex(where: { $0.id == keep }) { selected = i }
                }
            }
        }
    }
    func settle() async { await lookup?.value }

    private func immediate(_ q: String) -> [PaletteItem] {
        let freq = suite.commands.frequency(), favorites = suite.commands.favorites, shortcuts = suite.hotKeys.bindings
        func item(_ c: Command, _ score: Double, _ group: String) -> PaletteItem {
            PaletteItem(id: c.id, title: c.title, subtitle: c.subtitle, symbol: c.symbol, group: group, score: score, hint: shortcuts[c.id]?.display, disabled: c.availability().reason, action: .command(c.id, [:]))
        }
        if q.isEmpty {
            let fav = favorites.compactMap { suite.commands.commands[$0] }.enumerated().map { item($1, 2 - Double($0) * 0.01, "Favorites") }
            let often = freq.filter { !favorites.contains($0.key) }.sorted { $0.value > $1.value }.prefix(5).compactMap { suite.commands.commands[$0.key] }.enumerated().map { item($1, 1 - Double($0) * 0.01, "Used often") }
            let start = ["modes.show", "app.open", "monitor.toggleOverlay", "windows.saveLayout"].compactMap { suite.commands.commands[$0] }.filter { c in !favorites.contains(c.id) && !often.contains { $0.id == c.id } }.enumerated().map { item($1, 0.5 - Double($0) * 0.01, "Suggestions") }
            return fav + often + start
        }
        var out: [PaletteItem] = []
        if let v = Calculator.evaluate(q) { let t = Calculator.format(v); out.append(.init(id: "calc", title: t, subtitle: "Return copies the answer", symbol: "equal", group: "Answers", score: 3, action: .copy(t, saving: q))) }
        if let u = UnitConverter.convert(q) { out.append(.init(id: "unit", title: u.text, subtitle: "Return copies the answer", symbol: "ruler", group: "Answers", score: 3, action: .copy(u.text, saving: q))) }
        if let l = suite.host.module(LauncherModule.self) {
            if let r = l.rates, let t = r.convert(q) { out.append(.init(id: "fx", title: t, subtitle: "European Central Bank rate, \(r.date)", symbol: "eurosign", group: "Answers", score: 3, action: .copy(t, saving: q))) }
            if let id = l.aliases[q.lowercased()], let c = suite.commands.commands[id] { out.append(item(c, 2.5, "Alias")) }
        }
        if let g = Phrases.interpret(q), let c = suite.commands.commands[g.command] {
            out.append(.init(id: "phrase", title: g.reading, subtitle: "Runs “\(c.title)”", symbol: "text.bubble", group: "Understood as", score: 2, disabled: c.availability().reason, action: .command(g.command, g.inputs)))
        }
        if q.hasPrefix(":") || q.lowercased().hasPrefix("emoji ") {
            let s = q.hasPrefix(":") ? String(q.dropFirst()) : String(q.dropFirst(6))
            out += Symbols.search(s).enumerated().map { .init(id: "sym.\($1.character)", title: "\($1.character)   \($1.name)", subtitle: "", symbol: "face.smiling", group: "Symbols", score: 2.2 - Double($0) * 0.01, action: .copy($1.character, saving: nil)) }
        }
        let top = freq.values.max() ?? 1
        for c in suite.commands.commands.values {
            let s = max(Fuzzy.score(q, c.title), 0.85 * (c.keywords.map { Fuzzy.score(q, $0) }.max() ?? 0), 0.6 * Fuzzy.score(q, c.subtitle))
            if s > 0.45 { out.append(item(c, s + 0.12 * (freq[c.id] ?? 0) / top + (favorites.contains(c.id) ? 0.08 : 0), "Commands")) }
        }
        for i in suite.host.infos where suite.host.isOn(i.id) {
            let s = Fuzzy.score(q, i.name); if s > 0.5 { out.append(.init(id: "module." + i.id, title: i.name, subtitle: i.summary, symbol: i.symbol, group: "Tools", score: s * 0.95, action: .module(i.id))) }
        }
        return out
    }
    /// Groups ordered by their best match, at most seven in each.
    static func arrange(_ all: [PaletteItem]) -> [PaletteItem] {
        var seen = Set<String>(); let unique = all.sorted { ($0.score, $1.title) > ($1.score, $0.title) }.filter { seen.insert($0.id).inserted }
        var order: [String] = []; for i in unique where !order.contains(i.group) { order.append(i.group) }
        return order.flatMap { g in unique.filter { $0.group == g }.prefix(g == "Symbols" ? 24 : 7) }
    }

    func activate() {
        switch stage {
        case .search:
            guard let s = selection, s.disabled == nil else { return }
            switch s.action {
            case .copy(let t, let expr):
                if !suite.isIsolated { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(t, forType: .string) }
                if let expr, let l = suite.host.module(LauncherModule.self) { l.calculations.insert(Calculation(expression: expr, answer: t, date: .now), at: 0) }
                close()
            case .module(let id): close(); suite.openModule(id)
            case .command(let id, let inputs): if let c = suite.commands.commands[id] { run(c, inputs, confirmed: false) }
            }
        case .input(let c): run(c, values, confirmed: false)
        case .confirm(let c, let i, _): run(c, i, confirmed: true)
        case .running(let c): suite.commands.cancel(c.id)
        case .message: close()
        }
    }
    func start(_ id: String) { if let c = suite.commands.commands[id] { run(c, [:], confirmed: false) } }
    /// Escape steps back, then closes.
    func back() { switch stage { case .search: close(); case .running(let c): suite.commands.cancel(c.id); stage = .search; default: stage = .search } }

    private func run(_ c: Command, _ inputs: Inputs, confirmed: Bool) {
        stage = .running(c)
        Task {
            // Commands that act on another app need the palette out of the way first.
            if c.permissions.contains(.accessibility), suite.permissions.isGranted(.accessibility) { close() }
            switch await suite.commands.run(c.id, inputs: inputs, confirmed: confirmed) {
            case .needsInput: values = inputs; stage = .input(c)
            case .needsConfirmation(let p): stage = .confirm(c, inputs, p)
            case .success(let r):
                if c.effect == .opensInterface { close() } else { stage = .message([r.message, r.detail].compactMap { $0 }.joined(separator: "\n"), copy: r.copyable, problem: false) }
            case .cancelled: stage = .search
            case .failed(let m), .denied(let m), .unavailable(let m): stage = .message(m, copy: nil, problem: true)
            }
        }
    }
}

struct PaletteView: View {
    @Bindable var model: PaletteModel
    @Environment(\.theme) private var theme
    @FocusState private var focused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch model.stage {
            case .search: search
            case .input(let c): framed(c.title) { InputFields(fields: c.inputs, values: $model.values); buttons("Continue") }
            case .confirm(let c, _, let p): framed(p.title) { ScrollView { PreviewList(p) }.frame(maxHeight: 260).fixedSize(horizontal: false, vertical: true); if let r = c.recovery { Text("To go back: \(r)").font(.caption).foregroundStyle(theme.inkSoft) }; buttons(p.confirmLabel) }
            case .running(let c): framed(c.title) { HStack { ProgressView().controlSize(.small); Text("Working"); Spacer(); Text("esc cancels").font(.caption).foregroundStyle(theme.inkSoft) } }
            case .message(let t, let copy, let problem): framed(problem ? "That did not work" : "Done") {
                ScrollView { Text(t).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 240).fixedSize(horizontal: false, vertical: true)
                HStack { if let copy { Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(copy, forType: .string); model.close() }.buttonStyle(.ws) }; Spacer(); Button("Close") { model.close() }.buttonStyle(.wsPrimary).keyboardShortcut(.defaultAction) } }
            }
        }
        .frame(width: 620).foregroundStyle(theme.ink).floatingSurface(theme)
        .onKeyPress(.escape) { model.back(); return .handled }
        .onExitCommand { model.back() }
    }
    private var search: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.m) {
                Image(systemName: "magnifyingglass").foregroundStyle(theme.inkSoft).accessibilityHidden(true)
                TextField("Search apps, files, commands or type a sum", text: $model.query).textFieldStyle(.plain).font(.title3).focused($focused)
                    .onKeyPress(.downArrow) { model.move(1); return .handled }.onKeyPress(.upArrow) { model.move(-1); return .handled }
                    .onKeyPress(keys: ["n", "p"], phases: .down) { k in guard k.modifiers == .control else { return .ignored }; model.move(k.key == "n" ? 1 : -1); return .handled }
                    .onSubmit { model.activate() }
            }.padding(.horizontal, 18).padding(.vertical, 14)
            Rectangle().fill(theme.line).frame(height: 1)
            if model.items.isEmpty { Text(model.query.isEmpty ? "Type to search. Commands you use will appear here." : "Nothing matches “\(model.query)”").foregroundStyle(theme.inkSoft).frame(maxWidth: .infinity, alignment: .leading).padding(18) }
            else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(model.items.enumerated()), id: \.element.id) { i, item in
                                if i == 0 || model.items[i - 1].group != item.group { Text(item.group).font(.caption).foregroundStyle(theme.inkSoft).padding(.horizontal, 10).padding(.top, i == 0 ? 4 : 10).padding(.bottom, 2).accessibilityAddTraits(.isHeader) }
                                row(item, selected: i == model.selected).id(item.id).onTapGesture { model.selected = i; model.activate() }
                            }
                        }.padding(8)
                    }.frame(height: min(CGFloat(model.items.count) * 42 + CGFloat(Set(model.items.map(\.group)).count) * 26 + 16, 400))
                    .onChange(of: model.selected) { if let id = model.selection?.id { proxy.scrollTo(id) } }
                }
            }
            Rectangle().fill(theme.line).frame(height: 1)
            HStack(spacing: Space.l) { hint("↑↓", "Select"); hint("↩", "Run"); hint("esc", "Close"); Spacer(); if let m = model.suite.modes.active { Text("\(m.name) mode is on").font(.caption).foregroundStyle(theme.inkSoft) } }.padding(.horizontal, 18).padding(.vertical, 8)
        }.onAppear { focused = true }
    }
    private func row(_ i: PaletteItem, selected: Bool) -> some View {
        HStack(spacing: 10) {
            if let icon = i.icon?() { Image(nsImage: icon).resizable().frame(width: 24, height: 24).accessibilityHidden(true) } else { Image(systemName: i.symbol).frame(width: 24).foregroundStyle(theme.accent).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: 0) {
                Text(i.title).lineLimit(1)
                if let s = i.disabled ?? (i.subtitle.isEmpty ? nil : i.subtitle) { Text(s).font(.caption).foregroundStyle(theme.inkSoft).lineLimit(1).truncationMode(.middle) }
            }
            Spacer()
            if i.disabled != nil { Tag("Unavailable", symbol: "slash.circle") } else if let h = i.hint { Text(h).font(.caption.monospaced()).foregroundStyle(theme.inkSoft) }
        }
        .padding(.horizontal, 10).frame(height: 42).background(selected ? theme.ink.opacity(0.1) : .clear, in: .rect(cornerRadius: 7))
        .overlay(alignment: .leading) { if selected { Capsule().fill(theme.accent).frame(width: 2.5, height: 20) } }
        .contentShape(.rect).opacity(i.disabled == nil ? 1 : 0.7).accessibilityElement(children: .combine).accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
    private func hint(_ k: String, _ t: String) -> some View { HStack(spacing: 5) { Text(k).font(.caption.monospaced()); Text(t).font(.caption) }.foregroundStyle(theme.inkSoft) }
    private func framed<C: View>(_ t: String, @ViewBuilder _ c: () -> C) -> some View { VStack(alignment: .leading, spacing: Space.m) { Text(t).font(.headline).fixedSize(horizontal: false, vertical: true); c() }.padding(20).frame(maxWidth: .infinity, alignment: .leading) }
    private func buttons(_ t: String) -> some View { HStack { Spacer(); Button("Back") { model.back() }.buttonStyle(.ws); Button(t) { model.activate() }.buttonStyle(.wsPrimary).keyboardShortcut(.defaultAction) } }
}

/// Non-activating, so the app you were in keeps its focus when this closes.
final class PalettePanel: NSPanel {
    let model: PaletteModel
    private(set) var openedAt = ContinuousClock.now
    /// Hot key to key-window latency, newest last.
    private(set) var latencies: [Duration] = []
    override var canBecomeKey: Bool { true }
    init(suite: Suite) {
        model = PaletteModel(suite: suite)
        super.init(contentRect: .init(x: 0, y: 0, width: 620, height: 80), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .floating; isOpaque = false; backgroundColor = .clear; hasShadow = true; isReleasedWhenClosed = false; hidesOnDeactivate = false; isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]; animationBehavior = .none; title = "Command palette"
        let h = NSHostingController(rootView: Themed(suite: suite) { PaletteView(model: self.model) }); h.sizingOptions = .preferredContentSize; contentViewController = h
        model.close = { [weak self] in self?.dismiss() }
    }
    func toggle() { isVisible ? dismiss() : present() }
    func present() {
        let start = ContinuousClock.now
        model.reset()
        // The display with the pointer, one third down.
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? .main
        layoutIfNeeded()
        if let f = screen?.visibleFrame { setFrameTopLeftPoint(.init(x: f.midX - frame.width / 2, y: f.maxY - f.height * 0.2)) }
        makeKeyAndOrderFront(nil); displayIfNeeded()
        latencies = (latencies + [ContinuousClock.now - start]).suffix(60)
    }
    func dismiss() { orderOut(nil); model.reset() }
    override func resignKey() { super.resignKey(); if case .search = model.stage { orderOut(nil) } }
    override func setFrame(_ r: NSRect, display: Bool) {
        // Grow downward from the search field.
        var r = r; if isVisible { r.origin.y = frame.maxY - r.height }; super.setFrame(r, display: display)
    }
}

/// Resolves the theme once per window.
struct Themed<C: View>: View {
    let suite: Suite; @ViewBuilder let content: () -> C
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var solid
    var body: some View {
        let t = suite.themes.resolve(systemIsDark: scheme == .dark, highContrast: contrast == .increased, reduceTransparency: solid)
        content().environment(suite).environment(\.theme, t).tint(t.accent).preferredColorScheme(suite.themes.name == .system && suite.themes.imported == nil ? nil : t.palette.isLight ? .light : .dark)
    }
}
