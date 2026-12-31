import AppKit
import CoreAudio
import WSCore

/// Reroutes one app, or everything but Workstation, through a private process tap (public API, macOS 14.4 and later).
/// While it runs, the app's own output is muted and our processed copy plays on the chosen device. `stop` removes every object.
final class AppRoute: Identifiable, @unchecked Sendable {
    enum Purpose { case process(AudioApp), everything, listenOnly }
    let id = UUID(), name: String, output: String, processor = SoundProcessor()
    private var tap = AudioObjectID(0), device = AudioObjectID(0), proc: AudioDeviceIOProcID?
    private let purpose: Purpose
    init(_ purpose: Purpose, name: String, output: String) { self.purpose = purpose; self.name = name; self.output = output }

    /// Built separately so tests can check it without creating a tap.
    static func description(_ p: Purpose, own: [AudioObjectID]) -> CATapDescription {
        let d = switch p { case .process(let a): CATapDescription(stereoMixdownOfProcesses: [a.id]); case .everything, .listenOnly: CATapDescription(stereoGlobalTapButExcludeProcesses: own) }
        d.name = "Workstation"; d.isPrivate = true
        if case .listenOnly = p { d.muteBehavior = .unmuted } else { d.muteBehavior = .mutedWhenTapped }
        return d
    }
    static func aggregate(tap: String, output: String, uid: String) -> [String: Any] {
        [kAudioAggregateDeviceNameKey: "Workstation routing", kAudioAggregateDeviceUIDKey: uid, kAudioAggregateDeviceMainSubDeviceKey: output, kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceTapAutoStartKey: true,
         kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: output]], kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tap, kAudioSubTapDriftCompensationKey: true]]]
    }
    func start() throws {
        let own = HALAudio.array(HALAudio.system, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self).filter { HALAudio.value($0, kAudioProcessPropertyPID, kAudioObjectPropertyScopeGlobal, 0, pid_t(0)) == getpid() }
        let d = Self.description(purpose, own: own)
        guard AudioHardwareCreateProcessTap(d, &tap) == noErr, tap != 0 else { stop(); throw Problem("macOS did not allow reading that app’s sound. Check System Settings, Privacy & Security, Screen & System Audio Recording.") }
        guard AudioHardwareCreateAggregateDevice(Self.aggregate(tap: d.uuid.uuidString, output: output, uid: "app.workstation.route." + id.uuidString) as CFDictionary, &device) == noErr else { stop(); throw Problem("macOS could not open the routing device") }
        if let r = HALAudio.value(device, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, 0, Float64(0)) { processor.set(rate: r) }
        let p = processor; var silent = false; if case .listenOnly = purpose { silent = true }
        let s = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { [silent] _, input, _, output, _ in Self.copy(input, output, p, silent: silent) }
        guard s == noErr, AudioDeviceStart(device, proc) == noErr else { stop(); throw Problem("macOS could not start the routing device") }
    }
    /// The tap is the last input buffer. Any microphone on the output device comes before it.
    static func copy(_ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>, _ p: SoundProcessor, silent: Bool) {
        let i = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)), o = UnsafeMutableAudioBufferListPointer(output)
        for b in o { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
        guard let src = i.last, let s = src.mData?.assumingMemoryBound(to: Float.self), src.mNumberChannels > 0 else { return }
        let n = Int(src.mNumberChannels), frames = Int(src.mDataByteSize) / 4 / n
        p.render(s, n > 1 ? s + 1 : s, stride: n, frames: frames)
        guard !silent else { return }
        var channel = 0
        for b in o { guard let d = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let c = Int(b.mNumberChannels), f = min(frames, Int(b.mDataByteSize) / 4 / max(c, 1))
            for k in 0..<c where channel + k < 2 { for j in 0..<f { d[j * c + k] = s[j * n + min(channel + k, n - 1)] } }
            channel += c
        }
    }
    func stop() {
        if let proc { AudioDeviceStop(device, proc); AudioDeviceDestroyIOProcID(device, proc) }; proc = nil
        if device != 0 { AudioHardwareDestroyAggregateDevice(device); device = 0 }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
    }
    deinit { stop() }
}
