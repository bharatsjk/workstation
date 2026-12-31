import AppKit
import AudioToolbox
import CoreAudio
import Foundation
import WSCore

struct AudioDevice: Identifiable, Equatable, Sendable {
    var id: String { uid }
    var uid: String, name: String, transport: String, inputs: Int, outputs: Int
    var isBluetooth: Bool { transport == "Bluetooth" }
    func supports(_ d: AudioDirection) -> Bool { d == .output ? outputs > 0 : inputs > 0 }
}
enum AudioDirection: String, Codable, Sendable { case output, input
    var scope: AudioObjectPropertyScope { self == .output ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeInput }
}
struct AudioApp: Identifiable, Equatable, Sendable { var id: AudioObjectID, pid: pid_t, bundle: String, name: String }

@MainActor protocol AudioBackend: AnyObject {
    func devices() -> [AudioDevice]
    func defaultUID(_ d: AudioDirection) -> String?
    func setDefault(_ uid: String, _ d: AudioDirection) throws
    /// Nil when the device has no such control.
    func volume(_ uid: String, _ d: AudioDirection) -> Double?
    func setVolume(_ uid: String, _ d: AudioDirection, _ v: Double) throws
    func muted(_ uid: String, _ d: AudioDirection) -> Bool?
    func setMuted(_ uid: String, _ d: AudioDirection, _ on: Bool) throws
    /// 0 is left, 0.5 center, 1 right.
    func balance(_ uid: String) -> Double?
    func setBalance(_ uid: String, _ v: Double) throws
    /// Apps playing sound right now.
    func apps() -> [AudioApp]
    func createMultiOutput(_ name: String, _ uids: [String]) throws -> String
    func remove(aggregate uid: String) throws
    /// Returns the call that stops observing.
    func observe(_ changed: @escaping @MainActor () -> Void) -> () -> Void
}

/// Public Core Audio only.
@MainActor final class HALAudio: AudioBackend {
    typealias Selector = AudioObjectPropertySelector
    nonisolated static let system = AudioObjectID(kAudioObjectSystemObject)
    nonisolated static func address(_ s: Selector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress { .init(mSelector: s, mScope: scope, mElement: element) }
    nonisolated static func array<T>(_ o: AudioObjectID, _ s: Selector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, of: T.Type) -> [T] {
        var a = address(s, scope), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(o, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let n = Int(size) / MemoryLayout<T>.stride
        return [T](unsafeUninitializedCapacity: n) { b, count in count = AudioObjectGetPropertyData(o, &a, 0, nil, &size, b.baseAddress!) == noErr ? Int(size) / MemoryLayout<T>.stride : 0 }
    }
    nonisolated static func value<T>(_ o: AudioObjectID, _ s: Selector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ e: AudioObjectPropertyElement = kAudioObjectPropertyElementMain, _ initial: T) -> T? {
        var a = address(s, scope, e), v = initial, size = UInt32(MemoryLayout<T>.size)
        guard AudioObjectHasProperty(o, &a) else { return nil }
        return withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(o, &a, 0, nil, &size, $0) } == noErr ? v : nil
    }
    nonisolated static func string(_ o: AudioObjectID, _ s: Selector) -> String? {
        var a = address(s), size = UInt32(MemoryLayout<CFString?>.size), v: Unmanaged<CFString>?
        guard AudioObjectHasProperty(o, &a), withUnsafeMutablePointer(to: &v, { AudioObjectGetPropertyData(o, &a, 0, nil, &size, $0) }) == noErr else { return nil }
        return v?.takeRetainedValue() as String?
    }
    private func set<T: BitwiseCopyable>(_ o: AudioObjectID, _ s: Selector, _ scope: AudioObjectPropertyScope, _ v: T, _ what: String) throws {
        var a = Self.address(s, scope), v = v, can: DarwinBoolean = false
        guard AudioObjectHasProperty(o, &a), AudioObjectIsPropertySettable(o, &a, &can) == noErr, can.boolValue else { throw Problem("This device does not offer \(what)") }
        guard AudioObjectSetPropertyData(o, &a, 0, nil, UInt32(MemoryLayout<T>.size), &v) == noErr else { throw Problem("The device refused the \(what) change") }
    }
    static func id(_ uid: String) -> AudioObjectID? { array(system, kAudioHardwarePropertyDevices, of: AudioObjectID.self).first { string($0, kAudioDevicePropertyDeviceUID) == uid } }
    private func need(_ uid: String) throws -> AudioObjectID { guard let i = Self.id(uid) else { throw Problem("That audio device is not connected") }; return i }

    func devices() -> [AudioDevice] {
        Self.array(Self.system, kAudioHardwarePropertyDevices, of: AudioObjectID.self).compactMap { id in
            guard let uid = Self.string(id, kAudioDevicePropertyDeviceUID), Self.value(id, kAudioDevicePropertyIsHidden, .init(kAudioObjectPropertyScopeGlobal), 0, UInt32(0)) != 1 else { return nil }
            return .init(uid: uid, name: Self.string(id, kAudioObjectPropertyName) ?? "Audio device", transport: Self.transport(Self.value(id, kAudioDevicePropertyTransportType, .init(kAudioObjectPropertyScopeGlobal), 0, UInt32(0)) ?? 0), inputs: channels(id, .input), outputs: channels(id, .output))
        }.filter { $0.inputs + $0.outputs > 0 }
    }
    private func channels(_ id: AudioObjectID, _ d: AudioDirection) -> Int {
        var a = Self.address(kAudioDevicePropertyStreamConfiguration, d.scope), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16); defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }
    nonisolated static func transport(_ t: UInt32) -> String {
        switch t {
        case kAudioDeviceTransportTypeBuiltIn: "Built-in"; case kAudioDeviceTransportTypeUSB: "USB"; case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: "Bluetooth"
        case kAudioDeviceTransportTypeHDMI: "HDMI"; case kAudioDeviceTransportTypeDisplayPort: "DisplayPort"; case kAudioDeviceTransportTypeAirPlay: "AirPlay"
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate: "Combined"; case kAudioDeviceTransportTypeVirtual: "Virtual"; case kAudioDeviceTransportTypeThunderbolt: "Thunderbolt"
        default: "Other"
        }
    }
    func defaultUID(_ d: AudioDirection) -> String? {
        Self.value(Self.system, d == .output ? kAudioHardwarePropertyDefaultOutputDevice : kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, 0, AudioObjectID(0)).flatMap { Self.string($0, kAudioDevicePropertyDeviceUID) }
    }
    func setDefault(_ uid: String, _ d: AudioDirection) throws {
        try set(Self.system, d == .output ? kAudioHardwarePropertyDefaultOutputDevice : kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, need(uid), "default device")
    }
    func volume(_ uid: String, _ d: AudioDirection) -> Double? { Self.id(uid).flatMap { Self.value($0, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, d.scope, 0, Float32(0)) }.map(Double.init) }
    func setVolume(_ uid: String, _ d: AudioDirection, _ v: Double) throws { try set(need(uid), kAudioHardwareServiceDeviceProperty_VirtualMainVolume, d.scope, Float32(min(max(v, 0), 1)), "volume") }
    func muted(_ uid: String, _ d: AudioDirection) -> Bool? { Self.id(uid).flatMap { Self.value($0, kAudioDevicePropertyMute, d.scope, 0, UInt32(0)) }.map { $0 != 0 } }
    func setMuted(_ uid: String, _ d: AudioDirection, _ on: Bool) throws { try set(need(uid), kAudioDevicePropertyMute, d.scope, UInt32(on ? 1 : 0), "mute") }
    func balance(_ uid: String) -> Double? { Self.id(uid).flatMap { Self.value($0, kAudioHardwareServiceDeviceProperty_VirtualMainBalance, kAudioObjectPropertyScopeOutput, 0, Float32(0)) }.map(Double.init) }
    func setBalance(_ uid: String, _ v: Double) throws { try set(need(uid), kAudioHardwareServiceDeviceProperty_VirtualMainBalance, kAudioObjectPropertyScopeOutput, Float32(min(max(v, 0), 1)), "balance") }
    func apps() -> [AudioApp] {
        Self.array(Self.system, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self).compactMap { p in
            guard Self.value(p, kAudioProcessPropertyIsRunningOutput, kAudioObjectPropertyScopeGlobal, 0, UInt32(0)) == 1, let pid = Self.value(p, kAudioProcessPropertyPID, kAudioObjectPropertyScopeGlobal, 0, pid_t(0)), pid != getpid() else { return nil }
            let bundle = Self.string(p, kAudioProcessPropertyBundleID) ?? "", running = NSRunningApplication(processIdentifier: pid)
            return .init(id: p, pid: pid, bundle: bundle, name: running?.localizedName ?? bundle.split(separator: ".").last.map(String.init) ?? "Process \(pid)")
        }
    }
    nonisolated static func multiOutput(_ name: String, uid: String, _ uids: [String]) -> [String: Any] {
        [kAudioAggregateDeviceNameKey: name, kAudioAggregateDeviceUIDKey: uid, kAudioAggregateDeviceMainSubDeviceKey: uids[0], kAudioAggregateDeviceIsStackedKey: 1,
         kAudioAggregateDeviceSubDeviceListKey: uids.enumerated().map { [kAudioSubDeviceUIDKey: $1, kAudioSubDeviceDriftCompensationKey: $0 == 0 ? 0 : 1] as [String: Any] }]
    }
    func createMultiOutput(_ name: String, _ uids: [String]) throws -> String {
        var id = AudioObjectID(0); let uid = "app.workstation.multi." + UUID().uuidString
        guard AudioHardwareCreateAggregateDevice(Self.multiOutput(name, uid: uid, uids) as CFDictionary, &id) == noErr else { throw Problem("macOS could not combine those outputs") }
        return uid
    }
    func remove(aggregate uid: String) throws {
        guard uid.hasPrefix("app.workstation.") else { throw Problem("Workstation did not create that device") }
        guard AudioHardwareDestroyAggregateDevice(try need(uid)) == noErr else { throw Problem("macOS could not remove the combined output") }
    }
    func observe(_ changed: @escaping @MainActor () -> Void) -> () -> Void {
        let block: AudioObjectPropertyListenerBlock = { _, _ in MainActor.assumeIsolated { changed() } }
        var watched: [(AudioObjectID, AudioObjectPropertyAddress)] = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyProcessObjectList].map { (Self.system, Self.address($0)) }
        if let out = defaultUID(.output).flatMap(Self.id) { watched += [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyMute].map { (out, Self.address($0, kAudioObjectPropertyScopeOutput)) } }
        for (o, a) in watched { var a = a; if AudioObjectHasProperty(o, &a) { AudioObjectAddPropertyListenerBlock(o, &a, .main, block) } }
        return { for (o, a) in watched { var a = a; AudioObjectRemovePropertyListenerBlock(o, &a, .main, block) } }
    }
}

/// Pretend devices for tests and demo data.
@MainActor final class SimulatedAudio: AudioBackend {
    var list: [AudioDevice] = [.init(uid: "speakers", name: "MacBook Speakers", transport: "Built-in", inputs: 0, outputs: 2), .init(uid: "mic", name: "MacBook Microphone", transport: "Built-in", inputs: 1, outputs: 0),
                               .init(uid: "headset", name: "Wireless Headphones", transport: "Bluetooth", inputs: 1, outputs: 2), .init(uid: "hdmi", name: "Studio Monitor", transport: "HDMI", inputs: 0, outputs: 2)]
    var defaults: [AudioDirection: String] = [.output: "speakers", .input: "mic"], volumes = ["speakers": 0.5, "headset": 0.4, "mic": 0.7], mutes = ["speakers": false, "headset": false], balances = ["speakers": 0.5]
    var playing: [AudioApp] = [.init(id: 90, pid: 900, bundle: "demo.music", name: "Music player"), .init(id: 91, pid: 901, bundle: "demo.browser", name: "Browser")]
    var changed: (@MainActor () -> Void)?
    func devices() -> [AudioDevice] { list }
    func defaultUID(_ d: AudioDirection) -> String? { defaults[d] }
    private func need(_ uid: String) throws { guard list.contains(where: { $0.uid == uid }) else { throw Problem("That audio device is not connected") } }
    func setDefault(_ uid: String, _ d: AudioDirection) throws { try need(uid); defaults[d] = uid }
    func volume(_ uid: String, _ d: AudioDirection) -> Double? { volumes[uid] }
    func setVolume(_ uid: String, _ d: AudioDirection, _ v: Double) throws { guard volumes[uid] != nil else { throw Problem("This device does not offer volume") }; volumes[uid] = min(max(v, 0), 1) }
    func muted(_ uid: String, _ d: AudioDirection) -> Bool? { mutes[uid] }
    func setMuted(_ uid: String, _ d: AudioDirection, _ on: Bool) throws { guard mutes[uid] != nil else { throw Problem("This device does not offer mute") }; mutes[uid] = on }
    func balance(_ uid: String) -> Double? { balances[uid] }
    func setBalance(_ uid: String, _ v: Double) throws { guard balances[uid] != nil else { throw Problem("This device does not offer balance") }; balances[uid] = v }
    func apps() -> [AudioApp] { playing }
    func createMultiOutput(_ name: String, _ uids: [String]) throws -> String { try uids.forEach(need); list.append(.init(uid: "app.workstation.multi.1", name: name, transport: "Combined", inputs: 0, outputs: 2)); return "app.workstation.multi.1" }
    func remove(aggregate uid: String) throws { try need(uid); list.removeAll { $0.uid == uid } }
    func observe(_ f: @escaping @MainActor () -> Void) -> () -> Void { changed = f; return { [weak self] in self?.changed = nil } }
}
