import AppKit
import CoreWLAN
import IOKit
import IOKit.ps
import IOKit.usb
import Network
import WSCore

/// Listens only for what enabled workflows need, and only while triggers are switched on.
@MainActor
final class TriggerCenter {
    let scope = ModuleScope()
    var workflows: () -> [Workflow] = { [] }
    var fire: (Workflow, TriggerEvent?) -> Void = { _, _ in }
    var now: () -> Date = { .now }
    /// False in tests and demos: no power, USB, display or network observers.
    let live: Bool, apps: NotificationCenter
    /// A workflow that changes its own trigger, such as writing to the watched folder, cannot spin.
    var cooldown: TimeInterval = 5
    private var lastFire: [String: Date] = [:]
    private var started = Date.now
    private var timer: UUID? = nil
    private var power: (percent: Int?, charger: Bool?) = (nil, nil)
    private var displays = 0
    private var online: Bool? = nil
    private var ssid: String? = nil
    init(live: Bool, apps: NotificationCenter) { self.live = live; self.apps = apps }

    var isRunning: Bool { scope.activeCount > 0 }
    func stop() { scope.releaseAll(); timer = nil; online = nil }

    func start() {
        stop(); started = now()
        let on = workflows().filter { $0.isEnabled && $0.trigger.isBackground }.map(\.trigger)
        func any(_ test: (Trigger) -> Bool) -> Bool { on.contains(where: test) }
        if any({ if case .appLaunch = $0 { true } else { false } }) { app(NSWorkspace.didLaunchApplicationNotification) { .appLaunched($0) } }
        if any({ if case .appQuit = $0 { true } else { false } }) { app(NSWorkspace.didTerminateApplicationNotification) { .appQuit($0) } }
        for case .folder(let p) in Set(on) where !p.isEmpty { watch(p) }
        if any({ $0.nextFire(after: .now, last: nil) != nil }) { arm(); scope.observe(NSWorkspace.didWakeNotification, center: apps) { [weak self] _ in self?.arm() } }
        guard live else { return }
        if any({ switch $0 { case .batteryBelow, .charger: true; default: false } }) { watchPower() }
        if any({ if case .device = $0 { true } else { false } }) { watchUSB() }
        if any({ if case .display = $0 { true } else { false } }) {
            displays = NSScreen.screens.count
            scope.observe(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in self?.screens(NSScreen.screens.count) }
        }
        if any({ switch $0 { case .network, .wifi: true; default: false } }) { watchNetwork() }
    }

    func handle(_ e: TriggerEvent) { for w in workflows() where w.isEnabled && w.trigger.matches(e) { launch(w, e) } }
    private func launch(_ w: Workflow, _ e: TriggerEvent?) {
        if let last = lastFire[w.id], now().timeIntervalSince(last) < cooldown { return }
        lastFire[w.id] = now(); fire(w, e)
    }

    // MARK: Sources
    private func app(_ n: Notification.Name, _ make: @escaping (String) -> TriggerEvent) {
        scope.observe(n, center: apps) { [weak self] note in
            guard let id = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier ?? note.userInfo?["bundleID"] as? String else { return }
            self?.handle(make(id))
        }
    }
    /// One timer for the nearest due time. No polling.
    private func arm() {
        scope.release(timer); timer = nil
        let t = now(), timed = workflows().filter(\.isEnabled)
        let due = timed.compactMap { w in w.trigger.nextFire(after: t, last: lastFire[w.id] ?? started).map { (w, $0) } }
        guard let next = due.map(\.1).min() else { return }
        let ready = due.filter { $0.1.timeIntervalSince(next) < 1 }.map(\.0.id)
        let clock = Timer(timeInterval: max(next.timeIntervalSince(t), 0.05), repeats: false) { [weak self] _ in MainActor.assumeIsolated {
            guard let self else { return }
            // After sleep the timer may be late. Fire only what is still enabled.
            for w in self.workflows() where w.isEnabled && ready.contains(w.id) { self.launch(w, nil) }
            self.arm()
        } }
        clock.tolerance = 1; RunLoop.main.add(clock, forMode: .common)
        timer = scope.hold { clock.invalidate() }
    }
    private func watch(_ path: String) {
        let fd = open(path, O_EVTONLY); guard fd >= 0 else { return }
        func list() -> Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).filter { !$0.hasPrefix(".") } }
        var known = list(), pending: DispatchWorkItem?
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in
            pending?.cancel()
            let settle = DispatchWorkItem { MainActor.assumeIsolated {
                let fresh = list(), added = fresh.subtracting(known).sorted(); known = fresh
                if !added.isEmpty { self?.handle(.folder(path, added: added)) }
            } }
            pending = settle; DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: settle)
        }
        src.setCancelHandler { close(fd) }
        src.resume(); scope.hold { pending?.cancel(); src.cancel() }
    }
    private func watchPower() {
        power = Facts.power()
        guard let src = IOPSNotificationCreateRunLoopSource({ ctx in
            let me = Unmanaged<TriggerCenter>.fromOpaque(ctx!).takeUnretainedValue()
            MainActor.assumeIsolated { me.powerChanged(Facts.power()) }
        }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue() else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
        scope.hold { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .defaultMode) }
    }
    func powerChanged(_ p: (percent: Int?, charger: Bool?)) {
        let old = power; power = p
        if let a = old.charger, let b = p.charger, a != b { handle(.charger(b)) }
        if let a = old.percent, let b = p.percent, a != b { handle(.battery(from: a, to: b)) }
    }
    func screens(_ n: Int) { let old = displays; displays = n; if old != n { handle(.displays(from: old, to: n)) } }
    private func watchNetwork() {
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] p in
            let up = p.status == .satisfied, wifi = p.usesInterfaceType(.wifi)
            Task { @MainActor in self?.networkChanged(up, wifi: wifi, ssid: wifi ? CWWiFiClient.shared().interface()?.ssid() : nil) }
        }
        m.start(queue: .global(qos: .utility)); scope.hold { m.cancel() }
    }
    /// The first report is the starting state, not a change.
    private var onWiFi = false
    func networkChanged(_ up: Bool, wifi: Bool, ssid name: String?) {
        defer { online = up; onWiFi = wifi; ssid = name }
        guard let old = online else { return }
        if old != up { handle(.network(up, wifi: wifi)) }
        if wifi, !onWiFi || name != ssid { handle(.wifiJoined(name)) }
    }
    private func watchUSB() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        IONotificationPortSetDispatchQueue(port, .main)
        let me = Unmanaged.passUnretained(self).toOpaque()
        var its: [io_iterator_t] = [0, 0]
        IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, IOServiceMatching("IOUSBHostDevice"), { ctx, it in
            let me = Unmanaged<TriggerCenter>.fromOpaque(ctx!).takeUnretainedValue()
            MainActor.assumeIsolated { TriggerCenter.names(it).forEach { me.handle(.device($0, true)) } }
        }, me, &its[0])
        IOServiceAddMatchingNotification(port, kIOTerminatedNotification, IOServiceMatching("IOUSBHostDevice"), { ctx, it in
            let me = Unmanaged<TriggerCenter>.fromOpaque(ctx!).takeUnretainedValue()
            MainActor.assumeIsolated { TriggerCenter.names(it).forEach { me.handle(.device($0, false)) } }
        }, me, &its[1])
        // Draining arms the notification. Devices already present are not events.
        its.forEach { _ = Self.names($0) }
        let held = its
        scope.hold { held.forEach { IOObjectRelease($0) }; IONotificationPortDestroy(port) }
    }
    nonisolated static func names(_ it: io_iterator_t) -> [String] {
        var out: [String] = []
        while case let s = IOIteratorNext(it), s != 0 {
            out.append(IORegistryEntryCreateCFProperty(s, "USB Product Name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String ?? "USB device")
            IOObjectRelease(s)
        }
        return out
    }
}
