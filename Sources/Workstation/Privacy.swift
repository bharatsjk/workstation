import AppKit
import AVFoundation
import CoreAudio
import CoreMediaIO
import CryptoKit
import Security
import SwiftUI
import WSCore
import WSFiles

enum SensorUse {
    /// Whether any app is using a camera or microphone. macOS does not say which one here.
    static func microphone() -> Bool? {
        var size = UInt32(0), a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr else { return nil }
        return ids.contains { id in
            var s = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput, mElement: 0), n = UInt32(0)
            guard AudioObjectGetPropertyDataSize(id, &s, 0, nil, &n) == noErr, n > 0 else { return false }
            var r = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere, mScope: kAudioObjectPropertyScopeInput, mElement: 0), v = UInt32(0), l = UInt32(4)
            return AudioObjectGetPropertyData(id, &r, 0, nil, &l, &v) == noErr && v != 0
        }
    }
    static func camera() -> Bool? {
        var a = CMIOObjectPropertyAddress(mSelector: .init(kCMIOHardwarePropertyDevices), mScope: .init(kCMIOObjectPropertyScopeGlobal), mElement: .init(kCMIOObjectPropertyElementMain)), size = UInt32(0), used = UInt32(0)
        guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &a, 0, nil, &size) == noErr else { return nil }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / 4)
        guard size == 0 || CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &a, 0, nil, size, &used, &ids) == noErr else { return nil }
        return ids.contains { id in
            var r = CMIOObjectPropertyAddress(mSelector: .init(kCMIODevicePropertyDeviceIsRunningSomewhere), mScope: .init(kCMIOObjectPropertyScopeWildcard), mElement: .init(kCMIOObjectPropertyElementWildcard)), v = UInt32(0), u = UInt32(0)
            return CMIOObjectGetPropertyData(id, &r, 0, nil, 4, &u, &v) == noErr && v != 0
        }
    }
}

struct SignatureInfo: Equatable {
    var valid: Bool, signer: String, team: String?, hardened: Bool, detail: String
    static func inspect(_ url: URL) throws -> SignatureInfo {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { throw Problem("\(url.lastPathComponent) is not signed code") }
        let status = SecStaticCodeCheckValidity(code, .init(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate), nil)
        var info: CFDictionary?; SecCodeCopySigningInformation(code, .init(rawValue: kSecCSSigningInformation), &info)
        let d = info as? [String: Any] ?? [:], certs = d[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []
        let flags = (d[kSecCodeInfoFlags as String] as? UInt32) ?? 0, adhoc = flags & 0x2 != 0
        let name = certs.first.flatMap { SecCertificateCopySubjectSummary($0) as String? }
        return .init(valid: status == errSecSuccess, signer: name ?? (adhoc ? "Signed on this Mac only" : "Unsigned"), team: d[kSecCodeInfoTeamIdentifier as String] as? String, hardened: flags & 0x10000 != 0,
                     detail: status == errSecSuccess ? "Contents match the signature" : (SecCopyErrorMessageString(status, nil) as String? ?? "Signature check failed"))
    }
}

enum Integrity {
    static func sha256(_ url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        var s = SHA256(); while let d = try h.read(upToCount: 1 << 20), !d.isEmpty { try Task.checkCancellation(); s.update(data: d) }
        return s.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Encrypted backup of settings, notes and tasks. Header, 16-byte salt, sealed JSON.
enum Backup {
    static let magic = Data("WSBK1".utf8), keys = ["notes.items", "private.tasks", "private.focus"]
    struct Payload: Codable { var version = 1; var settings: [String: String], notes: [Note], tasks: [TaskItem], focus: [FocusRecord] }
    @MainActor static func make(_ s: SettingsStore, passphrase: String) throws -> Data {
        guard passphrase.count >= 10 else { throw Problem("Use at least 10 characters") }
        let salt = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let p = Payload(settings: s.exportAll(), notes: s.get("notes.items", []), tasks: s.get("private.tasks", []), focus: s.get("private.focus", []))
        return magic + salt + (try Vault(passphrase: passphrase, salt: salt).seal(JSONEncoder().encode(p)))
    }
    @MainActor static func restore(_ d: Data, passphrase: String, into s: SettingsStore) throws {
        guard d.starts(with: magic), d.count > 21 else { throw Problem("This is not a Workstation backup") }
        guard let plain = try? Vault(passphrase: passphrase, salt: d.subdata(in: 5..<21)).open(d.subdata(in: 21..<d.count)) else { throw Problem("The passphrase is wrong or the file is damaged. Nothing was changed.") }
        let p = try JSONDecoder().decode(Payload.self, from: plain)
        try s.importAll(p.settings); s.set("notes.items", p.notes); s.set("private.tasks", p.tasks); s.set("private.focus", p.focus)
    }
}

@MainActor @Observable
final class PrivacyModule: WorkstationModule {
    static let info = ModuleInfo("privacy", "Privacy", group: .system, symbol: "hand.raised", summary: "Permissions, signatures, encrypted backups and the activity log.")
    let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    var unlocked = false
    init(suite: Suite) { self.suite = suite }
    var lockOn: Bool { suite.settings.get("privacy.lock", false) }
    /// Modules that hold personal content.
    static let sensitive: Set<String> = ["clipboard", "productivity", "privacy"]
    func isLocked(_ module: String) -> Bool { lockOn && !unlocked && Self.sensitive.contains(module) }
    func activate() {
        suite.commands.gate = { [weak self] c in
            guard let self, c.module != Self.info.id, self.isLocked(c.module) else { return nil }
            return "\(self.suite.host.infos.first { $0.id == c.module }?.name ?? "This page") is locked. Open its page to unlock it."
        }
        guard !suite.isIsolated else { return }
        scope.observe(NSWorkspace.sessionDidResignActiveNotification, center: NSWorkspace.shared.notificationCenter) { [weak self] _ in self?.unlocked = false }
        scope.observe(NSWorkspace.willSleepNotification, center: NSWorkspace.shared.notificationCenter) { [weak self] _ in self?.unlocked = false }
    }
    func deactivate() { suite.commands.gate = { _ in nil } }
    var commands: [Command] {
        let m = Self.info.id
        return [
            Command("privacy.mode", "Turn privacy mode on or off", subtitle: "Pauses history, usage recording and agent access", symbol: "hand.raised.slash", module: m, effect: .changesSetting, recovery: "Run it again") { _ in
                let on = !self.suite.settings.get("privacy.mode", false); self.setPrivacy(on); return CommandResult("Privacy mode is \(on ? "on" : "off")")
            },
            Command("privacy.signature", "Inspect app signature", symbol: "signature", module: m, inputs: [CommandInput("path", "App", kind: .file)]) { i in
                let u = URL(filePath: i["path"]!), s = try await Task.detached { try SignatureInfo.inspect(u) }.value
                return CommandResult("\(u.lastPathComponent): \(s.valid ? "valid" : "NOT valid")", detail: "\(s.signer)\(s.team.map { ", team \($0)" } ?? "")\n\(s.detail)\(s.hardened ? "\nHardened runtime" : "")")
            },
            Command("privacy.verify", "Verify file checksum", symbol: "checkmark.seal", module: m, inputs: [CommandInput("path", "File", kind: .file), CommandInput("sha256", "Expected SHA-256", optional: true)]) { i in
                let h = try await Task.detached { try Integrity.sha256(URL(filePath: i["path"]!)) }.value, want = (i["sha256"] ?? "").lowercased().trimmingCharacters(in: .whitespaces)
                guard want.isEmpty || want == h else { throw Problem("Does not match. This file is \(h)") }
                return CommandResult(want.isEmpty ? "SHA-256 ready" : "The file matches", detail: h, copyable: h)
            },
            Command("privacy.backup", "Create encrypted backup", subtitle: "Settings, notes and tasks", symbol: "lock.doc", module: m, inputs: [CommandInput("folder", "Save in", kind: .folder)], effect: .writesFiles, recovery: "Delete the backup file") { i in
                let pass = try self.passphrase(create: true)
                let u = URL(filePath: i["folder"]!).appending(path: "Workstation \(Date.now.formatted(.iso8601.year().month().day())) \(Int.random(in: 1000...9999)).wsbackup")
                try Backup.make(self.suite.settings, passphrase: pass).write(to: u, options: .withoutOverwriting); return CommandResult("Backup saved", detail: u.lastPathComponent)
            },
            Command("privacy.restoreBackup", "Restore encrypted backup", symbol: "lock.open", module: m, inputs: [CommandInput("path", "Backup file", kind: .file)], effect: .irreversible,
                    preview: { i in CommandPreview("Replace settings, notes and tasks?", changes: [Change("Settings, notes and tasks", from: "\(self.suite.settings.get("notes.items", [Note]()).count) notes on this Mac", to: URL(filePath: i["path"]!).lastPathComponent, reversible: false)], warning: "Create a backup of the current state first if you may want it back.", confirmLabel: "Replace") }) { i in
                try Backup.restore(Data(contentsOf: URL(filePath: i["path"]!)), passphrase: self.passphrase(create: false), into: self.suite.settings); return CommandResult("Backup restored", detail: "Restart Workstation to reload every tool.")
            },
        ]
    }
    /// The passphrase is typed into a secure field on this page and kept in the Keychain, so it never travels through command inputs or history.
    private func passphrase(create: Bool) throws -> String {
        guard let d = try suite.secrets.read("backup.passphrase"), let s = String(data: d, encoding: .utf8) else { throw Problem("Set a backup passphrase on the Privacy page first") }; return s
    }
    func setPassphrase(_ s: String) throws { guard s.count >= 10 else { throw Problem("Use at least 10 characters") }; try suite.secrets.write("backup.passphrase", Data(s.utf8)) }
    func setPrivacy(_ on: Bool) {
        suite.settings.set("privacy.mode", on)
        if on {
            suite.settings.set("privacy.before", ["clipboard": suite.host.isOn("clipboard"), "usage": suite.settings.get("usage.on", false)])
            suite.settings.set("privacy.grants", Array(suite.commands.grants(for: "agent.local"))); suite.commands.setGrants([], for: "agent.local")
            if suite.host.isOn("clipboard") { suite.host.setOn("clipboard", false) }
            suite.host.module(ProductivityModule.self)?.usageOn = false
        } else {
            let b = suite.settings.get("privacy.before", [String: Bool]())
            if b["clipboard"] == true { suite.host.setOn("clipboard", true) }
            if b["usage"] == true { suite.host.module(ProductivityModule.self)?.usageOn = true }
            suite.commands.setGrants(Set(suite.settings.get("privacy.grants", [String]())), for: "agent.local")
        }
        suite.host.module(AppsModule.self)?.trackUsage()
        suite.log.write(.security, "Privacy mode \(on ? "on" : "off")")
    }
    func makeView() -> AnyView { AnyView(PrivacyPage(module: self)) }
}

struct PrivacyPage: View {
    @Environment(\.theme) private var theme
    @Bindable var module: PrivacyModule
    @State var tab = "Permissions"
    @State private var pass = ""
    @State private var note: String?
    @State private var filter = ""
    private var suite: Suite { module.suite }
    var body: some View {
        Page("Privacy", subtitle: "Works offline, without an account, ads or telemetry.") { CommandButton("privacy.mode", title: suite.settings.get("privacy.mode", false) ? "Turn off privacy mode" : "Turn on privacy mode", style: .primary) } content: {
            Picker("Section", selection: $tab) { ForEach(["Permissions", "Access", "Backup", "Activity"], id: \.self) { Text($0) } }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 420, alignment: .leading)
            switch tab {
            case "Access": access
            case "Backup": backup
            case "Activity": activity
            default: permissions
            }
        }.onAppear { suite.permissions.refresh() }
    }
    @ViewBuilder private var permissions: some View {
        TimelineView(.periodic(from: .now, by: 3)) { _ in
            Block("In use now", note: "macOS shows which app in Control Center") {
                Row("Microphone", value: suite.isIsolated ? "Not in use" : SensorUse.microphone().map { $0 ? "In use" : "Not in use" })
                Row("Camera", value: suite.isIsolated ? "Not in use" : SensorUse.camera().map { $0 ? "In use" : "Not in use" })
            }
        }
        Block("What Workstation may use", note: "Asked for only when you use a feature that needs it") {
            ForEach(PermissionKind.allCases) { p in Row(p.title, detail: p.purpose) { HStack {
                let ok = suite.permissions.isGranted(p); Tag(ok ? "Allowed" : "Not allowed", symbol: ok ? "checkmark" : "minus", strong: ok)
                Button("Settings") { NSWorkspace.shared.open(p.settingsURL) }.buttonStyle(.ws).accessibilityLabel("Open \(p.title) settings") } } }
        }
        HStack { CommandButton("privacy.signature"); CommandButton("privacy.verify") }
    }
    @ViewBuilder private var access: some View {
        Block("Lock personal tools", note: "Clipboard, productivity and privacy pages") {
            Row("Ask for Touch ID or your password", detail: "Locks again after sleep or when you switch users") { Toggle("Lock", isOn: .init(get: { module.lockOn }, set: { on in Task { if on || suite.isIsolated { suite.settings.set("privacy.lock", on) } else if await Biometrics.confirm("turn off the lock") { suite.settings.set("privacy.lock", false) } } })).toggleStyle(.switch).labelsHidden() }
        }
        Block("Commands a local agent may run", note: "None until you choose. Previews still apply.") { TextField("Filter", text: $filter).textFieldStyle(.roundedBorder).frame(width: 160) } content: {
            let grants = suite.commands.grants(for: "agent.local")
            ForEach(suite.commands.all.filter { $0.effect != .irreversible && (filter.isEmpty ? grants.contains($0.id) || $0.effect == .none : Fuzzy.score(filter, $0.title) > 0.5) }) { c in
                Toggle(isOn: .init(get: { grants.contains(c.id) }, set: { on in var g = grants; if on { g.insert(c.id) } else { g.remove(c.id) }; suite.commands.setGrants(g, for: "agent.local") })) { HStack { Text(c.title); Spacer(); Text(c.effect.label).font(.caption).foregroundStyle(theme.inkSoft) } }.toggleStyle(.checkbox).padding(.vertical, 2)
            }
        }
    }
    @ViewBuilder private var backup: some View {
        Block("Encrypted backup", note: "AES-256 with your passphrase") { CommandButton("privacy.backup"); CommandButton("privacy.restoreBackup") } content: {
            Text("Contains settings, notes, tasks and focus history. Clipboard history, usage and saved secrets are left out.").foregroundStyle(theme.inkSoft).fixedSize(horizontal: false, vertical: true)
            HStack { SecureField("Backup passphrase, 10 characters or more", text: $pass).textFieldStyle(.roundedBorder).frame(maxWidth: 320)
                Button("Save in Keychain") { do { try module.setPassphrase(pass); pass = ""; note = "Saved. Write it down too, because a backup cannot be opened without it." } catch { note = error.localizedDescription } }.buttonStyle(.ws).disabled(pass.isEmpty) }
            if let note { Text(note).font(.callout).foregroundStyle(theme.inkSoft) }
        }
    }
    @ViewBuilder private var activity: some View {
        Block("Activity log", note: "On this Mac. Secrets, addresses and home paths are removed before saving.") {
            Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(suite.log.export(), forType: .string) }.buttonStyle(.ws); Button("Clear") { suite.log.clear() }.buttonStyle(.ws)
        } content: {
            let e = suite.log.entries(limit: 100); if e.isEmpty { EmptyNote("Nothing recorded", "Commands, mode changes and blocked requests appear here.") }
            ForEach(e) { Row($0.text, detail: $0.kind.rawValue.capitalized) { [d = $0.date] in Text(d.formatted(date: .abbreviated, time: .standard)).font(.caption) } }
        }
    }
}

/// Covers a page that holds personal content until the person confirms who they are.
struct LockGate<C: View>: View {
    @Environment(Suite.self) private var suite; @Environment(\.theme) private var theme
    let module: String; @ViewBuilder let content: () -> C
    var body: some View {
        if let p = suite.host.module(PrivacyModule.self), p.isLocked(module) {
            VStack(spacing: Space.m) { Image(systemName: "lock").font(.title); Text("This page is locked"); Button("Unlock") { Task { if await Biometrics.confirm("show this page") { p.unlocked = true } } }.buttonStyle(.wsPrimary) }.frame(maxWidth: .infinity, maxHeight: .infinity).background(theme.base).foregroundStyle(theme.ink)
        } else { content() }
    }
}
