import SwiftUI
import WSCore

struct ConfirmModeView: View {
    let module: DisplaysModule
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let theme = module.suite.themes.resolve(systemIsDark: scheme == .dark)
        VStack(alignment: .leading, spacing: Space.m) {
            Text("Keep these display settings?").font(.title3.weight(.semibold))
            PendingText(module: module)
            HStack { Spacer(); Button("Go back") { module.resolve(keep: false) }.buttonStyle(.ws); Button("Keep") { module.resolve(keep: true) }.buttonStyle(.wsPrimary) }
        }.padding(20).frame(width: 380).foregroundStyle(theme.ink).background(theme.raised, in: .rect(cornerRadius: 12)).environment(\.theme, theme)
    }
}
private struct PendingText: View {
    let module: DisplaysModule
    var body: some View { TimelineView(.periodic(from: .now, by: 1)) { t in if let p = module.model.pending { Text("\(p.title). Goes back in \(max(0, Int(p.ends.timeIntervalSince(t.date).rounded()))) seconds.").monospacedDigit() } } }
}
struct PatternView: View {
    let close: () -> Void
    @State private var index = 0
    private let colors: [Color] = [.black, .white, .init(red: 1, green: 0, blue: 0), .init(red: 0, green: 1, blue: 0), .init(red: 0, green: 0, blue: 1), .init(white: 0.5)]
    var body: some View {
        colors[index].ignoresSafeArea().contentShape(.rect).onTapGesture { index + 1 < colors.count ? index += 1 : close() }
            .background { Button("Close", action: close).keyboardShortcut(.cancelAction).opacity(0) }.accessibilityLabel("Test color \(index + 1) of \(colors.count). Click for the next, Escape to close.")
    }
}

struct DisplaysPage: View {
    @Environment(Suite.self) private var suite
    @Environment(\.theme) private var theme
    let module: DisplaysModule
    @State var section = "Displays"
    private var model: DisplaysModel { module.model }
    var body: some View {
        Page("Displays", subtitle: "\(model.displays.count) connected", actions: { DemoNote(); CommandButton("displays.saveLayout", title: "Save layout", style: .primary) }) {
            if model.pending != nil { HStack { PendingText(module: module); Spacer(); Button("Go back") { module.resolve(keep: false) }.buttonStyle(.ws); CommandButton("displays.confirm", title: "Keep") } }
            Sections(names: ["Displays", "Adjust", "Layouts", "Diagnostics"], selection: $section)
            if model.displays.isEmpty { EmptyNote("No display", "Connect a display to see its settings.") }
            switch section {
            case "Adjust": adjust
            case "Layouts": layouts
            case "Diagnostics": diagnostics
            default: displays
            }
        }
    }
    @ViewBuilder private var displays: some View {
        if model.displays.count > 1 { Block("Arrangement") { ArrangementView(displays: model.displays).frame(height: 170) } }
        ForEach(model.displays) { d in
            Block(d.name, note: d.main ? "Main display" : nil) {
                Row("Resolution", detail: "Goes back after 15 seconds unless you keep it") { ModePicker(module: module, display: d) }
                Row("Refresh rate", value: d.mode.flatMap { $0.hz > 0 ? "\(Int($0.hz.rounded())) Hz" : nil }, detail: "Offers \(Set(d.modes.map { Int($0.hz.rounded()) }).sorted().map(String.init).joined(separator: ", ")) Hz")
                if !d.main { Row("Position", detail: "Next to the main display") { ForEach(["Left", "Right", "Above", "Below"], id: \.self) { CommandButton("displays.move", title: $0, inputs: ["display": d.uuid, "side": $0]) } } }
                Row("Color profile", value: d.profile)
                Row("Rotation", value: "\(Int(d.rotation))°", detail: "Change it in System Settings. macOS has no public control for other apps.")
            }
        }
    }
    @ViewBuilder private var adjust: some View {
        Text("These change the picture in software. The backlight, power use and monitor buttons are not affected, and everything resets when Workstation quits.").font(.callout).foregroundStyle(theme.inkSoft).fixedSize(horizontal: false, vertical: true)
        ForEach(model.displays) { d in
            Block(d.name) {
                slider("Dimming", d, \.dim, DisplayAdjustment.floor...1); slider("Warmth", d, \.warmth, 0...1); slider("Contrast", d, \.contrast, 0.6...1.3)
            }
        }
        Row("Move all displays together") { Toggle("Move all displays together", isOn: suite.settings.binding("displays.sync", false)).toggleStyle(.switch).labelsHidden() }
        CommandButton("displays.reset", title: "Reset")
    }
    private func slider(_ name: String, _ d: DisplayInfo, _ path: WritableKeyPath<DisplayAdjustment, Double>, _ range: ClosedRange<Double>) -> some View {
        let v = module.adjustment(d.uuid)[keyPath: path]
        return Row(name) { HStack { Slider(value: .init(get: { v }, set: { x in module.adjust([d.uuid]) { $0[keyPath: path] = x } }), in: range).frame(width: 220).accessibilityLabel("\(name), \(d.name)"); Text(Format.percent(v)).frame(width: 48, alignment: .trailing) } }
    }
    @ViewBuilder private var layouts: some View {
        Block("Saved layouts") {
            if module.layouts.isEmpty { EmptyNote("Nothing saved", "Arrange your displays, then save the layout. It is recognized when the same displays return.") }
            ForEach(module.layouts) { l in
                let p = LayoutPlan(l, model.displays)
                Row(l.name, detail: l.items.map(\.name).joined(separator: ", ")) { HStack {
                    if !p.missing.isEmpty { Tag("\(p.missing.count) missing", symbol: "display.trianglebadge.exclamationmark") } else if p.changes.isEmpty { Tag("In use", symbol: "checkmark") }
                    CommandButton("displays.restoreLayout", title: "Restore", inputs: ["name": l.name])
                    Button { module.layouts.removeAll { $0.id == l.id } } label: { Image(systemName: "trash") }.buttonStyle(.ws).help("Delete layout").accessibilityLabel("Delete \(l.name)")
                } }
            }
            Row("Restore when displays return", detail: "Applies the newest layout saved for exactly the same displays") { Toggle("Restore when displays return", isOn: suite.settings.binding("displays.autoRestore", false)).toggleStyle(.switch).labelsHidden() }
        }
        Block("Ultrawide zones") {
            if model.displays.contains(where: \.isUltrawide) { ScrollView(.horizontal) { HStack { ForEach(WindowZone.allCases, id: \.self) { CommandButton("displays.placeWindow", title: $0.rawValue, inputs: ["zone": $0.rawValue]) } }.padding(2) }.scrollIndicators(.never) }
            else { EmptyNote("No ultrawide display", "Zones appear for displays at least 2.1 times as wide as they are tall.") }
        }
    }
    @ViewBuilder private var diagnostics: some View {
        Block("Report", trailing: { CommandButton("displays.testPattern", title: "Test colors") }) { Text(module.diagnostics()).font(.callout.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
        Block("Not available") {
            Row("Monitor brightness and contrast buttons", detail: "Needs DDC, which has no public interface on Apple silicon"); Row("Rotation", detail: "Only System Settings can change it")
        }
    }
}
private struct ModePicker: View {
    @Environment(Suite.self) private var suite
    let module: DisplaysModule, display: DisplayInfo
    var body: some View {
        Picker("Resolution for \(display.name)", selection: .init(get: { display.mode?.key ?? "" }, set: { key in Task {
            let r = await suite.commands.run("displays.setMode", inputs: ["display": display.uuid, "mode": key]); if !r.succeeded { suite.notices.post(.warning, r.message) }
        } })) { ForEach(display.modes, id: \.key) { Text($0.title).tag($0.key) } }.labelsHidden().fixedSize()
    }
}
private struct ArrangementView: View {
    @Environment(\.theme) private var theme
    let displays: [DisplayInfo]
    var body: some View {
        let all = displays.map(\.frame).reduce(CGRect.null) { $0.union($1) }
        GeometryReader { g in
            let k = min(g.size.width / max(all.width, 1), g.size.height / max(all.height, 1))
            ForEach(displays) { d in
                Text(d.name).font(.caption).lineLimit(2).multilineTextAlignment(.center).padding(4).frame(width: d.frame.width * k - 4, height: d.frame.height * k - 4)
                    .background(theme.raised).overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(d.main ? theme.accent : theme.line, lineWidth: d.main ? 2 : 1))
                    .offset(x: (d.frame.minX - all.minX) * k, y: (d.frame.minY - all.minY) * k)
            }
        }.accessibilityElement(children: .combine)
    }
}
