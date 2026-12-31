import Network
import SwiftUI
import WSCore

@MainActor @Observable
final class NetworkModule: WorkstationModule {
    static let info = ModuleInfo("network", "Network", group: .system, symbol: "network", summary: "Addresses, latency, Wi-Fi and usage.", background: "Nothing by default. Usage history and connection notes are separate switches.")
    @ObservationIgnored let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    @ObservationIgnored private var monitor: UUID? = nil
    @ObservationIgnored private var recorder: UUID? = nil
    @ObservationIgnored private var wasOnline: Bool?
    private(set) var path: (type: String, metered: Bool, lowData: Bool, online: Bool)?
    init(suite: Suite) { self.suite = suite }

    var speeds: [NetworkInfo.Speed] { get { suite.settings.get("network.speeds", []) } set { suite.settings.set("network.speeds", Array(newValue.prefix(50))) } }
    var ledger: UsageLedger { get { suite.settings.get("network.usage", UsageLedger()) } set { suite.settings.set("network.usage", newValue) } }
    var recordsUsage: Bool { suite.settings.get("network.recordUsage", false) }
    var notifies: Bool { suite.settings.get("network.notify", false) }
    func activate() { if recordsUsage { startRecording() }; if notifies { startMonitor() } }
    func setRecording(_ on: Bool) { suite.settings.set("network.recordUsage", on); if on { startRecording() } else { scope.release(recorder); recorder = nil } }
    func setNotifies(_ on: Bool) { suite.settings.set("network.notify", on); if on { startMonitor() } else { scope.release(monitor); monitor = nil; wasOnline = nil } }
    private func startRecording() { scope.release(recorder); guard !suite.isIsolated else { return }; recorder = scope.every(300, fireNow: true) { [weak self] in self?.record(NetworkInfo.counters()) } }
    func record(_ c: [String: (UInt64, UInt64)], at now: Date = .now) { var l = ledger; l.record(c, at: now); ledger = l }
    private func startMonitor() {
        scope.release(monitor); guard !suite.isIsolated else { return }
        let m = NWPathMonitor(); m.pathUpdateHandler = { [weak self] p in let ok = p.status == .satisfied, kind = Self.kind(p); Task { @MainActor in self?.pathChanged(ok, kind) } }
        m.start(queue: .global(qos: .utility)); monitor = scope.hold { m.cancel() }
    }
    /// Speaks up on a change, never about the starting state.
    func pathChanged(_ online: Bool, _ kind: String) {
        defer { wasOnline = online }; guard let old = wasOnline, old != online else { return }
        suite.notices.post(online ? .success : .warning, online ? "Back online over \(kind)" : "The network connection dropped", alert: true)
    }
    nonisolated static func kind(_ p: NWPath) -> String { p.usesInterfaceType(.wifi) ? "Wi-Fi" : p.usesInterfaceType(.wiredEthernet) ? "Ethernet" : p.usesInterfaceType(.cellular) ? "Cellular" : p.usesInterfaceType(.loopback) ? "Loopback" : "another interface" }
    func readPath() async {
        guard !suite.isIsolated else { return }; let m = NWPathMonitor(), once = Once()
        let p: NWPath = await withCheckedContinuation { c in m.pathUpdateHandler = { p in once.run { c.resume(returning: p) } }; m.start(queue: .global()) }
        m.cancel(); path = (Self.kind(p), p.isExpensive, p.isConstrained, p.status == .satisfied)
    }
    private func real() throws { if suite.isIsolated { throw Problem("Not available with demo data") } }

    var commands: [Command] {
        [
            Command("network.info", "Show IP address", symbol: "network", module: "network", keywords: ["ip", "address"]) { _ in
                try self.real(); guard let r = NetworkInfo.primary(), let i = NetworkInfo.interfaces().first(where: { $0.device == r.device }) else { throw Problem("This Mac is not connected to a network") }
                let ip = i.ipv4.first ?? i.ipv6.first ?? "No address"; return CommandResult(ip, detail: "\(i.name), router \(r.router ?? "unknown")", copyable: ip) },
            Command("network.ping", "Measure latency", subtitle: "Pings a host five times", symbol: "stopwatch", module: "network", keywords: ["ping"], inputs: [CommandInput("host", "Host", placeholder: "example.com")], effect: .network) { i in
                let p = try await NetworkInfo.ping(i["host"]!); guard let a = p.average else { throw Problem("No reply. \(Format.percent(p.loss)) lost.") }
                return CommandResult(String(format: "%.1f ms", a), detail: String(format: "%d of %d replies, jitter %.1f ms", p.received, p.sent, p.jitter ?? 0)) },
            Command("network.connect", "Time a connection", subtitle: "Opens and closes one TCP connection", symbol: "cable.connector", module: "network", inputs: [CommandInput("host", "Host"), CommandInput("port", "Port", kind: .number, placeholder: "443")], effect: .network) { i in
                CommandResult(String(format: "%.1f ms", try await NetworkInfo.connectTime(i["host"]!, port: Int(i["port"]!) ?? 0) * 1000)) },
            Command("network.lookup", "Look up a host name", symbol: "magnifyingglass", module: "network", keywords: ["dns"], inputs: [CommandInput("host", "Host")], effect: .network) { i in let a = try await NetworkInfo.resolve(i["host"]!); return CommandResult(a.first ?? "No address", detail: a.joined(separator: "\n"), copyable: a.joined(separator: "\n")) },
            Command("network.speedTest", "Run internet speed test", symbol: "speedometer", module: "network", effect: .network, preview: { _ in
                CommandPreview("Run a speed test?", changes: [Change("Contacts", to: "Apple's networkQuality servers", reversible: false)], warning: "It can use several hundred megabytes on a fast connection, and takes about 20 seconds.", confirmLabel: "Run test") }) { _ in
                try self.real(); let s = try await NetworkInfo.speedTest(); self.speeds.insert(s, at: 0); return CommandResult(String(format: "%.0f Mbps down, %.0f Mbps up", s.down / 1e6, s.up / 1e6)) },
        ]
    }
    func makeView() -> AnyView { AnyView(NetworkPage(module: self)) }
}

struct NetworkPage: View {
    enum Tab: String, CaseIterable { case connection = "Connection", tests = "Tests", usage = "Usage" }
    @Environment(\.theme) private var theme
    let module: NetworkModule
    @State var tab = Tab.connection
    @State private var interfaces: [NetInterface] = []
    @State private var route: NetworkInfo.Route? = nil
    @State private var dns: NetworkInfo.DNS? = nil
    @State private var wifi: NetworkInfo.WiFi? = nil
    @State private var neighbors: [NetworkInfo.Neighbor]? = nil
    @State private var apps: [NetworkInfo.AppUse]? = nil
    @State private var note: String? = nil
    @State private var loadingApps = false
    private var demo: Bool { module.suite.isIsolated }
    var body: some View {
        Page("Network", subtitle: "Read on this Mac. Tests reach out only when you start them.") {
            if tab == .connection { Button("Refresh") { load() }.buttonStyle(.ws).disabled(demo) }
        } content: {
            Sections(selection: $tab)
            switch tab { case .connection: connection; case .tests: tests; case .usage: usage }
        }.onAppear(perform: load)
    }
    private func load() { guard !demo else { return }; interfaces = NetworkInfo.interfaces(); route = NetworkInfo.primary(); dns = NetworkInfo.dns(); wifi = NetworkInfo.wifi(); Task { await module.readPath() } }
    @ViewBuilder private var connection: some View {
        let main = interfaces.first { $0.device == route?.device }
        ReadingStrip([
            Reading("n.ip", module: "network", label: "Address", value: main.flatMap { $0.ipv4.first ?? $0.ipv6.first }, detail: main?.name, sampledAt: nil, unavailableReason: demo ? "Demo data" : "Not connected"),
            Reading("n.gw", module: "network", label: "Router", value: route?.router, sampledAt: nil, unavailableReason: demo ? "Demo data" : "None"),
            Reading("n.wifi", module: "network", label: "Wi-Fi signal", value: wifi.map { "\($0.signal) dBm" }, detail: wifi?.quality, sampledAt: nil, unavailableReason: demo ? "Demo data" : "Wi-Fi is off or not joined"),
        ])
        if let p = module.path { Block("Connection") { Row("Type", value: p.online ? p.type : "Offline"); Row("Counted as expensive", value: p.metered ? "Yes" : "No"); Row("Low Data Mode", value: p.lowData ? "On" : "Off") } }
        if let w = wifi { Block("Wi-Fi") { Row("Network", detail: w.name == nil ? "macOS shows the name only to apps with Location permission." : nil) { Text(w.name ?? "Hidden") }; Row("Channel", value: w.channel); Row("Link rate", value: "\(Int(w.rate)) Mbps"); Row("Noise", value: "\(w.noise) dBm") } }
        Block("DNS") {
            if let d = dns { Row("Servers", value: d.servers.joined(separator: ", ")); if !d.search.isEmpty { Row("Search domains", value: d.search.joined(separator: ", ")) } } else { Text("No DNS settings are active.").font(.callout).foregroundStyle(theme.inkSoft) }
            Row("Look up a name") { CommandButton("network.lookup", title: "Look up…") }
        }
        if !interfaces.isEmpty { Block("Interfaces") { ForEach(interfaces.filter { !$0.ipv4.isEmpty || $0.device == route?.device }) { i in Row(i.name, detail: i.device + (i.ipv6.first.map { " · " + $0 } ?? "")) { Text(i.ipv4.joined(separator: ", ")).textSelection(.enabled) } } } }
        Block("Local network", note: "Devices this Mac already knows", trailing: { Button("Show") { Task { do { neighbors = try await NetworkInfo.neighbors(); note = nil } catch { note = error.localizedDescription } } }.buttonStyle(.ws).disabled(demo) }) {
            if let note { Text(note).foregroundStyle(theme.danger) }
            if let n = neighbors { if n.isEmpty { Text("None yet.").foregroundStyle(theme.inkSoft) }; ForEach(n) { d in Row(d.address, detail: d.address == route?.router ? "Router" : d.device) { Text(d.hardware).font(.callout.monospaced()) } } } else { Text("Reads the address table. Nothing is scanned or sent.").font(.callout).foregroundStyle(theme.inkSoft) }
        }
    }
    @ViewBuilder private var tests: some View {
        Block("Latency") { Row("Ping a host") { CommandButton("network.ping", title: "Ping…") }; Row("Time a TCP connection", detail: "For servers that ignore ping") { CommandButton("network.connect", title: "Connect…") } }
        Block("Internet speed", trailing: { CommandButton("network.speedTest", title: "Run test…") }) {
            if module.speeds.isEmpty { EmptyNote("No tests yet", "Uses the tool built into macOS. It never runs by itself.") }
            ForEach(module.speeds, id: \.date) { s in Row(String(format: "%.0f Mbps down, %.0f Mbps up", s.down / 1e6, s.up / 1e6), detail: s.date.formatted(date: .abbreviated, time: .shortened)) { Text(s.latency.map { String(format: "%.0f ms", $0) } ?? "") } }
        }
        Block("Connection notes") { Row("Tell me when the connection drops or returns") { Toggle("Notify", isOn: .init(get: { module.notifies }, set: { module.setNotifies($0) })).labelsHidden().toggleStyle(.switch) } }
    }
    @ViewBuilder private var usage: some View {
        let days = module.ledger.days.sorted { $0.key > $1.key }, top = Double(days.map { $0.value[0] + $0.value[1] }.max() ?? 1)
        Block("Daily use", note: "Wi-Fi and Ethernet") {
            Row("Keep a daily total", detail: "Reads macOS byte counters every five minutes. No addresses or sites.") { Toggle("Record", isOn: .init(get: { module.recordsUsage }, set: { module.setRecording($0) })).labelsHidden().toggleStyle(.switch) }
            ForEach(days.prefix(14), id: \.key) { d in VStack(spacing: 2) { Row(d.key, detail: "\(Format.bytes(Int64(clamping: d.value[0]))) in, \(Format.bytes(Int64(clamping: d.value[1]))) out") { Text(Format.bytes(Int64(clamping: d.value[0] + d.value[1]))) }; Meter(Double(d.value[0] + d.value[1]) / max(top, 1)) } }
        }
        Block("By app", note: "Since each app opened", trailing: { Button(loadingApps ? "Reading…" : "Read now") { loadingApps = true; Task { do { apps = try await NetworkInfo.appUse(); note = nil } catch { note = error.localizedDescription }; loadingApps = false } }.buttonStyle(.ws).disabled(demo || loadingApps) }) {
            if let apps { ForEach(apps.prefix(20)) { a in Row(a.name) { Text("\(Format.bytes(a.received)) in, \(Format.bytes(a.sent)) out") } } } else { Text("Takes about five seconds. Counts only connections that are open now.").font(.callout).foregroundStyle(theme.inkSoft) }
        }
    }
}
