import AppKit
import SwiftUI
import WSCore

@MainActor @Observable
public final class ArchivesModule: WorkstationModule {
    public static let info = ModuleInfo("archives", "Archives", group: .files, symbol: "archivebox", summary: "Compress, open and check archives. Unsafe archives are refused before anything is written.")
    @ObservationIgnored public let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    public internal(set) var progress: (label: String, value: Double)?
    public internal(set) var contents: (archive: URL, entries: [ArchiveEntry], danger: String?)?
    public required init(suite: Suite) { self.suite = suite }
    public func activate() {}
    /// For the app's `NSApp.servicesProvider`. Opens this page with the selection ready.
    @ObservationIgnored public private(set) lazy var services = ArchiveServices { [unowned self] urls, extract in incoming = (urls, extract); suite.openModule("archives") }
    public internal(set) var incoming: (urls: [URL], extract: Bool)?

    private func work<T: Sendable>(_ label: String, _ body: (@escaping @Sendable (Double) -> Void) async throws -> T) async throws -> T {
        progress = (label, 0); defer { progress = nil }
        return try await body { v in Task { @MainActor [weak self] in if self?.progress != nil { self?.progress = (label, v) } } }
    }
    private static func destination(_ i: Inputs, _ items: [URL], _ f: ArchiveFormat) -> URL {
        let first = items.first ?? URL(filePath: "/"), dir = i["folder"].flatMap { $0.isEmpty ? nil : Files.url($0) } ?? first.deletingLastPathComponent()
        let name = i["name"].flatMap { $0.isEmpty ? nil : $0.replacingOccurrences(of: "/", with: "-") } ?? (items.count == 1 ? first.lastPathComponent : "Archive")
        return Files.unused(dir.appending(path: name + "." + f.rawValue))
    }
    private static func password(_ i: Inputs) -> String? { i["password"].flatMap { $0.isEmpty ? nil : $0 } }

    public var commands: [Command] {
        let id = "archives", files = CommandInput("paths", "Files, one per line", kind: .multiline), archive = CommandInput("file", "Archive", kind: .file), pass = CommandInput("password", "Password", optional: true), into = CommandInput("folder", "Into", kind: .folder, optional: true)
        return [
            Command("archives.create", "Compress files", subtitle: "ZIP, 7Z and TAR", symbol: "archivebox", module: id, keywords: ["zip", "compress"], inputs: [files, CommandInput("format", "Format", kind: .choice(ArchiveFormat.allCases.map(\.rawValue)), optional: true), CommandInput("level", "Level, 0 to 9", kind: .number, optional: true), pass, CommandInput("name", "Name", optional: true), into], effect: .writesFiles, recovery: "Delete the new archive") { [unowned self] i in
                let l = Files.list(i["paths"]), f = ArchiveFormat(rawValue: i["format"] ?? "") ?? .zip, out = Self.destination(i, l, f), p = Self.password(i), level = Int(i["level"] ?? "")
                let u = try await work("Compressing") { try await Archive.create(l, to: out, format: f, level: level, password: p, progress: $0) }
                return CommandResult("Created \(u.lastPathComponent)", detail: Format.bytes(Files.size(of: u)), copyable: u.path) },
            Command("archives.extract", "Extract archives", subtitle: "Several at once if you like", symbol: "arrow.up.bin", module: id, keywords: ["unzip", "rar"], inputs: [files, into, pass], effect: .writesFiles, recovery: "Delete the extracted folder") { [unowned self] i in
                let l = Files.list(i["paths"]), p = Self.password(i); var done = 0, errors: [String] = []
                for (n, u) in l.enumerated() {
                    let dir = i["folder"].flatMap { $0.isEmpty ? nil : Files.url($0) } ?? u.deletingLastPathComponent()
                    do { _ = try await work(l.count > 1 ? "Extracting \(n + 1) of \(l.count)" : "Extracting") { try await Archive.extract(u, into: dir, password: p, progress: $0) }; done += 1 }
                    catch is CancellationError { throw CancellationError() } catch { errors.append("\(u.lastPathComponent): \(error.localizedDescription)") }
                }
                guard done > 0 else { throw Problem(errors.first ?? "Choose an archive") }
                return CommandResult("\(done) of \(l.count) extracted", detail: errors.isEmpty ? nil : errors.joined(separator: " ")) },
            Command("archives.list", "Look inside an archive", subtitle: "Nothing is written", symbol: "list.bullet", module: id, inputs: [archive]) { [unowned self] i in
                let u = try Files.existing(i["file"]), e = try await Archive.list(u); contents = (u, e, Archive.danger(e, archiveSize: Files.size(of: u)))
                return CommandResult("\(e.count) entries, \(Format.bytes(e.reduce(0) { $0 + $1.size }))", detail: contents!.danger) },
            Command("archives.verify", "Check an archive for damage", symbol: "checkmark.shield", module: id, inputs: [archive, pass]) { [unowned self] i in
                let u = try Files.existing(i["file"]), p = Self.password(i), n = try await work("Checking") { _ in try await Archive.verify(u, password: p) }; return CommandResult("No damage found", detail: "\(n) files read and checked") },
            Command("archives.split", "Split a file into parts", symbol: "square.split.2x1", module: id, inputs: [archive, CommandInput("megabytes", "Part size in MB", kind: .number)], effect: .writesFiles, recovery: "Delete the parts") { i in
                let p = try await Archive.split(Files.existing(i["file"]), partSize: Int((Double(i["megabytes"] ?? "") ?? 0) * 1_000_000)); return CommandResult("Split into \(p.count) parts", detail: "The original is unchanged") },
            Command("archives.join", "Join split parts", subtitle: "Choose the part ending in .001", symbol: "square.on.square", module: id, inputs: [archive], effect: .writesFiles, recovery: "Delete the joined file") { i in let u = try await Archive.join(Files.existing(i["file"])); return CommandResult("Joined \(u.lastPathComponent)") },
        ]
    }
    public func makeView() -> AnyView { AnyView(ArchivesView(m: self)) }
}

struct ArchivesView: View {
    enum Tab: String, CaseIterable { case compress = "Compress", open = "Open", parts = "Parts" }
    @Environment(\.theme) private var theme
    let m: ArchivesModule
    @State var tab = Tab.compress
    @State private var files: [URL] = []
    @State private var archives: [URL] = []
    @State private var format = ArchiveFormat.zip
    @State private var level = 6.0
    @State private var password = ""
    @State private var folder = ""
    @State private var part = ""
    @State private var megabytes = "100"
    @State private var request: RunRequest?
    var body: some View {
        Page("Archives", subtitle: "Every archive is checked before it is opened. Anything that tries to write outside its folder is refused.") {
            Picker("Section", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
            if let p = m.progress {
                HStack { Text(p.label).font(.callout); ProgressView(value: p.value).frame(maxWidth: 280); Text(Format.percent(p.value)).monospacedDigit(); Button("Cancel") { ["archives.create", "archives.extract", "archives.verify"].forEach(m.suite.commands.cancel) }.buttonStyle(.ws) }
            }
            switch tab { case .compress: compress; case .open: open; case .parts: parts }
        }.runs($request).onAppear(perform: take).onChange(of: m.incoming?.urls) { take() }
    }
    private func take() { guard let i = m.incoming else { return }; m.incoming = nil; tab = i.extract ? .open : .compress; if i.extract { archives = i.urls } else { files = i.urls } }
    @ViewBuilder private var compress: some View {
        FileDrop(prompt: "Drop files or folders here", files: $files)
        Block("Settings") {
            Row("Format") { Picker("Format", selection: $format) { ForEach(ArchiveFormat.allCases) { Text($0.title).tag($0) } }.labelsHidden().fixedSize() }
            if format.levelOption != nil { Row("Compression", detail: level == 0 ? "Store only" : level < 4 ? "Faster, larger" : level > 7 ? "Slower, smaller" : "Balanced") { HStack { Slider(value: $level, in: 0...9, step: 1).frame(width: 180).accessibilityLabel("Compression level"); Text("\(Int(level))").frame(width: 14) } } }
            if format == .zip { Row("Password", detail: "AES-256. File names stay readable, and Finder cannot open these. Workstation, Keka and 7-Zip can.") { SecureField("None", text: $password).textFieldStyle(.roundedBorder).frame(width: 180) } }
        }
        CommandButton("archives.create", title: "Compress", inputs: ["paths": files.joinedPaths, "format": format.rawValue, "level": "\(Int(level))", "password": format == .zip ? password : ""], style: .primary) { if $0.succeeded { files = []; password = "" } }.disabled(files.isEmpty)
    }
    @ViewBuilder private var open: some View {
        FileDrop(prompt: "Drop archives here. ZIP, 7Z, RAR, TAR, ISO, CAB, XAR and more.", files: $archives)
        Row("Extract into", detail: "Empty means next to each archive") { FolderField(label: "Same folder", path: $folder) }
        Row("Password", detail: "For ZIP archives") { SecureField("None", text: $password).textFieldStyle(.roundedBorder).frame(width: 180) }
        HStack {
            CommandButton("archives.extract", title: "Extract", inputs: ["paths": archives.joinedPaths, "folder": folder, "password": password], style: .primary)
            CommandButton("archives.list", title: "Look inside", inputs: ["file": archives.first?.path ?? ""])
            CommandButton("archives.verify", title: "Check for damage", inputs: ["file": archives.first?.path ?? "", "password": password])
        }.disabled(archives.isEmpty)
        if let c = m.contents {
            Block(c.archive.lastPathComponent, note: "\(c.entries.count) entries, \(Format.bytes(c.entries.reduce(0) { $0 + $1.size }))") {
                if let d = c.danger { Label("This archive will not be extracted. \(d).", systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(theme.danger) }
                LazyVStack(spacing: 0) { ForEach(Array(c.entries.prefix(300).enumerated()), id: \.offset) { _, e in Row(e.path, detail: e.target.map { "Link to \($0)" }, symbol: e.kind == .folder ? "folder" : e.kind == .link ? "link" : "doc") { Text(e.kind == .file ? Format.bytes(e.size) : "") } } }
            }
        }
    }
    @ViewBuilder private var parts: some View {
        Block("Split or join", note: "Parts are plain slices, named .001, .002 and so on") {
            FolderField(label: "File to split, or the .001 part", path: $part, files: true)
            HStack { Text("Part size"); TextField("MB", text: $megabytes).textFieldStyle(.roundedBorder).frame(width: 70); Text("MB") }
            HStack { CommandButton("archives.split", title: "Split", inputs: ["file": part, "megabytes": megabytes], style: .primary); CommandButton("archives.join", title: "Join", inputs: ["file": part]) }.disabled(part.isEmpty)
        }
    }
}
