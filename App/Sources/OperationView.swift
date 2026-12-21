import SwiftUI
import TeapotCore

enum OperationTab: String, CaseIterable, Identifiable {
    case form = "Form", http = ".http", params = "Params", headers = "Headers", auth = "Auth", body = "Body", examples = "Examples"
    var id: String { rawValue }
}

/// An OpenAPI operation opened as an editable request (Figma "Request Form view").
struct OperationView: View {
    @Environment(Workspace.self) private var workspace
    @Bindable var session: OperationSession
    // `-TeapotOperationTab Form` preselects a tab (screenshots).
    @State private var tab: OperationTab = OperationTab(rawValue: UserDefaults.standard.string(forKey: "TeapotOperationTab") ?? "") ?? .form

    var body: some View {
        VStack(spacing: 0) {
            OperationRequestBar(session: session)
                .onAppear {
                    if let t = workspace.operationTabRequest { tab = t; workspace.operationTabRequest = nil }
                }
                .onChange(of: workspace.operationTabRequest) { _, t in
                    if let t { tab = t; workspace.operationTabRequest = nil }
                }
            Divider()
            AuthSetupBanner(session: session)
            header
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
    }

    private var tabPicker: some View {
        Picker("Request view", selection: $tab) {
            ForEach(OperationTab.allCases) { t in Text(title(t)).tag(t) }
        }
        .labelsHidden()
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(session.operation.displayName)
                    .font(.headline)
                    .strikethrough(session.operation.deprecated)
                if session.operation.deprecated {
                    Text("DEPRECATED")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.orange.opacity(0.15), in: .capsule)
                }
                if let id = session.operation.operationId {
                    Text(id).font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
                }
                Spacer()
                Text(session.collection.name).font(.caption).foregroundStyle(.secondary)
            }
            if let d = session.operation.description {
                Text(SpecMarkdown.text(d)).font(.callout).foregroundStyle(.secondary).lineLimit(2).help(d)
            }
            ViewThatFits(in: .horizontal) {
                tabPicker.pickerStyle(.segmented).fixedSize()
                tabPicker.pickerStyle(.menu).fixedSize()
            }
            MockServerHint()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
    }

    private func title(_ t: OperationTab) -> String {
        switch t {
        case .params:
            let n = session.operation.parameters.filter { $0.location != .header }.count + session.state.extraQuery.count
            return n == 0 ? "Params" : "Params \(n)"
        case .headers:
            let n = session.generated(in: workspace).headers.count
            return n == 0 ? "Headers" : "Headers \(n)"
        default:
            return t.rawValue
        }
    }

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .form: SchemaFormView(session: session)
        case .http: HTTPPreview(session: session)
        case .params: ParamsTable(session: session)
        case .headers: HeadersTable(session: session)
        case .auth: AuthView(session: session)
        case .body: BodyView(session: session)
        case .examples: ExamplesView(session: session)
        }
    }

    private var footer: some View {
        let problems = session.validation.values.reduce(0) { $0 + $1.count }
        return HStack(spacing: 10) {
            if session.httpOverride != nil {
                Label("Sending the edited .http text", systemImage: "pencil")
                    .foregroundStyle(.orange)
            } else if problems == 0 {
                Label("Valid", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.statusColor(200))
            } else {
                Label("\(problems) \(problems == 1 ? "problem" : "problems") — the request is sent anyway",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            if let note = session.savedNote {
                Text(note).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                workspace.presentAddToFile(session)
            } label: {
                Label("Add to File…", systemImage: "plus.square")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .help("Turn this operation into a request of an .http file in \(FolderLabel.text(workspace.specFolder(session.collection))), with a preview first")
            Button("Reset") {
                session.state = session.generator.initialState()
                session.httpOverride = nil
                session.savedNote = nil
            }
            .linkButtonStyle()
            .help("Reset the form to the defaults of the spec")
        }
        .font(.caption)
        .padding(.horizontal, 14)
        .frame(height: 28)
    }
}

/// Method + generated URL, server/base URL choice and Send.
private struct OperationRequestBar: View {
    @Environment(Workspace.self) private var workspace
    let session: OperationSession
    @State private var showServers = false
    @State private var urlVariables: [String] = []

    var body: some View {
        let request = session.generated(in: workspace)
        let unresolved = Set(VariableResolver.variableNames(in: request.url).filter { !$0.hasPrefix("$") && workspace.resolver.lookup($0) == nil })
        let servers = session.operation.servers.isEmpty ? session.document.servers : session.operation.servers
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                MethodBadge(method: session.operation.method)
                Text(URLVariables.highlighted(request.url, unresolved: unresolved))
                    .font(.system(size: 12.5, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(workspace.resolver.resolve(request.url).text)
                    .onTapGesture { urlVariables = URLVariables.names(in: request.url, unresolved: unresolved) }
                    .popover(isPresented: Binding(get: { !urlVariables.isEmpty }, set: { if !$0 { urlVariables = [] } })) {
                        VariablePopover(names: urlVariables, name: urlVariables.first ?? "", close: { urlVariables = [] },
                                        suggestions: { workspace.serverSuggestions(for: $0, url: request.url, servers: servers) })
                            .adaptivePopoverPresentation(large: true)
                    }
                Spacer(minLength: 0)
                URLVariablesButton(url: request.url, unresolved: unresolved, presented: $urlVariables)
                Button {
                    showServers.toggle()
                } label: {
                    Image(systemName: "server.rack")
                }
                .buttonStyle(.borderless)
                .help("Base URL: servers of the spec or {{baseUrl}} from the environment")
                .popover(isPresented: $showServers, arrowEdge: .bottom) {
                    ServerPicker(session: session).padding(14).frame(width: 380)
                        .fixedSize(horizontal: false, vertical: true)
                        .presentationCompactAdaptation(.popover)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(.background.secondary, in: .rect(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator, lineWidth: 0.5))

            if workspace.isRunning {
                Button("Stop", systemImage: "stop.fill") { workspace.cancelRun() }
                    .buttonStyle(.glass)
                    .controlSize(.large)
            } else if let scheme = signInScheme {
                SignInWithAPIButton(session: session, scheme: scheme)
            } else {
                Button {
                    workspace.runOperation(session)
                } label: {
                    Label("Send", systemImage: "paperplane.fill").labelStyle(.titleAndIcon)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .help("Send the request (⌘↩)")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .task(id: session.key) { await discoverAuthorizationEndpoints() }
    }

    /// The scheme whose authorization endpoint this operation is (oauth2 `authorizationUrl`, or
    /// what an openIdConnect scheme's discovery names).
    private var signInScheme: OpenAPISecurityScheme? {
        var discovered: [String: URL] = [:]
        for s in session.document.securitySchemes {
            if case .openIdConnect(let url) = s.kind, let e = workspace.discoveredAuthEndpoints[url] { discovered[s.name] = e }
        }
        return AuthorizationEndpointMatch.scheme(for: session.operation, in: session.document, discovered: discovered)
    }

    private func discoverAuthorizationEndpoints() async {
        for s in session.document.securitySchemes {
            guard case .openIdConnect(let url) = s.kind, workspace.discoveredAuthEndpoints[url] == nil,
                  let u = URL(string: url), let e = try? await OAuthClient().discover(u).authorizationEndpoint else { continue }
            workspace.discoveredAuthEndpoints[url] = e
        }
    }
}

/// Server list with variables (stored per collection in `.teapot/collections.json`).
private struct ServerPicker: View {
    @Environment(Workspace.self) private var workspace
    let session: OperationSession

    var body: some View {
        let settings = workspace.settings(for: session.collection)
        let servers = session.operation.servers.isEmpty ? session.document.servers : session.operation.servers
        let envBase = workspace.environments.variables(for: workspace.selectedEnvironment)["baseUrl"]
        VStack(alignment: .leading, spacing: 10) {
            Text("Base URL").font(.headline)
            let selected = Binding(
                get: { settings.server ?? -1 },
                set: { v in workspace.updateSettings(for: session.collection) { $0.server = v < 0 ? nil : v } }
            )
            let options: [(tag: Int, title: String)] =
                [(-1, envBase.map { "Environment baseUrl (\($0))" } ?? "Automatic ({{baseUrl}} if defined, else first server)")]
                + servers.enumerated().map { i, server in (i, server.description.map { "\($0) — \(server.url)" } ?? server.url) }
            #if os(macOS)
            Picker("Server", selection: selected) {
                ForEach(options, id: \.tag) { Text($0.title).tag($0.tag) }
            }
            .radioPickerStyle()
            .labelsHidden()
            #else
            // A menu picker in a popover clips long URLs and does not size the popover: the options
            // as rows that wrap, the chosen one checked.
            VStack(alignment: .leading, spacing: 2) {
                ForEach(options, id: \.tag) { option in
                    Button {
                        selected.wrappedValue = option.tag
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: selected.wrappedValue == option.tag ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected.wrappedValue == option.tag ? Color.accentColor : .secondary)
                            Text(option.title)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            #endif
            let index = settings.server ?? (envBase == nil ? 0 : -1)
            if servers.indices.contains(index), !servers[index].variables.isEmpty {
                Divider()
                Text("Server variables").font(.subheadline.weight(.semibold))
                ForEach(servers[index].variables, id: \.name) { variable in
                    let binding = Binding<String>(
                        get: { settings.serverVariables?[variable.name] ?? variable.defaultValue },
                        set: { v in workspace.updateSettings(for: session.collection) { s in
                            var vars = s.serverVariables ?? [:]
                            vars[variable.name] = v
                            s.serverVariables = vars
                        } }
                    )
                    HStack {
                        Text(variable.name).font(.system(size: 12, design: .monospaced)).frame(width: 90, alignment: .leading)
                        if variable.enumValues.isEmpty {
                            TextField(variable.defaultValue, text: binding).textFieldStyle(.roundedBorder)
                        } else {
                            Picker("", selection: binding) {
                                ForEach(variable.enumValues, id: \.self) { Text($0).tag($0) }
                            }
                            .labelsHidden()
                        }
                    }
                    .help(variable.description ?? "")
                }
                Text(servers[index].resolvedURL(settings.serverVariables ?? [:]))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// The generated JetBrains `.http` request; editing it makes the text the source of the request.
private struct HTTPPreview: View {
    @Environment(Workspace.self) private var workspace
    let session: OperationSession

    var body: some View {
        VStack(spacing: 0) {
            if session.httpOverride != nil {
                HStack {
                    Label("Edited by hand — form changes no longer apply.", systemImage: "pencil")
                    Spacer()
                    Button("Regenerate from Form") { session.httpOverride = nil }
                }
                .font(.caption)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.orange.opacity(0.12))
            }
            CodeEditor(
                text: Binding(
                    get: { session.httpText(in: workspace) },
                    set: { new in
                        if new != session.httpText(in: workspace) { session.httpOverride = new }
                    }
                ),
                mode: .http
            )
        }
    }
}
