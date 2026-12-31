import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WSCore

struct Shot: Codable, Identifiable, Equatable, Sendable { var id = UUID(); var path: String, date: Date, kind: String, width: Int, height: Int
    var url: URL { URL(filePath: path) }
    var isImage: Bool { ["png", "jpg", "heic", "tiff"].contains(url.pathExtension) }
}

@MainActor @Observable
final class CaptureModule: WorkstationModule {
    static let info = ModuleInfo("capture", "Capture", group: .media, symbol: "camera.viewfinder", summary: "Screenshots, recording, markup, redaction and text recognition", defaultOn: false, background: "Nothing until you start a capture")
    @ObservationIgnored let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    @ObservationIgnored var source: CaptureSource
    @ObservationIgnored let board: NSPasteboard
    let recorder = Recorder(), pins = PinBoard(), keys = KeystrokePanel()
    @ObservationIgnored let camera = CameraPanel()
    /// Open in the editor. The page shows it.
    var editing: Shot?
    private(set) var cameraOn = false
    private(set) var stitching = 0
    @ObservationIgnored private var stitcher: Stitcher?
    @ObservationIgnored private var stitchTask: Task<Void, Never>?
    @ObservationIgnored private var asGIF = false
    @ObservationIgnored private var floater: (panel: FloatingPanel, hide: Task<Void, Never>)?

    init(suite: Suite) {
        self.suite = suite; source = suite.isIsolated ? SimulatedScreen() : ScreenSource(); board = suite.isIsolated ? NSPasteboard(name: .init("workstation-" + UUID().uuidString)) : .general; pins.shows = !suite.isIsolated
        recorder.failed = { [weak self] in self?.suite.notices.post(.error, "Recording stopped", detail: $0) }
    }
    func activate() {}
    func deactivate() { stitchTask?.cancel(); stitcher = nil; pins.closeAll(); keys.close(); camera.close(); hideFloater(); if recorder.file != nil { Task { try? await recorder.stop() } }; if suite.isIsolated { board.releaseGlobally() } }

    // MARK: Preferences
    var history: [Shot] { get { suite.settings.get("private.capture.history", []) } set { suite.settings.set("private.capture.history", newValue) } }
    var folder: URL { get { suite.settings.get("private.capture.folder", String?.none).map { URL(filePath: $0) } ?? (suite.isIsolated ? suite.dataDirectory : URL.picturesDirectory).appending(path: "Workstation Captures") } set { suite.settings.set("private.capture.folder", String?.some(newValue.path)) } }
    var template: String { get { suite.settings.get("capture.name", "{type} {date} at {time}") } set { suite.settings.set("capture.name", newValue) } }
    var format: String { get { suite.settings.get("capture.format", "png") } set { suite.settings.set("capture.format", newValue) } }
    var copies: Bool { get { suite.settings.get("capture.copy", true) } set { suite.settings.set("capture.copy", newValue) } }
    var floats: Bool { get { suite.settings.get("capture.float", true) } set { suite.settings.set("capture.float", newValue) } }
    var options: RecordingOptions { get { suite.settings.get("capture.recording", .init()) } set { suite.settings.set("capture.recording", newValue) } }
    var showTyping: Bool { get { suite.settings.get("capture.typing", false) } set { suite.settings.set("capture.typing", newValue) } }

    // MARK: Actions
    private func target(_ kind: String, app: String = "", ext: String) throws -> URL {
        let n = suite.settings.get("capture.count", 0) + 1; suite.settings.set("capture.count", n)
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } catch { throw Problem("The capture folder is not available. Choose another on the Capture page") }
        return Naming.unique(folder.appending(path: Naming.expand(template, app: app, type: kind, number: n) + "." + ext))
    }
    private func remember(_ u: URL, _ kind: String, _ w: Int, _ h: Int) -> Shot { let s = Shot(path: u.path, date: .now, kind: kind, width: w, height: h); history = Array(([s] + history).prefix(200)); return s }
    @discardableResult func save(_ i: CGImage, kind: String, app: String = "") throws -> Shot {
        let u = try target(kind, app: app, ext: format); try ImageTools.write(i, to: u, type: ImageTools.type(format), quality: 0.92)
        let s = remember(u, kind, i.width, i.height); if copies { copy(i) }; if floats, !suite.isIsolated { float(i, s) }; return s
    }
    func copy(_ i: CGImage) { board.clearContents(); board.writeObjects([NSImage(cgImage: i, size: .init(width: i.width, height: i.height))]) }
    func shot(_ n: String?) throws -> Shot { guard let s = n.flatMap({ id in history.first { $0.id.uuidString == id } }) ?? history.first(where: \.isImage) else { throw Problem("There is no capture yet") }; guard FileManager.default.fileExists(atPath: s.path) else { throw Problem("\(s.url.lastPathComponent) was moved or deleted") }; return s }
    /// Writes a flattened copy. The original stays until the user trashes it.
    func export(_ s: Shot, _ marks: [Annotation], _ b: Backdrop?) throws -> Shot {
        let i = try Annotator.render(ImageTools.load(s.url), marks, backdrop: b), u = Naming.output(for: s.url, suffix: " edited", ext: format, folder: folder)
        try ImageTools.write(i, to: u, type: ImageTools.type(format), quality: 0.92); if copies { copy(i) }; return remember(u, "Edited", i.width, i.height)
    }
    private func trash(_ s: Shot) throws {
        if FileManager.default.fileExists(atPath: s.path) { if suite.isIsolated { try FileManager.default.removeItem(at: s.url) } else { try FileManager.default.trashItem(at: s.url, resultingItemURL: nil) } }
        history.removeAll { $0.id == s.id }; if editing?.id == s.id { editing = nil }
    }
    private func float(_ i: CGImage, _ s: Shot) {
        hideFloater(); let area = NSScreen.main?.visibleFrame ?? .zero, p = FloatingPanel(CGRect(x: area.maxX - 264, y: area.minY + 24, width: 240, height: 190))
        p.contentView = NSHostingView(rootView: FloatView(image: i, edit: { [weak self] in self?.hideFloater(); self?.editing = s; self?.suite.openModule("capture") }, pin: { [weak self] in self?.hideFloater(); self?.pins.pin(i, title: s.url.lastPathComponent, size: .init(width: i.width, height: i.height)) }, close: { [weak self] in self?.hideFloater() })
            .environment(\.theme, suite.themes.resolve(systemIsDark: NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)))
        p.orderFrontRegardless(); floater = (p, Task { [weak self] in try? await Task.sleep(for: .seconds(6)); if !Task.isCancelled { self?.hideFloater() } })
    }
    private func hideFloater() { floater?.hide.cancel(); floater?.panel.close(); floater = nil }
    private func region() async throws -> Region { guard let r = await source.pick() else { throw CancellationError() }; return r }

    private func toggleScroll() async throws -> CommandResult {
        if let s = stitcher { stitchTask?.cancel(); stitchTask = nil; stitcher = nil; stitching = 0; let i = try s.image(), shot = try save(i, kind: "Scrolling capture"); return .init("Saved \(shot.url.lastPathComponent)", detail: "\(i.width) × \(i.height) pixels") }
        let r = try await region(); var s = Stitcher(); _ = s.add(try await source.display(r.display, r.rect)); stitcher = s; stitching = 1
        stitchTask = Task { [weak self] in
            var misses = 0
            while !Task.isCancelled, misses < 40 {
                try? await Task.sleep(for: .milliseconds(250)); guard !Task.isCancelled, let self, let i = try? await self.source.display(r.display, r.rect), !Task.isCancelled else { return }
                if let n = self.stitcher?.add(i) { misses = 0; if n > 0 { self.stitching += 1 } } else { misses += 1 }
            }
        }
        return .init("Scroll slowly through the page", detail: "Run Scrolling capture again to finish.")
    }
    private func toggleRecording(gif: Bool, pick: Bool) async throws -> CommandResult {
        if recorder.file != nil {
            let u = try await recorder.stop(); guard asGIF else { _ = remember(u, "Recording", 0, 0); return .init("Saved \(u.lastPathComponent)", detail: u.deletingLastPathComponent().path, copyable: u.path) }
            let g = try await VideoTools.gif(u, fps: 12, width: 640), length = try await VideoTools.open(u).load(.duration).seconds; _ = remember(g, "GIF", 0, 0)
            // A GIF holds 30 seconds. The full recording stays when there was more.
            guard length <= 30.5 else { _ = remember(u, "Recording", 0, 0); return .init("Saved \(g.lastPathComponent)", detail: "It holds the first 30 seconds. The full recording is in \(u.lastPathComponent).", copyable: g.path) }
            try? FileManager.default.removeItem(at: u); return .init("Saved \(g.lastPathComponent)", copyable: g.path)
        }
        let r = pick ? try await region() : nil; asGIF = gif
        var o = options; if o.microphone, !suite.permissions.isGranted(.microphone) { guard await suite.permissions.request(.microphone) else { throw Problem("Recording your voice needs Microphone. \(PermissionKind.microphone.howToGrant)") } }
        if gif { o.systemAudio = false; o.microphone = false }
        try await recorder.start(to: target(gif ? "GIF" : "Recording", ext: "mp4"), region: r, o); return .init("Recording", detail: "Run the command again to stop.")
    }

    // MARK: Registry
    private var live: Availability { suite.isIsolated ? .unavailable("Not available with demo data") : .available }
    var commands: [Command] {
        func c(_ id: String, _ title: String, _ sub: String, _ symbol: String, inputs: [CommandInput] = [], keywords: [String] = [], permissions: [PermissionKind] = [.screenRecording], effect: SideEffect = .writesFiles, recovery: String? = "Move the file to the Trash",
               availability: @escaping @MainActor () -> Availability = { .available }, preview: (@MainActor (Inputs) async throws -> CommandPreview)? = nil, _ run: @escaping @MainActor (Inputs) async throws -> CommandResult) -> Command {
            Command("capture." + id, title, subtitle: sub, symbol: symbol, module: "capture", keywords: ["screenshot", "capture"] + keywords, inputs: inputs, permissions: permissions, effect: effect, recovery: recovery, availability: availability, preview: preview, run: run)
        }
        func saved(_ s: Shot) -> CommandResult { .init("Saved \(s.url.lastPathComponent)", detail: "\(s.width) × \(s.height) pixels" + (copies ? ", copied" : ""), copyable: s.path) }
        let has: @MainActor () -> Availability = { self.history.contains(where: \.isImage) ? .available : .unavailable("Take a screenshot first") }
        let which = CommandInput("shot", "Capture", placeholder: "Newest", optional: true), file = CommandInput("file", "Image", kind: .file)
        return [
            c("region", "Capture region", "Drag a rectangle", "crop") { _ in let r = try await self.region(); return saved(try self.save(try await self.source.display(r.display, r.rect), kind: "Screenshot")) },
            c("window", "Capture window", "The front window, without its shadow", "macwindow", inputs: [.init("window", "Window number", placeholder: "Front window", optional: true)]) { i in let (img, app) = try await self.source.window(i["window"].flatMap(CGWindowID.init)); return saved(try self.save(img, kind: "Screenshot", app: app)) },
            c("screen", "Capture full screen", "The main display", "display", inputs: [.init("display", "Display", placeholder: "Main display", optional: true)]) { i in saved(try self.save(try await self.source.display(i["display"], nil), kind: "Screenshot")) },
            c("scrolling", "Scrolling capture", "Drag a region, scroll slowly, then run it again", "arrow.up.and.down.text.horizontal") { _ in try await self.toggleScroll() },
            c("record", "Start or stop screen recording", "Uses the options on the Capture page", "record.circle", keywords: ["video"], availability: { self.live }) { _ in try await self.toggleRecording(gif: false, pick: false) },
            c("recordRegion", "Record a region", "Run Start or stop screen recording to finish", "rectangle.dashed.badge.record", keywords: ["video"], availability: { self.live }) { _ in try await self.toggleRecording(gif: false, pick: true) },
            c("recordGIF", "Record a GIF", "A region, up to 30 seconds. Run it again to stop", "photo.stack", availability: { self.live }) { _ in try await self.toggleRecording(gif: true, pick: true) },
            c("text", "Copy text from screen", "Drag over any text", "text.viewfinder", keywords: ["ocr"], effect: .changesSetting, recovery: "Copy something else") { _ in let r = try await self.region(), t = try await TextReader.read(self.source.display(r.display, r.rect)); return try self.copyText(t) },
            c("textFromImage", "Copy text from image", "Any picture file", "doc.text.viewfinder", inputs: [file], keywords: ["ocr"], permissions: [], effect: .changesSetting, recovery: "Copy something else") { i in try self.copyText(try await TextReader.read(ImageTools.load(URL(filePath: i["file"]!)))) },
            c("palette", "Colors in an image", "The six most common", "paintpalette", inputs: [file], permissions: [], effect: .none, recovery: nil) { i in let p = try Pixels(ImageTools.load(URL(filePath: i["file"]!))).palette().map(\.hex); return .init(p.joined(separator: "  "), copyable: p.joined(separator: "\n")) },
            c("pickColor", "Pick a color on screen", "Copies the hex value", "eyedropper", permissions: [], effect: .changesSetting, recovery: "Copy something else", availability: { self.live }) { _ in
                let color = await withCheckedContinuation { k in NSColorSampler().show { k.resume(returning: $0) } }; guard let v = color?.usingColorSpace(.sRGB) else { throw CancellationError() }
                let h = Pixels.RGB(r: UInt8((v.redComponent * 255).rounded()), g: UInt8((v.greenComponent * 255).rounded()), b: UInt8((v.blueComponent * 255).rounded())).hex; self.board.clearContents(); self.board.setString(h, forType: .string); return .init("Copied \(h)", copyable: h)
            },
            c("edit", "Mark up capture", "Arrows, text, blur and redaction", "pencil.tip.crop.circle", inputs: [which], permissions: [], effect: .opensInterface, recovery: nil, availability: has) { i in self.editing = try self.shot(i["shot"]); self.suite.openModule("capture"); return .init("Opened for markup") },
            c("pin", "Pin capture on top", "Floats above other windows", "pin", inputs: [which], permissions: [], effect: .opensInterface, recovery: "Close the pin", availability: has) { i in let s = try self.shot(i["shot"]), img = try ImageTools.load(s.url); self.pins.pin(img, title: s.url.lastPathComponent, size: .init(width: img.width, height: img.height)); return .init("Pinned") },
            c("copy", "Copy capture", "As a picture", "doc.on.doc", inputs: [which], permissions: [], effect: .changesSetting, recovery: "Copy something else", availability: has) { i in self.copy(try ImageTools.load(self.shot(i["shot"]).url)); return .init("Copied") },
            c("trash", "Move capture to Trash", "Also leaves the history", "trash", inputs: [which], permissions: [], recovery: "Put it back from the Trash", availability: { self.history.isEmpty ? .unavailable("There is no capture") : .available }, preview: { i in let s = try self.any(i["shot"]); return .init("Move to Trash?", changes: [.init(s.url.lastPathComponent, to: "Trash")], confirmLabel: "Move to Trash") }) { i in let s = try self.any(i["shot"]); try self.trash(s); return .init("Moved to the Trash") },
            c("clearHistory", "Clear capture history", "Files stay where they are", "clock.arrow.circlepath", permissions: [], effect: .changesSetting, recovery: "The files are still in their folder") { _ in self.history = []; return .init("History cleared") },
            c("camera", "Show or hide camera", "A floating picture that recordings include", "web.camera", keywords: ["webcam"], permissions: [.camera], effect: .opensInterface, recovery: "Run it again", availability: { self.live }) { _ in if self.camera.isOpen { self.camera.close() } else { try self.camera.open() }; self.cameraOn = self.camera.isOpen; return .init(self.cameraOn ? "Camera shown" : "Camera hidden") },
            c("keystrokes", "Show or hide pressed shortcuts", "Hidden automatically in password fields", "keyboard", permissions: [.inputMonitoring], effect: .opensInterface, recovery: "Run it again", availability: { self.live }) { _ in if self.keys.isOpen { self.keys.close(); return .init("Shortcuts hidden") }; self.keys.open(showTyping: self.showTyping); return .init("Shortcuts shown") },
        ]
    }
    private func any(_ id: String?) throws -> Shot { guard let s = history.first(where: { $0.id.uuidString == id }) ?? ((id ?? "").isEmpty ? history.first : nil) else { throw Problem("That capture is no longer in the history") }; return s }
    private func copyText(_ t: String) throws -> CommandResult { guard !t.isEmpty else { throw Problem("No text was found") }; board.clearContents(); board.setString(t, forType: .string); return .init("Copied \(t.split(separator: "\n").count) lines of text", copyable: t) }
    func makeView() -> AnyView { AnyView(CapturePage(module: self)) }
}

private struct FloatView: View {
    @Environment(\.theme) private var theme
    let image: CGImage, edit: () -> Void, pin: () -> Void, close: () -> Void
    var body: some View {
        VStack(spacing: 8) {
            Image(decorative: image, scale: 1).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity).onTapGesture(perform: edit)
            HStack { Button("Mark up", action: edit).buttonStyle(.ws); Button("Pin", action: pin).buttonStyle(.ws); Spacer(); Button(action: close) { Image(systemName: "xmark") }.buttonStyle(.plain).help("Dismiss").accessibilityLabel("Dismiss") }
        }.padding(10).foregroundStyle(theme.ink).floatingSurface(theme)
    }
}
