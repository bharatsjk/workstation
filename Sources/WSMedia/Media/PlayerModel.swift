import AVFoundation
import AVKit
import SwiftUI
import WSCore

enum Resume {
    /// Short clips and finished items start from the beginning.
    static func keep(_ t: Double, of d: Double) -> Double? { d >= 60 && t > 10 && t < d * 0.95 ? t : nil }
}
struct Playlist: Codable, Equatable, Identifiable, Sendable { var id: String { name }; var name: String, files: [String] }

/// The built-in player. AVPlayer exists only while something is open.
@MainActor @Observable final class PlayerModel {
    @ObservationIgnored let settings: SettingsStore
    private(set) var player: AVPlayer?
    private(set) var queue: [URL] = []
    private(set) var index = 0
    private(set) var subtitle: String?
    private(set) var subtitleFile: URL?
    private(set) var decoding: VideoTools.Decoding?
    private(set) var problem: String?
    private(set) var position = 0.0
    private(set) var duration = 0.0
    private(set) var hasVideo = false
    @ObservationIgnored private var frame = 1.0 / 30
    @ObservationIgnored private var cues: Subtitles?
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var ended: NSObjectProtocol?
    @ObservationIgnored let sound = SoundProcessor()
    var speed = 1.0 { didSet { player?.defaultRate = Float(speed); if player?.timeControlStatus == .playing { player?.rate = Float(speed) } } }
    var preset = "Flat"
    init(settings: SettingsStore) { self.settings = settings }
    var current: URL? { queue.indices.contains(index) ? queue[index] : nil }
    // Titles and paths are personal, so these keys stay out of settings exports.
    var playlists: [Playlist] { get { settings.get("private.media.playlists", []) } set { settings.set("private.media.playlists", newValue) } }
    private(set) var resume: [String: Double] { get { settings.get("private.media.resume", [:]) } set { settings.set("private.media.resume", newValue) } }

    func open(_ files: [URL], at i: Int = 0, play: Bool = true) async throws { guard !files.isEmpty else { return }; queue = files; try await load(i, play: play) }
    func load(_ i: Int, play: Bool = true) async throws {
        guard queue.indices.contains(i) else { return }
        remember(); index = i; let u = queue[i]; problem = nil
        do {
            let a = try await VideoTools.open(u), item = AVPlayerItem(asset: a); item.audioTimePitchAlgorithm = .spectral
            duration = try await a.load(.duration).seconds; 
            let video = try await a.loadTracks(withMediaType: .video).first; hasVideo = video != nil
            if let r = try await video?.load(.nominalFrameRate), r > 0 { frame = 1 / Double(r) }
            if let t = try await a.loadTracks(withMediaType: .audio).first { item.audioMix = sound.audioMix(for: t) }
            decoding = try await VideoTools.decoding(a)
            let p = player ?? AVPlayer(); p.replaceCurrentItem(with: item); p.defaultRate = Float(speed); if player == nil { player = p; observe(p) }
            cues = nil; subtitle = nil; subtitleFile = nil; if let s = Subtitles.beside(u) { try? addSubtitles(s) }
            position = 0; if let t = resume[u.path] { await p.seek(to: .init(seconds: t, preferredTimescale: 600)); position = t }
            if play { p.play() }
        } catch { problem = error.localizedDescription; throw error }
    }
    private func observe(_ p: AVPlayer) {
        observer = p.addPeriodicTimeObserver(forInterval: .init(value: 1, timescale: 5), queue: .main) { [weak self] t in MainActor.assumeIsolated { self?.tick(t.seconds) } }
        ended = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] n in
            let item = n.object as? AVPlayerItem
            MainActor.assumeIsolated { guard let self, item === self.player?.currentItem else { return }; if self.index + 1 < self.queue.count { Task { try? await self.load(self.index + 1) } } }
        }
    }
    func tick(_ t: Double) { position = t; let s = cues?.text(at: t); if s != subtitle { subtitle = s } }
    func addSubtitles(_ u: URL) throws { let s = try Subtitles(url: u); guard !s.cues.isEmpty else { throw Problem("\(u.lastPathComponent) has no subtitles") }; cues = s; subtitleFile = u; tick(position) }
    func toggle() { guard let p = player else { return }; if p.timeControlStatus == .paused { p.play() } else { p.pause(); remember() } }
    /// Seeks by the track's own frame length. AVPlayerItem.step skips several frames when no view is attached.
    func step(_ frames: Int) async { guard let p = player else { return }; p.pause(); await seek(p.currentTime().seconds + Double(frames) * frame) }
    func seek(_ t: Double) async { await player?.seek(to: .init(seconds: min(max(t, 0), duration), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero); tick(player?.currentTime().seconds ?? 0) }
    func apply(_ p: EQPreset) { preset = p.name; sound.set(gains: p.gains) }
    func snapshot(to folder: URL) async throws -> URL {
        guard let a = player?.currentItem?.asset, let u = current, hasVideo, let t = player?.currentTime() else { throw Problem("Open a video first") }
        let i = try await VideoTools.snapshot(a, at: t)
        return try await Output.write(folder.appending(path: Naming.clean("\(u.deletingPathExtension().lastPathComponent) \(Format.duration(t.seconds).replacingOccurrences(of: ":", with: "."))") + ".png")) { try ImageTools.write(i, to: $0, type: .png) }
    }
    func remember() {
        guard let u = current, player != nil else { return }; var r = resume; r[u.path] = Resume.keep(position, of: duration)
        if r.count > 200, let k = r.keys.first(where: { $0 != u.path }) { r[k] = nil }; if r != resume { resume = r }
    }
    func forgetPositions() { resume = [:] }
    func close() {
        remember(); player?.pause(); if let observer { player?.removeTimeObserver(observer) }; observer = nil
        if let ended { NotificationCenter.default.removeObserver(ended) }; ended = nil
        player?.replaceCurrentItem(with: nil); player = nil; queue = []; index = 0; cues = nil; subtitle = nil; subtitleFile = nil; decoding = nil; position = 0; duration = 0
    }
}

struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView { let v = AVPlayerView(); v.allowsPictureInPicturePlayback = true; v.controlsStyle = .inline; v.showsFullScreenToggleButton = true; v.showsFrameSteppingButtons = true; v.speeds = AVPlaybackSpeed.systemDefaultSpeeds; v.player = player; return v }
    func updateNSView(_ v: AVPlayerView, context: Context) { if v.player !== player { v.player = player } }
}
