import AppKit
import SwiftUI
import WSCore

/// A path worth keeping track of. It remembers its drive by volume ID, so a renamed drive is still found.
public struct SavedPlace: Codable, Identifiable, Hashable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable { case bookmark = "Bookmark", library = "Library", models = "AI models" }
    public enum State: Equatable, Sendable { case present, moved(String), driveMissing(String), missing
        public var word: String { switch self { case .present: "Available"; case .moved: "Moved"; case .driveMissing: "Drive not connected"; case .missing: "Not found" } }
        public var symbol: String { switch self { case .present: "checkmark"; case .moved: "arrow.right"; case .driveMissing: "externaldrive.badge.xmark"; case .missing: "questionmark" } } }
    public var id = UUID().uuidString
    public var name: String, path: String, kind: Kind, volumeID: String?, volumeName: String?, volumePath: String?, bookmark: Data?

    public init(_ url: URL, name: String? = nil, kind: Kind = .bookmark, volumes: [Volume]) {
        self.name = name.flatMap { $0.isEmpty ? nil : $0 } ?? url.lastPathComponent; path = url.path; self.kind = kind
        let v = Self.volume(of: url.path, in: volumes); volumeID = v?.id; volumeName = v?.name; volumePath = v?.path
        bookmark = try? url.bookmarkData(options: .minimalBookmark)
    }
    static func volume(of path: String, in volumes: [Volume]) -> Volume? {
        volumes.filter { $0.path == "/" || path == $0.path || path.hasPrefix($0.path + "/") }.max { $0.path.count < $1.path.count }
    }
    public func state(_ volumes: [Volume]) -> State {
        if FileManager.default.fileExists(atPath: path) { return .present }
        if let volumeID, let old = volumePath, old != "/" {
            guard let v = volumes.first(where: { $0.id == volumeID }) else { return .driveMissing(volumeName ?? "Its drive") }
            let now = v.path + path.dropFirst(old.count)
            if now != path, FileManager.default.fileExists(atPath: now) { return .moved(now) }
        }
        var stale = false
        if let bookmark, let u = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale), u.path != path, FileManager.default.fileExists(atPath: u.path) { return .moved(u.path) }
        return .missing
    }
    /// What an Ollama model folder looks like.
    public static func isModelStore(_ u: URL) -> Bool { ["manifests", "blobs"].allSatisfy { FileManager.default.fileExists(atPath: u.appending(path: $0).path) } }
}

public struct BackupPlan: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID().uuidString; public var source: String, destination: String, hours: Int; public var last: Date? = nil
    public func isDue(_ now: Date = .now) -> Bool { last.map { now.timeIntervalSince($0) >= Double(hours) * 3600 } ?? true }
}
public struct SortRule: Codable, Identifiable, Hashable, Sendable { public var id: String { folder }; public var folder: String, by: String }

@MainActor @Observable
public final class StorageModule: WorkstationModule {
    public static let info = ModuleInfo("storage", "Storage", group: .files, symbol: "internaldrive", summary: "Drives, disk map, duplicates, clean-up and careful file tools.",
                                        background: "Listens for drives connecting. Watched folders and backups only if you add them.")
    @ObservationIgnored public let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    @ObservationIgnored var source: VolumeSource
    @ObservationIgnored let events: NotificationCenter
    @ObservationIgnored var bin: Bin
    /// How long a new file must rest before it is sorted.
    @ObservationIgnored var settle = 3.0
    @ObservationIgnored private var sampler: UUID?
    @ObservationIgnored private var hourly: UUID?
    @ObservationIgnored private var watchers: [String: UUID] = [:]
    @ObservationIgnored private var warned: Set<String> = []

    public private(set) var volumes: [Volume] = []
    public internal(set) var scan: DiskScan?
    public internal(set) var duplicates: [FileGroup]?
    public internal(set) var similar: [FileGroup]?
    public internal(set) var cleanup: [SizedFile]?
    public internal(set) var found: [SizedFile]?
    public internal(set) var broken: [(link: URL, target: String)]?
    public internal(set) var holders: [DriveTools.Holder]?
    public internal(set) var health: [String: DriveTools.Health] = [:]
    public internal(set) var speed: [String: DriveTools.Speed] = [:]
    public internal(set) var comparison: Compare.Result?
    public internal(set) var changes: [(path: String, date: Date)] = []
    public internal(set) var progress: (label: String, value: Double)?
    public private(set) var watching: String?
    /// A verified copy waits here until its original is trashed or kept.
    public internal(set) var migrated: (original: URL, copy: URL)?

    public required init(suite: Suite) {
        self.suite = suite; source = suite.isIsolated ? FixedVolumes.demo : SystemVolumes()
        events = suite.isIsolated ? NotificationCenter() : NSWorkspace.shared.notificationCenter
        bin = .of(suite)
    }
    var places: [SavedPlace] { get { suite.settings.get("storage.places", []) } set { suite.settings.set("storage.places", newValue) } }
    var backups: [BackupPlan] { get { suite.settings.get("storage.backups", []) } set { suite.settings.set("storage.backups", newValue) } }
    var sortRules: [SortRule] { get { suite.settings.get("storage.sortRules", []) } set { suite.settings.set("storage.sortRules", newValue) } }
    var smartFolders: [SmartFolder] { get { suite.settings.get("storage.smart", []) } set { suite.settings.set("storage.smart", newValue) } }
    /// Volume ID to mode ID.
    var onMount: [String: String] { get { suite.settings.get("storage.onMount", [:]) } set { suite.settings.set("storage.onMount", newValue) } }
    var alertGB: Int { get { suite.settings.get("storage.alertGB", 0) } set { suite.settings.set("storage.alertGB", newValue); warned = []; arm() } }
    /// Every drive seen, by volume ID, with its last name.
    var known: [String: String] { get { suite.settings.get("storage.known", [:]) } set { suite.settings.set("storage.known", newValue) } }
    var preferred: String? { get { suite.settings.get("storage.preferred", nil) } set { suite.settings.set("storage.preferred", newValue); refresh() } }
    var lastMoves: [Move] { get { suite.settings.get("storage.lastMoves", []) } set { suite.settings.set("storage.lastMoves", newValue) } }
    var home: URL { suite.isIsolated ? suite.dataDirectory.appending(path: "Sample files") : URL(filePath: NSHomeDirectory()) }

    // MARK: Drives and background work
    public func activate() {
        for n in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            scope.observe(n, center: events) { [weak self] _ in self?.drivesChanged() }
        }
        suite.readings.demandChanged["storage"] = { [weak self] in self?.demand() }
        // A baseline, so the first drive event can be told apart from drives already there.
        volumes = source.volumes()
        demand(); arm(); sortRules.forEach(startSorting)
    }
    private func demand() {
        scope.release(sampler); sampler = nil
        if suite.readings.isWatched { sampler = scope.every(30, fireNow: true) { [weak self] in self?.refresh() } }
    }
    var isSampling: Bool { sampler != nil }
    /// One hourly check, only when an alert or a backup needs it.
    func arm() {
        scope.release(hourly); hourly = nil
        guard alertGB > 0 || !backups.isEmpty else { return }
        hourly = scope.every(3600) { [weak self] in self?.refresh(); self?.runDueBackups() }
    }
    var hasHourly: Bool { hourly != nil }

    public func refresh() {
        volumes = source.volumes()
        var names = known
        for v in volumes where v.id != "path:" + v.path {
            if let old = names[v.id], old != v.name { suite.notices.post(.info, "“\(old)” is now called “\(v.name)”", detail: "Recognised as the same drive. Saved places that moved are listed in Storage.") }
            names[v.id] = v.name
        }
        if names != known { known = names }
        publish(); recordGrowth(); checkSpace()
    }
    private var main: Volume? { preferred.flatMap { p in volumes.first { $0.id == p } } ?? volumes.first { !$0.isInternal && !$0.isReadOnly } ?? volumes.first { $0.path == "/" } }
    private func publish() {
        if let p = preferred, !volumes.contains(where: { $0.id == p }) {
            return suite.readings.publish(Reading("disk", module: "storage", label: known[p] ?? "Drive", value: nil, unavailableReason: "Not connected"))
        }
        guard let v = main, let free = v.free else { return suite.readings.publish(Reading("disk", module: "storage", label: "Disk", value: nil, unavailableReason: "No drive reported its free space")) }
        suite.readings.publish(Reading("disk", module: "storage", label: v.name, value: Format.bytes(free) + " free", detail: "of \(Format.bytes(v.total))", fraction: v.usedFraction))
        if v.total > 0 { suite.readings.push("disk", 1 - Double(free) / Double(v.total)) }
    }
    /// At most one point every six hours per drive.
    func recordGrowth(now: Date = .now) {
        for v in volumes { guard let free = v.free else { continue }
            let key = "storage." + v.id
            if suite.history.points(key, since: now.addingTimeInterval(-6 * 3600)).isEmpty { suite.history.append(key, Double(v.total - free), at: now, limit: 1500) } }
    }
    private func checkSpace() {
        guard alertGB > 0 else { return }
        for v in volumes where !v.isReadOnly { guard let free = v.free else { continue }
            let line = Int64(alertGB) * 1_000_000_000
            if free < line, warned.insert(v.id).inserted { suite.notices.post(.warning, "\(v.name) is low on space", detail: "\(Format.bytes(free)) free. Your alert is set to \(alertGB) GB.", alert: true) }
            // Ten percent of slack stops the alert from repeating around the line.
            else if free > line + line / 10 { warned.remove(v.id) } }
    }
    func drivesChanged() {
        let old = volumes, before = Set(old.map(\.id)); refresh()
        let now = Set(volumes.map(\.id))
        for v in old where !now.contains(v.id) {
            let hit = places.filter { $0.volumeID == v.id }.map(\.name) + backups.filter { $0.destination.hasPrefix(v.path + "/") }.map { "backup to " + ($0.destination as NSString).lastPathComponent }
            if !hit.isEmpty { suite.notices.post(.warning, "“\(v.name)” was disconnected", detail: "These need it: \(hit.prefix(5).joined(separator: ", ")).", alert: true) }
        }
        for id in now.subtracting(before) {
            guard let modeID = onMount[id], let mode = suite.modes.mode(modeID) else { continue }
            scope.task { [suite] in let plan = await suite.modes.plan(mode); await suite.modes.activate(plan); suite.notices.post(.info, "\(mode.name) mode started", detail: "“\(self.known[id] ?? "The drive")” was connected.") }
        }
        runDueBackups()
    }
    func runDueBackups(now: Date = .now) {
        for b in backups where b.isDue(now) && FileManager.default.fileExists(atPath: b.source) && FileManager.default.fileExists(atPath: (b.destination as NSString).deletingLastPathComponent) {
            scope.task { [weak self] in do { _ = try await self?.backUp(b.id) } catch is CancellationError {} catch { self?.suite.notices.post(.error, "Backup did not finish", detail: error.localizedDescription) } }
        }
    }
    func backUp(_ id: String) async throws -> Int {
        guard let b = backups.first(where: { $0.id == id }) else { throw Problem("That backup no longer exists") }
        let plan = try await SyncPlan.make(URL(filePath: b.source), URL(filePath: b.destination)), n = try await plan.run()
        backups = backups.map { var x = $0; if x.id == id { x.last = .now }; return x }
        suite.log.write(.file, "Backup copied \(n) files"); return n
    }
    func startSorting(_ r: SortRule) {
        scope.release(watchers[r.folder])
        guard let by = Organizer.By(rawValue: r.by), let w = FolderWatcher([URL(filePath: r.folder)], latency: 1, onChange: { [weak self] _ in self?.sortSoon(r.folder, by) }) else { return }
        watchers[r.folder] = scope.hold { w.stop() }
        sortSoon(r.folder, by)
    }
    @ObservationIgnored private var pending: [String: UUID] = [:]
    private func sortSoon(_ folder: String, _ by: Organizer.By) {
        scope.release(pending[folder])
        pending[folder] = scope.task { [weak self, settle] in
            try? await Task.sleep(for: .seconds(settle)); guard !Task.isCancelled, let self, self.sortRules.contains(where: { $0.folder == folder }) else { return }
            do { let m = try Files.apply(Organizer.plan(URL(filePath: folder), by: by)); if !m.isEmpty { self.lastMoves = m; self.suite.log.write(.file, "Sorted \(m.count) files") } }
            catch { self.suite.notices.post(.error, "Sorting stopped", detail: error.localizedDescription) }
        }
    }
    func stopSorting(_ folder: String) { sortRules = sortRules.filter { $0.folder != folder }; scope.release(watchers.removeValue(forKey: folder)); scope.release(pending.removeValue(forKey: folder)) }
    func watch(_ folder: URL?) {
        scope.release(watchers.removeValue(forKey: "#watch")); watching = nil
        guard let folder, let w = FolderWatcher([folder], latency: 0.5, onChange: { [weak self] p in guard let self else { return }; self.changes = Array((p.map { ($0, Date.now) } + self.changes).prefix(200)) }) else { return }
        watchers["#watch"] = scope.hold { w.stop() }; watching = folder.path; changes = []
    }

    // MARK: Commands
    func work<T: Sendable>(_ label: String, _ body: @escaping (@escaping @Sendable (Double) -> Void) async throws -> T) async throws -> T {
        progress = (label, 0); defer { progress = nil }
        return try await body { v in Task { @MainActor [weak self] in if self?.progress != nil { self?.progress = (label, v) } } }
    }
    func folder(_ i: Inputs, _ key: String = "folder") throws -> URL { try Files.existing(i[key].flatMap { $0.isEmpty ? nil : $0 } ?? home.path) }
    func volume(_ s: String?) throws -> Volume {
        if volumes.isEmpty { refresh() }
        guard let v = volumes.first(where: { $0.id == s || $0.name == s || $0.path == s }) else { throw Problem("That drive is not connected") }; return v
    }
    func trashPreview(_ urls: [URL]) throws -> CommandPreview {
        let there = urls.filter(Files.exists); guard !there.isEmpty else { throw Problem("Nothing is selected") }
        for u in there where Self.isProtected(u) { throw Problem("“\(u.path)” is protected and will not be moved") }
        return CommandPreview("Move \(there.count) item\(there.count == 1 ? "" : "s") to the Trash?", changes: there.map { Change($0.path, to: "Trash, \(Format.bytes(Files.size(of: $0)))") }, warning: there.count < urls.count ? "\(urls.count - there.count) are no longer there." : nil, confirmLabel: "Move to Trash")
    }
    /// Whole system areas and the top of a home folder or drive are never moved.
    static func isProtected(_ u: URL) -> Bool {
        let p = Files.canonical(u.resolvingSymlinksInPath()), home = NSHomeDirectory(), parts = p.split(separator: "/")
        return parts.count < 2 || ["/System", "/usr", "/bin", "/sbin", "/private/etc", "/private/var/db"].contains { p == $0 || p.hasPrefix($0 + "/") }
            || p == home || (parts.count == 2 && parts[0] == "Volumes") || ["Library", "Documents", "Desktop", "Downloads", "Pictures", "Movies", "Music"].contains { p == home + "/" + $0 }
    }
    func trash(_ urls: [URL]) throws -> Int {
        for u in urls where Self.isProtected(u) { throw Problem("“\(u.path)” is protected and will not be moved") }
        var moved: [Move] = []; defer { if !moved.isEmpty { lastMoves = moved } }
        for u in urls where Files.exists(u) { moved.append(Move(u, try bin.move(u))) }
        let gone = Set(moved.map(\.from))
        cleanup = cleanup?.filter { !gone.contains($0.id) }; found = found?.filter { !gone.contains($0.id) }
        func rest(_ g: [FileGroup]?) -> [FileGroup]? { g?.map { FileGroup(files: $0.files.filter { !gone.contains($0.id) }) }.filter { $0.files.count > 1 } }
        duplicates = rest(duplicates); similar = rest(similar)
        suite.log.write(.file, "Moved \(moved.count) items to the Trash"); return moved.count
    }
    static func movePreview(_ title: String, _ moves: [Move], _ confirm: String) throws -> CommandPreview {
        guard !moves.isEmpty else { throw Problem("Nothing would change") }
        return CommandPreview(title, changes: moves.map { Change(($0.from as NSString).lastPathComponent, from: ($0.from as NSString).lastPathComponent, to: $0.to.hasPrefix(($0.from as NSString).deletingLastPathComponent + "/") ? String($0.to.dropFirst(($0.from as NSString).deletingLastPathComponent.count + 1)) : $0.to) }, confirmLabel: confirm)
    }
    static func renameRule(_ i: Inputs) -> RenameRule {
        RenameRule(find: i["find"] ?? "", replace: i["replace"] ?? "", template: i["template"].flatMap { $0.isEmpty ? nil : $0 } ?? "{name}", start: Int(i["start"] ?? "") ?? 1, digits: Int(i["digits"] ?? "") ?? 2, letters: RenameRule.Case(rawValue: i["letters"] ?? "") ?? .keep)
    }
    static func filter(_ i: Inputs) -> FileFilter {
        func mb(_ k: String) -> Int64? { Double(i[k] ?? "").map { Int64($0 * 1_000_000) } }
        func text(_ k: String) -> String? { i[k].flatMap { $0.isEmpty ? nil : $0 } }
        return FileFilter(name: i["name"] ?? "", category: FileCategory(rawValue: i["kind"] ?? ""), minimum: mb("minimum"), maximum: mb("maximum"), modifiedWithinDays: Int(i["within"] ?? ""), olderThanDays: Int(i["older"] ?? ""), tag: text("tag"))
    }

    public var commands: [Command] { readCommands + changeCommands + driveCommands + savedCommands }
    private func cmd(_ id: String, _ title: String, _ sub: String = "", _ symbol: String, _ inputs: [CommandInput] = [], effect: SideEffect = .none, recovery: String? = nil,
                     preview: (@MainActor (Inputs) async throws -> CommandPreview)? = nil, run: @escaping @MainActor (Inputs) async throws -> CommandResult) -> Command {
        Command("storage." + id, title, subtitle: sub, symbol: symbol, module: "storage", inputs: inputs, effect: effect, recovery: recovery, preview: preview, run: run)
    }
    private var folderInput: CommandInput { CommandInput("folder", "Folder", kind: .folder) }
    /// Left empty, this means the home folder.
    private var anyFolder: CommandInput { CommandInput("folder", "Folder", kind: .folder, optional: true) }
    private var filesInput: CommandInput { CommandInput("paths", "Files, one per line", kind: .multiline) }

    private var readCommands: [Command] { [
        cmd("scan", "Map a folder", "Sizes by folder and kind. Reads names and sizes only.", "square.grid.3x3.topleft.filled", [anyFolder]) { [unowned self] i in
            let u = try folder(i), s = try await work("Measuring") { _ in try await DiskScan.run(u) }; scan = s
            return CommandResult("\(Format.bytes(s.root.size)) in \(s.fileCount) files", detail: s.skipped.isEmpty ? nil : "\(s.skipped.count) folders were left out") },
        cmd("duplicates", "Find duplicate files", "Compares contents with SHA-256", "doc.on.doc", [anyFolder]) { [unowned self] i in
            let u = try folder(i), g = try await work("Comparing files") { _ in try await Finder.duplicates(in: u) }; duplicates = g
            return CommandResult(g.isEmpty ? "No duplicates" : "\(g.count) sets of duplicates", detail: g.isEmpty ? nil : "\(Format.bytes(g.reduce(0) { $0 + $1.reclaimable })) could be freed") },
        cmd("similar", "Find similar images", "Looks alike, judged on this Mac", "photo.on.rectangle", [anyFolder]) { [unowned self] i in
            let u = try folder(i), g = try await work("Looking at images") { _ in try await Finder.similarImages(in: u) }; similar = g
            return CommandResult(g.isEmpty ? "No similar images" : "\(g.count) groups of similar images") },
        cmd("cleanup", "Find things to clean up", "Temporary files, caches and old downloads. Nothing is removed.", "sparkles", [CommandInput("folder", "Folder", kind: .folder, optional: true), CommandInput("days", "Old means days", kind: .number, optional: true)]) { [unowned self] i in
            let custom = i["folder"].flatMap { $0.isEmpty ? nil : $0 }, days = Int(i["days"] ?? "") ?? 90, root = try folder(i)
            let list = try await work("Looking") { _ -> [SizedFile] in
                if custom != nil { return try await Finder.temporaryFiles(in: root) }
                let downloads = root.appending(path: "Downloads"), caches = root.appending(path: "Library/Caches")
                return (Files.exists(downloads) ? try await Finder.temporaryFiles(in: downloads) + Finder.oldItems(in: downloads, days: days) : []) + (Files.exists(caches) ? try await Finder.caches(in: caches) : [])
            }
            var seen: Set<String> = []; cleanup = list.filter { seen.insert($0.id).inserted }
            return CommandResult(cleanup!.isEmpty ? "Nothing to clean up" : "\(cleanup!.count) things to review", detail: Format.bytes(cleanup!.reduce(0) { $0 + $1.size })) },
        cmd("find", "Find files", "By name, kind, size, date or tag", "magnifyingglass", [anyFolder, CommandInput("name", "Name contains", optional: true), CommandInput("kind", "Kind", kind: .choice(FileCategory.allCases.map(\.rawValue)), optional: true), CommandInput("minimum", "At least, MB", kind: .number, optional: true), CommandInput("maximum", "At most, MB", kind: .number, optional: true), CommandInput("within", "Changed in the last days", kind: .number, optional: true), CommandInput("older", "Unchanged for days", kind: .number, optional: true), CommandInput("tag", "Tag", optional: true)]) { [unowned self] i in
            let u = try folder(i), f = Self.filter(i); found = try await f.find(in: u); return CommandResult("\(found!.count) files found") },
        cmd("checksum", "Checksum a file", "", "number", [CommandInput("file", "File", kind: .file), CommandInput("type", "Type", kind: .choice(Checksum.allCases.map(\.rawValue)), optional: true), CommandInput("expected", "Expected value", optional: true)]) { i in
            let c = Checksum(rawValue: i["type"] ?? "") ?? .sha256, h = try await c.of(try Files.existing(i["file"]))
            if let e = i["expected"]?.trimmingCharacters(in: .whitespaces).lowercased(), !e.isEmpty { guard e == h else { throw Problem("The checksum does not match") }; return CommandResult("The checksum matches", detail: h, copyable: h) }
            return CommandResult("\(c.rawValue) checksum", detail: h, copyable: h) },
        cmd("compare", "Compare two files", "", "arrow.left.arrow.right", [CommandInput("a", "First file", kind: .file), CommandInput("b", "Second file", kind: .file)]) { [unowned self] i in
            let r = try await Compare.files(Files.existing(i["a"]), Files.existing(i["b"])); comparison = r; return CommandResult(r.summary) },
        cmd("brokenPaths", "Find broken links in a folder", "", "link.badge.plus", [anyFolder]) { [unowned self] i in
            let u = try folder(i); broken = try await Finder.brokenLinks(in: u); return CommandResult(broken!.isEmpty ? "No broken links" : "\(broken!.count) links lead nowhere") },
        cmd("reveal", "Show in Finder", "", "folder", [CommandInput("path", "Path", kind: .file)], effect: .opensInterface) { [suite] i in
            let u = try Files.existing(i["path"]); if !suite.isIsolated { NSWorkspace.shared.activateFileViewerSelecting([u]) }; return CommandResult("Shown in Finder") },
        cmd("watch", "Watch a folder for changes", "Lists changes until you stop", "eye", [folderInput], effect: .suiteOnly, recovery: "Stop watching") { [unowned self] i in watch(try folder(i)); return CommandResult("Watching \(watching.map { ($0 as NSString).lastPathComponent } ?? "")") },
        cmd("stopWatching", "Stop watching a folder", "", "eye.slash", effect: .suiteOnly) { [unowned self] _ in watch(nil); return CommandResult("Stopped watching") },
    ] }

    private var changeCommands: [Command] { [
        cmd("trash", "Move files to the Trash", "", "trash", [filesInput], effect: .writesFiles, recovery: "Run Undo last file change, or use Put Back in the Trash", preview: { [unowned self] i in try trashPreview(Files.list(i["paths"])) }) { [unowned self] i in CommandResult("\(try trash(Files.list(i["paths"]))) moved to the Trash") },
        cmd("rename", "Rename files", "Find and replace, numbering, dates and case", "character.cursor.ibeam", [filesInput, CommandInput("find", "Find", optional: true), CommandInput("replace", "Replace with", optional: true), CommandInput("template", "Pattern", placeholder: "{date} {name} {n}", optional: true), CommandInput("letters", "Letters", kind: .choice(RenameRule.Case.allCases.map(\.rawValue)), optional: true), CommandInput("start", "Start number", kind: .number, optional: true)],
            effect: .writesFiles, recovery: "Run Undo last file change", preview: { i in try Self.movePreview("Rename these files?", Self.renameRule(i).plan(Files.list(i["paths"])), "Rename") }) { [unowned self] i in
            lastMoves = try Files.apply(Self.renameRule(i).plan(Files.list(i["paths"]))); return CommandResult("\(lastMoves.count) files renamed") },
        cmd("organize", "Organize a folder", "Moves loose files into subfolders", "folder.badge.gearshape", [folderInput, CommandInput("by", "By", kind: .choice(Organizer.By.allCases.map(\.rawValue)))], effect: .writesFiles, recovery: "Run Undo last file change", preview: { [unowned self] i in
            try Self.movePreview("Organize this folder?", Organizer.plan(folder(i), by: .init(rawValue: i["by"] ?? "") ?? .kind), "Organize") }) { [unowned self] i in
            lastMoves = try Files.apply(Organizer.plan(folder(i), by: .init(rawValue: i["by"] ?? "") ?? .kind)); return CommandResult("\(lastMoves.count) files organized") },
        cmd("undo", "Undo last file change", "Puts back the last rename, sort or Trash", "arrow.uturn.backward", effect: .writesFiles, preview: { [unowned self] _ in try Self.movePreview("Put these back?", lastMoves.map { Move(URL(filePath: $0.to), URL(filePath: $0.from)) }, "Put back") }) { [unowned self] _ in
            let n = lastMoves.count; try Files.undo(lastMoves); lastMoves = []; return CommandResult("\(n) put back") },
        cmd("autoSort", "Sort a folder automatically", "New files move into subfolders while Workstation runs", "arrow.triangle.branch", [folderInput, CommandInput("by", "By", kind: .choice(Organizer.By.allCases.map(\.rawValue)))], effect: .writesFiles, recovery: "Stop sorting, then undo the last change", preview: { [unowned self] i in
            let u = try folder(i); return CommandPreview("Sort “\(u.lastPathComponent)” automatically?", changes: [Change("New files in this folder", to: "Moved into subfolders by \((i["by"] ?? "Kind").lowercased())"), Change("Files there now", to: "\(try Organizer.plan(u, by: .init(rawValue: i["by"] ?? "") ?? .kind).count) will move")], confirmLabel: "Start sorting") }) { [unowned self] i in
            let r = SortRule(folder: try folder(i).path, by: i["by"] ?? "Kind"); sortRules = sortRules.filter { $0.folder != r.folder } + [r]; startSorting(r); return CommandResult("Sorting is on for this folder") },
        cmd("stopSorting", "Stop sorting a folder", "", "stop", [folderInput], effect: .changesSetting) { [unowned self] i in stopSorting(Files.url(i["folder"]).path); return CommandResult("Sorting stopped") },
        cmd("tag", "Tag files", "Replaces the Finder tags on these files", "tag", [filesInput, CommandInput("tags", "Tags, separated by commas", optional: true)], effect: .writesFiles, preview: { i in
            CommandPreview("Set tags?", changes: Files.list(i["paths"]).map { Change($0.lastPathComponent, from: Metadata.tags($0).joined(separator: ", "), to: i["tags"] ?? "None") }, confirmLabel: "Set tags") }) { i in
            let t = (i["tags"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }, l = Files.list(i["paths"]); for u in l { try Metadata.setTags(t, u) }; return CommandResult("\(l.count) files tagged") },
        cmd("convert", "Convert files", "Images, documents and property lists. Originals stay.", "arrow.triangle.swap", [filesInput, CommandInput("format", "To", kind: .choice(Convert.formats))], effect: .writesFiles, recovery: "Delete the new files") { [unowned self] i in
            let l = Files.list(i["paths"]), f = i["format"] ?? ""; var out: [URL] = []
            try await work("Converting") { [l] p in for (n, u) in l.enumerated() { try Task.checkCancellation(); out.append(try await Convert.file(u, to: f)); p(Double(n + 1) / Double(l.count)) } }
            return CommandResult("\(out.count) converted", detail: out.first?.lastPathComponent) },
        cmd("imageInfo", "Edit image details", "Description, author and location. Pixels are not recompressed.", "info.circle", [CommandInput("file", "Image", kind: .file), CommandInput("description", "Description", optional: true), CommandInput("author", "Author", optional: true), CommandInput("location", "Location", kind: .choice(["Keep", "Remove"]), optional: true)], effect: .writesFiles, preview: { i in
            guard let m = Metadata.image(try Files.existing(i["file"])) else { throw Problem("This file is not an image macOS can read") }
            var c: [Change] = []; if let d = i["description"], !d.isEmpty { c.append(Change("Description", from: m.description ?? "None", to: d, reversible: false)) }; if let a = i["author"], !a.isEmpty { c.append(Change("Author", from: m.author ?? "None", to: a, reversible: false)) }
            if i["location"] == "Remove", m.hasLocation { c.append(Change("Location", from: "Recorded", to: "Removed", reversible: false)) }
            guard !c.isEmpty else { throw Problem("Nothing would change") }; return CommandPreview("Change image details?", changes: c, confirmLabel: "Change") }) { i in
            func t(_ k: String) -> String? { i[k].flatMap { $0.isEmpty ? nil : $0 } }
            try Metadata.editImage(Files.existing(i["file"]), description: t("description"), author: t("author"), removeLocation: i["location"] == "Remove"); return CommandResult("Image details changed") },
        cmd("dates", "Set file dates", "", "calendar", [filesInput, CommandInput("date", "Date", placeholder: "2026-12-30")], effect: .writesFiles, preview: { i in
            CommandPreview("Set dates?", changes: Files.list(i["paths"]).map { Change($0.lastPathComponent, from: (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.formatted(date: .abbreviated, time: .omitted), to: i["date"] ?? "", reversible: false) }, confirmLabel: "Set dates") }) { i in
            guard let d = try? Date(i["date"] ?? "", strategy: .iso8601.year().month().day()) else { throw Problem("Write the date as 2026-12-30") }
            let l = Files.list(i["paths"]); for u in l { try Metadata.setDates(u, created: d, modified: d) }; return CommandResult("Dates set on \(l.count) files") },
        cmd("folderIcon", "Set a folder icon", "Adds a symbol to the standard folder. Leave empty to remove.", "folder.fill.badge.person.crop", [folderInput, CommandInput("symbol", "Symbol name", placeholder: "gamecontroller", optional: true)], effect: .writesFiles, recovery: "Run it again with no symbol") { [unowned self] i in
            try Metadata.setFolderIcon(folder(i), symbol: i["symbol"]); return CommandResult(i["symbol"]?.isEmpty == false ? "Folder icon set" : "Folder icon removed") },
        cmd("sync", "Sync one folder to another", "One way. Newer files in the destination are kept.", "arrow.triangle.2.circlepath", [CommandInput("source", "From", kind: .folder), CommandInput("destination", "To", kind: .folder), CommandInput("extra", "Files only in the destination", kind: .choice(["Keep", "Move to Trash"]), optional: true)], effect: .writesFiles, preview: { i in
            let p = try await SyncPlan.make(Files.url(i["source"]), Files.url(i["destination"])), drop = i["extra"] == "Move to Trash"
            let changes = p.items.filter { $0.kind != .extra || drop }.map { Change($0.path, to: $0.kind == .extra ? "Trash" : $0.kind.rawValue, reversible: $0.kind != .update) }
            guard changes.contains(where: { $0.to != SyncPlan.Kind.newerThere.rawValue }) else { throw Problem("The folders already match") }
            return CommandPreview("Sync to “\(p.destination.lastPathComponent)”?", changes: changes, warning: p.of(.update).isEmpty ? nil : "\(p.of(.update).count) older files will be replaced.", confirmLabel: "Sync") }) { [unowned self] i in
            let p = try await SyncPlan.make(Files.url(i["source"]), Files.url(i["destination"])), b = i["extra"] == "Move to Trash" ? bin : nil
            return CommandResult("\(try await work("Syncing") { try await p.run(removeExtra: b, progress: $0) }) files copied") },
        cmd("migrate", "Move a folder to another drive", "Copies, checks every file, then asks about the original", "externaldrive.badge.plus", [CommandInput("source", "Folder or file", kind: .file), CommandInput("destination", "Into", kind: .folder)], effect: .writesFiles, recovery: "The original stays until you move it to the Trash", preview: { i in
            let s = try Files.existing(i["source"]), d = try Files.existing(i["destination"])
            return CommandPreview("Copy “\(s.lastPathComponent)” and verify it?", changes: [Change("Copy", from: s.path, to: d.appending(path: s.lastPathComponent).path), Change("Size", to: Format.bytes(Files.size(of: s))), Change("Original", to: "Stays where it is")], confirmLabel: "Copy and verify") }) { [unowned self] i in
            let s = try Files.existing(i["source"]), d = try Files.existing(i["destination"])
            let r = try await work("Copying and checking") { p in try await Migration.run(s, into: d) { _, v in p(v) } }
            migrated = (s, r.copy); suite.log.write(.file, "Verified copy of \(r.files) files"); return CommandResult("\(r.files) files copied and verified", detail: "The original is still in place. You can now move it to the Trash.") },
        cmd("finishMove", "Trash the original of a verified copy", "", "checkmark.seal", effect: .writesFiles, recovery: "Run Undo last file change", preview: { [unowned self] _ in
            guard let m = migrated else { throw Problem("No verified copy is waiting") }; return try trashPreview([m.original]) }) { [unowned self] _ in
            guard let m = migrated else { throw Problem("No verified copy is waiting") }
            guard try await Migration.matches(m.original, m.copy) else { throw Problem("The original changed after it was copied. Copy it again.") }
            _ = try trash([m.original]); migrated = nil; return CommandResult("The original is in the Trash") },
    ] }

    private var driveCommands: [Command] {
        let drive = CommandInput("volume", "Drive", kind: .text)
        return [
        cmd("refresh", "Check drives", "", "externaldrive") { [unowned self] _ in refresh(); return CommandResult("\(volumes.count) drives connected") },
        cmd("eject", "Eject a drive", "Asks which apps are using it if macOS refuses", "eject", [drive], effect: .changesSetting, recovery: "Reconnect the drive", preview: { [unowned self] i in
            let v = try volume(i["volume"]); guard v.isEjectable else { throw Problem("\(v.name) cannot be ejected") }
            let needs = places.filter { $0.volumeID == v.id }.map(\.name); return CommandPreview("Eject \(v.name)?", changes: [Change(v.name, from: "Connected", to: "Ejected")], warning: needs.isEmpty ? nil : "These need it: \(needs.joined(separator: ", ")).", confirmLabel: "Eject") }) { [unowned self] i in
            let v = try volume(i["volume"]); guard v.isEjectable else { throw Problem("\(v.name) cannot be ejected") }
            guard !suite.isIsolated else { return CommandResult("\(v.name) would be ejected", detail: "Demonstration data. No drive was touched.") }
            do { try NSWorkspace.shared.unmountAndEjectDevice(at: v.url) } catch {
                holders = try? await DriveTools.holders(of: v.url); let n = holders?.prefix(4).map(\.name).joined(separator: ", ") ?? ""
                throw Problem("\(v.name) is in use\(n.isEmpty ? "" : " by \(n)"). Close those files and try again.") }
            return CommandResult("\(v.name) can be unplugged") },
        cmd("whoUses", "See which apps use a drive or folder", "Your own apps only. macOS hides the rest.", "questionmark.folder", [CommandInput("path", "Drive or folder", kind: .folder)]) { [unowned self] i in
            holders = try await DriveTools.holders(of: Files.existing(i["path"])); return CommandResult(holders!.isEmpty ? "No app of yours has files open there" : "\(holders!.count) apps have files open there", detail: holders!.prefix(6).map(\.name).joined(separator: ", ")) },
        cmd("health", "Check drive health", "", "stethoscope", [drive]) { [unowned self] i in
            let v = try volume(i["volume"]); guard !suite.isIsolated else { throw Problem("Drive health is not read in demonstration data") }
            let h = try await DriveTools.health(v.url); health[v.id] = h; return CommandResult(h.smart.map { "\(v.name): \($0)" } ?? "\(v.name) does not report its health", detail: h.note) },
        cmd("benchmark", "Measure drive speed", "Writes and reads a temporary file, then removes it", "speedometer", [folderInput, CommandInput("megabytes", "Size in MB", kind: .number, optional: true)], effect: .writesFiles, preview: { [unowned self] i in
            let u = try folder(i), mb = min(max(Int(i["megabytes"] ?? "") ?? 512, 8), 4096); return CommandPreview("Measure the speed of this drive?", changes: [Change("Temporary file in “\(u.lastPathComponent)”", to: "\(mb) MB, removed afterwards")], warning: "Results drop while other apps use the drive.", confirmLabel: "Measure") }) { [unowned self] i in
            let u = try folder(i), mb = min(max(Int(i["megabytes"] ?? "") ?? 512, 8), 4096), s = try await work("Measuring speed") { _ in try await DriveTools.benchmark(u, megabytes: mb) }
            speed[u.path] = s; return CommandResult("Write \(Int(s.write)) MB/s, read \(Int(s.read)) MB/s") },
        cmd("onMount", "Start a mode when a drive connects", "", "externaldrive.badge.checkmark", [drive, CommandInput("mode", "Mode ID", optional: true)], effect: .changesSetting, recovery: "Choose no mode", preview: { [unowned self] i in
            let v = try volume(i["volume"]); guard let id = i["mode"], !id.isEmpty else { return CommandPreview("Stop starting a mode with \(v.name)?") }
            guard let m = suite.modes.mode(id) else { throw Problem("That mode does not exist") }; let p = await suite.modes.plan(m)
            return CommandPreview("Start \(m.name) when \(v.name) connects?", changes: p.steps.filter(\.selectedByDefault).map { Change($0.action.label, from: $0.current, to: $0.target) }, warning: "It starts without asking again. Restore stays available in Modes.", confirmLabel: "Allow") }) { [unowned self] i in
            let v = try volume(i["volume"]); onMount[v.id] = i["mode"].flatMap { $0.isEmpty ? nil : $0 }; return CommandResult(onMount[v.id] == nil ? "Nothing starts with \(v.name)" : "Set for \(v.name)") },
    ] }

    private var savedCommands: [Command] { [
        cmd("addPlace", "Save a place", "Keeps track of a folder even if its drive is renamed", "bookmark", [CommandInput("path", "Folder or file", kind: .folder), CommandInput("name", "Name", optional: true), CommandInput("kind", "Kind", kind: .choice(SavedPlace.Kind.allCases.map(\.rawValue)), optional: true)], effect: .changesSetting) { [unowned self] i in
            if volumes.isEmpty { refresh() }
            let u = try Files.existing(i["path"]), k = SavedPlace.Kind(rawValue: i["kind"] ?? "") ?? .bookmark
            guard k != .models || SavedPlace.isModelStore(u) else { throw Problem("This is not an Ollama model folder. It should contain “blobs” and “manifests”.") }
            places.append(SavedPlace(u, name: i["name"], kind: k, volumes: volumes)); return CommandResult("Saved \(places.last!.name)") },
        cmd("removePlace", "Remove a saved place", "The files are not touched", "bookmark.slash", [CommandInput("id", "Place ID")], effect: .changesSetting) { [unowned self] i in places = places.filter { $0.id != i["id"] }; return CommandResult("Removed. The files are untouched.") },
        cmd("openPlace", "Open a saved place", "", "arrow.up.right.square", [CommandInput("id", "Place ID")], effect: .opensInterface) { [unowned self] i in
            refresh(); guard let p = places.first(where: { $0.id == i["id"] }) else { throw Problem("That place is no longer saved") }
            let path: String; switch p.state(volumes) { case .present: path = p.path; case .moved(let n): path = n; case .driveMissing(let d): throw Problem("Connect “\(d)” first"); case .missing: throw Problem("“\(p.name)” was not found") }
            if !suite.isIsolated { NSWorkspace.shared.open(URL(filePath: path)) }; return CommandResult("Opened \(p.name)") },
        cmd("checkPlaces", "Check saved places", "Finds missing drives and moved folders", "checklist") { [unowned self] _ in
            refresh(); let bad = places.filter { $0.state(volumes) != .present }
            return CommandResult(bad.isEmpty ? "All \(places.count) saved places are available" : "\(bad.count) need attention", detail: bad.prefix(4).map { "\($0.name): \($0.state(volumes).word.lowercased())" }.joined(separator: ", ")) },
        cmd("repairPlace", "Update a moved place", "Changes Workstation’s own record only", "arrow.right.circle", [CommandInput("id", "Place ID")], effect: .changesSetting, preview: { [unowned self] i in
            guard let p = places.first(where: { $0.id == i["id"] }), case .moved(let n) = p.state(volumes) else { throw Problem("Nothing to update") }; return CommandPreview("Update “\(p.name)”?", changes: [Change("Path", from: p.path, to: n)], warning: p.kind == .models ? "Ollama keeps its own setting. Change its model location in Ollama too." : nil, confirmLabel: "Update") }) { [unowned self] i in
            guard let p = places.first(where: { $0.id == i["id"] }), case .moved(let n) = p.state(volumes) else { throw Problem("Nothing to update") }
            var fresh = SavedPlace(URL(filePath: n), name: p.name, kind: p.kind, volumes: volumes); fresh.id = p.id; places = places.map { $0.id == p.id ? fresh : $0 }; return CommandResult("Updated \(p.name)") },
        cmd("saveSmart", "Save a smart folder", "", "folder.badge.questionmark", [CommandInput("title", "Name"), folderInput, CommandInput("name", "Name contains", optional: true), CommandInput("kind", "Kind", kind: .choice(FileCategory.allCases.map(\.rawValue)), optional: true), CommandInput("minimum", "At least, MB", kind: .number, optional: true), CommandInput("older", "Unchanged for days", kind: .number, optional: true), CommandInput("tag", "Tag", optional: true)], effect: .changesSetting) { [unowned self] i in
            smartFolders.append(SmartFolder(name: i["title"] ?? "", root: try folder(i).path, filter: Self.filter(i))); return CommandResult("Smart folder saved") },
        cmd("openSmart", "Open a smart folder", "", "folder.badge.questionmark", [CommandInput("id", "Smart folder ID")]) { [unowned self] i in
            guard let s = smartFolders.first(where: { $0.id == i["id"] }) else { throw Problem("That smart folder no longer exists") }; found = try await s.filter.find(in: Files.existing(s.root)); return CommandResult("\(found!.count) files in \(s.name)") },
        cmd("removeSmart", "Remove a smart folder", "", "folder.badge.minus", [CommandInput("id", "Smart folder ID")], effect: .changesSetting) { [unowned self] i in smartFolders = smartFolders.filter { $0.id != i["id"] }; return CommandResult("Smart folder removed") },
        cmd("addBackup", "Schedule a folder backup", "Copies new and changed files while Workstation runs. Not a replacement for Time Machine.", "clock.arrow.circlepath", [CommandInput("source", "Back up", kind: .folder), CommandInput("destination", "Into", kind: .folder), CommandInput("hours", "Every, hours", kind: .number)], effect: .writesFiles, recovery: "Remove the schedule. Copies stay.", preview: { i in
            let s = try Files.existing(i["source"]), d = Files.url(i["destination"]), p = try await SyncPlan.make(s, d); guard let h = Int(i["hours"] ?? ""), h > 0 else { throw Problem("Choose how many hours apart") }
            return CommandPreview("Back up “\(s.lastPathComponent)” every \(h) hours?", changes: [Change("Copies go to", to: d.path), Change("First backup", to: "\(p.of(.add).count + p.of(.update).count) files"), Change("Deleted files", to: "Kept in the backup")], confirmLabel: "Schedule") }) { [unowned self] i in
            let b = BackupPlan(source: try Files.existing(i["source"]).path, destination: Files.url(i["destination"]).path, hours: max(1, Int(i["hours"] ?? "") ?? 24)); backups.append(b); arm(); return CommandResult("Scheduled. \(try await backUp(b.id)) files copied now.") },
        cmd("backUpNow", "Back up now", "", "clock.arrow.circlepath", [CommandInput("id", "Backup ID")], effect: .writesFiles) { [unowned self] i in CommandResult("\(try await backUp(i["id"] ?? "")) files copied") },
        cmd("removeBackup", "Remove a backup schedule", "Copies stay where they are", "minus.circle", [CommandInput("id", "Backup ID")], effect: .changesSetting) { [unowned self] i in backups = backups.filter { $0.id != i["id"] }; arm(); return CommandResult("Schedule removed") },
    ] }

    public func search(_ query: String) async -> [SearchHit] {
        places.map { ($0, Fuzzy.score(query, $0.name)) }.filter { $0.1 > 0 }.map { SearchHit(id: "place." + $0.0.id, title: $0.0.name, subtitle: "\($0.0.kind.rawValue), \($0.0.path)", symbol: "bookmark", group: "Saved places", score: $0.1 * 0.8, command: "storage.openPlace", inputs: ["id": $0.0.id]) }
    }
    public var deviceLines: [DeviceLine] {
        var l = volumes.map { v in DeviceLine(v.id, v.name, detail: v.free.map { "\(Format.bytes($0)) free of \(Format.bytes(v.total))" } ?? "\(Format.bytes(v.total)), free space unavailable",
                                              control: v.isReadOnly ? "Read only" : v.isEjectable ? "Eject, health and speed test" : "Internal", symbol: v.isInternal ? "internaldrive" : "externaldrive") }
        if let p = preferred, !volumes.contains(where: { $0.id == p }) { l.append(DeviceLine(p, known[p] ?? "Your chosen drive", detail: "Not connected", control: "Reconnect it to use its files", symbol: "externaldrive.badge.xmark")) }
        return l
    }
    public func makeView() -> AnyView { AnyView(StorageView(m: self)) }

    /// Invented files, so an isolated window has something to show.
    func prepareSample() {
        guard suite.isIsolated, !Files.exists(home) else { return }
        for (p, kb) in [("Projects/Atlas/render.mov", 900), ("Projects/Atlas/notes.md", 12), ("Projects/Atlas/poster.png", 260), ("Projects/Harbour/mix.wav", 520), ("Projects/Harbour/cover.jpg", 140), ("Archive/2025.zip", 640), ("Documents/Manual.pdf", 310), ("Documents/Budget.csv", 24), ("Downloads/installer.dmg", 700), ("Downloads/clip.mp4", 380), ("Pictures/coast.heic", 210), ("Pictures/coast copy.heic", 210)] {
            let u = home.appending(path: p); try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true); try? Data(repeating: UInt8(kb % 251), count: kb * 1000).write(to: u)
        }
    }
}
