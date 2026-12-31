import AppKit
import Carbon.HIToolbox
import CryptoKit
import Foundation
import IOKit.pwr_mgt
import LocalAuthentication
import Security

// MARK: Secrets

public protocol SecretStore: Sendable {
    func read(_ key: String) throws -> Data?
    func write(_ key: String, _ data: Data) throws
    func remove(_ key: String) throws
}
public final class MemorySecrets: SecretStore, @unchecked Sendable {
    private var store: [String: Data] = [:]; private let lock = NSLock()
    public init() {}
    public func read(_ key: String) -> Data? { lock.withLock { store[key] } }
    public func write(_ key: String, _ data: Data) { lock.withLock { store[key] = data } }
    public func remove(_ key: String) { lock.withLock { store[key] = nil } }
}
public struct KeychainSecrets: SecretStore {
    let service: String
    public init(service: String = "app.workstation.local") { self.service = service }
    private func query(_ key: String) -> [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key] }
    public func read(_ key: String) throws -> Data? {
        var q = query(key); q[kSecReturnData as String] = true
        var out: CFTypeRef?
        let s = SecItemCopyMatching(q as CFDictionary, &out)
        if s == errSecItemNotFound { return nil }
        guard s == errSecSuccess else { throw Problem("Keychain: \(SecCopyErrorMessageString(s, nil) as String? ?? "\(s)")") }
        return out as? Data
    }
    public func write(_ key: String, _ data: Data) throws {
        var s = SecItemUpdate(query(key) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if s == errSecItemNotFound {
            var q = query(key); q[kSecValueData as String] = data; q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            s = SecItemAdd(q as CFDictionary, nil)
        }
        guard s == errSecSuccess else { throw Problem("Keychain: \(SecCopyErrorMessageString(s, nil) as String? ?? "\(s)")") }
    }
    public func remove(_ key: String) throws { SecItemDelete(query(key) as CFDictionary) }
}

/// AES-GCM with a key held in the Keychain.
public struct Vault: Sendable {
    private let key: SymmetricKey
    public init(secrets: SecretStore, name: String = "vault") throws {
        if let d = try secrets.read(name) { key = SymmetricKey(data: d) }
        else { let k = SymmetricKey(size: .bits256); try secrets.write(name, k.withUnsafeBytes { Data($0) }); key = k }
    }
    /// Passphrase form for portable backups.
    public init(passphrase: String, salt: Data) {
        var k = SymmetricKey(data: SHA256.hash(data: salt + Data(passphrase.utf8)))
        // ponytail: iterated HMAC stretch, switch to CommonCrypto PBKDF2 if backups ever leave this Mac by default
        for _ in 0..<100_000 { k = SymmetricKey(data: HMAC<SHA256>.authenticationCode(for: salt, using: k)) }
        key = k
    }
    public func seal(_ data: Data) throws -> Data { try AES.GCM.seal(data, using: key).combined! }
    public func open(_ data: Data) throws -> Data { try AES.GCM.open(.init(combined: data), using: key) }
}

public enum Biometrics {
    public static func confirm(_ reason: String) async -> Bool {
        (try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
}

// MARK: Wake sessions

public protocol WakeBackend: Sendable {
    func acquire(_ reason: String, displayToo: Bool) throws -> UInt32
    func release(_ id: UInt32)
}
public struct SystemWake: WakeBackend {
    public init() {}
    public func acquire(_ reason: String, displayToo: Bool) throws -> UInt32 {
        var id: IOPMAssertionID = 0
        let type = displayToo ? kIOPMAssertPreventUserIdleDisplaySleep : kIOPMAssertPreventUserIdleSystemSleep
        guard IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &id) == kIOReturnSuccess
        else { throw Problem("macOS refused the wake request") }
        return id
    }
    public func release(_ id: UInt32) { IOPMAssertionRelease(id) }
}
public final class SimulatedWake: WakeBackend, @unchecked Sendable {
    public private(set) var held: Set<UInt32> = []; private var next: UInt32 = 1
    public init() {}
    public func acquire(_ reason: String, displayToo: Bool) -> UInt32 { next += 1; held.insert(next); return next }
    public func release(_ id: UInt32) { held.remove(id) }
}

/// The only place that prevents sleep. Every session ends by timer, cancel or quit.
@MainActor @Observable
public final class WakeKeeper {
    public struct Session: Identifiable, Equatable { public let id: UUID, reason: String, ends: Date?, displayToo: Bool }
    public private(set) var sessions: [Session] = []
    @ObservationIgnored private let backend: WakeBackend
    @ObservationIgnored private var held: [UUID: (UInt32, Task<Void, Never>?)] = [:]
    public init(backend: WakeBackend) { self.backend = backend }
    @discardableResult
    public func start(_ reason: String, seconds: TimeInterval?, displayToo: Bool = false) throws -> UUID {
        let assertion = try backend.acquire("Workstation: " + reason, displayToo: displayToo), id = UUID()
        let timer = seconds.map { s in Task { [weak self] in
            try? await Task.sleep(for: .seconds(s)); if !Task.isCancelled { self?.stop(id) }
        } }
        held[id] = (assertion, timer)
        sessions.append(.init(id: id, reason: reason, ends: seconds.map { .now.addingTimeInterval($0) }, displayToo: displayToo))
        return id
    }
    public func stop(_ id: UUID) {
        guard let (a, t) = held.removeValue(forKey: id) else { return }
        t?.cancel(); backend.release(a); sessions.removeAll { $0.id == id }
    }
    public func stopAll() { held.keys.forEach(stop) }
}

// MARK: Global shortcuts

public struct KeyCombo: Codable, Hashable, Sendable {
    public var keyCode: UInt32, modifiers: UInt32
    public init(keyCode: UInt32, modifiers: UInt32) { self.keyCode = keyCode; self.modifiers = modifiers }
    public init?(event: NSEvent) {
        var m: UInt32 = 0
        if event.modifierFlags.contains(.command) { m |= UInt32(cmdKey) }
        if event.modifierFlags.contains(.option) { m |= UInt32(optionKey) }
        if event.modifierFlags.contains(.control) { m |= UInt32(controlKey) }
        if event.modifierFlags.contains(.shift) { m |= UInt32(shiftKey) }
        // Shift alone would swallow ordinary typing.
        guard m & ~UInt32(shiftKey) != 0 else { return nil }
        keyCode = UInt32(event.keyCode); modifiers = m
    }
    public var display: String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }; if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }; if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        return s + Self.name(keyCode)
    }
    public static func name(_ code: UInt32) -> String {
        let fixed: [Int: String] = [kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_Escape: "⎋", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
            kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12"]
        if let f = fixed[Int(code)] { return f }
        guard let src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return "Key \(code)" }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        var dead: UInt32 = 0, chars = [UniChar](repeating: 0, count: 4), len = 0
        data.withUnsafeBytes { p in
            _ = UCKeyTranslate(p.bindMemory(to: UCKeyboardLayout.self).baseAddress!, UInt16(code), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &len, &chars)
        }
        return String(utf16CodeUnits: chars, count: len).uppercased()
    }
    /// Shortcuts macOS and most apps already own.
    public var knownConflict: String? {
        let cmd = UInt32(cmdKey), opt = UInt32(optionKey), ctl = UInt32(controlKey), sh = UInt32(shiftKey)
        let table: [(Int, UInt32, String)] = [
            (kVK_Space, cmd, "Spotlight"), (kVK_Space, cmd | opt, "Finder search"), (kVK_Space, ctl, "Input source"), (kVK_Space, ctl | opt, "Input source"), (kVK_Space, ctl | cmd, "Character Viewer"),
            (kVK_Tab, cmd, "App Switcher"), (kVK_ANSI_3, cmd | sh, "Screenshots"), (kVK_ANSI_4, cmd | sh, "Screenshots"), (kVK_ANSI_5, cmd | sh, "Screenshots"),
            (kVK_ANSI_Q, cmd, "Quit"), (kVK_ANSI_W, cmd, "Close window"), (kVK_ANSI_C, cmd, "Copy"), (kVK_ANSI_V, cmd, "Paste"), (kVK_ANSI_X, cmd, "Cut"), (kVK_ANSI_Z, cmd, "Undo"), (kVK_ANSI_A, cmd, "Select all"),
            (kVK_ANSI_K, cmd, "command palettes in many apps"), (kVK_ANSI_N, cmd, "New"), (kVK_ANSI_F, cmd, "Find"), (kVK_ANSI_Q, cmd | ctl, "Lock Screen"), (kVK_Escape, cmd | opt, "Force Quit")]
        return table.first { UInt32($0.0) == keyCode && $0.1 == modifiers }?.2
    }
}

/// Carbon hot keys. They need no permission and cost nothing while idle.
@MainActor
public final class HotKeys {
    private let settings: SettingsStore, live: Bool
    private var refs: [String: (EventHotKeyRef?, UInt32)] = [:], names: [UInt32: String] = [:], next: UInt32 = 1
    private var handler: EventHandlerRef?
    public var onPress: (String) -> Void = { _ in }
    public init(settings: SettingsStore, live: Bool) { self.settings = settings; self.live = live }
    /// Command ID to shortcut.
    public var bindings: [String: KeyCombo] { settings.get("shortcuts", [:]) }
    public func conflict(_ combo: KeyCombo, for command: String) -> String? {
        combo.knownConflict ?? bindings.first { $0.value == combo && $0.key != command }?.key
    }
    public func bind(_ command: String, to combo: KeyCombo?) throws {
        if let combo, let c = conflict(combo, for: command) { throw Problem("\(combo.display) is already used by \(c)") }
        if let combo { try activate(command, combo) } else { deactivate(command) }
        var b = bindings; b[command] = combo; settings.set("shortcuts", b)
    }
    public func activateAll() -> [String] {
        bindings.compactMap { id, combo in do { try activate(id, combo); return nil } catch { return "\(combo.display) could not be registered" } }
    }
    public func deactivateAll() { refs.keys.forEach(deactivate) }
    private func activate(_ command: String, _ combo: KeyCombo) throws {
        deactivate(command)
        guard live else { return }
        installHandler()
        var ref: EventHotKeyRef?; let id = next; next += 1
        guard RegisterEventHotKey(combo.keyCode, combo.modifiers, EventHotKeyID(signature: 0x574B5354, id: id), GetApplicationEventTarget(), 0, &ref) == noErr
        else { throw Problem("\(combo.display) is taken by another app") }
        refs[command] = (ref, id); names[id] = command
    }
    private func deactivate(_ command: String) {
        if let (ref, id) = refs.removeValue(forKey: command) { if let ref { UnregisterEventHotKey(ref) }; names[id] = nil }
    }
    private func installHandler() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, user in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let me = Unmanaged<HotKeys>.fromOpaque(user!).takeUnretainedValue(), n = id.id
            MainActor.assumeIsolated { if let name = me.names[n] { me.onPress(name) } }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }
}

// MARK: Processes

/// Runs a tool without a shell. Arguments are never interpolated into a command line.
public enum Tool {
    public struct Output: Sendable { public let status: Int32, out: String, err: String; public var ok: Bool { status == 0 } }
    @discardableResult
    public static func run(_ path: String, _ args: [String] = [], in directory: URL? = nil, environment: [String: String]? = nil, input: Data? = nil,
                           timeout: TimeInterval = 30, onLine: (@Sendable (String) -> Void)? = nil) async throws -> Output {
        guard FileManager.default.isExecutableFile(atPath: path) else { throw Problem("\((path as NSString).lastPathComponent) is not installed") }
        let p = Process(), out = Pipe(), err = Pipe(), inp = Pipe()
        p.executableURL = URL(filePath: path); p.arguments = args; p.currentDirectoryURL = directory
        if let environment { p.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 } }
        p.standardOutput = out; p.standardError = err; p.standardInput = input == nil ? FileHandle.nullDevice : inp
        let o = Buffer(onLine), e = Buffer(onLine)
        out.fileHandleForReading.readabilityHandler = { h in let d = h.availableData; if d.isEmpty { h.readabilityHandler = nil; o.finish() } else { o.append(d) } }
        err.fileHandleForReading.readabilityHandler = { h in let d = h.availableData; if d.isEmpty { h.readabilityHandler = nil; e.finish() } else { e.append(d) } }
        let timedOut = Flag()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try p.run()
            // onCancel may have fired before the process existed.
            if Task.isCancelled { p.terminate() }
            if let input { DispatchQueue.global().async { try? inp.fileHandleForWriting.write(contentsOf: input); try? inp.fileHandleForWriting.close() } }
            let watchdog = DispatchWorkItem { if p.isRunning { timedOut.set(); p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
            await withCheckedContinuation { c in DispatchQueue.global().async {
                p.waitUntilExit()
                // Grandchildren can hold a pipe open. Do not wait for them.
                _ = o.done.wait(timeout: .now() + 1); _ = e.done.wait(timeout: .now() + 1)
                c.resume()
            } }
            watchdog.cancel()
            try Task.checkCancellation()
            if timedOut.value { throw Problem("\((path as NSString).lastPathComponent) did not respond within \(Int(timeout)) seconds") }
            return Output(status: p.terminationStatus, out: o.text, err: e.text)
        } onCancel: { if p.isRunning { p.terminate() } }
    }
    private final class Flag: @unchecked Sendable { private let l = NSLock(); private var v = false; func set() { l.withLock { v = true } }; var value: Bool { l.withLock { v } } }
    private final class Buffer: @unchecked Sendable {
        private let lock = NSLock(); private var data = Data(), pending = Data(); let done = DispatchSemaphore(value: 0); let onLine: (@Sendable (String) -> Void)?
        init(_ f: (@Sendable (String) -> Void)?) { onLine = f }
        func append(_ d: Data) {
            lock.lock()
            // Bounded: keep 8 MB of output.
            if data.count < 8_000_000 { data.append(d) }
            var lines: [String] = []
            if onLine != nil {
                pending.append(d)
                while let i = pending.firstIndex(where: { $0 == 10 || $0 == 13 }) { lines.append(String(decoding: pending[pending.startIndex..<i], as: UTF8.self)); pending = Data(pending[(i + 1)...]) }
            }
            lock.unlock(); lines.forEach { onLine?($0) }
        }
        func finish() {
            let last = lock.withLock { let p = pending; pending = Data(); return p }
            if !last.isEmpty { onLine?(String(decoding: last, as: UTF8.self)) }
            done.signal()
        }
        var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    }
}

// MARK: Matching

public enum Fuzzy {
    /// 0 for no match, up to 1 for an exact match. Rewards prefixes, word starts and runs.
    public static func score(_ query: String, _ text: String) -> Double {
        let q = Array(query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).filter { !$0.isWhitespace })
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        guard !q.isEmpty else { return 0.1 }
        if folded == query.lowercased() { return 1 }
        let t = Array(folded), raw = Array(text)
        guard q.count <= t.count else { return 0 }
        // Best run-aware alignment, O(q·t).
        var prev = [Double](repeating: -.infinity, count: t.count)
        for (i, qc) in q.enumerated() {
            var cur = [Double](repeating: -.infinity, count: t.count), best = i == 0 ? 0 : -Double.infinity
            for j in t.indices {
                if i > 0, j > 0 { best = max(best - 0.02, prev[j - 1]) }
                guard t[j] == qc, best > -.infinity else { continue }
                let start = j == 0 || !t[j - 1].isLetter && !t[j - 1].isNumber || (raw.count == t.count && raw[j].isUppercase && raw[j - 1].isLowercase)
                let run = i > 0 && j > 0 && prev[j - 1] > -.infinity ? prev[j - 1] + 0.9 : -.infinity
                cur[j] = max(run, best + (start ? 0.8 : 0.15)) + (j == 0 ? 0.3 : 0)
            }
            prev = cur
        }
        guard let top = prev.max(), top > 0 else { return 0 }
        let quality = top / (Double(q.count) * 0.95 + 0.3)
        guard quality > 0.42 else { return 0 }
        return min(0.98, quality * (0.86 + 0.14 * Double(q.count) / Double(t.count)))
    }
}

// MARK: Formatting

public enum Format {
    public static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
    public static func memory(_ n: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .memory) }
    public static func percent(_ f: Double, digits: Int = 0) -> String { f.formatted(.percent.precision(.fractionLength(digits))) }
    public static func duration(_ s: TimeInterval) -> String {
        let t = Int(s.rounded()); return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
    public static func age(_ d: Date, now: Date = .now) -> String {
        let s = Int(now.timeIntervalSince(d)); return s < 3 ? "now" : s < 60 ? "\(s) s ago" : s < 3600 ? "\(s / 60) min ago" : d.formatted(date: .abbreviated, time: .shortened)
    }
}
