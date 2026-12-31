import AppKit
import CoreServices
import Security
import UniformTypeIdentifiers
import WSCore

public struct InstalledApp: Identifiable, Hashable, Codable, Sendable {
    public var id: String { url.path }
    public let name: String, bundleID: String, url: URL, version: String?, build: String?
    public var category: String?, updateFeed: String?, isAppStore: Bool
    public var isApple: Bool { bundleID.hasPrefix("com.apple.") }
    public var isGame: Bool { category?.contains("game") == true }
}

/// The installed app list. Loads off the main thread, once, and again on request.
@MainActor @Observable
public final class AppIndex {
    public private(set) var apps: [InstalledApp] = []
    public private(set) var loadedAt: Date?
    @ObservationIgnored public let roots: [URL]
    @ObservationIgnored private var loading: Task<[InstalledApp], Never>?
    public nonisolated static let standardRoots = ["/Applications", NSHomeDirectory() + "/Applications", "/System/Applications"].map { URL(filePath: $0) }
    /// Apple's own apps only, which say nothing about the person.
    public nonisolated static let isolatedRoots = [URL(filePath: "/System/Applications")]
    public init(roots: [URL] = AppIndex.standardRoots) { self.roots = roots }

    @discardableResult
    public func load(refresh: Bool = false) async -> [InstalledApp] {
        if loadedAt != nil, !refresh { return apps }
        if let loading { return await loading.value }
        let t = Task { [roots] in await Self.scan(roots) }
        loading = t; let found = await t.value; loading = nil
        apps = found; loadedAt = .now
        return found
    }
    public func matches(_ query: String, limit: Int = 8) -> [(app: InstalledApp, score: Double)] {
        Array(apps.map { ($0, Fuzzy.score(query, $0.name)) }.filter { $0.1 > 0 }.sorted { ($1.1, $0.0.name) < ($0.1, $1.0.name) }.prefix(limit))
    }
    public nonisolated static func scan(_ roots: [URL]) async -> [InstalledApp] {
        var out: [InstalledApp] = [], seen: Set<String> = []
        func visit(_ dir: URL, _ depth: Int) {
            for u in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? [] {
                if u.pathExtension == "app" { if seen.insert(u.path).inserted, let a = read(u) { out.append(a) } }
                else if depth < 2, u.hasDirectoryPath { visit(u, depth + 1) }
            }
        }
        for r in roots { visit(r, 0) }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
    /// Reads Info.plist directly. `Bundle` caches forever, which would hide updates.
    public nonisolated static func read(_ url: URL) -> InstalledApp? {
        guard let i = plist(url), let id = i["CFBundleIdentifier"] as? String else { return nil }
        let name = FileManager.default.displayName(atPath: url.path)
        return InstalledApp(name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name, bundleID: id, url: url, version: i["CFBundleShortVersionString"] as? String, build: i["CFBundleVersion"] as? String,
                            category: i["LSApplicationCategoryType"] as? String, updateFeed: i["SUFeedURL"] as? String, isAppStore: FileManager.default.fileExists(atPath: url.path + "/Contents/_MASReceipt/receipt"))
    }
    nonisolated static func plist(_ app: URL) -> [String: Any]? {
        (try? Data(contentsOf: app.appending(path: "Contents/Info.plist"))).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
    }
}

public enum Binary {
    public enum Architecture: String, Sendable, Hashable { case arm64 = "Apple silicon", x86_64 = "Intel", i386 = "Intel 32-bit", ppc = "PowerPC", other = "Other" }
    /// Reads the Mach-O header. Empty for scripts and other files.
    public static func architectures(_ data: Data) -> Set<Architecture> {
        func u32(_ o: Int, big: Bool) -> UInt32 {
            guard o + 4 <= data.count else { return 0 }
            let b = (0..<4).map { UInt32(data[data.startIndex + o + $0]) }
            return big ? b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3] : b[3] << 24 | b[2] << 16 | b[1] << 8 | b[0]
        }
        func arch(_ c: UInt32) -> Architecture { switch c { case 0x0100000C: .arm64; case 0x01000007: .x86_64; case 7: .i386; case 18, 0x01000012: .ppc; default: .other } }
        switch u32(0, big: true) {
        case 0xCAFEBABE, 0xCAFEBABF:
            let wide = u32(0, big: true) == 0xCAFEBABF, n = Int(u32(4, big: true))
            // Java class files share this magic number, with a version where the count would be.
            guard n > 0, n < 20 else { return [] }
            return Set((0..<n).map { arch(u32(8 + $0 * (wide ? 32 : 20), big: true)) })
        case 0xCFFAEDFE, 0xCEFAEDFE: return [arch(u32(4, big: false))]
        case 0xFEEDFACE, 0xFEEDFACF: return [arch(u32(4, big: true))]
        default: return []
        }
    }
    public static func architectures(of app: URL) -> Set<Architecture> {
        guard let exe = AppIndex.plist(app)?["CFBundleExecutable"] as? String, let f = try? FileHandle(forReadingFrom: app.appending(path: "Contents/MacOS/" + exe)) else { return [] }
        defer { try? f.close() }
        return architectures((try? f.read(upToCount: 4096)) ?? Data())
    }
    public static func describe(_ a: Set<Architecture>) -> String {
        if a.contains(.arm64) { return a.contains(.x86_64) ? "Universal" : "Apple silicon" }
        if a.contains(.x86_64) { return "Intel, needs Rosetta" }
        return a.isEmpty ? "Unknown" : "Cannot run on this Mac"
    }
}

public struct Signature: Equatable, Sendable {
    public enum State: String, Sendable { case valid = "Valid signature", adHoc = "Signed without an identity", unsigned = "Not signed", broken = "Signature does not match" }
    public let state: State, team: String?, authority: String?
    public static func check(_ url: URL) async -> Signature {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return .init(state: .unsigned, team: nil, authority: nil) }
        let s = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), nil)
        if s == errSecCSUnsigned { return .init(state: .unsigned, team: nil, authority: nil) }
        var info: CFDictionary?; SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
        let d = info as? [String: Any], certs = d?[kSecCodeInfoCertificates as String] as? [SecCertificate]
        let authority = certs?.first.flatMap { SecCertificateCopySubjectSummary($0) as String? }
        return .init(state: s != errSecSuccess ? .broken : certs?.isEmpty == false ? .valid : .adHoc, team: d?[kSecCodeInfoTeamIdentifier as String] as? String, authority: authority)
    }
}

public struct BackgroundItem: Identifiable, Equatable, Sendable {
    public var id: String { file.path }
    public let label: String, file: URL, program: String?, scope: String, runsAtLogin: Bool, keepsRunning: Bool, programExists: Bool
}
public struct AppFacts: Sendable {
    public var size: Int64, parts: [(name: String, size: Int64)], architectures: Set<Binary.Architecture>, signature: Signature, lastUsed: Date?, asksFor: [String], loginHelpers: [String]
}
public struct VersionChange: Codable, Identifiable, Hashable, Sendable { public var id = UUID().uuidString; public let name: String, bundleID: String, from: String?, to: String?, date: Date }

public enum AppTools {
    static let places = ["Application Support", "Caches", "Preferences", "Logs", "Saved Application State", "HTTPStorages", "WebKit", "Cookies", "LaunchAgents", "Containers", "Group Containers", "Application Scripts"]

    public static func facts(_ app: InstalledApp) async -> AppFacts {
        let contents = app.url.appending(path: "Contents")
        let parts = ((try? FileManager.default.contentsOfDirectory(at: contents, includingPropertiesForKeys: nil)) ?? []).map { ($0.lastPathComponent, Files.size(of: $0)) }.sorted { $0.1 > $1.1 }
        let helpers = ((try? FileManager.default.contentsOfDirectory(atPath: contents.path + "/Library/LoginItems")) ?? []) + ((try? FileManager.default.contentsOfDirectory(atPath: contents.path + "/Library/LaunchAgents")) ?? [])
        return AppFacts(size: parts.reduce(0) { $0 + $1.1 }, parts: parts, architectures: Binary.architectures(of: app.url), signature: await Signature.check(app.url), lastUsed: lastUsed(app.url),
                        asksFor: declaredAccess(AppIndex.plist(app.url) ?? [:]), loginHelpers: helpers)
    }
    /// Spotlight’s record. Nil when the Mac has none, which is not the same as never.
    public static func lastUsed(_ url: URL) -> Date? {
        MDItemCreateWithURL(nil, url as CFURL).flatMap { MDItemCopyAttribute($0, kMDItemLastUsedDate) as? Date }
    }
    public static func unused(_ apps: [InstalledApp], days: Int, now: Date = .now, lastUsed: (URL) -> Date? = AppTools.lastUsed) -> [(app: InstalledApp, last: Date)] {
        apps.filter { !$0.isApple }.compactMap { a in
            guard let d = lastUsed(a.url), now.timeIntervalSince(d) > Double(days) * 86400 else { return nil }; return (a, d)
        }.sorted { $0.last < $1.last }
    }
    /// What an app says it may ask for. macOS does not let other apps read what was granted.
    public static func declaredAccess(_ info: [String: Any]) -> [String] {
        let names = ["NSCameraUsageDescription": "Camera", "NSMicrophoneUsageDescription": "Microphone", "NSCalendarsUsageDescription": "Calendar", "NSCalendarsFullAccessUsageDescription": "Calendar", "NSRemindersUsageDescription": "Reminders", "NSRemindersFullAccessUsageDescription": "Reminders",
                     "NSContactsUsageDescription": "Contacts", "NSPhotoLibraryUsageDescription": "Photos", "NSLocationUsageDescription": "Location", "NSLocationWhenInUseUsageDescription": "Location", "NSAppleEventsUsageDescription": "Control of other apps", "NSBluetoothAlwaysUsageDescription": "Bluetooth",
                     "NSLocalNetworkUsageDescription": "Local network", "NSDesktopFolderUsageDescription": "Desktop folder", "NSDocumentsFolderUsageDescription": "Documents folder", "NSDownloadsFolderUsageDescription": "Downloads folder", "NSRemovableVolumesUsageDescription": "Removable drives", "NSSpeechRecognitionUsageDescription": "Speech recognition", "NSAudioCaptureUsageDescription": "System audio"]
        return Set(info.keys.compactMap { names[$0] }).sorted()
    }

    /// Files named after the app's bundle ID, or a support folder with exactly its name.
    /// Leaves out anything another installed app may own. With a second copy of the same app, nothing is a leftover.
    public static func leftovers(_ app: InstalledApp, library: URL, installed: [InstalledApp] = []) -> [URL] {
        let id = app.bundleID.lowercased(), name = app.name.lowercased(), others = installed.filter { $0.url != app.url }
        guard !others.contains(where: { $0.bundleID.lowercased() == id }) else { return [] }
        let longer = others.map { $0.bundleID.lowercased() }.filter { $0.hasPrefix(id + ".") }, sameName = others.contains { $0.name.lowercased() == name }
        return places.flatMap { place -> [URL] in
            let dir = library.appending(path: place)
            return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { f in
                let n = f.lowercased()
                if longer.contains(where: { n == $0 || n.hasPrefix($0 + ".") }) { return false }
                return n == id || n.hasPrefix(id + ".") || (place == "Group Containers" && n.hasSuffix("." + id)) || (["Application Support", "Caches", "Logs"].contains(place) && n == name && !sameName)
            }.sorted().map { dir.appending(path: $0) }
        }
    }
    /// Reverse-domain names that match no installed app. A hint, not a verdict: helpers and command line tools look the same.
    public static func orphans(library: URL, installed: [InstalledApp]) -> [URL] {
        let ids = Set(installed.map { $0.bundleID.lowercased() }), vendors = Set(ids.map { $0.split(separator: ".").prefix(2).joined(separator: ".") })
        return places.filter { $0 != "Group Containers" && $0 != "LaunchAgents" }.flatMap { place -> [URL] in
            let dir = library.appending(path: place)
            return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { f in
                var n = f.lowercased(); for s in [".plist", ".savedstate", ".binarycookies"] where n.hasSuffix(s) { n = String(n.dropLast(s.count)) }
                let parts = n.split(separator: ".")
                guard parts.count >= 3, ["com", "org", "net", "io", "app", "dev", "de", "co", "me", "ai", "us", "uk", "fr", "tv"].contains(parts[0]), !n.hasPrefix("com.apple.") else { return false }
                return !vendors.contains(parts.prefix(2).joined(separator: "."))
            }.sorted().map { dir.appending(path: $0) }
        }
    }
    public static func backgroundItems(_ folders: [(URL, String)]) -> [BackgroundItem] {
        folders.flatMap { dir, scope in
            ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "plist" }.compactMap { u in
                guard let d = (try? Data(contentsOf: u)).flatMap({ try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }), let label = d["Label"] as? String else { return nil }
                let program = d["Program"] as? String ?? (d["ProgramArguments"] as? [String])?.first
                return BackgroundItem(label: label, file: u, program: program, scope: scope, runsAtLogin: d["RunAtLoad"] as? Bool == true, keepsRunning: d["KeepAlive"] as? Bool == true || d["KeepAlive"] is [String: Any],
                                      programExists: program.map { !$0.hasPrefix("/") || FileManager.default.fileExists(atPath: $0) } ?? true)
            }
        }.sorted { $0.label < $1.label }
    }
    public static let backgroundFolders = [(URL(filePath: NSHomeDirectory() + "/Library/LaunchAgents"), "You"), (URL(filePath: "/Library/LaunchAgents"), "All users"), (URL(filePath: "/Library/LaunchDaemons"), "System")]

    public struct Install: Identifiable, Equatable, Sendable { public var id: String { "\(name)\(date.timeIntervalSince1970)" }; public let name: String, version: String, date: Date, source: String }
    public static func parseInstallHistory(_ data: Data) throws -> [Install] {
        guard let l = try PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]] else { throw Problem("The install history cannot be read") }
        return l.compactMap { d in
            guard let n = d["displayName"] as? String, let t = d["date"] as? Date else { return nil }
            return Install(name: n, version: d["displayVersion"] as? String ?? "", date: t, source: d["processName"] as? String ?? "")
        }.sorted { $0.date > $1.date }
    }
    /// Differences since the last scan. The first scan is a baseline and reports nothing.
    public static func changes(old: [String: String], new: [InstalledApp], names: [String: String] = [:], now: Date = .now) -> [VersionChange] {
        guard !old.isEmpty else { return [] }
        let cur = Dictionary(new.map { ($0.bundleID, $0) }) { a, _ in a }
        return cur.values.compactMap { a in old[a.bundleID] == (a.version ?? "") ? nil : VersionChange(name: a.name, bundleID: a.bundleID, from: old[a.bundleID], to: a.version, date: now) }.sorted { $0.name < $1.name }
            + old.filter { cur[$0.key] == nil }.map { VersionChange(name: names[$0.key] ?? $0.key, bundleID: $0.key, from: $0.value, to: nil, date: now) }.sorted { $0.name < $1.name }
    }

    /// Newest version in a Sparkle appcast.
    public static func newestVersion(appcast: Data) -> String? {
        final class P: NSObject, XMLParserDelegate {
            var found: [String] = [], text = "", inShort = false
            func parser(_ p: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
                text = ""; if e == "enclosure", let v = a["sparkle:shortVersionString"] { found.append(v) }
            }
            func parser(_ p: XMLParser, foundCharacters s: String) { text += s }
            func parser(_ p: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) { if e == "sparkle:shortVersionString" { found.append(text.trimmingCharacters(in: .whitespacesAndNewlines)) } }
        }
        let p = P(), x = XMLParser(data: appcast); x.delegate = p; x.shouldResolveExternalEntities = false; x.parse()
        return p.found.max { $0.compare($1, options: .numeric) == .orderedAscending }
    }
    public static func isNewer(_ a: String, than b: String) -> Bool { a.compare(b, options: .numeric) == .orderedDescending }
}

/// Homebrew adapter. Reports its absence plainly. Never installs Homebrew.
public struct Homebrew: Sendable {
    public let path: String?
    public init(candidates: [String] = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]) { path = candidates.first(where: FileManager.default.isExecutableFile) }
    public var availability: Availability { path == nil ? .unavailable("Homebrew is not installed. Workstation uses it to install and update packages.") : .available }
    static func safeName(_ s: String) -> Bool { s.wholeMatch(of: #/[a-z0-9][a-z0-9@+._\/-]*/#) != nil }
    public struct Outdated: Equatable, Sendable, Identifiable { public var id: String { name }; public let name: String, installed: String, current: String }
    public static func parseOutdated(_ json: Data) throws -> [Outdated] {
        struct R: Decodable { struct P: Decodable { let name: String, installed_versions: [String], current_version: String }; let formulae: [P], casks: [P] }
        let r = try JSONDecoder().decode(R.self, from: json)
        return (r.formulae + r.casks).map { Outdated(name: $0.name, installed: $0.installed_versions.joined(separator: ", "), current: $0.current_version) }
    }
    func run(_ args: [String]) async throws -> Tool.Output {
        guard let path else { throw Problem(availability.reason ?? "") }
        return try await Tool.run(path, args, environment: ["HOMEBREW_NO_ANALYTICS": "1", "HOMEBREW_NO_AUTO_UPDATE": "1"], timeout: 1800)
    }
    public func outdated() async throws -> [Outdated] { let r = try await run(["outdated", "--json=v2"]); return try Self.parseOutdated(Data(r.out.utf8)) }
    public func install(_ name: String) async throws { guard Self.safeName(name) else { throw Problem("That is not a package name") }
        let r = try await run(["install", name]); guard r.ok else { throw Problem("Homebrew could not install \(name)") } }
    public func upgrade(_ names: [String]) async throws { guard names.allSatisfy(Self.safeName) else { throw Problem("That is not a package name") }
        let r = try await run(["upgrade"] + names); guard r.ok else { throw Problem("Homebrew could not finish the updates") } }
}
