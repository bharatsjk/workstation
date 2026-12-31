import Darwin
import Foundation
import WSCore

public struct ShellProfile: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID().uuidString
    public var name: String
    public var path: String
    public var arguments: [String] = []
    public var directory = ""
    public var environment: [String: String] = [:]
    public init(name: String, path: String, arguments: [String] = [], directory: String = "") { self.name = name; self.path = path; self.arguments = arguments; self.directory = directory }
}

/// One child process on its own pseudo terminal, plus the screen it draws on.
public final class TerminalProcess: @unchecked Sendable {
    public let pid: pid_t
    private let fd: Int32, queue = DispatchQueue(label: "terminal", qos: .userInitiated), lock = NSLock()
    private var screen: TerminalScreen
    private var source: DispatchSourceRead? = nil
    private var exitSource: DispatchSourceProcess? = nil
    private var closed = false
    private var reaped: Int32? = nil
    private var outbox: [UInt8] = []
    private var writer: DispatchSourceWrite? = nil
    private var pendingNotice = false
    /// Both arrive on the main queue. Output is coalesced to one call per frame.
    private let onChange: @Sendable () -> Void, onExit: @Sendable (Int32) -> Void

    public init(_ path: String, _ args: [String] = [], directory: String? = nil, environment: [String: String], cols: Int = 80, rows: Int = 24,
                onChange: @escaping @Sendable () -> Void = {}, onExit: @escaping @Sendable (Int32) -> Void = { _ in }) throws {
        guard FileManager.default.isExecutableFile(atPath: path) else { throw Problem("\(path) cannot be run") }
        let master = posix_openpt(O_RDWR | O_NOCTTY)
        guard master >= 0, grantpt(master) == 0, unlockpt(master) == 0, let name = ptsname(master).map({ String(cString: $0) }) else { if master >= 0 { close(master) }; throw Problem("macOS did not provide a terminal") }
        var size = winsize(ws_row: UInt16(rows), ws_col: UInt16(cols), ws_xpixel: 0, ws_ypixel: 0)
        _ = fcntl(master, F_SETFD, FD_CLOEXEC); _ = fcntl(master, F_SETFL, O_NONBLOCK)
        var actions: posix_spawn_file_actions_t?, attr: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions); posix_spawnattr_init(&attr)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attr) }
        // Opening the terminal after setsid makes it the controlling terminal.
        posix_spawn_file_actions_addopen(&actions, 0, name, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, 0, 1); posix_spawn_file_actions_adddup2(&actions, 0, 2)
        if let directory, !directory.isEmpty { posix_spawn_file_actions_addchdir(&actions, directory) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var all = sigset_t(), none = sigset_t(); sigfillset(&all); sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attr, &all); posix_spawnattr_setsigmask(&attr, &none)
        // A leading dash asks for a login shell.
        let login = args.first == "-l" && ["zsh", "bash", "sh", "fish"].contains((path as NSString).lastPathComponent)
        var argv: [UnsafeMutablePointer<CChar>?] = ([login ? "-" + (path as NSString).lastPathComponent : path] + (login ? Array(args.dropFirst()) : args)).map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        // Hold the terminal side open so the size sticks before the child starts.
        let slave = open(name, O_RDWR | O_NOCTTY); _ = ioctl(slave, TIOCSWINSZ, &size)
        var child: pid_t = 0
        let code = posix_spawn(&child, path, &actions, &attr, &argv, &envp)
        close(slave)
        guard code == 0 else { close(master); throw Problem("Could not start \((path as NSString).lastPathComponent): \(String(cString: strerror(code)))") }
        pid = child; fd = master; screen = TerminalScreen(cols: cols, rows: rows); self.onChange = onChange; self.onExit = onExit
        let s = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        s.setEventHandler { [weak self] in self?.read() }
        s.setCancelHandler { Darwin.close(master) }
        source = s; s.resume()
        let e = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: queue)
        e.setEventHandler { [weak self] in self?.reap() }
        exitSource = e; e.resume()
    }
    deinit { terminate() }

    public func snapshot<T>(_ body: (TerminalScreen) -> T) -> T { lock.withLock { body(screen) } }
    public func mutate(_ body: (inout TerminalScreen) -> Void) { lock.withLock { body(&screen) }; onChange() }
    public var isRunning: Bool { lock.withLock { reaped == nil && !closed } }

    private func read() {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let n = Darwin.read(fd, &buffer, buffer.count)
        guard n > 0 else { if n == 0 || (errno != EAGAIN && errno != EINTR) { lock.withLock { source }?.cancel(); lock.withLock { source = nil } }; return }
        let (replies, notify) = lock.withLock { () -> ([UInt8], Bool) in
            screen.feed(buffer[..<n]); let r = screen.replies; screen.replies = []
            let first = !pendingNotice; pendingNotice = true; return (r, first)
        }
        if !replies.isEmpty { write(replies) }
        if notify { DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(8)) { [weak self] in guard let self else { return }; self.lock.withLock { self.pendingNotice = false }; self.onChange() } }
    }
    public func write(_ bytes: [UInt8]) {
        queue.async { [weak self] in
            guard let self else { return }
            let ok = self.lock.withLock { () -> Bool in guard !self.closed, self.outbox.count + bytes.count < 16_000_000 else { return false }; self.outbox += bytes; return true }
            if ok { self.flush() }
        }
    }
    public func write(_ s: String) { write(Array(s.utf8)) }
    private func flush() {
        lock.lock(); defer { lock.unlock() }
        while !outbox.isEmpty, !closed, source != nil {
            let n = outbox.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, min($0.count, 1024)) }
            if n > 0 { outbox.removeFirst(n) } else if n < 0, errno == EINTR { continue } else {
                // The child is not reading. Try again shortly instead of blocking.
                if errno == EAGAIN { queue.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in self?.flush() } } else { outbox = [] }
                return
            }
        }
    }
    public func resize(cols: Int, rows: Int) {
        lock.withLock {
            guard !closed, source != nil, cols != screen.cols || rows != screen.rows else { return }
            screen.resize(cols: cols, rows: rows)
            var size = winsize(ws_row: UInt16(clamping: rows), ws_col: UInt16(clamping: cols), ws_xpixel: 0, ws_ypixel: 0); _ = ioctl(fd, TIOCSWINSZ, &size)
        }
    }
    /// Process group in front. Differs from the shell while a command runs.
    public var foregroundPID: pid_t? { lock.withLock { closed || source == nil ? nil : { let p = tcgetpgrp(fd); return p > 0 ? p : nil }() } }
    public var isBusy: Bool { foregroundPID.map { $0 != pid } ?? false }
    public var workingDirectory: String? { Self.workingDirectory(of: pid) }
    static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo(); let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }
    static func name(of pid: pid_t) -> String? {
        var b = [CChar](repeating: 0, count: 256); return proc_name(pid, &b, 256) > 0 ? String(cString: b) : nil
    }
    private func reap() {
        var status: Int32 = 0
        guard waitpid(pid, &status, WNOHANG) == pid else { return }
        let code = status & 0x7F == 0 ? (status >> 8) & 0xFF : 128 + (status & 0x7F)
        lock.withLock { reaped = code; exitSource?.cancel(); exitSource = nil }
        // Pick up anything printed just before exit. The descriptor is only ours while the source lives.
        if lock.withLock({ source != nil }) { read() }
        let done = onExit; DispatchQueue.main.async { done(code) }
    }
    /// Hangs up, closes the terminal, and makes sure the child is gone and reaped.
    public func terminate() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true; let running = reaped == nil, front = source == nil ? -1 : tcgetpgrp(fd)
        source?.cancel(); source = nil; exitSource?.cancel(); exitSource = nil
        lock.unlock()
        guard running else { return }
        let pid = pid
        if front > 0, front != pid { kill(-front, SIGHUP) }
        kill(-pid, SIGHUP); kill(-pid, SIGCONT)
        DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            for i in 0..<60 { if waitpid(pid, &status, WNOHANG) != 0 { return }; if i == 20 { kill(-pid, SIGKILL) }; usleep(25_000) }
        }
    }
}
