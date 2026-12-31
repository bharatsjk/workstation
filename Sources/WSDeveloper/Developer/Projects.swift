import Darwin
import Foundation
import WSCore

struct Project: Codable, Identifiable, Hashable, Sendable {
    var id = UUID().uuidString
    var name: String
    var path: String
    var build = ""
    var test = ""
    var serve = ""
    var environment = ""
    var url: URL { URL(filePath: path) }
    var isAvailable: Bool { FileManager.default.fileExists(atPath: path) }
    /// Reads marker files only.
    static func detect(_ url: URL) -> Project {
        var p = Project(name: url.lastPathComponent, path: url.path)
        let kinds = DependencyManager.detect(url)
        if let k = kinds.first { p.build = k.build; p.test = k.test; p.serve = k.serve }
        return p
    }
}

/// Package tools a project uses, recognised by their files.
struct DependencyManager: Identifiable, Hashable, Sendable {
    let id: String, name: String, marker: String, lock: String, tool: String, install: [String], build: String, test: String, serve: String
    static let all: [DependencyManager] = [
        .init(id: "swift", name: "Swift packages", marker: "Package.swift", lock: "Package.resolved", tool: "swift", install: ["package", "resolve"], build: "swift build", test: "swift test", serve: ""),
        .init(id: "pnpm", name: "pnpm", marker: "pnpm-lock.yaml", lock: "pnpm-lock.yaml", tool: "pnpm", install: ["install"], build: "pnpm run build", test: "pnpm test", serve: "pnpm run dev"),
        .init(id: "yarn", name: "Yarn", marker: "yarn.lock", lock: "yarn.lock", tool: "yarn", install: ["install"], build: "yarn build", test: "yarn test", serve: "yarn dev"),
        .init(id: "npm", name: "npm", marker: "package.json", lock: "package-lock.json", tool: "npm", install: ["install"], build: "npm run build", test: "npm test", serve: "npm run dev"),
        .init(id: "cargo", name: "Cargo", marker: "Cargo.toml", lock: "Cargo.lock", tool: "cargo", install: ["fetch"], build: "cargo build", test: "cargo test", serve: "cargo run"),
        .init(id: "uv", name: "uv", marker: "uv.lock", lock: "uv.lock", tool: "uv", install: ["sync"], build: "", test: "uv run pytest", serve: ""),
        .init(id: "pip", name: "pip", marker: "requirements.txt", lock: "", tool: "python3", install: ["-m", "pip", "install", "-r", "requirements.txt"], build: "", test: "python3 -m pytest", serve: ""),
        .init(id: "go", name: "Go modules", marker: "go.mod", lock: "go.sum", tool: "go", install: ["mod", "download"], build: "go build ./...", test: "go test ./...", serve: "go run ."),
        .init(id: "bundler", name: "Bundler", marker: "Gemfile", lock: "Gemfile.lock", tool: "bundle", install: ["install"], build: "", test: "bundle exec rake test", serve: ""),
        .init(id: "make", name: "Make", marker: "Makefile", lock: "", tool: "make", install: [], build: "make", test: "make test", serve: ""),
    ]
    static func detect(_ url: URL) -> [DependencyManager] {
        func has(_ f: String) -> Bool { !f.isEmpty && FileManager.default.fileExists(atPath: url.appending(path: f).path) }
        let found = all.filter { has($0.marker) }
        // package.json belongs to whichever tool wrote the lock file.
        return found.contains { ["pnpm", "yarn"].contains($0.id) } ? found.filter { $0.id != "npm" } : found
    }
    func hasLock(_ url: URL) -> Bool? { lock.isEmpty ? nil : FileManager.default.fileExists(atPath: url.appending(path: lock).path) }
    /// Direct dependencies named in the manifest, read without running the tool.
    func direct(_ url: URL) -> [String] {
        guard let s = try? String(contentsOf: url.appending(path: id == "swift" ? "Package.swift" : ["pnpm", "yarn"].contains(id) ? "package.json" : marker), encoding: .utf8) else { return [] }
        switch id {
        case "npm", "pnpm", "yarn":
            guard let o = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] else { return [] }
            return ["dependencies", "devDependencies"].flatMap { (o[$0] as? [String: String] ?? [:]).map { "\($0.key) \($0.value)" } }.sorted()
        case "swift": return s.matches(of: #/\.package\([^)]*url:\s*"([^"]+)"/#).map { String($0.1) }
        case "pip": return s.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix("-") }
        case "cargo":
            var on = false, out: [String] = []
            for l in s.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) { if l.hasPrefix("[") { on = l.hasSuffix("dependencies]") } else if on, let e = l.firstIndex(of: "=") { out.append(l[..<e].trimmingCharacters(in: .whitespaces)) } }
            return out
        case "go": return s.matches(of: #/(?m)^\s*(?:require\s+)?([a-z0-9.-]+\.[a-z]+\/\S+)\s+v\S+/#).map { String($0.1) }
        default: return []
        }
    }
}

enum ToolPath {
    static let folders = ["/usr/bin", "/bin", "/usr/sbin", "/sbin", "/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin", NSHomeDirectory() + "/.cargo/bin", NSHomeDirectory() + "/.bun/bin"]
    static func find(_ name: String, in extra: [String] = []) -> String? {
        if name.contains("/") { let p = (name as NSString).expandingTildeInPath; return FileManager.default.isExecutableFile(atPath: p) ? p : nil }
        return (extra + folders).map { $0 + "/" + name }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

// MARK: Environment profiles

struct EnvironmentProfile: Codable, Identifiable, Hashable, Sendable {
    struct Entry: Codable, Identifiable, Hashable, Sendable { var id = UUID().uuidString; var name: String, value: String, isSecret: Bool }
    var id = UUID().uuidString
    var name: String
    var entries: [Entry] = []
}
/// Names and plain values live in settings, secret values only in the Keychain.
@MainActor
struct EnvironmentProfiles {
    let suite: Suite
    var all: [EnvironmentProfile] { suite.settings.get("developer.environments", []) }
    private func key(_ p: String, _ e: String) -> String { "environment.\(p).\(e)" }
    nonisolated static func looksSecret(_ name: String) -> Bool { name.uppercased().contains(#/(KEY|TOKEN|SECRET|PASSWORD|PASSWD|CREDENTIAL|PRIVATE|DSN)/#) }

    /// Entries carry their values in. Secrets are moved out before anything is written.
    func save(_ p: EnvironmentProfile) throws {
        for e in p.entries where e.name.wholeMatch(of: #/[A-Za-z_][A-Za-z0-9_]*/#) == nil { throw Problem("“\(e.name)” is not a valid variable name") }
        let kept = Set(p.entries.filter(\.isSecret).map(\.id))
        for old in all.first(where: { $0.id == p.id })?.entries ?? [] where old.isSecret && !kept.contains(old.id) { try suite.secrets.remove(key(p.id, old.id)) }
        var p = p
        for i in p.entries.indices where p.entries[i].isSecret { if !p.entries[i].value.isEmpty { try suite.secrets.write(key(p.id, p.entries[i].id), Data(p.entries[i].value.utf8)) }; p.entries[i].value = "" }
        var l = all; if let i = l.firstIndex(where: { $0.id == p.id }) { l[i] = p } else { l.append(p) }
        suite.settings.set("developer.environments", l)
    }
    func delete(_ id: String) throws {
        for e in all.first(where: { $0.id == id })?.entries ?? [] where e.isSecret { try suite.secrets.remove(key(id, e.id)) }
        suite.settings.set("developer.environments", all.filter { $0.id != id })
    }
    func resolve(_ idOrName: String) throws -> [String: String] {
        guard let p = all.first(where: { $0.id == idOrName || $0.name == idOrName }) else { throw Problem("That environment profile does not exist") }
        return try p.entries.reduce(into: [:]) { out, e in
            if !e.isSecret { out[e.name] = e.value; return }
            guard let d = try suite.secrets.read(key(p.id, e.id)) else { throw Problem("The secret \(e.name) is missing from the Keychain") }
            out[e.name] = String(decoding: d, as: UTF8.self)
        }
    }
    func secrets(_ id: String) -> [String] { (all.first { $0.id == id }?.entries ?? []).filter(\.isSecret).compactMap { (try? suite.secrets.read(key(id, $0.id))).map { String(decoding: $0, as: UTF8.self) } } }
    /// Reads .env text. Never expands or runs anything.
    nonisolated static func parse(_ text: String) -> [EnvironmentProfile.Entry] {
        text.split(separator: "\n").compactMap { raw in
            var l = raw.trimmingCharacters(in: .whitespaces); if l.hasPrefix("export ") { l = String(l.dropFirst(7)) }
            guard !l.hasPrefix("#"), let e = l.firstIndex(of: "=") else { return nil }
            let name = l[..<e].trimmingCharacters(in: .whitespaces); var v = l[l.index(after: e)...].trimmingCharacters(in: .whitespaces)
            if v.count >= 2, let q = v.first, q == "\"" || q == "'", v.last == q { v = String(v.dropFirst().dropLast()) } else if let c = v.range(of: " #") { v = v[..<c.lowerBound].trimmingCharacters(in: .whitespaces) }
            guard name.wholeMatch(of: #/[A-Za-z_][A-Za-z0-9_]*/#) != nil else { return nil }
            return .init(name: name, value: v, isSecret: looksSecret(name))
        }
    }
}

// MARK: Builds, tests and servers

struct JobRecord: Codable, Identifiable, Sendable, Hashable {
    enum Kind: String, Codable, Sendable { case build = "Build", test = "Test", server = "Server", install = "Install" }
    enum State: String, Codable, Sendable { case running = "Running", passed = "Passed", failed = "Failed", stopped = "Stopped" }
    var id = UUID().uuidString
    var project: String
    var projectName: String
    var kind: Kind
    var command: String
    var started: Date
    var ended: Date? = nil
    var state = State.running
    var status: Int32? = nil
    var errors = 0
    var warnings = 0
}

/// Runs project commands without a shell and keeps their logs.
@MainActor @Observable
final class JobRunner {
    static let kept = 40, lineLimit = 4000
    @ObservationIgnored private let suite: Suite
    @ObservationIgnored private let folder: URL
    private(set) var logs: [String: [String]] = [:]
    @ObservationIgnored private var tasks: [String: Task<JobRecord, Error>] = [:]
    var records: [JobRecord] { suite.settings.get("private.developer.jobs", []) }
    init(suite: Suite) {
        self.suite = suite; folder = suite.dataDirectory.appending(path: "BuildLogs")
        // A job cannot outlive the app, so anything still marked running was interrupted.
        if records.contains(where: { $0.state == .running }) { update { l in for i in l.indices where l[i].state == .running { l[i].state = .stopped } } }
    }
    private func update(_ f: (inout [JobRecord]) -> Void) {
        var l = records; f(&l)
        for old in l.dropFirst(Self.kept) { try? FileManager.default.removeItem(at: file(old.id)) }
        suite.settings.set("private.developer.jobs", Array(l.prefix(Self.kept)))
    }
    private func file(_ id: String) -> URL { folder.appending(path: id + ".log") }
    var running: [JobRecord] { records.filter { $0.state == .running } }
    func log(_ id: String) -> String { logs[id]?.joined(separator: "\n") ?? (try? String(contentsOf: file(id), encoding: .utf8)) ?? "" }

    nonisolated static func count(_ line: String) -> (error: Bool, warning: Bool) {
        let l = line.lowercased(); return (l.contains(#/(^|[\s:\[])(error|fatal error)(\[\w+\])?:/#) || l.hasPrefix("error "), l.contains(#/(^|[\s:\[])warning(\[\w+\])?:/#))
    }
    /// Starts the command. `finish` waits for it.
    func start(_ p: Project, _ kind: JobRecord.Kind, command: String, arguments: [String]? = nil) throws -> JobRecord {
        guard p.isAvailable else { throw Problem("\(p.name) is not available. Is its drive connected?") }
        let argv = try arguments ?? ShellText.words(command)
        guard let name = argv.first else { throw Problem("No \(kind.rawValue.lowercased()) command is set for \(p.name)") }
        guard let tool = name.hasPrefix("./") ? p.url.appending(path: name).path : ToolPath.find(name) else { throw Problem("\(name) is not installed") }
        guard !running.contains(where: { $0.project == p.id && $0.kind == kind }) else { throw Problem("\(p.name) already has a \(kind.rawValue.lowercased()) running") }
        let profiles = EnvironmentProfiles(suite: suite), extra = p.environment.isEmpty ? [:] : try profiles.resolve(p.environment)
        var env = extra; env["PATH"] = ToolPath.folders.joined(separator: ":"); env["NO_COLOR"] = "1"
        let hide = profiles.all.first { $0.id == p.environment || $0.name == p.environment }.map { profiles.secrets($0.id) }?.filter { $0.count >= 4 } ?? []
        let r = JobRecord(project: p.id, projectName: p.name, kind: kind, command: command, started: .now)
        logs[r.id] = []; update { $0.insert(r, at: 0) }
        // Output is batched so a chatty build does not redraw per line.
        let box = LineBox()
        let pump = Task { [weak self] in while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(150)); self?.absorb(r.id, box.take()) } }
        tasks[r.id] = Task { [weak self, env] in
            var state = JobRecord.State.failed, status: Int32?, failure: Error?
            do {
                let code = try await ProjectProcess.run(tool, Array(argv.dropFirst()), in: p.url, environment: env) { l in box.add(hide.reduce(l) { $0.replacing($1, with: "•••") }) }
                status = code; state = code == 0 ? .passed : .failed
            } catch is CancellationError { state = .stopped } catch { failure = error; box.add(error.localizedDescription) }
            pump.cancel()
            guard let self else { throw CancellationError() }
            self.absorb(r.id, box.take())
            return try self.end(r.id, state, status, failure)
        }
        return r
    }
    func finish(_ id: String) async throws -> JobRecord {
        guard let t = tasks[id] else { throw Problem("That job is no longer running") }
        return try await withTaskCancellationHandler { try await t.value } onCancel: { t.cancel() }
    }
    func stop(_ id: String) { tasks[id]?.cancel() }
    func stopAll() { tasks.values.forEach { $0.cancel() } }
    private func absorb(_ id: String, _ new: [String]) { guard !new.isEmpty else { return }; logs[id] = Array(((logs[id] ?? []) + new).suffix(Self.lineLimit)) }
    private func end(_ id: String, _ state: JobRecord.State, _ status: Int32?, _ failure: Error?) throws -> JobRecord {
        let lines = logs[id] ?? [], counts = lines.map(Self.count)
        update { l in guard let i = l.firstIndex(where: { $0.id == id }) else { return }; l[i].state = state; l[i].ended = .now; l[i].status = status; l[i].errors = counts.filter(\.error).count; l[i].warnings = counts.filter(\.warning).count }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); try? lines.joined(separator: "\n").write(to: file(id), atomically: true, encoding: .utf8)
        logs[id] = nil; tasks[id] = nil
        if let failure { throw failure }
        guard let r = records.first(where: { $0.id == id }) else { throw CancellationError() }
        return r
    }
}
/// Runs a build or server in its own process group, so stopping it also ends the tools it started.
final class ProjectProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t = 0, cancelled = false
    static func run(_ path: String, _ args: [String], in folder: URL, environment: [String: String], onLine: @escaping @Sendable (String) -> Void) async throws -> Int32 {
        let p = ProjectProcess()
        return try await withTaskCancellationHandler {
            let out = try p.spawn(path, args, folder, ProcessInfo.processInfo.environment.merging(environment) { $1 })
            let code: Int32 = await withCheckedContinuation { c in DispatchQueue.global().async {
                let read = DispatchSemaphore(value: 0)
                DispatchQueue.global().async { Self.lines(out, onLine); read.signal() }
                var s: Int32 = 0; while waitpid(p.pid, &s, 0) < 0, errno == EINTR {}
                // Something left running in the background can hold the pipe open. Do not wait for it.
                _ = read.wait(timeout: .now() + 1); c.resume(returning: s & 0x7F == 0 ? s >> 8 & 0xFF : 128 + s & 0x7F)
            } }
            try Task.checkCancellation(); return code
        } onCancel: { p.stop() }
    }
    /// Spawning and stopping share a lock, so a stop that arrives first prevents the start.
    private func spawn(_ path: String, _ args: [String], _ folder: URL, _ env: [String: String]) throws -> Int32 {
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            var fd: [Int32] = [0, 0]; guard pipe(&fd) == 0 else { throw Problem("macOS could not start \(path)") }; defer { close(fd[1]) }
            var a: posix_spawn_file_actions_t?, t: posix_spawnattr_t?; posix_spawn_file_actions_init(&a); posix_spawnattr_init(&t); defer { posix_spawn_file_actions_destroy(&a); posix_spawnattr_destroy(&t) }
            posix_spawn_file_actions_addopen(&a, 0, "/dev/null", O_RDONLY, 0); posix_spawn_file_actions_adddup2(&a, fd[1], 1); posix_spawn_file_actions_adddup2(&a, fd[1], 2); posix_spawn_file_actions_addchdir(&a, folder.path)
            var none = sigset_t(), all = sigset_t(); sigemptyset(&none); sigfillset(&all); posix_spawnattr_setsigmask(&t, &none); posix_spawnattr_setsigdefault(&t, &all)
            posix_spawnattr_setpgroup(&t, 0); posix_spawnattr_setflags(&t, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
            var argv = ([path] + args).map { strdup($0) } + [nil], envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]; defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
            let e = posix_spawn(&pid, path, &a, &t, &argv, &envp); guard e == 0 else { close(fd[0]); throw Problem("\((path as NSString).lastPathComponent) could not start: \(String(cString: strerror(e)))") }
            return fd[0]
        }
    }
    private func stop() {
        let p = lock.withLock { cancelled = true; return pid }; guard p > 1 else { return }
        kill(-p, SIGTERM); DispatchQueue.global().asyncAfter(deadline: .now() + 3) { kill(-p, SIGKILL) }
    }
    private static func lines(_ fd: Int32, _ f: (String) -> Void) {
        var rest = Data(), b = [UInt8](repeating: 0, count: 32_768); defer { close(fd) }
        while true {
            let n = read(fd, &b, b.count); if n < 0, errno == EINTR { continue }; if n <= 0 { break }
            rest.append(contentsOf: b[..<n])
            while let i = rest.firstIndex(where: { $0 == 10 || $0 == 13 }) { if i > rest.startIndex { f(String(decoding: rest[rest.startIndex..<i], as: UTF8.self)) }; rest = Data(rest[(i + 1)...]) }
            if rest.count > 65_536 { f(String(decoding: rest, as: UTF8.self)); rest = Data() }
        }
        if !rest.isEmpty { f(String(decoding: rest, as: UTF8.self)) }
    }
}
private final class LineBox: @unchecked Sendable { private let l = NSLock(); private var a: [String] = []
    func add(_ s: String) { l.withLock { if a.count < 20_000 { a.append(String(s.prefix(2000))) } } }
    func take() -> [String] { l.withLock { let x = a; a = []; return x } }
}

// MARK: Ports

struct Port: Identifiable, Hashable, Sendable {
    var id: String { "\(pid)-\(address)-\(port)" }; let pid: Int32, process: String, user: String, address: String, port: Int
    var isLocalOnly: Bool { ["127.0.0.1", "[::1]", "localhost"].contains(address) }
    /// Reads `lsof -F pcLn`.
    static func parse(_ out: String) -> [Port] {
        var pid: Int32 = 0, name = "", user = "", found = Set<Port>()
        for l in out.split(separator: "\n") {
            let v = String(l.dropFirst())
            switch l.first {
            case "p": pid = Int32(v) ?? 0; name = ""; user = ""
            case "c": name = v.replacing("\\x20", with: " ")
            case "L": user = v
            case "n": if let c = v.lastIndex(of: ":"), let p = Int(v[v.index(after: c)...]) { found.insert(Port(pid: pid, process: name, user: user, address: String(v[..<c]), port: p)) }
            default: break
            }
        }
        return found.sorted { ($0.port, $0.pid) < ($1.port, $1.pid) }
    }
    static func listening() async throws -> [Port] {
        // lsof exits with 1 when nothing matches.
        parse(try await Tool.run("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pcLn"], timeout: 15).out)
    }
}

// MARK: Xcode

enum XcodeStorage {
    struct Item: Identifiable, Sendable { var id: String { name }; let name: String, url: URL, bytes: Int64?, note: String }
    static func scan(library: URL) async -> [Item] {
        await Task.detached(priority: .utility) {
            [("Build products", "Developer/Xcode/DerivedData", "Rebuilt when needed"), ("Archives", "Developer/Xcode/Archives", "Needed to symbolicate old releases"), ("Device support", "Developer/Xcode/iOS DeviceSupport", "Fetched again from a connected device"),
             ("Simulators", "Developer/CoreSimulator/Devices", "Contains simulator apps and data"), ("Xcode caches", "Caches/com.apple.dt.Xcode", "Rebuilt when needed")].map { name, path, note in
                let u = library.appending(path: path); return Item(name: name, url: u, bytes: size(u), note: note)
            }
        }.value
    }
    static func size(_ u: URL) -> Int64? {
        guard FileManager.default.fileExists(atPath: u.path) else { return nil }
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isRegularFileKey]; var n: Int64 = 0
        for case let f as URL in FileManager.default.enumerator(at: u, includingPropertiesForKeys: Array(keys)) ?? .init() {
            if Task.isCancelled { return nil }
            if let v = try? f.resourceValues(forKeys: keys), v.isRegularFile == true { n += Int64(v.totalFileAllocatedSize ?? 0) }
        }
        return n
    }
}
struct Simulator: Identifiable, Hashable, Sendable { let id: String, name: String, runtime: String, state: String
    static func parse(_ data: Data) throws -> [Simulator] {
        struct Device: Decodable { let udid: String, name: String, state: String, isAvailable: Bool? }; struct List: Decodable { let devices: [String: [Device]] }
        return try JSONDecoder().decode(List.self, from: data).devices.flatMap { r, d in d.filter { $0.isAvailable != false }.map { Simulator(id: $0.udid, name: $0.name, runtime: r.components(separatedBy: "SimRuntime.").last!.replacing("-", with: "."), state: $0.state) } }.sorted { ($0.runtime, $0.name) < ($1.runtime, $1.name) }
    }
    static func list() async throws -> [Simulator] {
        guard let o = try? await Tool.run("/usr/bin/xcrun", ["simctl", "list", "devices", "--json"], timeout: 20), o.ok else { throw Problem("Simulators come with Xcode, which is not installed on this Mac.") }
        return try parse(Data(o.out.utf8))
    }
}
