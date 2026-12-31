import AppKit
import ScreenCaptureKit
import SwiftUI
import WSCore

/// Borderless panel that floats without taking focus.
final class FloatingPanel: NSPanel {
    var takesKey = false
    init(_ frame: CGRect, level: NSWindow.Level = .floating, movable: Bool = true) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: true)
        self.level = level; isOpaque = false; backgroundColor = .clear; hasShadow = true; isMovableByWindowBackground = movable
        hidesOnDeactivate = false; isReleasedWhenClosed = false; collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }
    override var canBecomeKey: Bool { takesKey }
}

/// Watches drags only while the option is on. Mouse monitors need no permission. Moving the window does.
@MainActor final class EdgeSnapper {
    private var monitors: [Any] = [], start: WindowInfo?, ghost: FloatingPanel?, zone: (Placement, DisplayInfo)?
    private weak var module: WindowsModule?
    init(module: WindowsModule) {
        self.module = module
        func on(_ m: NSEvent.EventTypeMask, _ f: @escaping @MainActor () -> Void) { NSEvent.addGlobalMonitorForEvents(matching: m) { _ in MainActor.assumeIsolated { f() } }.map { monitors.append($0) } }
        on(.leftMouseDown) { [weak self] in self?.start = nil; self?.zone = nil }
        on(.leftMouseDragged) { [weak self] in self?.dragged() }
        on(.leftMouseUp) { [weak self] in self?.dropped() }
    }
    private func dragged() {
        guard let module, module.suite.permissions.isGranted(.accessibility), let h = NSScreen.screens.first?.frame.height else { return }
        let m = NSEvent.mouseLocation, p = CGPoint(x: m.x, y: h - m.y), displays = module.backend.displays()
        // Reading the window costs an Accessibility call, so do it once at the start and once at an edge.
        if start == nil { start = try? module.backend.focused() }
        guard let d = displays.first(where: { $0.frame.insetBy(dx: -1, dy: -1).contains(p) }), let z = Tiling.snap(at: p, on: d),
              let s = start, let now = try? module.backend.focused(), now.id == s.id, now.frame.origin != s.frame.origin, abs(now.frame.width - s.frame.width) < 2 else { zone = nil; ghost?.orderOut(nil); return }
        zone = (z, d)
        let f = Tiling.flip(Tiling.frame(z.unit, in: d.visible, gap: module.gap), mainHeight: h)
        if ghost == nil {
            let g = FloatingPanel(f, movable: false); g.ignoresMouseEvents = true; g.hasShadow = false
            let v = NSView(); v.wantsLayer = true; v.layer?.cornerRadius = 10; v.layer?.borderWidth = 2; v.layer?.borderColor = NSColor(white: 0.95, alpha: 0.9).cgColor; v.layer?.backgroundColor = NSColor(white: 0.5, alpha: 0.18).cgColor
            g.contentView = v; ghost = g
        }
        ghost?.setFrame(f, display: true); ghost?.orderFrontRegardless()
    }
    private func dropped() {
        ghost?.orderOut(nil); defer { start = nil; zone = nil }
        guard let module, let (p, d) = zone, let w = try? module.backend.focused() else { return }
        try? module.place(w, p, on: d)
    }
    func stop() { monitors.forEach(NSEvent.removeMonitor); monitors = []; ghost?.close(); ghost = nil }
}

// MARK: Pins

/// Our own floating windows. Other apps' windows cannot be raised above the rest with public API, so a pin shows a picture of them.
@MainActor @Observable final class PinBoard {
    @MainActor @Observable final class Pin: Identifiable {
        let id = UUID(), title: String; var image: CGImage?; var opacity = 1.0 { didSet { let v = min(max(opacity, 0.2), 1); if v != opacity { opacity = v }; panel?.alphaValue = v } }
        @ObservationIgnored var panel: FloatingPanel?
        @ObservationIgnored var stream: LiveView?
        init(_ title: String, _ image: CGImage?) { self.title = title; self.image = image }
    }
    private(set) var pins: [Pin] = []
    /// False in tests, where nothing may appear on screen.
    @ObservationIgnored var shows = true

    @discardableResult func pin(_ image: CGImage?, title: String, size: CGSize, at origin: CGPoint? = nil) -> Pin {
        let p = Pin(title, image), k = min(1, 420 / max(size.width, size.height, 1)), s = CGSize(width: max(80, size.width * k), height: max(60, size.height * k))
        let area = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1200, height: 800)
        let panel = FloatingPanel(CGRect(origin: origin ?? CGPoint(x: area.maxX - s.width - 24, y: area.maxY - s.height - 24 - CGFloat(pins.count) * 28), size: s))
        panel.contentAspectRatio = s; panel.contentView = NSHostingView(rootView: PinView(pin: p) { [weak self] in self?.close(p) })
        p.panel = panel; pins.append(p); if shows { panel.orderFrontRegardless() }
        return p
    }
    func pinLive(pid: pid_t, title: String, frame: CGRect) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let w = content.windows.first(where: { $0.owningApplication?.processID == pid && $0.title == title }) ?? content.windows.first(where: { $0.owningApplication?.processID == pid && WindowsModule.near($0.frame, frame) }) else { throw Problem("macOS does not offer that window for capture") }
        let p = pin(nil, title: title, size: w.frame.size)
        let live = LiveView { [weak p] in p?.image = $0 }
        do { try await live.start(w) } catch { close(p); throw error }
        p.stream = live
    }
    func close(_ p: Pin) { p.stream?.stop(); p.panel?.close(); p.panel = nil; pins.removeAll { $0.id == p.id } }
    func closeAll() { pins.forEach(close) }
}

/// Low-rate stream of one window.
final class LiveView: NSObject, SCStreamOutput, @unchecked Sendable {
    private var stream: SCStream?; private let frame: @MainActor (CGImage) -> Void; private let context = CIContext()
    init(_ frame: @escaping @MainActor (CGImage) -> Void) { self.frame = frame }
    func start(_ w: SCWindow) async throws {
        let c = SCStreamConfiguration(), k = min(1, 840 / max(w.frame.width, w.frame.height))
        c.width = Int(w.frame.width * k); c.height = Int(w.frame.height * k); c.minimumFrameInterval = CMTime(value: 1, timescale: 5); c.showsCursor = false; c.queueDepth = 3
        let s = SCStream(filter: .init(desktopIndependentWindow: w), configuration: c, delegate: nil)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: .global(qos: .utility)); try await s.startCapture(); stream = s
    }
    func stop() { let s = stream; stream = nil; Task { try? await s?.stopCapture() } }
    func stream(_ stream: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let px = b.imageBuffer, let img = context.createCGImage(CIImage(cvPixelBuffer: px), from: CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(px), height: CVPixelBufferGetHeight(px))) else { return }
        Task { @MainActor in frame(img) }
    }
}

struct PinView: View {
    let pin: PinBoard.Pin, close: () -> Void
    @State private var hover = false
    var body: some View {
        ZStack(alignment: .top) {
            if let i = pin.image { Image(decorative: i, scale: 1).resizable() } else { Color.black; Text("Waiting for a picture").foregroundStyle(.white).frame(maxHeight: .infinity) }
            if hover {
                HStack(spacing: 8) {
                    Button(action: close) { Image(systemName: "xmark") }.buttonStyle(.plain).help("Close pin").accessibilityLabel("Close pin")
                    Slider(value: .init(get: { pin.opacity }, set: { pin.opacity = $0 }), in: 0.2...1).controlSize(.mini).accessibilityLabel("Opacity")
                }.padding(8).foregroundStyle(.white).background(.black.opacity(0.7))
            }
        }
        .clipShape(.rect(cornerRadius: 8)).onHover { hover = $0 }.accessibilityLabel("Pinned: \(pin.title)")
    }
}

// MARK: Switcher

/// Opt-in window switcher. Does not replace Command-Tab. Bind a shortcut to `windows.switcher`.
@MainActor final class Switcher {
    private unowned let module: WindowsModule; private var panel: FloatingPanel?, keys: Any?
    init(module: WindowsModule) { self.module = module }
    func open() throws {
        close()
        let list = try module.backend.windows(), model = SwitcherModel(list)
        let area = NSScreen.main?.visibleFrame ?? .zero, size = CGSize(width: 620, height: 440)
        let p = FloatingPanel(CGRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height), level: .modalPanel); p.takesKey = true
        let done: (WindowInfo?) -> Void = { [weak self] w in self?.close(); if let w { try? self?.module.backend.raise(w.id) } }
        p.contentView = NSHostingView(rootView: SwitcherView(model: model, done: done).environment(\.theme, module.suite.themes.resolve(systemIsDark: NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)))
        p.makeKeyAndOrderFront(nil); panel = p
        keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard self?.panel?.isKeyWindow == true else { return e }
            switch e.keyCode { case 125, 48: model.move(e.modifierFlags.contains(.shift) ? -1 : 1); return nil; case 126: model.move(-1); return nil; case 36: done(model.current); return nil; case 53: done(nil); return nil; default: return e }
        }
        if module.suite.permissions.isGranted(.screenRecording) { Task { await model.loadThumbnails() } }
    }
    func close() { panel?.close(); panel = nil; if let keys { NSEvent.removeMonitor(keys) }; keys = nil }
}
@MainActor @Observable final class SwitcherModel {
    let all: [WindowInfo]; var query = "" { didSet { index = 0 } }; private(set) var index: Int; var thumbs: [Int: CGImage] = [:]
    /// Starts on the second window, so opening and pressing Return goes back to the previous one.
    init(_ all: [WindowInfo]) { self.all = all; index = all.count > 1 ? 1 : 0 }
    var shown: [WindowInfo] {
        guard !query.isEmpty else { return all }
        return all.map { ($0, max(Fuzzy.score(query, $0.app), Fuzzy.score(query, $0.title))) }.filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }.map(\.0)
    }
    var current: WindowInfo? { shown.indices.contains(index) ? shown[index] : nil }
    func move(_ n: Int) { let c = shown.count; if c > 0 { index = (index + n + c) % c } }
    func loadThumbnails() async {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) else { return }
        for w in all.prefix(30) {
            guard let s = content.windows.first(where: { $0.owningApplication?.processID == w.pid && WindowsModule.near($0.frame, w.frame) }) else { continue }
            let c = SCStreamConfiguration(), k = 160 / max(s.frame.width, s.frame.height, 1); c.width = max(1, Int(s.frame.width * k)); c.height = max(1, Int(s.frame.height * k)); c.showsCursor = false
            thumbs[w.id] = try? await SCScreenshotManager.captureImage(contentFilter: .init(desktopIndependentWindow: s), configuration: c)
        }
    }
}
struct SwitcherView: View {
    @Environment(\.theme) private var theme
    @Bindable var model: SwitcherModel; let done: (WindowInfo?) -> Void
    @FocusState private var focused: Bool
    var body: some View {
        VStack(spacing: 0) {
            TextField("Find a window", text: $model.query).textFieldStyle(.plain).font(.title3).padding(16).focused($focused)
            Rectangle().fill(theme.line).frame(height: 1)
            ScrollViewReader { s in ScrollView { LazyVStack(spacing: 2) {
                ForEach(Array(model.shown.enumerated()), id: \.element.id) { i, w in
                    Button { done(w) } label: {
                        HStack(spacing: 12) {
                            Group {
                                if let t = model.thumbs[w.id] { Image(decorative: t, scale: 1).resizable().scaledToFit() }
                                else if let icon = NSRunningApplication(processIdentifier: w.pid)?.icon { Image(nsImage: icon).resizable().scaledToFit() }
                                else { Image(systemName: "macwindow").foregroundStyle(theme.inkSoft) }
                            }.frame(width: 56, height: 36)
                            VStack(alignment: .leading) { Text(w.title.isEmpty ? w.app : w.title).lineLimit(1); Text(w.app).font(.caption).foregroundStyle(theme.inkSoft) }
                            Spacer(); if w.minimized { Tag("Minimized", symbol: "minus") }
                        }.padding(8).background(i == model.index ? theme.hover : .clear, in: .rect(cornerRadius: 6)).overlay(alignment: .leading) { if i == model.index { Rectangle().fill(theme.accent).frame(width: 2) } }.contentShape(.rect)
                    }.buttonStyle(.plain).id(i).accessibilityAddTraits(i == model.index ? .isSelected : [])
                }
            }.padding(8) }.onChange(of: model.index) { _, i in s.scrollTo(i) } }
            if model.shown.isEmpty { Text("No matching window").foregroundStyle(theme.inkSoft).padding() }
        }.foregroundStyle(theme.ink).floatingSurface(theme).onAppear { focused = true }
    }
}
