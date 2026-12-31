import Foundation

/// A screen in top-left global coordinates, the space Accessibility uses.
struct DisplayInfo: Codable, Equatable, Identifiable, Sendable {
    /// CGDisplayCreateUUIDFromDisplayID, which survives replugging.
    var id: String, name: String, frame: CGRect, visible: CGRect
    var isUltrawide: Bool { visible.width / max(visible.height, 1) >= 2.1 }
}

enum Placement: String, CaseIterable, Codable, Identifiable, Sendable {
    case left, right, top, bottom, topLeft, topRight, bottomLeft, bottomRight
    case leftThird, centerThird, rightThird, leftTwoThirds, rightTwoThirds
    case topLeftSixth, topCenterSixth, topRightSixth, bottomLeftSixth, bottomCenterSixth, bottomRightSixth
    case leftQuarter, centerHalf, rightQuarter
    case maximize
    var id: String { rawValue }
    enum Family: String, CaseIterable { case halves = "Halves", quarters = "Quarters", thirds = "Thirds", sixths = "Sixths", wide = "Ultrawide" }
    var family: Family? {
        switch self {
        case .left, .right, .top, .bottom: .halves
        case .topLeft, .topRight, .bottomLeft, .bottomRight: .quarters
        case .leftThird, .centerThird, .rightThird, .leftTwoThirds, .rightTwoThirds: .thirds
        case .leftQuarter, .centerHalf, .rightQuarter: .wide
        case .maximize: nil
        default: .sixths
        }
    }
    var title: String {
        switch self {
        case .left: "Left half"; case .right: "Right half"; case .top: "Top half"; case .bottom: "Bottom half"
        case .topLeft: "Top left quarter"; case .topRight: "Top right quarter"; case .bottomLeft: "Bottom left quarter"; case .bottomRight: "Bottom right quarter"
        case .leftThird: "Left third"; case .centerThird: "Center third"; case .rightThird: "Right third"
        case .leftTwoThirds: "Left two thirds"; case .rightTwoThirds: "Right two thirds"
        case .topLeftSixth: "Top left sixth"; case .topCenterSixth: "Top center sixth"; case .topRightSixth: "Top right sixth"
        case .bottomLeftSixth: "Bottom left sixth"; case .bottomCenterSixth: "Bottom center sixth"; case .bottomRightSixth: "Bottom right sixth"
        case .leftQuarter: "Left side column"; case .centerHalf: "Wide center column"; case .rightQuarter: "Right side column"
        case .maximize: "Maximize"
        }
    }
    /// Fraction of the visible area, origin top left.
    var unit: CGRect {
        func r(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> CGRect { .init(x: x, y: y, width: w, height: h) }
        let t = 1.0 / 3
        switch self {
        case .left: return r(0, 0, 0.5, 1); case .right: return r(0.5, 0, 0.5, 1)
        case .top: return r(0, 0, 1, 0.5); case .bottom: return r(0, 0.5, 1, 0.5)
        case .topLeft: return r(0, 0, 0.5, 0.5); case .topRight: return r(0.5, 0, 0.5, 0.5)
        case .bottomLeft: return r(0, 0.5, 0.5, 0.5); case .bottomRight: return r(0.5, 0.5, 0.5, 0.5)
        case .leftThird: return r(0, 0, t, 1); case .centerThird: return r(t, 0, t, 1); case .rightThird: return r(2 * t, 0, t, 1)
        case .leftTwoThirds: return r(0, 0, 2 * t, 1); case .rightTwoThirds: return r(t, 0, 2 * t, 1)
        case .topLeftSixth: return r(0, 0, t, 0.5); case .topCenterSixth: return r(t, 0, t, 0.5); case .topRightSixth: return r(2 * t, 0, t, 0.5)
        case .bottomLeftSixth: return r(0, 0.5, t, 0.5); case .bottomCenterSixth: return r(t, 0.5, t, 0.5); case .bottomRightSixth: return r(2 * t, 0.5, t, 0.5)
        case .leftQuarter: return r(0, 0, 0.25, 1); case .centerHalf: return r(0.25, 0, 0.5, 1); case .rightQuarter: return r(0.75, 0, 0.25, 1)
        case .maximize: return r(0, 0, 1, 1)
        }
    }
}

enum Tiling {
    /// Rounds edges, not sizes, so neighbours always meet exactly. `gap` is the space between windows and at the screen edge.
    static func frame(_ unit: CGRect, in area: CGRect, gap: CGFloat = 0) -> CGRect {
        let a = area.insetBy(dx: gap / 2, dy: gap / 2)
        let x0 = (a.minX + a.width * unit.minX).rounded(), x1 = (a.minX + a.width * unit.maxX).rounded()
        let y0 = (a.minY + a.height * unit.minY).rounded(), y1 = (a.minY + a.height * unit.maxY).rounded()
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0).insetBy(dx: gap / 2, dy: gap / 2)
    }
    static func unit(of frame: CGRect, in area: CGRect) -> CGRect {
        CGRect(x: (frame.minX - area.minX) / area.width, y: (frame.minY - area.minY) / area.height, width: frame.width / area.width, height: frame.height / area.height)
    }
    static func centered(_ size: CGSize, in area: CGRect) -> CGRect {
        let s = CGSize(width: min(size.width, area.width), height: min(size.height, area.height))
        return CGRect(x: (area.midX - s.width / 2).rounded(), y: (area.midY - s.height / 2).rounded(), width: s.width, height: s.height)
    }
    /// Keeps relative position and size. The result always fits the target.
    static func move(_ frame: CGRect, from a: CGRect, to b: CGRect) -> CGRect { clamp(Self.frame(unit(of: frame, in: a), in: b), to: b) }
    static func clamp(_ f: CGRect, to area: CGRect) -> CGRect {
        let w = min(f.width, area.width), h = min(f.height, area.height)
        return CGRect(x: min(max(f.minX, area.minX), area.maxX - w), y: min(max(f.minY, area.minY), area.maxY - h), width: w, height: h)
    }
    /// Percentages such as "60" or fractions such as "0.6" or "3/5".
    static func fraction(_ s: String) -> Double? {
        let t = s.trimmingCharacters(in: .whitespaces.union(.init(charactersIn: "%")))
        let p = t.split(separator: "/").compactMap { Double($0) }
        let v: Double? = p.count == 2 && p[1] != 0 ? p[0] / p[1] : p.count == 1 && !t.contains("/") ? (p[0] > 1 ? p[0] / 100 : p[0]) : nil
        return v.flatMap { $0 >= 0 && $0 <= 1 ? $0 : nil }
    }
    static func display(for frame: CGRect, in displays: [DisplayInfo]) -> DisplayInfo? {
        func area(_ d: DisplayInfo) -> CGFloat { let i = d.frame.intersection(frame); return i.isNull ? 0 : i.width * i.height }
        guard let best = displays.max(by: { area($0) < area($1) }) else { return nil }
        if area(best) > 0 { return best }
        func distance(_ d: DisplayInfo) -> CGFloat { hypot(d.frame.midX - frame.midX, d.frame.midY - frame.midY) }
        return displays.min { distance($0) < distance($1) }
    }
    /// Where a drag to this point would snap. Corners win over edges. The bottom edge is left to the Dock.
    static func snap(at p: CGPoint, on d: DisplayInfo, margin: CGFloat = 6, corner: CGFloat = 120) -> Placement? {
        let f = d.frame
        guard f.insetBy(dx: -1, dy: -1).contains(p) else { return nil }
        let l = p.x <= f.minX + margin, r = p.x >= f.maxX - margin, t = p.y <= f.minY + margin
        guard l || r || t else { return nil }
        let nearL = p.x < f.minX + corner, nearR = p.x > f.maxX - corner, nearT = p.y < f.minY + corner, nearB = p.y > f.maxY - corner
        if nearL && nearT { return .topLeft }; if nearR && nearT { return .topRight }
        if l && nearB { return .bottomLeft }; if r && nearB { return .bottomRight }
        return t ? .maximize : l ? .left : .right
    }
    static func flip(_ r: CGRect, mainHeight: CGFloat) -> CGRect { CGRect(x: r.minX, y: mainHeight - r.maxY, width: r.width, height: r.height) }
}

struct SavedWindow: Codable, Equatable, Sendable { var bundle: String, app: String, title: String, order: Int, display: String, unit: CGRect }
struct SavedLayout: Codable, Equatable, Identifiable, Sendable {
    var id = UUID(); var name: String; var date = Date.now; var displays: [DisplayInfo], windows: [SavedWindow]; var restoresAutomatically = false
    var fingerprint: Set<String> { Set(displays.map(\.id)) }
}

struct RestorePlan: Equatable, Sendable {
    struct Step: Equatable, Sendable { var window: WindowInfo, target: CGRect, moved: Bool }
    var steps: [Step] = [], missingDisplays: [String] = [], missingApps: [String] = []
    var note: String? {
        var s: [String] = []
        if !missingDisplays.isEmpty { s.append("\(missingDisplays.joined(separator: ", ")) is not connected, so its windows go to the main display.") }
        if !missingApps.isEmpty { s.append("Not open: \(missingApps.joined(separator: ", ")).") }
        return s.isEmpty ? nil : s.joined(separator: " ")
    }
    /// Pure. Windows match by title first, then by order within the app. A missing display falls back to the first one.
    static func make(_ layout: SavedLayout, windows: [WindowInfo], displays: [DisplayInfo]) -> RestorePlan {
        var plan = RestorePlan(); guard let main = displays.first else { return plan }
        var free = windows
        let wanted = layout.windows.sorted { $0.order < $1.order }
        var pairs: [(SavedWindow, WindowInfo)] = [], rest: [SavedWindow] = []
        for s in wanted {
            if let i = free.firstIndex(where: { $0.bundle == s.bundle && $0.title == s.title && !s.title.isEmpty }) { pairs.append((s, free.remove(at: i))) } else { rest.append(s) }
        }
        for s in rest {
            if let i = free.firstIndex(where: { $0.bundle == s.bundle }) { pairs.append((s, free.remove(at: i))) }
            else if !windows.contains(where: { $0.bundle == s.bundle }), !plan.missingApps.contains(s.app) { plan.missingApps.append(s.app) }
        }
        for (s, w) in pairs {
            let d = displays.first { $0.id == s.display }
            if d == nil {
                let name = layout.displays.first { $0.id == s.display }?.name ?? "A display"
                if !plan.missingDisplays.contains(name) { plan.missingDisplays.append(name) }
            }
            let area = (d ?? main).visible, target = Tiling.clamp(Tiling.frame(s.unit, in: area), to: area)
            plan.steps.append(.init(window: w, target: target, moved: d == nil))
        }
        return plan
    }
}

struct WindowRule: Codable, Equatable, Identifiable, Sendable { var id: String { bundle }; var bundle: String, app: String, placement: Placement, display: String? }
struct WindowGroup: Codable, Equatable, Identifiable, Sendable { var id = UUID(); var name: String, bundles: [String] }
