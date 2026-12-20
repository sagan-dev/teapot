import SwiftUI
import TeapotCore

// M12 phase B: New API, Find OpenAPI and Add Operation to Spec. The models (and what they write)
// live in StartModels.swift; these are only the sheets.

// MARK: - New API

struct NewAPISheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var model: NewAPIModel
    @FocusState private var nameFocused: Bool

    var body: some View {
        let plan = model.plan
        Form {
            Section {
                TextField("Name", text: $model.name, prompt: Text("Kettle Fleet"))
                    .focused($nameFocused)
            } footer: {
                Text("Names the .http file, the URL variable and the environment entries.")
            }
            environmentsSection
            authSection
            Section {
                Toggle("New folder named after the API", isOn: $model.ownFolder)
                Toggle("Start an OpenAPI spec too", isOn: $model.createOpenAPI)
                if model.isGitRepository {
                    Toggle("Add private env files to .gitignore", isOn: $model.addToGitignore)
                }
            } footer: {
                if model.createOpenAPI {
                    Text("An empty spec with the environments as servers, attached to the folder of the .http file: it describes the new requests (completion, checks, docs). Add operations to it from its badge in the tree.")
                }
            }
            previewSection(plan)
            if let error = model.error { Text(error).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .onMac { $0.frame(width: 560, height: 640) }
        .navigationTitle("New API")
        .initialFocus($nameFocused, true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Create", action: create)
                    .keyboardShortcut(.defaultAction)
                    .disabled((try? plan.get()) == nil || model.isCreating)
            }
        }
    }

    private func envBinding(_ id: UUID, _ key: WritableKeyPath<NewAPIModel.EnvRow, String>) -> Binding<String> {
        Binding(
            get: { model.environments.first { $0.id == id }?[keyPath: key] ?? "" },
            set: { value in
                if let i = model.environments.firstIndex(where: { $0.id == id }) { model.environments[i][keyPath: key] = value }
            })
    }

    private var environmentsSection: some View {
        Section {
            // Bindings by id, not by index: removing a row while one of its fields is focused
            // must not leave SwiftUI writing to an index that no longer exists (crash on iPad).
            ForEach(model.environments) { row in
                HStack {
                    TextField("Environment", text: envBinding(row.id, \.name), prompt: Text("dev"))
                        .codeInput(ascii: true)
                        .frame(maxWidth: 120)
                    TextField("Base URL", text: envBinding(row.id, \.url), prompt: Text("http://127.0.0.1:8080"))
                        .font(.system(.body, design: .monospaced))
                        .codeInput(ascii: true)
                    Button {
                        model.environments.removeAll { $0.id == row.id }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.environments.count == 1)
                    .accessibilityLabel("Remove \(row.name)")
                }
                .labelsHidden()
            }
            Button("Add Environment", systemImage: "plus") {
                model.environments.append(.init(name: "", url: ""))
            }
            .buttonStyle(.borderless)
        } header: {
            Text("Environments")
        } footer: {
            Text("Leave a base URL empty to fill it in later; the request then asks for it.")
        }
    }

    @ViewBuilder
    private var authSection: some View {
        Section("Authentication") {
            Picker("Type", selection: $model.authKind) {
                ForEach(NewAPIModel.AuthKind.allCases) { Text($0.rawValue).tag($0) }
            }
            switch model.authKind {
            case .none:
                EmptyView()
            case .bearer:
                SecureField("Token", text: $model.token)
            case .basic:
                TextField("Username", text: $model.username).codeInput(ascii: true)
                SecureField("Password", text: $model.password)
            case .apiKey:
                TextField("Header", text: $model.apiKeyHeader).codeInput(ascii: true)
                SecureField("Value", text: $model.apiKeyValue)
            case .oauth2:
                Picker("Grant", selection: $model.oauth.grant) {
                    ForEach(NewAPISpec.OAuthGrant.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if model.oauth.grant == .authorizationCode {
                    TextField("Authorization URL", text: $model.oauth.authURL, prompt: Text("https://id.kettle.example/authorize"))
                        .codeInput(ascii: true)
                }
                TextField("Token URL", text: $model.oauth.tokenURL, prompt: Text("https://id.kettle.example/token"))
                    .codeInput(ascii: true)
                TextField("Client ID", text: $model.oauth.clientID).codeInput(ascii: true)
                if model.oauth.grant == .clientCredentials {
                    SecureField("Client secret", text: $model.oauth.clientSecret)
                }
                TextField("Scope", text: $model.oauth.scope, prompt: Text("Optional")).codeInput(ascii: true)
            }
            if model.authKind != .none {
                Picker("Keep secrets in", selection: $model.secretStorage) {
                    ForEach(NewAPISpec.SecretStorage.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }
        }
    }

    @ViewBuilder
    private func previewSection(_ plan: Result<NewAPIPlan, Error>) -> some View {
        switch plan {
        case .success(let plan):
            Section("Files") {
                ForEach(plan.files) { file in
                    DisclosureGroup {
                        Text(file.after)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } label: {
                        HStack {
                            Text(file.path).font(.system(.callout, design: .monospaced))
                            Spacer()
                            Text(file.kind.rawValue)
                                .font(.caption)
                                .foregroundStyle(file.kind == .create ? AnyShapeStyle(.green) : AnyShapeStyle(.orange))
                        }
                    }
                    if let note = file.note {
                        Text(note).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !plan.keychainItems.isEmpty {
                    Label(plan.keychainItems.count == 1 ? "1 secret goes to the Keychain" : "\(plan.keychainItems.count) secrets go to the Keychain",
                          systemImage: "key")
                        .font(.caption)
                }
                ForEach(plan.notes, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
            }
        case .failure(let error):
            if !model.name.isEmpty {
                Text(String(describing: error)).foregroundStyle(.red)
            }
        }
    }

    private func create() {
        if model.create() { dismiss() }
    }
}

// MARK: - Find OpenAPI

struct FindOpenAPISheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(Workspace.self) private var workspace
    @Bindable var model: FindOpenAPIModel
    @FocusState private var inputFocused: Bool
    /// The issuer handed to Add OpenID Connect Sign-In.
    @State private var oidcIssuer: String?

    var body: some View {
        Form {
            Section {
                HStack {
                    TextField("URL", text: $model.input, prompt: Text("https://api.kettle.example"))
                        .font(.system(.body, design: .monospaced))
                        .codeInput(ascii: true)
                        .focused($inputFocused)
                        .onSubmit { if !model.isRunning { model.start() } }
                    if model.isRunning {
                        Button("Stop") { model.cancel() }
                    } else {
                        Button("Find") { model.start() }
                            .disabled(model.input.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                DisclosureGroup("Send a header", isExpanded: $model.sendAuth) {
                    TextField("Name", text: $model.authHeaderName).codeInput(ascii: true)
                    SecureField("Value", text: $model.authHeaderValue, prompt: Text("Bearer {{token}}"))
                }
                Toggle("New folder named after the API", isOn: $model.newFolder)
                FolderPicker(selection: $model.folder, label: model.newFolder ? "Inside" : "Attach to")
            } footer: {
                Text("Looks at the address, its Swagger UI or Redoc page and the usual places (/openapi.json, /v3/api-docs, …), and looks the host up in \(SpecCatalog.defaultSources.map(\.name).joined(separator: ", ")) (each list is kept for a day). Only GET requests, at most 25, nothing outside this host except links the pages point to and the directories' specs. The spec found describes the requests of the folder it is attached to; your .http files are not changed.")
            }
            if let error = model.error {
                Text(error).foregroundStyle(.red)
            }
            if let result = model.result {
                ForEach(result.hints, id: \.self) { hint in
                    if case .openIDConfiguration(let oidc) = hint { oidcSection(oidc) }
                }
                resultsSection(result)
            }
            if !model.steps.isEmpty {
                Section("Checked") {
                    ForEach(model.steps) { step in
                        StepRow(step: step)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onMac { $0.frame(width: 600, height: 560) }
        .navigationTitle("Find OpenAPI")
        .initialFocus($inputFocused, model.input.isEmpty)
        .task { model.startIfRequested() }
        .onDisappear { model.cancel() }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .dialog(isPresented: Binding(get: { oidcIssuer != nil }, set: { if !$0 { oidcIssuer = nil } })) {
            if let issuer = oidcIssuer { OIDCSetupSheet(issuer: issuer).environment(workspace) }
        }
    }

    private func oidcSection(_ oidc: OpenIDConfigurationHint) -> some View {
        Section("OpenID Connect configuration") {
            VStack(alignment: .leading, spacing: 8) {
                Label(oidc.message, systemImage: "person.badge.key")
                    .fixedSize(horizontal: false, vertical: true)
                LabeledContent("Issuer") {
                    HStack(spacing: 6) {
                        Text(oidc.issuer).font(.caption.monospaced()).textSelection(.enabled).lineLimit(2)
                        Button("Copy", systemImage: "doc.on.doc") { Platform.copy(oidc.issuer) }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                            .help("Copy the issuer")
                    }
                }
                Button("Create OAuth profile with this issuer") { oidcIssuer = oidc.issuer }
                    .controlSize(.small)
                    .disabled(workspace.selectedEnvironment == nil)
                    .help(workspace.selectedEnvironment == nil
                          ? "Select an environment first: the profile is written into it"
                          : "Opens Add OpenID Connect Sign-In with this issuer")
            }
            .padding(.vertical, 2)
        }
    }

    private func browserBuiltDocsView(_ docs: BrowserBuiltDocs) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(docs.message, systemImage: "globe")
                .fixedSize(horizontal: false, vertical: true)
            let names = docs.specNames
            if !names.isEmpty {
                let shown = names.prefix(5).joined(separator: ", ")
                Text(names.count > 5 ? "Specs on the page: \(shown) and \(names.count - 5) more" : "Specs on the page: \(shown)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            let target = docs.downloadPageURL ?? docs.pageURL
            HStack {
                Button(docs.downloadPageURL == nil ? "Open Page" : "Open Download Page") { openURL(target) }
                    .controlSize(.small)
                Text(target.absoluteString)
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
            }
            Text("Built with \(docs.generator).").font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func resultsSection(_ result: DiscoveryResult) -> some View {
        Section {
            if result.specs.isEmpty {
                let docs = result.hints.lazy.compactMap { if case .browserBuiltDocs(let d) = $0 { d } else { nil } }.first
                if let docs {
                    browserBuiltDocsView(docs)
                } else {
                    Text(result.cancelled ? "Stopped before a spec was found." : "No spec found.")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(result.specs) { spec in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(spec.title).font(.headline)
                        Text(spec.version).foregroundStyle(.secondary)
                        Spacer()
                        Text(spec.operationCount == 1 ? "1 operation" : "\(spec.operationCount) operations")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text(spec.url.absoluteString)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(2)
                    Text(details(spec)).font(.caption).foregroundStyle(.secondary)
                    if let done = model.added[spec.id] {
                        Label(done, systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                    } else {
                        HStack {
                            Button("Attach by URL") { model.addByURL(spec) }
                                .disabled(model.isRunning)
                                .help("Kept as a URL, fetched again when the folder opens and with Refresh")
                            Button("Save to Folder") { model.download(spec) }
                                .disabled(model.isRunning)
                                .help("Saved as \(spec.suggestedFileName) in \(FolderLabel.text(model.folder)), committed with your requests")
                        }
                        .controlSize(.small)
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text(result.specs.count == 1 ? "Found 1 spec" : "Found \(result.specs.count) specs")
        } footer: {
            if result.budgetExhausted {
                Text("Stopped after \(result.requestCount) requests. Enter the spec's own URL if it is not listed.")
            }
        }
    }

    private func details(_ spec: DiscoveredSpec) -> String {
        var parts = ["OpenAPI \(spec.openAPIVersion)", spec.source]
        if spec.convertedFromSwagger2 { parts.append("converted from Swagger 2.0") }
        if !spec.alsoAt.isEmpty { parts.append("also at \(spec.alsoAt.count == 1 ? "1 other URL" : "\(spec.alsoAt.count) other URLs")") }
        return parts.joined(separator: " · ")
    }
}

private struct StepRow: View {
    let step: DiscoveryStep

    var body: some View {
        HStack(spacing: 8) {
            icon.frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(step.summary)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(2)
                    .truncationMode(.middle)
                Text(step.purpose).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .help(step.url.absoluteString)
    }

    @ViewBuilder
    private var icon: some View {
        switch step.outcome {
        case .running: ProgressView().controlSize(.mini)
        case .spec: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .page, .links, .redirect: Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
        case .duplicate: Image(systemName: "equal.circle").foregroundStyle(.secondary)
        case .failed: Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
        case .status, .notSpec: Image(systemName: "minus.circle").foregroundStyle(.tertiary)
        }
    }
}

// MARK: - Add Operation to Spec

struct AddOperationSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var model: AddOperationModel
    @FocusState private var pathFocused: Bool

    private static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]

    var body: some View {
        let tags = model.collection.document?.tags.map(\.name) ?? []
        let hasBody = ["POST", "PUT", "PATCH"].contains(model.method)
        Form {
            Section {
                Picker("Method", selection: $model.method) {
                    ForEach(Self.methods, id: \.self) { Text($0).tag($0) }
                }
                TextField("Path", text: $model.path, prompt: Text("/kettles/{id}"))
                    .font(.system(.body, design: .monospaced))
                    .codeInput(ascii: true)
                    .focused($pathFocused)
                TextField("Summary", text: $model.summary, prompt: Text("Optional"))
                HStack {
                    TextField("Tag", text: $model.tag, prompt: Text("Optional"))
                    if !tags.isEmpty {
                        Menu {
                            ForEach(tags, id: \.self) { t in Button(t) { model.tag = t } }
                        } label: {
                            Image(systemName: "tag")
                        }
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .accessibilityLabel("Existing tags")
                    }
                }
            } footer: {
                Text("Written into \(model.fileURL.lastPathComponent), the spec of \(FolderLabel.text(model.workspaceFolder)); the rest of the file is kept as it is. Requests that send it link to it by method and path.")
            }
            if hasBody {
                Section("Request body example (JSON)") {
                    exampleEditor($model.requestExample)
                }
            }
            Section {
                exampleEditor($model.responseExample)
            } header: {
                Text("Response example (JSON)")
            } footer: {
                Text("Optional. The schema is inferred from the example.")
            }
            if let error = model.error { Text(error).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .onMac { $0.frame(width: 520, height: 560) }
        .navigationTitle("Add Operation to \(model.collection.name)")
        .initialFocus($pathFocused, true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Add", action: add)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.path.hasPrefix("/"))
            }
        }
    }

    private func exampleEditor(_ text: Binding<String>) -> some View {
        TextEditor(text: text)
            .font(.system(.caption, design: .monospaced))
            .frame(minHeight: 80)
            .codeInput(ascii: true)
    }

    private func add() {
        if model.save() { dismiss() }
    }
}
