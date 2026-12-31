import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WSCore

/// Apple Shortcuts through its own command line tool.
struct ShortcutsTool: Sendable {
    var path = "/usr/bin/shortcuts"
    func list() async throws -> [String] {
        let o = try await Tool.run(path, ["list"], timeout: 15); guard o.ok else { throw Problem("Shortcuts could not be listed") }
        return o.out.split(separator: "\n").map(String.init).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }
    func run(_ name: String) async throws {
        guard !name.hasPrefix("-") else { throw Problem("That is not a shortcut name") }
        let o = try await Tool.run(path, ["run", name], timeout: 300)
        guard o.ok else { throw Problem(o.err.isEmpty ? "The shortcut did not finish" : String(o.err.prefix(200))) }
    }
}

@MainActor @Observable
final class AutomationModule: WorkstationModule {
    static let info = ModuleInfo("automation", "Automation", group: .workspace, symbol: "point.3.connected.trianglepath.dotted", summary: "Workflows built from any command.",
                                 background: "Nothing until you switch background triggers on. Then it listens only for the events your enabled workflows use.")
    @ObservationIgnored let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    @ObservationIgnored let triggers: TriggerCenter
    @ObservationIgnored var shortcuts = ShortcutsTool()
    let runner: WorkflowRunner

    convenience init(suite: Suite) { self.init(suite: suite, apps: suite.isIsolated ? NotificationCenter() : NSWorkspace.shared.notificationCenter) }
    init(suite: Suite, apps: NotificationCenter) {
        self.suite = suite; triggers = TriggerCenter(live: !suite.isIsolated, apps: apps)
        let live = !suite.isIsolated
        runner = WorkflowRunner(suite: suite, facts: Facts(battery: { live ? Facts.power().percent : nil }, onCharger: { live ? Facts.power().charger : nil }, online: { live ? NetworkInfo.primary() != nil : nil }))
        triggers.workflows = { [weak self] in self?.workflows ?? [] }
        triggers.fire = { [weak self] w, e in self?.start(w, reason: w.trigger.label, variables: e?.variables ?? [:]) }
    }

    var workflows: [Workflow] { suite.settings.get("automation.workflows", []) }
    var triggersOn: Bool { suite.settings.get("automation.triggers", false) }
    func setTriggers(_ on: Bool) { suite.settings.set("automation.triggers", on); on ? triggers.start() : triggers.stop(); suite.log.write(.security, "Background triggers turned \(on ? "on" : "off")") }

    func activate() { registerWorkflows(); if triggersOn { triggers.start() } }
    func deactivate() { runner.stopAll(); triggers.stop(); suite.commands.unregister(module: "automation.workflows") }

    /// Each workflow is also a command, so the palette and global shortcuts can reach it.
    private func registerWorkflows() {
        suite.commands.unregister(module: "automation.workflows")
        suite.commands.register(workflows.map { w in
            Command("automation.run.\(w.id)", w.name, subtitle: "Workflow", symbol: "point.3.connected.trianglepath.dotted", module: "automation.workflows", keywords: ["workflow"]) { [weak self] _ in
                guard let self, let now = self.find(w.id) else { throw Problem("That workflow no longer exists") }
                return try await self.runNow(now, reason: "Run by you")
            }
        })
    }
    private func store(_ list: [Workflow]) { suite.settings.set("automation.workflows", list); registerWorkflows(); if triggersOn { triggers.start() } }

    func find(_ key: String) -> Workflow? { workflows.first { $0.id == key } ?? workflows.first { $0.name.localizedCaseInsensitiveCompare(key) == .orderedSame } }
    func save(_ w: Workflow) {
        var l = workflows, w = w
        // An edit that adds something unapproved switches the workflow off until it is reviewed.
        if w.isEnabled, !unapproved(w).isEmpty { w.isEnabled = false }
        if let i = l.firstIndex(where: { $0.id == w.id }) { l[i] = w } else { l.append(w) }
        store(l)
    }
    func delete(_ id: String) {
        runner.active[id]?.cancel(); store(workflows.filter { $0.id != id })
        suite.commands.setGrants([], for: "workflow." + id); runner.setApprovals([], for: id); try? suite.hotKeys.bind("automation.run." + id, to: nil)
    }
    func setEnabled(_ id: String, _ on: Bool) throws {
        guard var w = find(id) else { return }
        if on, !unapproved(w).isEmpty { throw Problem("Review what \(w.name) can do before you enable it") }
        w.isEnabled = on; save(w)
    }

    // MARK: Approval
    struct Need: Identifiable, Hashable { enum Kind: Hashable { case command(String), unattended(String), script(String) }; let kind: Kind, title: String, detail: String; var id: Kind { kind } }
    func needs(_ w: Workflow) -> [Need] {
        w.commandIDs.sorted().map { id in
            let c = suite.commands.commands[id]; return Need(kind: .command(id), title: c?.title ?? id, detail: c.map { $0.effect.label } ?? "This command is not available on this Mac")
        } + w.steps.flattened.compactMap { s in
            guard case .command(let id, let inputs) = s.kind, let c = suite.commands.commands[id], c.preview != nil else { return nil }
            return Need(kind: .unattended(Approvals.unattended(id, inputs)), title: "\(c.title) without asking", detail: inputs.isEmpty ? c.effect.label : inputs.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: ", "))
        } + w.scripts.map { Need(kind: .script($0.approval), title: "Run this \($0.language.rawValue) script", detail: $0.source) }
    }
    func unapproved(_ w: Workflow) -> [Need] {
        let grants = suite.commands.grants(for: "workflow." + w.id), ok = runner.approvals(w.id)
        return needs(w).filter { switch $0.kind { case .command(let id): !grants.contains(id); case .unattended(let a), .script(let a): !ok.contains(a) } }
    }
    /// Replaces earlier approvals, so removed steps lose theirs.
    func approve(_ w: Workflow, _ kinds: Set<Need.Kind>) {
        var g: Set<String> = [], a: Set<String> = []
        for k in kinds { switch k { case .command(let id): g.insert(id); case .unattended(let x), .script(let x): a.insert(x) } }
        suite.commands.setGrants(g, for: "workflow." + w.id); runner.setApprovals(a, for: w.id)
        suite.log.write(.security, "Approved \(kinds.count) items for a workflow")
    }

    // MARK: Running
    func start(_ w: Workflow, reason: String, variables: [String: String] = [:]) {
        Task {
            guard let r = try? await runner.run(w, reason: reason, variables: variables) else { return }
            if r.outcome == .failed { suite.notices.post(.error, "\(w.name) did not finish", detail: r.lines.last { !$0.ok }?.note) }
        }
    }
    func runNow(_ w: Workflow, reason: String) async throws -> CommandResult {
        let r = try await runner.run(w, reason: reason)
        switch r.outcome {
        case .finished: return CommandResult("\(w.name) finished")
        case .stopped: throw CancellationError()
        default: throw Problem("\(w.name) stopped. \(r.lines.last { !$0.ok }?.note ?? "")")
        }
    }
    /// Cancels every run and switches background triggers off, so nothing starts again.
    @discardableResult func stopAll() -> Int { let n = runner.active.count; runner.stopAll(); setTriggers(false); return n }

    var controls: [SettingControl] {
        [SettingControl("automation.triggers", "Background triggers", choices: { [("on", "On"), ("off", "Off")] }, read: { [weak self] in self?.triggersOn == true ? "on" : "off" }, write: { [weak self] v in
            guard ["on", "off"].contains(v) else { throw Problem("Choose on or off") }
            self?.setTriggers(v == "on")
        })]
    }
    var commands: [Command] {
        let which = CommandInput("workflow", "Workflow", placeholder: "Name")
        func need(_ i: Inputs) throws -> Workflow { guard let w = find(i["workflow"] ?? "") else { throw Problem("No workflow has that name") }; return w }
        return [
            Command("automation.stopAll", "Stop all automation", subtitle: "Cancels running workflows and turns background triggers off", symbol: "stop.circle", module: "automation", keywords: ["emergency", "panic", "halt"], effect: .changesSetting, recovery: "Turn background triggers on again in Automation.") { _ in
                let n = self.stopAll(); return CommandResult(n == 0 ? "Automation is stopped" : "Stopped \(n) running workflow\(n == 1 ? "" : "s")", detail: "Background triggers are off.") },
            Command("automation.run", "Run workflow", symbol: "play", module: "automation", inputs: [which], effect: .changesSetting) { try await self.runNow(need($0), reason: "Run by you") },
            Command("automation.notify", "Post a note", subtitle: "Shows a message in Workstation", symbol: "bell", module: "automation", inputs: [CommandInput("text", "Message")], effect: .suiteOnly) { i in
                self.suite.notices.post(.info, String((i["text"] ?? "").prefix(300)), alert: true); return CommandResult("Note posted") },
            Command("automation.import", "Import workflow", subtitle: "Arrives switched off, with no approvals", symbol: "square.and.arrow.down", module: "automation", inputs: [CommandInput("file", "Workflow file", kind: .file)], effect: .changesSetting, recovery: "Delete the workflow.",
                    preview: { i in
                        let w = try Workflow.imported(try Self.load(i["file"]!)), needs = self.needs(w)
                        return CommandPreview("Import \(w.name)?", changes: [Change("Starts", to: w.trigger.label)] + needs.map { Change($0.title, to: String($0.detail.prefix(400))) }, warning: "It stays off until you review and approve each item.", confirmLabel: "Import")
                    }) { i in let w = try Workflow.imported(try Self.load(i["file"]!)); self.save(w); return CommandResult("Imported \(w.name)", detail: "It is off. Review it before you enable it.") },
            Command("automation.export", "Export workflow", symbol: "square.and.arrow.up", module: "automation", inputs: [which, CommandInput("folder", "Folder", kind: .folder)], effect: .writesFiles, recovery: "Delete the exported file.") { i in
                let w = try need(i), url = URL(filePath: i["folder"]!).appending(path: w.name.replacing("/", with: "-") + ".workflow.json")
                try w.exported().write(to: url, options: .withoutOverwriting); return CommandResult("Exported \(w.name)", detail: url.path) },
            Command("automation.shortcuts.run", "Run Apple shortcut", symbol: "square.stack.3d.up", module: "automation", inputs: [CommandInput("name", "Shortcut")], effect: .opensInterface, recovery: "Depends on the shortcut.") { i in
                guard !self.suite.isIsolated || self.shortcuts.path != "/usr/bin/shortcuts" else { throw Problem("Not available with demo data") }
                try await self.shortcuts.run(i["name"]!); return CommandResult("Shortcut finished") },
        ]
    }
    private static func load(_ path: String) throws -> Data { try Data(contentsOf: URL(filePath: path)) }
    func search(_ query: String) async -> [SearchHit] { [] }
    func makeView() -> AnyView { AnyView(AutomationPage(module: self)) }
}
