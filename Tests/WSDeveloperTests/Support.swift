import Foundation
import Network
import SwiftUI
import Testing
import WSCore
@testable import WSDeveloper

/// A folder that removes itself.
final class TempFolder { let url: URL
    init() { let real = realpath(NSTemporaryDirectory(), nil)!; defer { free(real) }; url = URL(filePath: String(cString: real)).appending(path: "wsdev-" + UUID().uuidString.prefix(8)); try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
    @discardableResult func file(_ path: String, _ text: String = "") -> URL { let u = url.appending(path: path); try! FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true); try! text.write(to: u, atomically: true, encoding: .utf8); return u }
}
func eventually(_ seconds: Double = 5, _ test: @MainActor () -> Bool) async -> Bool {
    let end = Date.now.addingTimeInterval(seconds); while Date.now < end { if await test() { return true }; try? await Task.sleep(for: .milliseconds(15)) }; return await test()
}

/// Loopback HTTP server with scripted answers. Records what it was asked.
final class StubServer: @unchecked Sendable {
    struct Request { let method: String, path: String, headers: String, body: String; var json: [String: Any] { (try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]) ?? [:] } }
    enum Reply { case json(String), status(Int, String), raw(Data), silent, stream([String]) }
    private let listener: NWListener, lock = NSLock(); private var log: [Request] = [], open: [NWConnection] = []
    var requests: [Request] { lock.withLock { log } }
    private(set) var url = URL(string: "http://127.0.0.1:1")!
    init(_ answer: @escaping @Sendable (Request) -> Reply) async throws {
        let p = NWParameters.tcp; p.requiredInterfaceType = .loopback; listener = try NWListener(using: p)
        listener.newConnectionHandler = { [weak self] c in self?.lock.withLock { self?.open.append(c) }; c.start(queue: .global()); self?.read(c, Data(), answer) }
        let l = listener, once = Once()
        let port: UInt16 = await withCheckedContinuation { k in l.stateUpdateHandler = { s in if case .ready = s { once.run { k.resume(returning: l.port!.rawValue) } } }; l.start(queue: .global()) }
        url = URL(string: "http://127.0.0.1:\(port)")!
    }
    deinit { listener.cancel(); open.forEach { $0.cancel() } }
    private func read(_ c: NWConnection, _ got: Data, _ answer: @escaping @Sendable (Request) -> Reply) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] d, _, done, _ in
            guard let self, let d else { return }; let all = got + d
            guard let split = all.range(of: Data("\r\n\r\n".utf8)) else { if !done { self.read(c, all, answer) }; return }
            let head = String(decoding: all[..<split.lowerBound], as: UTF8.self), body = all[split.upperBound...]
            let need = head.firstMatch(of: #/(?i)content-length: (\d+)/#).flatMap { Int($0.1) } ?? 0; guard body.count >= need else { self.read(c, all, answer); return }
            let first = head.split(separator: " "), r = Request(method: String(first[0]), path: String(first[1]), headers: head, body: String(decoding: body, as: UTF8.self)); self.lock.withLock { self.log.append(r) }
            func http(_ s: Int, _ b: String) { c.send(content: Data("HTTP/1.1 \(s) X\r\nContent-Type: application/json\r\nContent-Length: \(b.utf8.count)\r\nConnection: close\r\n\r\n\(b)".utf8), completion: .contentProcessed { _ in c.cancel() }) }
            switch answer(r) {
            case .json(let s): http(200, s); case .status(let n, let s): http(n, s); case .raw(let d): c.send(content: d, completion: .contentProcessed { _ in c.cancel() }); case .silent: break
            case .stream(let l): http(200, l.joined(separator: "\n") + "\n")
            }
        }
    }
}

@MainActor private func host(_ view: some View, _ suite: WSCore.Suite, _ width: CGFloat, _ dark: Bool, _ height: CGFloat) -> (NSView, NSWindow) {
    let theme = suite.themes.resolve(systemIsDark: dark), root = view.environment(suite).environment(\.theme, theme).environment(\.colorScheme, dark ? .dark : .light).tint(theme.accent).frame(width: width, height: height)
    let h = NSHostingView(rootView: root); h.frame = CGRect(x: 0, y: 0, width: width, height: height); h.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    // Never ordered in, so nothing appears on screen.
    let w = NSWindow(contentRect: h.frame, styleMask: .borderless, backing: .buffered, defer: true); w.isReleasedWhenClosed = false; w.contentView = h; h.layoutSubtreeIfNeeded(); return (h, w)
}
@MainActor private func picture(_ h: NSView, _ name: String?) -> NSBitmapImageRep {
    h.layoutSubtreeIfNeeded(); let rep = h.bitmapImageRepForCachingDisplay(in: h.bounds)!; h.cacheDisplay(in: h.bounds, to: rep)
    if let dir = ProcessInfo.processInfo.environment["WS_SNAPSHOT_DIR"], let name { try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true); try? rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: dir + "/\(name).png")) }
    return rep
}
@MainActor @discardableResult
func render(_ view: some View, _ suite: WSCore.Suite, width: CGFloat, dark: Bool, name: String? = nil, height: CGFloat = 860) -> NSBitmapImageRep {
    let (h, w) = host(view, suite, width, dark, height); defer { w.contentView = nil }; RunLoop.main.run(until: .now.addingTimeInterval(0.05)); return picture(h, name.map { "\($0)-\(Int(width))-\(dark ? "dark" : "light")" })
}
/// Gives `.task` loaders time to finish first.
@MainActor func renderSettled(_ view: some View, _ suite: WSCore.Suite, width: CGFloat, dark: Bool, name: String, wait: Int, height: CGFloat = 860) async throws {
    let (h, w) = host(view, suite, width, dark, height); defer { w.contentView = nil }; try await Task.sleep(for: .milliseconds(wait)); _ = picture(h, "\(name)-\(Int(width))-\(dark ? "dark" : "light")")
}
