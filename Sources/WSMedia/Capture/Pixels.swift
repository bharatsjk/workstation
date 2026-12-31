import CoreGraphics

/// Decoded 8-bit sRGB pixels, origin top left.
struct Pixels {
    struct RGB: Hashable { var r: UInt8, g: UInt8, b: UInt8
        var hex: String { String(format: "#%02X%02X%02X", r, g, b) }
    }
    let width: Int, height: Int, data: [UInt8]
    init(_ i: CGImage) {
        width = i.width; height = i.height; var d = [UInt8](repeating: 0, count: width * height * 4); let w = width, h = height
        d.withUnsafeMutableBytes { b in CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.draw(i, in: CGRect(x: 0, y: 0, width: w, height: h)) }
        data = d
    }
    subscript(x: Int, y: Int) -> RGB { let i = (y * width + x) * 4; return .init(r: data[i], g: data[i + 1], b: data[i + 2]) }
    /// Most common colors, grouped to 4 bits per channel, reported as the average of each group.
    func palette(_ n: Int = 6) -> [RGB] {
        var bins: [Int: (Int, Int, Int, Int)] = [:]; let step = max(1, width * height / 40_000)
        for p in Swift.stride(from: 0, to: width * height, by: step) { let i = p * 4, r = Int(data[i]), g = Int(data[i + 1]), b = Int(data[i + 2]), k = (r >> 4) << 8 | (g >> 4) << 4 | b >> 4; let o = bins[k] ?? (0, 0, 0, 0); bins[k] = (o.0 + 1, o.1 + r, o.2 + g, o.3 + b) }
        var out: [RGB] = []
        // Blends along edges are not colors anyone chose.
        let least = max(1, width * height / step / 200)
        for (c, r, g, b) in bins.values.sorted(by: { $0.0 > $1.0 }) where c >= least {
            let x = RGB(r: UInt8(r / c), g: UInt8(g / c), b: UInt8(b / c))
            if out.allSatisfy({ abs(Int($0.r) - Int(x.r)) + abs(Int($0.g) - Int(x.g)) + abs(Int($0.b) - Int(x.b)) > 48 }) { out.append(x) }
            if out.count == n { break }
        }
        return out
    }
}
