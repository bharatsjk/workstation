import AVFoundation
import CoreLocation
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers
@testable import WSCore
@testable import WSMedia

/// Each frame is a flat gray whose brightness encodes its number, plus noise so there is something to compress.
func writeClip(_ url: URL, seconds: Double = 1, fps: Int = 20, size: CGSize = .init(width: 320, height: 240), noise: Bool = false, metadata: [AVMetadataItem] = [], audio: URL? = nil) async throws {
    let w = try AVAssetWriter(outputURL: url, fileType: url.pathExtension == "mov" ? .mov : .mp4); w.metadata = metadata
    let i = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height, AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: noise ? 20_000_000 : 2_000_000]])
    let a = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height]); w.add(i)
    var sound: (AVAssetWriterInput, AVAssetReader, AVAssetReaderTrackOutput)?
    if let audio { let s = AVURLAsset(url: audio), t = try await s.loadTracks(withMediaType: .audio)[0], r = try AVAssetReader(asset: s), o = AVAssetReaderTrackOutput(track: t, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM]); r.add(o)
        let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2]); w.add(ai); sound = (ai, r, o); r.startReading() }
    w.startWriting(); w.startSession(atSourceTime: .zero); var seed: UInt32 = 7
    for f in 0..<Int(seconds * Double(fps)) {
        while !i.isReadyForMoreMediaData { if let (ai, _, o) = sound, ai.isReadyForMoreMediaData { if let b = o.copyNextSampleBuffer() { ai.append(b) } else { ai.markAsFinished(); sound = nil } }; try await Task.sleep(for: .milliseconds(1)) }
        var b: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, a.pixelBufferPool!, &b); CVPixelBufferLockBaseAddress(b!, [])
        let p = CVPixelBufferGetBaseAddress(b!)!.assumingMemoryBound(to: UInt32.self), n = CVPixelBufferGetBytesPerRow(b!) / 4 * Int(size.height), v = UInt32(30 + f * 10 % 200)
        for k in 0..<n { if noise { seed = seed &* 1664525 &+ 1013904223; p[k] = seed | 0xFF000000 } else { p[k] = 0xFF000000 | v << 16 | v << 8 | v } }
        CVPixelBufferUnlockBaseAddress(b!, []); a.append(b!, withPresentationTime: .init(value: CMTimeValue(f), timescale: CMTimeScale(fps)))
    }
    i.markAsFinished()
    if let (ai, _, o) = sound { while let b = o.copyNextSampleBuffer() { while !ai.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }; ai.append(b) }; ai.markAsFinished() }
    await w.finishWriting(); if let e = w.error { throw e }
}
func picture(_ w: Int, _ h: Int, noise: Bool = false, _ draw: (CGContext) -> Void = { _ in }) -> CGImage {
    let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    c.setFillColor(.init(red: 1, green: 1, blue: 1, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: w, height: h))
    if noise { var s: UInt32 = 3; let p = c.data!.assumingMemoryBound(to: UInt32.self); for i in 0..<(w * h) { s = s &* 1664525 &+ 1013904223; p[i] = s } }
    draw(c); return c.makeImage()!
}
func hash(_ u: URL) throws -> Int { try Data(contentsOf: u).hashValue }

@Suite struct SubtitleTests {
    @Test func parsesSRTAndVTT() {
        let s = Subtitles("\u{FEFF}1\r\n00:00:01,500 --> 00:00:03,000\r\n<i>Hello</i>\r\nthere\r\n\r\n2\r\n00:01:00,000 --> 00:01:02,250\r\n{\\an8}Up &amp; away\r\n")
        #expect(s.cues == [.init(start: 1.5, end: 3, text: "Hello\nthere"), .init(start: 60, end: 62.25, text: "Up & away")])
        let v = Subtitles("WEBVTT\n\nNOTE comment\n\nintro\n00:02.000 --> 00:04.000 align:start line:0\nOne\n\n00:03.000 --> 00:05.000\nTwo\n\n1:00:00.000 --> 1:00:01.000\nLate")
        #expect(v.cues.map(\.start) == [2, 3, 3600]); #expect(v.text(at: 3.5) == "One\nTwo"); #expect(v.text(at: 4.5) == "Two"); #expect(v.text(at: 1) == nil); #expect(v.text(at: 5) == nil)
        #expect(Subtitles("nonsense\n--> \n00:05,0 --> 00:01,0\nbackwards").cues.isEmpty)
    }
    @Test func readsOldEncodingsAndFindsTheFileBeside() throws {
        let d = scratch(); defer { try? FileManager.default.removeItem(at: d) }; let u = d.appending(path: "Film.en.srt"); try "1\n00:00:01,0 --> 00:00:02,0\ncafé\n".data(using: .windowsCP1252)!.write(to: u); try Data().write(to: d.appending(path: "Filmography.srt"))
        #expect(try Subtitles(url: u).cues[0].text == "café"); #expect(Subtitles.beside(d.appending(path: "Film.mp4"))?.lastPathComponent == "Film.en.srt")
        let w = d.appending(path: "w.srt"); try "1\n00:00:01,0 --> 00:00:02,0\nwide\n".data(using: .utf16)!.write(to: w); #expect(try Subtitles(url: w).cues[0].text == "wide")
    }
}

@MainActor @Suite(.serialized) struct VideoTests {
    @Test func playerStepsSnapshotsSubtitlesAndResumes() async throws {
        let d = scratch(); defer { try? FileManager.default.removeItem(at: d) }; let a = d.appending(path: "a.mp4"), b = d.appending(path: "b.wav"); try await writeClip(a); try writeTone(b)
        try "1\n00:00:00,400 --> 00:00:00,800\nCaption\n".write(to: d.appending(path: "a.srt"), atomically: true, encoding: .utf8)
        let s = WSCore.Suite.testing(modules: [MediaModule.self]), m = s.host.module(MediaModule.self)!, p = m.player
        #expect(await s.commands.run("media.snapshot").succeeded == false); try await p.open([a, b], play: false); #expect(p.hasVideo); #expect(abs(p.duration - 1) < 0.1)
        for _ in 0..<200 where p.player?.currentItem?.status != .readyToPlay { try await Task.sleep(for: .milliseconds(10)) }
        await p.seek(0.5); #expect(p.subtitle == "Caption"); let t = p.position; _ = await s.commands.run("media.nextFrame")
        #expect(abs((p.player?.currentTime().seconds ?? 0) - t - 0.05) < 0.02)
        guard case .success(let r) = await s.commands.run("media.snapshot"), let path = r.copyable else { Issue.record("no snapshot"); return }
        let i = try ImageTools.load(URL(filePath: path)); #expect(i.width == 320); #expect(abs(Int(Pixels(i)[10, 10].r) - 140) < 14)
        p.speed = 1.5; #expect(p.player?.defaultRate == 1.5); try await p.load(1, play: false); #expect(!p.hasVideo); #expect(p.index == 1)
        let scope = m.scope; s.host.setOn("media", false); #expect(p.player == nil); #expect(scope.activeCount == 0)
        await #expect(throws: (any Error).self) { try await VideoTools.open(d.appending(path: "x.mkv")) }
    }
    @Test func resumeSkipsShortAndFinished() { #expect(Resume.keep(100, of: 3600) == 100); #expect(Resume.keep(5, of: 3600) == nil); #expect(Resume.keep(3590, of: 3600) == nil); #expect(Resume.keep(20, of: 40) == nil) }
    @Test func positionsAndPlaylistsPersistPrivately() async throws {
        let d = scratch(); defer { try? FileManager.default.removeItem(at: d) }; let a = d.appending(path: "long.wav"); try writeTone(a, seconds: 70, amplitude: 0.1)
        let s = WSCore.Suite.testing(), p = PlayerModel(settings: s.settings); try await p.open([a], play: false); await p.seek(30); p.playlists = [.init(name: "Mix", files: [a.path])]; p.close(); #expect(abs((p.resume[a.path] ?? 0) - 30) < 0.1)
        let q = PlayerModel(settings: s.settings); try await q.open([a], play: false); #expect(abs(q.position - 30) < 0.1); #expect(q.playlists.first?.files == [a.path]); q.close(); #expect(!s.settings.exportAll().keys.contains { $0.contains("media") })
    }
    @Test func convertTrimExtractAndGIF() async throws {
        let d = scratch(); defer { try? FileManager.default.removeItem(at: d) }; let wav = d.appending(path: "s.wav"), v = d.appending(path: "clip.mp4"); try writeTone(wav, seconds: 1); try await writeClip(v, audio: wav); let before = try hash(v)
        let mov = try await VideoTools.convert(v, to: "mov"); #expect(mov.pathExtension == "mov"); #expect(try await VideoTools.open(mov).loadTracks(withMediaType: .video).count == 1)
        let cut = try await VideoTools.trim(v, from: 0.25, to: 0.75); #expect(abs(try await AVURLAsset(url: cut).load(.duration).seconds - 0.5) < 0.12)
        await #expect(throws: (any Error).self) { try await VideoTools.trim(v, from: 5, to: 6) }
        let sound = try await VideoTools.extractAudio(v); let t = try await VideoTools.open(sound); #expect(try await t.loadTracks(withMediaType: .video).isEmpty); #expect(try await t.loadTracks(withMediaType: .audio).count == 1)
        let g = try await VideoTools.gif(v, seconds: 1, fps: 5, width: 160), src = try #require(CGImageSourceCreateWithURL(g as CFURL, nil)); #expect(CGImageSourceGetCount(src) == 5); #expect(CGImageSourceCreateImageAtIndex(src, 0, nil)?.width == 160)
        #expect(try hash(v) == before); let again = try await VideoTools.gif(v, seconds: 0.4, fps: 5, width: 80); #expect(again != g)
        #expect(try FileManager.default.contentsOfDirectory(atPath: d.path).allSatisfy { !$0.hasPrefix(".ws-") })
    }
    @Test func compressionShrinksOrRefuses() async throws {
        let d = scratch(); defer { try? FileManager.default.removeItem(at: d) }; let v = d.appending(path: "noisy.mp4"); try await writeClip(v, seconds: 0.3, size: .init(width: 640, height: 360), noise: true)
        let out = try await VideoTools.compress(v, .small); #expect(Output.size(out) < Output.size(v))
        let tiny = d.appending(path: "tiny.mp4"); try await writeClip(tiny, seconds: 0.2, size: .init(width: 64, height: 64)); let n = try FileManager.default.contentsOfDirectory(atPath: d.path).count
        await #expect(throws: (any Error).self) { try await VideoTools.compress(tiny, .high) }; #expect(try FileManager.default.contentsOfDirectory(atPath: d.path).count == n)
    }
    @Test func audioConvertsBetweenFormats() async throws {
        let d = scratch(); defer { try? FileManager.default.removeItem(at: d) }; let u = d.appending(path: "t.wav"); try writeTone(u)
        for f in VideoTools.audioFormats { let o = try AVAudioFile(forReading: try await VideoTools.convertAudio(u, to: f)); #expect(abs(Double(o.length) / o.fileFormat.sampleRate - 0.5) < 0.06, "\(f)")
            let b = AVAudioPCMBuffer(pcmFormat: o.processingFormat, frameCapacity: 24000)!; try o.read(into: b); #expect(abs(rms(UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength)).map { $0 }[4000..<16000]) - 0.177) < 0.01, "\(f)") }
        await #expect(throws: (any Error).self) { try await VideoTools.convertAudio(u, to: "mp3") }
    }
    /// Asks a real decoder session, so the answer is this Mac's.
    @Test func hardwareDecoderIsUsedForH264() async throws {
        let d = scratch(); defer { try? FileManager.default.removeItem(at: d) }; let v = d.appending(path: "h.mp4"); try await writeClip(v, seconds: 0.2, size: .init(width: 1280, height: 720))
        #expect(try await VideoTools.decoding(AVURLAsset(url: v)) == .init(codec: "H.264", hardware: true))
    }
    @Test func videoMetadataIsRemoved() async throws {
        let d = scratch(); defer { try? FileManager.default.removeItem(at: d) }; let v = d.appending(path: "geo.mov")
        func item(_ k: AVMetadataIdentifier, _ s: String) -> AVMetadataItem { let i = AVMutableMetadataItem(); i.identifier = k; i.value = s as NSString; i.dataType = kCMMetadataBaseDataType_UTF8 as String; return i }
        try await writeClip(v, seconds: 0.3, metadata: [item(.quickTimeMetadataLocationISO6709, "+51.5007-000.1246/"), item(.quickTimeMetadataModel, "SecretCam 9")])
        #expect(try Data(contentsOf: v).range(of: Data("SecretCam 9".utf8)) != nil); let c = try await VideoTools.removeMetadata(v), raw = try Data(contentsOf: c)
        #expect(raw.range(of: Data("SecretCam 9".utf8)) == nil); #expect(raw.range(of: Data("51.5007".utf8)) == nil); #expect(try await VideoTools.open(c).loadTracks(withMediaType: .video).count == 1)
    }
}

@MainActor @Suite struct ImageAndPDFTests {
    @Test func imagesConvertResizeAndCompress() async throws {
        let d = scratch(); defer { try? FileManager.default.removeItem(at: d) }; let u = d.appending(path: "p.png"); try ImageTools.write(picture(600, 300, noise: true), to: u, type: .png); let h = try hash(u)
        for f in ImageTools.formats { let o = try await ImageTools.convert(u, to: f.name), s = try #require(CGImageSourceCreateWithURL(o as CFURL, nil)); #expect(CGImageSourceGetType(s) as String? == f.type.identifier); #expect(try ImageTools.load(o).width == 600) }
        let r = try ImageTools.load(try await ImageTools.resize(u, longSide: 200)); #expect(r.width == 200 && r.height == 100); #expect(try ImageTools.load(try await ImageTools.resize(u, longSide: 5000)).width == 600)
        let c = try await ImageTools.compress(u, quality: 0.4); #expect(Output.size(c) < Output.size(u) / 2); #expect(c.pathExtension == "jpg"); #expect(try hash(u) == h)
        let g = try await ImageTools.gif([u, c], delay: 0.2); #expect(CGImageSourceGetCount(try #require(CGImageSourceCreateWithURL(g as CFURL, nil))) == 2)
    }
    @Test func photoMetadataIsRemovedAndOrientationKept() async throws {
        let d = scratch(); defer { try? FileManager.default.removeItem(at: d) }; let u = d.appending(path: "photo.jpg"), dest = CGImageDestinationCreateWithURL(u as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, picture(200, 100), [kCGImagePropertyOrientation: 6, kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 51.5, kCGImagePropertyGPSLatitudeRef: "N"], kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "SecretCam 9", kCGImagePropertyTIFFArtist: "Someone"], kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:01:01 10:00:00"]] as CFDictionary); CGImageDestinationFinalize(dest)
        #expect(ImageTools.privateMetadata(u) == ["Location", "Camera", "Date taken", "Names and captions"]); let c = try await ImageTools.removeMetadata(u)
        #expect(ImageTools.privateMetadata(c).isEmpty); #expect(try Data(contentsOf: c).range(of: Data("SecretCam".utf8)) == nil); let i = try ImageTools.load(c); #expect(i.width == 100 && i.height == 200)
    }
    func pdf(_ u: URL, pages: Int, image: CGImage? = nil) {
        var box = CGRect(x: 0, y: 0, width: 300, height: 400); let c = CGContext(u as CFURL, mediaBox: &box, [kCGPDFContextAuthor: "SecretAuthor", kCGPDFContextTitle: "T"] as CFDictionary)!
        for n in 1...pages { c.beginPDFPage(nil); if let image { c.draw(image, in: box) }; let l = CTLineCreateWithAttributedString(NSAttributedString(string: "Page \(n)", attributes: [.font: NSFont.systemFont(ofSize: 24)])); c.textPosition = .init(x: 40, y: 200); CTLineDraw(l, c); c.endPDFPage() }; c.closePDF()
    }
    @Test func pdfsMergeSplitCompressAndClean() async throws {
        let d = scratch(); defer { try? FileManager.default.removeItem(at: d) }; let a = d.appending(path: "a.pdf"), b = d.appending(path: "b.pdf"); pdf(a, pages: 5); pdf(b, pages: 2); let h = try hash(a)
        func text(_ u: URL) -> [String] { let x = PDFDocument(url: u)!; return (0..<x.pageCount).map { x.page(at: $0)!.string!.trimmingCharacters(in: .whitespacesAndNewlines) } }
        #expect(text(try await PDFTools.merge([a, b])) == ["Page 1", "Page 2", "Page 3", "Page 4", "Page 5", "Page 1", "Page 2"])
        let s = try await PDFTools.split(a, ranges: "2-3, 5"); #expect(s.map(text) == [["Page 2", "Page 3"], ["Page 5"]]); #expect(try await PDFTools.split(b, ranges: "each").count == 2)
        for bad in ["0", "4-9", "3-1", "x", ""] { #expect(throws: (any Error).self) { try PDFTools.parse(bad, pages: 5) } }; #expect(try PDFTools.parse("4-", pages: 5) == [4...5])
        let c = try await PDFTools.removeMetadata(a); #expect(try Data(contentsOf: c).range(of: Data("SecretAuthor".utf8)) == nil); #expect(PDFDocument(url: c)?.documentAttributes?[PDFDocumentAttribute.authorAttribute] == nil); #expect(text(c).count == 5); #expect(try hash(a) == h)
        let big = d.appending(path: "big.pdf"); pdf(big, pages: 1, image: picture(1500, 2000, noise: true)); let small = try await PDFTools.compress(big); #expect(Output.size(small) < Output.size(big)); #expect(text(small) == ["Page 1"])
    }
    @Test func batchContinuesPastFailuresAndNeverOverwrites() async throws {
        let d = scratch(); defer { try? FileManager.default.removeItem(at: d) }; let s = WSCore.Suite.testing(modules: [MediaModule.self]), m = s.host.module(MediaModule.self)!; var list: [URL] = []
        for n in 0..<3 { let u = d.appending(path: "\(n).png"); try ImageTools.write(picture(100, 100), to: u, type: .png); list.append(u) }; try Data("not an image".utf8).write(to: list[1])
        let input = ["files": list.map(\.path).joined(separator: "\n"), "size": "50"]
        guard case .success(let r) = await s.commands.run("media.resizeImage", inputs: input) else { Issue.record("batch failed"); return }; #expect(r.message == "Made 2 files"); #expect(r.detail?.contains("1.png") == true)
        let first = try #require(m.last?.made.first), h = try hash(first); _ = await s.commands.run("media.resizeImage", inputs: input); #expect(try hash(first) == h); #expect(m.last?.made.first?.lastPathComponent == "0 50x50 2.png"); #expect(m.progress == nil)
        #expect(await s.commands.run("media.compressPDF", inputs: ["files": "/nope/x.pdf"]).succeeded == false); #expect(!s.log.export().contains("0.png"))
    }
    @Test func namesAreSafe() {
        let t = Date(timeIntervalSince1970: 0), z = TimeZone(identifier: "UTC")!
        #expect(Naming.expand("{app} {date} at {time} {n}", app: "A/B: C", number: 7, date: t, zone: z) == "A-B- C 1970-01-01 at 00.00.00 7"); #expect(Naming.expand("{app}") == "Untitled"); #expect(Naming.clean("../../etc") == "-..-etc"); #expect(Naming.clean(String(repeating: "é", count: 300)).utf8.count <= 200)
    }
}
