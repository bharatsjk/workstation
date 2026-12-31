import AppKit
import EventKit
import SwiftUI
import WSCore

struct Note: Codable, Identifiable, Equatable { var id = UUID(); var text: String, created = Date(), changed = Date(), pinned = false
    var title: String { text.split(separator: "\n").first.map { $0.trimmingCharacters(in: .init(charactersIn: "# ")) } ?? "New note" } }
/// Kept for 30 days so a deletion can be taken back.
struct Deleted: Codable, Identifiable, Equatable { var id = UUID(); var date = Date(), note: Note? = nil, task: TaskItem? = nil }
struct TaskItem: Codable, Identifiable, Equatable { var id = UUID(); var title: String, done = false, due: Date? = nil, created = Date(), finished: Date? = nil }
struct Alarm: Codable, Identifiable, Equatable { var id = UUID(); var hour: Int, minute: Int, label: String, on = true, weekdays: Set<Int> = []
    /// Next fire date strictly after `now`. Empty weekdays means every day.
    func next(after now: Date, calendar: Calendar = .current) -> Date? {
        guard on else { return nil }
        let days: [Int?] = weekdays.isEmpty ? [nil] : weekdays.map { $0 }
        return days.compactMap { d in calendar.nextDate(after: now, matching: DateComponents(hour: hour, minute: minute, weekday: d), matchingPolicy: .nextTime) }.min()
    }
}
struct AppUse: Codable, Equatable { var day: String, bundle: String, name: String, seconds: Double }
struct FocusRecord: Codable, Identifiable, Equatable { var id = UUID(); var date: Date, minutes: Double, completed: Bool }

/// Pomodoro and countdown share one clock. It stores an end date, so sleep and slow timers cannot drift it.
struct TimerState: Codable, Equatable {
    enum Phase: String, Codable { case focus = "Focus", rest = "Break", longRest = "Long break", countdown = "Countdown" }
    var phase: Phase, ends: Date, length: TimeInterval, round = 1, pausedWith: TimeInterval? = nil, cycles = false
    func remaining(_ now: Date) -> TimeInterval { max(0, pausedWith ?? ends.timeIntervalSince(now)) }
    func isOver(_ now: Date) -> Bool { pausedWith == nil && now >= ends }
    mutating func pause(_ now: Date) { if pausedWith == nil { pausedWith = remaining(now) } }
    mutating func resume(_ now: Date) { if let p = pausedWith { ends = now + p; pausedWith = nil } }
    /// Focus 25, break 5, and a 15 minute break after the fourth round.
    func following(_ now: Date, focus: Double = 25, rest: Double = 5, long: Double = 15) -> TimerState? {
        guard cycles else { return nil }
        switch phase {
        case .focus: let isLong = round % 4 == 0; let m = isLong ? long : rest; return .init(phase: isLong ? .longRest : .rest, ends: now + m * 60, length: m * 60, round: round, cycles: true)
        case .rest, .longRest: return TimerState(phase: .focus, ends: now + focus * 60, length: focus * 60, round: round + 1, cycles: true)
        case .countdown: return nil
        }
    }
}

struct AgendaItem: Identifiable, Equatable { var id: String, title: String, start: Date?, detail: String, isReminder: Bool }
protocol AgendaSource { func events(on day: Date) async throws -> [AgendaItem]; func reminders() async throws -> [AgendaItem]; func complete(_ id: String) throws }
final class EventKitAgenda: AgendaSource {
    private let store = EKEventStore()
    func events(on day: Date) async throws -> [AgendaItem] {
        let s = Calendar.current.startOfDay(for: day), e = Calendar.current.date(byAdding: .day, value: 1, to: s)!
        return store.events(matching: store.predicateForEvents(withStart: s, end: e, calendars: nil)).map { .init(id: $0.eventIdentifier ?? UUID().uuidString, title: $0.title ?? "Untitled", start: $0.isAllDay ? nil : $0.startDate, detail: $0.calendar?.title ?? "", isReminder: false) }
    }
    func reminders() async throws -> [AgendaItem] {
        await withCheckedContinuation { c in store.fetchReminders(matching: store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)) { r in
            c.resume(returning: (r ?? []).prefix(100).map { .init(id: $0.calendarItemIdentifier, title: $0.title ?? "Untitled", start: $0.dueDateComponents?.date, detail: $0.calendar?.title ?? "", isReminder: true) }) } }
    }
    func complete(_ id: String) throws { guard let r = store.calendarItem(withIdentifier: id) as? EKReminder else { throw Problem("That reminder is gone") }; r.isCompleted = true; try store.save(r, commit: true) }
}

@MainActor @Observable
final class ProductivityModule: WorkstationModule {
    static let info = ModuleInfo("productivity", "Productivity", group: .workspace, symbol: "checklist", summary: "Notes, tasks, timers, agenda and focus sessions.", background: "One timer while a countdown or alarm is set. App usage only if you turn it on.")
    let scope = ModuleScope()
    @ObservationIgnored let suite: Suite
    @ObservationIgnored var agenda: AgendaSource = EventKitAgenda()
    @ObservationIgnored private var tick: UUID?
    @ObservationIgnored private var alarmTimer: UUID?
    @ObservationIgnored private var usage: UUID?
    @ObservationIgnored private var front: (bundle: String, name: String, since: Date)?
    @ObservationIgnored private var stickies: [UUID: NSPanel] = [:]
    var openNote: UUID?
    var events: [AgendaItem] = []
    var reminders: [AgendaItem] = []
    var stopwatch: (started: Date?, banked: TimeInterval, laps: [TimeInterval]) = (nil, 0, [])
    init(suite: Suite) { self.suite = suite }

    private func stored<T: Codable>(_ k: String, _ d: T) -> T { suite.settings.get(k, d) }
    var notes: [Note] { get { stored("notes.items", []) } set { suite.settings.set("notes.items", newValue) } }
    var tasks: [TaskItem] { get { stored("private.tasks", []) } set { suite.settings.set("private.tasks", newValue) } }
    var deleted: [Deleted] { get { stored("private.deleted", [Deleted]()).filter { $0.date > .now.addingTimeInterval(-30 * 86400) } } set { suite.settings.set("private.deleted", Array(newValue.prefix(500))) } }
    func remove(note id: UUID) throws -> Note { guard let n = notes.first(where: { $0.id == id }) else { throw Problem("That note is no longer here") }; deleted.insert(.init(note: n), at: 0); notes.removeAll { $0.id == id }; stickies.removeValue(forKey: id)?.close(); places[id.uuidString] = nil; return n }
    var alarms: [Alarm] { get { stored("alarms", []) } set { suite.settings.set("alarms", newValue); scheduleAlarm() } }
    var zones: [String] { get { stored("clock.zones", ["Europe/London", "America/New_York", "Asia/Tokyo"]) } set { suite.settings.set("clock.zones", newValue) } }
    var uses: [AppUse] { get { stored("private.usage", []) } set { suite.settings.set("private.usage", newValue) } }
    var sessions: [FocusRecord] { get { stored("private.focus", []) } set { suite.settings.set("private.focus", Array(newValue.prefix(1000))) } }
    var blocked: [String] { get { stored("focus.blockedApps", []) } set { suite.settings.set("focus.blockedApps", newValue) } }
    var usageOn: Bool { get { stored("usage.on", false) } set { suite.settings.set("usage.on", newValue); newValue ? startUsage() : stopUsage() } }
    var blocking: Bool { get { stored("focus.blocking", false) } set { suite.settings.set("focus.blocking", newValue) } }
    var timer: TimerState? { didSet { suite.settings.set("timer.state", timer); timer == nil ? scope.release(tick) : startTick() } }
    var isFocusing: Bool { timer?.phase == .focus && timer?.pausedWith == nil }

    func activate() {
        timer = stored("timer.state", nil)
        if timer?.isOver(.now) == true { suite.notices.post(.info, "\(timer!.phase.rawValue) finished while Workstation was closed"); timer = nil }
        scheduleAlarm()
        guard !suite.isIsolated else { return }
        if usageOn { startUsage() }
        scope.observe(NSWorkspace.didActivateApplicationNotification, center: NSWorkspace.shared.notificationCenter) { [weak self] n in
            guard let self, let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, let id = a.bundleIdentifier else { return }
            if self.shouldHide(id) { a.hide(); self.suite.notices.post(.info, "\(a.localizedName ?? id) is hidden during focus") }
        }
    }
    func deactivate() { stopUsage(); stickies.forEach { keepPlace($0, $1); $1.close() }; stickies = [:]; tick = nil }
    /// Hides, never quits. Unsaved work stays put.
    func shouldHide(_ bundle: String) -> Bool { (isFocusing || blocking) && blocked.contains(bundle) }

    // MARK: Clock
    private func startTick() {
        scope.release(tick)
        guard let t = timer, t.pausedWith == nil else { return }
        // One shot at the end. The page draws its own seconds while visible.
        let task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, t.ends.timeIntervalSinceNow))); guard !Task.isCancelled, let self else { return }
            if self.timer?.isOver(.now) == true { self.finish(.now) }
        }
        tick = scope.hold { task.cancel() }
    }
    func finish(_ now: Date) {
        guard let t = timer else { return }
        if t.phase == .focus { sessions.insert(.init(date: now, minutes: t.length / 60, completed: true), at: 0) }
        suite.notices.post(.success, "\(t.phase.rawValue) finished", alert: true); if !suite.isIsolated { NSSound(named: "Glass")?.play() }
        timer = t.following(now)
    }
    func stopTimer() {
        if let t = timer, t.phase == .focus { let m = (t.length - t.remaining(.now)) / 60; if m >= 1 { sessions.insert(.init(date: .now, minutes: m, completed: false), at: 0) } }
        timer = nil
    }
    private func scheduleAlarm() {
        scope.release(alarmTimer)
        guard let (a, at) = alarms.compactMap({ a in a.next(after: .now).map { (a, $0) } }).min(by: { $0.1 < $1.1 }) else { return }
        let t = Timer(fire: at, interval: 0, repeats: false) { [weak self] _ in MainActor.assumeIsolated {
            guard let self else { return }
            self.suite.notices.post(.info, a.label.isEmpty ? "Alarm" : a.label, detail: at.formatted(date: .omitted, time: .shortened), alert: true)
            if !self.suite.isIsolated { NSSound(named: "Glass")?.play() }
            self.scheduleAlarm()
        } }
        RunLoop.main.add(t, forMode: .common); alarmTimer = scope.hold { t.invalidate() }
    }
    func lap() { stopwatch.laps.append(elapsed(.now)) }
    func elapsed(_ now: Date) -> TimeInterval { stopwatch.banked + (stopwatch.started.map { now.timeIntervalSince($0) } ?? 0) }
    func toggleStopwatch() { if stopwatch.started != nil { stopwatch.banked = elapsed(.now); stopwatch.started = nil } else { stopwatch.started = .now } }

    // MARK: Usage. Bundle and seconds only, never window titles.
    private func startUsage() {
        stopUsage(); guard !suite.isIsolated else { return }
        if let a = NSWorkspace.shared.frontmostApplication, let b = a.bundleIdentifier { front = (b, a.localizedName ?? b, .now) }
        let c = NSWorkspace.shared.notificationCenter
        let ids = [scope.observe(NSWorkspace.didActivateApplicationNotification, center: c) { [weak self] n in
            guard let self, let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, let b = a.bundleIdentifier else { return }
            self.bank(.now); self.front = (b, a.localizedName ?? b, .now)
        }, scope.observe(NSWorkspace.willSleepNotification, center: c) { [weak self] _ in self?.bank(.now); self?.front = nil }]
        usage = scope.hold { [scope] in ids.forEach { scope.release($0) } }
    }
    private func stopUsage() { bank(.now); front = nil; scope.release(usage); usage = nil }
    func bank(_ now: Date) { if let f = front { record(f.bundle, f.name, now.timeIntervalSince(f.since), on: now); front?.since = now } }
    func record(_ bundle: String, _ name: String, _ s: TimeInterval, on date: Date) {
        guard s > 1 else { return }
        let day = Self.day(date); var u = uses
        if let i = u.firstIndex(where: { $0.day == day && $0.bundle == bundle }) { u[i].seconds += s } else { u.append(.init(day: day, bundle: bundle, name: name, seconds: s)) }
        let cutoff = Self.day(date.addingTimeInterval(-90 * 86400)); uses = u.filter { $0.day >= cutoff }
    }
    static func day(_ d: Date) -> String { d.formatted(.iso8601.year().month().day()) }
    func usageTotals(days: Int, now: Date = .now) -> [(name: String, seconds: Double)] {
        let from = Self.day(now.addingTimeInterval(-Double(days - 1) * 86400))
        return Dictionary(grouping: uses.filter { $0.day >= from }, by: \.bundle).map { ($1[0].name, $1.reduce(0) { $0 + $1.seconds }) }.sorted { $0.seconds > $1.seconds }
    }
    func report(days: Int, now: Date = .now) -> String {
        let t = usageTotals(days: days, now: now), f = sessions.filter { $0.date > now.addingTimeInterval(-Double(days) * 86400) }
        return (["# Screen time, last \(days) days", "", "Total \(Format.duration(t.reduce(0) { $0 + $1.seconds })). Focus \(Int(f.reduce(0) { $0 + $1.minutes })) minutes in \(f.count) sessions.", "", "| App | Time |", "|---|---:|"] + t.map { "| \($0.name) | \(Format.duration($0.seconds)) |" }).joined(separator: "\n")
    }

    func loadAgenda() async {
        if suite.permissions.isGranted(.calendar) { events = (try? await agenda.events(on: .now)) ?? [] }
        if suite.permissions.isGranted(.reminders) { reminders = (try? await agenda.reminders()) ?? [] }
    }
    /// All-day first, then by time, with your own dated tasks mixed in.
    func today(_ now: Date = .now) -> [AgendaItem] {
        let own = tasks.filter { !$0.done && $0.due.map { Calendar.current.isDate($0, inSameDayAs: now) || $0 < now } == true }.map { AgendaItem(id: $0.id.uuidString, title: $0.title, start: $0.due, detail: "Task", isReminder: false) }
        let due = reminders.filter { $0.start.map { $0 < Calendar.current.startOfDay(for: now).addingTimeInterval(86400) } == true }
        return (events + due + own).sorted { ($0.start ?? .distantPast) < ($1.start ?? .distantPast) }
    }

    func toggleSticky(_ note: Note) {
        if let p = stickies.removeValue(forKey: note.id) { keepPlace(note.id, p); p.close(); return }
        let p = NSPanel(contentRect: .init(x: 120 + stickies.count * 28, y: 500 - stickies.count * 28, width: 260, height: 220), styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: true)
        p.title = "Note"; p.level = .floating; p.isReleasedWhenClosed = false; p.hidesOnDeactivate = false
        p.contentView = NSHostingView(rootView: Themed(suite: suite) { StickyView(module: self, id: note.id) })
        if let f = places[note.id.uuidString], f.count == 4 { p.setFrame(.init(x: f[0], y: f[1], width: f[2], height: f[3]), display: false) }
        // A display may have gone since then.
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(p.frame) }) { p.center() }
        stickies[note.id] = p; if !suite.isIsolated { p.orderFront(nil) }
    }
    private var places: [String: [Double]] { get { stored("notes.places", [:]) } set { suite.settings.set("notes.places", newValue) } }
    private func keepPlace(_ id: UUID, _ p: NSPanel) { let f = p.frame; places[id.uuidString] = [f.minX, f.minY, f.width, f.height].map(Double.init) }
    func stickyFrame(_ id: UUID) -> NSRect? { stickies[id]?.frame }
    func moveSticky(_ id: UUID, to f: NSRect) { stickies[id]?.setFrame(f, display: false) }

    var controls: [SettingControl] { [
        SettingControl("focus.blocking", "Hide distracting apps", choices: { [("on", "On"), ("off", "Off")] }, read: { self.blocking ? "on" : "off" }, write: { self.blocking = $0 == "on" }),
    ] }
    var commands: [Command] {
        let m = Self.info.id
        func minutes(_ i: Inputs) throws -> Double { guard let n = Double(i["minutes"] ?? ""), n > 0, n <= 1440 else { throw Problem("Enter between 1 and 1440 minutes") }; return n }
        return [
            Command("productivity.note", "New quick note", symbol: "note.text", module: m, keywords: ["capture", "jot"], inputs: [CommandInput("text", "Note", kind: .multiline)], effect: .writesFiles, recovery: "Delete it from Notes") { self.notes.insert(Note(text: $0["text"]!), at: 0); return CommandResult("Note saved") },
            Command("productivity.open", "Open a note", symbol: "note.text", module: m, inputs: [CommandInput("id", "Note")], effect: .opensInterface) { self.openNote = UUID(uuidString: $0["id"]!); self.suite.openModule(m); return CommandResult("Opened") },
            Command("productivity.task", "Add task", symbol: "checkmark.circle", module: m, keywords: ["todo"], inputs: [CommandInput("title", "Task")], effect: .writesFiles, recovery: "Remove it from Tasks") { self.tasks.insert(TaskItem(title: $0["title"]!), at: 0); return CommandResult("Task added") },
            Command("productivity.focus", "Start focus session", symbol: "timer", module: m, keywords: ["concentrate"], inputs: [CommandInput("minutes", "Minutes", kind: .number, placeholder: "25")], effect: .changesSetting, recovery: "Stop timer") { let n = try minutes($0); self.timer = .init(phase: .focus, ends: .now + n * 60, length: n * 60); return CommandResult("Focusing for \(Int(n)) minutes") },
            Command("productivity.pomodoro", "Start Pomodoro", subtitle: "25 minutes of work, 5 of rest", symbol: "timer", module: m, effect: .changesSetting, recovery: "Stop timer") { _ in self.timer = .init(phase: .focus, ends: .now + 1500, length: 1500, cycles: true); return CommandResult("Pomodoro started") },
            Command("productivity.countdown", "Start countdown", symbol: "hourglass", module: m, keywords: ["timer"], inputs: [CommandInput("minutes", "Minutes", kind: .number)], effect: .changesSetting, recovery: "Stop timer") { let n = try minutes($0); self.timer = .init(phase: .countdown, ends: .now + n * 60, length: n * 60); return CommandResult("Counting down \(Int(n)) minutes") },
            Command("productivity.stopTimer", "Stop timer", symbol: "stop.circle", module: m, effect: .changesSetting, availability: { self.timer == nil ? .unavailable("No timer is running") : .available }) { _ in self.stopTimer(); return CommandResult("Timer stopped") },
            Command("productivity.stopwatch", "Start or stop stopwatch", symbol: "stopwatch", module: m, effect: .changesSetting) { _ in self.toggleStopwatch(); return CommandResult(self.stopwatch.started == nil ? "Stopped at \(Format.duration(self.elapsed(.now)))" : "Stopwatch running") },
            Command("productivity.calendar", "Show today’s calendar", symbol: "calendar", module: m, permissions: [.calendar], effect: .opensInterface) { _ in await self.loadAgenda(); self.suite.openModule(m); return CommandResult("\(self.events.count) events today") },
            Command("productivity.reminders", "Show reminders", symbol: "list.bullet", module: m, permissions: [.reminders], effect: .opensInterface) { _ in await self.loadAgenda(); self.suite.openModule(m); return CommandResult("\(self.reminders.count) open reminders") },
            Command("productivity.deleteNote", "Delete a note", symbol: "trash", module: m, inputs: [CommandInput("id", "Note")], effect: .writesFiles, recovery: "Restore deleted notes and tasks, within 30 days", preview: { i in
                guard let n = self.notes.first(where: { $0.id.uuidString == i["id"] }) else { throw Problem("That note is no longer here") }
                return CommandPreview("Delete “\(n.title)”?", changes: [Change("Note", from: "In Notes", to: "Deleted, kept for 30 days")], confirmLabel: "Delete") }) { i in
                let n = try self.remove(note: UUID(uuidString: i["id"]!) ?? UUID()); return CommandResult("Deleted “\(n.title)”", detail: "Restore deleted notes and tasks brings it back.") },
            Command("productivity.clearTasks", "Clear finished tasks", symbol: "checklist", module: m, effect: .writesFiles, recovery: "Restore deleted notes and tasks, within 30 days", availability: { self.tasks.contains(where: \.done) ? .available : .unavailable("No task is finished") }, preview: { _ in
                let d = self.tasks.filter(\.done); return CommandPreview("Clear \(d.count) finished \(d.count == 1 ? "task" : "tasks")?", changes: d.prefix(8).map { Change($0.title, from: "Finished", to: "Deleted, kept for 30 days") }, confirmLabel: "Clear") }) { _ in
                let d = self.tasks.filter(\.done); self.deleted.insert(contentsOf: d.map { .init(task: $0) }, at: 0); self.tasks.removeAll(where: \.done); return CommandResult("Cleared \(d.count)") },
            Command("productivity.restoreDeleted", "Restore deleted notes and tasks", subtitle: "From the last 30 days", symbol: "arrow.uturn.backward", module: m, effect: .writesFiles, recovery: "Delete them again", availability: { self.deleted.isEmpty ? .unavailable("Nothing was deleted in the last 30 days") : .available }) { _ in
                let d = self.deleted; self.notes = d.compactMap(\.note) + self.notes; self.tasks += d.compactMap(\.task); self.deleted = []; return CommandResult("Brought back \(d.count)") },
            Command("productivity.report", "Copy screen time report", symbol: "doc.on.clipboard", module: m, availability: { self.uses.isEmpty ? .unavailable("App usage is off, so there is nothing to report") : .available }) { _ in self.bank(.now); return CommandResult("Report ready", copyable: self.report(days: 7)) },
        ]
    }
    func search(_ q: String) async -> [SearchHit] {
        guard q.count > 2 else { return [] }
        return notes.filter { $0.text.localizedCaseInsensitiveContains(q) }.prefix(5).map { n in SearchHit(id: "note.\(n.id)", title: n.title, subtitle: "Note", symbol: "note.text", group: "Notes", score: 0.6, command: "productivity.open", inputs: ["id": n.id.uuidString]) }
    }
    func makeView() -> AnyView { AnyView(ProductivityPage(module: self)) }
}

struct StickyView: View {
    @Bindable var module: ProductivityModule; let id: UUID
    @Environment(\.theme) private var theme
    var body: some View {
        TextEditor(text: .init(get: { module.notes.first { $0.id == id }?.text ?? "" }, set: { t in if let i = module.notes.firstIndex(where: { $0.id == id }) { module.notes[i].text = t; module.notes[i].changed = .now } }))
            .scrollContentBackground(.hidden).padding(10).background(theme.raised).foregroundStyle(theme.ink).accessibilityLabel("Sticky note")
    }
}

struct ProductivityPage: View {
    @Environment(\.theme) private var theme
    @Bindable var module: ProductivityModule
    @State var tab = "Today"
    @State private var draft = ""
    @State private var open: UUID?
    @State private var preview = false
    @State private var alarmTime = Date()
    @State private var days = 7
    var body: some View {
        Page("Productivity", subtitle: module.timer.map { "\($0.phase.rawValue) in progress" }) {
            if module.timer != nil { CommandButton("productivity.stopTimer", style: .primary) } else { CommandButton("productivity.focus", style: .primary) }
        } content: {
            Picker("Section", selection: $tab) { ForEach(["Today", "Notes", "Tasks", "Timers", "Focus", "Usage"], id: \.self) { Text($0) } }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 560, alignment: .leading)
            switch tab { case "Notes": notes; case "Tasks": tasks; case "Timers": timers; case "Focus": focus; case "Usage": usage; default: today }
        }.task { await module.loadAgenda() }
        .onChange(of: module.openNote, initial: true) { if let n = module.openNote { tab = "Notes"; open = n; module.openNote = nil } }
    }
    @ViewBuilder private var clock: some View {
        if let t = module.timer {
            TimelineView(.periodic(from: .now, by: t.pausedWith == nil ? 1 : 60)) { c in
                HStack(alignment: .firstTextBaseline, spacing: Space.l) {
                    Text(Format.duration(t.remaining(c.date))).font(.system(size: 40, weight: .light).monospacedDigit())
                    VStack(alignment: .leading) { Text(t.phase.rawValue); if t.cycles { Text("Round \(t.round)").font(.caption).foregroundStyle(theme.inkSoft) } }
                    Spacer()
                    Button(t.pausedWith == nil ? "Pause" : "Resume") { t.pausedWith == nil ? module.timer?.pause(.now) : module.timer?.resume(.now) }.buttonStyle(.ws)
                }
            }.accessibilityElement(children: .combine)
        }
    }
    @ViewBuilder private var today: some View {
        clock
        Block("Agenda", note: Date.now.formatted(date: .complete, time: .omitted)) {
            if !module.suite.permissions.isGranted(.calendar) { CommandButton("productivity.calendar", title: "Connect Calendar") { _ in } }
            if !module.suite.permissions.isGranted(.reminders) { CommandButton("productivity.reminders", title: "Connect Reminders") { _ in } }
        } content: {
            let items = module.today()
            if items.isEmpty { EmptyNote("Nothing scheduled", "Tasks with a due date appear here. Calendar and Reminders appear once you connect them.") }
            ForEach(items) { i in Row(i.title, detail: i.detail) {
                HStack { Text(i.start?.formatted(date: .omitted, time: .shortened) ?? "All day"); if i.isReminder { Button("Complete") { try? module.agenda.complete(i.id); Task { await module.loadAgenda() } }.buttonStyle(.ws) } } } }
        }
        Block("World clocks") { Menu("Add") { ForEach(TimeZone.knownTimeZoneIdentifiers.filter { !module.zones.contains($0) }, id: \.self) { z in Button(z) { module.zones.append(z) } } }.fixedSize() } content: {
            TimelineView(.everyMinute) { c in ForEach(module.zones, id: \.self) { z in
                Row(z.split(separator: "/").last.map { $0.replacingOccurrences(of: "_", with: " ") } ?? z, detail: Self.offset(z, c.date)) { HStack { Text(Self.time(z, c.date)); Button("Remove") { module.zones.removeAll { $0 == z } }.buttonStyle(.ws) } } } }
        }
    }
    static func time(_ z: String, _ d: Date) -> String { var f = Date.FormatStyle(date: .omitted, time: .shortened); f.timeZone = TimeZone(identifier: z) ?? .current; return d.formatted(f) }
    static func offset(_ z: String, _ d: Date) -> String {
        let h = Double((TimeZone(identifier: z) ?? .current).secondsFromGMT(for: d) - TimeZone.current.secondsFromGMT(for: d)) / 3600
        return h == 0 ? "Same time as here" : "\(abs(h).formatted()) hours \(h > 0 ? "ahead" : "behind")"
    }
    @ViewBuilder private var notes: some View {
        if let id = open, let i = module.notes.firstIndex(where: { $0.id == id }) {
            Block(module.notes[i].title) {
                Toggle("Preview", isOn: $preview).toggleStyle(.checkbox)
                Button("Keep on screen") { module.toggleSticky(module.notes[i]) }.buttonStyle(.ws)
                CommandButton("productivity.deleteNote", title: "Delete…", inputs: ["id": id.uuidString], style: .danger)
                Button("Done") { open = nil }.buttonStyle(.ws)
            } content: {
                if preview { MarkdownText(module.notes[i].text) } else {
                    TextEditor(text: .init(get: { module.notes.first { $0.id == id }?.text ?? "" }, set: { t in if let i = module.notes.firstIndex(where: { $0.id == id }) { module.notes[i].text = t; module.notes[i].changed = .now } }))
                        .font(.body).scrollContentBackground(.hidden).padding(8).frame(minHeight: 320).background(theme.raised, in: .rect(cornerRadius: Space.radius)).accessibilityLabel("Note text")
                }
            }
        } else {
            Block("Notes", note: "Markdown, stored on this Mac") { Button("New note") { let n = Note(text: ""); module.notes.insert(n, at: 0); open = n.id }.buttonStyle(.ws) } content: {
                if module.notes.isEmpty { EmptyNote("No notes yet", "Write one here, or type “note buy cables” in the palette.") }
                ForEach(module.notes.sorted { ($0.pinned ? 1 : 0, $0.changed) > ($1.pinned ? 1 : 0, $1.changed) }) { n in
                    Row(n.title, detail: n.changed.formatted(date: .abbreviated, time: .shortened)) { HStack {
                        Button(n.pinned ? "Unpin" : "Pin") { if let i = module.notes.firstIndex(of: n) { module.notes[i].pinned.toggle() } }.buttonStyle(.ws); Button("Open") { open = n.id }.buttonStyle(.ws) } } }
            }
        }
    }
    @ViewBuilder private var tasks: some View {
        Block("Tasks", note: "\(module.tasks.filter { !$0.done }.count) open") { CommandButton("productivity.clearTasks", title: "Clear finished…") } content: {
            HStack { TextField("Add a task", text: $draft).textFieldStyle(.roundedBorder).onSubmit(add); Button("Add", action: add).buttonStyle(.ws).disabled(draft.isEmpty) }
            ForEach(module.tasks.sorted { (!$0.done ? 1 : 0, $0.created) > (!$1.done ? 1 : 0, $1.created) }) { t in
                HStack {
                    Toggle(isOn: .init(get: { t.done }, set: { v in update(t) { $0.done = v; $0.finished = v ? .now : nil } })) { Text(t.title).strikethrough(t.done).foregroundStyle(t.done ? theme.inkSoft : theme.ink) }.toggleStyle(.checkbox)
                    Spacer()
                    if let d = t.due { DatePicker("Due", selection: .init(get: { d }, set: { v in update(t) { $0.due = v } })).labelsHidden(); Button("No date") { update(t) { $0.due = nil } }.buttonStyle(.ws) } else { Button("Set due date") { update(t) { $0.due = Calendar.current.date(bySettingHour: 17, minute: 0, second: 0, of: .now) } }.buttonStyle(.ws) }
                }.padding(.vertical, 3)
            }
        }
    }
    private func add() { guard !draft.isEmpty else { return }; module.tasks.insert(TaskItem(title: draft), at: 0); draft = "" }
    private func update(_ t: TaskItem, _ f: (inout TaskItem) -> Void) { if let i = module.tasks.firstIndex(where: { $0.id == t.id }) { f(&module.tasks[i]) } }
    @ViewBuilder private var timers: some View {
        clock
        HStack { CommandButton("productivity.countdown"); CommandButton("productivity.pomodoro") }
        Block("Stopwatch") { Button("Lap") { module.lap() }.buttonStyle(.ws).disabled(module.stopwatch.started == nil); Button("Reset") { module.stopwatch = (nil, 0, []) }.buttonStyle(.ws); CommandButton("productivity.stopwatch", title: module.stopwatch.started == nil ? "Start" : "Stop") } content: {
            TimelineView(.periodic(from: .now, by: module.stopwatch.started == nil ? 3600 : 0.1)) { c in Text(String(format: "%@.%d", Format.duration(module.elapsed(c.date).rounded(.down)), Int(module.elapsed(c.date) * 10) % 10)).font(.title.monospacedDigit()) }
            ForEach(Array(module.stopwatch.laps.enumerated()), id: \.offset) { Row("Lap \($0 + 1)", value: Format.duration($1)) }
        }
        Block("Alarms", note: "Ring while Workstation is running and the Mac is awake") { DatePicker("Time", selection: $alarmTime, displayedComponents: .hourAndMinute).labelsHidden()
            Button("Add alarm") { let c = Calendar.current.dateComponents([.hour, .minute], from: alarmTime); module.alarms.append(Alarm(hour: c.hour!, minute: c.minute!, label: "Alarm")) }.buttonStyle(.ws) } content: {
            if module.alarms.isEmpty { EmptyNote("No alarms", "Pick a time and add one.") }
            ForEach(module.alarms) { a in Row(String(format: "%02d:%02d", a.hour, a.minute), detail: a.label) { HStack { Toggle("On", isOn: .init(get: { a.on }, set: { v in if let i = module.alarms.firstIndex(of: a) { module.alarms[i].on = v } })).toggleStyle(.switch).labelsHidden(); Button("Remove") { module.alarms.removeAll { $0.id == a.id } }.buttonStyle(.ws) } } }
        }
    }
    @ViewBuilder private var focus: some View {
        clock
        Block("Apps to hide while focusing", note: "They are hidden, never quit") {
            Menu("Add app") { ForEach(module.suite.isIsolated ? [] : NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && !module.blocked.contains($0.bundleIdentifier ?? "") }, id: \.processIdentifier) { a in Button(a.localizedName ?? "App") { if let b = a.bundleIdentifier { module.blocked.append(b) } } } }.fixedSize() } content: {
            if module.blocked.isEmpty { EmptyNote("No apps chosen", "Open an app you want out of the way, then add it here.") }
            ForEach(module.blocked, id: \.self) { b in Row(b) { Button("Remove") { module.blocked.removeAll { $0 == b } }.buttonStyle(.ws) } }
        }
        Block("Websites") { EmptyNote("Website blocking is not available", "It needs a Safari extension or a signed network filter. Editing system host files would require administrator access, so Workstation does not do it.") }
        Block("Focus history") {
            if module.sessions.isEmpty { EmptyNote("No sessions yet", "Finished sessions are listed here.") }
            ForEach(module.sessions.prefix(20)) { s in Row(s.date.formatted(date: .abbreviated, time: .shortened), detail: s.completed ? "Completed" : "Stopped early") { Text("\(Int(s.minutes)) min") } }
        }
    }
    @ViewBuilder private var usage: some View {
        Block("App usage", note: "App names and time only. Kept for 90 days.") { Toggle("Record", isOn: $module.usageOn).toggleStyle(.switch); CommandButton("productivity.report") } content: {
            Picker("Period", selection: $days) { Text("Today").tag(1); Text("7 days").tag(7); Text("30 days").tag(30) }.pickerStyle(.segmented).frame(width: 260).labelsHidden()
            let t = module.usageTotals(days: days), top = t.first?.seconds ?? 1
            if t.isEmpty { EmptyNote("Nothing recorded", module.usageOn ? "Time appears after you switch between apps." : "Recording is off.") }
            ForEach(t.prefix(20), id: \.name) { u in HStack { Text(u.name).frame(width: 160, alignment: .leading).lineLimit(1); Meter(u.seconds / top); Text(Format.duration(u.seconds)).monospacedDigit().frame(width: 80, alignment: .trailing) }.padding(.vertical, 3) }
        }
    }
}

/// Headings, lists, checkboxes, quotes and code. Inline styles come from Foundation.
struct MarkdownText: View {
    @Environment(\.theme) private var theme
    enum Line: Equatable { case heading(Int, String), bullet(String), check(Bool, String), quote(String), code(String), text(String), gap }
    let lines: [Line]
    init(_ s: String) { lines = Self.parse(s) }
    static func parse(_ s: String) -> [Line] {
        var out: [Line] = [], code: [String]?
        for raw in s.components(separatedBy: "\n") {
            if raw.hasPrefix("```") { if let c = code { out.append(.code(c.joined(separator: "\n"))); code = nil } else { code = [] }; continue }
            if code != nil { code!.append(raw); continue }
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.isEmpty { out.append(.gap) }
            else if let m = l.wholeMatch(of: /(#{1,6})\s+(.+)/) { out.append(.heading(m.1.count, String(m.2))) }
            else if let m = l.wholeMatch(of: /[-*]\s+\[([ xX])\]\s+(.+)/) { out.append(.check(m.1 != " ", String(m.2))) }
            else if let m = l.wholeMatch(of: /[-*]\s+(.+)/) { out.append(.bullet(String(m.1))) }
            else if l.hasPrefix(">") { out.append(.quote(l.dropFirst().trimmingCharacters(in: .whitespaces))) }
            else { out.append(.text(l)) }
        }
        if let c = code { out.append(.code(c.joined(separator: "\n"))) }
        return out
    }
    private func inline(_ s: String) -> Text { Text((try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)) }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) { ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
            switch l {
            case .heading(let n, let t): inline(t).font(n == 1 ? .title2.weight(.semibold) : n == 2 ? .title3.weight(.semibold) : .headline)
            case .bullet(let t): HStack(alignment: .firstTextBaseline) { Text("•"); inline(t) }
            case .check(let on, let t): Label { inline(t) } icon: { Image(systemName: on ? "checkmark.square" : "square") }.accessibilityValue(on ? "Done" : "Not done")
            case .quote(let t): inline(t).foregroundStyle(theme.inkSoft).padding(.leading, 10).overlay(alignment: .leading) { Rectangle().fill(theme.line).frame(width: 2) }
            case .code(let t): Text(t).font(.body.monospaced()).padding(8).frame(maxWidth: .infinity, alignment: .leading).background(theme.raised, in: .rect(cornerRadius: 6))
            case .text(let t): inline(t); case .gap: Spacer().frame(height: 4)
            }
        } }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }
}
