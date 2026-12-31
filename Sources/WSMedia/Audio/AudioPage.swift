import SwiftUI
import WSCore

struct AudioPage: View {
    @Environment(\.theme) private var theme
    @Environment(Suite.self) private var suite
    @Bindable var module: AudioModule
    enum Tab: String, CaseIterable { case devices = "Devices", apps = "Apps", equalizer = "Equalizer", automatic = "Profiles" }
    @State private var tab: Tab
    @State private var name = ""
    @State private var gains = EQPreset.flat.gains
    @State private var preset = "Flat"
    init(module: AudioModule, tab: Tab = .devices) { self.module = module; _tab = State(initialValue: tab) }

    var body: some View {
        Page("Audio", subtitle: module.current(.output).map { "Playing on \($0.name)" } ?? "No output device") {
            CommandButton("audio.toggleMic", title: "Mute microphone")
        } content: {
            Picker("Section", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
            switch tab { case .devices: devices; case .apps: apps; case .equalizer: equalizer; case .automatic: automatic }
        }.onAppear { module.setViewing(true) }.onDisappear { module.setViewing(false) }
    }
    private func attempt(_ f: () throws -> Void) { do { try f() } catch { suite.notices.post(.error, error.localizedDescription) } }

    @ViewBuilder private var devices: some View {
        Block("Output") {
            deviceList(.output)
            if let v = module.volume() {
                Row("Volume") { Slider(value: .init(get: { v }, set: { x in attempt { try module.setVolume(x) } }), in: 0...1).frame(width: 220).accessibilityLabel("Volume"); Text(Format.percent(v)).frame(width: 44, alignment: .trailing)
                    CommandButton("audio.toggleMute", title: module.muted() == true ? "Unmute" : "Mute") }
            } else { Row("Volume", value: nil, detail: "This output sets its own volume") }
            if let b = module.balance { Row("Balance") { Text("L").foregroundStyle(theme.inkSoft); Slider(value: .init(get: { b }, set: { x in attempt { try module.setBalance(x) } }), in: 0...1).frame(width: 220).accessibilityLabel("Balance"); Text("R").foregroundStyle(theme.inkSoft); CommandButton("audio.centerBalance", title: "Center") } }
            Row("Step for volume commands") { Picker("Step", selection: $module.stepSize) { ForEach([0.01, 0.02, 0.05, 0.1], id: \.self) { Text(Format.percent($0)).tag($0) } }.labelsHidden().fixedSize() }
        }
        Block("Input") {
            deviceList(.input)
            if let v = module.volume(.input) { Row("Input level") { Slider(value: .init(get: { v }, set: { x in attempt { try module.setVolume(x, .input) } }), in: 0...1).frame(width: 220).accessibilityLabel("Input level"); Text(Format.percent(v)).frame(width: 44, alignment: .trailing) } }
            Row("Microphone", detail: module.mic.recording != nil ? "Recording \(module.mic.recording!.lastPathComponent)" : module.mic.isRunning ? "Listening for the meter only" : "Off. macOS shows an orange dot while it is on") {
                if let l = module.mic.level { Meter(l).frame(width: 120); Toggle("Hear yourself", isOn: .init(get: { module.mic.listening }, set: { module.mic.listening = $0 })).toggleStyle(.checkbox).help("Use headphones to avoid feedback") }
                CommandButton("audio.meter", title: module.mic.isRunning ? "Stop meter" : "Check level"); CommandButton("audio.record", title: module.mic.recording == nil ? "Record" : "Stop recording")
            }
        }
        Block("Combined output", note: "Play on two devices at once") {
            HStack { CommandButton("audio.combineOutputs", title: "Combine outputs…"); CommandButton("audio.removeCombined", title: "Remove") }
            Row("Bluetooth", detail: "Connect a paired device by name") { CommandButton("audio.bluetooth", title: "Connect…"); Button("Bluetooth settings") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings")!) }.buttonStyle(.ws).disabled(suite.isIsolated) }
        }
    }
    @ViewBuilder private func deviceList(_ d: AudioDirection) -> some View {
        let list = module.devices.filter { $0.supports(d) }, now = module.current(d)?.uid
        if list.isEmpty { EmptyNote("No \(d.rawValue) device", "Connect one and it appears here.") }
        ForEach(list) { x in Row(x.name, detail: x.transport, symbol: d == .input ? "mic" : x.isBluetooth ? "headphones" : "hifispeaker") {
            if x.uid == now { Tag("In use", symbol: "checkmark", strong: true) } else { CommandButton(d == .output ? "audio.setOutput" : "audio.setInput", title: "Use", inputs: ["device": x.uid]) }
        } }
    }
    @ViewBuilder private var apps: some View {
        Block("Playing now") {
            if module.apps.isEmpty { EmptyNote("Nothing is playing", "Apps appear here while they make sound.") }
            ForEach(module.apps) { a in Row(a.name, symbol: "app") { CommandButton("audio.routeApp", title: "Set volume or output…", inputs: ["app": a.name, "volume": "100"]) } }
        }
        Block("Routing") {
            if module.routes.isEmpty { EmptyNote("No app is routed", "Routing reads one app’s sound with macOS process taps, applies your volume and equalizer, and plays it on the output you choose. macOS asks for System Audio Recording first.") }
            ForEach(module.routes) { r in RouteRow(module: module, route: r) }
            if !module.routes.isEmpty { VisualizerView(model: module.visualizer).frame(height: 56); CommandButton("audio.stopRouting") }
        }
    }
    @ViewBuilder private var equalizer: some View {
        Block("Equalizer") {
            Picker("Preset", selection: $preset) { ForEach(module.presets) { Text($0.name).tag($0.name) } }.fixedSize().onChange(of: preset) { _, n in if let p = module.presets.first(where: { $0.name == n }) { gains = p.gains; push() } }
        } content: {
            HStack(alignment: .top, spacing: 0) { ForEach(0..<10, id: \.self) { i in
                VStack(spacing: 6) {
                    Text(gains[i].formatted(.number.precision(.fractionLength(0)).sign(strategy: .always(includingZero: false)))).font(.caption.monospacedDigit())
                    Slider(value: $gains[i], in: -12...12).labelsHidden().frame(width: 130).rotationEffect(.degrees(-90)).frame(width: 24, height: 134).accessibilityLabel("\(Int(EQPreset.bands[i])) hertz").onChange(of: gains[i]) { push() }
                    Text(EQPreset.bands[i] >= 1000 ? "\(Int(EQPreset.bands[i] / 1000))k" : "\(Int(EQPreset.bands[i]))").font(.caption).foregroundStyle(theme.inkSoft)
                }.frame(maxWidth: .infinity)
            } }.padding(.vertical, Space.s)
            HStack {
                TextField("Preset name", text: $name).textFieldStyle(.roundedBorder).frame(maxWidth: 200)
                Button("Save preset") { module.customPresets.removeAll { $0.name == name }; module.customPresets.append(.init(name: name, gains: gains)); preset = name; name = "" }.buttonStyle(.ws).disabled(name.isEmpty || EQPreset.builtIn.contains { $0.name == name })
                Button("Delete preset") { module.customPresets.removeAll { $0.name == preset }; preset = "Flat" }.buttonStyle(.ws).disabled(!module.customPresets.contains { $0.name == preset })
            }
            Row("Apply to all sound", detail: "Uses a process tap. The built-in player has its own equalizer choice on the Media page and needs no permission") { CommandButton("audio.systemEQ", title: "Start…", inputs: ["preset": preset]); CommandButton("audio.stopRouting", title: "Stop") }
        }
    }
    private func push() { module.routes.forEach { $0.processor.set(gains: gains) } }
    @ViewBuilder private var automatic: some View {
        Block("Profiles", note: "Output, input and volume together") {
            HStack { TextField("Name, for example Calls", text: $name).textFieldStyle(.roundedBorder).frame(maxWidth: 260); CommandButton("audio.saveProfile", title: "Save current setup", inputs: ["name": name]) { if $0.succeeded { name = "" } } }
            if module.profiles.isEmpty { EmptyNote("No profiles yet", "Choose your devices, then save them under a name.") }
            ForEach(module.profiles) { p in Row(p.name, detail: [p.output, p.input].compactMap { $0 }.map(module.name).joined(separator: " · ")) {
                CommandButton("audio.applyProfile", title: "Apply", inputs: ["name": p.name]); Button { module.profiles.removeAll { $0.name == p.name } } label: { Image(systemName: "trash") }.buttonStyle(.plain).help("Delete profile").accessibilityLabel("Delete \(p.name)")
            } }
        }
        Block("Switch automatically", note: "When a device connects or disconnects") {
            Row("Use the highest device in this list", detail: "Your manual choice stays until devices change again") { Toggle("Automatic switching", isOn: $module.autoSwitch).labelsHidden().toggleStyle(.switch) }
            ForEach([AudioDirection.output, .input], id: \.self) { d in
                Text(d == .output ? "Output order" : "Input order").font(.caption).foregroundStyle(theme.inkSoft).padding(.top, 4)
                let saved = module.priority(d), all = saved + module.devices.filter { $0.supports(d) && !saved.contains($0.uid) }.map(\.uid)
                ForEach(Array(all.enumerated()), id: \.element) { i, u in Row("\(i + 1). \(module.name(u))") { Button { var p = all; p.swapAt(i, i - 1); module.setPriority(p, d) } label: { Image(systemName: "chevron.up") }.buttonStyle(.plain).disabled(i == 0).help("Move up").accessibilityLabel("Move \(module.name(u)) up") } }
            }
        }
    }
}
private struct RouteRow: View {
    let module: AudioModule, route: AppRoute
    @State private var volume = 1.0
    var body: some View {
        Row(route.name, detail: "Playing on \(module.name(route.output))", symbol: "arrow.triangle.branch") {
            Slider(value: $volume, in: 0...1).frame(width: 160).accessibilityLabel("\(route.name) volume").onChange(of: volume) { route.processor.set(volume: volume) }
            Text(Format.percent(volume)).frame(width: 44, alignment: .trailing)
            Button("Stop") { module.stopRoute(route) }.buttonStyle(.ws)
        }.onAppear { volume = route.processor.volume }
    }
}
