import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI
import WSCore

struct Region: Equatable, Sendable { var display: String, rect: CGRect }
struct ShotWindow: Identifiable, Equatable, Sendable { var id: CGWindowID, app: String, title: String }

@MainActor protocol CaptureSource: AnyObject {
    /// Pass nil for the whole display. The rectangle is in points from the top left of that display.
    func display(_ uuid: String?, _ rect: CGRect?) async throws -> CGImage
    func windows() async throws -> [ShotWindow]
    func window(_ id: CGWindowID?) async throws -> (CGImage, String)
    func pick() async -> Region?
}

@MainActor final class ScreenSource: CaptureSource {
    static func content() async throws -> SCShareableContent {
        do { return try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) } catch { throw Problem("macOS did not allow screen capture. \(PermissionKind.screenRecording.howToGrant)") }
    }
    static func filter(_ uuid: String?) async throws -> SCContentFilter {
        let c = try await content(), id = uuid.flatMap(Displays.screen).map(Displays.id) ?? CGMainDisplayID()
        guard let d = c.displays.first(where: { $0.displayID == id }) ?? c.displays.first else { throw Problem("No display is available") }
        return SCContentFilter(display: d, excludingWindows: [])
    }
    static func configuration(_ f: SCContentFilter, _ rect: CGRect?) -> SCStreamConfiguration {
        let c = SCStreamConfiguration(), k = CGFloat(f.pointPixelScale), r = rect ?? CGRect(origin: .zero, size: f.contentRect.size)
        if let rect { c.sourceRect = rect }; c.width = max(2, Int(r.width * k)); c.height = max(2, Int(r.height * k)); c.showsCursor = false; c.captureResolution = .best; return c
    }
    func display(_ uuid: String?, _ rect: CGRect?) async throws -> CGImage { let f = try await Self.filter(uuid); return try await SCScreenshotManager.captureImage(contentFilter: f, configuration: Self.configuration(f, rect)) }
    func windows() async throws -> [ShotWindow] { try await usable().map { .init(id: $0.windowID, app: $0.owningApplication?.applicationName ?? "App", title: $0.title ?? "") } }
    /// Front to back, as the window server lists them.
    private func usable() async throws -> [SCWindow] {
        let order = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []).compactMap { $0[kCGWindowNumber] as? CGWindowID }
        let list = try await Self.content().windows.filter { $0.windowLayer == 0 && $0.owningApplication?.processID != getpid() && $0.frame.width > 60 && $0.frame.height > 60 }
        return list.sorted { (order.firstIndex(of: $0.windowID) ?? .max) < (order.firstIndex(of: $1.windowID) ?? .max) }
    }
    func window(_ id: CGWindowID?) async throws -> (CGImage, String) {
        let all = try await usable(); guard let w = id == nil ? all.first : all.first(where: { $0.windowID == id }) else { throw Problem("That window is not on screen") }
        let f = SCContentFilter(desktopIndependentWindow: w), c = Self.configuration(f, nil); c.ignoreShadowsSingleWindow = true
        return (try await SCScreenshotManager.captureImage(contentFilter: f, configuration: c), w.owningApplication?.applicationName ?? "")
    }
    private var picker: RegionPicker?
    func pick() async -> Region? { let p = RegionPicker(); picker = p; defer { picker = nil }; return await p.pick() }
}

/// Draws its own picture. For tests and demo data.
@MainActor final class SimulatedScreen: CaptureSource {
    var picture: CGImage; var region: Region? = .init(display: "UUID-A", rect: .init(x: 40, y: 30, width: 200, height: 120))
    init() {
        let c = CGContext(data: nil, width: 640, height: 400, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for (n, h) in [0xEFE7D6, 0x153D32, 0xC6AD82, 0x57232D].enumerated() { c.setFillColor(.init(srgbRed: CGFloat(h >> 16) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1)); c.fill(CGRect(x: n * 60, y: n * 40, width: 640 - n * 120, height: 400 - n * 80)) }
        picture = c.makeImage()!
    }
    func display(_ uuid: String?, _ rect: CGRect?) async throws -> CGImage { rect.flatMap { picture.cropping(to: $0) } ?? picture }
    func windows() async throws -> [ShotWindow] { [.init(id: 1, app: "Editor", title: "Notes")] }
    func window(_ id: CGWindowID?) async throws -> (CGImage, String) { (picture, "Editor") }
    func pick() async -> Region? { region }
}

/// Dims every screen and lets the user drag a rectangle. Escape cancels.
@MainActor final class RegionPicker {
    private var panels: [FloatingPanel] = [], keys: Any?, reply: CheckedContinuation<Region?, Never>?
    func pick() async -> Region? {
        await withCheckedContinuation { c in
            reply = c
            for s in NSScreen.screens {
                let p = FloatingPanel(s.frame, level: .screenSaver, movable: false), v = DragView(frame: CGRect(origin: .zero, size: s.frame.size)), id = Displays.uuid(Displays.id(of: s)); p.takesKey = true; p.hasShadow = false; p.sharingType = .none
                v.done = { [weak self] r in self?.finish(r.map { Region(display: id, rect: $0) }) }; p.contentView = v; p.orderFrontRegardless(); panels.append(p)
            }
            panels.first?.makeKey(); NSCursor.crosshair.push()
            keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in if e.keyCode == 53 { self?.finish(nil); return nil }; return e }
        }
    }
    private func finish(_ r: Region?) {
        NSCursor.pop(); if let keys { NSEvent.removeMonitor(keys) }; keys = nil; panels.forEach { $0.close() }; panels = []
        // One frame for the window server to remove the overlay before the capture.
        let c = reply; reply = nil; Task { try? await Task.sleep(for: .milliseconds(60)); c?.resume(returning: r) }
    }
    final class DragView: NSView {
        var done: (CGRect?) -> Void = { _ in }; private var from: CGPoint?, to: CGPoint?
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        private var rect: CGRect? { guard let a = from, let b = to else { return nil }; return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y)).intersection(bounds) }
        override func mouseDown(with e: NSEvent) { from = convert(e.locationInWindow, from: nil); to = from }
        override func mouseDragged(with e: NSEvent) { to = convert(e.locationInWindow, from: nil); needsDisplay = true }
        override func mouseUp(with e: NSEvent) { let r = rect; done(r.flatMap { $0.width >= 4 && $0.height >= 4 ? $0.integral : nil }) }
        override func draw(_ d: NSRect) {
            NSColor.black.withAlphaComponent(0.35).setFill(); bounds.fill()
            guard let r = rect else { return }
            NSColor.clear.setFill(); r.fill(using: .copy); NSColor.white.setStroke(); NSBezierPath(rect: r.insetBy(dx: -0.5, dy: -0.5)).stroke()
            let s = NSAttributedString(string: " \(Int(r.width)) × \(Int(r.height)) ", attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white, .backgroundColor: NSColor.black]); s.draw(at: CGPoint(x: r.minX, y: r.maxY + 20 < bounds.maxY ? r.maxY + 4 : r.minY + 4))
        }
    }
}
