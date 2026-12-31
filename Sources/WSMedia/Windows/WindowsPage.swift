import AppKit
import SwiftUI
import WSCore

/// Draws a placement as a small screen with the filled part.
struct PlacementGlyph: View {
    @Environment(\.theme) private var theme
    let unit: CGRect; var size = CGSize(width: 44, height: 28)
    var body: some View {
        Canvas { c, s in
            let r = CGRect(origin: .zero, size: s).insetBy(dx: 1, dy: 1)
            c.stroke(Path(roundedRect: r, cornerRadius: 3), with: .color(theme.inkSoft), lineWidth: 1)
            c.fill(Path(roundedRect: Tiling.frame(unit, in: r.insetBy(dx: 2, dy: 2)), cornerRadius: 1.5), with: .color(theme.accent))
        }.frame(width: size.width, height: size.height).accessibilityHidden(true)
    }
}

struct WindowsPage: View {
    @Environment(\.theme) private var theme
    @Environment(Suite.self) private var suite
    @Bindable var module: WindowsModule
    enum Tab: String, CaseIterable { case place = "Place", layouts = "Layouts", rules = "Rules and groups" }
    @State var tab = Tab.place
    @State private var name = ""
    @State private var family = Placement.Family.halves

    var body: some View {
        Page("Windows", subtitle: "Commands act on the window in front. Give your favorites a shortcut in Settings.") {
            if tab == .place { CommandButton("windows.restore", style: .primary) }
        } content: {
            if !suite.permissions.isGranted(.accessibility) {
                Row("Accessibility is not allowed", detail: "macOS needs your permission before one app can move another app’s windows. \(PermissionKind.accessibility.howToGrant)", symbol: "hand.raised") {
                    Button("Allow…") { Task { _ = await suite.permissions.request(.accessibility) } }.buttonStyle(.ws)
                }
            }
            Picker("Section", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
            switch tab { case .place: place; case .layouts: layouts; case .rules: rules }
        }.onAppear { suite.permissions.refresh() }
    }

    @ViewBuilder private var place: some View {
        Block("Placement") { Picker("Size", selection: $family) { ForEach(Placement.Family.allCases, id: \.self) { Text($0.rawValue) } }.fixedSize() } content: {
            LazyVGrid(columns: [.init(.adaptive(minimum: 190), alignment: .leading)], alignment: .leading, spacing: 4) {
                ForEach(Placement.allCases.filter { $0.family == family } + [.maximize]) { p in
                    Button { run("windows." + p.rawValue) } label: { HStack(spacing: 10) { PlacementGlyph(unit: p.unit); Text(p.title).lineLimit(1); Spacer(minLength: 0) }.padding(6).contentShape(.rect) }.buttonStyle(.plain)
                }
            }
            HStack { CommandButton("windows.center", title: "Center"); CommandButton("windows.nextDisplay", title: "Next display"); CommandButton("windows.custom", title: "Custom size…"); CommandButton("windows.minimizeOthers", title: "Minimize others") }
        }
        Block("Displays") {
            ForEach(module.backend.displays()) { d in Row(d.name, detail: d.isUltrawide ? "Ultrawide. Try the side and center columns" : nil, symbol: "display") { Text("\(Int(d.frame.width)) × \(Int(d.frame.height)) pt") } }
        }
        Block("Behavior") {
            Row("Space between windows") { Stepper("\(Int(module.gap)) pt", value: $module.gap, in: 0...40, step: 2).fixedSize() }
            Row("Snap when dragging to an edge", detail: "Watches mouse drags while on. Corners make quarters, the top edge maximizes") { Toggle("Snap at edges", isOn: $module.snapping).labelsHidden().toggleStyle(.switch) }
            Row("Window switcher", detail: "Search every window. macOS keeps Command-Tab") { CommandButton("windows.switcher", title: "Open") }
            Row("Pin a live view", detail: "macOS lets an app float only its own windows, so this floats a picture you can fade. Click the original to work in it") { CommandButton("windows.pinWindow", title: "Pin front window") }
        }
    }
    @ViewBuilder private var layouts: some View {
        Block("Save this arrangement") {
            HStack { TextField("Name, for example Desk", text: $name).textFieldStyle(.roundedBorder).frame(maxWidth: 300); CommandButton("windows.saveLayout", title: "Save layout", inputs: ["name": name], style: .primary) { if $0.succeeded { name = "" } } }
        }
        Block("Saved layouts") {
            if module.layouts.isEmpty { EmptyNote("No layouts yet", "Arrange your windows, name the layout and save it. Each window remembers its display, even after you unplug it.") }
            ForEach(module.layouts) { l in
                Row(l.name, detail: "\(l.windows.count) windows · " + l.displays.map(\.name).joined(separator: " + "), symbol: "rectangle.3.group") {
                    Toggle("Automatic", isOn: .init(get: { l.restoresAutomatically }, set: { on in if let i = module.layouts.firstIndex(where: { $0.id == l.id }) { module.layouts[i].restoresAutomatically = on } })).toggleStyle(.checkbox).help("Restore when exactly these displays are connected")
                    CommandButton("windows.restoreLayout", title: "Restore", inputs: ["name": l.name]); CommandButton("windows.switchWorkspace", title: "Switch", inputs: ["name": l.name])
                    Button { module.layouts.removeAll { $0.id == l.id } } label: { Image(systemName: "trash") }.buttonStyle(.plain).help("Delete layout").accessibilityLabel("Delete \(l.name)")
                }
            }
            Row("Restore when displays change", detail: "Uses the layouts marked Automatic, two seconds after displays settle") { Toggle("Restore automatically", isOn: $module.autoRestore).labelsHidden().toggleStyle(.switch) }
        }
    }
    @ViewBuilder private var rules: some View {
        let apps = suite.isIsolated ? [("demo.editor", "Editor"), ("demo.browser", "Browser"), ("demo.terminal", "Terminal")] : NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap { a in a.bundleIdentifier.map { ($0, a.localizedName ?? $0) } }.sorted { $0.1 < $1.1 }
        Block("App rules") {
            Menu("Add app") { ForEach(apps.filter { a in !module.rules.contains { $0.bundle == a.0 } }, id: \.0) { a in Button(a.1) { module.rules.append(.init(bundle: a.0, app: a.1, placement: .left, display: nil)) } } }.fixedSize()
        } content: {
            if module.rules.isEmpty { EmptyNote("No rules", "A rule gives an app its place, such as Terminal on the right third.") }
            ForEach(module.rules) { r in
                Row(r.app) {
                    Picker("Placement for \(r.app)", selection: .init(get: { r.placement }, set: { p in edit(r) { $0.placement = p } })) { ForEach(Placement.allCases) { Text($0.title).tag($0) } }.labelsHidden().fixedSize()
                    Picker("Display for \(r.app)", selection: .init(get: { r.display }, set: { d in edit(r) { $0.display = d } })) { Text("Same display").tag(String?.none); ForEach(module.backend.displays()) { Text($0.name).tag(String?.some($0.id)) } }.labelsHidden().fixedSize()
                    Button { module.rules.removeAll { $0.id == r.id } } label: { Image(systemName: "trash") }.buttonStyle(.plain).help("Remove rule").accessibilityLabel("Remove rule for \(r.app)")
                }
            }
            HStack { CommandButton("windows.applyRules", title: "Apply now"); Toggle("Apply when an app opens", isOn: $module.usesRules).toggleStyle(.checkbox) }
        }
        Block("Groups", note: "Bring related apps forward together") {
            HStack { TextField("Group name", text: $name).textFieldStyle(.roundedBorder).frame(maxWidth: 240); Button("Add group") { module.groups.append(.init(name: name, bundles: [])); name = "" }.buttonStyle(.ws).disabled(name.isEmpty || module.groups.contains { $0.name == name }) }
            ForEach(module.groups) { g in
                Row(g.name, detail: g.bundles.isEmpty ? "No apps yet" : g.bundles.map { b in apps.first { $0.0 == b }?.1 ?? b }.joined(separator: ", ")) {
                    Menu("Apps") { ForEach(apps, id: \.0) { a in Toggle(a.1, isOn: .init(get: { g.bundles.contains(a.0) }, set: { on in if let i = module.groups.firstIndex(where: { $0.id == g.id }) { on ? module.groups[i].bundles.append(a.0) : module.groups[i].bundles.removeAll { $0 == a.0 } } })) } }.fixedSize()
                    CommandButton("windows.showGroup", title: "Show", inputs: ["name": g.name])
                    Button { module.groups.removeAll { $0.id == g.id } } label: { Image(systemName: "trash") }.buttonStyle(.plain).help("Delete group").accessibilityLabel("Delete \(g.name)")
                }
            }
        }
    }
    private func edit(_ r: WindowRule, _ f: (inout WindowRule) -> Void) { if let i = module.rules.firstIndex(where: { $0.id == r.id }) { f(&module.rules[i]) } }
    private func run(_ id: String) { Task { let o = await suite.commands.run(id); if !o.succeeded { suite.notices.post(.error, o.message, command: id) } } }
}
