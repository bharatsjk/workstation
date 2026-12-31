import AppKit
import AVFoundation
import SwiftUI
import WSCore

enum LiveStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case contours, dial, tide, video
    var id: String { rawValue }
    var title: String { switch self { case .contours: "Contours"; case .dial: "Dial"; case .tide: "Tide"; case .video: "Video" } }
    var note: String { switch self { case .contours: "Slow brass lines on racing green"; case .dial: "A quiet clock face"; case .tide: "Lines that part around the pointer"; case .video: "Your own looping video, without sound" } }
}

/// When a live wallpaper may move. Every reason to stop wins over the wish to play.
struct PlaybackPolicy: Equatable, Sendable {
    var onBattery = false, allowBattery = false, lowPower = false, covered = false, asleep = false, reduceMotion = false
    var pause: String? {
        asleep ? "Paused while the display sleeps" : covered ? "Paused while windows cover the desktop" : lowPower ? "Paused in Low Power Mode" : onBattery && !allowBattery ? "Paused on battery" : reduceMotion ? "Paused by Reduce Motion" : nil
    }
    var plays: Bool { pause == nil }
}

@MainActor @Observable final class StageState { var running = false; @ObservationIgnored var frames = 0; @ObservationIgnored var clock = 0.0; @ObservationIgnored var last: Date? }

enum Waves {
    /// Height of one line. The pointer pushes nearby lines away, which makes Tide interactive.
    static func y(_ x: Double, line: Double, time: Double, height: Double, pointer: CGPoint?) -> Double {
        let base = line * height, y = base + height * 0.035 * (sin(x * 0.0042 + time * 0.16 + line * 5) + 0.6 * sin(x * 0.0091 - time * 0.11 + line * 11))
        guard let p = pointer else { return y }
        let dx = x - p.x, dy = y - p.y, d = (dx * dx + dy * dy) / 32_400
        return y + (dy >= 0 ? 1 : -1) * 90 * exp(-d)
    }
}

struct LiveArt: View {
    let style: LiveStyle, state: StageState, pointer: () -> CGPoint?
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20, paused: !state.running)) { t in
            Canvas(opaque: true) { c, s in
                // Own clock, so pausing and resuming continues instead of jumping.
                if state.running, let l = state.last { state.clock += min(t.date.timeIntervalSince(l), 0.2) }; state.last = state.running ? t.date : nil; state.frames += 1
                let time = state.clock, green = Color(hex: 0x153D32), brass = Color(hex: 0xC6AD82)
                c.fill(Path(CGRect(origin: .zero, size: s)), with: .color(style == .dial ? Color(hex: 0x101010) : green))
                if style == .dial {
                    let r = min(s.width, s.height) * 0.3, m = CGPoint(x: s.width / 2, y: s.height / 2), p = Calendar.current.dateComponents([.hour, .minute, .second], from: t.date)
                    for i in 0..<60 { let a = Double(i) * .pi / 30, l = i % 5 == 0 ? 0.90 : 0.96; c.stroke(Path { $0.move(to: at(m, r, a)); $0.addLine(to: at(m, r * l, a)) }, with: .color(brass.opacity(i % 5 == 0 ? 0.9 : 0.4)), lineWidth: i % 5 == 0 ? 2.5 : 1) }
                    let sec = Double(p.second ?? 0), min = Double(p.minute ?? 0) + sec / 60, hour = Double((p.hour ?? 0) % 12) + min / 60
                    for (a, l, w) in [(hour * .pi / 6, 0.5, 5.0), (min * .pi / 30, 0.76, 3), (sec * .pi / 30, 0.82, 1)] { c.stroke(Path { $0.move(to: m); $0.addLine(to: at(m, r * l, a)) }, with: .color(w == 1 ? brass : Color(hex: 0xF2EDE3)), style: .init(lineWidth: w, lineCap: .round)) }
                } else {
                    let p = style == .tide ? pointer() : nil
                    let n = max(6, min(26, Int(s.height / 12)))
                    for i in 0...n { let l = Double(i) / Double(n); c.stroke(Path { path in for x in Swift.stride(from: 0, through: s.width + 14, by: 14) { let q = CGPoint(x: x, y: Waves.y(x, line: l, time: time, height: s.height, pointer: p)); x == 0 ? path.move(to: q) : path.addLine(to: q) } }, with: .color(brass.opacity(0.16 + 0.3 * abs(sin(l * 9)))), lineWidth: 1.2) }
                }
            }
        }
    }
    private func at(_ c: CGPoint, _ r: Double, _ a: Double) -> CGPoint { .init(x: c.x + sin(a) * r, y: c.y - cos(a) * r) }
}

/// Windows that sit between the wallpaper and the desktop icons, or just above the icons to cover them.
@MainActor @Observable final class Stage {
    private(set) var policy = PlaybackPolicy()
    let state = StageState()
    @ObservationIgnored private(set) var windows: [String: NSWindow] = [:]
    @ObservationIgnored private(set) var player: AVQueuePlayer?
    @ObservationIgnored private var looper: AVPlayerLooper?
    @ObservationIgnored private var holds: [() -> Void] = []
    @ObservationIgnored var backend: DesktopBackend
    /// False in tests, so nothing appears on the real desktop.
    @ObservationIgnored let shows: Bool
    private(set) var style: LiveStyle?
    private(set) var hidesIcons = false
    init(backend: DesktopBackend, shows: Bool) { self.backend = backend; self.shows = shows }

    static func level(hidesIcons: Bool) -> NSWindow.Level { .init(Int(CGWindowLevelForKey(hidesIcons ? .desktopIconWindow : .desktopWindow)) + 1) }
    func set(style: LiveStyle?, video: URL?, hidesIcons: Bool, allowBattery: Bool) throws {
        if style == .video { guard let video, FileManager.default.fileExists(atPath: video.path) else { throw Problem("Choose a video for the wallpaper first") } }
        tearDown(); self.style = style; self.hidesIcons = hidesIcons; policy.allowBattery = allowBattery
        guard style != nil || hidesIcons else { return }
        if style == .video, let video { let p = AVQueuePlayer(); p.isMuted = true; p.preventsDisplaySleepDuringVideoPlayback = false; looper = AVPlayerLooper(player: p, templateItem: AVPlayerItem(url: video)); player = p }
        for d in backend.displays() { windows[d.id] = window(d) }
        observe(); refresh()
    }
    private func window(_ d: DisplayInfo) -> NSWindow {
        let f = Displays.screen(d.id)?.frame ?? d.frame, w = NSWindow(contentRect: f, styleMask: .borderless, backing: .buffered, defer: true)
        w.level = Self.level(hidesIcons: hidesIcons); w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]; w.isReleasedWhenClosed = false; w.hasShadow = false; w.canHide = false
        // Over the icons it must catch clicks, or hidden icons would still open.
        w.ignoresMouseEvents = !hidesIcons
        if let player { let v = NSView(), l = AVPlayerLayer(player: player); l.videoGravity = .resizeAspectFill; v.wantsLayer = true; v.layer = l; w.contentView = v }
        else if let style { w.contentView = NSHostingView(rootView: LiveArt(style: style, state: state) { [weak w] in guard let w else { return nil }; let m = NSEvent.mouseLocation; return w.frame.contains(m) ? CGPoint(x: m.x - w.frame.minX, y: w.frame.maxY - m.y) : nil }) }
        else { let v = NSView(); v.wantsLayer = true; v.layer?.contentsGravity = .resizeAspectFill; v.layer?.backgroundColor = NSColor(white: 0.1, alpha: 1).cgColor; if let u = backend.wallpaper(d.id) { v.layer?.contents = try? ImageTools.load(u, maxPixels: Int(max(f.width, f.height) * 2)) }; w.contentView = v }
        if shows { w.orderFrontRegardless(); if let out = Self.framesFile { measure(w, out) } }
        return w
    }
    private static let framesFile = ProcessInfo.processInfo.environment["WORKSTATION_ART_FRAMES"]
    private var measuring: Bool { Self.framesFile != nil }
    /// Used by scripts/measure.py. Keeps drawing when covered or locked. Leaves three points at the bottom of the screen visible, so full-size drawing runs without covering anything, and records the frame count.
    private func measure(_ w: NSWindow, _ out: String) {
        w.level = .statusBar; w.ignoresMouseEvents = true; w.setFrameOrigin(.init(x: w.frame.minX, y: w.frame.minY - w.frame.height + 3))
        let t = Task { [weak self] in while !Task.isCancelled, let self { try? "\(self.state.frames)".write(toFile: out, atomically: true, encoding: .utf8); try? await Task.sleep(for: .seconds(2)) } }
        holds.append { t.cancel() }
    }
    private func observe() {
        guard style != nil else { return }
        let ws = NSWorkspace.shared.notificationCenter, nc = NotificationCenter.default
        func on(_ c: NotificationCenter, _ n: Notification.Name, _ f: @escaping @MainActor (Stage) -> Void) { let t = c.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { if let self { f(self) } } }; holds.append { c.removeObserver(t) } }
        on(ws, NSWorkspace.screensDidSleepNotification) { $0.policy.asleep = true; $0.refresh() }; on(ws, NSWorkspace.screensDidWakeNotification) { $0.policy.asleep = false; $0.refresh() }
        on(ws, NSWorkspace.sessionDidResignActiveNotification) { $0.policy.asleep = true; $0.refresh() }; on(ws, NSWorkspace.sessionDidBecomeActiveNotification) { $0.policy.asleep = false; $0.refresh() }
        on(nc, NSWindow.didChangeOcclusionStateNotification) { $0.refresh() }; on(nc, .NSProcessInfoPowerStateDidChange) { $0.refresh() }
        if shows {
            let me = Unmanaged.passUnretained(self).toOpaque()
            if let s = IOPSNotificationCreateRunLoopSource({ p in let me = Unmanaged<Stage>.fromOpaque(p!).takeUnretainedValue(); MainActor.assumeIsolated { me.refresh() } }, me)?.takeRetainedValue() { CFRunLoopAddSource(CFRunLoopGetMain(), s, .defaultMode); holds.append { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .defaultMode) } }
        }
    }
    func refresh() {
        policy.onBattery = backend.onBattery; policy.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled; policy.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shows { policy.covered = !measuring && !windows.values.contains { $0.occlusionState.contains(.visible) } }
        apply()
    }
    /// Split out so tests can drive the policy directly.
    func apply(_ p: PlaybackPolicy? = nil) { if let p { policy = p }; let run = style != nil && policy.plays; if state.running != run { state.running = run }; run ? player?.play() : player?.pause() }
    func tearDown() {
        holds.forEach { $0() }; holds = []; player?.pause(); looper?.disableLooping(); looper = nil; player = nil; state.running = false
        windows.values.forEach { $0.contentView = nil; $0.close() }; windows = [:]; style = nil; hidesIcons = false
    }
}
