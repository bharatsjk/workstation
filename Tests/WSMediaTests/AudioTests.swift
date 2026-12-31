import AVFoundation
import SwiftUI
import Testing
@testable import WSCore
@testable import WSMedia

@MainActor func audioRig() -> (WSCore.Suite, AudioModule, SimulatedAudio) {
    let s = WSCore.Suite.testing(modules: [AudioModule.self]), m = s.host.module(AudioModule.self)!; return (s, m, m.backend as! SimulatedAudio)
}
func scratch() -> URL { let u = FileManager.default.temporaryDirectory.appending(path: "wsmedia-\(UUID())"); try! FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u }
/// Stereo sine tones, one frequency per channel.
func writeTone(_ url: URL, left: Double = 1000, right: Double = 1000, seconds: Double = 0.5, amplitude: Float = 0.25) throws {
    let f = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!, n = AVAudioFrameCount(48000 * seconds), b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: n)!; b.frameLength = n
    for (c, hz) in [left, right].enumerated() { for i in 0..<Int(n) { b.floatChannelData![c][i] = amplitude * Float(sin(2 * .pi * hz * Double(i) / 48000)) } }
    try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]).write(from: b)
}
func rms(_ x: ArraySlice<Float>) -> Double { sqrt(x.reduce(0) { $0 + Double($1 * $1) } / Double(max(x.count, 1))) }

@MainActor @Suite struct AudioTests {
    @Test func devicesVolumeAndMicThroughCommands() async {
        let (s, m, b) = audioRig()
        #expect(await s.commands.run("audio.setOutput", inputs: ["device": "headphones"]).succeeded); #expect(b.defaults[.output] == "headset")
        #expect(await s.commands.run("audio.setOutput", inputs: ["device": "MacBook Microphone"]).succeeded == false); #expect(b.defaults[.output] == "headset")
        #expect(await s.commands.run("audio.setVolume", inputs: ["volume": "35"]).succeeded); #expect(b.volumes["headset"] == 0.35)
        // The built-in microphone has no mute switch here, so its level goes to zero and returns.
        #expect(await s.commands.run("audio.toggleMic").message == "Microphone muted"); #expect(b.volumes["mic"] == 0); _ = await s.commands.run("audio.toggleMic"); #expect(b.volumes["mic"] == 0.7)
        try? m.select(b.list[3], .output); #expect(m.volume() == nil); guard case .failed = await s.commands.run("audio.volumeUp") else { Issue.record("changed a device without volume"); return }
        #expect(s.controls.controls["audio.volume"]?.availability().reason != nil)
    }
    @Test func volumeStepsLandOnTheGrid() async {
        #expect(AudioRules.step(0.5, by: 0.05, up: true) == 0.55); #expect(AudioRules.step(0.52, by: 0.05, up: true) == 0.55); #expect(AudioRules.step(0.52, by: 0.05, up: false) == 0.5); #expect(AudioRules.step(0.98, by: 0.1, up: true) == 1); #expect(AudioRules.step(0.01, by: 0.05, up: false) == 0)
        let (s, m, b) = audioRig(); m.stepSize = 0.1; _ = await s.commands.run("audio.volumeUp"); #expect(abs(b.volumes["speakers"]! - 0.6) < 1e-9)
    }
    @Test func automaticSwitchingKeepsManualChoices() {
        let p = ["headset", "hdmi", "speakers"]
        #expect(AudioRules.choose(priority: p, before: ["speakers"], after: ["speakers", "headset"], current: "speakers") == "headset")
        #expect(AudioRules.choose(priority: p, before: ["speakers", "headset"], after: ["speakers", "headset"], current: "speakers") == nil)
        #expect(AudioRules.choose(priority: p, before: ["speakers", "headset"], after: ["speakers"], current: "headset") == "speakers")
        #expect(AudioRules.choose(priority: p, before: ["speakers", "headset"], after: ["speakers", "headset", "hdmi"], current: "headset") == nil)
        #expect(AudioRules.choose(priority: [], before: ["speakers"], after: ["speakers", "x"], current: "speakers") == nil)
        let (_, m, b) = audioRig(); m.setPriority(p, .output); let phones = b.list.remove(at: 2); #expect(b.changed == nil); m.autoSwitch = true; m.devicesChanged(); #expect(b.changed != nil)
        b.list.append(phones); b.changed?(); #expect(b.defaults[.output] == "headset"); m.autoSwitch = false; #expect(b.changed == nil)
    }
    @Test func profilesAndCombinedOutputs() async {
        let (s, m, b) = audioRig()
        _ = await s.commands.run("audio.saveProfile", inputs: ["name": "Desk"]); b.defaults = [.output: "hdmi", .input: "headset"]; b.volumes["speakers"] = 0.1
        #expect(await s.commands.run("audio.applyProfile", inputs: ["name": "desk"]).succeeded); #expect(b.defaults == [.output: "speakers", .input: "mic"]); #expect(b.volumes["speakers"] == 0.5)
        b.list.removeAll { $0.uid == "mic" }; guard case .success(let r) = await s.commands.run("audio.applyProfile", inputs: ["name": "Desk"]) else { Issue.record("failed"); return }; #expect(r.detail?.contains("input") == true)
        guard case .needsConfirmation = await s.commands.run("audio.combineOutputs", inputs: ["devices": "MacBook Speakers, Studio Monitor"]) else { Issue.record("no preview"); return }
        #expect(m.devices.count == 3); #expect(await s.commands.run("audio.combineOutputs", inputs: ["devices": "MacBook Speakers, Studio Monitor"], confirmed: true).succeeded); #expect(m.devices.contains { $0.transport == "Combined" })
        #expect(await s.commands.run("audio.removeCombined", confirmed: true).succeeded); #expect(!m.devices.contains { $0.transport == "Combined" })
    }
    /// Reads the real device list. Changes nothing.
    @Test func realDeviceListIsConsistent() {
        let h = HALAudio(), d = h.devices(); #expect(Set(d.map(\.uid)).count == d.count)
        for dir in [AudioDirection.output, .input] { if let u = h.defaultUID(dir) { #expect(d.contains { $0.uid == u && $0.supports(dir) }) } }
        #expect(throws: (any Error).self) { try h.remove(aggregate: "BuiltInSpeakerDevice") }
    }
    @Test func routingDescriptionsArePrivateAndMuteOnlyWhenRead() {
        let app = AudioApp(id: 42, pid: 1, bundle: "x", name: "X"), d = AppRoute.description(.process(app), own: [7]); #expect(d.isPrivate); #expect(d.muteBehavior == .mutedWhenTapped); #expect(d.processes == [42])
        let all = AppRoute.description(.everything, own: [7]); #expect(all.isExclusive); #expect(all.processes == [7]); #expect(AppRoute.description(.listenOnly, own: []).muteBehavior == .unmuted)
        #expect(AppRoute.aggregate(tap: "t", output: "o", uid: "u")[kAudioAggregateDeviceIsPrivateKey] as? Bool == true)
    }
    /// The audio-thread copy, run on real buffers: tap in, processed sound out, extra channels silent.
    @Test func routedAudioIsScaledIntoTheOutput() {
        let p = SoundProcessor(); p.set(volume: 0.5); let n = 256
        let tap = AudioBufferList.allocate(maximumBuffers: 1), out = AudioBufferList.allocate(maximumBuffers: 1), a = UnsafeMutablePointer<Float>.allocate(capacity: n * 2), b = UnsafeMutablePointer<Float>.allocate(capacity: n * 4)
        defer { free(tap.unsafeMutablePointer); free(out.unsafeMutablePointer); a.deallocate(); b.deallocate() }
        for i in 0..<n { a[i * 2] = 0.8; a[i * 2 + 1] = 0.4 }; for i in 0..<(n * 4) { b[i] = 9 }
        tap[0] = .init(mNumberChannels: 2, mDataByteSize: UInt32(n * 8), mData: a); out[0] = .init(mNumberChannels: 4, mDataByteSize: UInt32(n * 16), mData: b)
        AppRoute.copy(tap.unsafePointer, out.unsafeMutablePointer, p, silent: false)
        #expect([b[0], b[1], b[2], b[3]] == [0.4, 0.2, 0, 0]); #expect(b[n * 4 - 4] == 0.4)
        AppRoute.copy(tap.unsafePointer, out.unsafeMutablePointer, p, silent: true); #expect(b[0] == 0)
    }
    /// Runs a real file through the same tap the player uses and measures the result.
    @Test func equalizerChangesTheRightFrequencies() async throws {
        let dir = scratch(); defer { try? FileManager.default.removeItem(at: dir) }; let u = dir.appending(path: "t.wav"); try writeTone(u, left: 1000, right: 62)
        func levels(_ gains: [Double], balance: Double = 0.5) async throws -> (Double, Double) {
            let asset = AVURLAsset(url: u), t = try await asset.loadTracks(withMediaType: .audio), p = SoundProcessor(); p.set(gains: gains, balance: balance)
            let r = try AVAssetReader(asset: asset), o = AVAssetReaderAudioMixOutput(audioTracks: t, audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVNumberOfChannelsKey: 2, AVSampleRateKey: 48000]); o.audioMix = p.audioMix(for: t[0]); r.add(o); r.startReading()
            var x: [Float] = []; while let s = o.copyNextSampleBuffer() { if let d = s.dataBuffer { x += try d.dataBytes().withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } } }
            let l = Swift.stride(from: 0, to: x.count, by: 2).map { x[$0] }, rr = Swift.stride(from: 1, to: x.count, by: 2).map { x[$0] }; return (rms(l[12000...]), rms(rr[12000...]))
        }
        let flat = try await levels(EQPreset.flat.gains); #expect(abs(flat.0 - 0.1768) < 0.005)
        var g = EQPreset.flat.gains; g[5] = 12; let mid = try await levels(g)
        // Headroom lowers everything by the boost, so 1 kHz stays level and 62 Hz falls 12 dB.
        #expect(abs(20 * log10(mid.0 / flat.0)) < 0.5); #expect(abs(20 * log10(mid.1 / flat.1) + 12) < 0.5)
        let bass = try await levels(EQPreset.builtIn[1].gains); #expect(bass.1 / bass.0 > 1.6)
        let left = try await levels(EQPreset.flat.gains, balance: 0); #expect(left.1 < 0.0001); #expect(abs(left.0 - flat.0) < 0.005)
    }
    @Test func presetsPersist() { let (s, m, _) = audioRig(); m.customPresets = [.init(name: "Mine", gains: .init(repeating: 1, count: 10))]; #expect(s.settings.get("audio.eq", [EQPreset]()).first?.gains.first == 1); #expect(m.presets.last?.name == "Mine"); #expect(EQPreset.builtIn.allSatisfy { $0.gains.count == 10 && $0.gains.allSatisfy { abs($0) <= 12 } }) }
    @Test func spectrumFindsTheTone() {
        func tone(_ hz: Double) -> Int { let l = Spectrum.levels((0..<1024).map { Float(sin(2 * .pi * hz * Double($0) / 48000)) }); return l.indices.max { l[$0] < l[$1] }! }
        #expect(tone(200) < tone(1000)); #expect(tone(1000) < tone(8000)); #expect(Spectrum.levels(.init(repeating: 0, count: 1024)).allSatisfy { $0 == 0 })
    }
    @Test func hiddenVisualizerStopsRendering() async throws {
        let v = Visualizer(), p = SoundProcessor(); v.source = p; v.visible = true; #expect(p.wantsSamples)
        for _ in 0..<100 where v.frames < 3 { try await Task.sleep(for: .milliseconds(20)) }; #expect(v.frames >= 3)
        v.visible = false; let n = v.frames; try await Task.sleep(for: .milliseconds(200)); #expect(v.frames == n); #expect(!v.isRunning); #expect(!p.wantsSamples)
        // A view outside any visible window reports hidden, which is what drives the switch above.
        let probe = OnScreen.Probe(); var seen: [Bool] = []; probe.changed = { seen.append($0) }
        let w = NSWindow(contentRect: .init(x: 0, y: 0, width: 10, height: 10), styleMask: .borderless, backing: .buffered, defer: true); w.isReleasedWhenClosed = false; w.contentView = probe; try await Task.sleep(for: .milliseconds(30)); #expect(seen == [false])
    }
    @Test func disablingAudioReleasesObservers() { let (s, m, b) = audioRig(); m.setViewing(true); #expect(b.changed != nil); let scope = m.scope; s.host.setOn("audio", false); #expect(b.changed == nil); #expect(scope.activeCount == 0) }
}
