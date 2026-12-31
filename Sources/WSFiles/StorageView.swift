import QuickLook
import SwiftUI
import WSCore

struct StorageView: View {
    enum Tab: String, CaseIterable { case drives = "Drives", map = "Map", clean = "Clean up", tools = "File tools", saved = "Saved places" }
    @Environment(\.theme) private var theme
    let m: StorageModule
    @State var tab = Tab.drives
    var body: some View {
        Page("Storage", subtitle: subtitle) {
            if !m.lastMoves.isEmpty { CommandButton("storage.undo", title: "Undo last change…") }
        } content: {
            Picker("Section", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
            if let p = m.progress {
                HStack { ProgressView().controlSize(.small); Text(p.label + (p.value > 0 ? ", " + Format.percent(p.value) : "")).monospacedDigit()
                    Button("Cancel") { m.suite.commands.running.keys.filter { $0.hasPrefix("storage.") }.forEach(m.suite.commands.cancel) }.buttonStyle(.ws) }
            }
            if let c = m.migrated {
                Block("Verified copy", note: "Every file matched") { HStack { Button("Keep both") { m.migrated = nil }.buttonStyle(.ws); CommandButton("storage.finishMove", title: "Trash the original…", style: .primary) } } content: { Row(c.original.lastPathComponent, detail: "Now also in \(c.copy.deletingLastPathComponent().path)") }
            }
            switch tab { case .drives: DrivesTab(m: m); case .map: MapTab(m: m); case .clean: CleanTab(m: m); case .tools: ToolsTab(m: m); case .saved: SavedTab(m: m) }
        }.watchesReadings("storage.page").onAppear { m.prepareSample() }
    }
    private var subtitle: String { m.volumes.isEmpty ? "Reading drives" : m.volumes.compactMap { v in v.free.map { "\(v.name) has \(Format.bytes($0)) free" } }.prefix(2).joined(separator: ". ") }
}

private struct DrivesTab: View {
    @Environment(\.theme) private var theme
    let m: StorageModule
    @State private var open: String?
    var body: some View {
        ForEach(m.volumes) { v in
            VStack(alignment: .leading, spacing: 4) {
                Row(v.name, detail: [v.isInternal ? "Internal" : "External", v.format, v.isReadOnly ? "Read only" : nil].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "), symbol: v.isInternal ? "internaldrive" : "externaldrive") {
                    HStack { Text(v.free.map { "\(Format.bytes($0)) free of \(Format.bytes(v.total))" } ?? "Free space unavailable"); if v.isEjectable { CommandButton("storage.eject", title: "Eject…", inputs: ["volume": v.id]) }
                        Button(open == v.id ? "Less" : "More") { open = open == v.id ? nil : v.id }.buttonStyle(.ws) }
                }
                if let f = v.usedFraction { Meter(f) }
                if open == v.id { details(v).padding(.leading, Space.xl) }
            }
        }
        if let h = m.holders { Block("Apps with open files", note: "Your apps only") { if h.isEmpty { EmptyNote("None found", "macOS does not show files opened by other users or the system.") }; ForEach(h) { x in Row(x.name, detail: x.files.prefix(2).joined(separator: ", ")) { Text("\(x.files.count) open") } } } }
        Block("Alerts") {
            Row("Tell me when a drive has less than", detail: m.alertGB == 0 ? "Off" : "Checked when a drive connects and once an hour") {
                Picker("Low space alert", selection: .init(get: { m.alertGB }, set: { m.alertGB = $0 })) { Text("Off").tag(0); ForEach([10, 25, 60, 100], id: \.self) { Text("\($0) GB").tag($0) } }.labelsHidden().fixedSize()
            }
            Row("Drive on the overview") { Picker("Drive", selection: .init(get: { m.preferred ?? "" }, set: { m.preferred = $0.isEmpty ? nil : $0 })) { Text("Automatic").tag(""); ForEach(m.known.sorted { $0.value < $1.value }, id: \.key) { Text($0.value).tag($0.key) } }.labelsHidden().fixedSize() }
        }
    }
    @ViewBuilder private func details(_ v: Volume) -> some View {
        let points = m.suite.history.points("storage." + v.id, since: .now.addingTimeInterval(-90 * 86400))
        if points.count > 1 { TrendChart(points.map { $0.value / 1e9 }, unit: "GB used", start: points[0].date.formatted(date: .abbreviated, time: .omitted)).frame(height: 110) }
        else { Text("Growth appears here after a few days.").font(.callout).foregroundStyle(theme.inkSoft) }
        Row("Health", detail: m.health[v.id]?.note) { if let h = m.health[v.id] { Text(h.smart ?? "Unavailable") } else { CommandButton("storage.health", title: "Check", inputs: ["volume": v.id]) } }
        Row("Speed", detail: v.path == "/" ? "Choose a folder on this drive" : nil) { if let s = m.speed[v.path] { Text("Write \(Int(s.write)), read \(Int(s.read)) MB/s") } else { CommandButton("storage.benchmark", title: "Measure…", inputs: v.path == "/" ? ["folder": m.home.path] : ["folder": v.path]) } }
        Row("In use by") { CommandButton("storage.whoUses", title: "Check", inputs: ["path": v.path]) }
        if v.path != "/" { Row("When it connects", detail: m.onMount[v.id].flatMap(m.suite.modes.mode).map { "Starts \($0.name)" } ?? "Nothing starts") { CommandButton("storage.onMount", title: "Choose…", inputs: ["volume": v.id]) } }
    }
}

struct MapTab: View {
    @Environment(\.theme) private var theme
    let m: StorageModule
    @State private var folder = ""
    @State private var trail: [DiskNode] = []
    @State private var showFolders = false
    @State private var look: URL?
    @State private var request: RunRequest?
    var body: some View {
        HStack { FolderField(label: "Home folder", path: $folder); CommandButton("storage.scan", title: "Map", inputs: ["folder": folder], style: .primary) { if $0.succeeded { trail = [] } } }
        if let s = m.scan {
            let node = trail.last ?? s.root
            HStack(spacing: 4) {
                ForEach(Array(([s.root] + trail).enumerated()), id: \.offset) { i, n in
                    if i > 0 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(theme.inkSoft).accessibilityHidden(true) }
                    Button(n.name) { trail = Array(trail.prefix(i)) }.buttonStyle(.plain).foregroundStyle(i == trail.count ? theme.ink : theme.accent)
                }
                Spacer(); Text(Format.bytes(node.size)).monospacedDigit()
            }
            TreemapView(node: node) { n in
                if n.isRest { return }
                if n.isDirectory { if n.children.isEmpty { folder = n.url.path; trail = []; request = RunRequest(id: "storage.scan", inputs: ["folder": n.url.path]) } else { trail.append(n) } } else { look = n.url }
            }.frame(height: 320)
            if !s.skipped.isEmpty { Text("\(s.skipped.count) folders were left out, such as other apps’ private data.").font(.caption).foregroundStyle(theme.inkSoft) }
            Block("By kind") { ForEach(s.categories, id: \.category) { c in VStack(spacing: 2) { Row(c.category.rawValue, value: Format.bytes(c.size)); Meter(Double(c.size) / Double(max(s.root.size, 1))) } } }
            Block("Largest") { Picker("Show", selection: $showFolders) { Text("Files").tag(false); Text("Folders").tag(true) }.pickerStyle(.segmented).labelsHidden().fixedSize() } content: {
                ForEach((showFolders ? s.largestFolders : s.largestFiles).prefix(20)) { f in FileRow(file: f, root: s.root.url, look: $look, request: $request) }
            }.runs($request)
        } else { EmptyNote("No map yet", "Choose a folder to see what fills it. Only names and sizes are read.") }
        Color.clear.frame(height: 0).quickLookPreview($look)
    }
}

struct FileRow: View {
    let file: SizedFile; var root: URL?
    @Binding var look: URL?; @Binding var request: RunRequest?
    var body: some View {
        Row(file.url.lastPathComponent, detail: file.note ?? root.map { Files.relative(file.url.deletingLastPathComponent(), to: $0) } ?? file.url.deletingLastPathComponent().path) {
            HStack { Text(Format.bytes(file.size))
                Menu { Button("Quick Look") { look = file.url }; Button("Show in Finder") { request = .init(id: "storage.reveal", inputs: ["path": file.id]) }; Divider(); Button("Move to Trash…") { request = .init(id: "storage.trash", inputs: ["paths": file.id]) } }
                    label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Actions for \(file.url.lastPathComponent)").help("Actions") }
        }
    }
}

struct TreemapView: View {
    @Environment(\.theme) private var theme
    let node: DiskNode, open: (DiskNode) -> Void
    @State private var hovered: String?
    var body: some View {
        let kids = node.children.filter { $0.size > 0 }
        GeometryReader { g in
            let rects = Treemap.layout(kids.map { Double($0.size) }, in: CGRect(origin: .zero, size: g.size))
            ZStack(alignment: .topLeading) {
                ForEach(Array(zip(kids, rects)), id: \.0.id) { k, r in
                    Button { open(k) } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            if r.width > 64, r.height > 30 { Text(k.name).lineLimit(1).font(.callout); if r.height > 46 { Text(Format.bytes(k.size)).font(.caption).foregroundStyle(theme.inkSoft).monospacedDigit() } }
                        }.padding(6).frame(width: max(0, r.width - 2), height: max(0, r.height - 2), alignment: .topLeading)
                            .background(hovered == k.id ? theme.accent.opacity(0.25) : k.isDirectory ? theme.lifted : theme.raised).overlay(Rectangle().strokeBorder(theme.line)).contentShape(.rect)
                    }.buttonStyle(.plain).offset(x: r.minX, y: r.minY).onHover { hovered = $0 ? k.id : nil }
                        .help("\(k.name), \(Format.bytes(k.size))").accessibilityLabel("\(k.name), \(Format.bytes(k.size)), \(k.isDirectory ? "folder" : "file")")
                }
            }
        }.overlay { if kids.isEmpty { Text("Nothing here takes up space").foregroundStyle(theme.inkSoft) } }
    }
}

struct CleanTab: View {
    enum Kind: String, CaseIterable { case easy = "Temporary, caches, old", duplicates = "Duplicates", similar = "Similar images" }
    @Environment(\.theme) private var theme
    let m: StorageModule
    @State private var kind = Kind.easy
    @State private var folder = ""
    @State private var picked: Set<String> = []
    @State private var look: URL?
    var body: some View {
        Picker("Look for", selection: $kind) { ForEach(Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.radioGroup).horizontalRadioGroupLayout()
        HStack { FolderField(label: kind == .easy ? "Downloads and caches" : "Home folder", path: $folder)
            CommandButton(kind == .easy ? "storage.cleanup" : kind == .duplicates ? "storage.duplicates" : "storage.similar", title: "Look", inputs: ["folder": folder], style: .primary) { _ in picked = [] } }
        switch kind {
        case .easy:
            if let c = m.cleanup { list(c, empty: "Nothing to clean up") } else { EmptyNote("Nothing is removed by looking", "You review every item, and removing means moving it to the Trash.") }
        case .duplicates: groups(m.duplicates, "Exact copies. The oldest is listed first and left unselected.")
        case .similar: groups(m.similar, "Lookalikes, not copies. The largest is listed first. Check each pair.")
        }
        if !picked.isEmpty { HStack { Text("\(picked.count) selected"); CommandButton("storage.trash", title: "Review and move to Trash…", inputs: ["paths": picked.sorted().joined(separator: "\n")], style: .danger) { if $0.succeeded { picked = [] } }; Button("Select none") { picked = [] }.buttonStyle(.ws) } }
        Color.clear.frame(height: 0).quickLookPreview($look)
    }
    private func list(_ l: [SizedFile], empty: String) -> some View {
        Block("To review", note: Format.bytes(l.reduce(0) { $0 + $1.size })) { if l.isEmpty { EmptyNote(empty, "Try another folder.") }; ForEach(l.prefix(200)) { row($0) } }
    }
    @ViewBuilder private func groups(_ g: [FileGroup]?, _ note: String) -> some View {
        if let g {
            if g.isEmpty { EmptyNote("None found", "Try another folder.") }
            ForEach(g.prefix(100)) { x in
                Block(x.files[0].url.lastPathComponent, note: "\(x.files.count) files, \(Format.bytes(x.reclaimable)) extra") { Button("Select copies") { picked.formUnion(x.files.dropFirst().map(\.id)) }.buttonStyle(.ws) } content: { ForEach(x.files) { row($0) } }
            }
        } else { EmptyNote("Not checked yet", note) }
    }
    private func row(_ f: SizedFile) -> some View {
        HStack { Toggle(isOn: .init(get: { picked.contains(f.id) }, set: { if $0 { picked.insert(f.id) } else { picked.remove(f.id) } })) { Text("") }.toggleStyle(.checkbox).labelsHidden().accessibilityLabel("Select \(f.url.lastPathComponent)")
            Row(f.url.lastPathComponent, detail: f.note ?? f.url.deletingLastPathComponent().path) { HStack { Text(Format.bytes(f.size)); Button { look = f.url } label: { Image(systemName: "eye") }.buttonStyle(.plain).accessibilityLabel("Preview \(f.url.lastPathComponent)").help("Quick Look") } } }
    }
}

struct ToolsTab: View {
    @Environment(\.theme) private var theme
    let m: StorageModule
    @State private var files: [URL] = []
    @State private var rule = RenameRule()
    @State private var format = "png"
    @State private var tags = ""
    @State private var folder = ""
    @State private var by = "Kind"
    @State private var from = ""
    @State private var to = ""
    @State private var look: URL?
    @State private var request: RunRequest?
    private var paths: Inputs { ["paths": files.joinedPaths] }
    var body: some View {
        FileDrop(prompt: "Drop files here to rename, tag, convert or check them", files: $files)
        if !files.isEmpty {
            Block("With these files") {
                Row("Rename", detail: preview) {
                    HStack { TextField("Find", text: $rule.find).frame(width: 90); TextField("Replace", text: $rule.replace).frame(width: 90); TextField("{name}", text: $rule.template).frame(width: 110).help("{name}, {n} and {date} are filled in")
                        CommandButton("storage.rename", title: "Rename…", inputs: paths.merging(["find": rule.find, "replace": rule.replace, "template": rule.template]) { $1 }) { if $0.succeeded { files = [] } } }.textFieldStyle(.roundedBorder)
                }
                Row("Tags") { HStack { TextField("Red, Work", text: $tags).textFieldStyle(.roundedBorder).frame(width: 160); CommandButton("storage.tag", title: "Set…", inputs: paths.merging(["tags": tags]) { $1 }) } }
                Row("Convert to") { HStack { Picker("Format", selection: $format) { ForEach(Convert.formats, id: \.self) { Text($0).tag($0) } }.labelsHidden().fixedSize(); CommandButton("storage.convert", title: "Convert", inputs: paths.merging(["format": format]) { $1 }) } }
                Row("More") { HStack { Button("Preview") { look = files.first }.buttonStyle(.ws); CommandButton("storage.checksum", title: "Checksum", inputs: ["file": files[0].path]); CommandButton("storage.imageInfo", title: "Image details…", inputs: ["file": files[0].path]).disabled(Metadata.image(files[0]) == nil); CommandButton("storage.dates", title: "Dates…", inputs: paths)
                    if files.count == 2 { CommandButton("storage.compare", title: "Compare", inputs: ["a": files[0].path, "b": files[1].path]) } } }
            }
        }
        if let c = m.comparison { Block("Comparison", note: c.summary) { Button("Close") { m.comparison = nil }.buttonStyle(.ws) } content: { ForEach(Array(c.lines.prefix(80).enumerated()), id: \.offset) { Text($0.element).font(.callout.monospaced()).lineLimit(1) } } }
        Block("With a folder") {
            FolderField(label: "Folder", path: $folder)
            Row("Organize loose files by") { HStack { Picker("By", selection: $by) { ForEach(Organizer.By.allCases, id: \.self) { Text($0.rawValue).tag($0.rawValue) } }.labelsHidden().fixedSize(); CommandButton("storage.organize", title: "Once…", inputs: ["folder": folder, "by": by]); CommandButton("storage.autoSort", title: "Always…", inputs: ["folder": folder, "by": by]) } }
            ForEach(m.sortRules) { r in Row("Sorting “\((r.folder as NSString).lastPathComponent)” by \(r.by.lowercased())", detail: r.folder) { CommandButton("storage.stopSorting", title: "Stop", inputs: ["folder": r.folder]) } }
            Row("More") { HStack { CommandButton("storage.find", title: "Find files…", inputs: ["folder": folder]); CommandButton("storage.brokenPaths", title: "Broken links", inputs: ["folder": folder]); CommandButton("storage.folderIcon", title: "Icon…", inputs: ["folder": folder]); CommandButton(m.watching == nil ? "storage.watch" : "storage.stopWatching", title: m.watching == nil ? "Watch" : "Stop watching", inputs: ["folder": folder]) } }.disabled(folder.isEmpty && m.watching == nil)
        }
        if let f = m.found { Block("Found", note: "\(f.count) files") { ForEach(f.prefix(100)) { FileRow(file: $0, look: $look, request: $request) } } }
        if let b = m.broken { Block("Links that lead nowhere") { if b.isEmpty { EmptyNote("None", "Every link in this folder works.") }; ForEach(b, id: \.link) { Row($0.link.lastPathComponent, detail: "Expects \($0.target)") } } }
        if m.watching != nil { Block("Changes", note: "In \((m.watching! as NSString).lastPathComponent)") { if m.changes.isEmpty { EmptyNote("Nothing yet", "Changes appear within a second.") }; ForEach(Array(m.changes.prefix(30).enumerated()), id: \.offset) { Row(($0.element.path as NSString).lastPathComponent, value: Format.age($0.element.date)) } } }
        Block("Between folders") {
            Row("From") { FolderField(label: "Folder", path: $from) }; Row("To") { FolderField(label: "Folder", path: $to) }
            HStack { CommandButton("storage.sync", title: "Sync…", inputs: ["source": from, "destination": to]); CommandButton("storage.migrate", title: "Copy and verify…", inputs: ["source": from, "destination": to]); CommandButton("storage.addBackup", title: "Back up on a schedule…", inputs: ["source": from, "destination": to, "hours": "24"]) }.disabled(from.isEmpty || to.isEmpty)
        }.runs($request).quickLookPreview($look)
    }
    private var preview: String? { (try? rule.plan(Array(files.prefix(1))))?.first.map { "First becomes \(($0.to as NSString).lastPathComponent)" } }
}

struct SavedTab: View {
    @Environment(\.theme) private var theme
    let m: StorageModule
    var body: some View {
        Block("Places", note: "Followed by drive ID, not by name") { HStack { CommandButton("storage.checkPlaces", title: "Check"); CommandButton("storage.addPlace", title: "Add…") } } content: {
            if m.places.isEmpty { EmptyNote("Nothing saved", "Save folders on external drives, game libraries or AI model folders. Workstation notices when they move or their drive is missing.") }
            ForEach(m.places) { p in let s = p.state(m.volumes)
                Row(p.name, detail: p.path, symbol: p.kind == .models ? "cpu" : p.kind == .library ? "books.vertical" : "bookmark") { HStack { Tag(s.word, symbol: s.symbol); if case .moved = s { CommandButton("storage.repairPlace", title: "Update…", inputs: ["id": p.id]) }; CommandButton("storage.openPlace", title: "Open", inputs: ["id": p.id]); CommandButton("storage.removePlace", title: "Remove", inputs: ["id": p.id]) } }
            }
        }
        Block("Smart folders") { CommandButton("storage.saveSmart", title: "New…") } content: {
            if m.smartFolders.isEmpty { EmptyNote("None yet", "A smart folder is a saved search, such as videos over 1 GB.") }
            ForEach(m.smartFolders) { s in Row(s.name, detail: s.root) { HStack { CommandButton("storage.openSmart", title: "Show", inputs: ["id": s.id]); CommandButton("storage.removeSmart", title: "Remove", inputs: ["id": s.id]) } } }
            if let f = m.found { ForEach(f.prefix(50)) { Row($0.url.lastPathComponent, value: Format.bytes($0.size)) } }
        }
        Block("Backups", note: "Runs while Workstation is open") { CommandButton("storage.addBackup", title: "New…") } content: {
            if m.backups.isEmpty { EmptyNote("No schedules", "Copies new and changed files to another folder. Keep Time Machine for full backups.") }
            ForEach(m.backups) { b in Row((b.source as NSString).lastPathComponent, detail: "To \(b.destination), every \(b.hours) hours. Last: \(b.last.map { Format.age($0) } ?? "never")") { HStack { CommandButton("storage.backUpNow", title: "Now", inputs: ["id": b.id]); CommandButton("storage.removeBackup", title: "Remove", inputs: ["id": b.id]) } } }
        }
    }
}
