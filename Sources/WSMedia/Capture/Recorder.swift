import AppKit
import AVFoundation
import Carbon.HIToolbox
import ScreenCaptureKit
import SwiftUI
import WSCore

struct RecordingOptions: Codable, Equatable, Sendable { var systemAudio = false, microphone = false, clicks = true, cursor = true, fps = 30 }

/// Screen recording through ScreenCaptureKit's own file writer.
@MainActor @Observable final class Recorder: NSObject {
    private(set) var file: URL?
    private(set) var started: Date?
    @ObservationIgnored private var stream: SCStream?
    @ObservationIgnored private var finished: CheckedContinuation<Void, Error>?
    @ObservationIgnored private var early: Result<Void, Error>?
    @ObservationIgnored var failed: (String) -> Void = { _ in }
    static func configure(_ c: SCStreamConfiguration, _ o: RecordingOptions) {
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(min(max(o.fps, 5), 60))); c.showsCursor = o.cursor; c.showMouseClicks = o.clicks; c.capturesAudio = o.systemAudio; c.excludesCurrentProcessAudio = true; c.captureMicrophone = o.microphone
        // H.264 needs even sizes.
        c.width &= ~1; c.height &= ~1
    }
    func start(to url: URL, region: Region?, _ o: RecordingOptions) async throws {
        guard stream == nil else { throw Problem("A recording is already running") }
        let f = try await ScreenSource.filter(region?.display), c = ScreenSource.configuration(f, region?.rect); Self.configure(c, o)
        let r = SCRecordingOutputConfiguration(); r.outputURL = url; r.outputFileType = .mp4; r.videoCodecType = .h264
        let s = SCStream(filter: f, configuration: c, delegate: self); try s.addRecordingOutput(SCRecordingOutput(configuration: r, delegate: self)); early = nil
        try await s.startCapture(); stream = s; file = url; started = .now
    }
    func stop() async throws -> URL {
        guard let s = stream, let u = file else { throw Problem("Nothing is recording") }
        stream = nil; file = nil; started = nil
        try? await s.stopCapture()
        if let early { try early.get() } else { try await withCheckedThrowingContinuation { finished = $0 } }
        return u
    }
    private func end(_ r: Result<Void, Error>) { if let k = finished { finished = nil; k.resume(with: r) } else { early = r } }
}
extension Recorder: SCRecordingOutputDelegate, SCStreamDelegate {
    nonisolated func recordingOutputDidFinishRecording(_ o: SCRecordingOutput) { Task { @MainActor in end(.success(())) } }
    nonisolated func recordingOutput(_ o: SCRecordingOutput, didFailWithError e: Error) { Task { @MainActor in end(.failure(e)) } }
    nonisolated func stream(_ s: SCStream, didStopWithError e: Error) { Task { @MainActor in guard stream != nil else { return }; stream = nil; file = nil; started = nil; failed(e.localizedDescription) } }
}

/// The camera in a small floating window, so it appears in the recording like anything else on screen.
@MainActor final class CameraPanel {
    private var panel: FloatingPanel?, session: AVCaptureSession?
    var isOpen: Bool { panel != nil }
    func open() throws {
        guard let d = AVCaptureDevice.default(for: .video) else { throw Problem("No camera is connected") }
        let s = AVCaptureSession(), i = try AVCaptureDeviceInput(device: d); guard s.canAddInput(i) else { throw Problem("The camera is in use") }; s.addInput(i)
        let area = NSScreen.main?.visibleFrame ?? .zero, p = FloatingPanel(CGRect(x: area.maxX - 224, y: area.minY + 24, width: 200, height: 200)), v = NSView(), l = AVCaptureVideoPreviewLayer(session: s)
        l.videoGravity = .resizeAspectFill; l.cornerRadius = 100; l.masksToBounds = true; l.frame = CGRect(x: 0, y: 0, width: 200, height: 200); l.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]; v.wantsLayer = true; v.layer?.addSublayer(l); p.contentView = v
        p.orderFrontRegardless(); panel = p; session = s; Task.detached { s.startRunning() }
    }
    func close() { let s = session; session = nil; panel?.close(); panel = nil; Task.detached { s?.stopRunning() } }
}

enum KeystrokeFilter {
    /// Nil means show nothing. Password fields turn on secure input, which hides everything, shortcuts included.
    static func label(keyCode: UInt16, characters: String, flags: NSEvent.ModifierFlags, secureInput: Bool, showTyping: Bool) -> String? {
        guard !secureInput else { return nil }
        var m: UInt32 = 0; if flags.contains(.command) { m |= UInt32(cmdKey) }; if flags.contains(.option) { m |= UInt32(optionKey) }; if flags.contains(.control) { m |= UInt32(controlKey) }; if flags.contains(.shift) { m |= UInt32(shiftKey) }
        let combo = KeyCombo(keyCode: UInt32(keyCode), modifiers: m).display
        // Option alone types letters such as ø, so it counts as typing.
        if m & UInt32(cmdKey | controlKey) != 0 { return combo }
        let special: Set<Int> = [kVK_Return, kVK_Tab, kVK_Delete, kVK_Escape, kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12]
        if special.contains(Int(keyCode)) { return combo }
        return showTyping && !characters.isEmpty ? characters : nil
    }
}
/// Shows shortcuts while on. Keeps only the last few labels in memory and writes nothing.
@MainActor @Observable final class KeystrokePanel {
    private(set) var labels: [String] = []
    @ObservationIgnored private var panel: FloatingPanel?
    @ObservationIgnored private var monitors: [Any] = []
    @ObservationIgnored private var fade: Task<Void, Never>?
    var isOpen: Bool { panel != nil }
    func open(showTyping: Bool) {
        let area = NSScreen.main?.visibleFrame ?? .zero, p = FloatingPanel(CGRect(x: area.midX - 220, y: area.minY + 40, width: 440, height: 64)); p.hasShadow = false; p.contentView = NSHostingView(rootView: KeystrokeView(model: self)); p.orderFrontRegardless(); panel = p
        let see: (NSEvent) -> Void = { [weak self] e in guard let l = KeystrokeFilter.label(keyCode: e.keyCode, characters: e.charactersIgnoringModifiers ?? "", flags: e.modifierFlags, secureInput: IsSecureEventInputEnabled(), showTyping: showTyping) else { return }; self?.show(l) }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { e in MainActor.assumeIsolated { see(e) } }) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { see($0); return $0 }) { monitors.append(l) }
    }
    func show(_ l: String) { labels = Array((labels + [l]).suffix(5)); fade?.cancel(); fade = Task { try? await Task.sleep(for: .seconds(1.6)); if !Task.isCancelled { labels = [] } } }
    func close() { monitors.forEach(NSEvent.removeMonitor); monitors = []; fade?.cancel(); labels = []; panel?.close(); panel = nil }
}
private struct KeystrokeView: View {
    let model: KeystrokePanel
    var body: some View { HStack(spacing: 6) { ForEach(Array(model.labels.enumerated()), id: \.offset) { Text($1).font(.system(size: 20, weight: .medium)).padding(.horizontal, 10).padding(.vertical, 6).background(.black.opacity(0.8), in: .rect(cornerRadius: 8)) } }.foregroundStyle(.white).frame(maxWidth: .infinity, maxHeight: .infinity) }
}
