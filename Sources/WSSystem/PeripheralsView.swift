import GameController
import SwiftUI
import WSCore

struct ShortcutBadge: View {
    let module: PeripheralsModule
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let theme = module.suite.themes.resolve(systemIsDark: scheme == .dark)
        Text(module.model.lastCombo ?? " ").font(.system(size: 30, weight: .medium)).foregroundStyle(theme.ink).frame(width: 260, height: 64).background(theme.raised.opacity(0.94), in: .rect(cornerRadius: 12)).opacity(module.model.lastCombo == nil ? 0 : 1)
    }
}

/// Click, then press a combination. Listens only in this window and only while waiting.
struct ComboField: View {
    let title: String, value: KeyCombo?, allowPlain: Bool, set: (KeyCombo) -> Void
    @State private var monitor: Any?
    var body: some View {
        Button(monitor != nil ? "Press keys" : value?.display ?? "Choose") { monitor == nil ? start() : stop() }.buttonStyle(.ws).accessibilityLabel("\(title), \(value?.display ?? "not set")").onDisappear(perform: stop)
    }
    private func start() { monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
        if e.keyCode == 53 { stop(); return nil }
        if let c = KeyCombo(event: e) ?? (allowPlain ? KeyCombo(keyCode: UInt32(e.keyCode), modifiers: e.modifierFlags.contains(.shift) ? 512 : 0) : nil) { set(c); stop() }
        return nil
    } }
    private func stop() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
}

struct KeyboardView: View {
    @Environment(\.theme) private var theme
    var fill: ((Keycap, Double, Double) -> Color)?, marked: Set<Int> = [], selected: Int?, select: ((Keycap) -> Void)?
    var body: some View {
        GeometryReader { g in
            let unit = g.size.width / 15
            VStack(spacing: 0) {
                ForEach(Array(Keycap.rows.enumerated()), id: \.offset) { r, row in
                    HStack(spacing: 0) {
                        ForEach(Array(row.enumerated()), id: \.element.id) { i, k in
                            let x = (row.prefix(i).map(\.width).reduce(0, +) + k.width / 2) / 15
                            Button { select?(k) } label: {
                                Text(k.label).font(.system(size: k.label.count > 1 ? min(10, unit * 0.22) : min(13, unit * 0.32))).lineLimit(1).minimumScaleFactor(0.6).foregroundStyle(fill == nil ? theme.ink : .clear)
                                    .frame(width: max(1, unit * k.width - 3), height: max(1, unit - 3)).background(fill?(k, x, Double(r) / 4) ?? theme.raised, in: .rect(cornerRadius: 4))
                                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(selected == k.usage || marked.contains(k.usage) ? theme.accent : theme.line, lineWidth: selected == k.usage ? 2 : 1))
                                    .overlay(alignment: .topTrailing) { if marked.contains(k.usage) { Image(systemName: "arrow.triangle.swap").font(.system(size: 7)).padding(3).foregroundStyle(theme.accent) } }
                            }.buttonStyle(.plain).disabled(select == nil).frame(width: unit * k.width, height: unit).accessibilityLabel(k.label + (marked.contains(k.usage) ? ", changed" : ""))
                        }
                    }
                }
            }
        }.aspectRatio(3, contentMode: .fit).frame(maxWidth: 760)
    }
}

struct PeripheralsPage: View {
    @Environment(Suite.self) private var suite
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let module: PeripheralsModule
    @State var section = "Devices"
    @State private var key: Keycap?
    @State private var pattern = LightingPattern.starters[1]
    @State private var newFrom: KeyCombo?
    @State private var newTo: KeyCombo?
    @State private var button = 3
    @State private var buttonCombo: KeyCombo?
    @State private var recording: Macro?
    @State private var lastPress = Date.now
    private var model: PeripheralsModel { module.model }
    var body: some View {
        Page("Peripherals", subtitle: "\(model.usb.count) USB devices", actions: { DemoNote() }) {
            Sections(names: ["Devices", "Keyboard", "Mouse", "Controller", "Lighting"], selection: $section)
            switch section {
            case "Keyboard": keyboard
            case "Mouse": mouse
            case "Controller": ControllerSection()
            case "Lighting": lighting
            default: devices
            }
        }
    }
    private func act(_ body: @escaping () async throws -> Void) { Task { do { try await body() } catch { suite.notices.post(.error, error.localizedDescription) } } }
    private func toggle(_ t: String, _ d: String, _ k: String) -> some View { Row(t, detail: d) { Toggle(t, isOn: suite.settings.binding(k, false)).toggleStyle(.switch).labelsHidden() } }
    private func remove(_ name: String, _ action: @escaping () -> Void) -> some View { Button(action: action) { Image(systemName: "trash") }.buttonStyle(.ws).help("Remove").accessibilityLabel("Remove \(name)") }

    @ViewBuilder private var devices: some View {
        Block("USB") {
            if model.usb.isEmpty { EmptyNote("No USB devices", "Connect a device and it appears here.") }
            ForEach(model.usb) { d in Row(d.name, detail: d.support ?? [d.vendor, d.key].compactMap { $0 }.joined(separator: ", "), symbol: d.isMouse ? "computermouse" : d.isKeyboard ? "keyboard" : "cable.connector") { Text(d.speedText ?? "Speed unavailable") } }
            toggle("Tell me when devices connect or leave", "Shows a notice", "peripherals.alerts")
            toggle("Apply device settings when they connect", "macOS forgets pointer speed and key changes at restart", "peripherals.reapply")
        }
        Block("Bluetooth") {
            if let why = module.source.bluetoothReason { EmptyNote("Bluetooth is unavailable", why) }
            else if let list = model.bluetooth {
                if list.isEmpty { EmptyNote("Nothing paired", "Pair a device in System Settings, or allow Bluetooth for Workstation there.") }
                ForEach(list) { d in Row(d.name, detail: d.connected ? "Connected" : "Not connected") { CommandButton("peripherals.bluetooth", title: d.connected ? "Disconnect" : "Connect", inputs: ["device": d.id]) } }
            } else { Row("Paired devices", detail: "macOS may ask for permission") { Button("Show") { model.bluetooth = module.source.bluetooth() }.buttonStyle(.ws) } }
        }
    }

    @ViewBuilder private var keyboard: some View {
        if let d = model.usb.first(where: \.isKeyboard) {
            let maps = model.remaps[d.key] ?? []
            Block("Keys", note: d.name, trailing: { if !maps.isEmpty { Button("Reset all") { act { try await module.setRemaps(d, []) } }.buttonStyle(.ws) } }) {
                KeyboardView(marked: Set(maps.map(\.from)), selected: key?.usage, select: { key = $0 }).padding(.vertical, Space.s)
                if let key {
                    Row(key.label, detail: "Sends another key. Applies to this keyboard only.") {
                        Picker("\(key.label) sends", selection: .init(get: { maps.first { $0.from == key.usage }?.to ?? key.usage }, set: { to in act { try await module.setRemaps(d, maps.filter { $0.from != key.usage } + [.init(from: key.usage, to: to)]) } })) { ForEach(Keycap.all) { Text($0.usage == key.usage ? "\($0.label), unchanged" : $0.label).tag($0.usage) } }.labelsHidden().fixedSize()
                    }
                } else { Text("Choose a key to change what it sends. The keyboard’s own Fn layer is stored in the keyboard and is not affected.").font(.caption).foregroundStyle(theme.inkSoft) }
            }.task { await module.load(d) }
        } else { EmptyNote("No USB keyboard", "Key changes need a connected keyboard. Shortcuts below work with any.") }
        Block("Shortcuts", trailing: { rulesButton }) {
            ForEach(module.rules.shortcuts, id: \.self) { r in Row("\(r.from.display)  →  \(r.to.display)") { remove(r.from.display) { module.rules.shortcuts.removeAll { $0 == r } } } }
            Row("Add a shortcut", detail: "The first combination sends the second") { HStack {
                ComboField(title: "From", value: newFrom, allowPlain: false) { newFrom = $0 }; Image(systemName: "arrow.right").accessibilityHidden(true); ComboField(title: "To", value: newTo, allowPlain: true) { newTo = $0 }
                Button("Add") { if let f = newFrom, let t = newTo { module.rules.shortcuts.removeAll { $0.from == f }; module.rules.shortcuts.append(.init(from: f, to: t)); newFrom = nil; newTo = nil } }.buttonStyle(.ws).disabled(newFrom == nil || newTo == nil)
            } }
            Row("Compact keyboard layer", detail: "Option with H J K L for arrows, and with the number row for F1 to F12") { Button("Add layer") { let layer = InputRules.compactLayer; module.rules.shortcuts = module.rules.shortcuts.filter { r in !layer.contains { $0.from == r.from } } + layer }.buttonStyle(.ws) }
        }
        Block("Macros", note: "Recorded in this window only") {
            ForEach(module.macros) { m in Row(m.name, detail: m.steps.map(\.combo.display).joined(separator: " ")) { HStack { CommandButton("peripherals.playMacro", title: "Play", inputs: ["name": m.name]); remove(m.name) { module.macros.removeAll { $0.id == m.id } } } } }
            if let r = recording {
                Row("Recording", detail: r.steps.isEmpty ? "Add keys one at a time" : r.steps.map(\.combo.display).joined(separator: " ")) { HStack {
                    TextField("Name", text: .init(get: { recording?.name ?? "" }, set: { recording?.name = $0 })).textFieldStyle(.roundedBorder).frame(width: 130)
                    ComboField(title: "Next key", value: nil, allowPlain: true) { c in let t = Date.now; recording?.steps.append(.init(combo: c, delay: r.steps.isEmpty ? 0.05 : min(1, t.timeIntervalSince(lastPress)))); lastPress = t }
                    Button("Save") { if let r = recording { module.macros = module.macros.filter { $0.name != r.name } + [r] }; recording = nil }.buttonStyle(.ws).disabled(r.steps.isEmpty || r.name.isEmpty)
                    Button("Cancel") { recording = nil }.buttonStyle(.ws)
                } }
            } else { Button("Record a macro") { recording = Macro(name: "", steps: []) }.buttonStyle(.ws) }
        }
        Block("Keyboard tools") {
            Row("Typing speed", detail: "Counts presses only, never which key") { HStack { if model.typingOn { Text("\(model.typing.total) presses\(model.typing.average.map { ", \(Int($0)) words a minute" } ?? "")") }; CommandButton("peripherals.toggleTyping", title: model.typingOn ? "Stop" : "Measure") } }
            Row("Shortcut viewer", detail: "Shows combinations on screen. Plain typing never appears.") { CommandButton("peripherals.toggleVisualizer", title: model.visualizerOn ? "Turn off" : "Turn on") }
            Row("Click with the keyboard", detail: "Give this command a shortcut, then use it in any app") { ComboField(title: "Shortcut", value: suite.hotKeys.bindings["peripherals.hints"], allowPlain: false) { c in do { try suite.hotKeys.bind("peripherals.hints", to: c) } catch { suite.notices.post(.error, error.localizedDescription) } } }
        }
    }
    private var rulesButton: some View { CommandButton("peripherals.toggleRules", title: model.tapRunning ? "Turn rules off" : "Turn rules on", style: model.tapRunning ? .secondary : .primary) }

    @ViewBuilder private var mouse: some View {
        if let d = module.mouse {
            Block(d.name, note: "Applies to this mouse only, until restart or unplug") {
                speed("Pointer speed", model.pointer[d.key]) { v in try await module.setSpeed(d, scroll: false, v) }
                speed("Scroll acceleration", model.scroll[d.key]) { v in try await module.setSpeed(d, scroll: true, v) }
            }.task { await module.load(d) }
        } else { EmptyNote("No USB mouse", "Connect a mouse to change its speed. Scroll direction and buttons work below.") }
        Block("Scroll direction", trailing: { rulesButton }) {
            Row("Reverse mouse wheels") { Toggle("Reverse mouse wheels", isOn: .init(get: { module.rules.reverseWheel }, set: { module.rules.reverseWheel = $0 })).toggleStyle(.switch).labelsHidden() }
            Row("Reverse trackpads", detail: "Told apart by how they scroll. Some smooth-scrolling mice count as trackpads.") { Toggle("Reverse trackpads", isOn: .init(get: { module.rules.reverseTrackpad }, set: { module.rules.reverseTrackpad = $0 })).toggleStyle(.switch).labelsHidden() }
        }
        Block("Buttons") {
            ForEach(module.rules.buttons, id: \.self) { b in Row("Button \(b.number + 1)", detail: { switch b.target { case .combo(let c): c.display; case .command(let id): suite.commands.commands[id]?.title ?? id } }()) { remove("button \(b.number + 1)") { module.rules.buttons.removeAll { $0 == b } } } }
            Row("Add a button", detail: "Buttons 3 and up") { HStack {
                Stepper("Button \(button)", value: $button, in: 3...12).fixedSize(); ComboField(title: "Sends", value: buttonCombo, allowPlain: true) { add(.combo($0)) }
                Picker("Or a command", selection: .init(get: { "" }, set: { if !$0.isEmpty { add(.command($0)) } })) { Text("Or a command").tag(""); ForEach(suite.commands.all.filter { $0.inputs.allSatisfy(\.optional) }) { Text($0.title).tag($0.id) } }.labelsHidden().frame(maxWidth: 180)
            } }
        }
    }
    private func add(_ t: InputRules.Target) { module.rules.buttons = module.rules.buttons.filter { $0.number != button - 1 } + [.init(number: button - 1, target: t)] }
    private func speed(_ name: String, _ value: Double?, _ set: @escaping (Double) async throws -> Void) -> some View {
        Row(name, detail: value == nil ? "This mouse does not report it" : nil) { if let value { HStack { Slider(value: .init(get: { value }, set: { v in act { try await set(v) } }), in: 0...3, step: 0.125).frame(width: 220).accessibilityLabel(name); Text(value.formatted(.number.precision(.fractionLength(2)))).frame(width: 40, alignment: .trailing) } } else { Text("Unavailable") } }
    }

    @ViewBuilder private var lighting: some View {
        Label("On-screen design only. Razer keyboards take lighting through an unpublished protocol, so nothing here changes the keyboard.", systemImage: "info.circle").font(.callout).fixedSize(horizontal: false, vertical: true)
        Block("Preview", note: pattern.name) {
            TimelineView(.animation(minimumInterval: 1 / 20, paused: reduceMotion || pattern.effect == .solid)) { t in
                let time = reduceMotion ? 0.3 : t.date.timeIntervalSinceReferenceDate
                KeyboardView(fill: { _, x, y in Color(hex: pattern.color(x: x, y: y, t: time)) })
            }.padding(.vertical, Space.s)
            Row("Effect") { Picker("Effect", selection: $pattern.effect) { ForEach(LightingPattern.Effect.allCases, id: \.self) { Text($0.rawValue) } }.labelsHidden().fixedSize() }
            Row("Colors") { ColorPicker("First color", selection: color(\.a)).labelsHidden(); ColorPicker("Second color", selection: color(\.b)).labelsHidden() }
            Row("Speed") { Slider(value: $pattern.speed, in: 0.05...1).frame(width: 200).accessibilityLabel("Speed") }
            HStack { TextField("Name", text: $pattern.name).textFieldStyle(.roundedBorder).frame(width: 200); Button("Save design") { var p = pattern; p.id = UUID(); module.patterns = module.patterns.filter { $0.name != p.name } + [p] }.buttonStyle(.ws) }
        }
        Block("Designs") { ForEach(module.patterns) { p in Row(p.name, detail: p.effect.rawValue) { HStack { Button("Preview") { pattern = p }.buttonStyle(.ws); remove(p.name) { module.patterns.removeAll { $0.id == p.id } } } } } }
    }
    private func color(_ path: WritableKeyPath<LightingPattern, UInt32>) -> Binding<Color> {
        Binding(get: { Color(hex: pattern[keyPath: path]) }, set: { c in guard let n = NSColor(c).usingColorSpace(.sRGB) else { return }; func b(_ v: CGFloat) -> UInt32 { UInt32((min(max(v, 0), 1) * 255).rounded()) }; pattern[keyPath: path] = b(n.redComponent) << 16 | b(n.greenComponent) << 8 | b(n.blueComponent) })
    }
}

/// Reads controllers only while this section is on screen.
struct ControllerState: Identifiable, Equatable { var id: Int, name: String, battery: String?, pressed: [String], axes: [(String, Float)]
    static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.name == b.name && a.pressed == b.pressed && a.battery == b.battery }
    @MainActor static func read() -> [ControllerState] {
        GCController.controllers().enumerated().map { i, c in
            let p = c.physicalInputProfile
            return .init(id: i, name: c.vendorName ?? "Controller", battery: c.battery.map { batteryText(level: $0.batteryLevel, state: $0.batteryState) } ?? nil,
                         pressed: p.buttons.filter { $0.value.isPressed }.map(\.key).sorted(), axes: p.axes.map { ($0.key, $0.value.value) }.sorted { $0.0 < $1.0 })
        }
    }
    static func batteryText(level: Float, state: GCDeviceBattery.State) -> String? {
        // Controllers that cannot report send zero with an unknown state.
        guard state != .unknown || level > 0 else { return nil }
        return Format.percent(Double(level)) + (state == .charging ? ", charging" : state == .full ? ", full" : "")
    }
}
private struct ControllerSection: View {
    @Environment(Suite.self) private var suite
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1 / 20)) { _ in
            let list = suite.isIsolated ? [] : ControllerState.read()
            if list.isEmpty { EmptyNote("No controller", "Connect one by USB or pair it in Bluetooth settings. Pressed buttons and sticks show here.") }
            ForEach(list) { c in
                Block(c.name) {
                    Row("Battery", value: c.battery, detail: c.battery == nil ? "This controller does not report it" : nil)
                    Row("Pressed", value: c.pressed.isEmpty ? "Nothing" : c.pressed.joined(separator: ", "))
                    ForEach(c.axes, id: \.0) { a in Row(a.0) { HStack { Meter(Double(a.1 + 1) / 2).frame(width: 160); Text(String(format: "%+.2f", a.1)).frame(width: 52, alignment: .trailing) } } }
                }
            }
        }
    }
}
