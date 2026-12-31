import AppKit
import WSCore

let launchStart = ContinuousClock.now
let arguments = CommandLine.arguments, environment = ProcessInfo.processInfo.environment
MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    if let i = arguments.firstIndex(of: "--render"), arguments.count > i + 1 {
        let only = arguments.count > i + 2 ? arguments[i + 2] : nil
        Task { await Render.run(to: URL(filePath: arguments[i + 1]), only: only); exit(0) }
        app.run()
    }
    do {
        let demo = arguments.contains("--demo"), custom = environment["WORKSTATION_DATA_DIR"].map { URL(filePath: $0) }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Workstation")
        // --demo is isolated and in memory. WORKSTATION_DATA_DIR keeps real readings but separate data.
        let suite = try Suite(directory: demo ? nil : custom ?? support, isolated: demo)
        let delegate = AppDelegate(suite: suite, started: launchStart)
        app.delegate = delegate
        if demo { DispatchQueue.main.async { Demo.fill(suite) } }
        withExtendedLifetime(delegate) { app.run() }
    } catch {
        let a = NSAlert(); a.messageText = "Workstation could not open its data"; a.informativeText = error.localizedDescription + "\n\nYour files were not changed. Check that the disk has free space, then open Workstation again."; a.runModal(); exit(1)
    }
}
