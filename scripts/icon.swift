// Draws the replaceable app icon: an instrument dial in champagne on obsidian. Usage: icon <out.iconset>
import AppKit
let out = URL(filePath: CommandLine.arguments[1]); try! FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
func c(_ h: UInt32) -> NSColor { NSColor(srgbRed: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1) }
for (pt, scale) in [16, 32, 128, 256, 512].flatMap({ p in [(p, 1), (p, 2)] }) {
    let px = pt * scale, s = CGFloat(px) / 1024
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let t = NSAffineTransform(); t.scale(by: s); t.concat()
    c(0x141414).setFill(); NSBezierPath(roundedRect: .init(x: 100, y: 100, width: 824, height: 824), xRadius: 186, yRadius: 186).fill()
    let o = NSPoint(x: 512, y: 470), r: CGFloat = 270, small = px < 64
    func at(_ deg: CGFloat, _ d: CGFloat) -> NSPoint { .init(x: o.x + cos(deg * .pi / 180) * d, y: o.y + sin(deg * .pi / 180) * d) }
    c(0xC6AD82).setStroke()
    let arc = NSBezierPath(); arc.appendArc(withCenter: o, radius: r, startAngle: -20, endAngle: 200); arc.lineWidth = small ? 60 : 26; arc.lineCapStyle = .round; arc.stroke()
    if !small { for i in 0...10 { let d = -20 + CGFloat(i) * 22, m = NSBezierPath(); m.move(to: at(d, r - 40)); m.line(to: at(d, r - (i % 5 == 0 ? 96 : 68))); m.lineWidth = i % 5 == 0 ? 14 : 8; m.stroke() } }
    c(0xF2EDE3).setStroke(); c(0xF2EDE3).setFill()
    let n = NSBezierPath(); n.move(to: at(238, 60)); n.line(to: at(58, 196)); n.lineWidth = small ? 60 : 22; n.lineCapStyle = .round; n.stroke()
    NSBezierPath(ovalIn: .init(x: o.x - 30, y: o.y - 30, width: 60, height: 60)).fill()
    try! rep.representation(using: .png, properties: [:])!.write(to: out.appending(path: "icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"))
}
