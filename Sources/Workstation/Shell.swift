import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WSCore
import WSDeveloper
import WSFiles
import WSMedia
import WSSystem

let appVersion = "1.0.0"

@MainActor let allModules: [WorkstationModule.Type] = [ModesModule.self, LauncherModule.self, ProductivityModule.self, PrivacyModule.self] + WSSystemModules + WSFilesModules + WSMediaModules + WSDeveloperModules

@MainActor @Observable
final class Navigation {
    var page = "overview" { didSet { guard page != oldValue else { return }; if !going { back = Array((back + [oldValue]).suffix(30)) }; if !suite.settings.get("privacy.mode", false) { suite.settings.set("nav.recent", Array(([page] + recent.filter { $0 != page }).prefix(6))) } } }
    @ObservationIgnored let suite: Suite
    private(set) var back: [String] = []
    @ObservationIgnored private var going = false
    func goBack() { guard let p = back.popLast() else { return }; going = true; page = p; going = false }
    var showsNotices = false
    init(suite: Suite) { self.suite = suite }
    var recent: [String] { suite.settings.get("nav.recent", []) }
    var favorites: [String] { get { suite.settings.get("nav.favorites", []) } set { suite.settings.set("nav.favorites", newValue) } }
}

struct MainView: View {
    @Environment(Suite.self) private var suite
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var still
    @Bindable var nav: Navigation
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var filter = ""
    static let home = [("overview", "Overview", "gauge.with.dots.needle.33percent"), ("commands", "Commands", "command"), ("modes", "Modes", "dial.medium"), ("devices", "Devices", "externaldrive.connected.to.line.below"), ("settings", "Settings", "gearshape")]
    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            List(selection: .init(get: { nav.page }, set: { if let p = $0 { nav.page = p } })) {
                SwiftUI.Section { ForEach(Self.home.filter { matches($0.1) }, id: \.0) { Label($0.1, systemImage: $0.2).tag($0.0) } }
                let fav = nav.favorites.compactMap { id in suite.host.infos.first { $0.id == id && suite.host.isOn(id) } }
                if !fav.isEmpty, filter.isEmpty { SwiftUI.Section("Favorites") { ForEach(fav) { Label($0.name, systemImage: $0.symbol).tag($0.id) } } }
                ForEach(ModuleGroup.allCases.filter { $0 != .home }, id: \.self) { g in
                    let l = suite.host.infos.filter { $0.group == g && suite.host.isOn($0.id) && matches($0.name + " " + $0.summary) && (!filter.isEmpty || !nav.favorites.contains($0.id)) }
                    if !l.isEmpty { SwiftUI.Section(g.rawValue) { ForEach(l) { i in Label(i.name, systemImage: i.symbol).tag(i.id).contextMenu { star(i.id) } } } }
                }
            }
            .searchable(text: $filter, placement: .sidebar, prompt: "Find a tool")
            .scrollContentBackground(.hidden).background(theme.raised).navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 280)
        } detail: {
            LockGate(module: nav.page) { page }.id(nav.page).background(theme.base)
                .toolbar {
                    ToolbarItemGroup {
                        if suite.host.infos.contains(where: { $0.id == nav.page }) { Button { toggleStar(nav.page) } label: { Label(nav.favorites.contains(nav.page) ? "Remove from favorites" : "Add to favorites", systemImage: nav.favorites.contains(nav.page) ? "star.fill" : "star") }.help("Favorite") }
                        Button { nav.showsNotices.toggle(); suite.notices.markRead() } label: { Label(suite.notices.unread > 0 ? "Notices, \(suite.notices.unread) new" : "Notices", systemImage: suite.notices.unread > 0 ? "bell.badge" : "bell") }.help("Notices")
                            .popover(isPresented: $nav.showsNotices) { NoticesView().environment(suite).environment(\.theme, theme) }
                        Button { Task { await suite.commands.run("app.palette") } } label: { Label("Search everything", systemImage: "magnifyingglass") }.help("Command palette").keyboardShortcut("k")
                    }
                }
        }
        .animation(still ? nil : .easeOut(duration: 0.16), value: nav.page)
        .foregroundStyle(theme.ink).controlSize(suite.themes.compact ? .small : .regular).dynamicTypeSize(suite.themes.compact ? .small : .large)
        .frame(minWidth: 700, minHeight: 480)
    }
    private func matches(_ s: String) -> Bool { filter.isEmpty || s.localizedCaseInsensitiveContains(filter) }
    private func toggleStar(_ id: String) { if let i = nav.favorites.firstIndex(of: id) { nav.favorites.remove(at: i) } else { nav.favorites.append(id) } }
    private func star(_ id: String) -> some View { Button(nav.favorites.contains(id) ? "Remove from favorites" : "Add to favorites") { toggleStar(id) } }
    private var page: some View { PageContent(nav: nav) }
}

struct PageContent: View {
    @Environment(Suite.self) private var suite
    @Bindable var nav: Navigation
    var body: some View {
        switch nav.page {
        case "overview": OverviewPage(nav: nav)
        case "commands": CommandsPage()
        case "devices": DevicesPage(nav: nav)
        case "settings": SettingsPage()
        default:
            if let m = suite.host.active[nav.page] { m.makeView() }
            else if let i = suite.host.infos.first(where: { $0.id == nav.page }) { Page(i.name, subtitle: i.summary) { Button("Turn on") { suite.host.setOn(i.id, true) }.buttonStyle(.wsPrimary) } content: { EmptyNote("\(i.name) is off", "While it is on, it does this in the background: \(i.background.lowercased()).") } }
            else { Page("Not found") { EmptyNote("This page does not exist", "Choose another from the sidebar.") } }
        }
    }
}

struct NoticesView: View {
    @Environment(Suite.self) private var suite; @Environment(\.theme) private var theme
    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack { Text("Notices").font(.headline); Spacer(); Button("Clear") { suite.notices.clear() }.buttonStyle(.ws).disabled(suite.notices.items.isEmpty) }
            if suite.notices.items.isEmpty { Text("Nothing needs you.").foregroundStyle(theme.inkSoft) }
            ScrollView { ForEach(suite.notices.items) { n in
                Row(n.title, detail: [n.level.word, n.detail, Format.age(n.date)].compactMap { $0 }.joined(separator: " · "), symbol: n.level.symbol) {
                    if let c = n.command, suite.commands.commands[c] != nil { CommandButton(c, title: n.level == .error ? "Retry" : nil) } }
            } }.frame(maxHeight: 360).fixedSize(horizontal: false, vertical: true)
        }.padding(16).frame(width: 380).background(theme.raised).foregroundStyle(theme.ink)
    }
}

struct OverviewPage: View {
    @Environment(Suite.self) private var suite; @Environment(\.theme) private var theme
    @Bindable var nav: Navigation
    @State private var arranging = false
    @State private var dragHeight: CGFloat?
    static let widgets = [("trend", "Processor and memory trend"), ("processes", "Busiest processes"), ("actions", "Quick actions"), ("drives", "Available devices"), ("agenda", "Today"), ("recent", "Recent tools")]
    static let standard = ["trend", "processes", "actions"]
    private var layout: [String] { suite.settings.get("home.widgets", Self.standard) }
    private var height: CGFloat { dragHeight ?? suite.settings.get("home.trendHeight", 150) }
    var body: some View {
        Page(greeting, subtitle: suite.modes.active.map { "\($0.name) mode since \($0.started.formatted(date: .omitted, time: .shortened))" } ?? "No mode is on") {
            Button(arranging ? "Done" : "Arrange") { arranging.toggle() }.buttonStyle(.ws)
            if suite.modes.active != nil || !suite.modes.unfinished.isEmpty { CommandButton("modes.restore", title: "Restore settings", style: .primary) } else { Button("Choose a mode") { nav.page = "modes" }.buttonStyle(.wsPrimary) }
        } content: {
            if !suite.settings.get("welcome.done", false) { welcome }
            if suite.modes.active == nil, !suite.modes.unfinished.isEmpty { Label("\(suite.modes.unfinished.count) settings are still changed from an earlier session. Restore puts them back.", systemImage: "arrow.uturn.backward").foregroundStyle(theme.accent) }
            ReadingStrip(["cpu", "memory", "disk", "power"].map { id in suite.readings.values[id] ?? Reading(id, module: "", label: ["cpu": "Processor", "memory": "Memory pressure", "disk": "Drive", "power": "Power"][id]!, value: nil, sampledAt: nil, unavailableReason: suite.host.isOn(id == "disk" ? "storage" : id == "power" ? "power" : "monitor") ? "Waiting for a reading" : "Its tool is turned off") })
            if arranging { arrange } else { ForEach(layout, id: \.self) { widget($0) } }
        }.watchesReadings("overview")
    }
    private var greeting: String { "Overview" }
    private var welcome: some View {
        Block("Getting started") { Button("Dismiss") { suite.settings.set("welcome.done", true) }.buttonStyle(.ws) } content: {
            Row("Open the palette from anywhere", detail: "Find apps, files and commands. Change the shortcut in Settings.") { Text(suite.hotKeys.bindings["app.palette"]?.display ?? "Not set").font(.body.monospaced()) }
            Row("Preview a mode", detail: "See every change before it happens, and restore it afterward.") { Button("Look at Gaming") { Task { await suite.commands.run("modes.open", inputs: ["mode": "gaming"]) } }.buttonStyle(.ws) }
            Row("Keep only what you use", detail: "Each tool can be turned off. Off means nothing runs.") { Button("Choose tools") { nav.page = "settings" }.buttonStyle(.ws) }
        }
    }
    private var arrange: some View {
        Block("Arrange overview", note: "Drag to reorder") { Button("Reset") { suite.settings.set("home.widgets", Self.standard) }.buttonStyle(.ws) } content: {
            List {
                ForEach(layout, id: \.self) { id in HStack { Image(systemName: "line.3.horizontal").foregroundStyle(theme.inkSoft).accessibilityHidden(true); Text(name(id)); Spacer(); Button("Remove") { suite.settings.set("home.widgets", layout.filter { $0 != id }) }.buttonStyle(.ws) } }
                    .onMove { var l = layout; l.move(fromOffsets: $0, toOffset: $1); suite.settings.set("home.widgets", l) }
            }.scrollContentBackground(.hidden).frame(height: CGFloat(layout.count) * 38 + 16)
            HStack { ForEach(Self.widgets.filter { !layout.contains($0.0) }, id: \.0) { w in Button("Add \(w.1.lowercased())") { suite.settings.set("home.widgets", layout + [w.0]) }.buttonStyle(.ws) } }
        }
    }
    private func name(_ id: String) -> String { Self.widgets.first { $0.0 == id }?.1 ?? id }
    @ViewBuilder private func widget(_ id: String) -> some View {
        switch id {
        case "trend": Block("Processor", note: "All cores, last few minutes") {
            TrendChart(suite.readings.series["cpu"] ?? [], ceiling: 100, unit: "Percent busy", start: "Earlier").frame(height: height)
            Capsule().fill(theme.line).frame(width: 40, height: 4).frame(maxWidth: .infinity).contentShape(.rect).pointerStyle(.rowResize)
                .gesture(DragGesture().onChanged { dragHeight = min(420, max(90, suite.settings.get("home.trendHeight", 150) + $0.translation.height)) }.onEnded { _ in if let h = dragHeight { suite.settings.set("home.trendHeight", h) }; dragHeight = nil })
                .accessibilityLabel("Chart height").accessibilityAdjustableAction { suite.settings.set("home.trendHeight", min(420, max(90, height + ($0 == .increment ? 30 : -30)))) }
        }
        case "processes": Block("Busiest processes") { Button("Open Monitor") { nav.page = "monitor" }.buttonStyle(.ws) } content: { TopProcessesView(limit: 6) }
        case "actions": Block("Quick actions", note: "Your favorite commands") {
            let f = suite.commands.favorites.filter { suite.commands.commands[$0] != nil }
            FlowLayout { ForEach(f.isEmpty ? ["power.wake", "windows.saveLayout", "productivity.note", "productivity.focus"].filter { suite.commands.commands[$0] != nil } : f, id: \.self) { CommandButton($0) } }
        }
        case "drives": Block("Devices") { Button("All devices") { nav.page = "devices" }.buttonStyle(.ws) } content: { ReadingStrip(["net", "thermal"].compactMap { suite.readings.values[$0] }) }
        case "agenda": if suite.host.module(PrivacyModule.self)?.isLocked("productivity") != true, let p = suite.host.module(ProductivityModule.self) { Block("Today") { let t = p.today(); if t.isEmpty { Text("Nothing due").foregroundStyle(theme.inkSoft) }; ForEach(t.prefix(5)) { Row($0.title, value: $0.start?.formatted(date: .omitted, time: .shortened) ?? "All day") } } }
        case "recent": Block("Recent tools") { FlowLayout { ForEach(nav.recent.filter { $0 != "overview" }, id: \.self) { p in Button(MainView.home.first { $0.0 == p }?.1 ?? suite.host.infos.first { $0.id == p }?.name ?? p) { nav.page = p }.buttonStyle(.ws) } } }
        default: EmptyView()
        }
    }
}

/// Wraps buttons onto new lines.
struct FlowLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { place(proposal.width ?? 600, subviews).0 }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) { for (s, p) in zip(subviews, place(b.width, subviews).1) { s.place(at: .init(x: b.minX + p.x, y: b.minY + p.y), proposal: .unspecified) } }
    private func place(_ w: CGFloat, _ v: Subviews) -> (CGSize, [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, h: CGFloat = 0, out: [CGPoint] = []
        for s in v { let z = s.sizeThatFits(.unspecified); if x > 0, x + z.width > w { x = 0; y += h + 8; h = 0 }; out.append(.init(x: x, y: y)); x += z.width + 8; h = max(h, z.height) }
        return (.init(width: w, height: y + h), out)
    }
}

struct CommandsPage: View {
    @Environment(Suite.self) private var suite; @Environment(\.theme) private var theme
    @State private var filter = ""
    @State private var history = false
    var body: some View {
        Page("Commands", subtitle: "Everything Workstation can do, from the tools you have on.") { CommandButton("app.palette", title: "Open palette", style: .primary) } content: {
            HStack { TextField("Filter commands", text: $filter).textFieldStyle(.roundedBorder).frame(maxWidth: 280); Toggle("Show history", isOn: $history).toggleStyle(.checkbox); if history { Button("Clear history") { suite.commands.clearHistory() }.buttonStyle(.ws) } }
            if history {
                if suite.commands.history.isEmpty { EmptyNote("No history", "Commands you run are listed here. What you typed into them is not kept.") }
                ForEach(suite.commands.history.prefix(60)) { h in Row(h.title, detail: h.succeeded ? "Finished" : "Did not finish") { Text(h.date.formatted(date: .abbreviated, time: .shortened)).font(.caption) } }
            } else {
                let all = suite.commands.all.filter { filter.isEmpty || Fuzzy.score(filter, $0.title) > 0.45 || $0.module.contains(filter.lowercased()) }
                ForEach(suite.host.infos.filter { i in all.contains { $0.module == i.id } } ) { i in
                    Block(i.name) { LazyVStack(spacing: 0) { ForEach(all.filter { $0.module == i.id }) { row($0) } } }
                }
            }
        }
    }
    private func row(_ c: Command) -> some View {
        let why = c.availability().reason, fav = suite.commands.favorites.contains(c.id)
        return Row(c.title, detail: why ?? [c.subtitle, c.effect.label].filter { !$0.isEmpty }.joined(separator: " · "), symbol: c.symbol) {
            HStack { if let s = suite.hotKeys.bindings[c.id] { Text(s.display).font(.caption.monospaced()).foregroundStyle(theme.inkSoft) }
                Button { suite.commands.toggleFavorite(c.id) } label: { Image(systemName: fav ? "star.fill" : "star") }.buttonStyle(.plain).foregroundStyle(theme.accent).accessibilityLabel(fav ? "Remove \(c.title) from favorites" : "Add \(c.title) to favorites").help("Favorite")
                if why != nil { Tag("Unavailable", symbol: "slash.circle") } else { CommandButton(c.id, title: "Run") } }
        }
    }
}

struct DevicesPage: View {
    @Environment(Suite.self) private var suite; @Environment(\.theme) private var theme
    @Bindable var nav: Navigation
    var body: some View {
        Page("Devices", subtitle: "What is connected, and what can be controlled. Detection alone does not mean control.") { } content: {
            ForEach([("displays", "Displays"), ("storage", "Drives"), ("peripherals", "Keyboards, mice and controllers"), ("audio", "Audio")], id: \.0) { id, name in
                Block(name) { if suite.host.isOn(id) { Button("Open") { nav.page = id }.buttonStyle(.ws).accessibilityLabel("Open \(name)") } else { Button("Turn on") { suite.host.setOn(id, true) }.buttonStyle(.ws) } } content: {
                    if suite.host.isOn(id) { DeviceList(lines: suite.host.active[id]?.deviceLines ?? []) } else { Text("Off").foregroundStyle(theme.inkSoft) }
                }
            }
        }.watchesReadings("devices")
    }
}

struct DeviceList: View {
    let lines: [DeviceLine]
    @Environment(\.theme) private var theme
    var body: some View {
        if lines.isEmpty { Text("Nothing connected").foregroundStyle(theme.inkSoft) }
        ForEach(lines) { d in Row(d.name, detail: d.control, symbol: d.symbol) { Text(d.detail).foregroundStyle(theme.inkSoft).multilineTextAlignment(.trailing) } }
    }
}
