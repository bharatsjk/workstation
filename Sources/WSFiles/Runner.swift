import SwiftUI
import WSCore

/// A command chosen from a menu or list. Goes through the same checks, form and preview as `CommandButton`.
struct RunRequest: Equatable { var id: String, inputs: Inputs = [:] }
extension View {
    func runs(_ request: Binding<RunRequest?>, onDone: @escaping (CommandOutcome) -> Void = { _ in }) -> some View { modifier(Runner(request: request, onDone: onDone)) }
    /// Accepts dropped files.
    func takesFiles(_ body: @escaping ([URL]) -> Void) -> some View { dropDestination(for: URL.self) { urls, _ in let f = urls.filter(\.isFileURL); if !f.isEmpty { body(f) }; return !f.isEmpty } }
}
private struct Runner: ViewModifier {
    @Environment(Suite.self) private var suite
    @Binding var request: RunRequest?
    let onDone: (CommandOutcome) -> Void
    @State private var preview: (RunRequest, CommandPreview)?
    @State private var form: (RunRequest, [CommandInput])?
    func body(content: Content) -> some View {
        content.onChange(of: request) { if let r = request { request = nil; go(r, false) } }
            .sheet(isPresented: .init(get: { preview != nil }, set: { if !$0 { preview = nil } })) {
                if let (r, p) = preview { ConfirmSheet(preview: p) { ok in preview = nil; if ok { go(r, true) } } }
            }
            .sheet(isPresented: .init(get: { form != nil }, set: { if !$0 { form = nil } })) {
                if let (r, f) = form { InputSheet(title: suite.commands.commands[r.id]?.title ?? "", fields: f, initial: r.inputs) { v in form = nil; if let v { go(RunRequest(id: r.id, inputs: v), false) } } }
            }
    }
    private func go(_ r: RunRequest, _ confirmed: Bool) {
        Task {
            let out = await suite.commands.run(r.id, inputs: r.inputs, confirmed: confirmed)
            switch out {
            case .needsConfirmation(let p): preview = (r, p); return
            case .needsInput(let f): form = (r, f); return
            case .success(let s): suite.notices.post(.success, s.message, detail: s.detail)
            case .cancelled: break
            default: suite.notices.post(.error, out.message, command: r.id)
            }
            onDone(out)
        }
    }
}

/// Pick a folder or type its path.
struct FolderField: View {
    let label: String; @Binding var path: String; var files = false
    var body: some View {
        HStack(spacing: Space.s) {
            TextField(label, text: $path).textFieldStyle(.roundedBorder).frame(minWidth: 160, maxWidth: 420)
            Button("Choose…") {
                let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = files; p.allowsMultipleSelection = false
                if p.runModal() == .OK, let u = p.url { path = u.path }
            }.buttonStyle(.ws)
        }
    }
}
/// Several files, one path per line, by drop or by choosing.
struct FileDrop: View {
    @Environment(\.theme) private var theme
    let prompt: String; @Binding var files: [URL]
    var body: some View {
        HStack(alignment: .top, spacing: Space.m) {
            VStack(alignment: .leading, spacing: 2) {
                if files.isEmpty { Text(prompt).foregroundStyle(theme.inkSoft) }
                ForEach(files.prefix(6), id: \.self) { Text($0.lastPathComponent).lineLimit(1).truncationMode(.middle) }
                if files.count > 6 { Text("and \(files.count - 6) more").font(.caption).foregroundStyle(theme.inkSoft) }
            }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            if !files.isEmpty { Button("Clear") { files = [] }.buttonStyle(.ws) }
            Button("Choose…") {
                let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = true; p.allowsMultipleSelection = true
                if p.runModal() == .OK { add(p.urls) }
            }.buttonStyle(.ws)
        }
        .padding(Space.m).overlay(RoundedRectangle(cornerRadius: Space.radius).strokeBorder(theme.line, style: .init(lineWidth: 1, dash: [4, 3])))
        .contentShape(.rect).takesFiles(add)
    }
    private func add(_ urls: [URL]) { files += urls.filter { !files.contains($0) } }
}
extension [URL] { var joinedPaths: String { map(\.path).joined(separator: "\n") } }
