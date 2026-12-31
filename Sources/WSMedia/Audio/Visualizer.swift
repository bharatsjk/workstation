import AppKit
import SwiftUI
import WSCore

/// Draws only while visible. Hiding it stops the timer and the sample copy, not just the picture.
@MainActor @Observable final class Visualizer {
    private(set) var levels = [Double](repeating: 0, count: 24)
    @ObservationIgnored private(set) var frames = 0
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored weak var source: SoundProcessor? { didSet { oldValue?.wantsSamples = false; source?.wantsSamples = isRunning } }
    var isRunning: Bool { timer != nil }
    var visible = false { didSet {
        guard visible != oldValue else { return }
        timer?.invalidate(); timer = nil; source?.wantsSamples = visible
        if visible { let t = Timer(timeInterval: 1 / 24, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }; t.tolerance = 0.01; RunLoop.main.add(t, forMode: .common); timer = t }
        else { levels = .init(repeating: 0, count: 24) }
    } }
    private func tick() {
        frames += 1; guard let s = source else { return }
        let now = Spectrum.levels(s.latest()); levels = zip(levels, now).map { max($1, $0 * 0.82) }
    }
}
struct VisualizerView: View {
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var still
    let model: Visualizer
    var body: some View {
        Canvas { c, s in
            let w = s.width / Double(model.levels.count)
            for (i, v) in model.levels.enumerated() { let h = max(1, v * s.height); c.fill(Path(CGRect(x: Double(i) * w + 1, y: s.height - h, width: max(1, w - 2), height: h)), with: .color(theme.accent)) }
        }.background(OnScreen { model.visible = $0 && !still }).accessibilityLabel("Audio visualizer")
    }
}

/// Reports whether a view can actually be seen: in a window, not closed, not covered, not minimized.
struct OnScreen: NSViewRepresentable {
    let changed: @MainActor (Bool) -> Void
    func makeNSView(context: Context) -> Probe { let p = Probe(); p.changed = changed; return p }
    func updateNSView(_ v: Probe, context: Context) { v.changed = changed }
    static func dismantleNSView(_ v: Probe, coordinator: ()) { v.report(false) }
    final class Probe: NSView {
        var changed: (@MainActor (Bool) -> Void)?, token: NSObjectProtocol?, last: Bool?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow(); if let token { NotificationCenter.default.removeObserver(token) }; token = nil
            guard let window else { report(false); return }
            token = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.check() } }
            check()
        }
        func check() { report(window?.occlusionState.contains(.visible) == true) }
        func report(_ v: Bool) { guard v != last else { return }; last = v; let f = changed; DispatchQueue.main.async { f?(v) } }
        deinit { if let token { NotificationCenter.default.removeObserver(token) } }
    }
}
