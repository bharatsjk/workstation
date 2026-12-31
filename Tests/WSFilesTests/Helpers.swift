import AppKit
import Foundation
import Testing
@testable import WSCore
@testable import WSFiles

/// A folder that removes itself.
final class Temp {
    let url: URL
    init() { url = URL(filePath: "/private" + NSTemporaryDirectory().replacingOccurrences(of: "/private", with: "")).appending(path: "wsfiles-" + UUID().uuidString); try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
    @discardableResult func file(_ path: String, _ text: String = "x", age days: Double = 0) -> URL { data(path, Data(text.utf8), age: days) }
    @discardableResult func data(_ path: String, _ d: Data, age days: Double = 0) -> URL {
        let u = url.appending(path: path); try! FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true); try! d.write(to: u)
        if days > 0 { let t = Date.now.addingTimeInterval(-days * 86400); try! FileManager.default.setAttributes([.modificationDate: t, .creationDate: t], ofItemAtPath: u.path) }
        return u
    }
    func dir(_ path: String) -> URL { let u = url.appending(path: path); try! FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u }
}
func text(_ u: URL) -> String? { try? String(contentsOf: u, encoding: .utf8) }
func names(_ u: URL) -> Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath: u.path)) ?? []) }
@MainActor func module<T: WorkstationModule>(_ t: T.Type, granted: Set<PermissionKind> = []) -> (WSCore.Suite, T) {
    let s = WSCore.Suite.testing(granted: granted, modules: [t]); s.host.setOn(T.info.id, true); return (s, s.host.module(t)!)
}
@MainActor func until(_ seconds: Double = 20, _ ok: () -> Bool) async -> Bool {
    let end = Date.now.addingTimeInterval(seconds); while Date.now < end { if ok() { return true }; try? await Task.sleep(for: .milliseconds(30)) }; return ok()
}
func picture(_ size: CGSize = .init(width: 320, height: 200), _ draw: (CGContext) -> Void) -> CGImage {
    let c = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.setFillColor(.white); c.fill(CGRect(origin: .zero, size: size)); draw(c); return c.makeImage()!
}
func encoded(_ i: CGImage, _ type: NSBitmapImageRep.FileType = .png) -> Data { NSBitmapImageRep(cgImage: i).representation(using: type, properties: [:])! }
