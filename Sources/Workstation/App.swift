import AppKit
import Carbon.HIToolbox
import SwiftUI
import UserNotifications
import WSCore
import WSFiles

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    let suite: Suite, nav: Navigation, started: ContinuousClock.Instant
    private var status: NSStatusItem?, window: NSWindow?
    lazy var palette = PalettePanel(suite: suite)

    init(suite: Suite, started: ContinuousClock.Instant) { self.suite = suite; self.started = started; nav = Navigation(suite: suite); super.init() }

    func applicationDidFinishLaunching(_ n: Notification) {
        Typeface.register(resources: Diagnostics.resources())
        suite.openModule = { [weak self] id in self?.nav.page = id; self?.openWindow() }
        suite.commands.register(appCommands)
        suite.host.register(allModules); suite.host.startEnabled()
        suite.hotKeys.onPress = { [weak self] id in self?.pressed(id) }
        if suite.hotKeys.bindings["app.palette"] == nil, !suite.settings.get("shortcuts.seeded", false) {
            // Option Space, unless something already owns it.
            do { try suite.hotKeys.bind("app.palette", to: KeyCombo(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey))) } catch { suite.notices.post(.warning, "Choose a palette shortcut", detail: error.localizedDescription) }
            suite.settings.set("shortcuts.seeded", true)
        }
        for p in suite.hotKeys.activateAll() { suite.notices.post(.warning, p, detail: "Another app may own it. Choose a different one in Settings.") }
        suite.notices.deliver = { [suite] n in
            guard !suite.isIsolated, !suite.settings.get("notices.quiet", false), suite.permissions.isGranted(.notifications), Bundle.main.bundleIdentifier != nil else { return }
            let c = UNMutableNotificationContent(); c.title = n.title; c.body = n.detail ?? ""; UNUserNotificationCenter.current().add(.init(identifier: n.id.uuidString, content: c, trigger: nil))
        }
        NSApp.servicesProvider = suite.host.module(ArchivesModule.self)?.services
        installStatusItem(); installMenu(); applyStats()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.palette.dismiss() } }
        if suite.isIsolated || !suite.settings.get("welcome.done", false) || ProcessInfo.processInfo.environment["WORKSTATION_OPEN"] != nil { openWindow() }
        // Demo only: walk through pages for a recording, "overview,modes,palette", three seconds each.
        if suite.isIsolated, let tour = ProcessInfo.processInfo.environment["WORKSTATION_TOUR"] {
            Task { for page in tour.split(separator: ",").map(String.init) { if page == "palette" { palette.present() } else { nav.page = page }; try? await Task.sleep(for: .seconds(3)) }; NSApp.terminate(nil) }
        }
        // Used by scripts/measure.py: 30 palette openings, milliseconds from the shortcut handler to a drawn, focused search field.
        if let out = ProcessInfo.processInfo.environment["WORKSTATION_PALETTE_TIMING"] {
            Task { try? await Task.sleep(for: .seconds(2))
                for _ in 0..<30 { pressed("app.palette"); palette.dismiss(); try? await Task.sleep(for: .milliseconds(120)) }
                try? palette.latencies.map { "\(Double($0 / .milliseconds(1)))" }.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8); NSApp.terminate(nil) }
        }
        if let p = ProcessInfo.processInfo.environment["WORKSTATION_TIMING"] { try? "\(Double((ContinuousClock.now - started) / .milliseconds(1)))\n".write(toFile: p, atomically: true, encoding: .utf8) }
    }
    func applicationShouldTerminate(_ s: NSApplication) -> NSApplication.TerminateReply {
        suite.commands.cancelAll(); suite.host.stopAll(); suite.wake.stopAll(); suite.hotKeys.deactivateAll()
        // Settings a mode changed stay journaled. Offer them on the next launch instead of delaying quit.
        return .terminateNow
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows v: Bool) -> Bool { openWindow(); return true }

    private var appCommands: [Command] { [
        Command("app.open", "Open Workstation", symbol: "macwindow", module: "app", effect: .opensInterface) { _ in self.openWindow(); return CommandResult("Opened") },
        Command("app.palette", "Open command palette", symbol: "command", module: "app", effect: .opensInterface) { _ in self.palette.present(); return CommandResult("Opened") },
        Command("app.diagnostics", "Create diagnostics report", subtitle: "Versions, tools and recent problems. No personal content.", symbol: "stethoscope", module: "app") { _ in let r = Diagnostics.report(self.suite); return CommandResult("Report ready", detail: r, copyable: r) },
        Command("app.quit", "Quit Workstation", symbol: "power", module: "app", effect: .opensInterface) { _ in NSApp.terminate(nil); return CommandResult("Quitting") },
    ] }
    private func pressed(_ id: String) {
        if id == "app.palette" { palette.toggle(); return }
        Task {
            switch await suite.commands.run(id) {
            case .needsInput, .needsConfirmation: palette.present(); palette.model.start(id)
            case .failed(let m), .denied(let m), .unavailable(let m): suite.notices.post(.error, m, command: id, alert: true)
            default: break
            }
        }
    }

    // MARK: Window. Built on demand and released on close, so a menu-bar-only session stays small.
    func openWindow() {
        if window == nil {
            let w = NSWindow(contentRect: .init(x: 0, y: 0, width: 1040, height: 720), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: true)
            w.title = "Workstation"; w.titlebarAppearsTransparent = true; w.titleVisibility = .hidden; w.isReleasedWhenClosed = false; w.delegate = self; w.minSize = .init(width: 700, height: 480)
            w.contentViewController = NSHostingController(rootView: Themed(suite: suite) { [nav] in MainView(nav: nav) }); w.setContentSize(.init(width: 1040, height: 720)); w.center(); w.setFrameAutosaveName(suite.isIsolated ? "" : "Main")
            window = w
        }
        if !suite.settings.get("app.menuOnly", false) { NSApp.setActivationPolicy(.regular) }
        window?.makeKeyAndOrderFront(nil); NSApp.activate()
    }
    func windowWillClose(_ n: Notification) { window?.contentViewController = nil; window?.delegate = nil; window = nil; NSApp.setActivationPolicy(.accessory) }
    /// Hidden windows do not need live readings.
    func windowDidChangeOcclusionState(_ n: Notification) {
        guard let w = window else { return }
        if w.occlusionState.contains(.visible) { suite.readings.resume() } else if status?.button?.isHighlighted != true { suite.readings.pause() }
    }

    // MARK: Menu bar
    private func installStatusItem() {
        let s = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        s.button?.image = NSImage(systemSymbolName: "gauge.with.dots.needle.33percent", accessibilityDescription: "Workstation"); s.button?.imagePosition = .imageLeading; s.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let m = NSMenu(); m.delegate = self; m.autoenablesItems = false; s.menu = m; status = s
        withObservationTracking { _ = suite.settings.get("menu.stats", false) } onChange: { [weak self] in Task { @MainActor in self?.applyStats(); self?.watchStats() } }
    }
    private func watchStats() { withObservationTracking { _ = suite.settings.get("menu.stats", false) } onChange: { [weak self] in Task { @MainActor in self?.applyStats(); self?.watchStats() } } }
    private func applyStats() {
        guard suite.settings.get("menu.stats", false) else { suite.readings.detach("menu.stats"); status?.button?.title = ""; return }
        suite.readings.attach("menu.stats", always: true); showStats()
    }
    /// Redraws only when the monitor publishes new text.
    private func showStats() {
        guard suite.settings.get("menu.stats", false) else { return }
        let text = withObservationTracking { suite.readings.values["menu.text"]?.value } onChange: { [weak self] in Task { @MainActor in self?.showStats() } }
        let title = text.map { " " + $0 } ?? ""; if status?.button?.title != title { status?.button?.title = title }
    }
    func menuWillOpen(_ m: NSMenu) { suite.readings.resume(); suite.readings.attach("menu"); build(m); Task { try? await Task.sleep(for: .milliseconds(700)); if suite.readings.viewers.contains("menu") { build(m) } } }
    func menuDidClose(_ m: NSMenu) { suite.readings.detach("menu"); if window?.occlusionState.contains(.visible) != true, window != nil { suite.readings.pause() } }
    private func build(_ m: NSMenu) {
        m.removeAllItems()
        func note(_ t: String) { let i = NSMenuItem(title: t, action: nil, keyEquivalent: ""); i.isEnabled = false; m.addItem(i) }
        func act(_ t: String, _ id: String, symbol: String? = nil, inputs: Inputs = [:], in menu: NSMenu? = nil) {
            let i = NSMenuItem(title: t, action: #selector(menuCommand), keyEquivalent: ""); i.target = self; i.representedObject = [id, inputs] as [Any]; i.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            if let why = suite.commands.commands[id]?.availability().reason { i.isEnabled = false; i.toolTip = why }
            (menu ?? m).addItem(i)
        }
        note(suite.modes.active.map { "\($0.name) mode is on" } ?? "No mode is on")
        if !suite.modes.sessions.isEmpty { act("Restore Settings", "modes.restore", symbol: "arrow.uturn.backward") }
        for w in suite.wake.sessions { note("Awake: \(w.reason)" + (w.ends.map { ", until \($0.formatted(date: .omitted, time: .shortened))" } ?? "")) }
        m.addItem(.separator())
        for id in ["cpu", "memory", "disk", "power"] { if let r = suite.readings.values[id] { note("\(r.label)   \(r.value ?? "Unavailable")") } }
        m.addItem(.separator())
        for f in suite.commands.favorites.prefix(6) { if let c = suite.commands.commands[f] { act(c.title, f, symbol: c.symbol) } }
        let sub = NSMenu(); for x in suite.modes.all { act(x.name, "modes.open", symbol: x.symbol, inputs: ["mode": x.id], in: sub) }
        let modes = NSMenuItem(title: "Modes", action: nil, keyEquivalent: ""); modes.submenu = sub; m.addItem(modes)
        m.addItem(.separator())
        act("Search Everything", "app.palette", symbol: "magnifyingglass"); act("Open Workstation", "app.open", symbol: "macwindow")
        let q = NSMenuItem(title: "Quit Workstation", action: #selector(NSApplication.terminate), keyEquivalent: "q"); m.addItem(q)
    }
    @objc private func menuCommand(_ i: NSMenuItem) {
        guard let a = i.representedObject as? [Any], let id = a[0] as? String, let inputs = a[1] as? Inputs else { return }
        if inputs.isEmpty { pressed(id) } else { Task { await suite.commands.run(id, inputs: inputs) } }
    }
    private func installMenu() {
        let bar = NSMenu()
        func menu(_ title: String, _ items: [(String, Selector?, String)]) { let m = NSMenu(title: title); for (t, s, k) in items { if t == "-" { m.addItem(.separator()) } else { m.addItem(withTitle: t, action: s, keyEquivalent: k) } }; let i = NSMenuItem(); i.submenu = m; bar.addItem(i) }
        menu("Workstation", [("About Workstation", #selector(about), ""), ("-", nil, ""), ("Settings…", #selector(settings), ","), ("-", nil, ""), ("Hide Workstation", #selector(NSApplication.hide), "h"), ("Quit Workstation", #selector(NSApplication.terminate), "q")])
        menu("Edit", [("Undo", Selector(("undo:")), "z"), ("Redo", Selector(("redo:")), "Z"), ("-", nil, ""), ("Cut", #selector(NSText.cut), "x"), ("Copy", #selector(NSText.copy), "c"), ("Paste", #selector(NSText.paste), "v"), ("Select All", #selector(NSText.selectAll), "a")])
        menu("View", [("Back", #selector(goBack), "["), ("Command Palette", #selector(showPalette), "K"), ("Overview", #selector(overview), "1"), ("Modes", #selector(modes), "3")])
        menu("Window", [("Minimize", #selector(NSWindow.performMiniaturize), "m"), ("Close", #selector(NSWindow.performClose), "w")])
        NSApp.mainMenu = bar
    }
    @objc private func about() { suite.openModule("settings") }
    @objc private func settings() { suite.openModule("settings") }
    @objc private func overview() { suite.openModule("overview") }
    @objc private func modes() { suite.openModule("modes") }
    @objc private func goBack() { nav.goBack() }
    @objc private func showPalette() { palette.present() }
}
