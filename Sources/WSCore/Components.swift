import SwiftUI

// Shared building blocks. Use these before inventing a new container.

/// Standard page: modest serif title, one optional primary action, scrolling body.
public struct Page<Actions: View, Content: View>: View {
    @Environment(\.theme) private var theme
    let title: String, subtitle: String?, actions: Actions, content: Content
    public init(_ title: String, subtitle: String? = nil, @ViewBuilder actions: () -> Actions = { EmptyView() }, @ViewBuilder content: () -> Content) {
        self.title = title; self.subtitle = subtitle; self.actions = actions(); self.content = content()
    }
    @Environment(\.staticLayout) private var isStatic
    public var body: some View {
        Group {
            if isStatic { stack.frame(maxHeight: .infinity, alignment: .top).clipped() } else { ScrollView { stack } }
        }.background(theme.base).foregroundStyle(theme.ink)
    }
    private var stack: some View {
            VStack(alignment: .leading, spacing: Space.l) {
                HStack(alignment: .firstTextBaseline, spacing: Space.m) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(Typeface.display(26)).foregroundStyle(theme.ink).accessibilityAddTraits(.isHeader)
                        if let subtitle { Text(subtitle).font(.callout).foregroundStyle(theme.inkSoft).fixedSize(horizontal: false, vertical: true) }
                    }
                    Spacer(minLength: Space.m)
                    HStack(spacing: Space.s) { actions }
                }
                content
            }
            .padding(.horizontal, 28).padding(.vertical, 22).frame(maxWidth: 1080, alignment: .leading).frame(maxWidth: .infinity)
    }
}

/// Titled group with a hairline. Not a card.
public struct Block<Trailing: View, Content: View>: View {
    @Environment(\.theme) private var theme
    let title: String, note: String?, trailing: Trailing, content: Content
    public init(_ title: String, note: String? = nil, @ViewBuilder trailing: () -> Trailing = { EmptyView() }, @ViewBuilder content: () -> Content) {
        self.title = title; self.note = note; self.trailing = trailing(); self.content = content()
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                if let note { Text(note).font(.caption).foregroundStyle(theme.inkSoft) }
                Spacer(); trailing
            }
            Rectangle().fill(theme.line).frame(height: 1)
            content
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Label on the left, value or control on the right.
public struct Row<Trailing: View>: View {
    @Environment(\.theme) private var theme
    let title: String, detail: String?, symbol: String?, trailing: Trailing
    public init(_ title: String, detail: String? = nil, symbol: String? = nil, @ViewBuilder trailing: () -> Trailing = { EmptyView() }) {
        self.title = title; self.detail = detail; self.symbol = symbol; self.trailing = trailing()
    }
    public var body: some View {
        HStack(spacing: Space.m) {
            if let symbol { Image(systemName: symbol).frame(width: 20).foregroundStyle(theme.accent).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(2).truncationMode(.middle)
                if let detail { Text(detail).font(.caption).foregroundStyle(theme.inkSoft).lineLimit(3).truncationMode(.middle) }
            }
            Spacer(minLength: Space.m)
            trailing.font(.body.monospacedDigit())
        }.padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading)
    }
}
public extension Row where Trailing == Text {
    /// Nil shows as Unavailable, never zero.
    init(_ title: String, value: String?, detail: String? = nil, symbol: String? = nil) {
        self.init(title, detail: detail, symbol: symbol) { Text(value ?? "Unavailable") }
    }
}

public struct WSButtonStyle: ButtonStyle {
    public enum Kind { case primary, secondary, danger }
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    let kind: Kind
    public init(_ kind: Kind = .secondary) { self.kind = kind }
    public func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.body.weight(kind == .primary ? .semibold : .regular)).lineLimit(1).fixedSize()
            .padding(.horizontal, 12).padding(.vertical, 5)
            .foregroundStyle(kind == .primary ? theme.onAccent : kind == .danger ? theme.danger : theme.ink)
            .background(kind == .primary ? theme.accent : theme.lifted, in: .rect(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(focused ? theme.accent : kind == .primary ? .clear : theme.line, lineWidth: focused ? 2 : 1))
            .opacity(enabled ? (c.isPressed ? 0.75 : 1) : 0.45).contentShape(.rect)
    }
}
public extension ButtonStyle where Self == WSButtonStyle {
    static var ws: WSButtonStyle { .init() }
    static var wsPrimary: WSButtonStyle { .init(.primary) }
    static var wsDanger: WSButtonStyle { .init(.danger) }
}

/// Word plus symbol, so meaning never rests on color.
public struct Tag: View {
    @Environment(\.theme) private var theme
    let text: String, symbol: String?, strong: Bool
    public init(_ text: String, symbol: String? = nil, strong: Bool = false) { self.text = text; self.symbol = symbol; self.strong = strong }
    public var body: some View {
        HStack(spacing: 4) { if let symbol { Image(systemName: symbol) }; Text(text) }
            .font(.caption).lineLimit(1).fixedSize().padding(.horizontal, 7).padding(.vertical, 2)
            .foregroundStyle(strong ? theme.accent : theme.inkSoft)
            .overlay(Capsule().strokeBorder(strong ? theme.accent.opacity(0.6) : theme.line))
    }
}

public struct EmptyNote<Action: View>: View {
    @Environment(\.theme) private var theme
    let title: String, detail: String, action: Action
    public init(_ title: String, _ detail: String, @ViewBuilder action: () -> Action = { EmptyView() }) { self.title = title; self.detail = detail; self.action = action() }
    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.body.weight(.medium))
            Text(detail).font(.callout).foregroundStyle(theme.inkSoft).fixedSize(horizontal: false, vertical: true)
            action.padding(.top, 4)
        }.padding(.vertical, Space.m).frame(maxWidth: 520, alignment: .leading)
    }
}

/// Narrow strip of readings separated by hairlines.
public struct ReadingStrip: View {
    @Environment(\.theme) private var theme
    let readings: [Reading]
    public init(_ readings: [Reading]) { self.readings = readings }
    public var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { t in
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 0) { cells(t.date, divided: true) }
                LazyVGrid(columns: [.init(.flexible(), alignment: .topLeading), .init(.flexible(), alignment: .topLeading)], spacing: Space.m) { cells(t.date, divided: false) }
            }
        }
        .padding(.vertical, Space.m)
        .overlay(alignment: .top) { Rectangle().fill(theme.line).frame(height: 1) }.overlay(alignment: .bottom) { Rectangle().fill(theme.line).frame(height: 1) }
    }
    @ViewBuilder private func cells(_ now: Date, divided: Bool) -> some View {
        ForEach(Array(readings.enumerated()), id: \.element.id) { i, r in
            if divided, i > 0 { Rectangle().fill(theme.line).frame(width: 1, height: 46).padding(.horizontal, Space.m) }
            VStack(alignment: .leading, spacing: 2) {
                Text(r.label).font(.caption).foregroundStyle(theme.inkSoft)
                Text(r.value ?? "Unavailable").font(r.value == nil ? .callout : .title3.weight(.medium)).monospacedDigit()
                Text(r.value == nil ? (r.unavailableReason ?? "No reading") : [r.detail, r.sampledAt.map { Format.age($0, now: now) }].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(theme.inkSoft).lineLimit(2)
            }.frame(minWidth: 128, maxWidth: .infinity, alignment: .topLeading).accessibilityElement(children: .combine)
        }
    }
}

/// Plain line chart. No gradient, no glow. Draws only when its data changes.
public struct TrendChart: View {
    @Environment(\.theme) private var theme
    let values: [Double], ceiling: Double?, unit: String, format: (Double) -> String, start: String, end: String
    public init(_ values: [Double], ceiling: Double? = nil, unit: String, start: String = "", end: String = "Now", format: @escaping (Double) -> String = { $0.formatted(.number.precision(.fractionLength(0))) }) {
        self.values = values; self.ceiling = ceiling; self.unit = unit; self.start = start; self.end = end; self.format = format
    }
    public var body: some View {
        let finite = values.filter(\.isFinite), top = max(ceiling ?? (finite.max() ?? 1) * 1.15, 0.0001)
        VStack(spacing: 4) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .trailing) { Text(format(top)); Spacer(); Text(format(top / 2)); Spacer(); Text(format(0)) }
                    .font(.caption2.monospacedDigit()).foregroundStyle(theme.inkSoft).frame(minWidth: 34, alignment: .trailing)
                Canvas { ctx, size in
                    for f in [0, 0.5, 1.0] {
                        let y = max(0.5, min(size.height - 0.5, size.height * f))
                        ctx.stroke(Path { $0.move(to: .init(x: 0, y: y)); $0.addLine(to: .init(x: size.width, y: y)) }, with: .color(theme.line), lineWidth: 1)
                    }
                    guard values.count > 1 else { return }
                    var path = Path(), pen = false
                    for (i, v) in values.enumerated() {
                        guard v.isFinite else { pen = false; continue }
                        let p = CGPoint(x: size.width * Double(i) / Double(values.count - 1), y: size.height * (1 - min(v / top, 1)))
                        if pen { path.addLine(to: p) } else { path.move(to: p); pen = true }
                    }
                    ctx.stroke(path, with: .color(theme.accent), style: .init(lineWidth: 1.5, lineJoin: .round))
                }
            }
            HStack { Text(start); Spacer(); Text(unit); Spacer(); Text(end) }.font(.caption2).foregroundStyle(theme.inkSoft).padding(.leading, 42)
        }
        .overlay { if finite.count < 2 { Text("Collecting readings").font(.callout).foregroundStyle(theme.inkSoft) } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(unit) chart").accessibilityValue(finite.last.map { "Latest \(format($0)), highest \(format(finite.max() ?? 0))" } ?? "No readings yet")
    }
}

/// Thin proportional bar with a text value beside it.
public struct Meter: View {
    @Environment(\.theme) private var theme
    let fraction: Double
    public init(_ fraction: Double) { self.fraction = fraction }
    public var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) { Capsule().fill(theme.line); Capsule().fill(theme.accent).frame(width: max(2, g.size.width * min(max(fraction, 0), 1))) }
        }.frame(height: 4).accessibilityHidden(true)
    }
}

public struct PreviewList: View {
    @Environment(\.theme) private var theme
    let preview: CommandPreview
    public init(_ preview: CommandPreview) { self.preview = preview }
    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(preview.changes.prefix(60).enumerated()), id: \.offset) { _, c in
                Row(c.label, detail: c.from.map { "\($0)  →  \(c.to)" } ?? c.to) { Tag(c.reversible ? "Can undo" : "One way", symbol: c.reversible ? "arrow.uturn.backward" : "arrow.right") }
            }
            if preview.changes.count > 60 { Text("and \(preview.changes.count - 60) more").font(.caption).foregroundStyle(theme.inkSoft) }
            if let w = preview.warning { Label(w, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(theme.danger).padding(.top, Space.s).fixedSize(horizontal: false, vertical: true) }
        }
    }
}

/// Runs a registered command from any page, with its input form, preview, progress and result.
public struct CommandButton: View {
    @Environment(Suite.self) private var suite
    let id: String, title: String?, inputs: Inputs, style: WSButtonStyle.Kind, onDone: (CommandOutcome) -> Void
    @State private var preview: CommandPreview?
    @State private var busy = false
    @State private var form: [CommandInput]?
    @State private var typed: Inputs = [:]
    public init(_ id: String, title: String? = nil, inputs: Inputs = [:], style: WSButtonStyle.Kind = .secondary, onDone: @escaping (CommandOutcome) -> Void = { _ in }) {
        self.id = id; self.title = title; self.inputs = inputs; self.style = style; self.onDone = onDone
    }
    public var body: some View {
        let c = suite.commands.commands[id], why = c?.availability().reason
        Button(busy ? "Cancel" : title ?? c?.title ?? id) { busy ? suite.commands.cancel(id) : go(false) }
            .buttonStyle(WSButtonStyle(style)).disabled(c == nil || why != nil).help(why ?? c?.subtitle ?? "")
            .sheet(isPresented: .init(get: { preview != nil }, set: { if !$0 { preview = nil } })) {
                if let preview { ConfirmSheet(preview: preview) { ok in self.preview = nil; if ok { go(true) } } }
            }
            .sheet(isPresented: .init(get: { form != nil }, set: { if !$0 { form = nil } })) {
                if let form { InputSheet(title: c?.title ?? "", fields: form, initial: inputs) { v in self.form = nil; if let v { typed = v; go(false) } } }
            }
    }
    private func go(_ confirmed: Bool) {
        busy = true
        Task {
            let out = await suite.commands.run(id, inputs: inputs.merging(typed) { $1 }, confirmed: confirmed)
            busy = false
            switch out {
            case .needsConfirmation(let p): preview = p; return
            case .needsInput(let f): form = f; return
            case .success(let r): suite.notices.post(.success, r.message, detail: r.detail)
            case .failed(let m), .denied(let m), .unavailable(let m): suite.notices.post(.error, m, command: id)
            case .cancelled: break
            }
            typed = [:]; onDone(out)
        }
    }
}

public struct ConfirmSheet: View {
    @Environment(\.theme) private var theme
    let preview: CommandPreview, done: (Bool) -> Void
    public init(preview: CommandPreview, done: @escaping (Bool) -> Void) { self.preview = preview; self.done = done }
    public var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text(preview.title).font(.title3.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            ScrollView { PreviewList(preview) }.frame(maxHeight: 320).fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button("Cancel") { done(false) }.buttonStyle(.ws).keyboardShortcut(.cancelAction)
                Button(preview.confirmLabel) { done(true) }.buttonStyle(.wsPrimary).keyboardShortcut(.defaultAction) }
        }.padding(22).frame(width: 480).background(theme.raised).foregroundStyle(theme.ink)
    }
}

public struct InputSheet: View {
    @Environment(\.theme) private var theme
    let title: String, fields: [CommandInput], done: (Inputs?) -> Void
    @State private var values: Inputs
    public init(title: String, fields: [CommandInput], initial: Inputs = [:], done: @escaping (Inputs?) -> Void) {
        self.title = title; self.fields = fields; self.done = done; _values = State(initialValue: initial)
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text(title).font(.title3.weight(.semibold))
            InputFields(fields: fields, values: $values)
            HStack { Spacer(); Button("Cancel") { done(nil) }.buttonStyle(.ws).keyboardShortcut(.cancelAction)
                Button("Continue") { done(values) }.buttonStyle(.wsPrimary).keyboardShortcut(.defaultAction)
                    .disabled(fields.contains { !$0.optional && (values[$0.id] ?? "").isEmpty }) }
        }.padding(22).frame(width: 440).background(theme.raised).foregroundStyle(theme.ink)
    }
}
public struct InputFields: View {
    @Environment(\.theme) private var theme
    let fields: [CommandInput]; @Binding var values: Inputs
    public init(fields: [CommandInput], values: Binding<Inputs>) { self.fields = fields; _values = values }
    public var body: some View {
        ForEach(fields) { f in
            VStack(alignment: .leading, spacing: 4) {
                Text(f.optional ? f.label + " (optional)" : f.label).font(.caption).foregroundStyle(theme.inkSoft)
                let b = Binding(get: { values[f.id] ?? "" }, set: { values[f.id] = $0 })
                switch f.kind {
                case .choice(let options): Picker(f.label, selection: b) { Text("Choose").tag(""); ForEach(options, id: \.self) { Text($0).tag($0) } }.labelsHidden()
                case .multiline: TextEditor(text: b).font(.body.monospaced()).frame(height: 110).scrollContentBackground(.hidden).background(theme.lifted, in: .rect(cornerRadius: 6)).accessibilityLabel(f.label)
                case .file, .folder:
                    HStack { TextField(f.placeholder, text: b).textFieldStyle(.roundedBorder).accessibilityLabel(f.label)
                        Button("Choose…") {
                            let p = NSOpenPanel(); if case .folder = f.kind { p.canChooseDirectories = true; p.canChooseFiles = false }
                            if p.runModal() == .OK, let u = p.url { b.wrappedValue = u.path }
                        }.buttonStyle(.ws) }
                default: TextField(f.placeholder, text: b).textFieldStyle(.roundedBorder).accessibilityLabel(f.label)
                }
            }
        }
    }
}

public extension View {
    /// Glass for floating controls, solid when glass is off or transparency is reduced.
    @ViewBuilder func floatingSurface(_ theme: Theme, radius: CGFloat = 14) -> some View {
        if theme.glass { background(theme.raised.opacity(0.82), in: .rect(cornerRadius: radius)).glassEffect(.regular, in: .rect(cornerRadius: radius)) }
        else { background(theme.raised, in: .rect(cornerRadius: radius)).overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(theme.line)) }
    }
    /// Marks this page as watching live readings while visible.
    func watchesReadings(_ id: String) -> some View { modifier(Watching(id: id)) }
}
private struct Watching: ViewModifier {
    @Environment(Suite.self) private var suite; let id: String
    func body(content: Content) -> some View { content.onAppear { suite.readings.attach(id) }.onDisappear { suite.readings.detach(id) } }
}
