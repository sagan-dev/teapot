import SwiftUI
import TeapotCore

/// Where an inline-added value lives.
enum NewValueScope: String, Hashable, CaseIterable {
    /// The selected environment (default).
    case environment
    /// `$shared` of the current collection's folder: every request of the folder and its subfolders.
    case collection
    /// `$shared` of the opened folder: every request.
    case shared
    /// `client.global`: this folder's runtime variables, not written to any env file.
    case runtime
}

/// A value for an unresolved `{{name}}`, typed next to the request.
struct MissingVariableDraft: Identifiable, Hashable {
    var name: String
    var value = ""
    var scope: NewValueScope
    var location: EnvironmentStore.Location
    var id: String { name }

    init(name: String, hasEnvironment: Bool) {
        self.name = name
        scope = hasEnvironment ? .environment : .collection
        location = VariableCatalog.suggestedLocation(for: name)
    }

    var isSecret: Bool { VariableCatalog.looksSecret(name) }
}

extension Workspace {
    /// The unresolved `{{variables}}` of one request (not of the file or the environment).
    func unresolved(in request: HTTPRequestDefinition, file: HTTPFileDocument) -> [String] {
        let _ = obtainedTokens  // globals are not observable; their edits nudge this
        var resolver = resolver
        resolver.layers.insert(file.parsed.variables, at: 0)
        return VariableCatalog.unresolved(in: request, fileText: file.text, resolver: resolver)
    }

    /// Writes an inline-added value through the environment files / Keychain, or as a runtime
    /// (`client.global`) variable. Returns an error message.
    @discardableResult
    func addMissingVariable(_ draft: MissingVariableDraft) -> String? {
        let name = draft.name.trimmingCharacters(in: .whitespaces)
        guard NewVariable.isValidName(name) else { return "“\(name)” is not a variable name" }
        switch draft.scope {
        case .runtime:
            globals.set(name, .string(draft.value))
            globals.save()
            obtainedTokens = obtainedTokens
            return nil
        case .collection:
            addVariable(name, env: EnvironmentSet.sharedKey, folder: envScopeFolder, value: draft.value, location: draft.location)
        case .shared:
            addVariable(name, env: EnvironmentSet.sharedKey, folder: "", value: draft.value, location: draft.location)
        case .environment:
            addVariable(name, env: selectedEnvironment ?? EnvironmentSet.sharedKey, value: draft.value, location: draft.location)
        }
        return variablesError
    }
}

/// "Unresolved: {{username}} {{password}}  Add all…" next to the current request. Every name opens
/// a small form anchored to it (a sheet with a detent in compact width); after Add the next
/// unresolved name opens, so several can be filled in a row.
struct UnresolvedVariablesBar: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument
    let request: HTTPRequestDefinition
    /// "Add & Send": runs the request once the value is stored.
    var send: (() -> Void)?
    @State private var addingAll = false

    var body: some View {
        let names = workspace.unresolved(in: request, file: file)
        if !names.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("Unresolved:").foregroundStyle(.secondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(names, id: \.self) { name in
                            Button {
                                workspace.inlineVariable = name
                            } label: {
                                Text("{{\(name)}}")
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(.red)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(.red.opacity(0.1), in: .capsule)
                            }
                            .buttonStyle(.plain)
                            .help("Add a value for \(name)")
                            .accessibilityLabel("Add a value for \(name)")
                            .popover(isPresented: Binding(get: { workspace.inlineVariable == name }, set: { if !$0, workspace.inlineVariable == name { workspace.inlineVariable = nil } })) {
                                AddMissingVariableForm(draft: MissingVariableDraft(name: name, hasEnvironment: workspace.selectedEnvironment != nil),
                                                       remaining: names.count - 1, canSend: send != nil) { draft, andSend in
                                    add(draft, andSend: andSend, names: names)
                                }
                                .adaptivePopoverPresentation()
                            }
                        }
                    }
                }
                if names.count > 1 {
                    Button("Add all…") { addingAll = true }
                        .linkButtonStyle()
                        .popover(isPresented: $addingAll) {
                            AddAllMissingVariablesForm(names: names, canSend: send != nil) { drafts, andSend in
                                for d in drafts where !d.value.isEmpty { workspace.addMissingVariable(d) }
                                addingAll = false
                                if andSend { send?() }
                            }
                            .adaptivePopoverPresentation(large: true)
                        }
                }
            }
            .font(.caption)
            .lineLimit(1)
        }
    }

    private func add(_ draft: MissingVariableDraft, andSend: Bool, names: [String]) {
        workspace.addMissingVariable(draft)
        // Next unresolved name after this one (the list is recomputed: this one is resolved now).
        let remaining = workspace.unresolved(in: request, file: file)
        let after = names.drop { $0 != draft.name }.dropFirst()
        let next = after.first(where: remaining.contains) ?? remaining.first
        if andSend || next == nil {
            workspace.inlineVariable = nil
            if andSend { send?() }
        } else {
            workspace.inlineVariable = next
        }
    }
}

extension View {
    /// A popover anchored to its control on the Mac and iPad; a sheet with a detent in compact width.
    func adaptivePopoverPresentation(large: Bool = false) -> some View {
        #if os(iOS)
        presentationCompactAdaptation(.sheet)
            .presentationDetents(large ? [.medium, .large] : [.medium])
        #else
        self
        #endif
    }
}

/// Name, value (a secure field with a show toggle for secret-looking names), scope and storage.
struct AddMissingVariableForm: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @State var draft: MissingVariableDraft
    var remaining = 0
    var canSend = false
    /// Values to offer (the spec servers for a base URL).
    var suggestions: [String] = []
    let add: (MissingVariableDraft, _ andSend: Bool) -> Void
    @State private var reveal = false
    @FocusState private var valueFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Variable").font(.headline)
            LabeledContent("Name") {
                TextField("name", text: $draft.name)
                    .font(.system(.body, design: .monospaced))
                    .codeInput(ascii: true)
                    .textFieldStyle(.roundedBorder)
            }
            LabeledContent("Value") {
                HStack(spacing: 6) {
                    Group {
                        if draft.isSecret && !reveal {
                            SecureField("value", text: $draft.value)
                        } else {
                            TextField("value", text: $draft.value)
                        }
                    }
                    .font(.system(.body, design: .monospaced))
                    .codeInput()
                    .textFieldStyle(.roundedBorder)
                    .focused($valueFocused)
                    .onSubmit { submit(andSend: false) }
                    if draft.isSecret {
                        Button(reveal ? "Hide" : "Show", systemImage: reveal ? "eye.slash" : "eye") { reveal.toggle() }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                    }
                    ServerSuggestionsMenu(suggestions: suggestions) { draft.value = $0 }
                }
            }
            NewValueScopePicker(scope: $draft.scope)
            if draft.scope == .runtime {
                Text("client.global: kept for this folder, not written to an env file.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                NewValueScopeNote(scope: draft.scope)
                Picker("Store in", selection: $draft.location) {
                    Text("env.json (committed)").tag(EnvironmentStore.Location.publicFile)
                    Text("Private env (git-ignored)").tag(EnvironmentStore.Location.privateFile)
                    Text("Keychain").tag(EnvironmentStore.Location.keychain(synchronizable: false))
                }
                if draft.isSecret && draft.location == .publicFile {
                    Label("Looks like a secret: the committed file is shared through git.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            HStack {
                if remaining > 0 {
                    Text("\(remaining) more unresolved").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if canSend {
                    Button("Add & Send") { submit(andSend: true) }
                        .disabled(!isValid)
                }
                Button("Add") { submit(andSend: false) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.glassProminent)
                    .disabled(!isValid)
            }
        }
        .padding(16)
        .frame(minWidth: 320, idealWidth: 380, maxWidth: 440)
        .onAppear {
            if draft.scope == .environment, workspace.selectedEnvironment == nil { draft.scope = .collection }
        }
        .initialFocus($valueFocused, true)
    }

    private var isValid: Bool {
        NewVariable.isValidName(draft.name) && (draft.scope != .environment || workspace.selectedEnvironment != nil)
    }

    private func submit(andSend: Bool) {
        guard isValid else { return }
        add(draft, andSend)
    }
}

/// "Add all…": every unresolved variable of the request in one compact form.
struct AddAllMissingVariablesForm: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    let names: [String]
    var canSend = false
    let add: ([MissingVariableDraft], _ andSend: Bool) -> Void
    @State private var drafts: [MissingVariableDraft] = []
    @FocusState private var focusedName: String?
    @State private var scope: NewValueScope = .environment

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add \(names.count) Variables").font(.headline)
            NewValueScopePicker(scope: $scope)
            NewValueScopeNote(scope: scope)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach($drafts) { $d in
                        HStack(spacing: 8) {
                            Text(d.name).font(.system(.callout, design: .monospaced)).frame(width: 110, alignment: .leading).lineLimit(1)
                            Group {
                                if d.isSecret { SecureField("value", text: $d.value) } else { TextField("value", text: $d.value) }
                            }
                            .font(.system(.callout, design: .monospaced))
                            .codeInput()
                            .textFieldStyle(.roundedBorder)
                            .focused($focusedName, equals: d.name)
                            if scope != .runtime {
                                Text(Self.label(d.location)).font(.caption2).foregroundStyle(.secondary).frame(width: 70, alignment: .leading)
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 260)
            Text("Secret-looking names go to the Keychain, the rest to env.json; empty values are skipped.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if canSend {
                    Button("Add & Send") { add(scoped, true) }.disabled(!isValid)
                }
                Button("Add All") { add(scoped, false) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.glassProminent)
                    .disabled(!isValid)
            }
        }
        .padding(16)
        .frame(minWidth: 340, idealWidth: 440, maxWidth: 520)
        .onAppear {
            let hasEnv = workspace.selectedEnvironment != nil
            if !hasEnv { scope = .collection }
            drafts = names.map { MissingVariableDraft(name: $0, hasEnvironment: hasEnv) }
        }
        .initialFocus($focusedName, names.first)
    }

    private var scoped: [MissingVariableDraft] {
        drafts.map { var d = $0; d.scope = scope; return d }
    }

    private var isValid: Bool {
        drafts.contains { !$0.value.isEmpty } && (scope != .environment || workspace.selectedEnvironment != nil)
    }

    static func label(_ location: EnvironmentStore.Location) -> String {
        switch location {
        case .publicFile: "env.json"
        case .privateFile: "private env"
        case .keychain: "Keychain"
        }
    }
}

/// Where a new value goes: the environment, the current collection, every folder or the session.
struct NewValueScopePicker: View {
    @Environment(Workspace.self) private var workspace
    @Binding var scope: NewValueScope

    var body: some View {
        Picker("Scope", selection: $scope) {
            Text(workspace.selectedEnvironment ?? "No environment").tag(NewValueScope.environment)
            Text("Collection").tag(NewValueScope.collection)
            // At the opened folder the collection is every folder already.
            if !workspace.envScopeFolder.isEmpty { Text("All folders").tag(NewValueScope.shared) }
            Text("Runtime").tag(NewValueScope.runtime)
        }
        .pickerStyle(.segmented)
    }
}

/// The env file a scope writes to and the requests that see the value.
struct NewValueScopeNote: View {
    @Environment(Workspace.self) private var workspace
    let scope: NewValueScope

    var body: some View {
        let folder = workspace.envScopeFolder
        let text: String? = switch scope {
        case .environment:
            workspace.selectedEnvironment.map { env in
                let dir = workspace.envScopes.relativeDirectory(of: workspace.envStore(for: env))
                return "“\(env)” in \(dir.isEmpty ? "" : dir + "/")http-client.env.json: requests of \(dir.isEmpty ? "every folder" : dir + "/") in this environment."
            }
        case .collection:
            folder.isEmpty
                ? "$shared of the opened folder: every request, in every environment."
                : "$shared in \(folder)/http-client.env.json: every request of \(folder)/ and its subfolders, in every environment."
        case .shared: "$shared of the opened folder: every request, in every environment."
        case .runtime: nil
        }
        if let text { Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
    }
}
