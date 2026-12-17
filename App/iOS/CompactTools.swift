import SwiftUI
import TeapotCore

// MARK: - Variables (read-only)

/// Every variable a request sees in an environment, with its source. Read-only in the compact
/// layout: values are edited on the Mac / iPad; Keychain and private values stay masked.
struct CompactVariablesView: View {
    @Environment(Workspace.self) private var workspace
    @State private var environment: String?
    @State private var revealed: Set<String> = []

    var body: some View {
        let env = environment ?? workspace.selectedEnvironment
        let catalog = workspace.variableCatalog(environment: env)
        List {
            Section {
                Picker("Environment", selection: Binding(get: { env }, set: { environment = $0 })) {
                    Text("No environment").tag(String?.none)
                    ForEach(workspace.envStore.environmentNames, id: \.self) { Text($0).tag(String?.some($0)) }
                }
            } footer: {
                Text("Read-only here. Secrets stay in the Keychain; private values are masked until revealed.")
            }
            Section("Variables") {
                ForEach(catalog.rows) { row in
                    let w = row.winner
                    let secret = row.isSecret || w.source == .privateEnv
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Text(row.name).font(.system(.callout, design: .monospaced).weight(.medium))
                                .foregroundStyle(Color(nsColor: Theme.headerName))
                            if row.isSecret { Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary) }
                            Spacer()
                            SourceLabel(candidate: w)
                        }
                        Text(secret && !revealed.contains(row.name) ? Redactor.mask : (w.value ?? w.error ?? "—"))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .textSelection(.enabled)
                    }
                    .swipeActions {
                        if secret {
                            Button(revealed.contains(row.name) ? "Hide" : "Reveal") {
                                if revealed.contains(row.name) { revealed.remove(row.name) } else { revealed.insert(row.name) }
                            }
                        }
                    }
                }
                if catalog.rows.isEmpty {
                    Text("No variables").foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Cookies (list + Clear)

/// The cookie jar of an environment: names, domains and expiry, with Clear. No editing here.
struct CompactCookiesView: View {
    @Environment(Workspace.self) private var workspace
    @State private var environment: String?
    @State private var confirmClear = false
    @AppStorage("maskCookieValues") private var maskValues = true

    var body: some View {
        let _ = workspace.cookieRevision
        let env = environment ?? workspace.selectedEnvironment
        let jar = workspace.cookieJar(for: env)
        let cookies = (jar?.all() ?? []).sorted { ($0.domain, $0.path, $0.name) < ($1.domain, $1.path, $1.name) }
        List {
            Section {
                Picker("Environment", selection: Binding(get: { env }, set: { environment = $0 })) {
                    Text("No environment").tag(String?.none)
                    ForEach(workspace.envStore.environmentNames, id: \.self) { Text($0).tag(String?.some($0)) }
                }
            }
            Section("\(cookies.count) cookie\(cookies.count == 1 ? "" : "s")") {
                ForEach(cookies, id: \.id) { cookie in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(cookie.name).font(.system(.callout, design: .monospaced)).foregroundStyle(Color(nsColor: Theme.headerName))
                        Text(maskValues ? Redactor.mask : cookie.value).font(.system(.caption, design: .monospaced)).lineLimit(1)
                        Text("\(cookie.hostOnly ? "" : ".")\(cookie.domain)\(cookie.path) · \(CookieFormat.expires(cookie))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if cookies.isEmpty {
                    Text("The jar is empty").foregroundStyle(.secondary)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .bottomBar) {
                Button("Clear All", systemImage: "trash", role: .destructive) { confirmClear = true }
                    .disabled(cookies.isEmpty)
            }
        }
        .confirmationDialog("Remove every cookie of \(env ?? "no environment")?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear All", role: .destructive) {
                jar?.removeAll()
                if let jar { workspace.cookiesChanged(jar) }
            }
        }
    }
}

// MARK: - Network settings (read-only)

/// `SSLConfiguration` and the proxy of an environment, read-only.
struct CompactNetworkView: View {
    @Environment(Workspace.self) private var workspace
    @State private var environment: String?

    var body: some View {
        let names = workspace.envStore.environmentNames
        let env = environment ?? workspace.selectedEnvironment ?? names.first
        let ssl = env.flatMap { workspace.envStore.sslConfiguration(for: $0) } ?? SSLConfigurationSpec()
        let proxy = env.flatMap { workspace.envStore.proxySettings(for: $0) } ?? ProxySettings()
        Form {
            Section {
                Picker("Environment", selection: Binding(get: { env }, set: { environment = $0 })) {
                    ForEach(names, id: \.self) { Text($0).tag(String?.some($0)) }
                }
            } footer: {
                Text("Read-only here: change network settings on the Mac or iPad (Network Settings).")
            }
            Section("Server certificate") {
                LabeledContent("Verify host certificate", value: ssl.verifyHostCertificate ? "Yes" : "No — TLS errors ignored")
                ForEach(ssl.caCertificates, id: \.path) { ca in
                    LabeledContent(ca.path, value: ca.hosts.isEmpty ? "all hosts" : ca.hosts.joined(separator: ", "))
                }
            }
            Section("Client certificate") {
                if let identity = ssl.clientIdentity {
                    LabeledContent("Keychain identity", value: identity)
                } else if let cert = ssl.clientCertificate {
                    LabeledContent("Certificate", value: cert.path)
                    if let key = ssl.clientCertificateKey { LabeledContent("Key", value: key.path) }
                } else {
                    Text("None").foregroundStyle(.secondary)
                }
            }
            Section("Proxy") {
                LabeledContent("Mode", value: proxy.mode.rawValue)
                if proxy.mode == .manual {
                    LabeledContent("Server", value: "\(proxy.kind.rawValue)://\(proxy.host):\(proxy.port)")
                    if let user = proxy.username { LabeledContent("User", value: user) }
                    if !proxy.noProxy.isEmpty { LabeledContent("No proxy", value: proxy.noProxy.joined(separator: ", ")) }
                }
            }
            ForEach(workspace.networkWarnings, id: \.self) { w in
                Label(w, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
            }
        }
    }
}

// MARK: - GraphQL Schema Explorer (read-only)

/// Types → fields, as a navigation stack (the regular explorer is a two-column window).
struct CompactSchemaExplorerView: View {
    @Environment(Workspace.self) private var workspace
    @State private var search = ""

    var body: some View {
        let graphQL = workspace.graphQL
        let _ = graphQL.schemaVersion
        if let entry = graphQL.explorerEntry {
            let schema = entry.schema
            let types = schema.userTypes.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
            List {
                Section(entry.source) {
                    ForEach(types) { type in
                        NavigationLink {
                            SchemaTypeDetail(schema: schema, type: type)
                        } label: {
                            HStack {
                                Text(type.name).font(.system(.callout, design: .monospaced))
                                if [schema.queryType, schema.mutationType].contains(type.name) {
                                    Text("root").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(type.kind.rawValue.lowercased()).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .searchable(text: $search, prompt: "Types")
        } else {
            ContentUnavailableView("No schema", systemImage: "point.3.connected.trianglepath.dotted",
                                   description: Text("Run a GRAPHQL request once (or refresh its schema in regular width) to load its schema."))
        }
    }
}

private struct SchemaTypeDetail: View {
    let schema: GQLSchema
    let type: GQLSchemaType

    var body: some View {
        List {
            if let d = type.description { Section { Text(d).font(.callout).foregroundStyle(.secondary) } }
            if !type.fields.isEmpty {
                Section("Fields") {
                    ForEach(type.fields) { f in
                        row(name: f.name, typeRef: f.type, description: f.description, deprecated: f.isDeprecated,
                            arguments: f.arguments.map { "\($0.name): \($0.type.description)" })
                    }
                }
            }
            if !type.inputFields.isEmpty {
                Section("Input fields") {
                    ForEach(type.inputFields) { f in
                        row(name: f.name, typeRef: f.type, description: f.description, deprecated: f.isDeprecated, arguments: [])
                    }
                }
            }
            if !type.enumValues.isEmpty {
                Section("Values") {
                    ForEach(type.enumValues) { v in
                        VStack(alignment: .leading) {
                            Text(v.name).font(.system(.callout, design: .monospaced)).strikethrough(v.isDeprecated)
                            if let d = v.description { Text(d).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
            if !type.unionMembers.isEmpty || !type.interfaces.isEmpty {
                Section(type.unionMembers.isEmpty ? "Implements" : "Members") {
                    ForEach(type.unionMembers + type.interfaces, id: \.self) { name in
                        if let t = schema[name] {
                            NavigationLink(name) { SchemaTypeDetail(schema: schema, type: t) }
                        } else {
                            Text(name)
                        }
                    }
                }
            }
        }
        .navigationTitle(type.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func row(name: String, typeRef: GQLTypeRef, description: String?, deprecated: Bool, arguments: [String]) -> some View {
        let content = VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(name).font(.system(.callout, design: .monospaced).weight(.medium)).strikethrough(deprecated)
                Spacer()
                Text(typeRef.description).font(.system(.caption, design: .monospaced)).foregroundStyle(.tint)
            }
            ForEach(arguments, id: \.self) { Text($0).font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary) }
            if let description { Text(description).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
        }
        if let target = schema[typeRef.namedType], !target.isBuiltIn {
            NavigationLink { SchemaTypeDetail(schema: schema, type: target) } label: { content }
        } else {
            content
        }
    }
}

// MARK: - OpenAPI operation (browse + run via its form)

struct CompactOperationView: View {
    @Environment(Workspace.self) private var workspace
    let collectionID: String
    let operationID: String
    @State private var showResponse = false

    var body: some View {
        if let session = workspace.session(collectionID: collectionID, operationID: operationID) {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 8) {
                        MethodBadge(method: session.operation.method)
                        Text(session.operation.path).font(.system(.callout, design: .monospaced)).lineLimit(2)
                    }
                    HStack {
                        EnvironmentPicker().buttonStyle(.bordered)
                        Spacer()
                        SendButton(isRunning: workspace.isRunning) {
                            workspace.select(.operation(collectionID, operationID))
                            workspace.runOperation(session)
                            showResponse = true
                        } stop: { workspace.cancelRun() }
                    }
                    MockServerHint()
                    Picker("View", selection: $showResponse) {
                        Text("Form").tag(false)
                        Text("Response").tag(true)
                    }
                    .pickerStyle(.segmented)
                }
                .padding(14)
                Divider()
                if showResponse {
                    ResponseView()
                } else {
                    SchemaFormView(session: session)
                }
            }
            .navigationTitle(session.operation.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { workspace.select(.operation(collectionID, operationID)) }
        } else {
            ContentUnavailableView("Operation not found", systemImage: "books.vertical")
        }
    }
}
