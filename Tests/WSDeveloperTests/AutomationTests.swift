import AppKit
import Foundation
import Testing
@testable import WSCore
@testable import WSDeveloper

@MainActor private func rig() -> (WSCore.Suite, AutomationModule) { let s = WSCore.Suite.testing(modules: [AutomationModule.self]); return (s, s.host.module(AutomationModule.self)!) }
/// A command that records its inputs, and one that needs confirmation.
@MainActor final class Spy { var seen: [String] = [], fail = 0
    func install(_ s: WSCore.Suite) {
        s.commands.register([
            Command("spy.say", "Say", module: "spy", inputs: [CommandInput("text", "Text")]) { i in if self.fail > 0 { self.fail -= 1; throw Problem("Not yet") }; self.seen.append(i["text"]!); return CommandResult("said", copyable: i["text"]! + "!") },
            Command("spy.wipe", "Wipe", module: "spy", inputs: [CommandInput("what", "What")], effect: .irreversible, preview: { _ in CommandPreview("Wipe it?") }) { i in self.seen.append("wiped " + i["what"]!); return CommandResult("Wiped") }])
    }
}
private func say(_ t: String, _ e: Step.ErrorPolicy = .stop) -> Step { Step(.command(id: "spy.say", inputs: ["text": t]), onError: e) }

@MainActor @Suite struct AutomationTests {
    @Test func workflowNeedsAGrantForEveryCommand() async throws {
        let (s, m) = rig(), spy = Spy(); spy.install(s); var w = Workflow(name: "A", steps: [say("hi")]); m.save(w)
        #expect(try await m.runner.run(w, reason: "t").outcome == .failed); #expect(spy.seen.isEmpty)
        #expect(throws: Problem.self) { try m.setEnabled(w.id, true) }
        m.approve(w, Set(m.needs(w).map(\.kind))); #expect(try await m.runner.run(w, reason: "t").outcome == .finished); #expect(spy.seen == ["hi"])
        // A second workflow gets nothing from the first one's approval.
        let other = Workflow(name: "B", steps: [say("no")]); #expect(try await m.runner.run(other, reason: "t").outcome == .failed)
        // Editing in a new command switches it off again.
        try m.setEnabled(w.id, true); w = m.find(w.id)!; w.steps.append(Step(.command(id: "automation.notify", inputs: ["text": "x"]))); m.save(w); #expect(m.find(w.id)?.isEnabled == false)
        m.delete(w.id); #expect(s.commands.grants(for: "workflow." + w.id).isEmpty)
    }
    @Test func confirmationIsApprovedForExactInputsOnly() async throws {
        let (s, m) = rig(), spy = Spy(); spy.install(s)
        func wipe(_ what: String) -> Step { Step(.command(id: "spy.wipe", inputs: ["what": what])) }
        var w = Workflow(name: "A", steps: [wipe("tmp")]); s.commands.setGrants(["spy.wipe"], for: "workflow." + w.id)
        #expect(try await m.runner.run(w, reason: "t").outcome == .failed); #expect(spy.seen.isEmpty)
        m.approve(w, Set(m.needs(w).map(\.kind))); #expect(try await m.runner.run(w, reason: "t").outcome == .finished); #expect(spy.seen == ["wiped tmp"])
        w.steps = [wipe("home")]; #expect(try await m.runner.run(w, reason: "t").outcome == .failed)
        w.steps = [Step(.setVariable(name: "x", value: "home")), wipe("{{x}}")]; m.approve(w, Set(m.needs(w).map(\.kind))); #expect(try await m.runner.run(w, reason: "t").outcome == .failed); #expect(spy.seen.count == 1)
    }
    @Test func conditionsLoopsAndVariables() async throws {
        let (s, m) = rig(), spy = Spy(); spy.install(s)
        m.runner.facts.battery = { 15 }; m.runner.facts.now = { Calendar.current.date(bySettingHour: 23, minute: 30, second: 0, of: .now)! }
        let w = Workflow(name: "A", steps: [
            Step(.setVariable(name: "who", value: "Jay")), Step(.loop(times: 3, steps: [say("{{who}} {{round}}")])),
            Step(.condition(.batteryBelow(20), then: [say("low")], otherwise: [say("fine")])), Step(.condition(.between(fromMinute: 1320, toMinute: 360), then: [say("night")], otherwise: [])),
            Step(.condition(.variable(name: "result", equals: "night!"), then: [say("chained {{missing}}")], otherwise: []))])
        m.approve(w, Set(m.needs(w).map(\.kind))); #expect(try await m.runner.run(w, reason: "t").outcome == .finished)
        #expect(spy.seen == ["Jay 1", "Jay 2", "Jay 3", "low", "night", "chained {{missing}}"])
        // An unknown fact is an error, not a no.
        let unknown = Workflow(name: "B", steps: [Step(.condition(.onCharger, then: [], otherwise: []))]); #expect(try await m.runner.run(unknown, reason: "t").outcome == .failed)
        #expect(WorkflowRunner.expand("{{a}}", ["a": "{{b}}", "b": "x"]) == "{{b}}")
    }
    @Test func errorPolicies() async throws {
        let (s, m) = rig(), spy = Spy(); spy.install(s); s.commands.setGrants(["spy.say"], for: "workflow.w")
        func run(_ steps: [Step]) async throws -> RunRecord { var w = Workflow(name: "A", steps: steps); w.id = "w"; return try await m.runner.run(w, reason: "t") }
        spy.fail = 1; #expect(try await run([say("a"), say("b")]).outcome == .failed); #expect(spy.seen.isEmpty)
        spy.fail = 1; #expect(try await run([say("a", .carryOn), Step(.condition(.lastStepWorked, then: [], otherwise: [say("saw failure")]))]).outcome == .finished); #expect(spy.seen == ["saw failure"])
        spy.fail = 2; #expect(try await run([say("third time", .retry)]).outcome == .finished); #expect(spy.seen.last == "third time")
        #expect(m.runner.history.count == 3); #expect(m.runner.history.last!.lines.first!.note == "Not yet")
        #expect(try await run([Step(.loop(times: 1000, steps: [Step(.loop(times: 1000, steps: [Step(.setVariable(name: "x", value: "1"))]))]))]).outcome == .failed)
    }
    @Test func emergencyStopEndsRunsAndTriggers() async throws {
        let (s, m) = rig(); m.setTriggers(true); let w = Workflow(name: "Slow", steps: [Step(.delay(seconds: 60))])
        let t = Task { try await m.runner.run(w, reason: "t") }; #expect(await eventually { m.runner.active.count == 1 })
        await #expect(throws: Problem.self) { try await m.runner.run(w, reason: "again") }
        #expect(await s.commands.run("automation.stopAll").succeeded); #expect(try await t.value.outcome == .stopped); #expect(!m.triggersOn); #expect(!m.triggers.isRunning); #expect(m.runner.active.isEmpty)
    }
    @Test func delaysWait() async throws {
        let (_, m) = rig(), start = ContinuousClock.now; #expect(try await m.runner.run(Workflow(name: "A", steps: [Step(.delay(seconds: 0.2))]), reason: "t").outcome == .finished); #expect(start.duration(to: .now) >= .milliseconds(200))
    }
    @Test func scriptsRunOnlyAfterApprovalOfTheirText() async throws {
        let (s, m) = rig(), spy = Spy(); spy.install(s)
        var w = Workflow(name: "A", steps: [Step(.setVariable(name: "name", value: "$(touch /tmp/never); x")), Step(.script(Script(source: "printf '%s' \"$WS_NAME\""))), say("{{output}}")])
        #expect(try await m.runner.run(w, reason: "t").outcome == .failed)
        m.approve(w, Set(m.needs(w).map(\.kind))); #expect(try await m.runner.run(w, reason: "t").outcome == .finished); #expect(spy.seen == ["$(touch /tmp/never); x"])
        // Output never lands in the history.
        #expect(!m.runner.history[0].lines.contains { $0.note.contains("touch") && $0.step.contains("script") })
        w.steps[1] = Step(.script(Script(source: "echo changed"))); #expect(try await m.runner.run(w, reason: "t").outcome == .failed)
    }
    @Test func importArrivesDisabledWithoutApprovals() async throws {
        let (s, m) = rig(), spy = Spy(); spy.install(s); let dir = TempFolder()
        var w = Workflow(name: "Shared", trigger: .daily(minute: 60, weekdays: []), steps: [say("x"), Step(.script(Script(source: "echo hi")))]); m.approve(w, Set(m.needs(w).map(\.kind))); w.isEnabled = true; m.save(w); #expect(m.find(w.id)!.isEnabled)
        #expect(await s.commands.run("automation.export", inputs: ["workflow": "Shared", "folder": dir.url.path]).succeeded)
        let file = dir.url.appending(path: "Shared.workflow.json").path
        guard case .needsConfirmation(let p) = await s.commands.run("automation.import", inputs: ["file": file]) else { Issue.record("no review"); return }
        #expect(p.changes.contains { $0.to.contains("echo hi") }); #expect(await s.commands.run("automation.import", inputs: ["file": file], confirmed: true).succeeded)
        let copy = m.workflows.last!; #expect(copy.id != w.id); #expect(!copy.isEnabled); #expect(m.unapproved(copy).count == 2); #expect(Set(copy.steps.map(\.id)).isDisjoint(with: w.steps.map(\.id)))
        #expect(throws: Problem.self) { try Workflow.imported(Data("{}".utf8)) }
    }
    @Test func templatesAreValid() throws { for t in Workflow.templates { let w = try Workflow.imported(t.exported()); #expect(w.name == t.name); #expect(!w.steps.isEmpty); #expect(!w.isEnabled) } }
    @Test func stepsMoveAndNest() {
        let a = say("a"), b = say("b"), c = Step(.condition(.online, then: [], otherwise: [])); var l = [a, b, c]
        l.move(b.id, by: -1); #expect(l.map(\.id) == [b.id, a.id, c.id]); l.move(b.id, by: -1); #expect(l[0].id == b.id)
        let inner = say("in"), loop = Step(.loop(times: 2, steps: [])); l.add(loop, into: c.id, branch: .otherwise); l.add(inner, into: loop.id); #expect(l.flattened.count == 5)
        l.place(a.id, before: inner.id); #expect(l.count == 2); guard case .condition(_, _, let o) = l[1].kind, case .loop(_, let s) = o[0].kind else { Issue.record("lost nesting"); return }; #expect(s.map(\.id) == [a.id, inner.id])
        l.place(c.id, before: inner.id); #expect(l.count == 2); l.delete(loop.id); #expect(l.flattened.count == 2)
        var e = b; e.onError = .carryOn; l.update(e); #expect(l[0].onError == .carryOn)
    }

    // MARK: Triggers
    private func armed(_ t: Trigger, apps: NotificationCenter = .init()) -> (WSCore.Suite, AutomationModule, Workflow) {
        let s = WSCore.Suite.testing(), m = AutomationModule(suite: s, apps: apps); s.commands.register(m.commands); var w = Workflow(name: "T", trigger: t, steps: [Step(.command(id: "automation.notify", inputs: ["text": "{{file}}{{app}}{{battery}}{{device}}"]))])
        m.approve(w, Set(m.needs(w).map(\.kind))); w.isEnabled = true; m.save(w); m.triggers.cooldown = 0; return (s, m, w)
    }
    @Test func triggersStaySilentUntilSwitchedOn() async throws {
        let apps = NotificationCenter(), (s, m, _) = armed(.appLaunch(bundleID: "x.y"), apps: apps)
        func open(_ b: String) { apps.post(name: NSWorkspace.didLaunchApplicationNotification, object: nil, userInfo: ["bundleID": b]) }
        open("x.y"); try await Task.sleep(for: .milliseconds(60)); #expect(m.runner.history.isEmpty)
        let control = m.controls[0]; #expect(control.id == "automation.triggers"); #expect(try await control.read() == "off"); try await control.write("on"); #expect(try await control.read() == "on")
        open("other"); open("x.y"); #expect(await eventually { m.runner.history.count == 1 }); #expect(s.notices.items.first?.title == "{{file}}x.y{{battery}}{{device}}")
        try await control.write("off"); #expect(!m.triggers.isRunning); open("x.y"); try await Task.sleep(for: .milliseconds(60)); #expect(m.runner.history.count == 1)
        await #expect(throws: Problem.self) { try await control.write("maybe") }
    }
    @Test func appQuitTriggerFires() async {
        let apps = NotificationCenter(), (_, m, _) = armed(.appQuit(bundleID: "x.y"), apps: apps); m.setTriggers(true)
        apps.post(name: NSWorkspace.didTerminateApplicationNotification, object: nil, userInfo: ["bundleID": "x.y"]); #expect(await eventually { m.runner.history.first?.outcome == .finished })
    }
    /// The shape macOS really posts, with an app that is always running.
    @Test func realAppNotificationsAreUnderstood() async throws {
        let finder = try #require(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first), apps = NotificationCenter(), (_, m, _) = armed(.appLaunch(bundleID: "com.apple.finder"), apps: apps); m.setTriggers(true)
        apps.post(name: NSWorkspace.didLaunchApplicationNotification, object: nil, userInfo: [NSWorkspace.applicationUserInfoKey: finder]); #expect(await eventually { m.runner.history.count == 1 })
    }
    @Test func folderTriggerSeesNewFiles() async {
        let dir = TempFolder(); dir.file("old.txt"); let (s, m, _) = armed(.folder(path: dir.url.path)); m.setTriggers(true); dir.file("new.txt", "x")
        #expect(await eventually { m.runner.history.count == 1 }); #expect(s.notices.items.first?.title.hasPrefix(dir.url.path + "/new.txt") == true); m.setTriggers(false); #expect(m.triggers.scope.activeCount == 0)
    }
    @Test func timeTriggerFiresOnce() async throws {
        let (_, m, _) = armed(.daily(minute: 540, weekdays: [])); let nine = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: .now)!, begin = Date.now
        m.triggers.now = { nine.addingTimeInterval(-0.2 + Date.now.timeIntervalSince(begin)) }; m.setTriggers(true); #expect(await eventually { m.runner.history.count == 1 }); try await Task.sleep(for: .milliseconds(150)); #expect(m.runner.history.count == 1)
    }
    @Test func timesRespectWeekdaysAndIntervals() {
        var c = Calendar(identifier: .gregorian); c.timeZone = .gmt; let tuesday = Date(timeIntervalSince1970: 1_767_088_800) // 2025-12-30 10:00 UTC
        let next = Trigger.daily(minute: 540, weekdays: [2]).nextFire(after: tuesday, last: nil, calendar: c)!; #expect(c.component(.weekday, from: next) == 2); #expect(c.component(.hour, from: next) == 9); #expect(next.timeIntervalSince(tuesday) < 7 * 86_400)
        #expect(Trigger.every(minutes: 10).nextFire(after: tuesday, last: tuesday.addingTimeInterval(-60), calendar: c) == tuesday.addingTimeInterval(540)); #expect(Trigger.manual.nextFire(after: tuesday, last: nil) == nil)
    }
    @Test func powerTriggersFireOnCrossings() async {
        let (_, m, _) = armed(.batteryBelow(percent: 20)); m.triggers.powerChanged((25, false)); m.triggers.powerChanged((21, false)); #expect(m.runner.active.isEmpty)
        m.triggers.powerChanged((19, false)); m.triggers.powerChanged((18, false)); #expect(await eventually { m.runner.history.count == 1 }); try? await Task.sleep(for: .milliseconds(50)); #expect(m.runner.history.count == 1)
        let (_, n, _) = armed(.charger(connected: true)); n.triggers.powerChanged((50, false)); n.triggers.powerChanged((50, true)); #expect(await eventually { n.runner.history.count == 1 })
    }
    @Test func displayDeviceAndNetworkTriggersMatch() async {
        let (_, m, _) = armed(.display(connected: true)); m.triggers.screens(2); #expect(await eventually { m.runner.history.count == 1 }); m.triggers.screens(1); try? await Task.sleep(for: .milliseconds(40)); #expect(m.runner.history.count == 1)
        let (_, d, _) = armed(.device(name: "compact", connected: true)); d.triggers.handle(.device("Compact Keyboard", false)); d.triggers.handle(.device("Compact Keyboard", true)); #expect(await eventually { d.runner.history.count == 1 })
        let (_, n, _) = armed(.network(online: false)); n.triggers.networkChanged(true, wifi: true, ssid: nil); n.triggers.networkChanged(false, wifi: false, ssid: nil); #expect(await eventually { n.runner.history.count == 1 })
        #expect(Trigger.wifi(name: "Home").matches(.wifiJoined("Home"))); #expect(!Trigger.wifi(name: "Home").matches(.wifiJoined(nil)))
    }
    @Test func cooldownStopsFeedbackLoops() async { let (_, m, w) = armed(.charger(connected: true)); m.triggers.cooldown = 5; for _ in 0..<5 { m.triggers.handle(.charger(true)) }; #expect(await eventually { m.runner.history.count == 1 }); try? await Task.sleep(for: .milliseconds(40)); #expect(m.runner.history.count == 1); _ = w }
    @Test func shortcutRunsTheWorkflowCommand() async throws {
        let (s, m) = rig(), spy = Spy(); spy.install(s); let w = Workflow(name: "Key", trigger: .shortcut, steps: [say("pressed")]); m.approve(w, Set(m.needs(w).map(\.kind))); m.save(w)
        let id = "automation.run." + w.id; try s.hotKeys.bind(id, to: KeyCombo(keyCode: 100, modifiers: 2048)); #expect(s.commands.commands[id]?.title == "Key"); #expect(await s.commands.run(id).succeeded); #expect(spy.seen == ["pressed"])
        s.host.setOn("automation", false); #expect(s.commands.commands[id] == nil)
    }
    @Test func appleShortcutsListAndRun() async throws {
        let dir = TempFolder(), log = dir.url.appending(path: "log").path, tool = dir.file("shortcuts", "#!/bin/sh\nif [ \"$1\" = list ]; then echo Zed; echo 'Turn on; lights'; else echo \"$1|$2\" >> '\(log)'; [ \"$2\" = Bad ] && { echo nope >&2; exit 1; }; fi; exit 0\n"); try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let (s, m) = rig(); m.shortcuts.path = tool.path; #expect(try await m.shortcuts.list() == ["Turn on; lights", "Zed"])
        #expect(await s.commands.run("automation.shortcuts.run", inputs: ["name": "Turn on; lights"]).succeeded); #expect(try String(contentsOfFile: log, encoding: .utf8) == "run|Turn on; lights\n"); #expect(await s.commands.run("automation.shortcuts.run", inputs: ["name": "Bad"]).message.contains("nope")); #expect(!(await s.commands.run("automation.shortcuts.run", inputs: ["name": "--help"]).succeeded))
    }
}
