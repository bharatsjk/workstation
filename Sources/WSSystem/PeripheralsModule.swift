import AppKit
import GameController
import SwiftUI
import WSCore

@MainActor @Observable final class PeripheralsModel {
    var usb: [USBDevice] = []
    var bluetooth: [BluetoothDevice]?
    var pointer: [String: Double] = [:]
    var scroll: [String: Double] = [:]
    var remaps: [String: [KeyRemap]] = [:]
    var tapRunning = false
    var typing = TypingCounter()
    var typingOn = false
    var visualizerOn = false
    var lastCombo: String?
}

@MainActor
public final class PeripheralsModule: WorkstationModule {
    public static let info = ModuleInfo("peripherals", "Peripherals", group: .system, symbol: "keyboard", summary: "Connected devices, key and button changes, macros and controllers",
                                        background: "Listens for USB devices. Input rules, typing speed and the shortcut viewer run only when you turn them on.")
    public let scope = ModuleScope()
    let suite: Suite, model = PeripheralsModel(), source: DeviceSource, hid: HIDSettings, keys: KeyPoster
    private var tap: InputTap?, typing: UUID?, visualizer: UUID?, visualizerPanel: NSPanel?, clear: UUID?, hints: HintPanel?
    public convenience init(suite: Suite) {
        self.init(suite: suite, source: suite.isIsolated ? SimulatedDevices() : LiveDevices(), hid: suite.isIsolated ? SimulatedHID() : LiveHID(), keys: suite.isIsolated ? SimulatedKeys() : LiveKeys())
    }
    init(suite: Suite, source: DeviceSource, hid: HIDTool, keys: KeyPoster) { self.suite = suite; self.source = source; self.hid = .init(tool: hid); self.keys = keys }

    static let pointerKey = "HIDPointerAcceleration", scrollKey = "HIDMouseScrollAcceleration"
    var rules: InputRules { get { suite.settings.get("peripherals.rules", InputRules()) } set { suite.settings.set("peripherals.rules", newValue); tap?.rules = newValue } }
    var macros: [Macro] { get { suite.settings.get("peripherals.macros", []) } set { suite.settings.set("peripherals.macros", newValue) } }
    var profiles: [String: DeviceProfile] { get { suite.settings.get("peripherals.profiles", [:]) } set { suite.settings.set("peripherals.profiles", newValue) } }
    var patterns: [LightingPattern] { get { suite.settings.get("peripherals.lighting", LightingPattern.starters) } set { suite.settings.set("peripherals.lighting", newValue) } }
    var mouse: USBDevice? { model.usb.first(where: \.isMouse) }

    public func activate() {
        model.usb = source.usb()
        scope.hold(source.watch { [weak self] in self?.devicesChanged() })
        // Resume only with permission already granted. Never prompt at launch.
        if suite.settings.get("peripherals.rulesOn", false), suite.permissions.isGranted(.accessibility) { try? setRules(on: true) }
        if suite.settings.get("peripherals.reapply", false) { for d in model.usb { reapply(d) } }
    }
    public func deactivate() { tap?.stop(); tap = nil; visualizerPanel?.close(); visualizerPanel = nil; hints?.close(); hints = nil }

    func devicesChanged() {
        let old = model.usb, now = source.usb(); guard now != old else { return }
        model.usb = now
        let added = now.filter { d in !old.contains { $0.id == d.id } }, gone = old.filter { d in !now.contains { $0.id == d.id } }
        if suite.settings.get("peripherals.alerts", false) {
            for d in added { suite.notices.post(.info, "\(d.name) connected", alert: true) }
            for d in gone { suite.notices.post(.info, "\(d.name) disconnected", alert: true) }
        }
        if suite.settings.get("peripherals.reapply", false) { added.forEach(reapply) }
    }

    // MARK: Device settings
    func load(_ d: USBDevice) async {
        if d.isMouse { model.pointer[d.key] = try? await hid.speed(d, Self.pointerKey); model.scroll[d.key] = try? await hid.speed(d, Self.scrollKey) }
        if d.isKeyboard { model.remaps[d.key] = try? await hid.remaps(d) }
    }
    private func remember(_ d: USBDevice, _ edit: (inout DeviceProfile) -> Void) { var p = profiles[d.key] ?? DeviceProfile(name: d.name); edit(&p); profiles[d.key] = p }
    func setSpeed(_ d: USBDevice, scroll: Bool, _ v: Double) async throws {
        try await hid.setSpeed(d, scroll ? Self.scrollKey : Self.pointerKey, v)
        if scroll { model.scroll[d.key] = v; remember(d) { $0.scroll = v } } else { model.pointer[d.key] = v; remember(d) { $0.pointer = v } }
    }
    func setRemaps(_ d: USBDevice, _ list: [KeyRemap]) async throws {
        let list = list.filter { $0.from != $0.to }
        guard Set(list.map(\.from)).count == list.count else { throw Problem("A key can only do one thing") }
        try await hid.setRemaps(d, list); model.remaps[d.key] = list; remember(d) { $0.remaps = list }
    }
    private func reapply(_ d: USBDevice) {
        guard let p = profiles[d.key] else { return }
        scope.task { [weak self] in
            guard let self else { return }
            do {
                if let v = p.pointer { try await self.hid.setSpeed(d, Self.pointerKey, v) }
                if let v = p.scroll { try await self.hid.setSpeed(d, Self.scrollKey, v) }
                if !p.remaps.isEmpty { try await self.hid.setRemaps(d, p.remaps) }
            } catch { self.suite.notices.post(.warning, "Settings for \(d.name) were not applied", detail: error.localizedDescription) }
        }
    }

    // MARK: Event features
    func setRules(on: Bool) throws {
        if on {
            let t = tap ?? InputTap { [weak self] id in Task { guard let self else { return }; let r = await self.suite.commands.run(id); if case .needsConfirmation(let p) = r { self.suite.notices.post(.info, p.title, detail: "Open it from the palette to confirm.", command: id) } } }
            t.rules = rules; if !suite.isIsolated { try t.start() }; tap = t
        } else { tap?.stop(); tap = nil }
        model.tapRunning = on; suite.settings.set("peripherals.rulesOn", on)
    }
    func typed(at t: Date) { model.typing.press(at: t) }
    func setTyping(on: Bool) {
        scope.release(typing); typing = nil; model.typingOn = on
        if !on { if let wpm = model.typing.average { suite.history.append("typing.wpm", wpm) }; return }
        model.typing = .init()
        guard !suite.isIsolated else { return }
        // Only the time leaves the closure. The key is not read.
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in if !e.isARepeat { let t = Date.now; MainActor.assumeIsolated { self?.typed(at: t) } } }) { typing = scope.hold { NSEvent.removeMonitor(m) } }
    }
    /// Plain typing never reaches the viewer. `KeyCombo` is nil without Command, Control or Option.
    func show(_ c: KeyCombo?) {
        guard let c else { return }
        model.lastCombo = c.display; scope.release(clear)
        clear = scope.task { [weak self] in try? await Task.sleep(for: .seconds(1.6)); if !Task.isCancelled { self?.model.lastCombo = nil } }
    }
    func setVisualizer(on: Bool) {
        scope.release(visualizer); visualizer = nil; visualizerPanel?.close(); visualizerPanel = nil; model.visualizerOn = on; model.lastCombo = nil
        guard on, !suite.isIsolated else { return }
        let p = FloatingPanel.make(ShortcutBadge(module: self).environment(suite), clickThrough: true)
        if let f = NSScreen.main?.visibleFrame { p.setFrameOrigin(.init(x: f.midX - p.frame.width / 2, y: f.minY + 60)) }
        p.orderFrontRegardless(); visualizerPanel = p
        let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in let c = KeyCombo(event: e); MainActor.assumeIsolated { self?.show(c) } }
        let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in let c = KeyCombo(event: e); MainActor.assumeIsolated { self?.show(c) }; return e }
        visualizer = scope.hold { [global, local].forEach { if let m = $0 { NSEvent.removeMonitor(m) } } }
    }

    // MARK: Commands
    private func toggle(_ id: String, _ title: String, _ subtitle: String, _ symbol: String, _ permission: PermissionKind, _ keywords: [String], _ body: @escaping @MainActor () throws -> String) -> Command {
        Command(id, title, subtitle: subtitle, symbol: symbol, module: "peripherals", keywords: keywords, permissions: [permission], effect: .changesSetting, recovery: "Run it again to turn it off.") { _ in CommandResult(try body()) }
    }
    public var commands: [Command] {
        [Command("peripherals.list", "List connected devices", subtitle: "USB devices, speed and what can be controlled", symbol: "cable.connector", module: "peripherals", keywords: ["usb", "razer", "logitech", "mouse", "keyboard"]) { [self] _ in
             model.usb = source.usb()
             return CommandResult("\(model.usb.count) USB devices", detail: model.usb.map(\.name).joined(separator: ", "), copyable: model.usb.map { "\($0.name)\t\($0.key)\t\($0.speedText ?? "")" }.joined(separator: "\n"))
         },
         toggle("peripherals.toggleRules", "Turn input rules on or off", "Shortcut, button and scroll changes", "arrow.triangle.swap", .accessibility, ["remap", "scroll", "button"]) { [self] in try setRules(on: !model.tapRunning); return model.tapRunning ? "Input rules are on" : "Input rules are off" },
         toggle("peripherals.toggleTyping", "Measure typing speed", "Counts key presses, never which keys", "speedometer", .inputMonitoring, ["wpm"]) { [self] in setTyping(on: !model.typingOn); return model.typingOn ? "Measuring typing speed" : model.typing.average.map { "Average \(Int($0)) words a minute" } ?? "Stopped. Not enough typing to measure." },
         toggle("peripherals.toggleVisualizer", "Show shortcuts on screen", "Shows combinations with Command, Control or Option only", "command.square", .inputMonitoring, ["keycast", "presentation"]) { [self] in setVisualizer(on: !model.visualizerOn); return model.visualizerOn ? "Shortcuts appear at the bottom of the screen" : "Shortcut viewer is off" },
         Command("peripherals.playMacro", "Play a macro", subtitle: "Presses its keys in the front app", symbol: "play", module: "peripherals", keywords: ["record", "keys"], inputs: [CommandInput("name", "Macro")], permissions: [.accessibility], effect: .changesSetting, recovery: "Use Undo in the app that received the keys.",
                 availability: { [self] in macros.isEmpty ? .unavailable("No macro has been recorded") : .available }, preview: { [self] i in
             let m = try macro(i); return CommandPreview("Play “\(m.name)”?", changes: [Change("Keys", to: m.steps.map(\.combo.display).joined(separator: " "), reversible: false)], warning: "The keys go to the app in front.", confirmLabel: "Play")
         }) { [self] i in let m = try macro(i); try await MacroPlayer.play(m, on: keys); return CommandResult("Played “\(m.name)”") },
         Command("peripherals.hints", "Click with the keyboard", subtitle: "Labels every button in the front window. Type a label to press it.", symbol: "character.cursor.ibeam", module: "peripherals", keywords: ["vim", "navigate", "accessibility"], permissions: [.accessibility], effect: .opensInterface) { [self] _ in
             guard !suite.isIsolated else { return CommandResult("Labels shown") }
             guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { throw Problem("Bring another app to the front, then use a shortcut for this command") }
             let pid = app.processIdentifier, targets = await Task.detached { Hints.collect(pid) }.value
             guard !targets.isEmpty else { throw Problem("\(app.localizedName ?? "This app") does not describe its buttons to macOS") }
             hints?.close(); hints = HintPanel(targets); hints?.makeKeyAndOrderFront(nil)
             return CommandResult("\(targets.count) labels shown")
         },
         Command("peripherals.bluetooth", "Connect or disconnect a Bluetooth device", symbol: "wave.3.right", module: "peripherals", keywords: ["headphones", "pair"], inputs: [CommandInput("device", "Device")], effect: .changesSetting, recovery: "Run it again.",
                 availability: { [source] in source.bluetoothReason.map { .unavailable($0) } ?? .available }) { [self] i in
             let list = source.bluetooth(); guard let d = list.first(where: { $0.id == i["device"] || $0.name.caseInsensitiveCompare(i["device"]!) == .orderedSame }) else { throw Problem("No paired device has that name") }
             try source.setBluetooth(d.id, connected: !d.connected); model.bluetooth = source.bluetooth()
             return CommandResult("\(d.name) \(d.connected ? "disconnected" : "connected")")
         }]
    }
    private func macro(_ i: Inputs) throws -> Macro { guard let m = macros.first(where: { $0.name.caseInsensitiveCompare(i["name"] ?? "") == .orderedSame }) else { throw Problem("There is no macro with that name") }; return m }
    public var controls: [SettingControl] {
        func speed(_ id: String, _ label: String, _ key: String, scroll: Bool) -> SettingControl {
            SettingControl(id, label, choices: { [("0.5", "Slow"), ("0.6875", "macOS default"), ("1", "Medium"), ("2", "Fast"), ("3", "Fastest")].filter { !scroll || $0.0 != "0.6875" } }, availability: { [self] in mouse == nil ? .unavailable("No USB mouse is connected") : .available },
                           read: { [self] in guard let m = mouse else { return nil }; return try await hid.speed(m, key).map { "\($0)" } },
                           write: { [self] v in guard let m = mouse, let x = Double(v) else { throw Problem("Speed runs from 0 to 3") }; try await setSpeed(m, scroll: scroll, x) }, matches: SettingControl.near(0.01))
        }
        return [speed("peripheral.pointer.speed", "Mouse pointer speed", Self.pointerKey, scroll: false), speed("peripheral.scroll.speed", "Mouse scroll speed", Self.scrollKey, scroll: true)]
    }
    public var deviceLines: [DeviceLine] {
        model.usb.map { DeviceLine("usb\($0.id)", $0.name, detail: [$0.vendor, $0.speedText].compactMap { $0 }.joined(separator: ", "), control: $0.support ?? "Detected only", symbol: $0.isMouse ? "computermouse" : $0.isKeyboard ? "keyboard" : "cable.connector") }
            + (suite.isIsolated ? [] : GCController.controllers()).map { DeviceLine("gc\(ObjectIdentifier($0).hashValue)", $0.vendorName ?? "Controller", detail: $0.battery.map { "Battery \(Int($0.batteryLevel * 100))%" } ?? "Battery not reported", control: "Input test", symbol: "gamecontroller") }
    }
    public func makeView() -> AnyView { AnyView(PeripheralsPage(module: self)) }
}

/// Labels over the controls of the front window. Any other key or Escape closes it.
final class HintPanel: NSPanel {
    private let targets: [String: Hints.Target]; private var typed = "", tags: [String: NSTextField] = [:]
    init(_ list: [Hints.Target]) {
        targets = Dictionary(uniqueKeysWithValues: zip(Hints.labels(list.count), list))
        let all = NSScreen.screens.map(\.frame).reduce(NSRect.null) { $0.union($1) }, top = NSScreen.screens.first?.frame.maxY ?? 0
        super.init(contentRect: all, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false; backgroundColor = .clear; level = .popUpMenu; isReleasedWhenClosed = false; setFrame(all, display: false)
        for (label, t) in targets {
            let f = NSTextField(labelWithString: label); f.font = .monospacedSystemFont(ofSize: 11, weight: .semibold); f.textColor = NSColor(srgbRed: 0.09, green: 0.07, blue: 0.05, alpha: 1)
            f.backgroundColor = NSColor(srgbRed: 0.95, green: 0.93, blue: 0.89, alpha: 1); f.drawsBackground = true; f.sizeToFit()
            f.setFrameOrigin(.init(x: t.frame.minX - all.minX, y: top - t.frame.minY - all.minY - f.frame.height)); contentView?.addSubview(f); tags[label] = f
        }
    }
    override var canBecomeKey: Bool { true }
    override func resignKey() { super.resignKey(); close() }
    override func keyDown(with e: NSEvent) {
        guard e.keyCode != 53, let c = e.charactersIgnoringModifiers?.uppercased(), !c.isEmpty else { close(); return }
        typed += c
        if let t = targets[typed] { close(); AXUIElementPerformAction(t.element, kAXPressAction as CFString); return }
        var any = false
        for (l, f) in tags { f.isHidden = !l.hasPrefix(typed); any = any || !f.isHidden }
        if !any { close() }
    }
}
