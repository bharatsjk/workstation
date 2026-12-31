import Accelerate
import AVFoundation
import MediaToolbox
import os

struct EQPreset: Codable, Equatable, Identifiable, Sendable {
    var id: String { name }
    var name: String, gains: [Double]
    static let bands: [Double] = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static let flat = EQPreset(name: "Flat", gains: .init(repeating: 0, count: 10))
    static let builtIn: [EQPreset] = [flat,
        .init(name: "Bass", gains: [6, 5, 4, 2, 0, 0, 0, 0, 0, 0]), .init(name: "Voice", gains: [-8, -6, -3, 0, 2, 4, 4, 2, 0, -2]),
        .init(name: "Bright", gains: [0, 0, 0, 0, 0, 1, 2, 4, 5, 5]), .init(name: "Late night", gains: [-10, -8, -5, -2, 0, 2, 2, 0, -2, -4])]
}

/// Equalizer, gain and balance for one stereo stream. Used by the player and by app routing. `render` is safe on an audio thread.
final class SoundProcessor: @unchecked Sendable {
    struct Coefficients { var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0 }
    private struct Shared { var gains = EQPreset.flat.gains, volume = 1.0, balance = 0.5, rate = 48000.0, dirty = true }
    private let shared = OSAllocatedUnfairLock(initialState: Shared())
    // Audio thread only.
    private var filters = [Coefficients](repeating: .init(), count: 10), state = [Double](repeating: 0, count: 40), left: Float = 1, right: Float = 1, active = false
    /// Newest mono samples for the visualizer.
    private let ring = OSAllocatedUnfairLock(initialState: (samples: [Float](repeating: 0, count: SoundProcessor.window), next: 0))
    static let window = 1024
    var wantsSamples = false

    func set(gains: [Double]? = nil, volume: Double? = nil, balance: Double? = nil, rate: Double? = nil) {
        shared.withLock { if let gains, gains.count == 10 { $0.gains = gains.map { min(max($0, -12), 12) } }; if let volume { $0.volume = min(max(volume, 0), 1) }; if let balance { $0.balance = min(max(balance, 0), 1) }; if let rate, rate > 0 { $0.rate = rate }; $0.dirty = true }
    }
    var volume: Double { shared.withLock { $0.volume } }
    /// Audio EQ Cookbook peaking filter.
    static func peaking(_ f: Double, gain: Double, rate: Double, q: Double = 1.41) -> Coefficients {
        guard gain != 0, f < rate / 2 else { return .init() }
        let a = pow(10, gain / 40), w = 2 * .pi * f / rate, alpha = sin(w) / (2 * q), a0 = 1 + alpha / a
        return .init(b0: (1 + alpha * a) / a0, b1: -2 * cos(w) / a0, b2: (1 - alpha * a) / a0, a1: -2 * cos(w) / a0, a2: (1 - alpha / a) / a0)
    }
    private func update() {
        shared.withLockIfAvailable { s in
            guard s.dirty else { return }; s.dirty = false
            for i in 0..<10 { filters[i] = Self.peaking(EQPreset.bands[i], gain: s.gains[i], rate: s.rate) }
            active = s.gains.contains { $0 != 0 }
            // Headroom: boosts lower everything else instead of clipping.
            let k = s.volume * pow(10, -max(0, s.gains.max() ?? 0) / 20)
            left = Float(k * min(1, 2 * (1 - s.balance))); right = Float(k * min(1, 2 * s.balance))
        }
    }
    /// `stride` is 2 for interleaved stereo. Pass the same pointer twice for mono.
    func render(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, stride n: Int, frames: Int) {
        update()
        let mono = l == r
        for c in 0..<(mono ? 1 : 2) {
            let p = c == 0 ? l : r, g = mono ? max(left, right) : c == 0 ? left : right
            for i in 0..<frames {
                var x = Double(p[i * n])
                if active { for b in 0..<10 {
                    let f = filters[b], k = c * 20 + b * 2, y = f.b0 * x + state[k]
                    state[k] = f.b1 * x - f.a1 * y + state[k + 1]; state[k + 1] = f.b2 * x - f.a2 * y; x = y
                } }
                p[i * n] = min(max(Float(x) * g, -1), 1)
            }
        }
        guard wantsSamples else { return }
        ring.withLockIfAvailableUnchecked { b in for i in 0..<frames { b.samples[b.next] = (l[i * n] + r[i * n]) / 2; b.next = (b.next + 1) % Self.window } }
    }
    func latest() -> [Float] { ring.withLock { Array($0.samples[$0.next...] + $0.samples[..<$0.next]) } }

    /// Lets AVPlayer and AVAssetReader run through this processor.
    func audioMix(for track: AVAssetTrack) -> AVAudioMix? {
        var c = MTAudioProcessingTapCallbacks(version: kMTAudioProcessingTapCallbacksVersion_0, clientInfo: Unmanaged.passRetained(self).toOpaque(),
            init: { _, info, out in out.pointee = info }, finalize: { Unmanaged<SoundProcessor>.fromOpaque(MTAudioProcessingTapGetStorage($0)).release() },
            prepare: { tap, _, f in Unmanaged<SoundProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().set(rate: f.pointee.mSampleRate) }, unprepare: nil,
            process: { tap, frames, _, list, outFrames, flags in
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, list, flags, nil, outFrames) == noErr else { return }
                Unmanaged<SoundProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().render(UnsafeMutableAudioBufferListPointer(list), frames: outFrames.pointee)
            })
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(nil, &c, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr, let tap else { return nil }
        let p = AVMutableAudioMixInputParameters(track: track); p.audioTapProcessor = tap
        let mix = AVMutableAudioMix(); mix.inputParameters = [p]; return mix
    }
    func render(_ b: UnsafeMutableAudioBufferListPointer, frames: Int) {
        guard let a = b.first?.mData?.assumingMemoryBound(to: Float.self), frames > 0 else { return }
        if b[0].mNumberChannels >= 2 { render(a, a + 1, stride: Int(b[0].mNumberChannels), frames: frames) }
        else if b.count > 1, let r = b[1].mData?.assumingMemoryBound(to: Float.self) { render(a, r, stride: 1, frames: frames) }
        else { render(a, a, stride: 1, frames: frames) }
    }
}

enum Spectrum {
    private static let n = SoundProcessor.window
    private static let setup = vDSP.FFT(log2n: 10, radix: .radix2, ofType: DSPSplitComplex.self)!
    private static let hann = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: n, isHalfWindow: false)
    /// Log-spaced levels from 0 to 1, covering 40 Hz to 16 kHz over a 60 dB range.
    static func levels(_ samples: [Float], rate: Double = 48000, bars: Int = 24) -> [Double] {
        guard samples.count == n else { return .init(repeating: 0, count: bars) }
        let x = vDSP.multiply(samples, hann); var re = [Float](repeating: 0, count: n / 2), im = re, mag = re
        re.withUnsafeMutableBufferPointer { r in im.withUnsafeMutableBufferPointer { i in
            var s = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
            x.withUnsafeBufferPointer { $0.withMemoryRebound(to: DSPComplex.self) { vDSP_ctoz($0.baseAddress!, 2, &s, 1, vDSP_Length(n / 2)) } }
            setup.forward(input: s, output: &s); vDSP.absolute(s, result: &mag)
        } }
        return (0..<bars).map { b in
            func bin(_ k: Int) -> Int { Int(40 * pow(400, Double(k) / Double(bars)) / rate * Double(n)) }
            let lo = max(1, bin(b)), hi = min(n / 2, max(lo + 1, bin(b + 1))), peak = Double(mag[lo..<hi].max() ?? 0) / Double(n / 2)
            return peak <= 0 ? 0 : min(max((20 * log10(peak) + 60) / 60, 0), 1)
        }
    }
}
