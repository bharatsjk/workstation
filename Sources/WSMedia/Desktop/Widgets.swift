import AppKit
import SwiftUI
import WSCore

struct DesktopWidget: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable { case clock, worldClock, calendar, stats, visualizer
        var title: String { switch self { case .clock: "Clock"; case .worldClock: "World clock"; case .calendar: "Calendar"; case .stats: "System readings"; case .visualizer: "Audio visualizer" } }
        var size: CGSize { switch self { case .clock: .init(width: 220, height: 110); case .worldClock: .init(width: 240, height: 130); case .calendar: .init(width: 230, height: 230); case .stats: .init(width: 250, height: 190); case .visualizer: .init(width: 260, height: 100) } }
    }
    var id = UUID(); var kind: Kind, x = 80.0, y = 80.0, zones: [String] = ["Europe/London", "America/New_York", "Asia/Tokyo"]
    init(_ kind: Kind) { self.kind = kind }
}

struct WidgetView: View {
    @Environment(\.theme) private var theme
    @Environment(Suite.self) private var suite
    let widget: DesktopWidget
    var body: some View {
        Group {
            switch widget.kind {
            case .clock: TimelineView(.everyMinute) { t in VStack(alignment: .leading, spacing: 2) { Text(t.date, format: .dateTime.hour().minute()).font(.system(size: 44, weight: .light)).monospacedDigit(); Text(t.date, format: .dateTime.weekday(.wide).day().month(.wide)).foregroundStyle(theme.inkSoft) } }
            case .worldClock: TimelineView(.everyMinute) { t in VStack(spacing: 6) { ForEach(widget.zones, id: \.self) { z in if let zone = TimeZone(identifier: z) { HStack { Text(z.split(separator: "/").last.map { $0.replacingOccurrences(of: "_", with: " ") } ?? z); Spacer(); Text(Self.time(t.date, zone)).monospacedDigit() } } } } }
            case .calendar: TimelineView(.everyMinute) { MonthView(date: $0.date) }
            case .stats: StatsView(id: widget.id.uuidString)
            case .visualizer: if let a = suite.host.module(AudioModule.self), !a.routes.isEmpty { VisualizerView(model: a.visualizer) } else { Text("Start sound routing on the Audio page to see levels here.").font(.callout).foregroundStyle(theme.inkSoft) }
            }
        }.padding(14).frame(width: widget.kind.size.width, height: widget.kind.size.height, alignment: .leading).foregroundStyle(theme.ink).background(theme.base.opacity(0.92), in: .rect(cornerRadius: 12)).overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.line))
    }
    static func time(_ d: Date, _ z: TimeZone) -> String { var f = Date.FormatStyle(date: .omitted, time: .shortened); f.timeZone = z; return d.formatted(f) }
}
struct MonthView: View {
    @Environment(\.theme) private var theme; let date: Date
    var body: some View {
        let cal = Calendar.current, today = cal.component(.day, from: date), names = cal.veryShortStandaloneWeekdaySymbols, lead = cal.firstWeekday - 1
        VStack(alignment: .leading, spacing: 6) {
            Text(date, format: .dateTime.month(.wide).year()).font(.headline)
            Grid(horizontalSpacing: 4, verticalSpacing: 4) {
                GridRow { ForEach(0..<7, id: \.self) { Text(names[($0 + lead) % 7]).font(.caption2).foregroundStyle(theme.inkSoft).frame(maxWidth: .infinity) } }
                ForEach(Array(MonthGrid.weeks(of: date).enumerated()), id: \.offset) { _, w in GridRow { ForEach(0..<7, id: \.self) { i in Text(w[i].map(String.init) ?? "").font(.callout.weight(w[i] == today ? .bold : .regular).monospacedDigit()).frame(maxWidth: .infinity, minHeight: 20).overlay { if w[i] == today { RoundedRectangle(cornerRadius: 4).strokeBorder(theme.accent) } } } } }
            }
        }
    }
}
/// Counts as a viewer only while it can be seen, so covered widgets do not keep sampling alive.
private struct StatsView: View {
    @Environment(\.theme) private var theme
    @Environment(Suite.self) private var suite; let id: String
    var body: some View {
        let list = suite.readings.values.values.sorted { $0.id < $1.id }.prefix(5)
        VStack(alignment: .leading, spacing: 6) {
            if list.isEmpty { Text("Turn on the monitor to see readings.").font(.callout).foregroundStyle(theme.inkSoft) }
            ForEach(list) { r in HStack { Text(r.label).foregroundStyle(theme.inkSoft); Spacer(); Text(r.value ?? "Unavailable").monospacedDigit() }.font(.callout) }
        }.background(OnScreen { $0 ? suite.readings.attach("widget." + id, always: true) : suite.readings.detach("widget." + id) })
    }
}

/// Follows the pointer with one small window. Exists only while the effect is on.
@MainActor final class CursorEffect {
    private var panel: FloatingPanel?, monitors: [Any] = [], ring = CAShapeLayer(), pulse: Task<Void, Never>?
    var isOn: Bool { !monitors.isEmpty }
    private func make() -> FloatingPanel {
        let p = FloatingPanel(CGRect(x: 0, y: 0, width: 120, height: 120), level: .screenSaver, movable: false), v = NSView(); p.ignoresMouseEvents = true; p.hasShadow = false; v.wantsLayer = true
        ring = CAShapeLayer(); ring.frame = CGRect(x: 0, y: 0, width: 120, height: 120); ring.path = CGPath(ellipseIn: CGRect(x: 38, y: 38, width: 44, height: 44), transform: nil); ring.fillColor = NSColor(srgbRed: 0.78, green: 0.68, blue: 0.51, alpha: 0.18).cgColor; ring.strokeColor = NSColor(srgbRed: 0.78, green: 0.68, blue: 0.51, alpha: 0.95).cgColor; ring.lineWidth = 2; v.layer?.addSublayer(ring); p.contentView = v; return p
    }
    private func follow() { let m = NSEvent.mouseLocation; panel?.setFrameOrigin(CGPoint(x: m.x - 60, y: m.y - 60)) }
    private func ripple(to k: CGFloat = 1.6) { let a = CABasicAnimation(keyPath: "transform.scale"); a.fromValue = k; a.toValue = 1; a.duration = 0.3; a.timingFunction = .init(name: .easeOut); if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { ring.add(a, forKey: "r") } }
    func start() {
        guard !isOn else { return }; pulse?.cancel(); panel?.close(); let p = make(); panel = p; follow(); p.orderFrontRegardless()
        let on: @MainActor (NSEvent) -> Void = { [weak self] e in self?.follow(); if e.type == .leftMouseDown || e.type == .rightMouseDown { self?.ripple() } }, mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseDown, .rightMouseDown]
        if let g = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { e in MainActor.assumeIsolated { on(e) } }) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { on($0); return $0 }) { monitors.append(l) }
    }
    /// One second ring for a pointer you have lost.
    func find() { if isOn { ripple(to: 2.6); return }; panel?.close(); let p = make(); panel = p; follow(); p.orderFrontRegardless(); ripple(to: 2.6); pulse = Task { [weak self] in try? await Task.sleep(for: .seconds(1.2)); if !Task.isCancelled { self?.stop() } } }
    func stop() { pulse?.cancel(); pulse = nil; monitors.forEach(NSEvent.removeMonitor); monitors = []; panel?.close(); panel = nil }
}
