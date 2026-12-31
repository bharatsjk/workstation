import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox
import WSCore

/// Everything writes to a hidden temporary file first and moves it into place only when complete. Inputs are never touched.
enum Output {
    static func write(_ target: URL, _ body: (URL) async throws -> Void) async throws -> URL {
        let folder = target.deletingLastPathComponent(); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let part = folder.appending(path: ".ws-\(UUID().uuidString)." + target.pathExtension)
        defer { try? FileManager.default.removeItem(at: part) }
        try await body(part); try Task.checkCancellation()
        let final = Naming.unique(target); try FileManager.default.moveItem(at: part, to: final); return final
    }
    static func size(_ u: URL) -> Int64 { Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
}

enum VideoTools {
    enum Quality: String, CaseIterable, Sendable { case small = "Small", balanced = "Balanced", high = "High"
        var preset: String { switch self { case .small: AVAssetExportPreset960x540; case .balanced: AVAssetExportPresetHEVC1920x1080; case .high: AVAssetExportPresetHEVCHighestQuality } }
    }
    static func open(_ u: URL) async throws -> AVURLAsset {
        let a = AVURLAsset(url: u, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard (try? await a.load(.isReadable)) == true, let t = try? await a.load(.tracks), !t.isEmpty else {
            throw Problem(["mkv", "webm", "avi", "wmv", "flv", "ogg"].contains(u.pathExtension.lowercased()) ? "macOS cannot read \(u.pathExtension.uppercased()) files. Workstation includes no extra decoders." : "\(u.lastPathComponent) is not a media file macOS can read")
        }
        return a
    }
    private static func export(_ a: AVAsset, preset: String, to target: URL, type: AVFileType, range: CMTimeRange? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        guard await AVAssetExportSession.compatibility(ofExportPreset: preset, with: a, outputFileType: type), let s = AVAssetExportSession(asset: a, presetName: preset) else { throw Problem("macOS cannot make a \(target.pathExtension.uppercased()) from this file") }
        if let range { s.timeRange = range }
        s.shouldOptimizeForNetworkUse = true
        return try await Output.write(target) { part in
            let watch = progress.map { f in Task { for await st in s.states(updateInterval: 0.25) { if case .exporting(let p) = st { f(p.fractionCompleted) } } } }
            defer { watch?.cancel() }
            try await s.export(to: part, as: type)
        }
    }
    static func compress(_ u: URL, _ q: Quality, folder: URL? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        let out = try await export(open(u), preset: q.preset, to: Naming.output(for: u, suffix: " compressed", ext: "mp4", folder: folder), type: .mp4, progress: progress)
        // Honest result: a bigger file is not a compressed one.
        if Output.size(out) >= Output.size(u) { try? FileManager.default.removeItem(at: out); throw Problem("\(u.lastPathComponent) is already smaller than a \(q.rawValue.lowercased()) version would be") }
        return out
    }
    static func convert(_ u: URL, to ext: String, folder: URL? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        let a = try await open(u), type: AVFileType = switch ext { case "mov": .mov; case "m4v": .m4v; default: .mp4 }, target = Naming.output(for: u, suffix: " converted", ext: ext, folder: folder)
        // Rewrap without quality loss when the container allows it.
        if await AVAssetExportSession.compatibility(ofExportPreset: AVAssetExportPresetPassthrough, with: a, outputFileType: type), let r = try? await export(a, preset: AVAssetExportPresetPassthrough, to: target, type: type, progress: progress) { return r }
        return try await export(a, preset: AVAssetExportPresetHighestQuality, to: target, type: type, progress: progress)
    }
    static func trim(_ u: URL, from: Double, to: Double, folder: URL? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        let a = try await open(u), d = try await a.load(.duration).seconds
        guard from >= 0, to > from, from < d else { throw Problem("Choose a start and end inside the video (\(Format.duration(d)))") }
        let range = CMTimeRange(start: .init(seconds: from, preferredTimescale: 600), end: .init(seconds: min(to, d), preferredTimescale: 600)), audioOnly = try await a.loadTracks(withMediaType: .video).isEmpty
        return try await export(a, preset: audioOnly ? AVAssetExportPresetAppleM4A : AVAssetExportPresetHighestQuality, to: Naming.output(for: u, suffix: " trimmed", ext: audioOnly ? "m4a" : "mp4", folder: folder), type: audioOnly ? .m4a : .mp4, range: range, progress: progress)
    }
    static func extractAudio(_ u: URL, folder: URL? = nil) async throws -> URL {
        let a = try await open(u); guard try await !a.loadTracks(withMediaType: .audio).isEmpty else { throw Problem("\(u.lastPathComponent) has no sound") }
        return try await export(a, preset: AVAssetExportPresetAppleM4A, to: Naming.output(for: u, suffix: "", ext: "m4a", folder: folder), type: .m4a)
    }
    /// Copies the streams and leaves out location, device, dates and descriptions.
    static func removeMetadata(_ u: URL, folder: URL? = nil) async throws -> URL {
        let a = try await open(u), ext = u.pathExtension.lowercased(), type: AVFileType = switch ext { case "mov": .mov; case "m4a": .m4a; case "m4v": .m4v; default: .mp4 }
        // Export filters keep some fields, so carry only the picture and sound into an empty composition.
        let bare = AVMutableComposition(), range = CMTimeRange(start: .zero, duration: try await a.load(.duration))
        for kind in [AVMediaType.video, .audio] { for t in try await a.loadTracks(withMediaType: kind) {
            guard let to = bare.addMutableTrack(withMediaType: kind, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            try to.insertTimeRange(try await t.load(.timeRange).intersection(range), of: t, at: .zero); to.preferredTransform = try await t.load(.preferredTransform)
        } }
        return try await export(bare, preset: AVAssetExportPresetPassthrough, to: Naming.output(for: u, suffix: " clean", ext: type == .mp4 ? "mp4" : ext, folder: folder), type: type)
    }
    static let audioFormats = ["m4a", "wav", "aiff", "caf", "flac", "alac"]
    static func convertAudio(_ u: URL, to format: String, folder: URL? = nil) async throws -> URL {
        guard audioFormats.contains(format) else { throw Problem("Choose \(audioFormats.joined(separator: ", ")). macOS cannot write MP3.") }
        _ = try await open(u)
        return try await Output.write(Naming.output(for: u, suffix: " converted", ext: format == "alac" ? "m4a" : format, folder: folder)) { part in
            try await Task.detached {
                let i = try AVAudioFile(forReading: u), f = i.processingFormat; var s: [String: Any] = [AVSampleRateKey: f.sampleRate, AVNumberOfChannelsKey: f.channelCount]
                switch format {
                case "m4a": s[AVFormatIDKey] = kAudioFormatMPEG4AAC; s[AVEncoderBitRateKey] = 128_000 * Int(min(f.channelCount, 2)); s[AVSampleRateKey] = min(f.sampleRate, 48000)
                case "alac": s[AVFormatIDKey] = kAudioFormatAppleLossless; s[AVEncoderBitDepthHintKey] = 24
                case "flac": s[AVFormatIDKey] = kAudioFormatFLAC; s[AVEncoderBitDepthHintKey] = 24
                default: s[AVFormatIDKey] = kAudioFormatLinearPCM; s[AVLinearPCMBitDepthKey] = 24; s[AVLinearPCMIsFloatKey] = false; s[AVLinearPCMIsBigEndianKey] = format == "aiff"
                }
                let o = try AVAudioFile(forWriting: part, settings: s), b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 32768)!
                while i.framePosition < i.length { try Task.checkCancellation(); try i.read(into: b); if b.frameLength == 0 { break }; try o.write(from: b) }
            }.value
        }
    }
    static func snapshot(_ a: AVAsset, at t: CMTime) async throws -> CGImage {
        let g = AVAssetImageGenerator(asset: a); g.appliesPreferredTrackTransform = true; g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero
        return try await g.image(at: t).image
    }
    /// Frames are pulled one at a time, so long clips do not fill memory. Capped at 30 seconds and 20 frames per second.
    static func gif(_ u: URL, from: Double = 0, seconds: Double = 30, fps: Double = 12, width: Int = 480, folder: URL? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        let a = try await open(u), d = try await a.load(.duration).seconds, len = min(seconds, 30, d - from), rate = min(max(fps, 1), 20)
        guard len > 0, try await !a.loadTracks(withMediaType: .video).isEmpty else { throw Problem("There is no video in that range") }
        let g = AVAssetImageGenerator(asset: a); g.appliesPreferredTrackTransform = true; g.maximumSize = CGSize(width: width, height: width * 2)
        g.requestedTimeToleranceBefore = .init(seconds: 0.5 / rate, preferredTimescale: 600); g.requestedTimeToleranceAfter = g.requestedTimeToleranceBefore
        let count = max(1, Int(len * rate))
        return try await Output.write(Naming.output(for: u, suffix: "", ext: "gif", folder: folder)) { part in
            guard let dest = CGImageDestinationCreateWithURL(part as CFURL, UTType.gif.identifier as CFString, count, nil) else { throw Problem("Could not create the GIF") }
            CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
            for i in 0..<count {
                try Task.checkCancellation()
                CGImageDestinationAddImage(dest, try await g.image(at: .init(seconds: from + Double(i) / rate, preferredTimescale: 600)).image, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: 1 / rate]] as CFDictionary)
                progress?(Double(i + 1) / Double(count))
            }
            guard CGImageDestinationFinalize(dest) else { throw Problem("Could not finish the GIF") }
        }
    }
    struct Decoding: Equatable, Sendable { var codec: String, hardware: Bool }
    /// Opens a real decoder for this track and asks whether it runs in hardware.
    static func decoding(_ a: AVAsset) async throws -> Decoding? {
        guard let t = try await a.loadTracks(withMediaType: .video).first, let f = try await t.load(.formatDescriptions).first else { return nil }
        let code = f.mediaSubType.rawValue, name = switch code { case kCMVideoCodecType_H264: "H.264"; case kCMVideoCodecType_HEVC: "HEVC"; case kCMVideoCodecType_AV1: "AV1"; case kCMVideoCodecType_AppleProRes422: "ProRes 422"; default: f.mediaSubType.description }
        var s: VTDecompressionSession?, v: Unmanaged<CFTypeRef>?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: f, decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &s) == noErr, let s else { return .init(codec: name, hardware: false) }
        defer { VTDecompressionSessionInvalidate(s) }
        VTSessionCopyProperty(s, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, allocator: nil, valueOut: &v)
        return .init(codec: name, hardware: (v?.takeRetainedValue() as? Bool) ?? false)
    }
}
