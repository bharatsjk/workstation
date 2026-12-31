import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import WSCore

enum ImageTools {
    static let formats: [(name: String, type: UTType)] = [("jpg", .jpeg), ("png", .png), ("heic", .heic), ("tiff", .tiff), ("gif", .gif), ("bmp", .bmp)]
    /// Decoded upright, at most `maxPixels` on the long side. Metadata does not survive this step.
    static func load(_ u: URL, maxPixels: Int? = nil) throws -> CGImage {
        guard let s = CGImageSourceCreateWithURL(u as CFURL, nil), CGImageSourceGetCount(s) > 0, let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { throw Problem("\(u.lastPathComponent) is not an image macOS can read") }
        // Untouched pixels when nothing has to change.
        if max(w, h) <= maxPixels ?? .max, (p[kCGImagePropertyOrientation] as? Int ?? 1) == 1, let i = CGImageSourceCreateImageAtIndex(s, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) { return i }
        let o: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: min(max(w, h), maxPixels ?? .max), kCGImageSourceShouldCacheImmediately: true]
        guard let i = CGImageSourceCreateThumbnailAtIndex(s, 0, o as CFDictionary) else { throw Problem("\(u.lastPathComponent) could not be decoded") }
        return i
    }
    static func write(_ i: CGImage, to u: URL, type: UTType, quality: Double = 0.9) throws {
        guard let d = CGImageDestinationCreateWithURL(u as CFURL, type.identifier as CFString, 1, nil) else { throw Problem("macOS cannot write \(type.preferredFilenameExtension ?? "that format") images") }
        CGImageDestinationAddImage(d, i, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(d) else { throw Problem("The image could not be written") }
    }
    static func type(_ name: String) throws -> UTType { guard let t = formats.first(where: { $0.name == name.lowercased() })?.type else { throw Problem("Choose \(formats.map(\.name).joined(separator: ", "))") }; return t }
    private static func ext(_ u: URL) -> String { let e = u.pathExtension.lowercased(); return e == "jpeg" ? "jpg" : formats.contains { $0.name == e } ? e : "png" }

    static func convert(_ u: URL, to format: String, folder: URL? = nil) async throws -> URL {
        let t = try type(format), i = try load(u); return try await Output.write(Naming.output(for: u, suffix: " converted", ext: format.lowercased(), folder: folder)) { try write(i, to: $0, type: t, quality: 0.92) }
    }
    static func resize(_ u: URL, longSide: Int, folder: URL? = nil) async throws -> URL {
        guard (1...32768).contains(longSide) else { throw Problem("Use a size from 1 to 32768 pixels") }
        let i = try load(u, maxPixels: longSide), e = ext(u); return try await Output.write(Naming.output(for: u, suffix: " \(i.width)x\(i.height)", ext: e, folder: folder)) { try write(i, to: $0, type: type(e)) }
    }
    /// Keeps JPEG and HEIC. Other formats become HEIC when transparent, JPEG when not.
    static func compress(_ u: URL, quality: Double, folder: URL? = nil) async throws -> URL {
        let i = try load(u), e = ext(u), opaque = [.none, .noneSkipLast, .noneSkipFirst].contains(i.alphaInfo), f = ["jpg", "heic"].contains(e) ? e : opaque ? "jpg" : "heic"
        let out = try await Output.write(Naming.output(for: u, suffix: " compressed", ext: f, folder: folder)) { try write(i, to: $0, type: type(f), quality: min(max(quality, 0.05), 1)) }
        if Output.size(out) >= Output.size(u) { try? FileManager.default.removeItem(at: out); throw Problem("\(u.lastPathComponent) is already smaller than that quality would make it") }
        return out
    }
    /// Redraws the pixels into a new file, so only pixels remain.
    static func removeMetadata(_ u: URL, folder: URL? = nil) async throws -> URL { let i = try load(u), e = ext(u); return try await Output.write(Naming.output(for: u, suffix: " clean", ext: e, folder: folder)) { try write(i, to: $0, type: type(e), quality: 0.95) } }
    static func gif(_ images: [URL], delay: Double = 0.5, width: Int = 640, folder: URL? = nil) async throws -> URL {
        guard let first = images.first else { throw Problem("Choose at least one image") }
        return try await Output.write(Naming.output(for: first, suffix: " animation", ext: "gif", folder: folder)) { part in
            guard let d = CGImageDestinationCreateWithURL(part as CFURL, UTType.gif.identifier as CFString, images.count, nil) else { throw Problem("Could not create the GIF") }
            CGImageDestinationSetProperties(d, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
            for u in images { CGImageDestinationAddImage(d, try load(u, maxPixels: width), [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: delay]] as CFDictionary) }
            guard CGImageDestinationFinalize(d) else { throw Problem("Could not finish the GIF") }
        }
    }
    /// Private details a viewer could read: location, camera, dates, names.
    static func privateMetadata(_ u: URL) -> [String] {
        guard let s = CGImageSourceCreateWithURL(u as CFURL, nil), let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any] else { return [] }
        var out: [String] = []
        if p[kCGImagePropertyGPSDictionary] != nil { out.append("Location") }
        let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:], exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        if tiff[kCGImagePropertyTIFFMake] != nil || tiff[kCGImagePropertyTIFFModel] != nil || exif[kCGImagePropertyExifLensModel] != nil { out.append("Camera") }
        if exif[kCGImagePropertyExifDateTimeOriginal] != nil || tiff[kCGImagePropertyTIFFDateTime] != nil { out.append("Date taken") }
        if tiff[kCGImagePropertyTIFFArtist] != nil || p[kCGImagePropertyIPTCDictionary] != nil { out.append("Names and captions") }
        return out
    }
}
