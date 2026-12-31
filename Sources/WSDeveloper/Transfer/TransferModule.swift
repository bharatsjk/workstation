import AppKit
import Network
import SwiftUI
import WSCore

@MainActor @Observable
final class TransferModule: WorkstationModule {
    static let info = ModuleInfo("transfer", "Transfer", group: .files, symbol: "arrow.left.arrow.right", summary: "Send files and text to your other Macs, encrypted, on your own network.", defaultOn: false,
                                 background: "Nothing until you start sharing. Then this Mac is visible on the local network until you stop.")
    @ObservationIgnored let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    let node: TransferNode?, startError: String?
    @ObservationIgnored var clipboard: () -> String?
    init(suite: Suite) {
        self.suite = suite; let demo = suite.isIsolated; clipboard = { demo ? nil : NSPasteboard.general.string(forType: .string) }
        let saved: String = suite.settings.get("transfer.folder", ""), dest = demo ? suite.dataDirectory.appending(path: "Received") : saved.isEmpty ? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0] : URL(filePath: saved)
        do { node = try TransferNode(settings: suite.settings, secrets: suite.secrets, directory: suite.dataDirectory, name: demo ? "This Mac" : Host.current().localizedName ?? "Mac", destination: dest, loopbackOnly: demo); startError = nil }
        catch { node = nil; startError = error.localizedDescription }
    }
    func activate() {}
    func deactivate() { node?.stop() }
    func setFolder(_ u: URL) { suite.settings.set("transfer.folder", u.path); node?.destination = u }
    private func ready() throws -> TransferNode { guard let node else { throw Problem(startError ?? "Transfer is not available") }; return node }
    private func target(_ name: String) throws -> (TransferNode, TrustedDevice, NWEndpoint) {
        let n = try ready(); guard n.isOn else { throw Problem("Start sharing first") }
        guard let d = n.trusted.first(where: { $0.id == name || $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else { throw Problem("\(name) is not a trusted device. Pair it first.") }
        guard let f = n.found.first(where: { $0.name == d.name }) else { throw Problem("\(d.name) is not visible right now. Start sharing on it too.") }; return (n, d, f.endpoint)
    }
    var commands: [Command] {
        let device = CommandInput("device", "Device", placeholder: "Name of a trusted device")
        let isOn: @MainActor () -> Availability = { [weak self] in self?.node?.isOn == true ? .available : .unavailable("Start sharing first") }
        return [
            Command("transfer.start", "Start sharing", subtitle: "Makes this Mac visible on the local network", symbol: "antenna.radiowaves.left.and.right", module: "transfer", effect: .network, recovery: "Stop sharing.") { _ in try await self.ready().start(); return CommandResult("Sharing is on", detail: "Only paired devices can send anything.") },
            Command("transfer.stop", "Stop sharing", symbol: "stop", module: "transfer", effect: .changesSetting, recovery: "Start sharing again.", availability: isOn) { _ in try self.ready().stop(); return CommandResult("Sharing is off") },
            Command("transfer.send", "Send file or folder", symbol: "paperplane", module: "transfer", inputs: [device, CommandInput("path", "File or folder", kind: .file)], effect: .network, recovery: "Delete the copy on the other Mac.", availability: isOn) { i in
                let (n, d, e) = try self.target(i["device"]!); try await n.send([URL(filePath: i["path"]!)], to: d, at: e); return CommandResult("Sent to \(d.name)") },
            Command("transfer.sendClipboard", "Send clipboard text", symbol: "doc.on.clipboard", module: "transfer", inputs: [device], effect: .network, recovery: "The other person can dismiss it.", availability: isOn, preview: { i in
                guard let t = self.clipboard(), !t.isEmpty else { throw Problem("The clipboard holds no text") }; return CommandPreview("Send the clipboard to \(i["device"]!)?", changes: [Change("Sends", to: "\(t.count) characters of text", reversible: false)], confirmLabel: "Send") }) { i in
                guard let t = self.clipboard(), !t.isEmpty else { throw Problem("The clipboard holds no text") }; let (n, d, e) = try self.target(i["device"]!); try await n.send(text: t, to: d, at: e); return CommandResult("Sent to \(d.name)") },
        ]
    }
    func makeView() -> AnyView { AnyView(TransferPage(module: self)) }
}

struct TransferPage: View {
    @Environment(\.theme) private var theme
    let module: TransferModule
    @State private var typed = ""
    @State private var peer = ""
    @State private var error: String? = nil
    @State private var busy = false
    var body: some View {
        Page("Transfer", subtitle: "Straight from Mac to Mac, encrypted. No account and no cloud.") {
            if module.node?.isOn == true { CommandButton("transfer.stop") } else { CommandButton("transfer.start", style: .primary) }
        } content: { if let n = module.node { content(n) } else { EmptyNote("Transfer is not available", module.startError ?? "") } }
    }
    @ViewBuilder private func content(_ n: TransferNode) -> some View {
        if let p = n.problem { Label(p, systemImage: "exclamationmark.triangle").foregroundStyle(theme.danger).font(.callout) }
        if !n.offers.isEmpty { Block("Waiting for you") { ForEach(n.offers) { o in Row(o.title, detail: "From \(o.device.name) · \(Format.bytes(o.bytes))") { HStack { Button("Decline") { o.answer(false) }.buttonStyle(.ws); Button("Accept") { o.answer(true) }.buttonStyle(.wsPrimary) } } } } }
        if !n.active.isEmpty { Block("Moving now") { ForEach(n.active) { t in VStack(spacing: 2) { Row(t.title, detail: (t.incoming ? "From " : "To ") + t.peer + (t.state == .waiting ? " · " + (t.note ?? "Waiting") : "")) { HStack { Text("\(Format.bytes(t.moved)) of \(Format.bytes(t.bytes))"); Button("Cancel") { n.cancel(t.id) }.buttonStyle(.ws) } }; Meter(t.bytes > 0 ? Double(t.moved) / Double(t.bytes) : 0) } } } }
        if !n.notes.isEmpty { Block("Received text") { ForEach(n.notes) { t in Row(String(t.text.prefix(200)), detail: "From \(t.from)") { HStack { Button("Copy") { Clipboard.copy(t.text) }.buttonStyle(.ws); Button("Dismiss") { n.dismiss(t) }.buttonStyle(.ws) } } } } }
        Block("Devices", note: n.isOn ? "Looking on your network" : "Sharing is off") {
            if n.trusted.isEmpty { EmptyNote("No paired devices", "Start sharing on both Macs, show a code on one and enter it on the other. You only do this once.") }
            ForEach(n.trusted) { d in
                let here = n.found.contains { $0.name == d.name }
                Row(d.name, detail: "\(here ? "Available" : "Not visible") · key \(d.fingerprint)") { HStack {
                    if here { Button("Send…") { pick(d) }.buttonStyle(.ws); CommandButton("transfer.sendClipboard", title: "Send clipboard…", inputs: ["device": d.id]) }
                    Menu { Toggle("Accept files without asking", isOn: .init(get: { d.acceptsWithoutAsking }, set: { on in if let i = n.trusted.firstIndex(where: { $0.key == d.key }) { n.trusted[i].acceptsWithoutAsking = on } })); Button("Forget device", role: .destructive) { n.forget(d) } } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Options for \(d.name)")
                } }
            }
        }
        if n.isOn { Block("Pair a device") {
            if let c = n.code { HStack(alignment: .top, spacing: Space.l) {
                if let q = QR.image(c.payload, scale: 4) { Image(decorative: q, scale: 2).interpolation(.none).accessibilityLabel("Pairing QR code") }
                VStack(alignment: .leading, spacing: 6) { Text(c.display).font(.title3.monospaced()).textSelection(.enabled); Text("Works once, for five minutes. Enter it on the other Mac.").font(.callout).foregroundStyle(theme.inkSoft); HStack { Button("Copy") { Clipboard.copy(c.payload) }.buttonStyle(.ws); Button("Hide code") { n.closeCode() }.buttonStyle(.ws) } }
            } } else { Row("On this Mac", detail: "Show a one-time code and QR image") { Button("Show code") { n.showCode(host: NetworkInfo.primary().flatMap { r in NetworkInfo.interfaces().first { $0.device == r.device }?.ipv4.first }) }.buttonStyle(.ws) } }
            Row("On the other Mac", detail: error) { HStack {
                Picker("Device", selection: $peer) { Text("From the code").tag(""); ForEach(n.found) { Text($0.name).tag($0.name) } }.labelsHidden().fixedSize(); Field("Code", text: $typed, prompt: "Pairing code").frame(minWidth: 140, maxWidth: 220)
                Button("Read QR image…") { readQR() }.buttonStyle(.ws); Button(busy ? "Pairing…" : "Pair") { pair(n) }.buttonStyle(.ws).disabled(typed.isEmpty || busy) } }
        } }
        DisclosureGroup("History and settings") {
            Row("Save received files in", detail: n.destination.path) { Button("Change…") { if let u = pickFolder() { module.setFolder(u) } }.buttonStyle(.ws).disabled(module.suite.isIsolated) }
            if !n.history.isEmpty { Row("\(n.history.count) transfers") { Button("Clear history") { n.history = [] }.buttonStyle(.ws) } }
            ForEach(n.history.prefix(40)) { t in Row(t.title, detail: (t.incoming ? "From " : "To ") + t.peer + " · " + t.date.formatted(date: .abbreviated, time: .shortened) + (t.note.map { " · " + $0 } ?? "")) { HStack { Text(Format.bytes(t.bytes)); Tag(t.state.rawValue, symbol: t.state == .done ? "checkmark" : "exclamationmark") } } }
        }
    }
    private func pick(_ d: TrustedDevice) { let p = NSOpenPanel(); p.canChooseDirectories = true; p.prompt = "Send"; if p.runModal() == .OK, let u = p.url { Task { let o = await module.suite.commands.run("transfer.send", inputs: ["device": d.id, "path": u.path]); module.suite.notices.post(o.succeeded ? .success : .error, o.message) } } }
    private func readQR() { let p = NSOpenPanel(); p.allowedContentTypes = [.image]; guard p.runModal() == .OK, let u = p.url, let i = NSImage(contentsOf: u)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }; if let s = QR.read(i) { typed = s; error = nil } else { error = "No QR code was found in that image" } }
    private func pair(_ n: TransferNode) {
        busy = true; Task { defer { busy = false }
            do {
                let c = try PairingCode.parse(typed); let e: NWEndpoint
                if let f = n.found.first(where: { $0.name == peer }) { e = f.endpoint } else if let h = c.host, let p = c.port, let port = NWEndpoint.Port(rawValue: p) { e = .hostPort(host: .init(h), port: port) } else { throw Problem("Choose the device that shows this code") }
                let d = try await n.pair(e, code: c); typed = ""; error = nil; module.suite.notices.post(.success, "Paired with \(d.name)")
            } catch { self.error = error.localizedDescription }
        }
    }
}
