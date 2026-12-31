import Darwin
import Foundation
import WSCore

/// Local JSON interface for a local agent. Off by default. One JSON object per line over a private Unix socket.
///
///     {"id":1,"method":"list"}
///     {"id":2,"method":"run","command":"ai.status","inputs":{}}
///     {"id":3,"method":"status","request":"<request id>"}
@MainActor @Observable
final class AgentLink {
    static let agent = "local"
    struct Pending: Identifiable { let id: String, command: String, title: String, inputs: Inputs, preview: CommandPreview, date: Date }
    private(set) var pending: [Pending] = []
    private(set) var isListening = false
    @ObservationIgnored private var answers: [String: [String: Any]] = [:]
    @ObservationIgnored private unowned let suite: Suite
    @ObservationIgnored private var server: SocketServer?
    init(suite: Suite) { self.suite = suite }

    /// Commands that would hand over the whole Mac, or let an agent approve itself, cannot be granted.
    static func canExpose(_ c: Command) -> Bool {
        !["terminal.", "ai.agent", "automation.run", "automation.import", "automation.shortcuts", "transfer."].contains { c.id.hasPrefix($0) } && c.permissions.isEmpty
    }
    var granted: Set<String> { suite.commands.grants(for: "agent." + Self.agent) }
    func setGranted(_ id: String, _ on: Bool) {
        guard let c = suite.commands.commands[id], Self.canExpose(c) || !on else { return }
        var g = granted; if on { g.insert(id) } else { g.remove(id) }; suite.commands.setGrants(g, for: "agent." + Self.agent)
    }

    func start(at path: String) throws {
        guard server == nil else { return }
        server = try SocketServer(path: path) { [weak self] line in await self?.reply(line) ?? Data() }; isListening = true
    }
    func stop() { server?.stop(); server = nil; isListening = false; pending = []; answers = [:] }

    nonisolated func reply(_ line: Data) async -> Data {
        let o = await handle(line); return ((try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)) + Data([10])
    }
    func handle(_ line: Data) async -> [String: Any] {
        guard let r = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return ["error": "Send one JSON object per line"] }
        var out: [String: Any] = [:]; if let id = r["id"], id is NSNumber || id is String { out["id"] = id }
        switch r["method"] as? String {
        case "list":
            out["commands"] = granted.sorted().compactMap { suite.commands.commands[$0] }.filter(Self.canExpose).map { c in
                ["id": c.id, "title": c.title, "effect": c.effect.rawValue, "asksFirst": c.preview != nil, "available": c.availability().isAvailable, "inputs": c.inputs.map { ["id": $0.id, "label": $0.label, "optional": $0.optional] as [String: Any] }] as [String: Any]
            }
        case "run":
            guard let id = r["command"] as? String, let c = suite.commands.commands[id], granted.contains(id), Self.canExpose(c) else { out["error"] = "That command has not been approved for this agent"; suite.log.write(.security, "Refused a command for agent.local"); return out }
            let inputs = (r["inputs"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String ?? ($0 as? NSNumber)?.stringValue }
            let result = await suite.commands.run(id, inputs: inputs, caller: .agent(Self.agent))
            if case .needsConfirmation(let p) = result {
                guard pending.count < 20 else { out["error"] = "Too many requests are waiting for approval"; return out }
                let q = Pending(id: UUID().uuidString, command: id, title: c.title, inputs: inputs, preview: p, date: .now); pending.append(q)
                suite.notices.post(.warning, "A local agent asks to run \(c.title)", detail: "Review it in Local AI.", command: "ai.agent.show", alert: true)
                out["state"] = "waiting"; out["request"] = q.id
            } else { out.merge(Self.describe(result)) { $1 } }
        case "status":
            guard let q = r["request"] as? String else { out["error"] = "Name a request"; return out }
            if pending.contains(where: { $0.id == q }) { out["state"] = "waiting" } else if let a = answers[q] { out.merge(a) { $1 } } else { out["error"] = "That request is not known" }
        default: out["error"] = "Use list, run or status"
        }
        return out
    }
    private static func describe(_ o: CommandOutcome) -> [String: Any] {
        switch o {
        case .success(let r): ["state": "done", "message": r.message].merging(r.detail.map { ["detail": $0] } ?? [:]) { $1 }.merging(r.copyable.map { ["value": $0] } ?? [:]) { $1 }
        case .needsInput(let i): ["state": "failed", "error": o.message, "missing": i.map(\.id)]
        default: ["state": "failed", "error": o.message]
        }
    }
    /// Only the person can answer.
    func answer(_ id: String, allow: Bool) async {
        guard let i = pending.firstIndex(where: { $0.id == id }) else { return }; let q = pending.remove(at: i)
        answers[id] = ["state": "running"]
        answers[id] = allow ? Self.describe(await suite.commands.run(q.command, inputs: q.inputs, confirmed: true, caller: .agent(Self.agent))) : ["state": "declined"]
        if answers.count > 100 { answers = answers.filter { $0.key == id } }
    }
}

/// Unix socket server that accepts only this user.
final class SocketServer: @unchecked Sendable {
    private let fd: Int32, path: String, queue = DispatchQueue(label: "agent.socket"), source: DispatchSourceRead
    private var clients: [Int32: DispatchSourceRead] = [:]
    private var buffers: [Int32: Data] = [:]
    init(path: String, handle: @escaping @Sendable (Data) async -> Data) throws {
        var a = sockaddr_un(); a.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: a.sun_path) else { throw Problem("The data folder's path is too long for a local socket") }
        withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: path.utf8) }
        var st = stat()
        if lstat(path, &st) == 0 { guard st.st_mode & S_IFMT == S_IFSOCK else { throw Problem("A file is in the way of the agent socket") }; unlink(path) }
        let s = socket(AF_UNIX, SOCK_STREAM, 0); guard s >= 0 else { throw Problem("macOS refused a local socket") }
        // Restrictive before it exists, so there is no window with wider access.
        let mask = umask(0o177); let bound = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }; umask(mask)
        guard bound == 0, chmod(path, 0o600) == 0, listen(s, 4) == 0 else { close(s); throw Problem("The agent socket could not be opened") }
        _ = fcntl(s, F_SETFD, FD_CLOEXEC); fd = s; self.path = path
        source = DispatchSource.makeReadSource(fileDescriptor: s, queue: queue)
        source.setEventHandler { [weak self] in self?.accept(handle) }
        source.setCancelHandler { close(s) }; source.resume()
    }
    private func accept(_ handle: @escaping @Sendable (Data) async -> Data) {
        let c = Darwin.accept(fd, nil, nil); guard c >= 0 else { return }
        var uid: uid_t = 0, gid: gid_t = 0, on: Int32 = 1
        guard getpeereid(c, &uid, &gid) == 0, uid == getuid(), clients.count < 4 else { close(c); return }
        _ = fcntl(c, F_SETFD, FD_CLOEXEC); setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var wait = timeval(tv_sec: 5, tv_usec: 0); setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        let r = DispatchSource.makeReadSource(fileDescriptor: c, queue: queue); clients[c] = r; buffers[c] = Data()
        r.setCancelHandler { close(c) }
        r.setEventHandler { [weak self] in
            guard let self else { return }
            var b = [UInt8](repeating: 0, count: 16_384); let n = read(c, &b, b.count)
            guard n > 0 else { self.drop(c); return }
            self.buffers[c]?.append(contentsOf: b[..<n])
            while let buf = self.buffers[c], let i = buf.firstIndex(of: 10) {
                let line = Data(buf[buf.startIndex..<i]); self.buffers[c] = Data(buf[(i + 1)...])
                if !line.isEmpty { Task { let out = await handle(line); self.queue.async { if self.clients[c] != nil { self.send(c, out) } } } }
            }
            if (self.buffers[c]?.count ?? 0) > 262_144 { self.drop(c) }
        }
        r.resume()
    }
    private func send(_ c: Int32, _ d: Data) { d.withUnsafeBytes { p in var o = 0; while o < p.count { let n = write(c, p.baseAddress! + o, p.count - o); if n <= 0 { return }; o += n } } }
    private func drop(_ c: Int32) { clients.removeValue(forKey: c)?.cancel(); buffers[c] = nil }
    func stop() { queue.sync { clients.values.forEach { $0.cancel() }; clients = [:]; source.cancel(); unlink(path) } }
}
