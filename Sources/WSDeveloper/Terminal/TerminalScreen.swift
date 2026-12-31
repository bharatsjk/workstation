import Foundation

/// A color as the program asked for it. Themes resolve it when drawing.
public enum TermColor: Hashable, Sendable { case standard, indexed(UInt8), rgb(UInt8, UInt8, UInt8) }

public struct TermStyle: Hashable, Sendable {
    public struct Attributes: OptionSet, Hashable, Sendable {
        public let rawValue: UInt8; public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let bold = Self(rawValue: 1), dim = Self(rawValue: 2), italic = Self(rawValue: 4), underline = Self(rawValue: 8), inverse = Self(rawValue: 16), hidden = Self(rawValue: 32), strike = Self(rawValue: 64)
    }
    public var fg = TermColor.standard
    public var bg = TermColor.standard
    public var attributes: Attributes = []
    public init() {}
}

public struct TermCell: Hashable, Sendable {
    public var scalar: Unicode.Scalar = " "
    public var style = TermStyle()
    /// 2 for a wide character, 0 for the cell it covers.
    public var width: UInt8 = 1
    public init(_ s: Unicode.Scalar = " ", style: TermStyle = .init(), width: UInt8 = 1) { scalar = s; self.style = style; self.width = width }
}

/// VT100 and xterm-256 interpreter. Bytes in, grid out. No I/O.
public struct TerminalScreen: Sendable {
    public private(set) var cols: Int
    public private(set) var rows: Int
    public private(set) var grid: [[TermCell]]
    public private(set) var scrollback: [[TermCell]] = []
    public var scrollbackLimit = 5000
    /// Lines ever pushed out of the top. Lets a scrolled view hold its place.
    public private(set) var scrolledOff = 0
    public private(set) var cursorRow = 0
    public private(set) var cursorCol = 0
    public private(set) var cursorVisible = true
    public private(set) var title = ""
    public private(set) var directory: String? = nil
    public private(set) var appCursorKeys = false
    public private(set) var bracketedPaste = false
    public private(set) var usesAlternate = false
    public private(set) var bellCount = 0
    /// Bytes the terminal owes the program, such as a cursor position report.
    public var replies: [UInt8] = []

    private struct Saved { var row = 0, col = 0, style = TermStyle(), origin = false, graphics = false }
    private var style = TermStyle()
    private var saved = Saved()
    private var main: ([[TermCell]], Saved)? = nil
    private var top = 0
    private var bottom: Int
    private var wrapPending = false
    private var autowrap = true
    private var insert = false
    private var origin = false
    private var tabs: Set<Int>
    private var g0Graphics = false
    private var g1Graphics = false
    private var shiftOut = false
    private var last: Unicode.Scalar = " "
    private enum State { case ground, escape, charset(Int), hash, csi, osc, string }
    private var state = State.ground
    private var params = ""
    private var oscBytes: [UInt8] = []
    private var stringEscape = false
    private var utf8Need = 0
    private var utf8Value: UInt32 = 0
    private var utf8Min: UInt32 = 0

    public init(cols: Int = 80, rows: Int = 24) {
        self.cols = max(cols, 2); self.rows = max(rows, 1); bottom = self.rows - 1
        grid = Array(repeating: Array(repeating: TermCell(), count: self.cols), count: self.rows)
        tabs = Set(stride(from: 8, to: 1000, by: 8))
    }

    public func text(row: Int) -> String { Self.text(grid[row]) }
    public static func text(_ line: [TermCell]) -> String {
        var s = String.UnicodeScalarView(); for c in line where c.width > 0 { s.append(c.scalar) }
        return String(s).replacing(#/\s+$/#, with: "")
    }
    public var text: String { (0..<rows).map(text(row:)).joined(separator: "\n").replacing(#/\n+$/#, with: "") }

    // MARK: Input
    public mutating func feed(_ s: String) { feed(Array(s.utf8)) }
    public mutating func feed<S: Sequence>(_ bytes: S) where S.Element == UInt8 { for b in bytes { step(b) } }

    private mutating func step(_ b: UInt8) {
        switch state {
        case .osc:
            if b == 7 || (stringEscape && b == 0x5C) { finishOSC(); return }
            if stringEscape { stringEscape = false; state = .ground; finishOSC(); step(0x1B); step(b); return }
            if b == 0x1B { stringEscape = true; return }
            if b == 0x18 || b == 0x1A { state = .ground; return }
            if oscBytes.count < 4096 { oscBytes.append(b) }
            return
        case .string:
            // DCS, APC and PM payloads are ignored.
            if stringEscape { stringEscape = false; state = .ground; if b != 0x5C { step(0x1B); step(b) }; return }
            if b == 0x1B { stringEscape = true } else if b == 0x18 || b == 0x1A || b == 7 { state = .ground }
            return
        default: break
        }
        if b < 0x20 || b == 0x7F { utf8Need = 0; control(b); return }
        switch state {
        case .ground: decode(b)
        case .escape: escape(b)
        case .charset(let n): if n == 0 { g0Graphics = b == 0x30 } else { g1Graphics = b == 0x30 }; state = .ground
        case .hash: if b == 0x38 { for r in 0..<rows { grid[r] = Array(repeating: TermCell("E"), count: cols) } }; state = .ground
        case .csi: if b >= 0x40 { state = .ground; csi(b) } else if params.utf8.count < 256 { params.unicodeScalars.append(Unicode.Scalar(b)) }
        case .osc, .string: break
        }
    }
    private mutating func decode(_ b: UInt8) {
        if utf8Need > 0 {
            guard b & 0xC0 == 0x80 else { utf8Need = 0; put("\u{FFFD}"); decode(b); return }
            utf8Value = utf8Value << 6 | UInt32(b & 0x3F); utf8Need -= 1
            if utf8Need == 0 { put(utf8Value >= utf8Min ? Unicode.Scalar(utf8Value) ?? "\u{FFFD}" : "\u{FFFD}") }
            return
        }
        switch b {
        case 0..<0x80: put(Unicode.Scalar(b))
        case 0xC2...0xDF: utf8Need = 1; utf8Value = UInt32(b & 0x1F); utf8Min = 0x80
        case 0xE0...0xEF: utf8Need = 2; utf8Value = UInt32(b & 0x0F); utf8Min = 0x800
        case 0xF0...0xF4: utf8Need = 3; utf8Value = UInt32(b & 0x07); utf8Min = 0x10000
        default: put("\u{FFFD}")
        }
    }
    private mutating func control(_ b: UInt8) {
        switch b {
        case 7: bellCount += 1
        case 8: cursorCol = max(0, cursorCol - 1); wrapPending = false
        case 9: cursorCol = (cursorCol + 1..<cols).first(where: tabs.contains) ?? cols - 1; wrapPending = false
        case 10, 11, 12: lineFeed()
        case 13: cursorCol = 0; wrapPending = false
        case 14: shiftOut = true
        case 15: shiftOut = false
        case 0x18, 0x1A: state = .ground
        case 0x1B: state = .escape
        default: break
        }
    }

    // MARK: Printing
    private static let graphics: [Unicode.Scalar] = Array("◆▒␉␌␍␊°±␤␋┘┐┌└┼⎺⎻─⎼⎽├┤┴┬│≤≥π≠£·".unicodeScalars)
    public static func width(_ s: Unicode.Scalar) -> Int {
        let v = s.value
        if v < 0x300 { return 1 }
        switch s.properties.generalCategory { case .nonspacingMark, .enclosingMark, .format: return 0; default: break }
        if (0xFE00...0xFE0F).contains(v) || (0x1F3FB...0x1F3FF).contains(v) { return 0 }
        if (0x1100...0x115F).contains(v) || (0x2E80...0x303E).contains(v) || (0x3041...0xA4CF).contains(v) || (0xAC00...0xD7A3).contains(v) || (0xF900...0xFAFF).contains(v)
            || (0xFE30...0xFE6F).contains(v) || (0xFF00...0xFF60).contains(v) || (0xFFE0...0xFFE6).contains(v) || (0x1F300...0x1F64F).contains(v) || (0x1F680...0x1F6FF).contains(v)
            || (0x1F900...0x1FAFF).contains(v) || (0x20000...0x3FFFD).contains(v) || (s.properties.isEmojiPresentation && v > 0x2300) { return 2 }
        return 1
    }
    private mutating func put(_ raw: Unicode.Scalar) {
        var s = raw
        if shiftOut ? g1Graphics : g0Graphics, (0x60...0x7E).contains(s.value) { s = Self.graphics[Int(s.value - 0x60)] }
        let w = Self.width(s)
        if w == 0 {
            // Combine with the previous cell when a precomposed form exists.
            let c = wrapPending ? cursorCol : cursorCol - 1
            if c >= 0 { var both = String.UnicodeScalarView(); both.append(grid[cursorRow][c].scalar); both.append(s)
                let joined = String(both).precomposedStringWithCanonicalMapping.unicodeScalars; if joined.count == 1 { grid[cursorRow][c].scalar = joined.first! } }
            return
        }
        if wrapPending || (w == 2 && cursorCol == cols - 1 && autowrap) { cursorCol = 0; lineFeed() }
        if insert { grid[cursorRow].insert(contentsOf: Array(repeating: blank, count: w), at: cursorCol); grid[cursorRow].removeLast(w) }
        clearWide(cursorRow, cursorCol); if w == 2, cursorCol + 1 < cols { clearWide(cursorRow, cursorCol + 1) }
        grid[cursorRow][cursorCol] = TermCell(s, style: style, width: UInt8(w)); last = s
        if w == 2, cursorCol + 1 < cols { grid[cursorRow][cursorCol + 1] = TermCell(" ", style: style, width: 0) }
        if cursorCol + w >= cols { cursorCol = cols - 1; wrapPending = autowrap } else { cursorCol += w; wrapPending = false }
    }
    /// Overwriting half of a wide character blanks the other half.
    private mutating func clearWide(_ r: Int, _ c: Int) {
        if grid[r][c].width == 0, c > 0 { grid[r][c - 1] = blank } else if grid[r][c].width == 2, c + 1 < cols { grid[r][c + 1] = blank }
    }
    private var blank: TermCell { var s = TermStyle(); s.bg = style.bg; return TermCell(" ", style: s) }
    private var blankRow: [TermCell] { Array(repeating: blank, count: cols) }

    private mutating func lineFeed() {
        wrapPending = false
        if cursorRow == bottom { scrollUp(1) } else if cursorRow < rows - 1 { cursorRow += 1 }
    }
    private mutating func scrollUp(_ n: Int, history: Bool = true) {
        for _ in 0..<min(n, bottom - top + 1) {
            let line = grid.remove(at: top)
            if top == 0, !usesAlternate, history { keep(line) }
            grid.insert(blankRow, at: bottom)
        }
    }
    private mutating func keep(_ line: [TermCell]) {
        let end = (line.lastIndex { $0.scalar != " " || $0.style != TermStyle() } ?? -1) + 1
        scrollback.append(Array(line[..<end])); scrolledOff += 1
        // Trim in blocks so a busy program does not shift the array on every line.
        if scrollback.count > scrollbackLimit + 500 { scrollback.removeFirst(scrollback.count - scrollbackLimit) }
    }
    private mutating func scrollDown(_ n: Int) { for _ in 0..<min(n, bottom - top + 1) { grid.remove(at: bottom); grid.insert(blankRow, at: top) } }

    // MARK: Escape sequences
    private mutating func escape(_ b: UInt8) {
        state = .ground
        switch b {
        case 0x5B: params = ""; state = .csi
        case 0x5D: oscBytes = []; stringEscape = false; state = .osc
        case 0x50, 0x58, 0x5E, 0x5F: stringEscape = false; state = .string
        case 0x28: state = .charset(0)
        case 0x29: state = .charset(1)
        case 0x2A, 0x2B: state = .charset(2)
        case 0x23: state = .hash
        case 0x37: save()
        case 0x38: restore()
        case 0x44: lineFeed()
        case 0x45: cursorCol = 0; lineFeed()
        case 0x48: tabs.insert(cursorCol)
        case 0x4D: wrapPending = false; if cursorRow == top { scrollDown(1) } else { cursorRow = max(0, cursorRow - 1) }
        case 0x63: let keepLines = scrollback, n = scrolledOff, limit = scrollbackLimit; self = TerminalScreen(cols: cols, rows: rows); scrollback = keepLines; scrolledOff = n; scrollbackLimit = limit
        default: break
        }
    }
    private mutating func save() { saved = Saved(row: cursorRow, col: cursorCol, style: style, origin: origin, graphics: g0Graphics) }
    private mutating func restore() { cursorRow = min(saved.row, rows - 1); cursorCol = min(saved.col, cols - 1); style = saved.style; origin = saved.origin; g0Graphics = saved.graphics; wrapPending = false }
    private mutating func finishOSC() {
        state = .ground; stringEscape = false
        let s = String(decoding: oscBytes, as: UTF8.self); oscBytes = []
        guard let semi = s.firstIndex(of: ";") else { return }
        let body = String(s[s.index(after: semi)...])
        switch s[..<semi] {
        case "0", "2": title = String(body.unicodeScalars.filter { $0.value >= 0x20 }.prefix(200).map(Character.init))
        case "7": if let u = URL(string: body), u.isFileURL { directory = u.path(percentEncoded: false) }
        // Clipboard access (52) and color queries are deliberately not answered.
        default: break
        }
    }

    private mutating func csi(_ f: UInt8) {
        let mark = params.first.flatMap { "?>=<!".contains($0) ? $0 : nil }
        let body = mark == nil ? params[...] : params.dropFirst()
        guard !body.contains(where: { " $'\"!".contains($0) }) else { return }
        let ps = body.split(separator: ";", omittingEmptySubsequences: false).map { min(Int($0.prefix { $0 != ":" }) ?? 0, 9999) }
        func p(_ i: Int, _ d: Int = 1) -> Int { i < ps.count && ps[i] > 0 ? ps[i] : d }
        if let mark {
            if mark == "?" { if f == 0x68 || f == 0x6C { ps.forEach { privateMode($0, f == 0x68) } } }
            else if mark == ">", f == 0x63 { reply("\u{1B}[>0;1;0c") }
            return
        }
        if f != 0x6D && f != 0x62 { wrapPending = false }
        switch f {
        case 0x41: cursorRow = max(cursorRow >= top ? top : 0, cursorRow - p(0))
        case 0x42, 0x65: cursorRow = min(cursorRow <= bottom ? bottom : rows - 1, cursorRow + p(0))
        case 0x43, 0x61: cursorCol = min(cols - 1, cursorCol + p(0))
        case 0x44: cursorCol = max(0, cursorCol - p(0))
        case 0x45: cursorCol = 0; cursorRow = min(bottom, cursorRow + p(0))
        case 0x46: cursorCol = 0; cursorRow = max(top, cursorRow - p(0))
        case 0x47, 0x60: cursorCol = min(cols, p(0)) - 1
        case 0x64: cursorRow = min(rows, p(0)) - 1
        case 0x48, 0x66:
            let base = origin ? top : 0, limit = origin ? bottom : rows - 1
            cursorRow = min(limit, base + p(0) - 1); cursorCol = min(cols, p(1)) - 1
        case 0x49: for _ in 0..<min(p(0), cols) { control(9) }
        case 0x5A: for _ in 0..<min(p(0), cols) { cursorCol = (0..<cursorCol).last(where: tabs.contains) ?? 0 }
        case 0x4A:
            switch p(0, 0) {
            case 0: erase(cursorRow, cursorCol..<cols); for r in cursorRow + 1..<max(rows, cursorRow + 1) { grid[r] = blankRow }
            case 1: erase(cursorRow, 0..<cursorCol + 1); for r in 0..<cursorRow { grid[r] = blankRow }
            case 2: for r in 0..<rows { grid[r] = blankRow }
            case 3: scrollback = []
            default: break
            }
        case 0x4B: switch p(0, 0) { case 0: erase(cursorRow, cursorCol..<cols); case 1: erase(cursorRow, 0..<cursorCol + 1); case 2: grid[cursorRow] = blankRow; default: break }
        case 0x4C where (top...bottom).contains(cursorRow): for _ in 0..<min(p(0), bottom - cursorRow + 1) { grid.remove(at: bottom); grid.insert(blankRow, at: cursorRow) }; cursorCol = 0
        case 0x4D where (top...bottom).contains(cursorRow): for _ in 0..<min(p(0), bottom - cursorRow + 1) { grid.remove(at: cursorRow); grid.insert(blankRow, at: bottom) }; cursorCol = 0
        case 0x50: let n = min(p(0), cols - cursorCol); grid[cursorRow].removeSubrange(cursorCol..<cursorCol + n); grid[cursorRow] += Array(repeating: blank, count: n)
        case 0x40: let n = min(p(0), cols - cursorCol); grid[cursorRow].insert(contentsOf: Array(repeating: blank, count: n), at: cursorCol); grid[cursorRow].removeLast(n)
        case 0x58: erase(cursorRow, cursorCol..<min(cols, cursorCol + p(0)))
        case 0x53: scrollUp(p(0))
        case 0x54: scrollDown(p(0))
        case 0x62: for _ in 0..<min(p(0), cols * rows) { put(last) }
        case 0x67: if p(0, 0) == 3 { tabs = [] } else { tabs.remove(cursorCol) }
        case 0x68: if ps.contains(4) { insert = true }
        case 0x6C: if ps.contains(4) { insert = false }
        case 0x6D: sgr(String(body))
        case 0x6E: if p(0, 0) == 6 { reply("\u{1B}[\(cursorRow - (origin ? top : 0) + 1);\(cursorCol + 1)R") } else if p(0, 0) == 5 { reply("\u{1B}[0n") }
        case 0x63: reply("\u{1B}[?62;22c")
        case 0x72: let t = p(0) - 1, b = min(p(1, rows), rows) - 1; if t < b { top = t; bottom = b; cursorRow = origin ? top : 0; cursorCol = 0 }
        case 0x73: save()
        case 0x75: restore()
        default: break
        }
    }
    private mutating func erase(_ r: Int, _ range: Range<Int>) { for c in range { clearWide(r, c); grid[r][c] = blank } }
    private mutating func reply(_ s: String) { if replies.count < 4096 { replies += Array(s.utf8) } }
    private mutating func privateMode(_ n: Int, _ on: Bool) {
        switch n {
        case 1: appCursorKeys = on
        case 6: origin = on; cursorRow = on ? top : 0; cursorCol = 0
        case 7: autowrap = on
        case 25: cursorVisible = on
        case 2004: bracketedPaste = on
        case 47, 1047, 1049:
            guard on != usesAlternate else { return }
            if on { save(); main = (grid, saved); grid = Array(repeating: Array(repeating: TermCell(), count: cols), count: rows); usesAlternate = true }
            else { if let main { grid = main.0; saved = main.1 }; main = nil; usesAlternate = false; restore() }
            top = 0; bottom = rows - 1
        default: break
        }
    }
    private mutating func sgr(_ body: String) {
        // Colon groups belong to one attribute, semicolons separate attributes.
        var items = body.split(separator: ";", omittingEmptySubsequences: false).map { $0.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) ?? 0 } }[...]
        if items.isEmpty { items = [[0]] }
        func color(_ first: [Int]) -> TermColor? {
            func byte(_ v: Int) -> UInt8 { UInt8(clamping: v) }
            if first.count > 2 {
                if first[1] == 5 { return .indexed(byte(first[2])) }
                if first[1] == 2, first.count >= 5 { let c = first.suffix(3).map(byte); return .rgb(c[0], c[1], c[2]) }
                return nil
            }
            guard let mode = items.popFirst()?.first else { return nil }
            if mode == 5, let n = items.popFirst()?.first { return .indexed(byte(n)) }
            if mode == 2, items.count >= 3 { let c = items.prefix(3).map { byte($0.first ?? 0) }; items = items.dropFirst(3); return .rgb(c[0], c[1], c[2]) }
            return nil
        }
        while let g = items.popFirst() {
            let n = g.first ?? 0
            switch n {
            case 0: style = TermStyle()
            case 1: style.attributes.insert(.bold); case 2: style.attributes.insert(.dim); case 3: style.attributes.insert(.italic)
            case 4: if g.count > 1, g[1] == 0 { style.attributes.remove(.underline) } else { style.attributes.insert(.underline) }
            case 7: style.attributes.insert(.inverse); case 8: style.attributes.insert(.hidden); case 9: style.attributes.insert(.strike)
            case 21: style.attributes.insert(.underline); case 22: style.attributes.subtract([.bold, .dim]); case 23: style.attributes.remove(.italic); case 24: style.attributes.remove(.underline)
            case 27: style.attributes.remove(.inverse); case 28: style.attributes.remove(.hidden); case 29: style.attributes.remove(.strike)
            case 30...37: style.fg = .indexed(UInt8(n - 30)); case 39: style.fg = .standard; case 90...97: style.fg = .indexed(UInt8(n - 82))
            case 40...47: style.bg = .indexed(UInt8(n - 40)); case 49: style.bg = .standard; case 100...107: style.bg = .indexed(UInt8(n - 92))
            case 38: if let c = color(g) { style.fg = c }
            case 48: if let c = color(g) { style.bg = c }
            case 58: _ = color(g)
            default: break
            }
        }
    }

    // MARK: Size
    /// Lines are cut or padded, not rewrapped. Full-screen programs redraw themselves.
    public mutating func resize(cols c: Int, rows r: Int) {
        let c = max(c, 2), r = max(r, 1)
        guard c != cols || r != rows else { return }
        func fit(_ g: [[TermCell]]) -> [[TermCell]] { g.map { line in
            var l = Array(line.prefix(c)); if l.count < c { l += Array(repeating: TermCell(), count: c - l.count) } else if l[c - 1].width == 2 { l[c - 1] = TermCell() }
            return l
        } }
        var g = fit(grid)
        if r < rows {
            let spare = max(0, rows - 1 - cursorRow), cut = min(spare, rows - r); g.removeLast(cut)
            let up = g.count - r
            if up > 0 { if !usesAlternate { grid[..<up].forEach { keep($0) } }; g.removeFirst(up); cursorRow -= up }
        } else { while g.count < r { g.append(Array(repeating: TermCell(), count: c)) } }
        if var m = main { m.0 = Array(fit(m.0).suffix(r)); while m.0.count < r { m.0.append(Array(repeating: TermCell(), count: c)) }; main = m }
        grid = g; cols = c; rows = r; top = 0; bottom = r - 1; cursorRow = min(max(cursorRow, 0), r - 1); cursorCol = min(cursorCol, c - 1); wrapPending = false
    }
    public mutating func clearScrollback() { scrollback = [] }
}

/// What the keyboard sends.
public enum TermKey: Sendable { case up, down, left, right, home, end, pageUp, pageDown, forwardDelete, backspace, tab, backTab, enter, escape, function(Int)
    public func bytes(app: Bool = false, shift: Bool = false, option: Bool = false, control: Bool = false) -> [UInt8] {
        let mod = 1 + (shift ? 1 : 0) + (option ? 2 : 0) + (control ? 4 : 0)
        func csi(_ final: String) -> String { mod > 1 ? "\u{1B}[1;\(mod)\(final)" : (app ? "\u{1B}O" : "\u{1B}[") + final }
        func tilde(_ n: Int) -> String { mod > 1 ? "\u{1B}[\(n);\(mod)~" : "\u{1B}[\(n)~" }
        let s: String
        switch self {
        case .up: s = csi("A")
        case .down: s = csi("B")
        // Option with an arrow moves by word in every common shell.
        case .right: s = option && !shift && !control ? "\u{1B}f" : csi("C")
        case .left: s = option && !shift && !control ? "\u{1B}b" : csi("D")
        case .home: s = csi("H"); case .end: s = csi("F"); case .pageUp: s = tilde(5); case .pageDown: s = tilde(6); case .forwardDelete: s = tilde(3)
        case .backspace: s = option ? "\u{1B}\u{7F}" : "\u{7F}"
        case .tab: s = "\t"; case .backTab: s = "\u{1B}[Z"; case .enter: s = option ? "\u{1B}\r" : "\r"; case .escape: s = "\u{1B}"
        case .function(let n): s = n <= 4 ? "\u{1B}O" + ["P", "Q", "R", "S"][max(n, 1) - 1] : tilde([15, 17, 18, 19, 20, 21, 23, 24][min(n, 12) - 5])
        }
        return Array(s.utf8)
    }
    /// Control plus a letter or symbol.
    public static func control(_ c: Unicode.Scalar) -> UInt8? {
        switch c.value { case 0x40...0x5F: UInt8(c.value - 0x40); case 0x61...0x7A: UInt8(c.value - 0x60); case 0x20: 0; case 0x3F: 0x7F; default: nil }
    }
    /// Pasted text cannot end bracketed paste early, and line endings become Return.
    public static func paste(_ s: String, bracketed: Bool) -> [UInt8] {
        let clean = s.replacing("\r\n", with: "\r").replacing("\n", with: "\r").replacing("\u{1B}[201~", with: "").replacing("\u{1B}", with: "")
        return Array((bracketed ? "\u{1B}[200~" + clean + "\u{1B}[201~" : clean).utf8)
    }
}
