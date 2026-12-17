import SwiftUI
import TeapotCore

extension View {
    /// Presents `workspace.startSheet` (New HTTP File, New Request, New Folder).
    func startSheets(_ workspace: Workspace) -> some View {
        modifier(StartSheetsModifier(workspace: workspace))
    }
}

private struct StartSheetsModifier: ViewModifier {
    @Bindable var workspace: Workspace

    func body(content: Content) -> some View {
        content.sheet(item: $workspace.startSheet) { sheet in
            NavigationStack {
                switch sheet {
                case .newFile(let m): NewFileSheet(model: m)
                case .newRequest(let m): NewRequestSheet(model: m)
                case .newFolder(let m): NewFolderSheet(model: m)
                case .template(let m): TemplatePreviewSheet(model: m)
                case .newAPI, .findOpenAPI, .addOperation:
                    ContentUnavailableView("Coming soon", systemImage: "hammer",
                                           description: Text("This part of Start an API from zero is not finished yet."))
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { workspace.startSheet = nil } } }
                }
            }
            .environment(workspace)
        }
    }
}

// MARK: - New HTTP File

struct NewFileSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var model: NewFileModel
    @FocusState private var nameFocused: Bool

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $model.name, prompt: Text("kettles"))
                    .codeInput(ascii: true)
                    .focused($nameFocused)
                    .onSubmit(create)
                if model.subfolders.count > 1 || !model.folder.isEmpty {
                    Picker("Folder", selection: $model.folder) {
                        ForEach(Array(Set(model.subfolders + [model.folder])).sorted(), id: \.self) { f in
                            Text(f.isEmpty ? "(the opened folder)" : f).tag(f)
                        }
                    }
                }
            } footer: {
                switch model.validation {
                case .success(let path): Text("Creates \(path) with a first request to fill in.")
                case .failure(let e): if !model.name.isEmpty { Text(e.description).foregroundStyle(.red) }
                }
            }
            if let error = model.error {
                Text(error).foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
        .onMac { $0.frame(width: 420) }
        .navigationTitle("New HTTP File")
        .initialFocus($nameFocused, true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Create", action: create)
                    .keyboardShortcut(.defaultAction)
                    .disabled({ if case .success = model.validation { false } else { true } }())
            }
        }
    }

    private func create() {
        guard case .success = model.validation else { return }
        if model.create() { dismiss() }
    }
}

// MARK: - New Folder

struct NewFolderSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var model: NewFolderModel
    @FocusState private var nameFocused: Bool

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $model.name, prompt: Text("orders"))
                    .codeInput(ascii: true)
                    .focused($nameFocused)
                    .onSubmit(create)
            } footer: {
                Text("A subfolder of the opened folder. New HTTP File opens in it next: folders show in the sidebar once they hold an .http file.")
            }
            if let error = model.error { Text(error).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .onMac { $0.frame(width: 400) }
        .navigationTitle("New Folder")
        .initialFocus($nameFocused, true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Create", action: create).keyboardShortcut(.defaultAction).disabled(!model.isValid)
            }
        }
    }

    // `create()` replaces the sheet with New HTTP File, so no dismiss here.
    private func create() {
        guard model.isValid else { return }
        _ = model.create()
    }
}

// MARK: - New Request

struct NewRequestSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var model: NewRequestModel
    @FocusState private var urlFocused: Bool

    var body: some View {
        Form {
            Section {
                Picker("Method", selection: $model.method) {
                    ForEach(RequestDraft.methods + ["Custom…"], id: \.self) { Text($0).tag($0) }
                }
                if model.method == "Custom…" {
                    TextField("Method", text: $model.customMethod, prompt: Text("PROPFIND")).codeInput(ascii: true)
                }
                TextField("URL", text: $model.url, prompt: Text("{{baseUrl}}/kettles  or paste a cURL command"))
                    .font(.system(.body, design: .monospaced))
                    .codeInput(ascii: true)
                    .focused($urlFocused)
                    .onChange(of: model.url) { _, text in model.urlChanged(text) }
                    .onSubmit(add)
                let suggestions = model.variableSuggestions + model.matchingPaths
                if !suggestions.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(model.variableSuggestions, id: \.self) { v in
                                Button("{{\(v)}}") { model.complete(variable: v) }
                            }
                            ForEach(model.matchingPaths, id: \.self) { p in
                                Button(p) { model.complete(path: p) }
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .font(.system(.caption, design: .monospaced))
                    }
                }
                TextField("Name", text: $model.name, prompt: Text("Optional: ### title"))
                if let note = model.note { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
            Section {
                Picker("Add to", selection: $model.target) {
                    ForEach(model.targets, id: \.0) { target, label in Text(label).tag(target) }
                }
                if case .newFile = model.target {
                    TextField("File", text: $model.newFilePath, prompt: Text("requests.http")).codeInput(ascii: true)
                }
            }
            Section("Preview") {
                Text(model.preview)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error = model.error { Text(error).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .onMac { $0.frame(width: 520, height: 520) }
        .navigationTitle(model.title)
        .initialFocus($urlFocused, true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Add", action: add).keyboardShortcut(.defaultAction).disabled(!model.canAdd)
            }
        }
    }

    private func add() {
        guard model.canAdd else { return }
        if model.add() { dismiss() }
    }
}
