import SwiftUI
import UniformTypeIdentifiers
import WSCore

struct MediaPage: View {
    @Environment(\.theme) private var theme
    @Environment(Suite.self) private var suite
    @Bindable var module: MediaModule
    enum Tab: String, CaseIterable { case player = "Player", convert = "Convert" }
    @State private var tab: Tab
    @State private var tool = MediaTool.compressVideo
    @State private var files: [URL] = []
    @State private var options: Inputs = [:]
    @State private var name = ""
    @State private var dropping = false
    init(module: MediaModule, tab: Tab = .player) { self.module = module; _tab = State(initialValue: tab) }
    private var player: PlayerModel { module.player }

    var body: some View {
        Page("Media", subtitle: "Originals are never changed. New files appear beside them.") {
            Button("Open file…") { let f = choose([.movie, .audio]); if !f.isEmpty { tab = .player; open(f) } }.buttonStyle(.wsPrimary)
        } content: {
            Picker("Section", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
            if tab == .player { playerView } else { convert }
        }
        .dropDestination(for: URL.self) { u, _ in let f = u.filter(\.isFileURL); guard !f.isEmpty else { return false }; if tab == .player { open(f) } else { files += f.filter { !files.contains($0) } }; return true } isTargeted: { dropping = $0 }
        .overlay { if dropping { RoundedRectangle(cornerRadius: 8).strokeBorder(theme.accent, lineWidth: 2).padding(6).allowsHitTesting(false) } }
        .onDisappear { player.remember() }
    }
    private func open(_ f: [URL]) { Task { do { try await player.open(f) } catch { suite.notices.post(.error, error.localizedDescription) } } }
    private func choose(_ t: [UTType]) -> [URL] { let p = NSOpenPanel(); p.allowsMultipleSelection = true; p.allowedContentTypes = t; return p.runModal() == .OK ? p.urls : [] }

    @ViewBuilder private var playerView: some View {
        if let p = player.player {
            ZStack(alignment: .bottom) {
                PlayerSurface(player: p)
                if let s = player.subtitle { Text(s).font(.title3.weight(.medium)).multilineTextAlignment(.center).foregroundStyle(.white).padding(.horizontal, 10).padding(.vertical, 5).background(.black.opacity(0.75), in: .rect(cornerRadius: 5)).padding(.bottom, 64).allowsHitTesting(false) }
            }.frame(height: player.hasVideo ? 420 : 90).background(.black, in: .rect(cornerRadius: 8)).clipShape(.rect(cornerRadius: 8))
            ViewThatFits(in: .horizontal) { HStack { transport; Spacer(); tuning }; VStack(alignment: .leading) { HStack { transport }; HStack { tuning } } }
            Block("Up next", note: player.decoding.map { "\($0.codec), \($0.hardware ? "hardware" : "software") decoding" }) {
                HStack { TextField("Playlist name", text: $name).textFieldStyle(.roundedBorder).frame(width: 150); Button("Save") { player.playlists.removeAll { $0.name == name }; player.playlists.append(.init(name: name, files: player.queue.map(\.path))); name = "" }.buttonStyle(.ws).disabled(name.isEmpty) }
            } content: {
                ForEach(Array(player.queue.enumerated()), id: \.offset) { i, u in Row(u.lastPathComponent, symbol: i == player.index ? "play.fill" : "music.note") { if i == player.index { Text("\(Format.duration(player.position)) of \(Format.duration(player.duration))") } else { Button("Play") { Task { try? await player.load(i) } }.buttonStyle(.ws) } } }
            }
        } else {
            EmptyNote("Nothing is open", player.problem ?? "Open or drop a video or audio file. macOS formats such as MP4, MOV, M4A, MP3, WAV and FLAC work. MKV, WebM and AVI do not.")
        }
        if !player.playlists.isEmpty { Block("Playlists") { ForEach(player.playlists) { l in Row(l.name, detail: "\(l.files.count) items", symbol: "music.note.list") {
            Button("Play") { open(l.files.map { URL(filePath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }) }.buttonStyle(.ws)
            Button { player.playlists.removeAll { $0.name == l.name } } label: { Image(systemName: "trash") }.buttonStyle(.plain).help("Delete playlist").accessibilityLabel("Delete \(l.name)")
        } } } }
    }
    @ViewBuilder private var transport: some View {
        CommandButton("media.previousFrame", title: "◂ Frame"); CommandButton("media.nextFrame", title: "Frame ▸"); CommandButton("media.snapshot", title: "Save frame")
        Button(player.subtitleFile == nil ? "Subtitles…" : "Subtitles on") { if let u = choose(["srt", "vtt"].compactMap { UTType(filenameExtension: $0) }).first { do { try player.addSubtitles(u) } catch { suite.notices.post(.error, error.localizedDescription) } } }.buttonStyle(.ws)
    }
    @ViewBuilder private var tuning: some View {
        Picker("Speed", selection: .init(get: { player.speed }, set: { player.speed = $0 })) { ForEach([0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 3], id: \.self) { Text("\($0.formatted())×").tag($0) } }.fixedSize()
        Picker("Equalizer", selection: .init(get: { player.preset }, set: { n in if let p = presets.first(where: { $0.name == n }) { player.apply(p) } })) { ForEach(presets) { Text($0.name).tag($0.name) } }.fixedSize()
    }
    private var presets: [EQPreset] { EQPreset.builtIn + suite.settings.get("audio.eq", [EQPreset]()) }

    @ViewBuilder private var convert: some View {
        HStack(alignment: .top, spacing: Space.l) {
            VStack(alignment: .leading, spacing: 1) { ForEach(MediaTool.allCases) { t in
                Button { tool = t; options = [:]; files = files.filter { f in t.types.contains { UTType(filenameExtension: f.pathExtension)?.conforms(to: $0) == true } } } label: {
                    Label(t.title, systemImage: t.symbol).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.vertical, 5).background(tool == t ? theme.lifted : .clear, in: .rect(cornerRadius: 6)).contentShape(.rect)
                }.buttonStyle(.plain).accessibilityAddTraits(tool == t ? .isSelected : [])
            } }.frame(width: 200)
            VStack(alignment: .leading, spacing: Space.m) {
                Block(tool.title, note: tool.note) {
                    if files.isEmpty { EmptyNote("No files chosen", "Drop files here or choose them.") }
                    ForEach(files, id: \.self) { f in Row(f.lastPathComponent, detail: Format.bytes(Output.size(f))) { Button { files.removeAll { $0 == f } } label: { Image(systemName: "xmark") }.buttonStyle(.plain).help("Remove from list").accessibilityLabel("Remove \(f.lastPathComponent)") } }
                    Button(files.isEmpty ? "Choose files…" : "Add files…") { files += choose(tool.types).filter { !files.contains($0) } }.buttonStyle(.ws)
                }
                VStack(alignment: .leading, spacing: Space.s) { InputFields(fields: tool.options, values: $options) }.frame(maxWidth: 320, alignment: .leading)
                HStack {
                    CommandButton("media." + tool.rawValue, title: files.count > 1 && !tool.takesAll ? "\(tool.title) (\(files.count))" : tool.title, inputs: options.merging(["files": files.map(\.path).joined(separator: "\n")]) { $1 }).disabled(files.isEmpty)
                    if let p = module.progress { VStack(alignment: .leading, spacing: 3) { Text("\(p.file), \(p.done + 1) of \(p.total)").font(.caption).lineLimit(1); Meter((Double(p.done) + p.fraction) / Double(p.total)) }.frame(maxWidth: 240) }
                }
                if let r = module.last {
                    Block("Last result") {
                        ForEach(r.made, id: \.self) { u in Row(u.lastPathComponent, detail: Format.bytes(Output.size(u))) { Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([u]) }.buttonStyle(.ws) } }
                        ForEach(r.failures, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(theme.danger) }
                    }
                }
                Row("Save to", detail: module.folder?.path ?? "Beside the original") { if module.folder != nil { Button("Reset") { module.folder = nil }.buttonStyle(.ws) }; Button("Choose…") { let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; if p.runModal() == .OK { module.folder = p.url } }.buttonStyle(.ws) }
            }
        }
    }
}
