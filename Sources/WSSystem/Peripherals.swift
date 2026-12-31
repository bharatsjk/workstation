import AppKit
import Carbon.HIToolbox
import GameController
import IOBluetooth
import IOKit
import IOKit.usb
import SwiftUI
import WSCore

// MARK: Devices

public struct USBDevice: Identifiable, Equatable, Sendable {
    public var id: UInt64, name: String, vendor: String?, vendorID: Int, productID: Int, speed: Int?
    public var key: String { String(format: "%04x:%04x", vendorID, productID) }
    public var speedText: String? { speed.flatMap { ["1.5 Mb/s", "12 Mb/s", "480 Mb/s", "5 Gb/s", "10 Gb/s", "20 Gb/s"].indices.contains($0) ? ["1.5 Mb/s", "12 Mb/s", "480 Mb/s", "5 Gb/s", "10 Gb/s", "20 Gb/s"][$0] : nil } }
    /// What works without the maker's software. Detection is not control.
    public var support: String? {
        switch key {
        case "1532:0257": "Keys can be remapped. Lighting uses Razer’s unpublished protocol and is not available."
        case "046d:c08b": "Pointer speed, scrolling and buttons work through macOS. DPI steps stay in the mouse."
        default: nil
        }
    }
    public var isMouse: Bool { name.localizedCaseInsensitiveContains("mouse") || name.localizedCaseInsensitiveContains("trackball") }
    public var isKeyboard: Bool { key == "1532:0257" || name.localizedCaseInsensitiveContains("keyboard") }
    static func parse(_ p: [String: Any], id: UInt64) -> USBDevice? {
        func n(_ k: String) -> Int? { (p[k] as? NSNumber)?.intValue }
        guard let v = n("idVendor"), let q = n("idProduct") else { return nil }
        return .init(id: id, name: (p["USB Product Name"] ?? p["kUSBProductString"]) as? String ?? "USB device", vendor: p["USB Vendor Name"] as? String, vendorID: v, productID: q, speed: n("Device Speed"))
    }
}
public struct BluetoothDevice: Identifiable, Equatable, Sendable { public var id: String, name: String, connected: Bool }

/// Key usages from the USB HID keyboard page, in an ANSI 60% layout.
struct Keycap: Identifiable, Hashable { var id: Int { usage }; let label: String, usage: Int; var width = 1.0
    static let rows: [[Keycap]] = {
        func k(_ s: String, _ start: [Int]) -> [Keycap] { zip(s.split(separator: " "), start).map { Keycap(label: String($0), usage: $1) } }
        return [
            [Keycap(label: "esc", usage: 0x29)] + k("1 2 3 4 5 6 7 8 9 0 - =", Array(0x1E...0x27) + [0x2D, 0x2E]) + [Keycap(label: "delete", usage: 0x2A, width: 2)],
            [Keycap(label: "tab", usage: 0x2B, width: 1.5)] + k("Q W E R T Y U I O P [ ]", [0x14, 0x1A, 0x08, 0x15, 0x17, 0x1C, 0x18, 0x0C, 0x12, 0x13, 0x2F, 0x30]) + [Keycap(label: "\\", usage: 0x31, width: 1.5)],
            [Keycap(label: "caps", usage: 0x39, width: 1.75)] + k("A S D F G H J K L ; '", [0x04, 0x16, 0x07, 0x09, 0x0A, 0x0B, 0x0D, 0x0E, 0x0F, 0x33, 0x34]) + [Keycap(label: "return", usage: 0x28, width: 2.25)],
            [Keycap(label: "shift", usage: 0xE1, width: 2.25)] + k("Z X C V B N M , . /", [0x1D, 0x1B, 0x06, 0x19, 0x05, 0x11, 0x10, 0x36, 0x37, 0x38]) + [Keycap(label: "right shift", usage: 0xE5, width: 2.75)],
            [Keycap(label: "control", usage: 0xE0, width: 1.25), Keycap(label: "command", usage: 0xE3, width: 1.25), Keycap(label: "option", usage: 0xE2, width: 1.25), Keycap(label: "space", usage: 0x2C, width: 6.25), Keycap(label: "right option", usage: 0xE6, width: 1.25), Keycap(label: "right command", usage: 0xE7, width: 1.25), Keycap(label: "menu", usage: 0x65, width: 1.25), Keycap(label: "right control", usage: 0xE4, width: 1.25)],
        ]
    }()
    static let extras: [Keycap] = (1...12).map { Keycap(label: "F\($0)", usage: 0x39 + $0) } + [Keycap(label: "home", usage: 0x4A), Keycap(label: "end", usage: 0x4D), Keycap(label: "page up", usage: 0x4B), Keycap(label: "page down", usage: 0x4E), Keycap(label: "forward delete", usage: 0x4C), Keycap(label: "left", usage: 0x50), Keycap(label: "right", usage: 0x4F), Keycap(label: "up", usage: 0x52), Keycap(label: "down", usage: 0x51)]
    static let all = rows.flatMap { $0 } + extras
    static func label(_ usage: Int) -> String { all.first { $0.usage == usage }?.label ?? "Key \(usage)" }
}
struct KeyRemap: Codable, Equatable, Hashable { var from: Int, to: Int }

// MARK: Pointer, scroll and key settings through hidutil

/// Apple's documented tool (TN2450). It changes how macOS reads a device and writes nothing to the device. Settings end at restart or unplug.
protocol HIDTool: Sendable { func run(_ args: [String]) async throws -> String }
struct LiveHID: HIDTool {
    func run(_ args: [String]) async throws -> String { let r = try await Tool.run("/usr/bin/hidutil", args, timeout: 5); if !r.ok { throw Problem("macOS did not accept the device setting") }; return r.out }
}
final class SimulatedHID: HIDTool, @unchecked Sendable {
    private let l = NSLock(); private var calls: [[String]] = [], values = ["HIDPointerAcceleration": "45056", "HIDMouseScrollAcceleration": "20480"], keys = "(null)"
    var log: [[String]] { l.withLock { calls } }
    func run(_ a: [String]) -> String {
        l.withLock {
            calls.append(a); let v = a.last!
            if a.contains("--get") { return "RegistryID  Key                   Value\n100000f98   \(v)   \(v == "UserKeyMapping" ? keys : values[v] ?? "(null)")\n" }
            let o = (try? JSONSerialization.jsonObject(with: Data(v.utf8)) as? [String: Any]) ?? [:]
            for (k, x) in o { if let m = x as? [[String: NSNumber]] { keys = m.isEmpty ? "(\n)" : "(\n" + m.map { "{\nHIDKeyboardModifierMappingDst = \($0["HIDKeyboardModifierMappingDst"]!);\nHIDKeyboardModifierMappingSrc = \($0["HIDKeyboardModifierMappingSrc"]!);\n}" }.joined(separator: ",\n") + "\n)" } else { values[k] = "\(x)" } }
            return ""
        }
    }
}
struct HIDSettings: Sendable {
    let tool: HIDTool
    static func match(_ vendor: Int, _ product: Int) -> String { #"{"VendorID":\#(vendor),"ProductID":\#(product)}"# }
    private static let page = 0x7_0000_0000
    /// 65536 is one step on the System Settings speed scale, which runs from 0 to 3.
    func speed(_ d: USBDevice, _ key: String) async throws -> Double? { Self.number(try await tool.run(["property", "--matching", Self.match(d.vendorID, d.productID), "--get", key])).map { $0 / 65_536 } }
    func setSpeed(_ d: USBDevice, _ key: String, _ v: Double) async throws {
        guard (0...3).contains(v) else { throw Problem("Speed runs from 0 to 3") }
        _ = try await tool.run(["property", "--matching", Self.match(d.vendorID, d.productID), "--set", #"{"\#(key)":\#(Int(v * 65_536))}"#])
    }
    func remaps(_ d: USBDevice) async throws -> [KeyRemap] { Self.remaps(try await tool.run(["property", "--matching", Self.match(d.vendorID, d.productID), "--get", "UserKeyMapping"])) }
    func setRemaps(_ d: USBDevice, _ list: [KeyRemap]) async throws {
        let body = list.map { #"{"HIDKeyboardModifierMappingSrc":\#(Self.page | $0.from),"HIDKeyboardModifierMappingDst":\#(Self.page | $0.to)}"# }.joined(separator: ",")
        _ = try await tool.run(["property", "--matching", Self.match(d.vendorID, d.productID), "--set", #"{"UserKeyMapping":[\#(body)]}"#])
    }
    static func number(_ out: String) -> Double? { out.split(separator: "\n").dropFirst().lazy.compactMap { $0.split(separator: " ").last.flatMap { Double($0) } }.first }
    static func remaps(_ out: String) -> [KeyRemap] {
        var list: [KeyRemap] = []
        for block in out.split(separator: "}") {
            func v(_ k: String) -> Int? { block.firstMatch(of: try! Regex("\(k)\\s*=\\s*(\\d+)", as: (Substring, Substring).self)).flatMap { Int($0.1) }.map { $0 & 0xFFFF } }
            // One device answers once per service. Keep each pair once.
            if let s = v("HIDKeyboardModifierMappingSrc"), let d = v("HIDKeyboardModifierMappingDst"), !list.contains(.init(from: s, to: d)) { list.append(.init(from: s, to: d)) }
        }
        return list
    }
}
struct DeviceProfile: Codable, Equatable { var name: String, pointer: Double? = nil, scroll: Double? = nil, remaps: [KeyRemap] = [] }

// MARK: Event rules

struct InputRules: Codable, Equatable {
    struct Shortcut: Codable, Equatable, Hashable { var from: KeyCombo, to: KeyCombo }
    enum Target: Codable, Equatable, Hashable { case combo(KeyCombo), command(String) }
    struct Button: Codable, Equatable, Hashable { var number: Int, target: Target }
    /// Wheels send steps, trackpads send continuous movement. That is how the two are told apart.
    var reverseWheel = false
    var reverseTrackpad = false
    var shortcuts: [Shortcut] = []
    var buttons: [Button] = []
    var isEmpty: Bool { self == InputRules() }
    /// Option plus these keys, for keyboards without arrows or a function row.
    static let compactLayer: [Shortcut] = {
        let o = UInt32(optionKey)
        let arrows = [(kVK_ANSI_H, kVK_LeftArrow), (kVK_ANSI_J, kVK_DownArrow), (kVK_ANSI_K, kVK_UpArrow), (kVK_ANSI_L, kVK_RightArrow)]
        let row = [(kVK_ANSI_1, kVK_F1), (kVK_ANSI_2, kVK_F2), (kVK_ANSI_3, kVK_F3), (kVK_ANSI_4, kVK_F4), (kVK_ANSI_5, kVK_F5), (kVK_ANSI_6, kVK_F6), (kVK_ANSI_7, kVK_F7), (kVK_ANSI_8, kVK_F8), (kVK_ANSI_9, kVK_F9), (kVK_ANSI_0, kVK_F10), (kVK_ANSI_Minus, kVK_F11), (kVK_ANSI_Equal, kVK_F12)]
        return (arrows + row).map { .init(from: .init(keyCode: UInt32($0.0), modifiers: o), to: .init(keyCode: UInt32($0.1), modifiers: 0)) }
    }()
    enum Outcome: Equatable { case pass, changed, command(String), press(KeyCombo), drop }
    static let marker: Int64 = 0x5753

    /// Edits the event in place. Keeps no record of it.
    func apply(_ type: CGEventType, _ e: CGEvent) -> Outcome {
        guard e.getIntegerValueField(.eventSourceUserData) != Self.marker else { return .pass }
        switch type {
        case .scrollWheel:
            guard e.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 ? reverseTrackpad : reverseWheel else { return .pass }
            // Setting the line delta rewrites the others, so read all of them first.
            for f in [(CGEventField.scrollWheelEventDeltaAxis1, CGEventField.scrollWheelEventPointDeltaAxis1, CGEventField.scrollWheelEventFixedPtDeltaAxis1), (.scrollWheelEventDeltaAxis2, .scrollWheelEventPointDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis2)] {
                let line = e.getIntegerValueField(f.0), point = e.getIntegerValueField(f.1), fixed = e.getDoubleValueField(f.2)
                e.setIntegerValueField(f.0, value: -line); e.setIntegerValueField(f.1, value: -point); e.setDoubleValueField(f.2, value: -fixed)
            }
            return .changed
        case .keyDown, .keyUp:
            let combo = KeyCombo(keyCode: UInt32(e.getIntegerValueField(.keyboardEventKeycode)), modifiers: Self.carbon(e.flags))
            guard let r = shortcuts.first(where: { $0.from == combo }) else { return .pass }
            e.setIntegerValueField(.keyboardEventKeycode, value: Int64(r.to.keyCode))
            e.flags = Self.flags(r.to.modifiers)
            return .changed
        case .otherMouseDown, .otherMouseUp:
            guard let b = buttons.first(where: { $0.number == Int(e.getIntegerValueField(.mouseEventButtonNumber)) }) else { return .pass }
            guard type == .otherMouseDown else { return .drop }
            switch b.target { case .combo(let c): return .press(c); case .command(let id): return .command(id) }
        default: return .pass
        }
    }
    static func carbon(_ f: CGEventFlags) -> UInt32 { (f.contains(.maskCommand) ? UInt32(cmdKey) : 0) | (f.contains(.maskAlternate) ? UInt32(optionKey) : 0) | (f.contains(.maskControl) ? UInt32(controlKey) : 0) | (f.contains(.maskShift) ? UInt32(shiftKey) : 0) }
    static func flags(_ m: UInt32) -> CGEventFlags {
        var f: CGEventFlags = []
        if m & UInt32(cmdKey) != 0 { f.insert(.maskCommand) }; if m & UInt32(optionKey) != 0 { f.insert(.maskAlternate) }; if m & UInt32(controlKey) != 0 { f.insert(.maskControl) }; if m & UInt32(shiftKey) != 0 { f.insert(.maskShift) }
        return f
    }
}

@MainActor final class InputTap {
    var rules = InputRules(); let onCommand: (String) -> Void
    private var port: CFMachPort?, source: CFRunLoopSource?
    init(onCommand: @escaping (String) -> Void) { self.onCommand = onCommand }
    var isRunning: Bool { port != nil }
    func start() throws {
        guard port == nil else { return }
        let mask = [CGEventType.keyDown, .keyUp, .scrollWheel, .otherMouseDown, .otherMouseUp].reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }
        guard let p = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, e, me in
            let tap = Unmanaged<InputTap>.fromOpaque(me!).takeUnretainedValue()
            let keep = MainActor.assumeIsolated { tap.handle(type, e) }
            return keep ? Unmanaged.passUnretained(e) : nil
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { throw Problem("macOS did not allow input rules. Check Accessibility in Privacy & Security.") }
        port = p; source = CFMachPortCreateRunLoopSource(nil, p, 0); CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }
    func stop() { if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }; if let port { CFMachPortInvalidate(port) }; port = nil; source = nil }
    private func handle(_ type: CGEventType, _ e: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { if let port { CGEvent.tapEnable(tap: port, enable: true) }; return true }
        switch rules.apply(type, e) {
        case .pass, .changed: return true
        case .drop: return false
        case .command(let id): let run = onCommand; Task { @MainActor in run(id) }; return false
        case .press(let c): LiveKeys().press(c); return false
        }
    }
}

// MARK: Macros

struct Macro: Codable, Identifiable, Equatable { struct Step: Codable, Equatable { var combo: KeyCombo, delay: Double }
    var id = UUID(); var name: String; var steps: [Step]; static let limit = 200 }
@MainActor protocol KeyPoster { var blocked: Bool { get }; func press(_ c: KeyCombo) }
struct LiveKeys: KeyPoster {
    /// A password field is active somewhere.
    var blocked: Bool { IsSecureEventInputEnabled() }
    func press(_ c: KeyCombo) {
        let s = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] { let e = CGEvent(keyboardEventSource: s, virtualKey: CGKeyCode(c.keyCode), keyDown: down); e?.flags = InputRules.flags(c.modifiers); e?.setIntegerValueField(.eventSourceUserData, value: InputRules.marker); e?.post(tap: .cgSessionEventTap) }
    }
}
@MainActor final class SimulatedKeys: KeyPoster { var blocked = false; var pressed: [KeyCombo] = []; nonisolated init() {}; func press(_ c: KeyCombo) { pressed.append(c) } }
@MainActor enum MacroPlayer {
    static func play(_ m: Macro, on keys: KeyPoster) async throws {
        for s in m.steps.prefix(Macro.limit) {
            try await Task.sleep(for: .seconds(min(max(s.delay, 0.01), 2)))
            if keys.blocked { throw Problem("Stopped, because a password field is active") }
            keys.press(s.combo)
        }
    }
}

// MARK: Typing speed

/// Counts key presses only. It is never told which key was pressed.
struct TypingCounter {
    private var times: [Date] = [], began: Date?, last: Date?; private(set) var total = 0, activeSeconds = 0.0
    mutating func press(at t: Date) {
        total += 1; if let last, t.timeIntervalSince(last) < 3 { activeSeconds += t.timeIntervalSince(last) }
        last = t; times.append(t); times.removeAll { t.timeIntervalSince($0) > 60 }
    }
    /// Five presses count as a word. Pauses over three seconds are left out.
    var average: Double? { activeSeconds >= 10 ? Double(total) / 5 / (activeSeconds / 60) : nil }
}

// MARK: Lighting preview

/// On-screen design only. No keyboard receives it.
struct LightingPattern: Codable, Identifiable, Equatable {
    enum Effect: String, Codable, CaseIterable { case solid = "Solid", breathe = "Breathe", wave = "Wave", ripple = "Ripple" }
    var id = UUID()
    var name: String, effect: Effect, a: UInt32, b: UInt32, speed: Double
    /// Position runs 0...1 across and down the keyboard.
    func color(x: Double, y: Double, t: Double) -> UInt32 {
        let p = t * speed
        let mix: Double = switch effect { case .solid: 0; case .breathe: 0.5 - 0.5 * cos(p * 2 * .pi); case .wave: 0.5 - 0.5 * cos((x - p) * 2 * .pi); case .ripple: 0.5 - 0.5 * cos((hypot(x - 0.5, (y - 0.5) * 0.4) * 2 - p) * 2 * .pi) }
        func ch(_ s: UInt32) -> UInt32 { let u = Double(a >> s & 255), v = Double(b >> s & 255); return UInt32((u + (v - u) * mix).rounded()) << s }
        return ch(16) | ch(8) | ch(0)
    }
    static let starters = [LightingPattern(name: "Ivory", effect: .solid, a: 0xF2EDE3, b: 0xF2EDE3, speed: 0.2), .init(name: "Champagne wave", effect: .wave, a: 0xC6AD82, b: 0x153D32, speed: 0.2), .init(name: "Bordeaux breathe", effect: .breathe, a: 0x57232D, b: 0xF2EDE3, speed: 0.25)]
}

// MARK: Click by keyboard

enum Hints {
    /// Shortest labels of equal length, from the home row.
    static func labels(_ n: Int) -> [String] {
        let keys = Array("ASDFGHJKL"); var out = keys.map(String.init)
        while out.count < n { out = out.flatMap { p in keys.map { p + String($0) } } }
        return Array(out.prefix(n))
    }
    struct Target { let element: AXUIElement, frame: CGRect }
    /// Controls in the front window that can be pressed. Bounded by count and time.
    static func collect(_ pid: pid_t, limit: Int = 250) -> [Target] {
        let app = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(app, 0.5)
        func value(_ e: AXUIElement, _ k: String) -> CFTypeRef? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success ? v : nil }
        guard let w = value(app, kAXFocusedWindowAttribute) else { return [] }
        var queue = [w as! AXUIElement], found: [Target] = [], visited = 0; let end = Date.now.addingTimeInterval(1.5)
        let roles: Set<String> = ["AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXTab", "AXDisclosureTriangle"]
        while !queue.isEmpty, found.count < limit, visited < 4000, Date.now < end {
            let e = queue.removeFirst(); visited += 1
            if let r = value(e, kAXRoleAttribute) as? String, roles.contains(r), let p = value(e, kAXPositionAttribute), let s = value(e, kAXSizeAttribute) {
                var o = CGPoint.zero, z = CGSize.zero; AXValueGetValue(p as! AXValue, .cgPoint, &o); AXValueGetValue(s as! AXValue, .cgSize, &z)
                if z.width > 3, z.height > 3 { found.append(.init(element: e, frame: .init(origin: o, size: z))) }
            }
            if let c = value(e, kAXChildrenAttribute) as? [AXUIElement] { queue += c }
        }
        return found
    }
}

// MARK: Sources

@MainActor protocol DeviceSource: AnyObject {
    func usb() -> [USBDevice]
    /// Calls back on every USB arrival or removal. Returns the release.
    func watch(_ changed: @escaping @MainActor () -> Void) -> () -> Void
    var bluetoothReason: String? { get }
    func bluetooth() -> [BluetoothDevice]
    func setBluetooth(_ id: String, connected: Bool) throws
}
final class LiveDevices: DeviceSource {
    static let keys = ["USB Product Name", "kUSBProductString", "USB Vendor Name", "idVendor", "idProduct", "Device Speed"]
    func usb() -> [USBDevice] {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }; var out: [USBDevice] = []
        while case let s = IOIteratorNext(it), s != 0 { var id: UInt64 = 0; IORegistryEntryGetRegistryEntryID(s, &id); if let d = USBDevice.parse(Registry.read(s, Self.keys), id: id) { out.append(d) }; IOObjectRelease(s) }
        return out.sorted { $0.name < $1.name }
    }
    private final class Box { let f: @MainActor () -> Void; init(_ f: @escaping @MainActor () -> Void) { self.f = f } }
    func watch(_ changed: @escaping @MainActor () -> Void) -> () -> Void {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return {} }
        IONotificationPortSetDispatchQueue(port, .main)
        let box = Unmanaged.passRetained(Box(changed)); var iterators: [io_iterator_t] = []
        let callback: IOServiceMatchingCallback = { ref, it in
            while case let s = IOIteratorNext(it), s != 0 { IOObjectRelease(s) }
            let b = Unmanaged<Box>.fromOpaque(ref!).takeUnretainedValue(); MainActor.assumeIsolated { b.f() }
        }
        for kind in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var it: io_iterator_t = 0
            if IOServiceAddMatchingNotification(port, kind, IOServiceMatching("IOUSBHostDevice"), callback, box.toOpaque(), &it) == KERN_SUCCESS {
                // Draining arms the notification.
                while case let s = IOIteratorNext(it), s != 0 { IOObjectRelease(s) }; iterators.append(it)
            }
        }
        return { iterators.forEach { IOObjectRelease($0) }; IONotificationPortDestroy(port); DispatchQueue.main.async { box.release() } }
    }
    var bluetoothReason: String? {
        // Without this text macOS ends any app that touches Bluetooth.
        if Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") == nil { return "This build does not declare Bluetooth use" }
        return nil
    }
    private var paired: [IOBluetoothDevice] { bluetoothReason == nil ? (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? [] : [] }
    func bluetooth() -> [BluetoothDevice] { paired.map { .init(id: $0.addressString, name: $0.nameOrAddress ?? "Bluetooth device", connected: $0.isConnected()) }.sorted { $0.name < $1.name } }
    func setBluetooth(_ id: String, connected: Bool) throws {
        guard let d = paired.first(where: { $0.addressString == id }) else { throw Problem("That device is no longer paired") }
        guard (connected ? d.openConnection() : d.closeConnection()) == kIOReturnSuccess else { throw Problem("\(d.nameOrAddress ?? "The device") did not \(connected ? "connect" : "disconnect")") }
    }
}
final class SimulatedDevices: DeviceSource {
    var list = [USBDevice(id: 1, name: "Compact Keyboard", vendor: "Example", vendorID: 0x1209, productID: 0x0001, speed: 1), .init(id: 2, name: "Wired Mouse", vendor: "Example", vendorID: 0x1209, productID: 0x0002, speed: 1), .init(id: 3, name: "External SSD", vendor: "Example", vendorID: 0x1209, productID: 0x0003, speed: 4)]
    var blue = [BluetoothDevice(id: "00-00", name: "Example headphones", connected: false)], changed: (@MainActor () -> Void)?
    func usb() -> [USBDevice] { list }
    func watch(_ c: @escaping @MainActor () -> Void) -> () -> Void { changed = c; return { [weak self] in self?.changed = nil } }
    var bluetoothReason: String? { nil }
    func bluetooth() -> [BluetoothDevice] { blue }
    func setBluetooth(_ id: String, connected: Bool) throws { guard let i = blue.firstIndex(where: { $0.id == id }) else { throw Problem("That device is no longer paired") }; blue[i].connected = connected }
}
