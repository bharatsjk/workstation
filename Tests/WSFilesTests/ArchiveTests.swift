import AppKit
import Testing
@testable import WSCore
@testable import WSFiles

func crc32(_ d: Data) -> UInt32 { var c: UInt32 = 0xFFFF_FFFF; for b in d { c ^= UInt32(b); for _ in 0..<8 { c = c & 1 == 1 ? (c >> 1) ^ 0xEDB8_8320 : c >> 1 } }; return ~c }
/// A RAR 4 archive holding one stored file, written by hand because macOS has no RAR writer.
func storedRAR(_ name: String, _ body: Data) -> Data {
    func le(_ v: UInt32, _ n: Int) -> Data { Data((0..<n).map { UInt8(v >> (8 * UInt32($0)) & 255) }) }
    func block(_ h: Data) -> Data { le(crc32(h) & 0xffff, 2) + h }
    var f = Data([0x74]) + le(0x8000, 2) + le(UInt32(32 + name.utf8.count), 2)
    f += le(UInt32(body.count), 4) + le(UInt32(body.count), 4) + Data([3]) + le(crc32(body), 4) + le(0x5A21_0000, 4)
    f += Data([20, 0x30]) + le(UInt32(name.utf8.count), 2) + le(0o100644, 4) + Data(name.utf8)
    return Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]) + block(Data([0x73, 0, 0, 13, 0, 0, 0, 0, 0, 0, 0])) + block(f) + body + block(Data([0x7B, 0, 0x40, 7, 0]))
}
@Suite struct ArchiveTests {
    func sample(_ t: Temp) -> URL { t.file("Sample/a.txt", "alpha"); t.file("Sample/ünïcode & spaces.txt", "beta"); t.data("Sample/deep/c.bin", Data((0..<60_000).map { UInt8($0 % 7) })); try? FileManager.default.createSymbolicLink(atPath: t.url.path + "/Sample/link", withDestinationPath: "a.txt"); return t.url.appending(path: "Sample") }
    func roundTrip(_ f: ArchiveFormat) async throws {
        let t = Temp(), s = sample(t), a = try await Archive.create([s], to: t.url.appending(path: "out." + f.rawValue), format: f)
        #expect(try await Archive.list(a).filter { $0.kind == .file }.count == 3); #expect(try await Archive.verify(a) == 3)
        let out = try await Archive.extract(a, into: t.dir("x")); #expect(out.lastPathComponent == "Sample" && names(out).count == 4); #expect(try await Migration.matches(s, out))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: out.path + "/link") == "a.txt" && names(t.url.appending(path: "x")) == ["Sample"])
    }
    @Test func zipRoundTrip() async throws { try await roundTrip(.zip) }
    @Test func sevenZipRoundTrip() async throws { try await roundTrip(.sevenZip) }
    @Test func tarRoundTrips() async throws { try await roundTrip(.tar); try await roundTrip(.tarGz) }
    @Test func otherFormatsRoundTrip() async throws { for f in [ArchiveFormat.tarXz, .tarBz2, .cpio] { try await roundTrip(f) } }
    @Test func extractsRAR() async throws { let t = Temp(), a = t.data("old.rar", storedRAR("readme.txt", Data("from a rar".utf8))); #expect(try await Archive.list(a).map(\.path) == ["readme.txt"]); #expect(text(try await Archive.extract(a, into: t.dir("x"))) == "from a rar") }
    @Test func passwordsWorkAndStayPrivate() async throws {
        let t = Temp(), s = sample(t), a = try await Archive.create([s], to: t.url.appending(path: "locked.zip"), format: .zip, password: "dummy pass 1")
        #expect(try await Migration.matches(s, Archive.extract(a, into: t.dir("ok"), password: "dummy pass 1"))); #expect(try await Archive.verify(a, password: "dummy pass 1") == 3)
        await #expect(throws: Problem.self) { try await Archive.extract(a, into: t.dir("no"), password: "wrong") }; await #expect(throws: Problem.self) { try await Archive.extract(a, into: t.dir("no")) }
        #expect(names(t.dir("no")).isEmpty); await #expect(throws: Problem.self) { try await Archive.create([s], to: t.url.appending(path: "x.7z"), format: .sevenZip, password: "p") }
        #expect(try Data(contentsOf: a).range(of: Data("alpha".utf8)) == nil)
    }
    @Test func levelsChangeSize() async throws {
        let t = Temp(), s = sample(t); var size: [Int: Int64] = [:]; for l in [0, 9] { let u = try await Archive.create([s], to: t.url.appending(path: "\(l).zip"), format: .zip, level: l); size[l] = (try u.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) }
        #expect(size[0]! > 60_000 && size[9]! < 5_000); _ = try await Archive.create([s], to: t.url.appending(path: "b.7z"), format: .sevenZip, level: 0)
    }
    @Test func splitsAndJoins() async throws {
        let t = Temp(), f = t.data("big.zip", Data((0..<250_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })), h = try Files.sha256(f), p = try await Archive.split(f, partSize: 100_000); #expect(p.map(\.lastPathComponent) == ["big.zip.001", "big.zip.002", "big.zip.003"])
        let j = try await Archive.join(p[0]); #expect(j.lastPathComponent == "big 2.zip"); #expect(try Files.sha256(j) == h); try FileManager.default.removeItem(at: p[1]); await #expect(throws: Problem.self) { try await Archive.join(p[0]) }
    }
    @Test func refusesUnsafeArchives() async throws {
        func e(_ p: String, _ k: ArchiveEntry.Kind = .file, _ t: String? = nil, _ s: Int64 = 1) -> ArchiveEntry { .init(path: p, size: s, kind: k, target: t) }
        for bad in [[e("../up.txt")], [e("a/../../b")], [e("/etc/x")], [e("l", .link, "/etc")], [e("a/l", .link, "../../x")], [e("l", .link, "sub"), e("l/x")], [e("h", .hardLink, "../x")], [e("dev", .other)], [e("bomb", .file, nil, 200_000_000_000)], [e("dense", .file, nil, 2_000_000_000)]] { #expect(Archive.danger(bad, archiveSize: 1000) != nil, "\(bad)") }
        #expect(Archive.danger([e("a/b/c"), e("a/l", .link, "../a/b"), e("..name")], archiveSize: 1000) == nil); #expect(throws: Problem.self) { try Archive.parseListing("garbage line") }
        // Real files built to escape.
        let t = Temp(), root = t.dir("evil/in"); t.file("evil/out.txt", "gotcha")
        #expect(try await Tool.run("/usr/bin/bsdtar", ["-cPf", t.url.path + "/up.tar", "-C", root.path, "../out.txt"]).ok); try FileManager.default.createSymbolicLink(atPath: root.path + "/esc", withDestinationPath: "/private/tmp"); #expect(try await Tool.run("/usr/bin/bsdtar", ["-cf", t.url.path + "/ln.tar", "-C", root.path, "esc"]).ok)
        for n in ["up.tar", "ln.tar"] { let d = t.dir("dest"); await #expect(throws: Problem.self) { try await Archive.extract(t.url.appending(path: n), into: d) }; #expect(names(d).isEmpty) }
    }
    @Test func downloadMarkIsPassedOn() async throws {
        let t = Temp(), a = try await Archive.create([sample(t)], to: t.url.appending(path: "q.zip"), format: .zip), v = Array("0083;00000000;Test;".utf8); setxattr(a.path, "com.apple.quarantine", v, v.count, 0, 0)
        let o = try await Archive.extract(a, into: t.dir("x")); #expect(getxattr(o.path + "/a.txt", "com.apple.quarantine", nil, 0, 0, 0) > 0)
    }
    @Test func damageIsDetected() async throws {
        let t = Temp(), a = try await Archive.create([sample(t)], to: t.url.appending(path: "d.zip"), format: .zip, level: 0); var d = try Data(contentsOf: a); d.replaceSubrange(d.range(of: Data("alpha".utf8))!, with: Data("alphA".utf8)); try d.write(to: a)
        await #expect(throws: Problem.self) { try await Archive.verify(a) }; await #expect(throws: Problem.self) { try await Archive.list(t.file("no.zip", "not a zip")) }
    }
    @Test func progressAndCancellation() async throws {
        let t = Temp(), s = t.dir("many"); for i in 0..<400 { t.data("many/\(i).bin", Data((0..<20_000).map { _ in UInt8.random(in: 0...255) })) }
        final class Box: @unchecked Sendable { var v: [Double] = []; let l = NSLock(); func add(_ x: Double) { l.withLock { v.append(x) } } }; let b = Box(), out = t.dir("out")
        let a = try await Archive.create([s], to: out.appending(path: "m.zip"), format: .zip) { b.add($0) }; #expect(b.v.count > 300 && b.v.last! > 0.95 && b.v == b.v.sorted())
        let job = Task { try await Archive.create([s], to: out.appending(path: "c.tar.xz"), format: .tarXz, level: 9) }; try await Task.sleep(for: .milliseconds(150)); job.cancel(); await #expect(throws: CancellationError.self) { try await job.value }; #expect(names(out) == [a.lastPathComponent])
    }
    @MainActor @Test func batchExtractionReportsEachFailure() async throws {
        let (s, _) = module(ArchivesModule.self), t = Temp(); for n in ["one", "two"] { t.file("\(n)/f.txt", n); _ = try await Archive.create([t.url.appending(path: n)], to: t.url.appending(path: n + ".zip"), format: .zip) }; let bad = t.file("bad.zip", "nope")
        let r = await s.commands.run("archives.extract", inputs: ["paths": [t.url.path + "/one.zip", bad.path, t.url.path + "/two.zip"].joined(separator: "\n"), "folder": t.dir("out").path]); #expect(r.message == "2 of 3 extracted" && names(t.url.appending(path: "out")) == ["one", "two"]); guard case .success(let x) = r else { return }; #expect(x.detail?.contains("bad.zip") == true)
        #expect(await s.commands.run("archives.list", inputs: ["file": t.url.path + "/one.zip"]).message.hasPrefix("2 entries"))
    }
    @MainActor @Test func finderServicesHandOverFiles() {
        let (s, m) = module(ArchivesModule.self); var opened = ""; s.openModule = { opened = $0 }; let p = NSPasteboard(name: .init("svc-" + UUID().uuidString)); defer { p.releaseGlobally() }
        p.clearContents(); p.writeObjects([URL(filePath: "/tmp/a.zip") as NSURL, URL(filePath: "/tmp/b.txt") as NSURL]); var err: NSString = ""; m.services.extractArchives(p, userData: "", error: &err); #expect(m.incoming?.urls.map(\.path) == ["/tmp/a.zip"] && m.incoming?.extract == true && opened == "archives" && err == "")
    }
}
