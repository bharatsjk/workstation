import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WSCore

/// Every file tool, defined once for the palette, the page and workflows.
enum MediaTool: String, CaseIterable, Identifiable {
    case compressVideo, convertVideo, trimVideo, extractAudio, convertAudio, videoToGIF, compressImage, resizeImage, convertImage, imagesToGIF, compressPDF, mergePDF, splitPDF, removeMetadata
    var id: String { rawValue }
    var title: String {
        switch self {
        case .compressVideo: "Compress video"; case .convertVideo: "Convert video"; case .trimVideo: "Trim video or audio"; case .extractAudio: "Extract audio"; case .convertAudio: "Convert audio"; case .videoToGIF: "Make GIF from video"
        case .compressImage: "Compress images"; case .resizeImage: "Resize images"; case .convertImage: "Convert images"; case .imagesToGIF: "Make GIF from images"
        case .compressPDF: "Compress PDF"; case .mergePDF: "Merge PDFs"; case .splitPDF: "Split PDF"; case .removeMetadata: "Remove metadata"
        }
    }
    var note: String {
        switch self {
        case .compressVideo: "Makes a smaller MP4"; case .convertVideo: "MP4, MOV or M4V. Keeps quality when only the container changes"; case .trimVideo: "Keeps the part between two times"; case .extractAudio: "Saves the sound as M4A"
        case .convertAudio: "M4A, WAV, AIFF, CAF, FLAC or Apple Lossless"; case .videoToGIF: "Up to 30 seconds"; case .compressImage: "Lower quality, same size in pixels"; case .resizeImage: "Sets the long side. Never enlarges"
        case .convertImage: "JPG, PNG, HEIC, TIFF, GIF or BMP"; case .imagesToGIF: "One frame per image, in the order chosen"; case .compressPDF: "Shrinks pictures, keeps text"; case .mergePDF: "In the order chosen"
        case .splitPDF: "By page ranges, or each page"; case .removeMetadata: "Location, camera, dates and names. Images, videos and PDFs"
        }
    }
    var symbol: String { switch self { case .compressVideo, .convertVideo, .trimVideo: "film"; case .extractAudio, .convertAudio: "waveform"; case .videoToGIF, .imagesToGIF: "square.stack.3d.down.right"; case .compressImage, .resizeImage, .convertImage: "photo"; case .removeMetadata: "eye.slash"; default: "doc.richtext" } }
    var types: [UTType] {
        switch self {
        case .compressVideo, .convertVideo, .videoToGIF: [.movie]; case .trimVideo, .extractAudio: [.movie, .audio]; case .convertAudio: [.audio]
        case .compressImage, .resizeImage, .convertImage, .imagesToGIF: [.image]; case .compressPDF, .mergePDF, .splitPDF: [.pdf]; case .removeMetadata: [.image, .movie, .pdf]
        }
    }
    var options: [CommandInput] {
        switch self {
        case .compressVideo: [.init("quality", "Quality", kind: .choice(VideoTools.Quality.allCases.map(\.rawValue)))]
        case .convertVideo: [.init("format", "Format", kind: .choice(["mp4", "mov", "m4v"]))]
        case .trimVideo: [.init("from", "Start", placeholder: "0:05"), .init("to", "End", placeholder: "0:20")]
        case .convertAudio: [.init("format", "Format", kind: .choice(VideoTools.audioFormats))]
        case .videoToGIF: [.init("from", "Start", placeholder: "0:00", optional: true), .init("seconds", "Seconds", kind: .number, placeholder: "5", optional: true), .init("width", "Width in pixels", kind: .number, placeholder: "480", optional: true)]
        case .compressImage: [.init("quality", "Quality", kind: .number, placeholder: "70%")]
        case .resizeImage: [.init("size", "Long side in pixels", kind: .number, placeholder: "1600")]
        case .convertImage: [.init("format", "Format", kind: .choice(ImageTools.formats.map(\.name)))]
        case .imagesToGIF: [.init("delay", "Seconds per image", kind: .number, placeholder: "0.5", optional: true)]
        case .splitPDF: [.init("pages", "Pages", placeholder: "1-3, 5 or each")]
        default: []
        }
    }
    var takesAll: Bool { self == .mergePDF || self == .imagesToGIF }
}

struct BatchReport: Equatable, Sendable {
    var made: [URL] = [], failures: [String] = [], before: Int64 = 0, after: Int64 = 0
}

@MainActor @Observable
final class MediaModule: WorkstationModule {
    static let info = ModuleInfo("media", "Media", group: .media, symbol: "play.rectangle", summary: "Play files, convert and shrink video, images and PDFs")
    @ObservationIgnored let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    let player: PlayerModel
    struct Progress: Equatable { var file: String, done: Int, total: Int, fraction: Double }
    private(set) var progress: Progress?
    private(set) var last: BatchReport?
    init(suite: Suite) { self.suite = suite; player = PlayerModel(settings: suite.settings) }
    func activate() {}
    func deactivate() { player.close() }
    var snapshots: URL { (suite.isIsolated ? suite.dataDirectory : URL.picturesDirectory).appending(path: "Workstation Snapshots") }
    var folder: URL? { get { suite.settings.get("private.media.folder", String?.none).map { URL(filePath: $0) } } set { suite.settings.set("private.media.folder", newValue?.path) } }

    static func seconds(_ s: String?) -> Double? { guard let s, !s.isEmpty else { return nil }; return Double(s.replacingOccurrences(of: ",", with: ".")) ?? Subtitles.seconds(s) }
    static func files(_ s: String) -> [URL] { s.split(separator: "\n").map { URL(filePath: ($0.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath) } }

    /// One file at a time. A failure is reported and the rest continue. Cancelling keeps finished files.
    func run(_ tool: MediaTool, _ i: Inputs, files: [URL]) async throws -> BatchReport {
        guard !files.isEmpty else { throw Problem("Choose at least one file") }
        for f in files where !FileManager.default.fileExists(atPath: f.path) { throw Problem("\(f.lastPathComponent) was moved or its drive is not connected") }
        defer { progress = nil }
        var r = BatchReport(); let out = folder, groups = tool.takesAll ? [files] : files.map { [$0] }
        for (n, g) in groups.enumerated() {
            try Task.checkCancellation(); progress = .init(file: g[0].lastPathComponent, done: n, total: groups.count, fraction: 0)
            let report: @Sendable (Double) -> Void = { [weak self] f in Task { @MainActor in self?.progress?.fraction = f } }
            do {
                let made = try await one(tool, i, g, out, report)
                r.made += made; r.before += g.reduce(0) { $0 + Output.size($1) }; r.after += made.reduce(0) { $0 + Output.size($1) }
            } catch is CancellationError { throw CancellationError() } catch { if Task.isCancelled { throw CancellationError() }; r.failures.append(error.localizedDescription) }
        }
        last = r
        if r.made.isEmpty { throw Problem(r.failures.first ?? "Nothing was made") }
        return r
    }
    private func one(_ tool: MediaTool, _ i: Inputs, _ g: [URL], _ out: URL?, _ p: @escaping @Sendable (Double) -> Void) async throws -> [URL] {
        let u = g[0]
        switch tool {
        case .compressVideo: return [try await VideoTools.compress(u, .init(rawValue: i["quality"] ?? "") ?? .balanced, folder: out, progress: p)]
        case .convertVideo: return [try await VideoTools.convert(u, to: i["format"] ?? "mp4", folder: out, progress: p)]
        case .trimVideo: guard let a = Self.seconds(i["from"]), let b = Self.seconds(i["to"]) else { throw Problem("Enter times such as 0:05 or 12.5") }; return [try await VideoTools.trim(u, from: a, to: b, folder: out, progress: p)]
        case .extractAudio: return [try await VideoTools.extractAudio(u, folder: out)]
        case .convertAudio: return [try await VideoTools.convertAudio(u, to: i["format"] ?? "m4a", folder: out)]
        case .videoToGIF: return [try await VideoTools.gif(u, from: Self.seconds(i["from"]) ?? 0, seconds: Self.seconds(i["seconds"]) ?? 5, width: i["width"].flatMap(Int.init) ?? 480, folder: out, progress: p)]
        case .compressImage: guard let q = Tiling.fraction(i["quality"] ?? "") else { throw Problem("Use a quality from 5 to 100") }; return [try await ImageTools.compress(u, quality: q, folder: out)]
        case .resizeImage: guard let s = Int(i["size"] ?? "") else { throw Problem("Enter a size in pixels") }; return [try await ImageTools.resize(u, longSide: s, folder: out)]
        case .convertImage: return [try await ImageTools.convert(u, to: i["format"] ?? "", folder: out)]
        case .imagesToGIF: return [try await ImageTools.gif(g, delay: Self.seconds(i["delay"]) ?? 0.5, folder: out)]
        case .compressPDF: return [try await PDFTools.compress(u, folder: out)]
        case .mergePDF: return [try await PDFTools.merge(g, folder: out)]
        case .splitPDF: return try await PDFTools.split(u, ranges: i["pages"] ?? "each", folder: out)
        case .removeMetadata:
            let t = UTType(filenameExtension: u.pathExtension) ?? .data
            return [try await t.conforms(to: .pdf) ? PDFTools.removeMetadata(u, folder: out) : t.conforms(to: .image) ? ImageTools.removeMetadata(u, folder: out) : VideoTools.removeMetadata(u, folder: out)]
        }
    }

    var commands: [Command] {
        let hasMedia: @MainActor () -> Availability = { self.player.player == nil ? .unavailable("Open a file in the player first") : .available }
        func play(_ id: String, _ title: String, _ sub: String, _ symbol: String, _ f: @escaping @MainActor () async throws -> CommandResult) -> Command { Command("media." + id, title, subtitle: sub, symbol: symbol, module: "media", keywords: ["player", "video"], effect: .suiteOnly, availability: hasMedia) { _ in try await f() } }
        return MediaTool.allCases.map { t in
            Command("media." + t.rawValue, t.title, subtitle: t.note, symbol: t.symbol, module: "media", keywords: ["file", "batch"] + t.types.compactMap(\.localizedDescription), inputs: [.init("files", t.takesAll ? "Files, one per line" : "File", kind: t.takesAll ? .multiline : .file)] + t.options,
                    effect: .writesFiles, recovery: "The original is untouched. Move the new file to the Trash") { i in
                let r = try await self.run(t, i, files: Self.files(i["files"]!)), n = r.made.count, shrink = [.compressVideo, .compressImage, .compressPDF].contains(t)
                return .init(n == 1 ? "Made \(r.made[0].lastPathComponent)" : "Made \(n) files", detail: ([shrink ? "\(Format.bytes(r.before)) to \(Format.bytes(r.after))" : nil] + r.failures.map { Optional($0) }).compactMap { $0 }.joined(separator: "\n"), copyable: r.made.map(\.path).joined(separator: "\n"))
            }
        } + [
            Command("media.open", "Open in player", subtitle: "Video or audio", symbol: "play.rectangle", module: "media", keywords: ["play", "watch", "listen"], inputs: [.init("files", "File", kind: .file)], effect: .opensInterface) { i in
                try await self.player.open(Self.files(i["files"]!), play: !self.suite.isIsolated); self.suite.openModule("media"); return .init("Opened \(self.player.current?.lastPathComponent ?? "file")")
            },
            play("playPause", "Play or pause", "The built-in player", "playpause") { self.player.toggle(); return .init("Player toggled") },
            play("nextFrame", "Next frame", "Pauses first", "forward.frame") { await self.player.step(1); return .init("One frame forward") },
            play("previousFrame", "Previous frame", "Pauses first", "backward.frame") { await self.player.step(-1); return .init("One frame back") },
            play("closePlayer", "Close player", "Remembers the position", "xmark.rectangle") { self.player.close(); return .init("Player closed") },
            Command("media.snapshot", "Save video frame", subtitle: "Full resolution PNG", symbol: "camera", module: "media", keywords: ["snapshot", "still"], effect: .writesFiles, recovery: "Move the file to the Trash", availability: hasMedia) { _ in let u = try await self.player.snapshot(to: self.snapshots); return .init("Saved \(u.lastPathComponent)", detail: u.deletingLastPathComponent().path, copyable: u.path) },
        ]
    }
    func search(_ query: String) async -> [SearchHit] {
        player.playlists.compactMap { p in let s = Fuzzy.score(query, p.name); return s > 0 ? SearchHit(id: "playlist." + p.name, title: p.name, subtitle: "Play \(p.files.count) items", symbol: "music.note.list", group: "Playlists", score: s, command: "media.open", inputs: ["files": p.files.joined(separator: "\n")]) : nil }
    }
    func makeView() -> AnyView { AnyView(MediaPage(module: self)) }
}
