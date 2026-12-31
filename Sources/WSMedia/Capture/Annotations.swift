import AppKit
import CoreImage
import Vision
import WSCore

/// Coordinates are image pixels from the top left.
struct Annotation: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable { case arrow, line, box, oval, pen, highlight, text, number, blur, pixelate, redact
        var title: String { switch self { case .box: "Box"; case .pen: "Pen"; case .number: "Step number"; default: rawValue.capitalized } }
        var symbol: String { switch self { case .arrow: "arrow.up.right"; case .line: "line.diagonal"; case .box: "rectangle"; case .oval: "oval"; case .pen: "scribble"; case .highlight: "highlighter"; case .text: "textformat"; case .number: "1.circle"; case .blur: "drop.halffull"; case .pixelate: "squareshape.split.3x3"; case .redact: "rectangle.fill" } }
    }
    var id = UUID(); var kind: Kind, points: [CGPoint], text = "", color: UInt32 = 0xC0392B, width = 4.0
    init(_ kind: Kind, _ points: [CGPoint], text: String = "", color: UInt32 = 0xC0392B, width: Double = 4) { self.kind = kind; self.points = points; self.text = text; self.color = color; self.width = width }
    var rect: CGRect { guard let a = points.first, let b = points.last else { return .zero }; return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y)) }
}
struct Backdrop: Codable, Equatable, Sendable { var color: UInt32 = 0x2E2118, padding = 0.08, radius = 12.0, shadow = true, image: String? }

enum Annotator {
    private static func cg(_ c: UInt32, _ a: CGFloat = 1) -> CGColor { .init(srgbRed: CGFloat(c >> 16 & 255) / 255, green: CGFloat(c >> 8 & 255) / 255, blue: CGFloat(c & 255) / 255, alpha: a) }
    private static func canvas(_ w: Int, _ h: Int) throws -> CGContext {
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Problem("The image is too large to edit") }
        c.translateBy(x: 0, y: CGFloat(h)); c.scaleBy(x: 1, y: -1); return c
    }
    private static func put(_ i: CGImage, in r: CGRect, _ c: CGContext) { c.saveGState(); c.translateBy(x: r.minX, y: r.maxY); c.scaleBy(x: 1, y: -1); c.draw(i, in: CGRect(origin: .zero, size: r.size)); c.restoreGState() }

    /// Flattens everything into new pixels. Redacted areas are overwritten before anything else is drawn, so no later step can read them.
    static func render(_ image: CGImage, _ marks: [Annotation], backdrop: Backdrop? = nil) throws -> CGImage {
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height), c = try canvas(image.width, image.height)
        put(image, in: full, c)
        let hidden = marks.filter { $0.kind == .redact }.map { $0.rect.integral.intersection(full) }.filter { !$0.isEmpty }
        func cover() { c.setBlendMode(.copy); c.setFillColor(cg(0)); hidden.forEach { c.fill($0) }; c.setBlendMode(.normal) }
        cover()
        for m in marks where m.kind == .blur || m.kind == .pixelate {
            let r = m.rect.integral.intersection(full); guard r.width >= 1, r.height >= 1, let part = c.makeImage()?.cropping(to: r) else { continue }
            if m.kind == .pixelate {
                let block = max(8, Int(min(r.width, r.height) / 8)), w = max(1, Int(r.width) / block), h = max(1, Int(r.height) / block), s = try canvas(w, h); s.interpolationQuality = .high; put(part, in: CGRect(x: 0, y: 0, width: w, height: h), s)
                c.interpolationQuality = .none; if let i = s.makeImage() { put(i, in: r, c) }; c.interpolationQuality = .high
            } else {
                let i = CIImage(cgImage: part), o = i.clampedToExtent().applyingGaussianBlur(sigma: max(8, min(r.width, r.height) / 6)).cropped(to: i.extent)
                if let b = CIContext().createCGImage(o, from: i.extent) { put(b, in: r, c) }
            }
        }
        var number = 0
        for m in marks { if m.kind == .number { number += 1 }; draw(m, number, c) }
        cover()
        guard let flat = c.makeImage() else { throw Problem("The image could not be drawn") }
        return try backdrop.map { try wrap(flat, $0) } ?? flat
    }
    private static func draw(_ m: Annotation, _ n: Int, _ c: CGContext) {
        guard let a = m.points.first, let b = m.points.last else { return }
        c.saveGState(); defer { c.restoreGState() }
        c.setStrokeColor(cg(m.color)); c.setFillColor(cg(m.color)); c.setLineWidth(m.width); c.setLineCap(.round); c.setLineJoin(.round)
        switch m.kind {
        case .line: c.strokeLineSegments(between: [a, b])
        case .arrow:
            let t = atan2(b.y - a.y, b.x - a.x), l = max(12, m.width * 4), back = CGPoint(x: b.x - cos(t) * l * 0.8, y: b.y - sin(t) * l * 0.8); c.strokeLineSegments(between: [a, back]); c.move(to: b)
            for s in [-0.45, 0.45] { c.addLine(to: CGPoint(x: b.x - cos(t + s) * l, y: b.y - sin(t + s) * l)) }; c.closePath(); c.fillPath()
        case .box: c.stroke(m.rect); case .oval: c.strokeEllipse(in: m.rect)
        case .pen: c.addLines(between: m.points); c.strokePath()
        case .highlight: c.setBlendMode(.multiply); c.setFillColor(cg(0xFFE34D)); c.fill(m.rect)
        case .text: text(m.text, at: a, size: max(14, m.width * 6), color: cg(m.color), c)
        case .number:
            let r = max(14, m.width * 4); c.fillEllipse(in: CGRect(x: a.x - r, y: a.y - r, width: 2 * r, height: 2 * r)); text("\(n)", at: a, size: r * 1.2, color: cg(0xFFFFFF), centered: true, c)
        case .blur, .pixelate, .redact: break
        }
    }
    private static func text(_ s: String, at p: CGPoint, size: CGFloat, color: CGColor, centered: Bool = false, _ c: CGContext) {
        let a = NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: size, weight: .semibold), .foregroundColor: NSColor(cgColor: color) ?? .black]), z = a.size()
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: true); a.draw(at: centered ? CGPoint(x: p.x - z.width / 2, y: p.y - z.height / 2) : p); NSGraphicsContext.restoreGraphicsState()
    }
    private static func wrap(_ i: CGImage, _ b: Backdrop) throws -> CGImage {
        let pad = Int(Double(max(i.width, i.height)) * min(max(b.padding, 0), 0.4)), c = try canvas(i.width + 2 * pad, i.height + 2 * pad), all = CGRect(x: 0, y: 0, width: c.width, height: c.height), r = CGRect(x: pad, y: pad, width: i.width, height: i.height)
        c.setFillColor(cg(b.color)); c.fill(all)
        if let p = b.image, let bg = try? ImageTools.load(URL(filePath: p)) { let k = max(all.width / CGFloat(bg.width), all.height / CGFloat(bg.height)), s = CGSize(width: CGFloat(bg.width) * k, height: CGFloat(bg.height) * k); put(bg, in: CGRect(x: all.midX - s.width / 2, y: all.midY - s.height / 2, width: s.width, height: s.height), c) }
        let shape = CGPath(roundedRect: r, cornerWidth: min(b.radius, r.width / 2), cornerHeight: min(b.radius, r.height / 2), transform: nil)
        if b.shadow, pad > 0 { c.saveGState(); c.setShadow(offset: CGSize(width: 0, height: -Double(pad) / 8), blur: CGFloat(pad) / 2, color: cg(0, 0.45)); c.addPath(shape); c.setFillColor(cg(0)); c.fillPath(); c.restoreGState() }
        c.addPath(shape); c.clip(); put(i, in: r, c)
        guard let out = c.makeImage() else { throw Problem("The background could not be drawn") }; return out
    }
}

enum TextReader {
    /// On-device text recognition, top to bottom.
    static func read(_ i: CGImage) async throws -> String {
        var r = RecognizeTextRequest(); r.recognitionLevel = .accurate
        return try await r.perform(on: i).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}

/// Joins frames captured while a page scrolls down. Needs at least a tenth of the frame to overlap.
struct Stitcher {
    private(set) var frames: [(image: CGImage, from: Int)] = []; private var last: [[Float]] = []
    private static func rows(_ i: CGImage) -> [[Float]] {
        // Ignore the right edge, where a scroll bar moves.
        let p = Pixels(i), w = max(16, p.width * 95 / 100), step = max(1, w / 64)
        return p.data.withUnsafeBufferPointer { d in (0..<p.height).map { y in Swift.stride(from: 0, to: min(w, p.width), by: step).map { x in let k = (y * p.width + x) * 4; return Float(d[k]) + Float(d[k + 1]) + Float(d[k + 2]) } } }
    }
    /// Returns how many new rows were added. Nil when the frame does not line up.
    mutating func add(_ i: CGImage) -> Int? {
        let now = Self.rows(i)
        guard !frames.isEmpty else { frames = [(i, 0)]; last = now; return i.height }
        guard i.width == frames[0].image.width, now.count == last.count else { return nil }
        let h = now.count; var best: (Int, Float)?
        for s in 0..<(h * 9 / 10) {
            var sum: Float = 0, n = 0; let limit = (best?.1 ?? 12)
            for y in Swift.stride(from: 0, to: h - s, by: max(1, (h - s) / 60)) { let a = last[y + s], b = now[y]; for k in a.indices { sum += abs(a[k] - b[k]) }; n += a.count; if n > 640, sum / Float(n) > limit * 4 + 40 { break } }
            let d = sum / Float(max(n, 1)); if d < limit { best = (s, d); if d == 0 { break } }
        }
        guard let (s, _) = best else { return nil }
        if s > 0 { frames.append((i, h - s)); last = now }; return s
    }
    func image() throws -> CGImage {
        guard let f = frames.first?.image else { throw Problem("Nothing was captured") }
        let total = frames.reduce(0) { $0 + $1.image.height - $1.from }
        guard total <= 60_000, let c = CGContext(data: nil, width: f.width, height: total, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Problem("The page is too long for one image") }
        var y = total
        for (i, from) in frames { guard let part = i.cropping(to: CGRect(x: 0, y: from, width: i.width, height: i.height - from)) else { continue }; y -= part.height; c.draw(part, in: CGRect(x: 0, y: y, width: part.width, height: part.height)) }
        guard let out = c.makeImage() else { throw Problem("The page could not be joined") }; return out
    }
}
