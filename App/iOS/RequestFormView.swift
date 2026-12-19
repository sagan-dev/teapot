import SwiftUI
import TeapotCore

/// The Form of a request card: URL, query parameters, headers and body fields. Every change is
/// written back into the `.http` file in place (`RequestFormEditor`: minimal patches of the
/// request's ranges), so comments, `# @directives`, scripts and `{{variables}}` are kept.
struct RequestFormView: View {
    @Environment(Workspace.self) private var workspace
    let ref: RequestReference
    @State private var error: String?
    @State private var adding: AddKind?
    @State private var newName = ""
    @State private var newValue = ""

    private enum AddKind: String, Identifiable {
        case query = "Query Parameter", header = "Header", field = "Body Field"
        var id: String { rawValue }
    }

    private static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]

    var body: some View {
        if let found = workspace.card(ref), let form = RequestForm(text: found.file.text, requestIndex: found.request.index) {
            content(form, suggestions: workspace.variableSuggestions(for: found.request, in: found.file))
        } else {
            ContentUnavailableView("No form", systemImage: "list.bullet.rectangle")
        }
    }

    private func content(_ form: RequestForm, suggestions: [VariableCompletion.Item]) -> some View {
        Form {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
            }
            Section("Request") {
                if Self.methods.contains(form.method) {
                    Picker("Method", selection: Binding(get: { form.method }, set: { apply(.method($0)) })) {
                        ForEach(Self.methods, id: \.self) { Text($0).tag($0) }
                    }
                } else {
                    LabeledContent("Method", value: form.method)
                }
                CommitField(title: "URL", value: form.url, completes: true) { apply(.url($0)) }
            }

            Section {
                ForEach(Array(form.query.enumerated()), id: \.offset) { i, q in
                    pairRow(name: q.name, value: q.value, toggle: { apply(.disableQuery(i)) },
                            setName: { apply(.queryName(i, $0)) }, setValue: { apply(.queryValue(i, $0)) })
                }
                .onDelete { $0.sorted(by: >).forEach { apply(.removeQuery($0)) } }
                ForEach(Array(form.disabledQuery.enumerated()), id: \.offset) { i, q in
                    offRow(name: q.name, value: q.value) { apply(.enableQuery(i)) }
                }
                .onDelete { $0.sorted(by: >).forEach { apply(.removeDisabledQuery($0)) } }
                addButton(.query)
            } header: {
                Text("Query")
            } footer: {
                Text("Values are written as typed (no URL encoding), so {{variables}} stay as they are.")
            }

            Section("Headers") {
                ForEach(Array(form.headers.enumerated()), id: \.offset) { i, h in
                    pairRow(name: h.name, value: h.value, toggle: { apply(.disableHeader(i)) },
                            setName: { apply(.headerName(i, $0)) }, setValue: { apply(.headerValue(i, $0)) })
                }
                .onDelete { $0.sorted(by: >).forEach { apply(.removeHeader($0)) } }
                ForEach(Array(form.disabledHeaders.enumerated()), id: \.offset) { i, h in
                    offRow(name: h.name, value: h.value) { apply(.enableHeader(i)) }
                }
                .onDelete { $0.sorted(by: >).forEach { apply(.removeDisabledHeader($0)) } }
                addButton(.header)
            }
            if let found = workspace.card(ref) {
                AutomaticHeadersSection(file: found.file, request: found.request) { apply(.addHeader(name: $0, value: $1)) }
            }

            if let found = workspace.card(ref) {
                BodyTypeSection(file: found.file, request: found.request) { error = workspace.applyForm($0, to: ref) }
            }
            bodySection(form.body)
        }
        .restoresScroll(key: "form-\(ref.fileURL.path)-\(ref.index)")
        .environment(\.variableSuggestions, suggestions)
        .alert("Add \(adding?.rawValue ?? "")", isPresented: Binding(get: { adding != nil }, set: { if !$0 { adding = nil } })) {
            TextField("Name", text: $newName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField(adding == .field ? "Value (text, or JSON such as 42, true, {{id}})" : "Value", text: $newValue)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Add") { add() }
            Button("Cancel", role: .cancel) { adding = nil }
        }
    }

    @ViewBuilder
    private func bodySection(_ body: RequestForm.Body) -> some View {
        switch body {
        case .none:
            Section("Body") {
                Text("No body").foregroundStyle(.secondary)
            }
        case .json(let fields):
            Section {
                ForEach(Array(fields.enumerated()), id: \.offset) { i, f in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            CommitField(title: "Key", value: f.name, font: .caption.monospaced().weight(.semibold)) { apply(.bodyFieldName(i, $0)) }
                            Menu {
                                Button("Text (a JSON string)") { apply(.bodyFieldValue(i, .string(f.stringValue ?? f.rawValue))) }
                                Button("JSON value (number, true, {{variable}}, object)") { apply(.bodyFieldValue(i, .raw(f.rawValue))) }
                            } label: {
                                Text(f.stringValue != nil ? "abc" : "{ }")
                                    .font(.caption2.monospaced().weight(.bold))
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(.quaternary, in: .capsule)
                            }
                        }
                        CommitField(title: "Value", value: f.stringValue ?? f.rawValue, completes: true) { text in
                            apply(.bodyFieldValue(i, f.stringValue != nil ? .string(text) : .raw(text.isEmpty ? "null" : text)))
                        }
                    }
                }
                .onDelete { $0.sorted(by: >).forEach { apply(.removeBodyField($0)) } }
                addButton(.field)
            } header: {
                Text("Body · JSON")
            } footer: {
                Text("abc: written as a JSON string. { }: written as typed (numbers, true / false, null, {{variables}}, nested JSON).")
            }
        case .form(let fields):
            Section("Body · form") {
                ForEach(Array(fields.enumerated()), id: \.offset) { i, f in
                    pairRow(name: f.name, value: f.value, toggle: nil, setName: { apply(.bodyFieldName(i, $0)) },
                            setValue: { apply(.bodyFieldValue(i, .raw($0))) })
                }
                .onDelete { $0.sorted(by: >).forEach { apply(.removeBodyField($0)) } }
                addButton(.field)
            }
        case .text(let text):
            Section("Body · text") {
                CommitTextEditor(value: text) { apply(.bodyText($0)) }
            }
        case .readOnly(let text, let reason):
            Section {
                Text(text).font(.system(.caption, design: .monospaced)).textSelection(.enabled).lineLimit(12)
            } header: {
                Text("Body")
            } footer: {
                Text("Not editable in the form: \(reason)")
            }
        }
    }

    private func pairRow(name: String, value: String, toggle: (() -> Void)?, setName: @escaping (String) -> Void,
                         setValue: @escaping (String) -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if let toggle { EnableToggle(isOn: true, name: name, toggle: toggle) }
            VStack(alignment: .leading, spacing: 4) {
                CommitField(title: "Name", value: name, font: .caption.monospaced().weight(.semibold), onCommit: setName)
                CommitField(title: "Value", value: value, completes: true, onCommit: setValue)
            }
        }
    }

    /// A parameter / header that is turned off (a comment line in the `.http` text): read-only.
    private func offRow(name: String, value: String, enable: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            EnableToggle(isOn: false, name: name, toggle: enable)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.caption.monospaced().weight(.semibold))
                Text(value).font(.system(.callout, design: .monospaced)).lineLimit(1)
            }
            .foregroundStyle(.secondary)
        }
    }

    private func addButton(_ kind: AddKind) -> some View {
        Button("Add \(kind.rawValue)", systemImage: "plus.circle") {
            newName = ""
            newValue = ""
            adding = kind
        }
    }

    private func add() {
        guard let kind = adding, !newName.isEmpty else { return }
        switch kind {
        case .query: apply(.addQuery(name: newName, value: newValue))
        case .header: apply(.addHeader(name: newName, value: newValue))
        case .field:
            // In a JSON body a value that already is JSON (42, true, null, {{id}}, {…}, "…") is
            // written as typed; anything else becomes a string.
            let v = newValue.trimmingCharacters(in: .whitespaces)
            let isJSON = ["true", "false", "null"].contains(v) || Double(v) != nil
                || (v.hasPrefix("{") && v.hasSuffix("}")) || (v.hasPrefix("[") && v.hasSuffix("]")) || (v.hasPrefix("\"") && v.hasSuffix("\"") && v.count >= 2)
            apply(.addBodyField(name: newName, value: isJSON ? .raw(v) : .string(newValue)))
        }
        adding = nil
    }

    private func apply(_ edit: RequestFormEdit) {
        error = workspace.applyForm([edit], to: ref)
    }
}

/// A text field that writes its value when editing ends (Return, focus moves away, or the screen
/// goes away, such as on an iPhone Duo fold / unfold), not on every keystroke.
struct CommitField: View {
    let title: String
    let value: String
    var font: Font = .system(.callout, design: .monospaced)
    /// `{{variable}}` completion (value fields).
    var completes = false
    let onCommit: (String) -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        field
            .font(font)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .onAppear { draft = value }
            .onChange(of: value) { _, v in if !focused { draft = v } }
            .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
            .onDisappear { commit() }
    }

    @ViewBuilder
    private var field: some View {
        if completes {
            VariableTextField(title: title, text: $draft, focused: $focused, onSubmit: commit)
        } else {
            TextField(title, text: $draft)
                .focused($focused)
                .onSubmit(commit)
        }
    }

    private func commit() {
        if draft != value { onCommit(draft) }
    }
}

/// A multi-line editor that writes its text when editing ends.
struct CommitTextEditor: View {
    let value: String
    let onCommit: (String) -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextEditor(text: $draft)
            .font(.system(.callout, design: .monospaced))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .frame(minHeight: 140)
            .focused($focused)
            .onAppear { draft = value }
            .onChange(of: value) { _, v in if !focused { draft = v } }
            .onChange(of: focused) { _, isFocused in if !isFocused, draft != value { onCommit(draft) } }
            .onDisappear { if draft != value { onCommit(draft) } }
    }
}
