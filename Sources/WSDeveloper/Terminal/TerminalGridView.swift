import AppKit
import SwiftUI
import WSCore

/// Draws a terminal and turns keys into bytes. Draws only when output, size or selection changes.
final class TerminalGridView: NSView, NSTextInputClient {
    var process: TerminalProcess? { didSet { offset = 0; selection = nil; fit() } }
    var theme = TerminalTheme.all[1] { didSet { if theme != oldValue { colors = [:]; needsDisplay = true } } }
    var fontSize: CGFloat = 13 { didSet { if fontSize != oldValue { measure() } } }
    var onInput: ([UInt8]) -> Void = { _ in }
    var onFocus: () -> Void = {}
    private var fonts: [NSFont] = []
    private var cell = CGSize(width: 8, height: 16)
    private var ascent: CGFloat = 12
    private var colors: [UInt32: NSColor] = [:]
    /// Lines scrolled back from the bottom.
    private var offset = 0
    private var scrollRest: CGFloat = 0
    private var lastOff = 0
    private var selection: (Int, Int, Int, Int)? = nil
    private var anchor: (Int, Int)? = nil
    private var marked = ""
    private let inset: CGFloat = 8

    override init(frame: NSRect) { super.init(frame: frame); measure(); setAccessibilityRole(.textArea); setAccessibilityLabel("Terminal") }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; onFocus(); return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }
    override func accessibilityValue() -> Any? { process?.snapshot { $0.text } }

    private func measure() {
        let base = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular), bold = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .bold), m = NSFontManager.shared
        fonts = [base, bold, m.convert(base, toHaveTrait: .italicFontMask), m.convert(bold, toHaveTrait: .italicFontMask)]
        cell = CGSize(width: ("M" as NSString).size(withAttributes: [.font: base]).width, height: ceil(base.ascender - base.descender + base.leading) + 2); ascent = ceil(base.ascender) + 1
        fit(); needsDisplay = true
    }
    override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); fit() }
    private func fit() {
        let c = Int((bounds.width - inset * 2) / cell.width), r = Int((bounds.height - inset * 2) / cell.height)
        if c > 4, r > 1 { process?.resize(cols: c, rows: r) }
        needsDisplay = true
    }
    func outputArrived() {
        // Hold the view still while the reader is scrolled back.
        if let off = process?.snapshot({ $0.scrolledOff }) { if offset > 0 { offset += max(0, off - lastOff) }; lastOff = off }
        needsDisplay = true
    }
    private func color(_ v: UInt32) -> NSColor {
        if let c = colors[v] { return c }
        let c = NSColor(srgbRed: Double(v >> 16 & 255) / 255, green: Double(v >> 8 & 255) / 255, blue: Double(v & 255) / 255, alpha: 1)
        if colors.count > 4096 { colors = [:] }; colors[v] = c; return c
    }

    /// Rows on screen now, taken in one lock.
    private func visible() -> (rows: [[TermCell]], first: Int, cursor: (Int, Int)?)? {
        process?.snapshot { s in
            offset = min(offset, s.usesAlternate ? 0 : s.scrollback.count)
            let first = s.scrollback.count - offset
            let rows = (first..<first + s.rows).map { $0 < s.scrollback.count ? s.scrollback[$0] : s.grid[$0 - s.scrollback.count] }
            return (rows, first, s.cursorVisible && offset == 0 ? (s.cursorRow, s.cursorCol) : nil)
        }
    }
    override func draw(_ dirty: NSRect) {
        color(theme.background).setFill(); bounds.fill()
        guard let (rows, first, cursor) = visible(), let ctx = NSGraphicsContext.current?.cgContext else { return }
        for (r, line) in rows.enumerated() {
            let y = inset + CGFloat(r) * cell.height
            guard y < bounds.height else { break }
            var c = 0
            while c < line.count {
                // One run is same-styled ASCII, or a single other character so columns never drift.
                let style = line[c].style; var end = c + 1
                if line[c].scalar.isASCII { while end < line.count, line[end].style == style, line[end].scalar.isASCII, line[end].width == 1 { end += 1 } } else if line[c].width == 2 { end = min(c + 2, line.count) }
                var fg = theme.color(style.fg, standard: theme.text), bg = theme.color(style.bg, standard: theme.background)
                if style.attributes.contains(.bold), case .indexed(let n) = style.fg, n < 8 { fg = theme.ansi[Int(n) + 8] }
                if style.attributes.contains(.inverse) { swap(&fg, &bg) }
                let rect = CGRect(x: inset + CGFloat(c) * cell.width, y: y, width: CGFloat(end - c) * cell.width, height: cell.height)
                if bg != theme.background { color(bg).setFill(); rect.fill() }
                var u = String.UnicodeScalarView(); for x in line[c..<end] where x.width > 0 { u.append(x.scalar) }
                let s = String(u)
                if !style.attributes.contains(.hidden), s.contains(where: { $0 != " " }) || !style.attributes.isDisjoint(with: [.underline, .strike]) {
                    var a: [NSAttributedString.Key: Any] = [.font: fonts[(style.attributes.contains(.bold) ? 1 : 0) + (style.attributes.contains(.italic) ? 2 : 0)], .foregroundColor: color(fg).withAlphaComponent(style.attributes.contains(.dim) ? 0.65 : 1), .ligature: 0]
                    if style.attributes.contains(.underline) { a[.underlineStyle] = 1 }; if style.attributes.contains(.strike) { a[.strikethroughStyle] = 1 }
                    drawLine(NSAttributedString(string: s, attributes: a), at: CGPoint(x: rect.minX, y: y + ascent), ctx)
                }
                c = end
            }
            if let sel = selected(row: first + r, count: max(line.count, 1)) {
                color(theme.cursor).withAlphaComponent(0.3).setFill()
                NSRect(x: inset + CGFloat(sel.lowerBound) * cell.width, y: y, width: CGFloat(sel.count) * cell.width, height: cell.height).fill(using: .sourceOver)
            }
        }
        if let (r, c) = cursor {
            let rect = CGRect(x: inset + CGFloat(c) * cell.width, y: inset + CGFloat(r) * cell.height, width: cell.width, height: cell.height)
            color(theme.cursor).set()
            if window?.firstResponder === self, window?.isKeyWindow == true { rect.fill(using: .sourceOver)
                if marked.isEmpty { drawLine(NSAttributedString(string: String(rows[r][c].scalar), attributes: [.font: fonts[0], .foregroundColor: color(theme.background)]), at: CGPoint(x: rect.minX, y: rect.minY + ascent), ctx) }
            } else { NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)).stroke() }
            if !marked.isEmpty { drawLine(NSAttributedString(string: marked, attributes: [.font: fonts[0], .foregroundColor: color(theme.text), .underlineStyle: 1]), at: CGPoint(x: rect.minX, y: rect.minY + ascent), ctx) }
        }
    }
    private func drawLine(_ s: NSAttributedString, at p: CGPoint, _ ctx: CGContext) {
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1); ctx.textPosition = p; CTLineDraw(CTLineCreateWithAttributedString(s), ctx)
    }

    // MARK: Keyboard
    private func send(_ b: [UInt8]) { if offset != 0 { offset = 0 }; selection = nil; needsDisplay = true; process?.write(b); onInput(b) }
    override func keyDown(with e: NSEvent) {
        if !marked.isEmpty { interpretKeyEvents([e]); return }
        let f = e.modifierFlags, shift = f.contains(.shift), opt = f.contains(.option), ctl = f.contains(.control)
        if f.contains(.command) { super.keyDown(with: e); return }
        let keys: [UInt16: TermKey] = [126: .up, 125: .down, 123: .left, 124: .right, 115: .home, 119: .end, 116: .pageUp, 121: .pageDown, 117: .forwardDelete, 51: .backspace, 36: .enter, 76: .enter, 53: .escape, 48: shift ? .backTab : .tab,
            122: .function(1), 120: .function(2), 99: .function(3), 118: .function(4), 96: .function(5), 97: .function(6), 98: .function(7), 100: .function(8), 101: .function(9), 109: .function(10), 103: .function(11), 111: .function(12)]
        if let k = keys[e.keyCode] {
            if shift, e.keyCode == 116 { scroll(by: bounds.height / cell.height - 2); return }
            if shift, e.keyCode == 121 { scroll(by: 2 - bounds.height / cell.height); return }
            send(k.bytes(app: process?.snapshot { $0.appCursorKeys } ?? false, shift: shift, option: opt, control: ctl)); return
        }
        if ctl, let c = e.charactersIgnoringModifiers?.unicodeScalars.first, let b = TermKey.control(c) { send(opt ? [0x1B, b] : [b]); return }
        interpretKeyEvents([e])
    }
    override func doCommand(by selector: Selector) {}
    func insertText(_ string: Any, replacementRange: NSRange) { marked = ""; send(Array(((string as? NSAttributedString)?.string ?? string as? String ?? "").utf8)) }
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) { marked = (string as? NSAttributedString)?.string ?? string as? String ?? ""; needsDisplay = true }
    func unmarkText() { marked = ""; needsDisplay = true }
    func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
    func markedRange() -> NSRange { marked.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: 0, length: marked.utf16.count) }
    func hasMarkedText() -> Bool { !marked.isEmpty }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func characterIndex(for point: NSPoint) -> Int { 0 }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let (r, c) = process?.snapshot { ($0.cursorRow, $0.cursorCol) } ?? (0, 0)
        return window?.convertToScreen(convert(NSRect(x: inset + CGFloat(c) * cell.width, y: inset + CGFloat(r) * cell.height, width: cell.width, height: cell.height), to: nil)) ?? .zero
    }

    // MARK: Mouse, selection, scrolling
    private func spot(_ e: NSEvent) -> (Int, Int) {
        let p = convert(e.locationInWindow, from: nil), first = process?.snapshot { $0.scrollback.count - offset } ?? 0
        return (first + max(0, Int((p.y - inset) / cell.height)), max(0, Int((p.x - inset) / cell.width)))
    }
    private func selected(row: Int, count: Int) -> Range<Int>? {
        guard let (r0, c0, r1, c1) = selection, (r0...r1).contains(row) else { return nil }
        let a = row == r0 ? c0 : 0, b = row == r1 ? c1 + 1 : count; return a < b ? a..<b : nil
    }
    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self); anchor = spot(e); selection = nil
        if e.clickCount == 2, let a = anchor, let line = line(a.0), a.1 < line.count {
            func word(_ i: Int) -> Bool { line[i].scalar.properties.isAlphabetic || "0123456789_-./~".unicodeScalars.contains(line[i].scalar) }
            var lo = a.1, hi = a.1; if word(lo) { while lo > 0, word(lo - 1) { lo -= 1 }; while hi + 1 < line.count, word(hi + 1) { hi += 1 } }
            selection = (a.0, lo, a.0, hi)
        } else if e.clickCount == 3, let a = anchor { selection = (a.0, 0, a.0, 999) }
        needsDisplay = true
    }
    override func mouseDragged(with e: NSEvent) {
        guard let a = anchor else { return }; let b = spot(e)
        selection = a <= b ? (a.0, a.1, b.0, b.1) : (b.0, b.1, a.0, a.1); needsDisplay = true
    }
    private func line(_ i: Int) -> [TermCell]? { process?.snapshot { s in i < s.scrollback.count ? s.scrollback[i] : i - s.scrollback.count < s.rows ? s.grid[i - s.scrollback.count] : nil } }
    var selectedText: String? {
        guard let (r0, _, r1, _) = selection else { return nil }
        return (r0...r1).map { r in guard let l = line(r), let s = selected(row: r, count: l.count) else { return "" }; return TerminalScreen.text(Array(l[min(s.lowerBound, l.count)..<min(s.upperBound, l.count)])) }.joined(separator: "\n")
    }
    private func scroll(by lines: CGFloat) { offset = max(0, offset + Int(lines)); needsDisplay = true }
    override func scrollWheel(with e: NSEvent) {
        scrollRest += e.hasPreciseScrollingDeltas ? e.scrollingDeltaY / cell.height : e.scrollingDeltaY * 3
        let n = scrollRest.rounded(.towardZero); guard n != 0 else { return }; scrollRest -= n
        // Full-screen programs have no scrollback. Send arrows instead.
        if let s = process?.snapshot({ ($0.usesAlternate, $0.appCursorKeys) }), s.0 { for _ in 0..<min(Int(abs(n)), 10) { process?.write((n > 0 ? TermKey.up : .down).bytes(app: s.1)) } } else { scroll(by: n) }
    }
    @objc func copy(_ sender: Any?) { if let t = selectedText, !t.isEmpty { Clipboard.copy(t) } }
    @objc func paste(_ sender: Any?) { if let s = NSPasteboard.general.string(forType: .string) { send(TermKey.paste(s, bracketed: process?.snapshot { $0.bracketedPaste } ?? false)) } }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard window?.firstResponder === self, e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else { return super.performKeyEquivalent(with: e) }
        switch e.charactersIgnoringModifiers { case "c": copy(nil); return true; case "v": paste(nil); return true
        case "k": process?.mutate { $0.clearScrollback() }; process?.write([12]); return true
        default: return super.performKeyEquivalent(with: e) }
    }
}

struct TerminalGrid: NSViewRepresentable {
    let pane: TerminalPane, theme: TerminalTheme, fontSize: CGFloat, focused: Bool, onFocus: () -> Void
    func makeNSView(context: Context) -> TerminalGridView {
        let v = TerminalGridView(); update(v); pane.view = v
        if focused { DispatchQueue.main.async { v.window?.makeFirstResponder(v) } }
        return v
    }
    func updateNSView(_ v: TerminalGridView, context: Context) { update(v) }
    private func update(_ v: TerminalGridView) {
        if v.process !== pane.process { v.process = pane.process }
        v.theme = theme; v.fontSize = fontSize; v.onFocus = onFocus; v.onInput = { [weak pane] b in pane?.typed(b) }; pane.view = v
    }
}
