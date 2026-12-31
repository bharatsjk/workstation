import AppKit
import SwiftUI
import WSCore

@MainActor @Observable
public final class GamingModule: WorkstationModule {
    public static let info = ModuleInfo("gaming", "Gaming", group: .play, symbol: "gamecontroller", summary: "Your games, their settings, and a safe repair for moved Steam libraries.",
                                        background: "Notes when a game you own opens and closes, to count playtime and restore settings")
    @ObservationIgnored public let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    @ObservationIgnored var steam: URL
    @ObservationIgnored var volumes: VolumeSource
    @ObservationIgnored var opener: GameOpener
    @ObservationIgnored var bin: Bin
    @ObservationIgnored var steamIsRunning: () -> Bool = { !NSRunningApplication.runningApplications(withBundleIdentifier: "com.valvesoftware.steam").isEmpty }
    /// Asks an app to quit. It may refuse, for example to save work.
    @ObservationIgnored var askToQuit: (String) -> Bool = { id in NSRunningApplication.runningApplications(withBundleIdentifier: id).map { $0.terminate() }.contains(true) }
    @ObservationIgnored let events: NotificationCenter
    @ObservationIgnored let controllers = ControllerMonitor()
    /// Set in isolated suites, where a renamed drive is staged with disposable files.
    @ObservationIgnored public private(set) var fixture: SteamFixture?

    public private(set) var games: [Game] = []
    private(set) var bottles: [String] = []
    public private(set) var report: SteamLibraryCheck.Report?
    public private(set) var problem: String?
    public private(set) var loaded = false
    public private(set) var playing: PlaySession?
    /// The mode session started for a game, restored when it closes.
    @ObservationIgnored private var modeSession: String?
    @ObservationIgnored private var expected: String?
    @ObservationIgnored private var worstHeat = ProcessInfo.ThermalState.nominal
    @ObservationIgnored private var pid: pid_t?

    public required init(suite: Suite) {
        self.suite = suite; bin = .of(suite)
        if suite.isIsolated {
            var f = try? SteamFixture(at: suite.dataDirectory.appending(path: "Steam fixture")); try? f?.renameVolume(to: "Kestrel"); fixture = f
            steam = f?.steam ?? suite.dataDirectory; volumes = FixedVolumes(f?.volumes ?? []); opener = .none; events = NotificationCenter()
            steamIsRunning = { false }; askToQuit = { _ in false }
        } else {
            steam = URL(filePath: NSHomeDirectory() + "/Library/Application Support/Steam"); volumes = SystemVolumes(); opener = .system; events = NSWorkspace.shared.notificationCenter
        }
    }
    var profiles: [String: GameProfile] { get { suite.settings.get("gaming.profiles", [:]) } set { suite.settings.set("gaming.profiles", newValue) } }
    public var sessions: [PlaySession] { suite.settings.get("gaming.sessions", []) }
    /// Old library path to the volume it was last seen on.
    var knownVolumes: [String: String] { get { suite.settings.get("gaming.libraryVolumes", [:]) } set { suite.settings.set("gaming.libraryVolumes", newValue) } }
    var backupFolder: URL { suite.dataDirectory.appending(path: "Steam backups") }
    var saveFolder: URL { suite.dataDirectory.appending(path: "Game saves") }

    public func activate() {
        scope.observe(NSWorkspace.didLaunchApplicationNotification, center: events) { [weak self] n in
            guard let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, let p = a.bundleURL?.path ?? a.executableURL?.path else { return }
            self?.appOpened(p, pid: a.processIdentifier)
        }
        scope.observe(NSWorkspace.didTerminateApplicationNotification, center: events) { [weak self] n in
            guard let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.appClosed(pid: a.processIdentifier)
        }
        scope.observe(ProcessInfo.thermalStateDidChangeNotification) { [weak self] _ in self?.noteHeat() }
        suite.readings.demandChanged["gaming"] = { [weak self] in self?.publish() }
    }
    public func deactivate() { controllers.stop() }

    // MARK: Library
    public func load() async {
        let vols = volumes.volumes(), files = SteamLibraryCheck.files(in: steam); var out: [Game] = []
        do {
            if !files.isEmpty { let r = try SteamLibraryCheck.run(files: files, volumes: vols, known: knownVolumes); report = r; out = GameLibrary.steam(r.libraries, volumes: vols); remember(r, vols) }
            problem = nil
        } catch { problem = error.localizedDescription }
        let index = suite.host.module(AppsModule.self)?.index ?? AppIndex(roots: suite.isIsolated ? [] : AppIndex.standardRoots)
        if !suite.isIsolated { await index.load(); out += GameLibrary.apps(index.apps, volumes: vols) }
        if !suite.isIsolated { bottles = GameLibrary.bottles(URL(filePath: NSHomeDirectory() + "/Library/Application Support/CrossOver/Bottles")) }
        games = out; loaded = true
    }
    private func remember(_ r: SteamLibraryCheck.Report, _ vols: [Volume]) {
        var k = knownVolumes; for l in r.libraries where l.isPresent { if let v = SavedPlace.volume(of: l.path, in: vols) { k[l.path] = v.id } }
        if k != knownVolumes { knownVolumes = k }
    }
    func check() throws -> SteamLibraryCheck.Report {
        let files = SteamLibraryCheck.files(in: steam), vols = volumes.volumes()
        let r = try SteamLibraryCheck.run(files: files, volumes: vols, known: knownVolumes); report = r; remember(r, vols); return r
    }
    private func match(_ i: Inputs) throws -> (SteamLibraryCheck.Match, [URL]) {
        let r = try check(); guard let m = i["old"].flatMap({ o in r.matches.first { $0.old == o } }) ?? r.matches.first else { throw Problem(r.summary) }; return (m, r.files)
    }
    func game(_ key: String?) async throws -> Game {
        if !loaded { await load() }
        guard let key, let g = games.first(where: { $0.id == key || $0.appID == key || $0.path == key }) else { throw Problem("That game was not found. Its drive may be disconnected.") }; return g
    }

    // MARK: Playing
    /// The mode a profile stands for: its base mode, with the game's own settings on top.
    func definition(_ g: Game, _ p: GameProfile) -> ModeDefinition? {
        let base = p.mode.flatMap(suite.modes.mode)
        var actions = (base?.actions ?? []).filter { a in if a.optIn { return false }; if case .set(let c, _) = a.kind { return p.settings[c] == nil }; return true }
        actions += p.settings.sorted { $0.key < $1.key }.map { ModeAction("game.\($0.key)", suite.controls.controls[$0.key]?.label ?? $0.key, .set(control: $0.key, value: $0.value)) }
        guard !actions.isEmpty else { return nil }
        return ModeDefinition(id: "game." + g.id, name: g.name, symbol: "gamecontroller", summary: base.map { "\($0.name) for this game" } ?? "Settings for this game", actions: actions, isBuiltIn: false)
    }
    func launch(_ g: Game) async throws -> CommandResult {
        guard g.isPresent else { throw Problem("The files of \(g.name) are not there. Run Check Steam libraries.") }
        let p = profiles[g.id] ?? .init(); var notes: [String] = []
        if let old = modeSession { await suite.modes.restore(old); modeSession = nil }
        if let d = definition(g, p) {
            let steps = await suite.modes.activate(await suite.modes.plan(d))
            modeSession = suite.modes.sessions.last { $0.mode == d.id }?.id
            notes.append("\(steps.filter { $0.outcome == .done }.count) settings changed, restored when it closes")
        }
        let asked = p.quitApps.filter(askToQuit); if !asked.isEmpty { notes.append("Asked \(asked.count) apps to quit") }
        expected = g.id; worstHeat = ProcessInfo.processInfo.thermalState
        if let l = p.light, !suite.isIsolated { ControllerMonitor.setLight(l) }
        do {
            if let id = g.appID { guard let u = GameLibrary.steamURL(id, arguments: p.arguments) else { throw Problem("This game has no usable Steam ID") }; try await opener.openURL(u) }
            else { try await opener.openApp(URL(filePath: g.path), GameLibrary.split(p.arguments), p.showsHUD ? ["MTL_HUD_ENABLED": "1"] : [:]) }
        } catch { await finishMode(); expected = nil; throw error }
        return CommandResult(suite.isIsolated ? "\(g.name) would open" : "Opening \(g.name)", detail: notes.isEmpty ? nil : notes.joined(separator: ". "))
    }
    private func finishMode() async {
        guard let s = modeSession else { return }; modeSession = nil
        let r = await suite.modes.restore(s), bad = r.filter { $0.outcome == .failed }
        if !bad.isEmpty { suite.notices.post(.error, "Some settings were not restored", detail: bad.map(\.label).joined(separator: ", ")) }
    }
    /// The most specific game that contains this path.
    func appOpened(_ path: String, pid: pid_t) {
        guard playing == nil, let g = games.filter({ path == $0.path || path.hasPrefix($0.path + "/") }).max(by: { $0.path.count < $1.path.count }) else { return }
        self.pid = pid; expected = nil; worstHeat = ProcessInfo.processInfo.thermalState; playing = PlaySession(game: g.id, name: g.name, start: .now); publish()
    }
    func appClosed(pid: pid_t) { guard pid == self.pid else { return }; scope.task { [weak self] in await self?.endSession() } }
    func endSession(now: Date = .now) async {
        if var s = playing {
            s.end = now; s.heat = worstHeat.word; playing = nil; pid = nil
            // Launchers that open and close at once are not play.
            if s.seconds >= 5 { suite.settings.set("gaming.sessions", Array(([s] + sessions).prefix(1000))) }
        }
        expected = nil; await finishMode(); publish()
    }
    private func noteHeat() { let t = ProcessInfo.processInfo.thermalState; if playing != nil, t.rawValue > worstHeat.rawValue { worstHeat = t }; publish() }
    private func publish() {
        guard suite.readings.isWatched || playing != nil else { return }
        suite.readings.publish(Reading("game", module: "gaming", label: "Game", value: playing?.name, detail: playing.map { "Since \($0.start.formatted(date: .omitted, time: .shortened))" }, unavailableReason: "No game is running"))
        suite.readings.publish(Reading("heat", module: "gaming", label: "Heat", value: ProcessInfo.processInfo.thermalState.word, detail: "macOS thermal state"))
    }
    public func playtime(_ id: String? = nil) -> TimeInterval { sessions.filter { id == nil || $0.game == id }.reduce(0) { $0 + $1.seconds } }

    // MARK: Saves
    func saves(_ g: Game) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder(g), includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "zip" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
    private func folder(_ g: Game) -> URL { saveFolder.appending(path: g.id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "-")) }
    func backUpSaves(_ g: Game) async throws -> URL {
        guard let s = profiles[g.id]?.saves else { throw Problem("Choose the save folder of \(g.name) first") }
        let src = try Files.existing(s), dir = folder(g); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appending(path: Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: true).timeSeparator(.omitted)) + ".zip")
        let u = try await Archive.create([src], to: out, format: .zip); _ = try await Archive.verify(u)
        for old in saves(g).dropFirst(20) { _ = try bin.move(old) }
        return u
    }
    func restoreSaves(_ g: Game, _ backup: URL) async throws {
        guard playing?.game != g.id else { throw Problem("Close \(g.name) first") }
        guard let s = profiles[g.id]?.saves, Files.isInside(backup, folder(g)) else { throw Problem("That backup does not belong to \(g.name)") }
        let target = URL(filePath: s), tmp = target.deletingLastPathComponent().appending(path: ".ws-saves-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let out = try await Archive.extract(backup, into: tmp)
        // The current saves go to the Trash, so restoring the wrong backup can be undone.
        if Files.exists(target) { _ = try bin.move(target) }
        try FileManager.default.moveItem(at: out, to: target)
    }

    public var commands: [Command] {
        let id = "gaming", pick = CommandInput("game", "Game ID", placeholder: "steam:220")
        return [
            Command("gaming.checkLibraries", "Check Steam libraries", subtitle: "Finds libraries on renamed or missing drives. Reads only.", symbol: "checklist", module: id, keywords: ["steam", "half-life"]) { [unowned self] _ in
                let r = try check(); return CommandResult(r.summary, detail: r.matches.isEmpty ? nil : "Run Repair Steam library to see the change first.") },
            Command("gaming.repairLibrary", "Repair Steam library path", subtitle: "Backs up Steam’s list, then changes one path", symbol: "wrench.adjustable", module: id, keywords: ["steam"], inputs: [CommandInput("old", "Old path", optional: true)], effect: .writesFiles, recovery: "Copy the backup over Steam’s list while Steam is closed", preview: { [unowned self] i in
                let (m, files) = try match(i); var p = SteamLibraryCheck.preview(m, files: files, backups: backupFolder, names: names(m.new))
                if steamIsRunning() { p.warning = "Steam is running. Quit it first, or the repair will be refused." }; return p }) { [unowned self] i in
                let (m, files) = try match(i), b = try SteamLibraryCheck.repair(m, files: files, backups: backupFolder, steamIsRunning: steamIsRunning())
                suite.log.write(.file, "Repaired a Steam library path"); await load(); return CommandResult("Steam now looks in “\(m.new)”", detail: "\(b.count) backups kept in \(backupFolder.path)") },
            Command("gaming.refresh", "Refresh games", symbol: "arrow.clockwise", module: id) { [unowned self] _ in await load(); return CommandResult("\(games.count) games found") },
            Command("gaming.launch", "Play a game", subtitle: "Applies its profile, then opens it", symbol: "play", module: id, inputs: [pick], effect: .opensInterface, recovery: "Settings return when the game closes") { [unowned self] i in try await launch(try await game(i["game"])) },
            Command("gaming.endSession", "End game session", subtitle: "Restores settings now", symbol: "stop", module: id, effect: .changesSetting) { [unowned self] _ in await endSession(); return CommandResult("Session ended and settings restored") },
            Command("gaming.saveProfile", "Set up a game profile", subtitle: "Mode, launch arguments and apps to quit", symbol: "slider.horizontal.3", module: id, inputs: [pick, CommandInput("mode", "Mode ID", optional: true), CommandInput("arguments", "Launch arguments", optional: true), CommandInput("settings", "Settings, id=value per line", kind: .multiline, optional: true), CommandInput("quit", "Bundle IDs to quit", optional: true), CommandInput("hud", "Metal performance display", kind: .choice(["On", "Off"]), optional: true), CommandInput("light", "Controller light", placeholder: "#C6AD82", optional: true)], effect: .changesSetting, recovery: "Save an empty profile", preview: { [unowned self] i in
                let g = try await game(i["game"]), p = try profile(i, g); var c: [Change] = []
                if let d = definition(g, p) { let plan = await suite.modes.plan(d); c += plan.steps.map { s in if case .unavailable(let w) = s.state { return Change(s.action.label, to: "Skipped. \(w)") }; return Change(s.action.label, from: s.current, to: s.target, reversible: s.state != .oneWay) } }
                if !p.arguments.isEmpty { c.append(Change("Launch arguments", to: p.arguments)) }; if p.showsHUD { c.append(Change("Metal performance display", to: g.appID == nil ? "On" : "Not possible through Steam")) }
                c += p.quitApps.map { Change($0, to: "Asked to quit", reversible: false) }
                return CommandPreview("Use this each time \(g.name) starts?", changes: c, warning: c.isEmpty ? "This clears the profile." : nil, confirmLabel: "Save profile") }) { [unowned self] i in
                let g = try await game(i["game"]); profiles[g.id] = try profile(i, g); return CommandResult("Profile saved for \(g.name)") },
            Command("gaming.setSaves", "Choose a game’s save folder", symbol: "folder", module: id, inputs: [pick, CommandInput("folder", "Save folder", kind: .folder)], effect: .changesSetting) { [unowned self] i in
                let g = try await game(i["game"]), u = try Files.existing(i["folder"]); guard !StorageModule.isProtected(u) else { throw Problem("Choose the game’s own save folder") }
                profiles[g.id, default: .init()].saves = u.path; return CommandResult("Save folder set") },
            Command("gaming.backupSaves", "Back up game saves", symbol: "externaldrive.badge.timemachine", module: id, inputs: [pick], effect: .writesFiles, recovery: "Delete the backup") { [unowned self] i in let g = try await game(i["game"]), u = try await backUpSaves(g); return CommandResult("Saves of \(g.name) backed up", detail: Format.bytes(Files.size(of: u))) },
            Command("gaming.restoreSaves", "Restore game saves", symbol: "clock.arrow.circlepath", module: id, inputs: [pick, CommandInput("backup", "Backup", kind: .file)], effect: .writesFiles, recovery: "Current saves go to the Trash", preview: { [unowned self] i in
                let g = try await game(i["game"]); return CommandPreview("Restore the saves of \(g.name)?", changes: [Change("Current saves", from: profiles[g.id]?.saves, to: "Trash"), Change("Restored from", to: Files.url(i["backup"]).lastPathComponent)], confirmLabel: "Restore") }) { [unowned self] i in try await restoreSaves(try await game(i["game"]), Files.url(i["backup"])); return CommandResult("Saves restored") },
            Command("gaming.openROM", "Open a file with an emulator", symbol: "arcade.stick", module: id, inputs: [CommandInput("file", "Game file", kind: .file), CommandInput("emulator", "Emulator, by path", kind: .file)], effect: .opensInterface) { [unowned self] i in
                let f = try Files.existing(i["file"]), e = try await game(i["emulator"]); guard e.source == .emulator else { throw Problem("Choose an installed emulator") }
                try await opener.openFile(f, URL(filePath: e.path)); return CommandResult("Opening \(f.lastPathComponent) in \(e.name)") },
            Command("gaming.clearHistory", "Clear playtime", symbol: "trash", module: id, effect: .irreversible, preview: { [unowned self] _ in CommandPreview("Clear playtime?", changes: [Change("\(sessions.count) sessions", to: "Deleted", reversible: false)], confirmLabel: "Clear") }) { [unowned self] _ in suite.settings.remove("gaming.sessions"); return CommandResult("Playtime cleared") },
        ]
    }
    private func names(_ library: String) -> [String: String] {
        Dictionary(GameLibrary.steam([.init(path: library, contentID: nil, appIDs: [], isPresent: true)], volumes: []).compactMap { g in g.appID.map { ($0, g.name) } }) { a, _ in a }
    }
    private func profile(_ i: Inputs, _ g: Game) throws -> GameProfile {
        var p = GameProfile(mode: i["mode"].flatMap { $0.isEmpty ? nil : $0 }, arguments: i["arguments"] ?? "", showsHUD: i["hud"] == "On", saves: profiles[g.id]?.saves)
        if let m = p.mode, suite.modes.mode(m) == nil { throw Problem("That mode does not exist") }
        for l in (i["settings"] ?? "").split(whereSeparator: \.isNewline) { let kv = l.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }; guard kv.count == 2 else { throw Problem("Write each setting as id=value") }; p.settings[kv[0]] = kv[1] }
        p.quitApps = (i["quit"] ?? "").split { $0 == "," || $0.isWhitespace }.map(String.init)
        if let c = i["light"], !c.isEmpty { guard UInt32(c.replacingOccurrences(of: "#", with: ""), radix: 16) != nil else { throw Problem("Write the color as #C6AD82") }; p.light = c }
        return p
    }
    public func search(_ query: String) async -> [SearchHit] {
        guard !query.isEmpty else { return [] }
        if !loaded { await load() }
        var hits = games.filter { $0.source != .app }.map { ($0, Fuzzy.score(query, $0.name)) }.filter { $0.1 > 0 }.map { g, s in SearchHit(id: g.id, title: g.name, subtitle: "\(g.source.rawValue)" + (g.drive.map { " on \($0)" } ?? ""), symbol: "gamecontroller", group: "Games", score: s, command: "gaming.launch", inputs: ["game": g.id]) }
        // A game Steam cannot see is still worth finding, together with the reason.
        for m in report?.matches ?? [] { for g in GameLibrary.steam([.init(path: m.new, contentID: nil, appIDs: [], isPresent: true)], volumes: []) { let s = Fuzzy.score(query, g.name); if s > 0 {
            hits.append(SearchHit(id: "moved." + g.id, title: g.name, subtitle: "Steam looks in the old place. Now on \(m.volume.name).", symbol: "exclamationmark.triangle", group: "Games", score: s, command: "gaming.repairLibrary", inputs: ["old": m.old])) } } }
        return hits
    }
    public func makeView() -> AnyView { AnyView(GamingView(m: self)) }
}

struct GamingView: View {
    enum Tab: String, CaseIterable { case library = "Library", steam = "Steam check", time = "Playtime", controllers = "Controllers" }
    @Environment(\.theme) private var theme
    let m: GamingModule
    @State var tab = Tab.library
    @State private var selected: Game?
    var body: some View {
        Page("Gaming", subtitle: m.playing.map { "Playing \($0.name)" } ?? "\(m.games.count) games ready to play") {
            if m.playing != nil { CommandButton("gaming.endSession", title: "End session") }
            CommandButton("gaming.refresh", title: "Refresh")
        } content: {
            if let r = m.report, !r.missing.isEmpty, tab != .steam { steamProblem(r) }
            Picker("Section", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
            switch tab { case .library: library; crossOver; case .steam: steam; case .time: time; case .controllers: ControllersView(monitor: m.controllers, isolated: m.suite.isIsolated) }
        }.task { if !m.loaded { await m.load() } }
    }
    private func steamProblem(_ r: SteamLibraryCheck.Report) -> some View {
        Block("Steam cannot find a library", note: r.matches.isEmpty ? "Drive not connected" : "Found on another drive name") {
            if let x = r.matches.first { CommandButton("gaming.repairLibrary", title: "Review repair…", inputs: ["old": x.old], style: .primary) }
        } content: {
            ForEach(r.matches) { x in
                Row("Steam looks in", detail: x.old) { Tag("Missing", symbol: "xmark") }
                Row("The library is in", detail: x.new) { Tag("\(x.apps.count) games match", symbol: "checkmark") }
                Text(x.evidence.joined(separator: ". ") + ". Nothing changes until you confirm.").font(.callout).foregroundStyle(theme.inkSoft)
            }
            ForEach(r.unresolved) { l in Row(l.path, detail: "Connect the drive that holds it, then check again") { Tag("Missing", symbol: "xmark") } }
        }
    }
    @ViewBuilder private var library: some View {
        if let p = m.problem { EmptyNote("Steam’s list could not be read", p) }
        if let g = selected { ProfileEditor(m: m, game: g) { selected = nil }.id(g.id) }
        if m.games.isEmpty { EmptyNote(!m.loaded ? "Looking for games" : m.report?.missing.isEmpty == false ? "No games within reach" : "No games found", m.report?.missing.isEmpty == false ? "They return once Steam’s library is found again." : "Steam games, Mac games, emulators and CrossOver apps appear here.") }
        LazyVStack(spacing: 0) {
            ForEach(m.games) { g in
                let time = m.playtime(g.id)
                Row(g.name, detail: [g.source.rawValue, g.drive, g.size.map(Format.bytes), time > 0 ? "Played \(Format.duration(time))" : nil].compactMap { $0 }.joined(separator: " · "), symbol: g.source == .emulator ? "arcade.stick" : "gamecontroller") {
                    HStack { if !g.isPresent { Tag("Files missing", symbol: "exclamationmark.triangle") }; if g.source == .emulator { CommandButton("gaming.openROM", title: "Open file…", inputs: ["emulator": g.path]) }; Button("Profile") { selected = g }.buttonStyle(.ws); CommandButton("gaming.launch", title: "Play", inputs: ["game": g.id]) }
                }
            }
        }
    }
    @ViewBuilder private var crossOver: some View {
        if !m.bottles.isEmpty { Block("CrossOver bottles", note: "Apps you install with a launcher appear in the list above") { ForEach(m.bottles, id: \.self) { Row($0, symbol: "wineglass") } } }
    }
    @ViewBuilder private var steam: some View {
        HStack { CommandButton("gaming.checkLibraries", title: "Check again"); Text("Reads Steam’s list. Changes nothing.").font(.callout).foregroundStyle(theme.inkSoft) }
        if let r = m.report {
            if !r.missing.isEmpty { steamProblem(r) }
            Block("Libraries Steam knows") { ForEach(r.libraries) { l in Row((l.path as NSString).lastPathComponent, detail: l.path) { Tag(l.isPresent ? "Available" : "Missing", symbol: l.isPresent ? "checkmark" : "xmark") } } }
        } else { EmptyNote("Steam was not found", "If Steam is installed, open it once so it writes its library list.") }
    }
    @ViewBuilder private var time: some View {
        let s = m.sessions
        ReadingStrip([Reading("t", module: "gaming", label: "Total", value: s.isEmpty ? nil : Format.duration(m.playtime()), sampledAt: nil, unavailableReason: "No sessions yet"), Reading("n", module: "gaming", label: "Sessions", value: "\(s.count)", sampledAt: nil),
                      Reading("a", module: "gaming", label: "Average", value: s.isEmpty ? nil : Format.duration(m.playtime() / Double(s.count)), sampledAt: nil, unavailableReason: "No sessions yet"), Reading("h", module: "gaming", label: "Heat now", value: ProcessInfo.processInfo.thermalState.word, detail: "Temperatures are not public", sampledAt: nil)])
        Block("Sessions") { if !s.isEmpty { CommandButton("gaming.clearHistory", title: "Clear…") } } content: {
            if s.isEmpty { EmptyNote("Nothing recorded", "Playtime counts from when Workstation sees a game open until it closes.") }
            ForEach(s.prefix(40)) { x in Row(x.name, value: Format.duration(x.seconds), detail: x.start.formatted(date: .abbreviated, time: .shortened) + (x.heat.map { ". Hottest: \($0.lowercased())" } ?? "")) }
        }
    }
}

struct ProfileEditor: View {
    @Environment(\.theme) private var theme
    let m: GamingModule, game: Game, close: () -> Void
    @State private var p: GameProfile
    @State private var quit: String
    @State private var backups: [URL] = []
    init(m: GamingModule, game: Game, close: @escaping () -> Void) { self.m = m; self.game = game; self.close = close; let q = m.profiles[game.id] ?? .init(); _p = State(initialValue: q); _quit = State(initialValue: q.quitApps.joined(separator: ", ")) }
    private var inputs: Inputs { ["game": game.id, "mode": p.mode ?? "", "arguments": p.arguments, "settings": p.settings.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "\n"), "quit": quit, "hud": p.showsHUD ? "On" : "Off", "light": p.light ?? ""] }
    var body: some View {
        Block("Profile for \(game.name)") { HStack { Button("Close", action: close).buttonStyle(.ws); CommandButton("gaming.saveProfile", title: "Review and save…", inputs: inputs, style: .primary) } } content: {
            Row("Mode", detail: "Starts with the game and is restored when it closes") { Picker("Mode", selection: $p.mode) { Text("None").tag(String?.none); ForEach(m.suite.modes.all) { Text($0.name).tag(String?.some($0.id)) } }.labelsHidden().fixedSize() }
            // Resolution, refresh rate, lighting and anything else another module can set and put back.
            ForEach(m.suite.controls.all.filter { !$0.choices().isEmpty && $0.id != "clipboard.capture" }) { c in
                Row(c.label) { Picker(c.label, selection: .init(get: { p.settings[c.id] ?? "" }, set: { p.settings[c.id] = $0.isEmpty ? nil : $0 })) { Text("Leave as is").tag(""); ForEach(c.choices(), id: \.value) { Text($0.label).tag($0.value) } }.labelsHidden().fixedSize() }
            }
            Row("Launch arguments", detail: game.appID == nil ? nil : "Steam asks you to confirm them") { TextField("None", text: $p.arguments).textFieldStyle(.roundedBorder).frame(width: 220) }
            if game.appID == nil { Row("Frame rate and frame times", detail: "Apple’s Metal display, drawn by the game itself. Only for games that use Metal.") { Toggle("Show", isOn: $p.showsHUD).labelsHidden() } }
            Row("Ask these apps to quit", detail: "Bundle IDs. Apps with unsaved work will ask first.") { TextField("None", text: $quit).textFieldStyle(.roundedBorder).frame(width: 220) }
            Row("Controller light", detail: "For controllers with a light, such as DualSense") { TextField("#C6AD82", text: .init(get: { p.light ?? "" }, set: { p.light = $0.isEmpty ? nil : $0 })).textFieldStyle(.roundedBorder).frame(width: 90) }
            Row("Saves", detail: m.profiles[game.id]?.saves ?? "No folder chosen") { HStack { CommandButton("gaming.setSaves", title: "Folder…", inputs: ["game": game.id]); if m.profiles[game.id]?.saves != nil { CommandButton("gaming.backupSaves", title: "Back up", inputs: ["game": game.id]) { _ in backups = m.saves(game) } } } }
            ForEach(backups.prefix(5), id: \.self) { b in Row(b.deletingPathExtension().lastPathComponent, value: Format.bytes(Files.size(of: b))); CommandButton("gaming.restoreSaves", title: "Restore…", inputs: ["game": game.id, "backup": b.path]) }
        }.onAppear { backups = m.saves(game) }
    }
}

private struct ControllersView: View {
    @Environment(\.theme) private var theme
    let monitor: ControllerMonitor, isolated: Bool
    var body: some View {
        Block("Controllers", note: "Read only while this page is open") {
            if monitor.pads.isEmpty { EmptyNote("No controller connected", "Pair one in Bluetooth settings or plug it in, then press a button.") }
            ForEach(monitor.pads) { p in
                Row(p.name, detail: p.kind, symbol: "gamecontroller") { HStack { if p.hasLight { Tag("Light") }; if p.hasRumble { Tag("Rumble") }; Text(p.battery.map { Format.percent($0) + (p.charging ? ", charging" : "") } ?? "Battery unavailable") } }
            }
        }.onAppear { if !isolated { monitor.start() } }.onDisappear { monitor.stop() }
        if !monitor.pads.isEmpty {
            Block("Input test") {
                Row("Pressed", value: monitor.pressed.isEmpty ? "Nothing" : monitor.pressed.sorted().joined(separator: ", "))
                HStack(spacing: Space.xl) { stick("Left stick", monitor.left); stick("Right stick", monitor.right)
                    VStack(alignment: .leading) { Text("Triggers").font(.caption).foregroundStyle(theme.inkSoft); Meter(monitor.triggers.0).frame(width: 140); Meter(monitor.triggers.1).frame(width: 140); Text("\(Format.percent(monitor.triggers.0)) and \(Format.percent(monitor.triggers.1))").monospacedDigit() } }
            }
        }
    }
    private func stick(_ name: String, _ p: CGPoint) -> some View {
        VStack(alignment: .leading) {
            Text(name).font(.caption).foregroundStyle(theme.inkSoft)
            ZStack { Circle().strokeBorder(theme.line); Circle().fill(theme.accent).frame(width: 10, height: 10).offset(x: p.x * 32, y: -p.y * 32) }.frame(width: 76, height: 76)
            Text(String(format: "%+.2f, %+.2f", p.x, p.y)).monospacedDigit()
        }.accessibilityElement(children: .combine)
    }
}
