import AppKit
import Testing
@testable import WSCore
@testable import WSFiles

func scanTree(_ t: Temp) { t.data("big/movie.mov", Data(count: 400_000)); t.data("big/deep/song.wav", Data(count: 200_000)); t.data("notes.txt", Data(count: 8_000)); t.data("pic.png", Data(count: 40_000)) }

@Suite struct ScanTests {
    @Test func scanMeasuresFoldersAndKinds() async throws {
        let t = Temp(); scanTree(t); try FileManager.default.createSymbolicLink(at: t.url.appending(path: "loop"), withDestinationURL: t.url)
        let s = try await DiskScan.run(t.url)
        #expect(s.fileCount == 4 && s.root.size == s.root.children.reduce(0) { $0 + $1.size } && s.root.size >= 648_000)
        #expect(s.root.children.first?.name == "big" && s.categories.first?.category == .video && s.categories.first { $0.category == .audio }!.size >= 200_000)
        #expect(s.largestFiles.first?.url.lastPathComponent == "movie.mov" && s.largestFolders.first?.url.lastPathComponent == "big" && Files.size(of: t.url.appending(path: "big")) == s.root.children[0].size)
    }
    @Test func treemapFillsItsRectangle() {
        let r = CGRect(x: 0, y: 0, width: 600, height: 300), w = [500.0, 250, 125, 60, 40, 20, 5], l = Treemap.layout(w, in: r)
        #expect(abs(l.reduce(0) { $0 + $1.width * $1.height } - 180_000) < 1)
        for (a, b) in zip(w, l) { #expect(abs(b.width * b.height - a * 180) < 1 && r.insetBy(dx: -0.01, dy: -0.01).contains(b)) }
        for i in l.indices { for j in l.indices where j > i { let x = l[i].intersection(l[j]); #expect(x.isNull || x.width * x.height < 0.5) } }
        #expect(Treemap.layout([0, 0], in: r) == [.zero, .zero])
    }
    @Test func findsExactDuplicatesOnly() async throws {
        let t = Temp(); t.data("a.bin", Data(repeating: 7, count: 90_000), age: 5); t.data("sub/b.bin", Data(repeating: 7, count: 90_000))
        var near = Data(repeating: 7, count: 90_000); near[89_999] = 8; t.data("near.bin", near)
        try FileManager.default.linkItem(at: t.url.appending(path: "near.bin"), to: t.url.appending(path: "hard.bin"))
        let g = try await Finder.duplicates(in: t.url); #expect(g.count == 1 && g[0].files.map(\.url.lastPathComponent) == ["a.bin", "b.bin"] && g[0].reclaimable == 90_000)
    }
    @Test func groupsSimilarImages() async throws {
        let t = Temp()
        func scene(_ shift: CGFloat) -> CGImage { picture { c in c.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)); c.fill(CGRect(x: 0, y: 90, width: 320, height: 110)); c.setFillColor(CGColor(red: 0.9, green: 0.7, blue: 0.1, alpha: 1)); c.fillEllipse(in: CGRect(x: 200 + shift, y: 120, width: 60, height: 60)) } }
        t.data("a.png", encoded(scene(0))); t.data("b.jpg", encoded(scene(3), .jpeg))
        t.data("c.png", encoded(picture { c in for i in 0..<20 { c.setFillColor(CGColor(gray: i % 2 == 0 ? 0 : 0.6, alpha: 1)); c.fill(CGRect(x: i * 16, y: 0, width: 8, height: 200)) } }))
        let g = try await Finder.similarImages(in: t.url); #expect(g.count == 1 && Set(g[0].files.map(\.url.lastPathComponent)) == ["a.png", "b.jpg"])
    }
    @Test func findsTemporaryCachesAndOldDownloads() async throws {
        let t = Temp(); t.file("Downloads/x.crdownload", age: 3); t.file("Downloads/fresh.part"); t.file("Downloads/old.pdf", age: 200); t.file("Downloads/new.pdf"); t.data("Library/Caches/com.example.app/blob", Data(count: 5000))
        let d = t.url.appending(path: "Downloads"); #expect(try await Finder.temporaryFiles(in: d).map(\.url.lastPathComponent) == ["x.crdownload"])
        #expect(try await Finder.caches(in: t.url.appending(path: "Library/Caches")).map(\.url.lastPathComponent) == ["com.example.app"])
        // Added today, so an old file date alone does not flag it. Pretend it is a year later.
        #expect(try await Finder.oldItems(in: d, days: 90).isEmpty)
        #expect(try await Finder.oldItems(in: d, days: 90, now: .now.addingTimeInterval(365 * 86400)).count == 4)
    }
    @Test func filtersCombine() async throws {
        let t = Temp(); t.data("a.mov", Data(count: 5000)); t.data("b.mov", Data(count: 50), age: 30); let c = t.data("c.txt", Data(count: 5000)); try Metadata.setTags(["Work"], c)
        #expect(try await FileFilter(category: .video, minimum: 1000).find(in: t.url).map(\.url.lastPathComponent) == ["a.mov"])
        #expect(try await FileFilter(olderThanDays: 10).find(in: t.url).map(\.url.lastPathComponent) == ["b.mov"]); #expect(try await FileFilter(tag: "work").find(in: t.url).map(\.url.lastPathComponent) == ["c.txt"])
        #expect(try await FileFilter(name: "MOV", modifiedWithinDays: 2).find(in: t.url).map(\.url.lastPathComponent) == ["a.mov"])
    }
    @Test func findsBrokenLinks() async throws {
        let t = Temp(); t.file("real.txt"); let fm = FileManager.default
        try fm.createSymbolicLink(atPath: t.url.path + "/good", withDestinationPath: "real.txt"); try fm.createSymbolicLink(atPath: t.url.path + "/bad", withDestinationPath: "/Volumes/Old name/file")
        let b = try await Finder.brokenLinks(in: t.url); #expect(b.count == 1 && b[0].link.lastPathComponent == "bad" && b[0].target == "/Volumes/Old name/file")
    }
}

@Suite struct FileToolTests {
    @Test func renamesSafelyAndUndoes() throws {
        let t = Temp(), a = t.file("IMG one.txt", "1"), b = t.file("IMG two.txt", "2")
        let m = try Files.apply(RenameRule(find: "IMG ", replace: "", template: "{n} {name}", start: 9).plan([a, b])); #expect(names(t.url) == ["09 one.txt", "10 two.txt"])
        try Files.undo(m); #expect(names(t.url) == ["IMG one.txt", "IMG two.txt"] && text(a) == "1")
        // Swap, which a naive rename would destroy.
        try Files.apply([Move(a, b), Move(b, a)]); #expect(text(a) == "2" && text(b) == "1")
        #expect(throws: Problem.self) { try Files.apply([Move(a, b)]) }; #expect(throws: Problem.self) { try Files.apply(RenameRule(template: "same").plan([a, b])) }; #expect(throws: Problem.self) { try RenameRule(template: "../{name}").plan([a]) }
        #expect(names(t.url).count == 2); try Files.apply(RenameRule(letters: .upper).plan([a])); #expect(names(t.url).contains("IMG ONE.txt"))
    }
    @Test func organizesAndUndoes() throws {
        let t = Temp(); t.file("a.txt"); t.file("b.png"); t.file("c.zip"); t.file("d.part"); t.file("Documents/a.txt", "kept")
        let m = try Files.apply(Organizer.plan(t.url, by: .kind)); #expect(names(t.url) == ["Documents", "Images", "Archives", "d.part"] && names(t.url.appending(path: "Documents")) == ["a.txt", "a 2.txt"] && text(t.url.appending(path: "Documents/a.txt")) == "kept")
        try Files.undo(m); #expect(names(t.url).isSuperset(of: ["a.txt", "b.png", "c.zip"]))
    }
    @Test func checksumsMatchPublishedValues() async throws {
        let t = Temp(), f = t.file("abc", "abc")
        #expect(try await Checksum.sha256.of(f) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"); #expect(try await Checksum.md5.of(f) == "900150983cd24fb0d6963f7d28e17f72"); #expect(try await Checksum.sha1.of(f) == "a9993e364706816aba3e25717850c26c9cd0d89d")
        #expect(try await Checksum.sha512.of(f).hasPrefix("ddaf35a193617aba"))
    }
    @Test func comparesFiles() async throws {
        let t = Temp(), a = t.file("a", "one\ntwo\nthree"), b = t.file("b", "one\n2\nthree"), c = t.file("c", "one\ntwo\nthree")
        #expect(try await Compare.files(a, c).identical); #expect(try await Compare.files(a, b).lines == ["− 2  two", "+ 2  2"])
        #expect(try await Compare.files(a, t.data("d", Data([0xff, 0xfe, 0x00]))).lines.isEmpty)
    }
    @Test func convertsImagesDocumentsAndLists() async throws {
        let t = Temp(), p = t.data("pic.png", encoded(picture { $0.setFillColor(.black); $0.fill(CGRect(x: 0, y: 0, width: 99, height: 99)) }))
        let j = try await Convert.file(p, to: "jpg"); #expect(try Data(contentsOf: j).prefix(2) == Data([0xff, 0xd8]) && Metadata.image(j)?.width == 320 && Files.exists(p))
        let r = try await Convert.file(t.file("n.txt", "Hello there"), to: "rtf"); #expect(text(r)?.hasPrefix("{\\rtf1") == true); #expect(text(try await Convert.file(r, to: "txt")) == "Hello there" || names(t.url).contains("n 2.txt"))
        let l = try await Convert.file(t.file("d.json", #"{"a":1}"#), to: "plist (XML)"); #expect(text(l)?.contains("<key>a</key>") == true)
        await #expect(throws: Problem.self) { try await Convert.file(t.file("bad.png", "not an image"), to: "jpg") }
    }
    @Test func editsMetadataWithoutRecompressing() throws {
        let t = Temp(), u = t.url.appending(path: "gps.jpg"), img = picture { $0.setFillColor(.black); $0.fill(CGRect(x: 0, y: 0, width: 99, height: 99)) }
        let d = CGImageDestinationCreateWithURL(u as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(d, img, [kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 1.5, kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLongitude: 2.5, kCGImagePropertyGPSLongitudeRef: "E"]] as CFDictionary); #expect(CGImageDestinationFinalize(d))
        #expect(Metadata.image(u)?.hasLocation == true); try Metadata.editImage(u, description: "Quay at dawn", author: "Test", removeLocation: true)
        let i = Metadata.image(u); #expect(i == .init(description: "Quay at dawn", author: "Test", hasLocation: false, width: 320, height: 200))
        let when = Date(timeIntervalSince1970: 1_000_000_000); try Metadata.setDates(u, created: when, modified: when); #expect(try FileManager.default.attributesOfItem(atPath: u.path)[.modificationDate] as? Date == when)
    }
    @Test func tagsRoundTrip() throws { let t = Temp(), f = t.file("a"); try Metadata.setTags(["Work", "Red"], f); #expect(Set(Metadata.tags(f)) == ["Work", "Red"]); try Metadata.setTags([], f); #expect(Metadata.tags(f).isEmpty) }
    @MainActor @Test func folderIconsSetAndClear() throws {
        let t = Temp(), d = t.dir("Games"); try Metadata.setFolderIcon(d, symbol: "gamecontroller"); #expect(names(d).contains("Icon\r"))
        try Metadata.setFolderIcon(d, symbol: nil); #expect(!names(d).contains("Icon\r")); #expect(throws: Problem.self) { try Metadata.setFolderIcon(d, symbol: "no.such.symbol") }
    }
    @Test func previewsRender() async throws { let t = Temp(), p = t.data("p.png", encoded(picture { _ in })); let i = try await Metadata.thumbnail(p, side: 64); #expect(i.size.width > 0) }
    @Test func syncKeepsNewerAndExtras() async throws {
        let t = Temp(), a = t.dir("a"), b = t.dir("b"); t.file("a/new.txt", "new"); t.file("a/sub/up.txt", "v2"); t.file("b/sub/up.txt", "v1", age: 2); t.file("a/late.txt", "old", age: 5); t.file("b/late.txt", "newer"); t.file("b/extra.txt", "e")
        let p = try await SyncPlan.make(a, b); #expect(p.items.map(\.kind) == [.extra, .newerThere, .add, .update]); #expect(try await p.run() == 2)
        #expect(text(b.appending(path: "sub/up.txt")) == "v2" && text(b.appending(path: "late.txt")) == "newer" && Files.exists(b.appending(path: "extra.txt")))
        #expect(try await SyncPlan.make(a, b).of(.add).isEmpty); _ = try await SyncPlan.make(a, b).run(removeExtra: .folder(t.url.appending(path: "bin"))); #expect(names(t.url.appending(path: "bin")) == ["extra.txt"] && !Files.exists(b.appending(path: "extra.txt")))
        await #expect(throws: Problem.self) { try await SyncPlan.make(a, a.appending(path: "sub")) }
    }
    @Test func migrationVerifiesBeforeOfferingTrash() async throws {
        let t = Temp(), s = t.dir("Library X"), d = t.dir("drive"); t.file("Library X/a.txt", "a"); t.file("Library X/.hidden", "h"); t.data("Library X/n/b.bin", Data(count: 300_000)); try FileManager.default.createSymbolicLink(atPath: s.path + "/link", withDestinationPath: "a.txt")
        let r = try await Migration.run(s, into: d); #expect(r.files == 3 && Files.exists(s) && names(r.copy) == names(s)); #expect(try await Migration.matches(s, r.copy))
        t.file("Library X/a.txt", "changed"); #expect(try await !Migration.matches(s, r.copy)); await #expect(throws: Problem.self) { try await Migration.run(s, into: d) }
    }
    /// From the startup disk to the drive holding this project, when they differ. Only temporary folders.
    @Test func migrationCrossesPhysicalDrives() async throws {
        let t = Temp(), s = t.dir("Library X"), far = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../.build/ws-drive-\(UUID())").standardizedFileURL
        let vol: (URL) -> String? = { (try? $0.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString }
        guard let a = vol(t.url), let b = vol(URL(filePath: #filePath)), a != b else { print("Skipped: the project is on the startup disk"); return }
        try FileManager.default.createDirectory(at: far, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: far) }
        t.data("Library X/big.bin", Data((0..<8_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })); t.file("Library X/n/é.txt", "x"); t.file("Library X/.hidden", "h")
        let r = try await Migration.run(s, into: far); #expect(r.files == 3 && Files.exists(s)); #expect(try await Migration.matches(s, r.copy)); print("Crossed drives")
    }
    @Test func cancelledCopyLeavesNothing() async throws {
        let t = Temp(), s = t.dir("src"), d = t.dir("dst"); for i in 0..<300 { t.data("src/\(i).bin", Data(count: 20_000)) }
        let job = Task { try await Migration.run(s, into: d) { _, v in if v > 0.05 { withUnsafeCurrentTask { $0?.cancel() } } } }
        await #expect(throws: CancellationError.self) { try await job.value }; #expect(names(d).isEmpty && names(s).count == 300)
    }
    @Test func benchmarkMeasuresAndCleansUp() async throws { let t = Temp(), s = try await DriveTools.benchmark(t.url, megabytes: 16); #expect(s.write > 0 && s.read > 0 && names(t.url).isEmpty) }
    @Test func listsAppsHoldingFiles() async throws {
        #expect(DriveTools.parseLsof("p12\ncFinder\nf3\nn/Volumes/A/x\nf4\nn/Volumes/A/y\np9\ncmds\nn/Volumes/A/z") == [.init(pid: 12, name: "Finder", files: ["/Volumes/A/x", "/Volumes/A/y"]), .init(pid: 9, name: "mds", files: ["/Volumes/A/z"])])
        let t = Temp(), f = try FileHandle(forReadingFrom: t.file("open.txt")); defer { try? f.close() }
        #expect(try await DriveTools.holders(of: t.url).contains { $0.pid == getpid() && $0.files[0].hasSuffix("open.txt") })
    }
    @Test func driveHealthIsHonest() async throws {
        func p(_ s: String) -> Data { Data("<plist version=\"1.0\"><dict><key>SMARTStatus</key><string>\(s)</string><key>SolidState</key><true/><key>BusProtocol</key><string>USB</string></dict></plist>".utf8) }
        #expect(try DriveTools.parseHealth(p("Verified")).smart == "Verified"); let n = try DriveTools.parseHealth(p("Not Supported")); #expect(n.smart == nil && n.note.contains("does not report")); #expect(try DriveTools.parseHealth(p("Failing")).isFailing)
        #expect(try await DriveTools.health(URL(filePath: "/")).note.isEmpty == false)
    }
}

@MainActor @Suite struct StorageModuleTests {
    @Test func systemVolumesReadTheStartupDisk() { let v = SystemVolumes().volumes().first { $0.path == "/" }; #expect(v != nil && v!.total > 0 && v!.free! > 0 && v!.isInternal && !v!.isEjectable && !v!.id.hasPrefix("path:")) }
    @Test func diskReadingFollowsDemand() {
        let (s, m) = module(StorageModule.self); #expect(!m.isSampling && s.readings.values["disk"] == nil)
        s.readings.attach("t"); #expect(m.isSampling && s.readings.values["disk"]?.label == "Kestrel" && s.readings.values["disk"]?.value?.contains("640") == true)
        s.readings.detach("t"); #expect(!m.isSampling)
        m.preferred = "DEMO-EXTERNAL"; (m.source as! FixedVolumes).list.removeLast(); m.events.post(name: NSWorkspace.didUnmountNotification, object: nil)
        #expect(s.readings.values["disk"]?.value == nil && s.readings.values["disk"]?.unavailableReason == "Not connected")
        s.host.setOn("storage", false); #expect(m.scope.activeCount == 0)
    }
    @Test func renamedDriveIsRecognised() async throws {
        let (s, m) = module(StorageModule.self), t = Temp(), v = t.dir("Volumes/Old"); t.file("Volumes/Old/Models/x")
        let src = FixedVolumes([Volume(id: "UUID-1", name: "Old", path: v.path, total: 100, free: 50)]); m.source = src; m.refresh()
        #expect(await s.commands.run("storage.addPlace", inputs: ["path": v.appending(path: "Models").path]).succeeded); m.places = m.places.map { var p = $0; p.bookmark = nil; return p }
        let new = t.url.appending(path: "Volumes/New name"); try FileManager.default.moveItem(at: v, to: new); src.list = [Volume(id: "UUID-1", name: "New name", path: new.path, total: 100, free: 50)]
        m.events.post(name: NSWorkspace.didRenameVolumeNotification, object: nil)
        #expect(s.notices.items.contains { $0.title.contains("“Old” is now called “New name”") } && m.places[0].state(m.volumes) == .moved(new.path + "/Models"))
        #expect(await s.commands.run("storage.repairPlace", inputs: ["id": m.places[0].id], confirmed: true).succeeded); #expect(m.places[0].state(m.volumes) == .present && m.places[0].volumeID == "UUID-1")
        src.list = []; try FileManager.default.moveItem(at: new, to: t.url.appending(path: "gone")); m.events.post(name: NSWorkspace.didUnmountNotification, object: nil)
        #expect(m.places[0].state(m.volumes) == .driveMissing("New name") && s.notices.items.first!.title.contains("disconnected") && s.notices.items.first!.detail!.contains("Models"))
    }
    @Test func bookmarksFollowMovedFolders() throws {
        let t = Temp(), a = t.dir("one"), p = SavedPlace(a, volumes: []); #expect(p.state([]) == .present); try FileManager.default.moveItem(at: a, to: t.url.appending(path: "two"))
        guard case .moved(let n) = p.state([]) else { Issue.record("lost"); return }; #expect(n.hasSuffix("/two"))
    }
    @Test func modelFoldersAreRecognised() async {
        let (s, m) = module(StorageModule.self), t = Temp(); _ = t.dir("ok/blobs"); _ = t.dir("ok/manifests"); _ = t.dir("no")
        guard case .failed = await s.commands.run("storage.addPlace", inputs: ["path": t.url.path + "/no", "kind": "AI models"]) else { Issue.record("accepted"); return }
        #expect(await s.commands.run("storage.addPlace", inputs: ["path": t.url.path + "/ok", "kind": "AI models"]).succeeded); #expect(m.places.map(\.kind) == [.models])
    }
    @Test func lowSpaceWarnsOnce() {
        let (s, m) = module(StorageModule.self), src = m.source as! FixedVolumes; #expect(!m.hasHourly); m.alertGB = 60; #expect(m.hasHourly); m.refresh(); #expect(s.notices.items.isEmpty)
        src.list[0].free = 40_000_000_000; m.refresh(); m.refresh(); #expect(s.notices.items.filter { $0.title.contains("low on space") }.count == 1)
        src.list[0].free = 90_000_000_000; m.refresh(); src.list[0].free = 40_000_000_000; m.refresh(); #expect(s.notices.items.count == 2); m.alertGB = 0; #expect(!m.hasHourly)
    }
    @Test func growthIsRecordedSparsely() {
        let (s, m) = module(StorageModule.self), now = Date.now; m.refresh(); m.recordGrowth(now: now.addingTimeInterval(60)); #expect(s.history.points("storage.DEMO-STARTUP").count == 1)
        (m.source as! FixedVolumes).list[0].free = 100_000_000_000; m.refresh(); m.recordGrowth(now: now.addingTimeInterval(7 * 3600)); #expect(s.history.points("storage.DEMO-STARTUP").map(\.value) == [338e9, 412e9])
    }
    @Test func cleanupIsPreviewedThenTrashed() async throws {
        let (s, m) = module(StorageModule.self), t = Temp(), a = t.file("x.tmp", age: 4), b = t.file("keep.txt")
        #expect(await s.commands.run("storage.cleanup", inputs: ["folder": t.url.path]).succeeded); #expect(m.cleanup?.count == 1)
        guard case .needsConfirmation(let p) = await s.commands.run("storage.trash", inputs: ["paths": a.path]) else { Issue.record("no preview"); return }; #expect(p.changes[0].label == a.path && Files.exists(a))
        #expect(await s.commands.run("storage.trash", inputs: ["paths": a.path], confirmed: true).succeeded); #expect(!Files.exists(a) && Files.exists(b) && m.cleanup?.isEmpty == true && names(s.dataDirectory.appending(path: "Trash")) == ["x.tmp"])
        #expect(await s.commands.run("storage.undo", confirmed: true).succeeded); #expect(Files.exists(a))
        for p in ["/", "/System/Library", NSHomeDirectory(), "/Volumes/Anything", NSHomeDirectory() + "/Documents"] { #expect(StorageModule.isProtected(URL(filePath: p))) }
        guard case .failed = await s.commands.run("storage.trash", inputs: ["paths": "/usr/bin"], confirmed: true) else { Issue.record("moved a system folder"); return }
    }
    @Test func watchReportsChanges() async throws {
        let (s, m) = module(StorageModule.self), t = Temp(); #expect(await s.commands.run("storage.watch", inputs: ["folder": t.url.path]).succeeded); try await Task.sleep(for: .milliseconds(200))
        t.file("arrived.txt"); #expect(await until { m.changes.contains { $0.path.hasSuffix("arrived.txt") } }); #expect(await s.commands.run("storage.stopWatching").succeeded); #expect(m.watching == nil)
    }
    @Test func watchedFolderSortsNewFiles() async throws {
        let (s, m) = module(StorageModule.self), t = Temp(); m.settle = 0.1; #expect(await s.commands.run("storage.autoSort", inputs: ["folder": t.url.path, "by": "Kind"], confirmed: true).succeeded)
        try await Task.sleep(for: .milliseconds(300)); t.file("photo.png"); #expect(await until { Files.exists(t.url.appending(path: "Images/photo.png")) })
        #expect(await s.commands.run("storage.stopSorting", inputs: ["folder": t.url.path]).succeeded); #expect(m.sortRules.isEmpty)
    }
    @Test func driveStartsItsMode() async {
        let (s, m) = module(StorageModule.self); var level = "1"; s.controls.register([SettingControl("lamp", "Lamp", read: { level }, write: { level = $0 })], module: "x")
        s.modes.custom = [ModeDefinition(id: "work", name: "Work", symbol: "circle", summary: "", actions: [ModeAction("l", "Lamp", .set(control: "lamp", value: "5"))], isBuiltIn: false)]
        #expect(await s.commands.run("storage.onMount", inputs: ["volume": "DEMO-EXTERNAL", "mode": "work"], confirmed: true).succeeded)
        let src = m.source as! FixedVolumes, d = src.list.removeLast(); m.events.post(name: NSWorkspace.didUnmountNotification, object: nil); #expect(level == "1")
        src.list.append(d); m.events.post(name: NSWorkspace.didMountNotification, object: nil); #expect(await until { level == "5" }); await s.modes.restoreAll(); #expect(level == "1")
    }
    @Test func backupsRunWhenDue() async throws {
        let (s, m) = module(StorageModule.self), t = Temp(); t.file("src/a.txt", "1"); let dst = t.url.appending(path: "copies")
        #expect(await s.commands.run("storage.addBackup", inputs: ["source": t.url.path + "/src", "destination": dst.path, "hours": "6"], confirmed: true).succeeded); #expect(names(dst) == ["a.txt"] && !m.backups[0].isDue() && m.backups[0].isDue(.now.addingTimeInterval(7 * 3600)) && m.hasHourly)
        t.file("src/b.txt", "2"); m.runDueBackups(now: .now.addingTimeInterval(7 * 3600)); #expect(await until { names(dst) == ["a.txt", "b.txt"] })
    }
    @Test func smartFoldersPersist() async {
        let (s, m) = module(StorageModule.self), t = Temp(); t.data("v.mov", Data(count: 2_000_000)); t.file("n.txt")
        #expect(await s.commands.run("storage.saveSmart", inputs: ["title": "Video", "folder": t.url.path, "kind": "Video", "minimum": "1"]).succeeded); #expect(await s.commands.run("storage.openSmart", inputs: ["id": m.smartFolders[0].id]).succeeded); #expect(m.found?.map(\.url.lastPathComponent) == ["v.mov"])
    }
    @Test func ejectExplainsItself() async {
        let (s, _) = module(StorageModule.self); guard case .needsConfirmation = await s.commands.run("storage.eject", inputs: ["volume": "Kestrel"]) else { Issue.record("no preview"); return }
        guard case .failed(let m) = await s.commands.run("storage.eject", inputs: ["volume": "Macintosh HD"]) else { Issue.record("offered the startup disk"); return }; #expect(m.contains("cannot be ejected"))
    }
}

/// Each of these once failed. Found by a review of the finished code.
@MainActor @Suite struct FileReviewFindings {
    @Test func verifiedMovesRefuseWhatTheyCannotCopy() async throws {
        let t = Temp(), home = t.dir("old home"), d = t.dir("drive"); t.file("old home/a.txt", "a"); t.file("old home/Library/Containers/app/data", "x")
        await #expect(throws: Problem.self) { try await Migration.run(home, into: d) }; #expect(names(d).isEmpty)
        let s = t.dir("src"); t.file("src/ok.txt", "ok"); t.file("src/shut/secret.txt", "s"); let shut = s.appending(path: "shut")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: shut.path); defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shut.path) }
        await #expect(throws: (any Error).self) { try await Migration.run(s, into: d) }; #expect(names(d).isEmpty)
        // The same gap would have called the backup copies extras.
        t.file("backup/ok.txt", "ok"); t.file("backup/shut/secret.txt", "s"); await #expect(throws: (any Error).self) { try await SyncPlan.make(s, t.url.appending(path: "backup")) }
    }
    @Test func aLostLinkFailsTheCheck() async throws {
        let t = Temp(), s = t.dir("s"), d = t.dir("d"); t.file("s/a.txt", "a"); let r = try await Migration.run(s, into: d); #expect(try await Migration.matches(s, r.copy))
        try FileManager.default.createSymbolicLink(atPath: s.path + "/late", withDestinationPath: "a.txt"); #expect(try await !Migration.matches(s, r.copy))
    }
    @Test func leftoversSpareOtherApps() {
        let t = Temp(), a = AppIndex.read(makeApp(t, "Chrome", id: "com.google.Chrome"))!, c = AppIndex.read(makeApp(t, "Chrome Canary", id: "com.google.Chrome.canary"))!, l = t.dir("Library")
        for p in ["Caches/com.google.Chrome/x", "Preferences/com.google.Chrome.plist", "Caches/com.google.Chrome.canary/x", "Preferences/com.google.Chrome.canary.plist"] { t.file("Library/" + p) }
        #expect(Set(AppTools.leftovers(a, library: l, installed: [a, c]).map(\.lastPathComponent)) == ["com.google.Chrome", "com.google.Chrome.plist"])
        let other = Temp(), copy = AppIndex.read(makeApp(other, "Chrome", id: "com.google.Chrome"))!; #expect(AppTools.leftovers(a, library: l, installed: [a, copy]).isEmpty)
    }
    @Test func unreadableSyncedClipsAreNeverReplaced() throws {
        let t = Temp(), s = WSCore.Suite.testing(), store = ClipStore(db: s.db, secrets: s.secrets), f = t.file(ClipSync.fileName, "other Mac"); store.open()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: f.path); #expect(throws: Problem.self) { try ClipSync.run(store, folder: t.url, passphrase: "correct horse") }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: f.path); #expect(try String(contentsOf: f, encoding: .utf8) == "other Mac")
    }
    @Test func privateClipboardSurvivesARestart() {
        let s = WSCore.Suite.testing(), m = ClipboardModule(suite: s); m.setCapture(true); m.setPrivate(minutes: 0); #expect(!m.isPolling)
        let again = ClipboardModule(suite: s); again.activate(); #expect(again.isPrivate && !again.isPolling); again.setPrivate(minutes: nil); #expect(again.isPolling); again.scope.releaseAll()
        let third = ClipboardModule(suite: s); third.activate(); #expect(!third.isPrivate); third.scope.releaseAll(); m.scope.releaseAll()
    }
    @Test func privacyModePausesAppHistory() {
        let s = WSCore.Suite.testing(), m = AppsModule(suite: s, index: AppIndex(roots: [])), t0 = Date.now; s.settings.set("apps.trackUsage", true)
        m.became("com.a", at: t0); m.became("com.b", at: t0 + 10); #expect(m.usageTotals().map(\.id) == ["com.a"])
        s.settings.set("privacy.mode", true); m.trackUsage(); let kept = m.usage; m.became("com.c", at: t0 + 60); m.became("com.d", at: t0 + 90); #expect(m.usage == kept && m.tracksUsage); m.scope.releaseAll()
    }
}
