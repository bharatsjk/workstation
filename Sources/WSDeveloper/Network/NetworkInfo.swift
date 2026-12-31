import CoreWLAN
import Foundation
import Network
import SystemConfiguration
import WSCore

struct NetInterface: Identifiable, Hashable, Sendable { var id: String { device }; let device: String, name: String, ipv4: [String], ipv6: [String], isUp: Bool, received: UInt64, sent: UInt64 }

enum NetworkInfo {
    // MARK: Addresses
    static func interfaces() -> [NetInterface] {
        var names: [String: String] = [:]
        for i in (SCNetworkInterfaceCopyAll() as? [SCNetworkInterface]) ?? [] { if let b = SCNetworkInterfaceGetBSDName(i) as String? { names[b] = SCNetworkInterfaceGetLocalizedDisplayName(i) as String? } }
        var head: UnsafeMutablePointer<ifaddrs>?; guard getifaddrs(&head) == 0 else { return [] }; defer { freeifaddrs(head) }
        var v4: [String: [String]] = [:], v6: [String: [String]] = [:], flags: [String: UInt32] = [:]
        for p in sequence(first: head, next: { $0?.pointee.ifa_next }) { guard let a = p?.pointee else { break }
            let n = String(cString: a.ifa_name); flags[n] = a.ifa_flags
            guard let sa = a.ifa_addr, [AF_INET, AF_INET6].contains(Int32(sa.pointee.sa_family)) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let s = String(cString: host); if Int32(sa.pointee.sa_family) == AF_INET { v4[n, default: []].append(s) } else { v6[n, default: []].append(s.split(separator: "%").first.map(String.init) ?? s) }
        }
        let count = counters()
        return flags.keys.filter { v4[$0] != nil || v6[$0] != nil }.sorted().map { n in
            NetInterface(device: n, name: names[n] ?? (n.hasPrefix("lo") ? "Loopback" : n.hasPrefix("utun") ? "Tunnel" : n.hasPrefix("awdl") || n.hasPrefix("llw") ? "Apple Wireless Direct" : n.hasPrefix("bridge") ? "Bridge" : n), ipv4: v4[n] ?? [], ipv6: v6[n] ?? [], isUp: flags[n]! & UInt32(IFF_UP) != 0, received: count[n]?.0 ?? 0, sent: count[n]?.1 ?? 0)
        }
    }
    /// 64-bit byte counters since startup, by device.
    static func counters() -> [String: (UInt64, UInt64)] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0], len = 0
        guard sysctl(&mib, 6, nil, &len, nil, 0) == 0, len > 0 else { return [:] }
        var buf = [UInt8](repeating: 0, count: len); guard sysctl(&mib, 6, &buf, &len, nil, 0) == 0 else { return [:] }
        var out: [String: (UInt64, UInt64)] = [:], o = 0
        buf.withUnsafeBytes { p in
            while o + MemoryLayout<if_msghdr>.size <= len {
                let h = p.loadUnaligned(fromByteOffset: o, as: if_msghdr.self); guard h.ifm_msglen > 0 else { break }
                if Int32(h.ifm_type) == RTM_IFINFO2, o + MemoryLayout<if_msghdr2>.size <= len {
                    let m = p.loadUnaligned(fromByteOffset: o, as: if_msghdr2.self); var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(UInt32(m.ifm_index), &name) != nil { out[String(cString: name)] = (m.ifm_data.ifi_ibytes, m.ifm_data.ifi_obytes) }
                }
                o += Int(h.ifm_msglen)
            }
        }
        return out
    }
    private static func state(_ key: String) -> [String: Any]? { SCDynamicStoreCopyValue(SCDynamicStoreCreate(nil, "Workstation" as CFString, nil, nil), key as CFString) as? [String: Any] }
    struct Route: Sendable, Equatable { let device: String, router: String? }
    static func primary() -> Route? { (state("State:/Network/Global/IPv4") ?? state("State:/Network/Global/IPv6")).flatMap { s in (s["PrimaryInterface"] as? String).map { Route(device: $0, router: s["Router"] as? String) } } }
    struct DNS: Sendable, Equatable { let servers: [String], search: [String], domain: String? }
    static func dns() -> DNS? { state("State:/Network/Global/DNS").map { DNS(servers: $0["ServerAddresses"] as? [String] ?? [], search: $0["SearchDomains"] as? [String] ?? [], domain: $0["DomainName"] as? String) } }

    static func validHost(_ s: String) throws -> String {
        let h = s.trimmingCharacters(in: .whitespaces)
        guard h.wholeMatch(of: #/[A-Za-z0-9](?:[A-Za-z0-9._:-]{0,252})|::1/#) != nil else { throw Problem("Enter a host name or an IP address") }; return h
    }
    static func resolve(_ host: String) async throws -> [String] {
        let h = try validHost(host)
        return try await Task.detached {
            var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?; hints.ai_socktype = SOCK_STREAM
            let e = getaddrinfo(h, nil, &hints, &list); guard e == 0 else { throw Problem("\(h) could not be found: \(String(cString: gai_strerror(e)))") }; defer { freeaddrinfo(list) }
            var out: [String] = []
            for p in sequence(first: list, next: { $0?.pointee.ai_next }) { guard let a = p?.pointee else { break }; var b = [CChar](repeating: 0, count: Int(NI_MAXHOST)); if getnameinfo(a.ai_addr, a.ai_addrlen, &b, socklen_t(b.count), nil, 0, NI_NUMERICHOST) == 0 { let s = String(cString: b); if !out.contains(s) { out.append(s) } } }
            return out
        }.value
    }

    // MARK: Latency
    struct Ping: Equatable, Sendable { let sent: Int, received: Int, times: [Double]
        var loss: Double { sent == 0 ? 0 : Double(sent - received) / Double(sent) }
        var average: Double? { times.isEmpty ? nil : times.reduce(0, +) / Double(times.count) }
        /// Mean difference between neighbours.
        var jitter: Double? { times.count < 2 ? nil : zip(times, times.dropFirst()).map { abs($0 - $1) }.reduce(0, +) / Double(times.count - 1) }
    }
    static func parsePing(_ out: String) -> Ping? {
        guard let m = out.firstMatch(of: #/(\d+) packets transmitted, (\d+) packets received/#), let s = Int(m.1), let r = Int(m.2) else { return nil }
        return Ping(sent: s, received: r, times: out.matches(of: #/time=([\d.]+) ms/#).compactMap { Double($0.1) })
    }
    static func ping(_ host: String, count: Int = 5) async throws -> Ping {
        let h = try validHost(host), o = try await Tool.run(h.contains(":") ? "/sbin/ping6" : "/sbin/ping", ["-n", "-c", "\(min(max(count, 1), 20))", "-i", "0.2", h], timeout: 15)
        guard let p = parsePing(o.out) else { throw Problem(o.err.contains("resolve") || o.err.contains("nodename") ? "\(h) could not be found" : "\(h) did not answer") }; return p
    }
    /// For hosts that ignore ping. Seconds to open a TCP connection.
    static func connectTime(_ host: String, port: Int) async throws -> Double {
        let h = try validHost(host); guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)), port > 0 else { throw Problem("That is not a port") }
        let c = NWConnection(host: .init(h), port: p, using: .tcp), start = ContinuousClock.now, once = Once()
        defer { c.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
                c.stateUpdateHandler = { s in switch s {
                    case .ready: once.run { k.resume() }
                    case .failed, .waiting: once.run { k.resume(throwing: Problem("\(h) refused the connection on port \(port)")) }
                    case .cancelled: once.run { k.resume(throwing: CancellationError()) }
                    default: break } }
                c.start(queue: .global()); DispatchQueue.global().asyncAfter(deadline: .now() + 5) { once.run { k.resume(throwing: Problem("\(h) did not answer within 5 seconds")) } }
            }
        } onCancel: { c.cancel() }
        let d = start.duration(to: .now).components; return Double(d.seconds) + Double(d.attoseconds) / 1e18
    }

    // MARK: Wi-Fi
    struct WiFi: Sendable, Equatable { let name: String?, signal: Int, noise: Int, rate: Double, channel: String?
        var quality: String { signal >= -55 ? "Excellent" : signal >= -67 ? "Good" : signal >= -75 ? "Fair" : "Weak" } }
    static func wifi() -> WiFi? {
        guard let i = CWWiFiClient.shared().interface(), i.powerOn(), i.rssiValue() != 0 else { return nil }
        let band = i.wlanChannel().map { c -> String in let b = switch c.channelBand { case .band2GHz: "2.4 GHz"; case .band5GHz: "5 GHz"; case .band6GHz: "6 GHz"; default: "unknown band" }; return "\(c.channelNumber), \(b)" }
        return WiFi(name: i.ssid(), signal: i.rssiValue(), noise: i.noiseMeasurement(), rate: i.transmitRate(), channel: band)
    }

    // MARK: On-demand tools
    struct Speed: Codable, Sendable, Equatable { let down: Double, up: Double, latency: Double?, responsiveness: Double?, date: Date }
    static func parseSpeed(_ json: String, date: Date = .now) throws -> Speed {
        guard let o = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any], let d = o["dl_throughput"] as? Double, let u = o["ul_throughput"] as? Double else { throw Problem("The speed test did not finish") }
        return Speed(down: d, up: u, latency: o["base_rtt"] as? Double, responsiveness: o["responsiveness"] as? Double, date: date)
    }
    static func speedTest() async throws -> Speed { try parseSpeed(try await Tool.run("/usr/bin/networkQuality", ["-c"], timeout: 60).out) }

    struct AppUse: Identifiable, Hashable, Sendable { var id: String { name }; let name: String, received: Int64, sent: Int64 }
    /// Sums processes with the same name. Lines look like `Safari.512,1200,340,`.
    static func parseNettop(_ out: String) -> [AppUse] {
        var t: [String: (Int64, Int64)] = [:]
        for l in out.split(separator: "\n") { let f = l.split(separator: ",", omittingEmptySubsequences: false); guard f.count >= 3, let r = Int64(f[1]), let s = Int64(f[2]), let dot = f[0].lastIndex(of: ".") else { continue }; let n = String(f[0][..<dot]); t[n] = ((t[n]?.0 ?? 0) + r, (t[n]?.1 ?? 0) + s) }
        return t.map { AppUse(name: $0.key, received: $0.value.0, sent: $0.value.1) }.filter { $0.received + $0.sent > 0 }.sorted { $0.received + $0.sent > $1.received + $1.sent }
    }
    static func appUse() async throws -> [AppUse] { parseNettop(try await Tool.run("/usr/bin/nettop", ["-P", "-L", "1", "-x", "-J", "bytes_in,bytes_out"], timeout: 20).out) }

    struct Neighbor: Identifiable, Hashable, Sendable { var id: String { address + device }; let address: String, hardware: String, device: String }
    static func parseARP(_ out: String) -> [Neighbor] {
        out.split(separator: "\n").compactMap { l in
            guard let m = l.firstMatch(of: #/\(([\d.]+)\) at ([0-9a-f:]+) on (\w+)/#), m.2 != "ff:ff:ff:ff:ff:ff", let first = m.1.split(separator: ".").first.flatMap({ Int($0) }), first < 224 else { return nil }
            return Neighbor(address: String(m.1), hardware: m.2.split(separator: ":").map { $0.count == 1 ? "0" + $0 : String($0) }.joined(separator: ":"), device: String(m.3))
        }
    }
    /// Devices this Mac has already spoken to. Sends nothing.
    static func neighbors() async throws -> [Neighbor] { parseARP(try await Tool.run("/usr/sbin/arp", ["-an"], timeout: 5).out) }
}
final class Once: @unchecked Sendable { private let l = NSLock(); private var done = false; func run(_ f: () -> Void) { let go = l.withLock { () -> Bool in defer { done = true }; return !done }; if go { f() } } }

/// Turns ever-growing counters into bytes per day. A counter that shrinks means the Mac restarted.
struct UsageLedger: Codable, Equatable {
    var last: [String: [UInt64]] = [:]
    var days: [String: [UInt64]] = [:]
    static func day(_ d: Date) -> String { let c = Calendar.current.dateComponents([.year, .month, .day], from: d); return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!) }
    mutating func record(_ counters: [String: (UInt64, UInt64)], at now: Date) {
        var add: (UInt64, UInt64) = (0, 0)
        for (n, c) in counters where n.hasPrefix("en") {
            // The first sight of an interface is a baseline, not usage.
            if let l = last[n] { add.0 += c.0 >= l[0] ? c.0 - l[0] : c.0; add.1 += c.1 >= l[1] ? c.1 - l[1] : c.1 }
            last[n] = [c.0, c.1]
        }
        let k = Self.day(now), old = days[k] ?? [0, 0]; days[k] = [old[0] + add.0, old[1] + add.1]
        if days.count > 90 { for d in days.keys.sorted().prefix(days.count - 90) { days[d] = nil } }
    }
}
