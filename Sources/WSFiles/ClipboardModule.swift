import AppKit
import QuickLook
import SwiftUI
import WSCore

@MainActor @Observable
public final class ClipboardModule: WorkstationModule {
    public static let info = ModuleInfo("clipboard", "Clipboard", group: .workspace, symbol: "doc.on.clipboard", summary: "Encrypted history of what you copy, with pins, collections and text tools.",
                                        defaultOn: false, background: "While capture is on, checks for a new copy about twice a second")
    @ObservationIgnored public let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    public let store: ClipStore
    @ObservationIgnored public private(set) var reader: ClipReader
    @ObservationIgnored let board: NSPasteboard
    @ObservationIgnored private var timer: UUID?
    @ObservationIgnored private var privacyTimer: UUID?
    public private(set) var queue: [String] = []
    public private(set) var lastSkip: String?
    public private(set) var privateUntil: Date?
    /// Sends ⌘V to the front app. Tests replace it.
    @ObservationIgnored var pressPaste: () throws -> Void = {
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .combinedSessionState), virtualKey: 9, keyDown: down) else { throw Problem("macOS refused the paste keystroke") }
            e.flags = .maskCommand; e.post(tap: .cghidEventTap)
        }
    }
    @ObservationIgnored var frontApp: () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }

    public required init(suite: Suite) {
        self.suite = suite; store = ClipStore(db: suite.db, secrets: suite.secrets)
        // Isolated suites get a private pasteboard and never see the real one.
        board = suite.isIsolated ? NSPasteboard(name: .init("workstation-" + UUID().uuidString)) : .general
        reader = ClipReader(board)
        if suite.isIsolated { frontApp = { nil } }
    }
    public var capturing: Bool { suite.settings.get("clipboard.capture", false) }
    public var isPrivate: Bool { privateUntil != nil }
    var isPolling: Bool { timer != nil }
    var limit: Int { suite.settings.get("clipboard.limit", 200) }
    var days: Int { suite.settings.get("clipboard.days", 30) }
    var excluded: [String] { suite.settings.get("clipboard.excluded", []) }

    public func activate() {
        if capturing { store.open() }
        // Private mode outlives a restart.
        if let until: Date = suite.settings.get("clipboard.privateUntil", nil), until > .now { pause(until: until) } else { sync() }
    }
    public func deactivate() { if suite.isIsolated { board.releaseGlobally() } }
    public func setCapture(_ on: Bool) { suite.settings.set("clipboard.capture", on); suite.log.write(.security, "Clipboard capture \(on ? "on" : "off")"); sync() }
    public func setPrivate(minutes: Int?) {
        pause(until: minutes.map { $0 == 0 ? .distantFuture : .now.addingTimeInterval(Double($0) * 60) })
    }
    private func pause(until: Date?) {
        scope.release(privacyTimer); privacyTimer = nil; privateUntil = until; suite.settings.set("clipboard.privateUntil", until)
        if let until, until < .distantFuture { privacyTimer = scope.task { [weak self] in try? await Task.sleep(for: .seconds(max(0, until.timeIntervalSinceNow))); if !Task.isCancelled { self?.pause(until: nil) } } }
        sync()
    }
    /// The timer exists only while something may be captured.
    private func sync() {
        scope.release(timer); timer = nil
        guard capturing, !isPrivate else { return }
        reader = ClipReader(board); store.prune(limit: limit, days: days)
        timer = scope.every(0.6) { [weak self] in self?.poll() }
    }
    func poll() {
        // One change-count read. Contents are only touched when it moved.
        switch reader.poll(into: store, front: frontApp(), excluded: Set(excluded)) {
        case .kept: lastSkip = nil; store.prune(limit: limit, days: days)
        case .skipped(let why): lastSkip = why
        case .nothing: break
        }
    }
    func clip(_ id: String?) throws -> Clip {
        store.open()
        guard let c = id.flatMap({ i in store.clips.first { $0.id == i } }) else { throw Problem("That clip is no longer in the history") }
        return c
    }
    func put(_ c: Clip, plain: Bool = false) { reader.put(c, image: c.kind == .image ? store.image(c) : nil, plain: plain) }
    /// Newest text on the pasteboard, read because the person asked for this action.
    func currentText() throws -> String { guard let s = board.string(forType: .string), !s.isEmpty else { throw Problem("There is no text on the clipboard") }; return s }

    public var controls: [SettingControl] {
        [SettingControl("clipboard.capture", "Clipboard capture", choices: { [("on", "On"), ("off", "Off")] }, read: { [weak self] in self.map { $0.capturing ? "on" : "off" } }, write: { [weak self] in self?.setCapture($0 == "on") })]
    }
    public var commands: [Command] {
        let id = "clipboard", pick = CommandInput("clip", "Clip ID")
        return [
            Command("clipboard.toggle", "Turn clipboard capture on or off", symbol: "doc.on.clipboard", module: id, effect: .changesSetting, recovery: "Run it again") { [unowned self] _ in setCapture(!capturing); return CommandResult(capturing ? "Clipboard capture is on" : "Clipboard capture is off") },
            Command("clipboard.private", "Pause clipboard capture", subtitle: "Private mode, until you end it or for some minutes", symbol: "eye.slash", module: id, keywords: ["private"], inputs: [CommandInput("minutes", "Minutes", kind: .number, optional: true)], effect: .changesSetting, recovery: "Run End private mode") { [unowned self] i in
                setPrivate(minutes: max(0, Int(i["minutes"] ?? "") ?? 0)); return CommandResult("Private mode is on. Nothing you copy is kept.") },
            Command("clipboard.endPrivate", "End private mode", symbol: "eye", module: id, effect: .changesSetting) { [unowned self] _ in setPrivate(minutes: nil); return CommandResult("Private mode is off") },
            Command("clipboard.copy", "Copy from history", symbol: "doc.on.doc", module: id, inputs: [pick], effect: .clipboard) { [unowned self] i in put(try clip(i["clip"])); return CommandResult("Copied") },
            Command("clipboard.copyPlain", "Copy from history as plain text", symbol: "textformat", module: id, inputs: [pick], effect: .clipboard) { [unowned self] i in put(try clip(i["clip"]), plain: true); return CommandResult("Copied as plain text") },
            Command("clipboard.pastePlain", "Paste as plain text", subtitle: "Removes formatting, then pastes", symbol: "textformat", module: id, permissions: [.accessibility], effect: .clipboard) { [unowned self] _ in
                reader.put(Clip(kind: .text, text: try currentText(), digest: ""), image: nil, plain: true); try pressPaste(); return CommandResult("Pasted as plain text") },
            Command("clipboard.queue", "Add to paste queue", symbol: "list.number", module: id, inputs: [pick], effect: .suiteOnly) { [unowned self] i in queue.append(try clip(i["clip"]).id); return CommandResult("\(queue.count) in the paste queue") },
            Command("clipboard.clearQueue", "Empty the paste queue", symbol: "list.number", module: id, effect: .suiteOnly) { [unowned self] _ in queue = []; return CommandResult("Paste queue emptied") },
            Command("clipboard.pasteNext", "Paste next in queue", subtitle: "Pastes queued clips one at a time, in order", symbol: "text.line.first.and.arrowtriangle.forward", module: id, permissions: [.accessibility], effect: .clipboard,
                    availability: { [weak self] in self?.queue.isEmpty == false ? .available : .unavailable("The paste queue is empty") }) { [unowned self] _ in
                let c = try clip(queue.first); put(c); try pressPaste(); queue.removeFirst(); return CommandResult("Pasted. \(queue.count) left.") },
            Command("clipboard.pin", "Pin or unpin a clip", symbol: "pin", module: id, inputs: [pick], effect: .suiteOnly) { [unowned self] i in let c = try clip(i["clip"]); store.update(c.id) { $0.pinned.toggle() }; return CommandResult(c.pinned ? "Unpinned" : "Pinned") },
            Command("clipboard.collect", "Put a clip in a collection", symbol: "folder", module: id, inputs: [pick, CommandInput("collection", "Collection", optional: true)], effect: .suiteOnly) { [unowned self] i in
                let c = try clip(i["clip"]), n = (i["collection"] ?? "").trimmingCharacters(in: .whitespaces); store.update(c.id) { $0.collection = n.isEmpty ? nil : n }; return CommandResult(n.isEmpty ? "Removed from its collection" : "Added to \(n)") },
            Command("clipboard.transform", "Change clipboard text", subtitle: "Case, lines, JSON, links and encodings", symbol: "wand.and.stars", module: id, inputs: [CommandInput("change", "Change", kind: .choice(TextChange.allCases.map(\.rawValue))), CommandInput("clip", "Clip ID", optional: true)], effect: .clipboard) { [unowned self] i in
                guard let t = TextChange(rawValue: i["change"] ?? "") else { throw Problem("Choose a change") }
                let text = try i["clip"].map { try clip($0).text ?? "" } ?? currentText()
                reader.put(Clip(kind: .text, text: try t.apply(text), digest: ""), image: nil); return CommandResult("Changed text is on the clipboard") },
            Command("clipboard.ocr", "Read text in an image clip", subtitle: "Runs on this Mac", symbol: "text.viewfinder", module: id, inputs: [pick]) { [unowned self] i in
                let c = try clip(i["clip"]); guard c.kind == .image, let d = store.image(c) else { throw Problem("Choose an image") }
                let t = try await OCR.text(in: d); guard !t.isEmpty else { throw Problem("No text was found in this image") }
                store.update(c.id) { $0.recognized = t }; return CommandResult("Text found", detail: "Copy it as plain text from the history", copyable: t) },
            Command("clipboard.delete", "Delete a clip", symbol: "trash", module: id, inputs: [pick], effect: .irreversible, preview: { [unowned self] i in
                let c = try clip(i["clip"]); return CommandPreview("Delete this clip?", changes: [Change("\(c.kind.rawValue) clip from \(Format.age(c.date))", to: "Deleted", reversible: false)], confirmLabel: "Delete") }) { [unowned self] i in store.remove([try clip(i["clip"]).id]); return CommandResult("Deleted") },
            Command("clipboard.clear", "Clear clipboard history", symbol: "trash", module: id, effect: .irreversible, preview: { [unowned self] _ in
                store.open(); return CommandPreview("Clear clipboard history?", changes: [Change("\(store.clips.filter { !$0.pinned && $0.collection == nil }.count) clips", to: "Deleted", reversible: false)], warning: "Pinned clips and collections stay.", confirmLabel: "Clear") }) { [unowned self] _ in store.clear(); return CommandResult("Clipboard history cleared") },
            Command("clipboard.sync", "Sync pinned clips through a folder", subtitle: "Encrypted with your passphrase. Runs only when you ask.", symbol: "arrow.triangle.2.circlepath", module: id, inputs: [CommandInput("folder", "Shared folder", kind: .folder), CommandInput("passphrase", "Passphrase")], effect: .writesFiles, recovery: "Delete “\(ClipSync.fileName)” from the folder", preview: { i in
                CommandPreview("Sync pinned clips?", changes: [Change("Encrypted file", to: Files.url(i["folder"]).appending(path: ClipSync.fileName).path)], warning: "Anyone with the passphrase and the file can read these clips.", confirmLabel: "Sync") }) { [unowned self] i in
                let r = try ClipSync.run(store, folder: Files.url(i["folder"]), passphrase: i["passphrase"] ?? ""); return CommandResult("\(r.sent) clips shared, \(r.received) received") },
        ]
    }
    public func search(_ query: String) async -> [SearchHit] {
        guard !query.isEmpty, store.problem == nil else { return [] }
        if capturing { store.open() }
        return store.search(query).prefix(5).map { SearchHit(id: "clip." + $0.id, title: String($0.title.prefix(80)), subtitle: "Copy \($0.kind.rawValue.lowercased()) from \(Format.age($0.date))", symbol: Self.symbol($0.kind), group: "Clipboard", score: 0.4, command: "clipboard.copy", inputs: ["clip": $0.id]) }
    }
    static func symbol(_ k: Clip.Kind) -> String { switch k { case .text: "text.alignleft"; case .image: "photo"; case .files: "doc" } }
    public func makeView() -> AnyView { AnyView(ClipboardView(m: self)) }
}

struct ClipboardView: View {
    @Environment(\.theme) private var theme
    let m: ClipboardModule
    @State private var query = ""
    @State private var kind: Clip.Kind?
    @State private var collection: String?
    @State private var showOptions = false
    @State private var newExclusion = ""
    private var shown: [Clip] { m.store.search(query).filter { (kind == nil || $0.kind == kind) && (collection == nil || $0.collection == collection || (collection == "Pinned" && $0.pinned)) } }
    var body: some View {
        Page("Clipboard", subtitle: m.isPrivate ? "Private mode. Nothing you copy is kept." : m.capturing ? "Capturing. Everything is encrypted on this Mac." : "Capture is off. Nothing is read.") {
            if m.capturing { CommandButton(m.isPrivate ? "clipboard.endPrivate" : "clipboard.private", title: m.isPrivate ? "End private mode" : "Private mode", inputs: ["minutes": "0"]) }
            CommandButton("clipboard.toggle", title: m.capturing ? "Turn off" : "Turn on capture", style: m.capturing ? .secondary : .primary)
        } content: {
            if let p = m.store.problem { EmptyNote("History is locked", p) }
            if m.store.clips.isEmpty {
                EmptyNote(m.capturing ? "Nothing copied yet" : "No history", "Password managers and items marked private by their app are always left out. History stays on this Mac, sealed with a key in your Keychain.")
            } else {
                HStack(spacing: Space.m) {
                    TextField("Search history", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 320)
                    Picker("Kind", selection: $kind) { Text("All").tag(Clip.Kind?.none); ForEach(Clip.Kind.allCases, id: \.self) { Text($0.rawValue).tag(Clip.Kind?.some($0)) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    Picker("Collection", selection: $collection) { Text("Everything").tag(String?.none); Text("Pinned").tag(String?.some("Pinned")); ForEach(m.store.collections, id: \.self) { Text($0).tag(String?.some($0)) } }.labelsHidden().fixedSize()
                }
                if !m.queue.isEmpty { Row("Paste queue", detail: "\(m.queue.count) waiting, pasted in order") { HStack { CommandButton("clipboard.clearQueue", title: "Empty"); CommandButton("clipboard.pasteNext", title: "Paste next") } } }
                Block("History", note: "\(shown.count) of \(m.store.clips.count)") { CommandButton("clipboard.clear", title: "Clear…") } content: {
                    if shown.isEmpty { EmptyNote("No matches", "Try fewer letters or another kind.") }
                    LazyVStack(spacing: 0) { ForEach(shown.prefix(200)) { ClipRow(m: m, clip: $0) } }
                }
            }
            DisclosureGroup("Limits, exclusions and sync", isExpanded: $showOptions) { options.padding(.top, Space.s) }
        }.onAppear { if m.capturing { m.store.open() } }
    }
    @ViewBuilder private var options: some View {
        let s = m.suite.settings
        Row("Keep at most") { Stepper("\(m.limit) clips", value: .init(get: { m.limit }, set: { s.set("clipboard.limit", $0); m.store.prune(limit: $0, days: m.days) }), in: 20...1000, step: 20) }
        Row("Forget after", detail: "Pins and collections are kept") { Stepper("\(m.days) days", value: .init(get: { m.days }, set: { s.set("clipboard.days", $0); m.store.prune(limit: m.limit, days: $0) }), in: 1...365) }
        Row("Password managers", detail: "\(ClipReader.passwordManagers.count) known apps, including Passwords and 1Password") { Tag("Always excluded", symbol: "lock") }
        ForEach(m.excluded, id: \.self) { e in Row(e) { Button("Remove") { s.set("clipboard.excluded", m.excluded.filter { $0 != e }) }.buttonStyle(.ws) } }
        Row("Exclude another app") {
            HStack { TextField("Bundle ID, such as com.example.bank", text: $newExclusion).textFieldStyle(.roundedBorder).frame(width: 260)
                Button("Exclude") { s.set("clipboard.excluded", Array(Set(m.excluded + [newExclusion.trimmingCharacters(in: .whitespaces)])).sorted()); newExclusion = "" }.buttonStyle(.ws).disabled(!newExclusion.contains(".")) }
        }
        Row("Other Macs", detail: "Pinned clips and collections, encrypted with a passphrase, through a folder you already sync") { CommandButton("clipboard.sync", title: "Sync…") }
    }
}

private struct ClipRow: View {
    @Environment(\.theme) private var theme
    let m: ClipboardModule, clip: Clip
    @State private var quickLook: URL?
    @State private var request: RunRequest?
    var body: some View {
        HStack(spacing: Space.m) {
            if clip.kind == .image, let d = m.store.image(clip), let i = NSImage(data: d) { Image(nsImage: i).resizable().scaledToFit().frame(width: 44, height: 32).accessibilityLabel("Copied image") }
            else { Image(systemName: ClipboardModule.symbol(clip.kind)).frame(width: 44).foregroundStyle(theme.accent).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: 1) {
                Text(clip.title).lineLimit(2)
                Text([clip.kind.rawValue, clip.collection, Format.age(clip.date)].compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(theme.inkSoft)
            }
            Spacer(minLength: Space.s)
            if clip.pinned { Tag("Pinned", symbol: "pin") }
            CommandButton("clipboard.copy", title: "Copy", inputs: ["clip": clip.id])
            Menu { menu } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("More actions for this clip").help("More actions")
        }.padding(.vertical, 5).quickLookPreview($quickLook).runs($request)
    }
    private func run(_ id: String, _ extra: Inputs = [:]) { request = RunRequest(id: id, inputs: ["clip": clip.id].merging(extra) { $1 }) }
    @ViewBuilder private var menu: some View {
        Button("Copy as plain text") { run("clipboard.copyPlain") }
        Button("Add to paste queue") { run("clipboard.queue") }
        Button(clip.pinned ? "Unpin" : "Pin") { run("clipboard.pin") }
        Menu("Collection") { ForEach(Array(Set(m.store.collections + ["Work", "Snippets"])).sorted(), id: \.self) { n in Button(n) { run("clipboard.collect", ["collection": n]) } }; Divider(); Button("None") { run("clipboard.collect") } }
        if clip.kind == .text { Menu("Change text") { ForEach(TextChange.allCases, id: \.self) { t in Button(t.rawValue) { run("clipboard.transform", ["change": t.rawValue]) } } } }
        if clip.kind == .image { Button("Read text in image") { run("clipboard.ocr") } }
        if clip.kind == .files, let f = clip.files.first { Button("Quick Look") { quickLook = URL(filePath: f) } }
        Divider()
        Button("Delete…", role: .destructive) { run("clipboard.delete") }
    }
}
