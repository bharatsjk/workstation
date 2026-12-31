import AppKit
import Darwin
import Foundation
import IOKit
import IOKit.ps
import Metal
import WSCore

// Read-only access to public kernel and IORegistry counters.

enum Sysctl {
    static func int(_ name: String) -> Int64? {
        var v: Int64 = 0, n = MemoryLayout<Int64>.size
        guard sysctlbyname(name, &v, &n, nil, 0) == 0 else { return nil }
        return n == 4 ? Int64(Int32(truncatingIfNeeded: v)) : v
    }
    static func string(_ name: String) -> String? {
        var n = 0
        guard sysctlbyname(name, nil, &n, nil, 0) == 0, n > 0 else { return nil }
        var b = [CChar](repeating: 0, count: n)
        return sysctlbyname(name, &b, &n, nil, 0) == 0 ? String(cString: b) : nil
    }
}

enum Registry {
    /// Properties of every service of a class. Reads only.
    static func all(_ className: String, _ keys: [String]) -> [[String: Any]] {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        var out: [[String: Any]] = []
        while case let s = IOIteratorNext(it), s != 0 { out.append(read(s, keys)); IOObjectRelease(s) }
        return out
    }
    static func read(_ service: io_service_t, _ keys: [String]) -> [String: Any] {
        keys.reduce(into: [:]) { d, k in d[k] = IORegistryEntryCreateCFProperty(service, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() }
    }
}

public struct ByteCounters: Equatable, Sendable { public var incoming: UInt64, outgoing: UInt64 }

public struct MemoryBreakdown: Equatable, Sendable {
    public var total: UInt64, app: UInt64, wired: UInt64, compressed: UInt64, cached: UInt64
    public var used: UInt64 { app + wired + compressed }
}
public enum MemoryPressure: Int, Sendable, Codable { case normal = 1, warning = 2, critical = 4
    public var word: String { switch self { case .normal: "Normal"; case .warning: "High"; case .critical: "Critical" } }
}
extension ProcessInfo.ThermalState {
    var word: String { switch self { case .nominal: "Normal"; case .fair: "Warm"; case .serious: "Hot, slowing down"; case .critical: "Critical"; @unknown default: "Unknown" } }
}

/// One set of raw counters. Rates need two of these.
public struct RawSample: Sendable {
    public var date = Date.now
    /// user, system, idle, nice per logical core. These wrap.
    public var ticks: [[UInt32]] = []
    public var memory: MemoryBreakdown?, pressure: MemoryPressure?, pressureFraction: Double?
    public var swapUsed: UInt64?, swapTotal: UInt64?
    public var net: ByteCounters?, disk: ByteCounters?
    public var gpu: Double?, thermal: ProcessInfo.ThermalState = .nominal
}

public struct SystemSample: Sendable {
    public var date: Date, raw: RawSample
    public var cpu: Double?, cores: [Double]
    /// Bytes per second.
    public var down: Double?, up: Double?, read: Double?, write: Double?
    public init(_ previous: RawSample?, _ now: RawSample) {
        date = now.date; raw = now; cores = []
        guard let p = previous, now.date > p.date else { return }
        cores = Self.usage(p.ticks, now.ticks)
        cpu = cores.isEmpty ? nil : cores.reduce(0, +) / Double(cores.count)
        let dt = now.date.timeIntervalSince(p.date)
        // A counter that went backwards means a device left. Skip that interval.
        func rate(_ a: UInt64?, _ b: UInt64?) -> Double? { if let a, let b, b >= a { Double(b - a) / dt } else { nil } }
        down = rate(p.net?.incoming, now.net?.incoming); up = rate(p.net?.outgoing, now.net?.outgoing)
        read = rate(p.disk?.incoming, now.disk?.incoming); write = rate(p.disk?.outgoing, now.disk?.outgoing)
    }
    static func usage(_ a: [[UInt32]], _ b: [[UInt32]]) -> [Double] {
        guard a.count == b.count else { return [] }
        return zip(a, b).map { x, y in
            let d = zip(x, y).map { Double($1 &- $0) }, total = d.reduce(0, +)
            return total > 0 ? 1 - d[Int(CPU_STATE_IDLE)] / total : 0
        }
    }
}

public struct RawProcess: Sendable, Equatable {
    public var pid: Int32, parent: Int32 = 0, uid: UInt32, path: String, started: Date
    public var cpuTime: Double, memory: UInt64, energy: Double = 0
    public var name: String { (path as NSString).lastPathComponent }
}

public struct ProcessSample: Identifiable, Sendable, Equatable {
    public enum Kind: String, Sendable { case app = "App", background = "Background", system = "macOS" }
    public var id: Int32 { pid }
    public var pid: Int32, name: String, path: String
    /// Fraction of one core, so 2.0 means two full cores. Nil until a second reading exists.
    public var cpu: Double?
    /// Physical footprint in bytes.
    public var memory: UInt64
    /// Estimated by macOS.
    public var watts: Double?
    public var kind: Kind, started: Date
}

public enum ProcessRank: String, CaseIterable, Sendable { case cpu = "CPU", memory = "Memory", energy = "Energy" }

extension ProcessSample {
    static func derive(_ previous: [Int32: RawProcess], _ now: [RawProcess], elapsed: Double, apps: [Int32: String]) -> [ProcessSample] {
        now.map { p in
            // Same pid with a different start time is a different process.
            let old = previous[p.pid].flatMap { abs($0.started.timeIntervalSince(p.started)) < 0.01 ? $0 : nil }
            let ok = elapsed > 0 && old != nil
            return ProcessSample(pid: p.pid, name: apps[p.pid] ?? p.name, path: p.path,
                                 cpu: ok ? max(0, p.cpuTime - old!.cpuTime) / elapsed : nil, memory: p.memory,
                                 watts: ok && p.energy >= old!.energy ? (p.energy - old!.energy) / elapsed : nil,
                                 kind: apps[p.pid] != nil ? .app : ProcessGuard.isSystem(path: p.path) ? .system : .background, started: p.started)
        }
    }
    static func ranked(_ list: [ProcessSample], by rank: ProcessRank) -> [ProcessSample] {
        list.sorted { a, b in
            switch rank {
            case .cpu: (a.cpu ?? 0, a.memory) > (b.cpu ?? 0, b.memory)
            case .memory: a.memory > b.memory
            case .energy: (a.watts ?? 0, a.memory) > (b.watts ?? 0, b.memory)
            }
        }
    }
}

/// Decides what may be quit. Refuses anything macOS depends on.
enum ProcessGuard {
    static func isSystem(path: String) -> Bool {
        if path.hasPrefix("/System/Applications/") { return false }
        return path.isEmpty || ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/"].contains { path.hasPrefix($0) }
    }
    static func refusal(_ p: RawProcess, me: UInt32 = getuid(), own: Int32 = getpid()) -> String? {
        if p.pid <= 1 { return "This is part of macOS." }
        if p.pid == own { return "This is Workstation. Use Quit instead." }
        if p.uid != me { return "\(p.name) belongs to another user or to macOS." }
        if isSystem(path: p.path) { return "\(p.name) is part of macOS. Stopping it could end your session." }
        return nil
    }
}

public struct HardwareFact: Identifiable, Equatable, Sendable { public var id: String { label }; public let label: String, value: String?, note: String? }

protocol SystemSource: Sendable {
    /// "P" or "E" per logical core, empty when unknown.
    var clusters: [Character] { get }
    func read() -> RawSample
    func processes() -> [RawProcess]
    func process(_ pid: Int32) -> RawProcess?
    func signal(_ p: RawProcess, force: Bool) throws
    func hardware() -> [HardwareFact]
    func onBattery() -> Bool
}

struct LiveSource: SystemSource {
    let clusters: [Character] = {
        var it: io_iterator_t = 0, found: [Int: Character] = [:]
        let root = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        guard root != 0 else { return [] }
        defer { IOObjectRelease(root) }
        guard IORegistryEntryGetChildIterator(root, "IODeviceTree", &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        while case let s = IOIteratorNext(it), s != 0 {
            let p = Registry.read(s, ["logical-cpu-id", "cluster-type"]); IOObjectRelease(s)
            let kind = (p["cluster-type"] as? Data).flatMap { String(decoding: $0, as: UTF8.self).first }
            if let i = (p["logical-cpu-id"] as? NSNumber)?.intValue, let kind { found[i] = kind }
        }
        return (0..<found.count).compactMap { found[$0] }
    }()

    func read() -> RawSample {
        var s = RawSample()
        s.ticks = Self.ticks(); s.memory = Self.memory()
        s.pressure = Sysctl.int("kern.memorystatus_vm_pressure_level").flatMap { MemoryPressure(rawValue: Int($0)) }
        s.pressureFraction = Sysctl.int("kern.memorystatus_level").map { 1 - Double($0) / 100 }
        var swap = xsw_usage(), n = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &n, nil, 0) == 0 { s.swapUsed = swap.xsu_used; s.swapTotal = swap.xsu_total }
        s.net = Self.network(); s.disk = Self.disk()
        s.gpu = Registry.all("IOAccelerator", ["PerformanceStatistics"]).lazy
            .compactMap { ($0["PerformanceStatistics"] as? [String: Any])?["Device Utilization %"] as? NSNumber }.first.map { $0.doubleValue / 100 }
        s.thermal = ProcessInfo.processInfo.thermalState
        return s
    }
    private static func ticks() -> [[UInt32]] {
        var cpus: natural_t = 0, info: processor_info_array_t?, count: mach_msg_type_number_t = 0
        let host = mach_host_self(); defer { mach_port_deallocate(mach_task_self_, host) }
        guard host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &cpus, &info, &count) == KERN_SUCCESS, let info else { return [] }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(count) * vm_size_t(MemoryLayout<integer_t>.stride)) }
        let states = Int(CPU_STATE_MAX)
        return (0..<Int(cpus)).map { c in (0..<states).map { UInt32(bitPattern: info[c * states + $0]) } }
    }
    private static func memory() -> MemoryBreakdown? {
        var v = vm_statistics64(), n = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let host = mach_host_self(); defer { mach_port_deallocate(mach_task_self_, host) }
        let ok = withUnsafeMutablePointer(to: &v) { p in p.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics64(host, HOST_VM_INFO64, $0, &n) } }
        guard ok == KERN_SUCCESS, let total = Sysctl.int("hw.memsize") else { return nil }
        let page = UInt64(vm_kernel_page_size)
        func b(_ x: natural_t) -> UInt64 { UInt64(x) * page }
        let app = b(v.internal_page_count) - min(b(v.internal_page_count), b(v.purgeable_count))
        return .init(total: UInt64(total), app: app, wired: b(v.wire_count), compressed: b(v.compressor_page_count), cached: b(v.external_page_count) + b(v.purgeable_count))
    }
    /// 64-bit interface counters for physical links. VPN and loopback traffic would count twice.
    private static func network() -> ByteCounters? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0], n = 0
        guard sysctl(&mib, 6, nil, &n, nil, 0) == 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: n)
        guard sysctl(&mib, 6, &buf, &n, nil, 0) == 0 else { return nil }
        var out = ByteCounters(incoming: 0, outgoing: 0)
        buf.withUnsafeBytes { p in
            var at = 0
            while at + MemoryLayout<if_msghdr>.size <= n {
                let h = p.loadUnaligned(fromByteOffset: at, as: if_msghdr.self)
                guard h.ifm_msglen > 0 else { break }
                if Int32(h.ifm_type) == RTM_IFINFO2, at + MemoryLayout<if_msghdr2>.size <= n {
                    let m = p.loadUnaligned(fromByteOffset: at, as: if_msghdr2.self)
                    var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(UInt32(m.ifm_index), &name) != nil, String(cString: name).hasPrefix("en") {
                        out.incoming += m.ifm_data.ifi_ibytes; out.outgoing += m.ifm_data.ifi_obytes
                    }
                }
                at += Int(h.ifm_msglen)
            }
        }
        return out
    }
    private static func disk() -> ByteCounters? {
        let all = Registry.all("IOBlockStorageDriver", ["Statistics"]).compactMap { $0["Statistics"] as? [String: Any] }
        guard !all.isEmpty else { return nil }
        func sum(_ k: String) -> UInt64 { all.reduce(0) { $0 + (($1[k] as? NSNumber)?.uint64Value ?? 0) } }
        return .init(incoming: sum("Bytes (Read)"), outgoing: sum("Bytes (Write)"))
    }

    private static let timebase: Double = { var t = mach_timebase_info(); mach_timebase_info(&t); return Double(t.numer) / Double(t.denom) / 1e9 }()
    /// Processes of the signed-in user. macOS does not reveal the others without administrator rights.
    func processes() -> [RawProcess] {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        return n > 0 ? pids.prefix(Int(n)).compactMap(process) : []
    }
    func process(_ pid: Int32) -> RawProcess? {
        var u = rusage_info_v6(), b = proc_bsdinfo()
        let ok = withUnsafeMutablePointer(to: &u) { p in p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) } }
        guard ok == 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &b, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { return nil }
        var path = [CChar](repeating: 0, count: 4096)
        proc_pidpath(pid, &path, UInt32(path.count))
        return RawProcess(pid: pid, parent: Int32(b.pbi_ppid), uid: b.pbi_uid, path: String(cString: path),
                          started: Date(timeIntervalSince1970: Double(b.pbi_start_tvsec) + Double(b.pbi_start_tvusec) / 1e6),
                          cpuTime: Double(u.ri_user_time + u.ri_system_time) * Self.timebase, memory: u.ri_phys_footprint, energy: Double(u.ri_energy_nj) / 1e9)
    }
    func signal(_ p: RawProcess, force: Bool) throws {
        if let app = NSRunningApplication(processIdentifier: p.pid) {
            guard force ? app.forceTerminate() : app.terminate() else { throw Problem("\(p.name) did not accept the request") }
        } else if kill(p.pid, force ? SIGKILL : SIGTERM) != 0 { throw Problem("\(p.name): \(String(cString: strerror(errno)))") }
    }
    func onBattery() -> Bool {
        (IOPSGetProvidingPowerSourceType(IOPSCopyPowerSourcesInfo().takeRetainedValue()).takeUnretainedValue() as String) == kIOPMBatteryPowerKey
    }
    func hardware() -> [HardwareFact] {
        let model = Sysctl.string("hw.model"), p = Sysctl.int("hw.perflevel0.physicalcpu"), e = Sysctl.int("hw.perflevel1.physicalcpu")
        let gpu = MTLCreateSystemDefaultDevice(), v = ProcessInfo.processInfo.operatingSystemVersionString
        let disk = try? URL(filePath: "/").resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        return [
            .init(label: "Model", value: model, note: nil),
            .init(label: "Chip", value: Sysctl.string("machdep.cpu.brand_string"), note: nil),
            .init(label: "CPU cores", value: Sysctl.int("hw.physicalcpu").map(String.init), note: p.flatMap { p in e.map { "\(p) performance, \($0) efficiency" } }),
            .init(label: "Graphics", value: gpu?.name, note: gpu.map { "Metal, up to \(Format.memory($0.recommendedMaxWorkingSetSize)) recommended for graphics" }),
            .init(label: "Unified memory", value: Sysctl.int("hw.memsize").map { Format.memory(UInt64($0)) }, note: nil),
            .init(label: "Startup disk", value: disk?.volumeTotalCapacity.map { Format.bytes(Int64($0)) }, note: disk?.volumeAvailableCapacityForImportantUsage.map { "\(Format.bytes($0)) available" }),
            .init(label: "macOS", value: v.replacingOccurrences(of: "Version ", with: ""), note: nil),
            .init(label: "Running since", value: Date.now.addingTimeInterval(-ProcessInfo.processInfo.systemUptime).formatted(date: .abbreviated, time: .shortened), note: "Time asleep is not counted"),
        ]
    }
}

/// Fixed, repeatable data for tests and demonstrations. Never used in a normal run.
final class SimulatedSource: SystemSource, @unchecked Sendable {
    private let lock = NSLock(); private var step = 0, gone: Set<Int32> = []
    private(set) var signals: [(Int32, Bool)] = []
    var battery = false
    private let began = Date.now.addingTimeInterval(-60)
    let clusters = Array("EEEEEEPPPP")
    private static let start = Date(timeIntervalSince1970: 1_798_000_000)
    func read() -> RawSample {
        let n = lock.withLock { step += 1; return step }
        var s = RawSample(date: began.addingTimeInterval(Double(n) * 2))
        s.ticks = (0..<10).map { c in let busy = UInt32(n * (c < 6 ? 60 : 18) + Int(20 * sin(Double(n + c) / 3))); return [busy, UInt32(n * 8), UInt32(n * 200) - busy, 0] }
        s.memory = .init(total: 16 << 30, app: 6_200 << 20, wired: 2_300 << 20, compressed: 2_100 << 20, cached: 4_100 << 20)
        s.pressure = .normal; s.pressureFraction = 0.38 + 0.05 * sin(Double(n) / 5); s.swapUsed = 1_200 << 20; s.swapTotal = 2 << 30
        s.net = .init(incoming: UInt64(n) * 2_400_000, outgoing: UInt64(n) * 210_000); s.disk = .init(incoming: UInt64(n) * 18_000_000, outgoing: UInt64(n) * 6_500_000)
        s.gpu = 0.22
        return s
    }
    func processes() -> [RawProcess] {
        let (n, hidden) = lock.withLock { (step, gone) }
        let base: [(Int32, String, Double, UInt64)] = [
            (501, "/Applications/Example Editor.app/Contents/MacOS/Example Editor", 0.62, 1_900), (502, "/Applications/Example Browser.app/Contents/MacOS/Example Browser", 0.31, 2_400),
            (503, "/usr/local/bin/model-server", 0.12, 3_800), (504, "/Applications/Example Music.app/Contents/MacOS/Example Music", 0.04, 310),
            (505, "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder", 0.02, 180), (506, "/usr/local/bin/file-watcher", 0.01, 42)]
        return base.filter { !hidden.contains($0.0) }.map { .init(pid: $0.0, uid: getuid(), path: $0.1, started: Self.start, cpuTime: $0.2 * Double(n) * 2, memory: $0.3 << 20, energy: $0.2 * Double(n) * 3) }
    }
    func process(_ pid: Int32) -> RawProcess? { processes().first { $0.pid == pid } }
    func signal(_ p: RawProcess, force: Bool) { lock.withLock { signals.append((p.pid, force)); gone.insert(p.pid) } }
    func hardware() -> [HardwareFact] { [.init(label: "Model", value: "Demonstration Mac", note: nil), .init(label: "CPU cores", value: "10", note: "4 performance, 6 efficiency"), .init(label: "Unified memory", value: "16 GB", note: nil)] }
    func onBattery() -> Bool { battery }
}
