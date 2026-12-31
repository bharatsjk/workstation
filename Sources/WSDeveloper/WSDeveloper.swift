import AppKit
import SwiftUI
import WSCore

/// Modules this target contributes, in sidebar order.
@MainActor public let WSDeveloperModules: [WorkstationModule.Type] = [
    TerminalModule.self, DeveloperModule.self, AIModule.self, AutomationModule.self, NetworkModule.self, TransferModule.self,
]

// MARK: Small shared views

/// Segmented picker for a page's sections.
struct Sections<T: Hashable & CaseIterable & RawRepresentable>: View where T.RawValue == String, T.AllCases: RandomAccessCollection {
    @Binding var selection: T
    var body: some View {
        Picker("Section", selection: $selection) { ForEach(T.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
    }
}
/// Monospaced editor or read-only output on a plain surface.
struct CodeBox: View {
    @Environment(\.theme) private var theme
    let label: String; @Binding var text: String; var height: CGFloat = 130, editable = true
    init(_ label: String, text: Binding<String>, height: CGFloat = 130) { self.label = label; _text = text; self.height = height }
    init(_ label: String, output: String, height: CGFloat = 130) { self.label = label; _text = .constant(output); self.height = height; editable = false }
    var body: some View {
        Group {
            if editable { TextEditor(text: $text).scrollContentBackground(.hidden).padding(6) }
            else { ScrollView { Text(text.isEmpty ? " " : text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10) } }
        }
        .font(.system(size: 12, design: .monospaced)).frame(height: height)
        .background(theme.lifted, in: .rect(cornerRadius: 6)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.line)).accessibilityLabel(label)
    }
}
struct IconButton: View {
    @Environment(\.theme) private var theme
    let label: String, symbol: String, action: () -> Void
    init(_ label: String, _ symbol: String, action: @escaping () -> Void) { self.label = label; self.symbol = symbol; self.action = action }
    var body: some View { Button(action: action) { Image(systemName: symbol).frame(width: 24, height: 22).contentShape(.rect) }.buttonStyle(.plain).foregroundStyle(theme.inkSoft).help(label).accessibilityLabel(label) }
}
struct Field: View {
    let label: String; @Binding var text: String; var prompt = ""
    init(_ label: String, text: Binding<String>, prompt: String = "") { self.label = label; _text = text; self.prompt = prompt }
    var body: some View { TextField(prompt.isEmpty ? label : prompt, text: $text).textFieldStyle(.roundedBorder).accessibilityLabel(label) }
}

@MainActor enum Clipboard {
    /// Only ever called from a button press.
    static func copy(_ s: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string) }
}
@MainActor func pickFolder(_ prompt: String = "Choose") -> URL? {
    let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true; p.prompt = prompt
    return p.runModal() == .OK ? p.url : nil
}
extension Suite {
    /// Real home, or a private stand-in when isolated.
    var home: URL { isIsolated ? dataDirectory.appending(path: "home") : FileManager.default.homeDirectoryForCurrentUser }
}
