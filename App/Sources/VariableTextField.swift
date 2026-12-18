import SwiftUI
import TeapotCore

// M13: `{{variable}}` completion in the value fields of the request tabs and the iPhone Form.
// After an open `{{` the field lists the names the request can use (environment, file
// variables, globals, request.variables, auth profiles, dynamic variables); a click / tap,
// Return or Tab inserts `{{name}}`, ↑ ↓ move, Esc hides the list.

extension EnvironmentValues {
    /// Names offered after `{{` in value fields (empty: no completion).
    @Entry var variableSuggestions: [VariableCompletion.Item] = []
}

extension Workspace {
    /// What a value field of `request` offers after `{{`, in the selected environment.
    func variableSuggestions(for request: HTTPRequestDefinition, in file: HTTPFileDocument) -> [VariableCompletion.Item] {
        let catalog = VariableCatalog.build(
            environment: selectedEnvironment, store: envStore(for: selectedEnvironment), secrets: secrets,
            fileVariables: file.parsed.variables, fileName: file.name, globals: globals.variables
        )
        let pre = request.preRequestScripts.compactMap(\.inlineCode).joined(separator: "\n")
        let handlers = file.parsed.requests.flatMap(\.responseHandlers).compactMap(\.inlineCode).joined(separator: "\n")
        return VariableCompletion.items(catalog: catalog, requestScriptNames: VariableCatalog.scriptAssignedNames(in: pre),
                                        handlerNames: VariableCatalog.scriptAssignedNames(in: handlers), authProfiles: authProfileIDs)
    }
}

/// A one-line code field with `{{variable}}` completion.
struct VariableTextField: View {
    let title: String
    @Binding var text: String
    var prompt: Text?
    var focused: FocusState<Bool>.Binding
    var onSubmit: () -> Void = {}
    @Environment(\.variableSuggestions) private var suggestions
    @State private var selection: TextSelection?
    @State private var highlighted = 0
    /// The text when Esc hid the list (it comes back on the next change).
    @State private var dismissed: String?

    private var caret: Int {
        if case .selection(let r)? = selection?.indices, r.upperBound <= text.endIndex {
            return r.upperBound.utf16Offset(in: text)
        }
        return text.utf16.count
    }

    private var context: VariableCompletion.Context? {
        guard focused.wrappedValue, !suggestions.isEmpty, dismissed != text else { return nil }
        return VariableCompletion.context(in: text, caret: caret)
    }

    var body: some View {
        let ctx = context
        let items = ctx.map { VariableCompletion.matches(suggestions, prefix: $0.prefix) } ?? []
        let current = items.isEmpty ? 0 : min(highlighted, items.count - 1)
        VStack(alignment: .leading, spacing: 4) {
            TextField(title, text: $text, selection: $selection, prompt: prompt)
                .focused(focused)
                .onSubmit {
                    if let ctx, let item = items[safeIndex: current] { pick(item, ctx) } else { onSubmit() }
                }
                .onKeyPress(.downArrow) {
                    guard !items.isEmpty else { return .ignored }
                    highlighted = min(current + 1, items.count - 1)
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    guard !items.isEmpty else { return .ignored }
                    highlighted = max(current - 1, 0)
                    return .handled
                }
                .onKeyPress(.tab) {
                    guard let ctx, let item = items[safeIndex: current] else { return .ignored }
                    pick(item, ctx)
                    return .handled
                }
                .onKeyPress(.escape) {
                    guard !items.isEmpty else { return .ignored }
                    dismissed = text
                    return .handled
                }
                .onChange(of: text) { highlighted = 0 }
            if let ctx, !items.isEmpty {
                VariableSuggestionList(items: items, highlighted: current) { pick($0, ctx) }
            }
        }
    }

    private func pick(_ item: VariableCompletion.Item, _ ctx: VariableCompletion.Context) {
        let out = VariableCompletion.insert(item.name, into: text, context: ctx)
        text = out.text
        selection = TextSelection(insertionPoint: String.Index(utf16Offset: out.caret, in: out.text))
        highlighted = 0
    }
}

/// The names under a value field while `{{` is open.
struct VariableSuggestionList: View {
    let items: [VariableCompletion.Item]
    let highlighted: Int
    let pick: (VariableCompletion.Item) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                Button { pick(item) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: Self.symbol(item.kind))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 16)
                        Text(item.name)
                            .font(.system(.callout, design: .monospaced).weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .layoutPriority(1)
                        Spacer(minLength: 12)
                        Text(item.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(i == highlighted ? Color.accentColor.opacity(0.16) : .clear, in: .rect(cornerRadius: 5))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(item.name), \(item.detail)")
            }
        }
        .padding(3)
        .background(.fill.quaternary, in: .rect(cornerRadius: 7))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Variables")
    }

    static func symbol(_ kind: VariableCompletion.Item.Kind) -> String {
        switch kind {
        case .environment: "globe"
        case .file: "doc.text"
        case .global: "tray.full"
        case .request: "curlybraces"
        case .dynamic: "dice"
        case .auth: "key"
        }
    }
}
