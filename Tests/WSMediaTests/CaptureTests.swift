import AppKit
import ScreenCaptureKit
import Testing
@testable import WSCore
@testable import WSMedia

@MainActor func captureRig(_ granted: Set<PermissionKind> = [.screenRecording]) -> (WSCore.Suite, CaptureModule, SimulatedScreen) {
    let s = WSCore.Suite.testing(granted: granted, modules: [CaptureModule.self]); s.host.setOn("capture", true); let m = s.host.module(CaptureModule.self)!; return (s, m, m.source as! SimulatedScreen)
}
func words(_ s: String, _ w: Int = 700, _ h: Int = 160, at p: CGPoint = .init(x: 30, y: 60)) -> CGImage {
    picture(w, h) { c in c.textPosition = p; CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: 44), .foregroundColor: NSColor.black])), c) }
}

@MainActor @Suite struct CaptureTests {
    @Test func captureIsOffByDefaultAndNeedsPermission() async {
        let s = WSCore.Suite.testing(modules: WSMediaModules); #expect(!s.host.isOn("capture")); #expect(Set(s.host.infos.map(\.id)).isSuperset(of: ["windows", "audio", "media", "capture"]))
        let (t, m, _) = captureRig([]); for id in ["capture.region", "capture.screen", "capture.window", "capture.text", "capture.scrolling"] { guard case .denied = await t.commands.run(id) else { Issue.record("\(id) ran"); return } }; #expect(m.history.isEmpty)
    }
    @Test func capturesSaveNameAndRemember() async throws {
        let (s, m, src) = captureRig(); m.template = "{app} {type} {n}"
        #expect(await s.commands.run("capture.window").succeeded); #expect(m.history[0].url.lastPathComponent == "Editor Screenshot 1.png")
        #expect(await s.commands.run("capture.region").succeeded); let i = try ImageTools.load(m.history[0].url); #expect(i.width == 200 && i.height == 120); #expect(Pixels(i)[0, 0] == Pixels(src.picture)[40, 30])
        #expect(m.board.canReadObject(forClasses: [NSImage.self])); m.format = "jpg"; m.copies = false; m.board.clearContents(); m.folder = scratch(); _ = await s.commands.run("capture.screen"); #expect(m.history[0].url.pathExtension == "jpg"); #expect(m.history[0].url.deletingLastPathComponent().path == m.folder.path); #expect(m.board.types?.isEmpty != false)
        src.region = nil; guard case .cancelled = await s.commands.run("capture.region") else { Issue.record("not cancelled"); return }; #expect(m.history.count == 3)
        _ = await s.commands.run("capture.pin"); #expect(m.pins.pins.count == 1)
        guard case .needsConfirmation = await s.commands.run("capture.trash") else { Issue.record("no preview"); return }
        let f = m.history[0].path; _ = await s.commands.run("capture.trash", confirmed: true); #expect(!FileManager.default.fileExists(atPath: f)); #expect(m.history.count == 2); #expect(!s.settings.exportAll().keys.contains { $0.contains("capture.history") })
    }
    /// The exported file must hold nothing of the hidden area: not in pixels, not as text, not as metadata.
    @Test func redactionDestroysPixelsInTheExportedFile() async throws {
        let (_, m, _) = captureRig(); let secret = words("PIN 4417 8823"), area = CGRect(x: 10, y: 20, width: 600, height: 120)
        for f in ["png", "jpg", "heic"] {
            m.format = "png"; let shot = try m.save(secret, kind: "Screenshot"); m.format = f
            // Marks drawn after or across the redaction must not bring anything back.
            let out = try m.export(shot, [.init(.blur, [.init(x: 0, y: 0), .init(x: 690, y: 150)]), .init(.redact, [area.origin, .init(x: area.maxX, y: area.maxY)]), .init(.highlight, [.init(x: 0, y: 0), .init(x: 690, y: 150)])], nil)
            let p = Pixels(try ImageTools.load(out.url)); var seen = Set<Pixels.RGB>(), worst = 0
            for y in Int(area.minY) + 8..<Int(area.maxY) - 8 { for x in Int(area.minX) + 8..<Int(area.maxX) - 8 { let c = p[x, y]; seen.insert(c); worst = max(worst, Int(c.r), Int(c.g), Int(c.b)) } }
            if f == "png" { #expect(seen == [.init(r: 0, g: 0, b: 0)]) } else { #expect(worst <= 4, "\(f)") }
            #expect(try await !TextReader.read(ImageTools.load(out.url)).contains("44")); #expect(ImageTools.privateMetadata(out.url).isEmpty)
            #expect(try CGImageSourceGetCount(#require(CGImageSourceCreateWithURL(out.url as CFURL, nil))) == 1); #expect(FileManager.default.fileExists(atPath: shot.path))
        }
        // Two different secrets export to identical bytes once hidden, so the file cannot depend on them.
        func bytes(_ i: CGImage) throws -> Data { let u = scratch().appending(path: "x.png"); try ImageTools.write(Annotator.render(i, [.init(.redact, [.zero, .init(x: 700, y: 160)])]), to: u, type: .png); return try Data(contentsOf: u) }
        #expect(try bytes(secret) == bytes(words("PIN 0000 1111")))
    }
    @Test func annotationsDrawWhereExpected() throws {
        let base = picture(300, 200); func px(_ a: [Annotation]) throws -> Pixels { Pixels(try Annotator.render(base, a)) }; let white = Pixels.RGB(r: 255, g: 255, b: 255), red = Pixels.RGB(r: 0xC0, g: 0x39, b: 0x2B)
        #expect(try px([.init(.line, [.init(x: 10, y: 50), .init(x: 200, y: 50)])])[100, 50] == red); let box = try px([.init(.box, [.init(x: 20, y: 20), .init(x: 120, y: 80)])]); #expect(box[70, 20] == red); #expect(box[70, 50] == white)
        #expect(try px([.init(.arrow, [.init(x: 10, y: 100), .init(x: 150, y: 100)])])[140, 100] == red); #expect(try px([.init(.pen, [.init(x: 5, y: 5), .init(x: 60, y: 60), .init(x: 120, y: 5)])])[60, 59] == red); #expect(try px([.init(.oval, [.init(x: 20, y: 20), .init(x: 120, y: 80)])])[70, 20] == red)
        #expect(try px([.init(.highlight, [.init(x: 0, y: 0), .init(x: 50, y: 50)])])[20, 20] == .init(r: 0xFF, g: 0xE3, b: 0x4D)); let num = try px([.init(.number, [.init(x: 150, y: 100)])]); #expect(num[138, 100] == red); let t = try px([.init(.text, [.init(x: 40, y: 40)], text: "HHHH", width: 6)]); #expect((40..<140).contains { t[$0, 62] == red }); #expect(t[40, 150] == white)
        let noisy = picture(300, 200, noise: true); for k in [Annotation.Kind.blur, .pixelate] { let a = Pixels(noisy), b = Pixels(try Annotator.render(noisy, [.init(k, [.init(x: 50, y: 50), .init(x: 150, y: 150)])])); #expect(a[10, 10] == b[10, 10]); func contrast(_ p: Pixels) -> Int { (60..<140).reduce(0) { $0 + abs(Int(p[$1, 100].r) - Int(p[$1 + 1, 100].r)) } }; #expect(contrast(b) * 5 < contrast(a), "\(k)") }
    }
    @Test func backgroundsFrameTheCapture() throws { let i = try Annotator.render(picture(200, 100), [], backdrop: .init(color: 0x153D32, padding: 0.1, radius: 10, shadow: false)); #expect(i.width == 240 && i.height == 140); let p = Pixels(i); #expect(p[2, 2].hex == "#153D32"); #expect(p[21, 21].hex == "#153D32"); #expect(p[120, 70].hex == "#FFFFFF") }
    @Test func textIsRecognizedAndCopied() async throws {
        let (s, m, src) = captureRig(); src.picture = words("Quarterly report 2026"); src.region = .init(display: "", rect: .init(x: 0, y: 0, width: 700, height: 160))
        #expect(await s.commands.run("capture.text").succeeded); #expect(m.board.string(forType: .string) == "Quarterly report 2026"); #expect(!s.log.export().contains("Quarterly"))
        src.picture = picture(700, 160); #expect(await s.commands.run("capture.text").succeeded == false)
    }
    @Test func paletteFindsTheMainColors() async throws { let (s, _, src) = captureRig(); let u = scratch().appending(path: "p.png"); try ImageTools.write(src.picture, to: u, type: .png); guard case .success(let r) = await s.commands.run("capture.palette", inputs: ["file": u.path]) else { Issue.record("failed"); return }; #expect(Set(r.copyable!.split(separator: "\n").map(String.init)) == ["#EFE7D6", "#153D32", "#C6AD82", "#57232D"]) }
    @Test func scrollingFramesJoinExactly() async throws {
        let page = picture(240, 900, noise: true) { c in for y in 0..<30 { c.setFillColor(.init(gray: CGFloat(y % 7) / 7, alpha: 1)); c.fill(CGRect(x: 10, y: y * 30, width: 150, height: 14)) } }; func view(_ y: Int) -> CGImage { page.cropping(to: .init(x: 0, y: y, width: 240, height: 300))! }
        var s = Stitcher(); #expect(s.add(view(0)) == 300); #expect(s.add(view(0)) == 0); #expect(s.add(view(130)) == 130); #expect(s.add(view(390)) == 260); #expect(s.add(view(600)) == 210); #expect(s.add(picture(240, 300)) == nil)
        let out = try s.image(); #expect(out.height == 900); #expect(Pixels(out).data == Pixels(page).data)
        let (t, m, src) = captureRig(); src.picture = page; src.region = .init(display: "", rect: .init(x: 0, y: 0, width: 240, height: 300)); _ = await t.commands.run("capture.scrolling"); #expect(m.stitching == 1); _ = await t.commands.run("capture.scrolling"); #expect(m.stitching == 0); #expect(m.history.first?.height == 300)
    }
    @Test func keystrokesHideTypingAndPasswords() {
        func l(_ k: UInt16, _ c: String, _ f: NSEvent.ModifierFlags = [], secure: Bool = false, typing: Bool = false) -> String? { KeystrokeFilter.label(keyCode: k, characters: c, flags: f, secureInput: secure, showTyping: typing) }
        #expect(l(36, "\r") == "↩"); #expect(l(49, " ", .command) == "⌘Space"); #expect(l(0, "a") == nil); #expect(l(0, "å", .option) == nil); #expect(l(0, "a", typing: true) == "a")
        #expect(l(0, "a", secure: true, typing: true) == nil); #expect(l(36, "\r", secure: true) == nil); #expect(l(9, "v", .command, secure: true) == nil)
    }
    @Test func recordingOptionsReachTheStream() { let c = SCStreamConfiguration(); c.width = 301; c.height = 201; Recorder.configure(c, .init(systemAudio: true, microphone: true, clicks: true, cursor: false, fps: 60)); #expect(c.capturesAudio && c.captureMicrophone && c.showMouseClicks && !c.showsCursor && c.excludesCurrentProcessAudio); #expect(c.width == 300 && c.height == 200); #expect(c.minimumFrameInterval.timescale == 60) }
}
