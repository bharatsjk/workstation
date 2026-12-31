import AppKit
import IOBluetooth
import SwiftUI
import WSCore

struct AudioProfile: Codable, Equatable, Identifiable, Sendable { var id: String { name }; var name: String, output: String?, input: String?, volume: Double? }

enum AudioRules {
    /// Follows the priority list only when devices come or go, so a manual choice stays until then.
    static func choose(priority: [String], before: Set<String>, after: Set<String>, current: String?) -> String? {
        guard before != after else { return nil }
        let arrived = after.subtracting(before)
        func rank(_ u: String?) -> Int { u.flatMap { priority.firstIndex(of: $0) } ?? .max }
        if let current, after.contains(current), before.contains(current) { return priority.first { arrived.contains($0) && rank($0) < rank(current) } }
        let best = priority.first(where: after.contains); return best == current ? nil : best
    }
    static func step(_ v: Double, by s: Double, up: Bool) -> Double {
        // Snap to the step grid so repeated presses land on round values.
        let k = v / s, near = k.rounded(), n = abs(k - near) < 0.02 ? near + (up ? 1 : -1) : up ? k.rounded(.up) : k.rounded(.down)
        return min(max(n * s, 0), 1)
    }
}

@MainActor @Observable
final class AudioModule: WorkstationModule {
    static let info = ModuleInfo("audio", "Audio", group: .media, symbol: "speaker.wave.2", summary: "Switch devices, set levels and route sound per app", background: "Nothing, unless you turn on automatic switching or start routing")
    @ObservationIgnored let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    @ObservationIgnored var backend: AudioBackend
    let mic = MicSession(), visualizer = Visualizer()
    private(set) var devices: [AudioDevice] = []
    private(set) var apps: [AudioApp] = []
    private(set) var routes: [AppRoute] = []
    private(set) var revision = 0
    @ObservationIgnored private var hold: UUID?
    @ObservationIgnored private var viewing = false
    @ObservationIgnored private var watched: String?
    @ObservationIgnored private var known: [AudioDirection: Set<String>] = [:]
    @ObservationIgnored private var savedMic: Double?

    init(suite: Suite) { self.suite = suite; backend = suite.isIsolated ? SimulatedAudio() : HALAudio() }
    var stepSize: Double { get { suite.settings.get("audio.step", 0.05) } set { suite.settings.set("audio.step", newValue) } }
    var autoSwitch: Bool { get { suite.settings.get("audio.auto", false) } set { suite.settings.set("audio.auto", newValue); watch() } }
    func priority(_ d: AudioDirection) -> [String] { suite.settings.get("audio.priority." + d.rawValue, []) }
    func setPriority(_ p: [String], _ d: AudioDirection) { suite.settings.set("audio.priority." + d.rawValue, p) }
    var profiles: [AudioProfile] { get { suite.settings.get("audio.profiles", []) } set { suite.settings.set("audio.profiles", newValue) } }
    var customPresets: [EQPreset] { get { suite.settings.get("audio.eq", []) } set { suite.settings.set("audio.eq", newValue) } }
    var presets: [EQPreset] { EQPreset.builtIn + customPresets }
    var recordings: URL { (suite.isIsolated ? suite.dataDirectory : URL.musicDirectory).appending(path: "Workstation Recordings") }

    func activate() { refresh(); watch() }
    func deactivate() { stopRoutes(); mic.stop(); visualizer.visible = false }
    func setViewing(_ on: Bool) { viewing = on; if on { refresh() } else if !(mic.recording != nil) { mic.stop() }; watch() }
    /// Listens for device changes only while the page is open or automatic switching is on. No polling.
    private func watch() {
        scope.release(hold); hold = nil
        guard viewing || autoSwitch else { return }
        watched = backend.defaultUID(.output); hold = scope.hold(backend.observe { [weak self] in self?.devicesChanged() })
    }
    func refresh() {
        devices = backend.devices(); if viewing || suite.isIsolated { apps = backend.apps() }; revision += 1
        for d in [AudioDirection.output, .input] where known[d] == nil { known[d] = uids(d) }
    }
    private func uids(_ d: AudioDirection) -> Set<String> { Set(devices.filter { $0.supports(d) }.map(\.uid)) }
    func devicesChanged() {
        refresh()
        for d in [AudioDirection.output, .input] {
            let before = known[d] ?? [], after = uids(d); known[d] = after
            guard autoSwitch, let to = AudioRules.choose(priority: priority(d), before: before, after: after, current: backend.defaultUID(d)) else { continue }
            do { try backend.setDefault(to, d); revision += 1; suite.notices.post(.info, "\(d == .output ? "Output" : "Input") switched to \(name(to))") } catch { suite.notices.post(.error, error.localizedDescription) }
        }
        // Volume and mute are observed per device, so follow the default output.
        if hold != nil, backend.defaultUID(.output) != watched { watch() }
        // A route plays on a device that may have gone.
        for r in routes where !after(r.output) { r.stop(); routes.removeAll { $0.id == r.id }; suite.notices.post(.warning, "\(r.name) routing stopped because its output was disconnected") }
    }
    private func after(_ uid: String) -> Bool { devices.contains { $0.uid == uid } }

    // MARK: State
    func current(_ d: AudioDirection) -> AudioDevice? { _ = revision; let u = backend.defaultUID(d); return devices.first { $0.uid == u } }
    func name(_ uid: String?) -> String { devices.first { $0.uid == uid }?.name ?? "Disconnected device" }
    func volume(_ d: AudioDirection = .output) -> Double? { _ = revision; return backend.defaultUID(d).flatMap { backend.volume($0, d) } }
    func muted(_ d: AudioDirection = .output) -> Bool? { _ = revision; return backend.defaultUID(d).flatMap { backend.muted($0, d) } }
    var balance: Double? { _ = revision; return backend.defaultUID(.output).flatMap(backend.balance) }
    private func uid(_ d: AudioDirection) throws -> String { guard let u = backend.defaultUID(d) else { throw Problem("No \(d.rawValue) device is connected") }; return u }
    func setVolume(_ v: Double, _ d: AudioDirection = .output) throws { try backend.setVolume(uid(d), d, v); revision += 1 }
    func setMuted(_ on: Bool, _ d: AudioDirection = .output) throws { try backend.setMuted(uid(d), d, on); revision += 1 }
    func setBalance(_ v: Double) throws { try backend.setBalance(uid(.output), v); revision += 1 }
    func find(_ name: String, _ d: AudioDirection) throws -> AudioDevice {
        let c = backend.devices().filter { $0.supports(d) }
        if let e = c.first(where: { $0.uid == name || $0.name == name }) { return e }
        guard let b = c.map({ ($0, Fuzzy.score(name, $0.name)) }).max(by: { $0.1 < $1.1 }), b.1 > 0.5 else { throw Problem("No \(d.rawValue) is named “\(name)”. Connected: \(c.map(\.name).joined(separator: ", "))") }
        return b.0
    }
    func select(_ x: AudioDevice, _ d: AudioDirection) throws { try backend.setDefault(x.uid, d); refresh() }
    /// Devices without a mute switch get their input level set to zero and back.
    func toggleMic() throws -> Bool {
        let u = try uid(.input)
        if let m = backend.muted(u, .input), (try? backend.setMuted(u, .input, !m)) != nil { revision += 1; return !m }
        guard let v = backend.volume(u, .input) else { throw Problem("\(name(u)) offers neither mute nor level control") }
        if v > 0 { savedMic = v; try backend.setVolume(u, .input, 0) } else { try backend.setVolume(u, .input, savedMic ?? 0.7) }
        revision += 1; return v > 0
    }
    func apply(_ p: AudioProfile) throws -> CommandResult {
        let here = Set(backend.devices().map(\.uid)); var missing: [String] = []
        if let o = p.output { if here.contains(o) { try backend.setDefault(o, .output); if let v = p.volume { try? backend.setVolume(o, .output, v) } } else { missing.append("output") } }
        if let i = p.input { if here.contains(i) { try backend.setDefault(i, .input) } else { missing.append("input") } }
        refresh()
        if missing.count == [p.output, p.input].compactMap({ $0 }).count { throw Problem("None of the devices in \(p.name) are connected") }
        return .init("\(p.name) applied", detail: missing.isEmpty ? nil : "The saved \(missing.joined(separator: " and ")) is not connected and was left alone.")
    }
    func startRoute(_ p: AppRoute.Purpose, name: String, output: String, volume: Double, gains: [Double]) throws {
        routes.filter { $0.name == name }.forEach { $0.stop() }; routes.removeAll { $0.name == name }
        let r = AppRoute(p, name: name, output: output); r.processor.set(gains: gains, volume: volume); try r.start(); routes.append(r); visualizer.source = r.processor
    }
    func stopRoute(_ r: AppRoute) { r.stop(); routes.removeAll { $0.id == r.id }; visualizer.source = routes.last?.processor }
    func stopRoutes() { routes.forEach { $0.stop() }; routes = []; visualizer.source = nil }

    // MARK: Registry
    private var live: Availability { suite.isIsolated ? .unavailable("Not available with demo data") : .available }
    var commands: [Command] {
        func c(_ id: String, _ title: String, _ sub: String, _ symbol: String, inputs: [CommandInput] = [], keywords: [String] = [], permissions: [PermissionKind] = [], effect: SideEffect = .changesSetting, recovery: String? = nil,
               availability: @escaping @MainActor () -> Availability = { .available }, preview: (@MainActor (Inputs) async throws -> CommandPreview)? = nil, _ run: @escaping @MainActor (Inputs) async throws -> CommandResult) -> Command {
            Command("audio." + id, title, subtitle: sub, symbol: symbol, module: "audio", keywords: ["sound", "audio"] + keywords, inputs: inputs, permissions: permissions, effect: effect, recovery: recovery, availability: availability, preview: preview, run: run)
        }
        func percent(_ s: String?) throws -> Double { guard let v = Tiling.fraction(s ?? "") else { throw Problem("Use a percentage from 0 to 100") }; return v }
        func bump(_ up: Bool) throws -> CommandResult { guard let v = volume() else { throw Problem("\(current(.output)?.name ?? "This output") sets its own volume") }; let n = AudioRules.step(v, by: stepSize, up: up); try setVolume(n); return .init("Volume \(Format.percent(n))") }
        return [
            c("setOutput", "Switch sound output", "Choose where sound plays", "hifispeaker", inputs: [.init("device", "Output", placeholder: "Headphones")], recovery: "Switch back to the previous device") { let d = try self.find($0["device"]!, .output); try self.select(d, .output); return .init("Output is \(d.name)") },
            c("setInput", "Switch sound input", "Choose the microphone", "mic", inputs: [.init("device", "Input", placeholder: "Microphone")], recovery: "Switch back to the previous device") { let d = try self.find($0["device"]!, .input); try self.select(d, .input); return .init("Input is \(d.name)") },
            c("volumeUp", "Volume up", "One step", "speaker.plus", recovery: "Volume down") { _ in try bump(true) },
            c("volumeDown", "Volume down", "One step", "speaker.minus", recovery: "Volume up") { _ in try bump(false) },
            c("setVolume", "Set volume", "Exact percentage", "speaker.wave.2", inputs: [.init("volume", "Volume", kind: .number, placeholder: "40")], recovery: "Set it back") { let v = try percent($0["volume"]); try self.setVolume(v); return .init("Volume \(Format.percent(v))") },
            c("toggleMute", "Mute or unmute sound", "The current output", "speaker.slash", recovery: "Run it again") { _ in guard let m = self.muted() else { throw Problem("This output has no mute control") }; try self.setMuted(!m); return .init(m ? "Sound on" : "Sound muted") },
            c("toggleMic", "Mute or unmute microphone", "Works everywhere once you give it a shortcut", "mic.slash", keywords: ["input"], recovery: "Run it again") { _ in .init(try self.toggleMic() ? "Microphone muted" : "Microphone on") },
            c("centerBalance", "Center sound balance", "Equal left and right", "slider.horizontal.3", recovery: "Move the balance slider on the Audio page") { _ in try self.setBalance(0.5); return .init("Balance centered") },
            c("saveProfile", "Save audio profile", "Remember output, input and volume", "square.and.arrow.down", inputs: [.init("name", "Name", placeholder: "Calls")], effect: .writesFiles, recovery: "Delete it on the Audio page") { i in
                let p = AudioProfile(name: i["name"]!, output: self.backend.defaultUID(.output), input: self.backend.defaultUID(.input), volume: self.volume()); self.profiles.removeAll { $0.name == p.name }; self.profiles.append(p); return .init("Saved \(p.name)")
            },
            c("applyProfile", "Apply audio profile", "Switch both devices at once", "person.wave.2", inputs: [.init("name", "Profile")], recovery: "Apply another profile", availability: { self.profiles.isEmpty ? .unavailable("Save a profile first") : .available }) { i in
                guard let p = self.profiles.first(where: { $0.name.localizedCaseInsensitiveCompare(i["name"]!) == .orderedSame }) else { throw Problem("No profile is named “\(i["name"]!)”") }; return try self.apply(p)
            },
            c("combineOutputs", "Play on several outputs", "Creates a combined device", "hifispeaker.2", inputs: [.init("devices", "Outputs, separated by commas")], keywords: ["multi output", "aggregate"], recovery: "Remove combined output", preview: { i in
                let d = try self.pick(i["devices"]!); return .init("Create a combined output?", changes: [.init("New output device", to: d.map(\.name).joined(separator: " + "))], warning: "It appears in every app until you remove it. macOS cannot change its volume as one device.", confirmLabel: "Create")
            }) { i in let d = try self.pick(i["devices"]!); _ = try self.backend.createMultiOutput("Workstation: " + d.map(\.name).joined(separator: " + "), d.map(\.uid)); self.refresh(); return .init("Combined output created", detail: "Choose it as the output to use it.") },
            c("removeCombined", "Remove combined output", "Only devices made by Workstation", "minus.circle", recovery: "Create it again", availability: { self.devices.contains { $0.uid.hasPrefix("app.workstation.") } ? .available : .unavailable("Workstation has not created a combined output") }, preview: { _ in .init("Remove the combined output?", changes: self.ours.map { .init($0.name, to: "Removed") }, confirmLabel: "Remove") }) { _ in for d in self.ours { try self.backend.remove(aggregate: d.uid) }; self.refresh(); return .init("Combined output removed") },
            c("routeApp", "Set app volume or output", "Affects one app while routing runs", "app.connected.to.app.below.fill", inputs: [.init("app", "App"), .init("volume", "Volume", kind: .number, placeholder: "60"), .init("device", "Output", placeholder: "Current output", optional: true), .init("preset", "Equalizer preset", placeholder: "Flat", optional: true)], keywords: ["per-app", "mixer"], recovery: "Stop sound routing", availability: { self.live }, preview: { i in
                let app = try self.app(i["app"]!), out = try (i["device"] ?? "").isEmpty ? self.current(.output) : self.find(i["device"]!, .output)
                return .init("Route \(app.name)?", changes: [.init("Plays through", to: "\(out?.name ?? "current output") at \(Format.percent(try percent(i["volume"])))")], warning: "macOS asks for System Audio Recording the first time. Workstation processes the sound live and stores none of it.", confirmLabel: "Start routing")
            }) { i in
                let app = try self.app(i["app"]!), out = try (i["device"] ?? "").isEmpty ? self.uid(.output) : self.find(i["device"]!, .output).uid
                try self.startRoute(.process(app), name: app.name, output: out, volume: percent(i["volume"]), gains: self.gains(i["preset"])); return .init("\(app.name) is routed to \(self.name(out))")
            },
            c("systemEQ", "Equalize all sound", "Everything but Workstation", "slider.vertical.3", inputs: [.init("preset", "Preset", placeholder: "Bass")], keywords: ["equalizer"], recovery: "Stop sound routing", availability: { self.live }, preview: { i in .init("Equalize all sound?", changes: [.init("Preset", to: i["preset"]!)], warning: "macOS asks for System Audio Recording the first time. Workstation processes the sound live and stores none of it.", confirmLabel: "Start") }) { i in
                let g = try self.gains(i["preset"]); try self.startRoute(.everything, name: "All sound", output: self.uid(.output), volume: 1, gains: g); return .init("Equalizer on")
            },
            c("stopRouting", "Stop sound routing", "Return every app to normal output", "stop.circle", availability: { self.routes.isEmpty ? .unavailable("Nothing is being routed") : .available }) { _ in let n = self.routes.count; self.stopRoutes(); return .init("Stopped \(n) route\(n == 1 ? "" : "s")") },
            c("record", "Start or stop audio recording", "Records the current microphone to a file", "record.circle", keywords: ["voice memo"], permissions: [.microphone], effect: .writesFiles, recovery: "Move the file to the Trash", availability: { self.live }) { _ in
                if self.mic.recording != nil { let u = try await self.mic.stopRecording(); if !self.viewing { self.mic.stop() }; return .init("Saved \(u.lastPathComponent)", detail: u.deletingLastPathComponent().path, copyable: u.path) }
                try FileManager.default.createDirectory(at: self.recordings, withIntermediateDirectories: true)
                try self.mic.start(device: self.backend.defaultUID(.input)); let u = Naming.unique(self.recordings.appending(path: Naming.expand("Recording {date} {time}") + ".m4a")); try self.mic.record(to: u); return .init("Recording", detail: "Run the command again to stop.")
            },
            c("meter", "Check microphone level", "Shows the live level on the Audio page", "waveform", permissions: [.microphone], effect: .none, availability: { self.live }) { _ in if self.mic.isRunning, self.mic.recording == nil { self.mic.stop(); return .init("Level meter off") }; try self.mic.start(device: self.backend.defaultUID(.input)); return .init("Level meter on") },
            c("bluetooth", "Connect or disconnect Bluetooth audio", "Paired headphones and speakers", "headphones", inputs: [.init("device", "Device")], keywords: ["airpods"], recovery: "Run it again", availability: {
                if case .unavailable(let r) = self.live { return .unavailable(r) }
                return Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") != nil ? .available : .unavailable("This build does not declare Bluetooth use. Use Bluetooth settings instead") }) { i in
                let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []).filter { $0.deviceClassMajor == 4 }
                guard let d = paired.max(by: { Fuzzy.score(i["device"]!, $0.name ?? "") < Fuzzy.score(i["device"]!, $1.name ?? "") }), Fuzzy.score(i["device"]!, d.name ?? "") > 0.4 else { throw Problem("No paired audio device matches “\(i["device"]!)”") }
                let on = d.isConnected(), name = d.name ?? "Device"
                let r = await Task.detached { [d] in on ? d.closeConnection() : d.openConnection() }.value
                guard r == kIOReturnSuccess else { throw Problem("\(name) did not respond") }; return .init("\(name) \(on ? "disconnected" : "connected")")
            },
        ]
    }
    private var ours: [AudioDevice] { devices.filter { $0.uid.hasPrefix("app.workstation.") } }
    private func pick(_ s: String) throws -> [AudioDevice] {
        let d = try s.split(separator: ",").map { try find($0.trimmingCharacters(in: .whitespaces), .output) }
        guard Set(d.map(\.uid)).count >= 2 else { throw Problem("Name at least two different outputs, separated by commas") }; return d
    }
    private func app(_ n: String) throws -> AudioApp { guard let a = backend.apps().first(where: { $0.name.localizedCaseInsensitiveContains(n) }) else { throw Problem("\(n) is not playing sound right now") }; return a }
    private func gains(_ n: String?) throws -> [Double] { guard let n, !n.isEmpty else { return EQPreset.flat.gains }; guard let p = presets.first(where: { $0.name.localizedCaseInsensitiveCompare(n) == .orderedSame }) else { throw Problem("No preset is named “\(n)”. Try \(presets.map(\.name).joined(separator: ", "))") }; return p.gains }

    var controls: [SettingControl] {
        func device(_ d: AudioDirection) -> SettingControl {
            .init("audio." + d.rawValue, d == .output ? "Sound output" : "Sound input", choices: { self.backend.devices().filter { $0.supports(d) }.map { ($0.uid, $0.name) } },
                  read: { self.backend.defaultUID(d) }, write: { try self.backend.setDefault($0, d); self.refresh() })
        }
        return [device(.output), device(.input),
            .init("audio.volume", "Volume", choices: { [("0.00", "Silent"), ("0.25", "25%"), ("0.50", "50%"), ("0.75", "75%"), ("1.00", "100%")] }, availability: { self.volume() == nil ? .unavailable("This output sets its own volume") : .available },
                  read: { self.volume().map { String(format: "%.2f", $0) } }, write: { guard let v = Double($0) else { throw Problem("Not a volume") }; try self.setVolume(v) }, matches: SettingControl.near(0.03)),
            .init("audio.mute", "Sound mute", choices: { [("on", "Muted"), ("off", "Sound on")] }, availability: { self.muted() == nil ? .unavailable("This output has no mute control") : .available },
                  read: { self.muted().map { $0 ? "on" : "off" } }, write: { try self.setMuted($0 == "on") })]
    }
    func search(_ query: String) async -> [SearchHit] {
        backend.devices().flatMap { d in [AudioDirection.output, .input].filter(d.supports).compactMap { dir in
            let s = Fuzzy.score(query, d.name); guard s > 0 else { return nil }
            return SearchHit(id: "audio.\(dir.rawValue).\(d.uid)", title: d.name, subtitle: dir == .output ? "Use as sound output" : "Use as sound input", symbol: dir == .output ? "hifispeaker" : "mic", group: "Audio devices", score: s * 0.9, command: dir == .output ? "audio.setOutput" : "audio.setInput", inputs: ["device": d.uid])
        } }
    }
    var deviceLines: [DeviceLine] {
        let out = current(.output)?.uid, mic = current(.input)?.uid
        return devices.map { d in DeviceLine(d.uid, d.name, detail: [d.transport, d.uid == out ? "current output" : nil, d.uid == mic ? "current input" : nil].compactMap { $0 }.joined(separator: ", "), control: d.supports(.output) ? "Switch and volume" : "Switch and level", symbol: d.supports(.output) ? "hifispeaker" : "mic") }
    }
    func makeView() -> AnyView { AnyView(AudioPage(module: self)) }
}
