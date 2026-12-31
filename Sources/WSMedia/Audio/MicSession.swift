import AVFoundation
import WSCore

/// One capture session for the level meter, listening to yourself and recording. Exists only while in use.
@MainActor @Observable final class MicSession: NSObject {
    private(set) var level: Double?
    private(set) var recording: URL?
    private(set) var started: Date?
    var isRunning: Bool { session != nil }
    @ObservationIgnored private var session: AVCaptureSession?
    @ObservationIgnored private var file: AVCaptureAudioFileOutput?
    @ObservationIgnored private var preview: AVCaptureAudioPreviewOutput?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var finished: CheckedContinuation<Void, Error>?

    func start(device uid: String?) throws {
        guard session == nil else { return }
        guard let d = uid.flatMap({ AVCaptureDevice(uniqueID: $0) }) ?? AVCaptureDevice.default(for: .audio) else { throw Problem("No microphone is connected") }
        let s = AVCaptureSession(), f = AVCaptureAudioFileOutput(), p = AVCaptureAudioPreviewOutput(); p.volume = 0
        let i = try AVCaptureDeviceInput(device: d)
        guard s.canAddInput(i), s.canAddOutput(f) else { throw Problem("\(d.localizedName) is not available") }
        s.addInput(i); s.addOutput(f); if s.canAddOutput(p) { s.addOutput(p) }
        session = s; file = f; preview = p; s.startRunning()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in MainActor.assumeIsolated {
            self?.level = self?.file?.connections.first?.audioChannels.first.map { Self.fraction($0.averagePowerLevel) }
        } }
    }
    /// -60 dB and below is silence.
    nonisolated static func fraction(_ db: Float) -> Double { min(max((Double(db) + 60) / 60, 0), 1) }
    var listening: Bool { get { access(keyPath: \.listening); return (preview?.volume ?? 0) > 0 } set { withMutation(keyPath: \.listening) { preview?.volume = newValue ? 1 : 0 } } }
    func record(to url: URL) throws {
        guard let file, recording == nil else { throw Problem("Already recording") }
        file.startRecording(to: url, outputFileType: .m4a, recordingDelegate: self); recording = url; started = .now
    }
    func stopRecording() async throws -> URL {
        guard let url = recording, let file else { throw Problem("Nothing is recording") }
        defer { recording = nil; started = nil }
        try await withCheckedThrowingContinuation { finished = $0; file.stopRecording() }
        return url
    }
    func stop() { timer?.invalidate(); timer = nil; if recording != nil { file?.stopRecording(); recording = nil; started = nil }; session?.stopRunning(); session = nil; file = nil; preview = nil; level = nil }
}
extension MicSession: AVCaptureFileOutputRecordingDelegate {
    nonisolated func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL, from c: [AVCaptureConnection], error: Error?) {
        Task { @MainActor in let k = finished; finished = nil; if let error { k?.resume(throwing: error) } else { k?.resume() } }
    }
}
