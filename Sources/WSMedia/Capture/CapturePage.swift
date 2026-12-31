import SwiftUI
import WSCore

struct CapturePage: View {
    @Environment(\.theme) private var theme
    @Environment(Suite.self) private var suite
    @Bindable var module: CaptureModule
    enum Tab: String, CaseIterable { case capture = "Capture", record = "Record", options = "Saving" }
    @State private var tab: Tab
    init(module: CaptureModule, tab: Tab = .capture) { self.module = module; _tab = State(initialValue: tab) }

    var body: some View {
        if let s = module.editing { MarkupEditor(module: module, shot: s).id(s.id) } else {
            Page("Capture", subtitle: "Nothing is captured until you ask. Pictures stay on this Mac.") { CommandButton("capture.region", style: .primary) } content: {
                if !suite.permissions.isGranted(.screenRecording) { Row("Screen recording is not allowed", detail: "macOS asks when you take the first capture. You may need to reopen Workstation afterwards.", symbol: "hand.raised") }
                Picker("Section", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
                switch tab { case .capture: capture; case .record: record; case .options: options }
            }
        }
    }
    @ViewBuilder private var capture: some View {
        ViewThatFits(in: .horizontal) { HStack { shots; reads }; VStack(alignment: .leading) { HStack { shots }; HStack { reads } } }
        if module.stitching > 0 { Label("Scrolling capture is running, \(module.stitching) parts joined. Scroll slowly.", systemImage: "arrow.down").font(.callout) }
        Block("History") { if !module.history.isEmpty { CommandButton("capture.clearHistory", title: "Clear list") } } content: {
            if module.history.isEmpty { EmptyNote("No captures yet", "New captures appear here with markup, pin and copy.") }
            ForEach(module.history.prefix(30)) { s in
                Row(s.url.lastPathComponent, detail: [s.kind, s.width > 0 ? "\(s.width) × \(s.height)" : nil, Format.age(s.date)].compactMap { $0 }.joined(separator: " · "), symbol: s.isImage ? "photo" : "film") {
                    let i = ["shot": s.id.uuidString]
                    if s.isImage { CommandButton("capture.edit", title: "Mark up", inputs: i); CommandButton("capture.pin", title: "Pin", inputs: i); CommandButton("capture.copy", title: "Copy", inputs: i) }
                    Button { NSWorkspace.shared.activateFileViewerSelecting([s.url]) } label: { Image(systemName: "folder") }.buttonStyle(.ws).help("Show in Finder").accessibilityLabel("Show \(s.url.lastPathComponent) in Finder")
                    CommandButton("capture.trash", title: "Trash…", inputs: i)
                }
            }
        }
    }
    @ViewBuilder private var shots: some View { CommandButton("capture.window", title: "Window", inputs: ["window": "front"]); CommandButton("capture.screen", title: "Full screen", inputs: [:]); CommandButton("capture.scrolling", title: module.stitching > 0 ? "Finish scrolling" : "Scrolling") }
    @ViewBuilder private var reads: some View { CommandButton("capture.text", title: "Copy text"); CommandButton("capture.pickColor", title: "Pick color"); CommandButton("capture.palette", title: "Image colors…") }

    @ViewBuilder private var record: some View {
        Block("Screen recording") {
            HStack {
                CommandButton("capture.record", title: module.recorder.file == nil ? "Record screen" : "Stop recording"); if module.recorder.file == nil { CommandButton("capture.recordRegion", title: "Record region"); CommandButton("capture.recordGIF", title: "Record GIF") }
                if let t = module.recorder.started { TimelineView(.periodic(from: t, by: 1)) { Text(Format.duration($0.date.timeIntervalSince(t))).monospacedDigit() } }
            }
            toggle("System audio", "Everything except Workstation", \.systemAudio); toggle("Microphone", "macOS asks the first time", \.microphone); toggle("Show clicks", "A ring around each click", \.clicks); toggle("Show pointer", nil, \.cursor)
            Row("Frames per second") { Picker("Frames per second", selection: $module.options.fps) { Text("30").tag(30); Text("60").tag(60) }.labelsHidden().fixedSize() }
        }
        Block("On screen while recording") {
            Row("Camera", detail: "A round floating picture you can drag") { CommandButton("capture.camera", title: module.cameraOn ? "Hide" : "Show") }
            Row("Pressed shortcuts", detail: "Password fields are always excluded") { Toggle("Include typing", isOn: $module.showTyping).toggleStyle(.checkbox); CommandButton("capture.keystrokes", title: "Show or hide") }
        }
    }
    private func toggle(_ t: String, _ d: String?, _ k: WritableKeyPath<RecordingOptions, Bool>) -> some View { Row(t, detail: d) { Toggle(t, isOn: .init(get: { module.options[keyPath: k] }, set: { module.options[keyPath: k] = $0 })).labelsHidden().toggleStyle(.switch) } }
    @ViewBuilder private var options: some View {
        Block("Files") {
            Row("Folder", detail: module.folder.path) { Button("Choose…") { let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; if p.runModal() == .OK, let u = p.url { module.folder = u } }.buttonStyle(.ws) }
            Row("Name", detail: "Example: " + Naming.expand(module.template, app: "Safari", type: "Screenshot", number: 12) + "." + module.format) { TextField("Name template", text: $module.template).textFieldStyle(.roundedBorder).frame(width: 260) }
            Text("Use " + Naming.tokens.joined(separator: " ")).font(.caption).foregroundStyle(theme.inkSoft)
            Row("Format") { Picker("Format", selection: $module.format) { ForEach(["png", "jpg", "heic"], id: \.self) { Text($0.uppercased()).tag($0) } }.labelsHidden().fixedSize() }
        }
        Block("After a capture") {
            Row("Copy to the clipboard") { Toggle("Copy", isOn: $module.copies).labelsHidden().toggleStyle(.switch) }
            Row("Show a floating preview", detail: "Disappears after six seconds") { Toggle("Preview", isOn: $module.floats).labelsHidden().toggleStyle(.switch) }
        }
    }
}

struct MarkupEditor: View {
    @Environment(\.theme) private var theme
    @Environment(Suite.self) private var suite
    let module: CaptureModule, shot: Shot
    @State private var base: CGImage?
    @State private var shown: CGImage?
    @State private var marks: [Annotation] = []
    @State private var drag: Annotation?
    @State private var kind = Annotation.Kind.arrow
    @State private var color: UInt32 = 0xC0392B
    @State private var text = "Note"
    @State private var backdrop: Backdrop?
    @State private var saved: Shot?
    private let colors: [(UInt32, String)] = [(0xC0392B, "Red"), (0x1F6F54, "Green"), (0x2C5AA0, "Blue"), (0xFFFFFF, "White"), (0x101010, "Black")]
    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack { Text("Mark up").font(Typeface.display(22)); Text(shot.url.lastPathComponent).foregroundStyle(theme.inkSoft).lineLimit(1).truncationMode(.middle); Spacer(); Button("Undo") { marks.removeLast(); draw() }.buttonStyle(.ws).disabled(marks.isEmpty).keyboardShortcut("z"); Button("Close") { module.editing = nil }.buttonStyle(.ws); Button("Save copy") { save() }.buttonStyle(.wsPrimary) }
            HStack(spacing: 2) { ForEach(Annotation.Kind.allCases, id: \.self) { k in
                Button { kind = k } label: { Image(systemName: k.symbol).frame(width: 28, height: 26).background(kind == k ? theme.lifted : .clear, in: .rect(cornerRadius: 5)).overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(kind == k ? theme.accent : .clear)) }.buttonStyle(.plain).help(k.title).accessibilityLabel(k.title).accessibilityAddTraits(kind == k ? .isSelected : [])
            }; Spacer(minLength: 8); Picker("Color", selection: $color) { ForEach(colors, id: \.0) { Text($0.1).tag($0.0) } }.fixedSize(); Toggle("Background", isOn: .init(get: { backdrop != nil }, set: { backdrop = $0 ? .init() : nil; draw() })).toggleStyle(.checkbox) }
            if kind == .text { TextField("Text to place", text: $text).textFieldStyle(.roundedBorder).frame(maxWidth: 320) }
            if kind == .blur || kind == .pixelate { Label("Blur and pixelate can sometimes be reversed. Use Redact for anything private.", systemImage: "info.circle").font(.callout) }
            if let b = Binding($backdrop) { HStack { ColorPicker("Background color", selection: .init(get: { Color(hex: b.wrappedValue.color) }, set: { c in let n = NSColor(c).usingColorSpace(.sRGB) ?? .black; b.wrappedValue.color = UInt32(n.redComponent * 255) << 16 | UInt32(n.greenComponent * 255) << 8 | UInt32(n.blueComponent * 255); draw() })); Slider(value: b.padding, in: 0.02...0.3) { Text("Padding") }.frame(width: 220).onChange(of: b.wrappedValue.padding) { draw() } } }
            GeometryReader { g in if let base, let shown {
                let k = min(g.size.width / CGFloat(shown.width), g.size.height / CGFloat(shown.height), 1), pad = CGFloat(shown.width - base.width) / 2
                Image(decorative: shown, scale: 1).resizable().frame(width: CGFloat(shown.width) * k, height: CGFloat(shown.height) * k)
                    .overlay { if let d = drag { Canvas { c, _ in let p = d.points.map { CGPoint(x: ($0.x + pad) * k, y: ($0.y + pad) * k) }; if d.kind == .pen || d.kind == .line || d.kind == .arrow { c.stroke(Path { $0.addLines(p) }, with: .color(theme.accent), lineWidth: 2) } else { c.stroke(Path(Annotation(d.kind, p).rect), with: .color(theme.accent), lineWidth: 1.5) } } } }
                    .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                        func at(_ p: CGPoint) -> CGPoint { .init(x: p.x / k - pad, y: p.y / k - pad) }
                        if drag == nil { drag = .init(kind, [at(v.startLocation)], text: text, color: color, width: max(3, Double(base.width) / 300)) }
                        if kind == .pen { drag?.points.append(at(v.location)) } else { drag?.points = [at(v.startLocation), at(v.location)] }
                    }.onEnded { _ in if let d = drag, [.text, .number].contains(d.kind) || max(d.rect.width, d.rect.height) > 3 { marks.append(d) }; drag = nil; draw() })
                    .frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityLabel("Capture with \(marks.count) marks")
            } else { EmptyNote("This capture cannot be opened", "The file may have been moved.") } }
            if let saved { Row("Saved \(saved.url.lastPathComponent)", detail: marks.contains { $0.kind == .redact } ? "The new file holds no trace of the redacted areas. The original still shows them." : nil, symbol: "checkmark.circle") { if marks.contains(where: { $0.kind == .redact }) { CommandButton("capture.trash", title: "Trash original…", inputs: ["shot": shot.id.uuidString]) } } }
        }.padding(22).background(theme.base).foregroundStyle(theme.ink).onAppear { base = try? ImageTools.load(shot.url); draw() }
    }
    private func draw() { guard let base else { return }; shown = try? Annotator.render(base, marks, backdrop: backdrop) }
    private func save() { do { saved = try module.export(shot, marks, backdrop); suite.notices.post(.success, "Saved a marked-up copy") } catch { suite.notices.post(.error, error.localizedDescription) } }
}
