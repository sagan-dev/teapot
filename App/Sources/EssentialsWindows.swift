import UniformTypeIdentifiers
import SwiftUI
import TeapotCore

// MARK: - Cookie Jar window

/// Cookies of one environment's jar: edit values, delete, clear, import / export
/// `http-client.cookies` (JetBrains format).
struct CookieJarView: View {
    @Environment(Workspace.self) private var workspace
    @State private var environment: String?
    @State private var filter = ""
    @State private var editing: Cookie?
    @AppStorage("maskCookieValues") private var maskValues = true

    var body: some View {
        let _ = workspace.cookieRevision
        let jar = workspace.cookieJar(for: environment)
        let cookies = (jar?.all() ?? []).filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) || $0.domain.localizedCaseInsensitiveContains(filter) }
            .sorted { ($0.domain, $0.path, $0.name) < ($1.domain, $1.path, $1.name) }
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Picker("Environment", selection: $environment) {
                    Text("No environment").tag(String?.none)
                    ForEach(workspace.environmentNames, id: \.self) { Text($0).tag(String?.some($0)) }
                }
                .fixedSize()
                TextField("Filter", text: $filter).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
                Spacer()
                Toggle("Show values", isOn: Binding(get: { !maskValues }, set: { maskValues = !$0 }))
                    .toggleStyle(.switch).controlSize(.small)
                Button("Add", systemImage: "plus") {
                    editing = Cookie(name: "", value: "", domain: "localhost")
                }
                Menu("More", systemImage: "ellipsis.circle") {
                    Button("Import http-client.cookies…") { workspace.importCookies(environment: environment) }
                    Button(Platform.isPad ? "Copy as http-client.cookies" : "Export http-client.cookies…") { workspace.exportCookies(environment: environment) }
                    Divider()
                    Button("Remove Session Cookies") {
                        jar?.clearSessionCookies()
                        if let jar { workspace.cookiesChanged(jar) }
                    }
                }
                .fixedSize()
                Button("Clear All", systemImage: "trash", role: .destructive) {
                    jar?.removeAll()
                    if let jar { workspace.cookiesChanged(jar) }
                }
                .disabled(cookies.isEmpty)
            }
            if cookies.isEmpty {
                ContentUnavailableView("The jar is empty", systemImage: "birthday.cake",
                                       description: Text("Cookies set by responses are stored here per environment and sent with later requests. `# @no-cookie-jar` keeps a request's cookies out."))
            } else {
                ScrollView {
                    let columns = [ZebraColumn(title: "Name", width: 150), ZebraColumn(title: "Value"),
                                   ZebraColumn(title: "Domain", width: 160), ZebraColumn(title: "Path", width: 100),
                                   ZebraColumn(title: "Expires", width: 160), ZebraColumn(title: "Flags", width: 170),
                                   ZebraColumn(title: "", width: 64, alignment: .center)]
                    ZebraTable(columns: columns) {
                        ForEach(Array(cookies.enumerated()), id: \.element.id) { i, cookie in
                            ZebraRow(index: i, columns: columns) { column in
                                switch column.title {
                                case "Name": Text(cookie.name).foregroundStyle(Color(nsColor: Theme.headerName))
                                case "Value": Text(maskValues ? Redactor.mask : cookie.value).lineLimit(1).truncationMode(.middle)
                                    .textSelection(.enabled)
                                case "Domain": Text((cookie.hostOnly ? "" : ".") + cookie.domain)
                                case "Path": Text(cookie.path)
                                case "Expires": Text(CookieFormat.expires(cookie))
                                case "Flags": Text(CookieFormat.flags(cookie) == "Stored" ? "" : CookieFormat.flags(cookie)).foregroundStyle(.secondary)
                                default:
                                    HStack(spacing: 8) {
                                        Button { editing = cookie } label: { Image(systemName: "pencil") }
                                            .buttonStyle(.borderless).help("Edit")
                                        Button {
                                            jar?.remove(id: cookie.id)
                                            if let jar { workspace.cookiesChanged(jar) }
                                        } label: { Image(systemName: "minus.circle") }
                                            .buttonStyle(.borderless).help("Delete")
                                    }
                                }
                            }
                        }
                    }
                    .font(.system(size: 12, design: .monospaced))
                }
            }
            Text("\(cookies.count) cookie\(cookies.count == 1 ? "" : "s") · stored in Application Support, never in the folder · at most \(CookieJar.defaultCapacity) per environment")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .toolWindowFrame(minWidth: 900, minHeight: 360)
        .onAppear { environment = workspace.selectedEnvironment }
        .dialog(item: $editing) { cookie in
            CookieEditor(original: cookie) { updated in
                guard let jar else { return }
                if cookie.name.isEmpty { jar.insert(updated) } else { jar.update(id: cookie.id, with: updated) }
                workspace.cookiesChanged(jar)
            }
        }
    }
}

private struct CookieEditor: View {
    let original: Cookie
    let onSave: (Cookie) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var cookie: Cookie
    @State private var session: Bool
    @State private var expires: Date
    @FocusState private var nameFocused: Bool

    init(original: Cookie, onSave: @escaping (Cookie) -> Void) {
        self.original = original
        self.onSave = onSave
        _cookie = State(initialValue: original)
        _session = State(initialValue: original.expires == nil)
        _expires = State(initialValue: original.expires ?? Date().addingTimeInterval(86_400 * 7))
    }

    var body: some View {
        Form {
            TextField("Name", text: $cookie.name).codeInput(ascii: true).focused($nameFocused)
            TextField("Value", text: $cookie.value).codeInput()
            TextField("Domain", text: $cookie.domain).codeInput(ascii: true)
            Toggle("Host only (no subdomains)", isOn: $cookie.hostOnly)
            TextField("Path", text: $cookie.path).codeInput(ascii: true)
            Toggle("Session cookie", isOn: $session)
            if !session { DatePicker("Expires", selection: $expires) }
            Toggle("Secure", isOn: $cookie.secure)
            Toggle("HttpOnly", isOn: $cookie.httpOnly)
        }
        .formStyle(.grouped)
        .onMac { $0.frame(width: 420) }
        .navigationTitle(original.name.isEmpty ? "Add Cookie" : "Edit Cookie")
        .initialFocus($nameFocused, true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    var c = cookie
                    c.expires = session ? nil : expires
                    c.domain = c.domain.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
                    onSave(c)
                    dismiss()
                }
                .disabled(cookie.name.isEmpty || cookie.domain.isEmpty)
            }
        }
    }
}

// MARK: - Network Settings window

/// `SSLConfiguration` (JetBrains syntax, private env file) and the proxy of one environment.
struct NetworkSettingsView: View {
    @Environment(Workspace.self) private var workspace
    @State private var environment = ""
    @State private var ssl = SSLConfigurationSpec()
    @State private var proxy = ProxySettings()
    @State private var passphrase = ""
    @State private var proxyPassword = ""
    @State private var certificateMode = 0 // 0 none, 1 file, 2 Keychain identity
    @State private var saved = false

    var body: some View {
        let names = workspace.environmentNames
        VStack(spacing: 0) {
            if names.isEmpty {
                ContentUnavailableView("No environments", systemImage: "network",
                                       description: Text("Network settings belong to an environment. Add one in Environments & Variables."))
            } else {
                Form {
                    Picker("Environment", selection: $environment) {
                        ForEach(names, id: \.self) { Text($0).tag($0) }
                    }
                    .onChange(of: environment) { load() }

                    Section("Server certificate") {
                        Toggle("Verify host certificate", isOn: $ssl.verifyHostCertificate)
                        if !ssl.verifyHostCertificate {
                            Label("TLS errors are ignored for every request of \"\(environment)\": expired, self-signed or wrong-host certificates are accepted. Use it only for local development servers.",
                                  systemImage: "exclamationmark.shield.fill")
                                .foregroundStyle(.red)
                                .font(.callout)
                        }
                        ForEach(ssl.caCertificates.indices, id: \.self) { i in
                            HStack {
                                TextField("CA certificate (PEM)", text: $ssl.caCertificates[i].path)
                                TextField("Hosts (comma separated, empty = all)", text: Binding(
                                    get: { ssl.caCertificates[i].hosts.joined(separator: ", ") },
                                    set: { ssl.caCertificates[i].hosts = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }))
                                Button { ssl.caCertificates.remove(at: i) } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                            }
                        }
                        Button("Add Custom CA…") {
                            pickFile(["pem", "crt", "cer", "der"]) { ssl.caCertificates.append(.init(path: $0)) }
                        }
                    }

                    Section("Client certificate (mTLS)") {
                        Picker("Certificate", selection: $certificateMode) {
                            Text("None").tag(0)
                            Text("File (P12 / PEM / DER)").tag(1)
                            Text("Keychain identity").tag(2)
                        }
                        .pickerStyle(.segmented)
                        if certificateMode == 1 {
                            HStack {
                                TextField("File", text: Binding(get: { ssl.clientCertificate?.path ?? "" },
                                                                set: { ssl.clientCertificate = $0.isEmpty ? nil : .init(path: $0) }))
                                Button("Choose…") {
                                    pickFile(["p12", "pfx", "pem", "crt", "cer", "der"]) { ssl.clientCertificate = .init(path: $0) }
                                }
                            }
                            if let cert = ssl.clientCertificate, cert.effectiveFormat != .p12 {
                                HStack {
                                    TextField("Private key (PEM / DER; empty = inside the certificate file)", text: Binding(
                                        get: { ssl.clientCertificateKey?.path ?? "" },
                                        set: { ssl.clientCertificateKey = $0.isEmpty ? nil : .init(path: $0) }))
                                    Button("Choose…") {
                                        pickFile(["pem", "key", "der"]) { ssl.clientCertificateKey = .init(path: $0) }
                                    }
                                }
                            }
                            Toggle("Has passphrase", isOn: $ssl.hasCertificatePassphrase)
                            if ssl.hasCertificatePassphrase {
                                SecureField("Passphrase (stored in the Keychain)", text: $passphrase)
                            }
                        } else if certificateMode == 2 {
                            TextField("Identity name (certificate common name or label)", text: Binding(
                                get: { ssl.clientIdentity ?? "" }, set: { ssl.clientIdentity = $0.isEmpty ? nil : $0 }))
                        }
                        Text("Paths are relative to the opened folder; keep certificates inside it. PEM / DER certificates take a separate key "
                             + "(PKCS#8, RSA or EC; encrypted PKCS#8 uses the passphrase). Legacy-encrypted PEM keys: convert with `openssl pkcs8 -topk8` or `openssl pkcs12 -export`.")
                            .font(.caption).foregroundStyle(.secondary)
                    }

                    Section("Proxy") {
                        Picker("Proxy", selection: $proxy.mode) {
                            Text("System settings").tag(ProxySettings.Mode.system)
                            Text("No proxy").tag(ProxySettings.Mode.none)
                            Text("Manual").tag(ProxySettings.Mode.manual)
                        }
                        .pickerStyle(.segmented)
                        if proxy.mode == .manual {
                            Picker("Type", selection: $proxy.kind) {
                                Text("HTTP").tag(ProxySettings.Kind.http)
                                Text("HTTPS").tag(ProxySettings.Kind.https)
                                Text("SOCKS5").tag(ProxySettings.Kind.socks)
                            }
                            TextField("Host", text: $proxy.host)
                            TextField("Port", value: $proxy.port, format: .number.grouping(.never))
                            TextField("Username (optional)", text: Binding(get: { proxy.username ?? "" }, set: { proxy.username = $0.isEmpty ? nil : $0 }))
                            if proxy.username != nil {
                                SecureField("Password (stored in the Keychain)", text: $proxyPassword)
                            }
                            TextField("No proxy for (comma separated, e.g. localhost, *.internal)", text: Binding(
                                get: { proxy.noProxy.joined(separator: ", ") },
                                set: { proxy.noProxy = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }))
                        }
                    }

                    if !workspace.networkWarnings.isEmpty, environment == workspace.selectedEnvironment {
                        Section("Problems") {
                            ForEach(workspace.networkWarnings, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                        }
                    }
                }
                .formStyle(.grouped)
                Divider()
                HStack {
                    Text("Saved to http-client.private.env.json as \"SSLConfiguration\" (JetBrains syntax) and \"Proxy\".")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if saved { Label("Saved", systemImage: "checkmark").foregroundStyle(.green) }
                    Button("Save") { save() }.keyboardShortcut("s")
                }
                .padding(12)
            }
        }
        .toolWindowFrame(minWidth: 620, minHeight: 560)
        .onAppear {
            environment = workspace.selectedEnvironment ?? workspace.environmentNames.first ?? ""
            load()
        }
    }

    private func load() {
        ssl = workspace.envStore(for: environment).sslConfiguration(for: environment) ?? SSLConfigurationSpec()
        proxy = workspace.envStore(for: environment).proxySettings(for: environment) ?? ProxySettings()
        certificateMode = ssl.clientIdentity != nil ? 2 : (ssl.clientCertificate != nil ? 1 : 0)
        passphrase = ""
        proxyPassword = ""
        saved = false
    }

    private func save() {
        var spec = ssl
        if certificateMode != 1 { spec.clientCertificate = nil; spec.clientCertificateKey = nil; spec.hasCertificatePassphrase = false }
        if certificateMode != 2 { spec.clientIdentity = nil }
        workspace.saveNetworkSettings(env: environment, ssl: spec, proxy: proxy,
                                      passphrase: passphrase.isEmpty ? nil : passphrase,
                                      proxyPassword: proxyPassword.isEmpty ? nil : proxyPassword)
        saved = true
    }

    /// A file inside the opened folder, as a path relative to it.
    private func pickFile(_ extensions: [String], use: @escaping @MainActor (String) -> Void) {
        let folderURL = workspace.folderURL
        workspace.pickFile(types: extensions.compactMap { UTType(filenameExtension: $0) }, directory: folderURL,
                           message: "Choose a certificate file inside the opened folder") { url in
            if let folderURL, let inside = FolderPath.relative(url, to: folderURL) {
                use(inside)
            } else {
                use(url.path)
            }
        }
    }
}
