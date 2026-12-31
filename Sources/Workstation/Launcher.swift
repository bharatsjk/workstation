import AppKit
import Carbon.HIToolbox
import CryptoKit
import SwiftUI
import Translation
import WSCore

struct WebShortcut: Codable, Identifiable, Equatable { var id = UUID(); var keyword: String, name: String, url: String
    static let defaults = [WebShortcut(keyword: "g", name: "Google", url: "https://www.google.com/search?q={query}"), WebShortcut(keyword: "ddg", name: "DuckDuckGo", url: "https://duckduckgo.com/?q={query}"),
        WebShortcut(keyword: "yt", name: "YouTube", url: "https://www.youtube.com/results?search_query={query}"), WebShortcut(keyword: "gh", name: "GitHub", url: "https://github.com/search?q={query}"),
        WebShortcut(keyword: "wiki", name: "Wikipedia", url: "https://en.wikipedia.org/w/index.php?search={query}"), WebShortcut(keyword: "apple", name: "Apple Developer", url: "https://developer.apple.com/search/?q={query}")]
    /// Percent-encodes the query and only ever returns http or https.
    func resolve(_ query: String) -> URL? {
        var allowed = CharacterSet.alphanumerics; allowed.insert(charactersIn: "-._~")
        guard let q = query.addingPercentEncoding(withAllowedCharacters: allowed), let u = URL(string: url.replacingOccurrences(of: "{query}", with: q)), ["https", "http"].contains(u.scheme) else { return nil }
        return u
    }
}
struct Snippet: Codable, Identifiable, Equatable { var id = UUID(); var trigger: String, text: String }
struct Calculation: Codable, Identifiable, Equatable { var id = UUID(); var expression: String, answer: String, date: Date }

/// A folder with extension.json. Runs only after review, and only while its files are unchanged.
struct ExtensionManifest: Codable, Equatable {
    struct Item: Codable, Equatable { var id: String, title: String, executable: String, arguments: [String], input: String? }
    var id: String, name: String, version: String, commands: [Item]
}
enum Extensions {
    struct Found: Identifiable { var id: String { manifest.id }; let folder: URL, manifest: ExtensionManifest, digest: String }
    static func scan(_ root: URL) -> [Found] {
        ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []).compactMap { f in
            guard let d = try? Data(contentsOf: f.appending(path: "extension.json")), let m = try? JSONDecoder().decode(ExtensionManifest.self, from: d), m.id.wholeMatch(of: /[a-z0-9.\-]{3,60}/) != nil,
                  m.commands.allSatisfy({ inside($0.executable, f) != nil }) else { return nil }
            return fingerprint(f).map { Found(folder: f, manifest: m, digest: $0) }
        }.sorted { $0.manifest.name < $1.manifest.name }
    }
    /// Every file in the folder with its path, so a changed helper needs a new review. Nil when something cannot be read or a link leads outside.
    static func fingerprint(_ folder: URL) -> String? {
        let fm = FileManager.default, root = folder.resolvingSymlinksInPath().standardizedFileURL.path
        guard let names = fm.enumerator(atPath: root)?.compactMap({ $0 as? String }).sorted(), names.count < 5000 else { return nil }
        var h = SHA256()
        for n in names where !n.hasSuffix(".DS_Store") {
            let u = URL(filePath: root).appending(path: n); guard let type = (try? fm.attributesOfItem(atPath: u.path))?[.type] as? FileAttributeType else { return nil }
            h.update(data: Data("\(n.utf8.count):\(n):\(type.rawValue):".utf8))
            switch type {
            case .typeDirectory: break
            case .typeSymbolicLink: guard u.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root + "/"), let t = try? fm.destinationOfSymbolicLink(atPath: u.path) else { return nil }; h.update(data: Data(t.utf8))
            case .typeRegular: guard let d = try? Data(contentsOf: u, options: .mappedIfSafe) else { return nil }; h.update(data: Data(SHA256.hash(data: d)))
            default: return nil
            }
        }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }
    /// Executables must sit inside the extension folder, after resolving links.
    static func inside(_ path: String, _ folder: URL) -> URL? {
        let u = folder.appending(path: path).resolvingSymlinksInPath().standardizedFileURL, root = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        return u.path.hasPrefix(root) && FileManager.default.isExecutableFile(atPath: u.path) ? u : nil
    }
}

@MainActor @Observable
final class LauncherModule: WorkstationModule {
    static let info = ModuleInfo("launcher", "Launcher", group: .workspace, symbol: "magnifyingglass", summary: "Answers, snippets, web shortcuts and file search for the palette.", background: "Nothing, unless text expansion is on")
    let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    @ObservationIgnored private var expansion: UUID?
    var snippets: [Snippet] { get { suite.settings.get("snippets", []) } set { suite.settings.set("snippets", newValue); if expansionOn { startExpansion() } } }
    var web: [WebShortcut] { get { suite.settings.get("web.shortcuts", WebShortcut.defaults) } set { suite.settings.set("web.shortcuts", newValue) } }
    /// Short name to command ID.
    var aliases: [String: String] { get { suite.settings.get("aliases", [:]) } set { suite.settings.set("aliases", newValue) } }
    var calculations: [Calculation] { get { suite.settings.get("calculations", []) } set { suite.settings.set("calculations", Array(newValue.prefix(100))) } }
    var rates: Rates? { get { suite.settings.get("rates", nil) } set { suite.settings.set("rates", newValue) } }
    var expansionOn: Bool { suite.settings.get("expansion.on", false) }
    var extensionRoot: URL { suite.dataDirectory.appending(path: "Extensions") }
    /// Extension ID to approved digest.
    var approved: [String: String] { get { suite.settings.get("private.extensions", [:]) } set { suite.settings.set("private.extensions", newValue) } }

    init(suite: Suite) { self.suite = suite }
    func activate() {
        if expansionOn, suite.permissions.isGranted(.accessibility) { startExpansion() }
        loadExtensions()
        guard !suite.isIsolated else { return }
        scope.observe(NSWorkspace.didLaunchApplicationNotification, center: NSWorkspace.shared.notificationCenter) { [weak self] n in
            guard let self, let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, app.activationPolicy == .regular, let u = app.bundleURL else { return }
            self.remember(u.path)
        }
    }
    func remember(_ path: String) { suite.settings.set("recents", Array(([path] + recents.filter { $0 != path }).prefix(20))) }
    var recents: [String] { suite.settings.get("recents", []) }

    var commands: [Command] {
        let m = Self.info.id
        return [
            Command("launcher.open", "Open file or app", symbol: "arrow.up.right.square", module: m, inputs: [CommandInput("path", "Path", kind: .file)], effect: .opensInterface) { [suite] i in
                let u = URL(filePath: i["path"]!); guard FileManager.default.fileExists(atPath: u.path) else { throw Problem("\(u.lastPathComponent) is no longer there. Its drive may be disconnected.") }
                if !suite.isIsolated { try await NSWorkspace.shared.open(u, configuration: .init()) }; self.remember(u.path); return CommandResult("Opened \(u.deletingPathExtension().lastPathComponent)")
            },
            Command("launcher.web", "Open website", symbol: "globe", module: m, inputs: [CommandInput("url", "Address")], effect: .network) { [suite] i in
                guard let u = URL(string: i["url"]!), ["http", "https"].contains(u.scheme) else { throw Problem("That is not a web address") }
                if !suite.isIsolated { NSWorkspace.shared.open(u) }; return CommandResult("Opened \(u.host() ?? "website")")
            },
            Command("launcher.settings", "Open system settings", subtitle: "Jump to a settings pane", symbol: "gearshape", module: m, keywords: ["preferences"], inputs: [CommandInput("pane", "Pane", kind: .choice(Self.panes.map(\.0)))], effect: .opensInterface) { [suite] i in
                guard let p = Self.panes.first(where: { $0.0 == i["pane"] }), let u = URL(string: "x-apple.systempreferences:" + p.1) else { throw Problem("Unknown pane") }
                if !suite.isIsolated { NSWorkspace.shared.open(u) }; return CommandResult("Opened \(p.0)")
            },
            Command("launcher.rates", "Update currency rates", subtitle: "Downloads today’s European Central Bank reference rates", symbol: "eurosign.arrow.circlepath", module: m, keywords: ["currency", "exchange"], effect: .network,
                    preview: { _ in CommandPreview("Download currency rates?", changes: [Change("Rates", from: self.rates?.date ?? "None", to: "Latest from ecb.europa.eu", reversible: false)], warning: "This makes one request to ecb.europa.eu. Nothing about you is sent.", confirmLabel: "Download") }) { [suite] _ in
                guard !suite.isIsolated else { throw Problem("Network use is off in this isolated session") }
                let (d, _) = try await URLSession(configuration: .ephemeral).data(for: URLRequest(url: Rates.source, timeoutInterval: 10))
                self.rates = try Rates.parse(String(decoding: d, as: UTF8.self)); return CommandResult("Rates updated", detail: "Dated \(self.rates!.date)")
            },
            Command("launcher.define", "Define a word", symbol: "character.book.closed", module: m, keywords: ["dictionary"], inputs: [CommandInput("word", "Word")]) { i in
                guard let d = Definitions.lookUp(i["word"]!) else { throw Problem("No definition in the dictionaries turned on in the Dictionary app") }
                return CommandResult(String(d.prefix(600)), copyable: d)
            },
            Command("launcher.translate", "Translate text", subtitle: "On this Mac, with installed languages", symbol: "translate", module: m, inputs: [CommandInput("text", "Text", kind: .multiline), CommandInput("from", "From", kind: .choice(Self.languages)), CommandInput("to", "To", kind: .choice(Self.languages))]) { i in
                let a = Locale.Language(identifier: i["from"]!), b = Locale.Language(identifier: i["to"]!)
                guard await LanguageAvailability().status(from: a, to: b) == .installed else { throw Problem("Download \(i["from"]!) and \(i["to"]!) in System Settings, General, Language & Region, Translation Languages") }
                let r = try await TranslationSession(installedSource: a, target: b).translate(i["text"]!); return CommandResult(r.targetText, copyable: r.targetText)
            },
            Command("launcher.findFiles", "Search files", symbol: "doc.text.magnifyingglass", module: m, inputs: [CommandInput("name", "Name contains"), CommandInput("folder", "Inside", kind: .folder, optional: true)]) { i in
                let hits = try await self.files(named: i["name"]!, in: i["folder"].map { URL(filePath: $0) }, limit: 50); return CommandResult("\(hits.count) found", detail: hits.map(\.path).joined(separator: "\n"))
            },
            Command("launcher.expansion", "Turn text expansion on or off", subtitle: "Replaces snippet triggers as you type in other apps", symbol: "text.append", module: m, permissions: [.accessibility], effect: .changesSetting, recovery: "Run it again") { _ in
                let on = !self.expansionOn; self.suite.settings.set("expansion.on", on); on ? self.startExpansion() : self.scope.release(self.expansion)
                return CommandResult("Text expansion is \(on ? "on" : "off")")
            },
        ]
    }

    static let languages = ["en", "es", "fr", "de", "it", "pt", "ja", "ko", "zh", "hi", "ar", "nl", "pl", "ru", "tr", "uk"]
    static let panes: [(String, String)] = [("Displays", "com.apple.Displays-Settings.extension"), ("Sound", "com.apple.Sound-Settings.extension"), ("Battery", "com.apple.Battery-Settings.extension"), ("Bluetooth", "com.apple.BluetoothSettings"), ("Wi-Fi", "com.apple.wifi-settings-extension"), ("Network", "com.apple.Network-Settings.extension"), ("Keyboard", "com.apple.Keyboard-Settings.extension"), ("Mouse", "com.apple.Mouse-Settings.extension"), ("Notifications", "com.apple.Notifications-Settings.extension"), ("Focus", "com.apple.Focus-Settings.extension"), ("Appearance", "com.apple.Appearance-Settings.extension"), ("Privacy & Security", "com.apple.settings.PrivacySecurity.extension"), ("Storage", "com.apple.settings.Storage"), ("Login Items", "com.apple.LoginItems-Settings.extension"), ("Software Update", "com.apple.Software-Update-Settings.extension"), ("Desktop & Dock", "com.apple.Desktop-Settings.extension"), ("Wallpaper", "com.apple.Wallpaper-Settings.extension"), ("Time Machine", "com.apple.Time-Machine-Settings.extension"), ("Accessibility", "com.apple.Accessibility-Settings.extension"), ("General", "com.apple.systempreferences.GeneralSettings")]

    /// Spotlight by name, or a bounded walk when a folder is given or Spotlight is unavailable.
    func files(named q: String, in folder: URL? = nil, limit: Int = 12) async throws -> [URL] {
        guard q.count > 1 else { return [] }
        if let folder { return await Task.detached { Self.walk(folder, q, limit) }.value }
        guard !suite.isIsolated else { return [] }
        let r = try await Tool.run("/usr/bin/mdfind", ["-name", q], timeout: 3)
        return r.out.split(separator: "\n").lazy.map { URL(filePath: String($0)) }.filter { u in !["/Library/", "/System/", "/.", "/private/"].contains { u.path.contains($0) } }.prefix(limit).map { $0 }
    }
    nonisolated static func walk(_ root: URL, _ q: String, _ limit: Int) -> [URL] {
        var out: [URL] = [], seen = 0
        let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants])
        while let u = e?.nextObject() as? URL, out.count < limit, seen < 200_000 { seen += 1; if u.lastPathComponent.localizedCaseInsensitiveContains(q) { out.append(u) } }
        return out
    }

    func search(_ q: String) async -> [SearchHit] {
        var out: [SearchHit] = []
        let words = q.split(separator: " ", maxSplits: 1).map(String.init)
        if words.count == 2, let w = web.first(where: { $0.keyword == words[0].lowercased() }), let u = w.resolve(words[1]) {
            out.append(SearchHit(id: "web." + w.keyword, title: "Search \(w.name) for “\(words[1])”", subtitle: u.host() ?? "", symbol: "globe", group: "Web", score: 1, command: "launcher.web", inputs: ["url": u.absoluteString]))
        }
        if words.count == 2, words[0].lowercased() == "define" { out.append(SearchHit(id: "define", title: "Define “\(words[1])”", symbol: "character.book.closed", group: "Answers", score: 1, command: "launcher.define", inputs: ["word": words[1]])) }
        for p in Self.panes { let s = Fuzzy.score(q, p.0); if s > 0.55 { out.append(SearchHit(id: "pane." + p.1, title: "\(p.0) settings", subtitle: "System Settings", symbol: "gearshape", group: "Settings", score: s * 0.8, command: "launcher.settings", inputs: ["pane": p.0])) } }
        for (i, p) in recents.prefix(8).enumerated() {
            let u = URL(filePath: p), s = Fuzzy.score(q, u.deletingPathExtension().lastPathComponent)
            if s > 0.5 { out.append(SearchHit(id: "recent." + p, title: u.deletingPathExtension().lastPathComponent, subtitle: "Recent", symbol: "clock", group: "Recent", score: s * 0.9 - Double(i) * 0.005, icon: { NSWorkspace.shared.icon(forFile: p) }, command: "launcher.open", inputs: ["path": p])) }
        }
        if q.count > 2, !Task.isCancelled {
            for u in (try? await files(named: q, limit: 6)) ?? [] where u.pathExtension != "app" {
                out.append(SearchHit(id: "file." + u.path, title: u.lastPathComponent, subtitle: u.deletingLastPathComponent().path, symbol: "doc", group: "Files", score: 0.4 * max(Fuzzy.score(q, u.lastPathComponent), 0.5), command: "launcher.open", inputs: ["path": u.path]))
            }
        }
        return out
    }

    // MARK: Text expansion

    private func startExpansion() {
        scope.release(expansion)
        guard !suite.isIsolated else { return }
        var matcher = ExpansionMatcher(Dictionary(snippets.map { ($0.trigger, $0.text) }) { $1 })
        let monitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { e in
            // Password fields turn on secure input. Never look at those keys.
            guard e.type == .keyDown, !IsSecureEventInputEnabled(), e.modifierFlags.isDisjoint(with: [.command, .control]) else { matcher.reset(); return }
            guard let r = matcher.type(e.characters ?? "") else { return }
            Self.replace(deleting: r.delete, with: r.insert)
        }
        expansion = scope.hold { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
    private static func replace(deleting n: Int, with text: String) {
        let src = CGEventSource(stateID: .privateState)
        for _ in 0..<n { for down in [true, false] { CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_Delete), keyDown: down)?.post(tap: .cghidEventTap) } }
        for chunk in Array(text.utf16).chunked(20) { for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down); e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk); e?.post(tap: .cghidEventTap)
        } }
    }

    // MARK: Extensions

    func loadExtensions() {
        suite.commands.unregister(module: "extensions")
        for x in Extensions.scan(extensionRoot) where approved[x.id] == x.digest {
            suite.commands.register(x.manifest.commands.map { c in
                Command("ext.\(x.id).\(c.id)", c.title, subtitle: x.manifest.name, symbol: "puzzlepiece.extension", module: "extensions", inputs: c.input.map { [CommandInput("input", $0)] } ?? [], effect: .writesFiles) { [weak self] i in
                    guard let self, let now = Extensions.scan(self.extensionRoot).first(where: { $0.id == x.id }), now.digest == self.approved[x.id], let exe = Extensions.inside(c.executable, now.folder) else { throw Problem("\(x.manifest.name) changed since you approved it. Review it again.") }
                    let r = try await Tool.run(exe.path, c.arguments.map { $0.replacingOccurrences(of: "{input}", with: i["input"] ?? "") }, in: now.folder)
                    guard r.ok else { throw Problem("\(c.title) failed: \(r.err.prefix(200))") }
                    return CommandResult(r.out.isEmpty ? "Done" : String(r.out.prefix(500)).trimmingCharacters(in: .whitespacesAndNewlines), copyable: r.out)
                }
            })
        }
    }
    func deactivate() { suite.commands.unregister(module: "extensions") }
    func makeView() -> AnyView { AnyView(LauncherPage(module: self)) }
}
extension Array { func chunked(_ n: Int) -> [[Element]] { stride(from: 0, to: count, by: n).map { Array(self[$0..<Swift.min($0 + n, count)]) } } }

struct LauncherPage: View {
    @Environment(\.theme) private var theme
    @Bindable var module: LauncherModule
    @State var tab = "Snippets"
    @State private var a = ""
    @State private var b = ""
    @State private var found: [Extensions.Found] = []
    var body: some View {
        Page("Launcher", subtitle: "What the palette can answer and expand.") { } content: {
            Picker("Section", selection: $tab) { ForEach(["Snippets", "Web", "Aliases", "Calculations", "Extensions"], id: \.self) { Text($0) } }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 520, alignment: .leading)
            switch tab {
            case "Snippets":
                Block("Snippets", note: "{date}, {time} and {uuid} fill themselves in") { CommandButton("launcher.expansion", title: module.expansionOn ? "Turn off expansion" : "Turn on expansion") } content: {
                    ForEach(module.snippets) { s in Row(s.trigger, detail: s.text) { remove { module.snippets.removeAll { $0.id == s.id } } } }
                    adder("Trigger, such as ;sig", "Replacement text") { module.snippets.append(Snippet(trigger: a, text: b)) }
                }
            case "Web":
                Block("Web shortcuts", note: "Type the keyword, a space, then your search") {
                    ForEach(module.web) { w in Row("\(w.keyword)   \(w.name)", detail: w.url) { remove { module.web.removeAll { $0.id == w.id } } } }
                    adder("Keyword", "https://example.com/?q={query}") { module.web.append(WebShortcut(keyword: a.lowercased(), name: URL(string: b)?.host() ?? a, url: b)) }
                }
            case "Aliases":
                Block("Aliases", note: "A short name for any command") {
                    ForEach(module.aliases.sorted { $0.key < $1.key }, id: \.key) { k, v in Row(k, detail: module.suite.commands.commands[v]?.title ?? v) { remove { module.aliases[k] = nil } } }
                    HStack { TextField("Alias", text: $a).textFieldStyle(.roundedBorder).frame(width: 140)
                        Picker("Command", selection: $b) { Text("Choose a command").tag(""); ForEach(module.suite.commands.all) { Text($0.title).tag($0.id) } }.labelsHidden()
                        Button("Add") { module.aliases[a.lowercased()] = b; a = ""; b = "" }.buttonStyle(.ws).disabled(a.isEmpty || b.isEmpty) }
                }
            case "Calculations":
                Block("Recent calculations") { Button("Clear") { module.calculations = [] }.buttonStyle(.ws).disabled(module.calculations.isEmpty) } content: {
                    if module.calculations.isEmpty { EmptyNote("No calculations yet", "Type a sum such as 48 * 1.15 in the palette and press Return to copy it.") }
                    ForEach(module.calculations) { Row($0.expression, value: $0.answer) }
                }
                Block("Currency", note: module.rates.map { "European Central Bank rates from \($0.date)" }) { CommandButton("launcher.rates") } content: { if module.rates == nil { EmptyNote("No rates on this Mac", "Conversions such as 20 usd to eur need a rate file. It downloads only when you ask.") } }
            default:
                Block("Extensions", note: "Each one stays off until you review it") { Button("Open folder") { try? FileManager.default.createDirectory(at: module.extensionRoot, withIntermediateDirectories: true); NSWorkspace.shared.open(module.extensionRoot) }.buttonStyle(.ws) } content: {
                    if found.isEmpty { EmptyNote("No extensions", "Add a folder containing extension.json and its executable. A public marketplace is a later project.") }
                    ForEach(found) { x in
                        Row(x.manifest.name, detail: x.manifest.commands.map { "\($0.title): \($0.executable) \($0.arguments.joined(separator: " "))" }.joined(separator: "\n")) {
                            let on = module.approved[x.id] == x.digest
                            Button(on ? "Turn off" : "Approve") { module.approved[x.id] = on ? nil : x.digest; module.loadExtensions() }.buttonStyle(.ws)
                        }
                    }
                }.onAppear { found = Extensions.scan(module.extensionRoot) }
            }
        }
    }
    private func remove(_ f: @escaping () -> Void) -> some View { Button("Remove", action: f).buttonStyle(.ws) }
    private func adder(_ x: String, _ y: String, _ f: @escaping () -> Void) -> some View {
        HStack { TextField(x, text: $a).textFieldStyle(.roundedBorder).frame(maxWidth: 180); TextField(y, text: $b).textFieldStyle(.roundedBorder); Button("Add") { f(); a = ""; b = "" }.buttonStyle(.ws).disabled(a.isEmpty || b.isEmpty) }
    }
}
