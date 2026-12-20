import SwiftUI
import TeapotCore

/// "This API uses OpenID Connect – Set up sign-in" above an operation whose scheme needs a token
/// from an identity provider while the collection has no auth profile yet.
struct AuthSetupBanner: View {
    @Environment(Workspace.self) private var workspace
    let session: OperationSession
    @State private var askingClientID = false
    @State private var clientID = ""

    var body: some View {
        if let scheme = session.auth(in: workspace), AuthView.isOAuth(scheme),
           workspace.settings(for: session.collection).authProfile == nil,
           !workspace.dismissedAuthBanners.contains(session.collection.id) {
            let suggestion = AuthProfileDerivation.suggestion(for: scheme)
            HStack(spacing: 10) {
                Image(systemName: "person.badge.key.fill").foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(suggestion.bannerTitle).font(.callout.weight(.semibold))
                    Text(suggestion.note ?? "Teapot signs in, keeps the token in the Keychain and sends it as Authorization: Bearer.")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                if case .unsupported = suggestion.kind {} else {
                    Button("Set Up Sign-In") {
                        if suggestion.needsClientID { askingClientID = true } else { create(scheme, clientID: nil) }
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(workspace.selectedEnvironment == nil)
                    .help(workspace.selectedEnvironment == nil ? "Select an environment first: profiles live in an environment" : "Adds the \"\(scheme.name)\" profile to http-client.env.json")
                }
                Button {
                    workspace.dismissedAuthBanners.insert(session.collection.id)
                } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.accentColor.opacity(0.08))
            .alert("Client ID for \(scheme.name)", isPresented: $askingClientID) {
                TextField("Client ID", text: $clientID)
                Button("Create Profile") { create(scheme, clientID: clientID) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The spec does not name the client registered for this API (x-client-id). Ask the API's owners; it is not secret.")
            }
        }
    }

    private func create(_ scheme: OpenAPISecurityScheme, clientID: String?) {
        guard let id = workspace.createAuthProfile(from: scheme, collection: session.collection, clientID: clientID) else { return }
        workspace.perform(.signIn, profile: id)
    }
}

/// In place of Send on an operation that is the API's own authorization endpoint: signs in
/// through an auth profile made from the spec's scheme (or the existing one) instead of sending
/// the bare authorization request.
struct SignInWithAPIButton: View {
    @Environment(Workspace.self) private var workspace
    let session: OperationSession
    let scheme: OpenAPISecurityScheme
    @State private var askingClientID = false
    @State private var clientID = ""

    /// A profile named after the scheme, or one with the same authorization URL.
    private var existingProfile: String? {
        if workspace.authProfileIDs.contains(scheme.name) { return scheme.name }
        guard case .oauth2(let flows) = scheme.kind else { return nil }
        let urls = Set(flows.compactMap(\.authorizationURL))
        return workspace.authStatuses.first { $0.config.authURL.map { urls.contains($0.absoluteString) } ?? false }?.id
    }

    var body: some View {
        Menu {
            Button("Send the Request Anyway", systemImage: "paperplane") { workspace.runOperation(session) }
        } label: {
            Label("Sign In…", systemImage: "person.badge.key.fill").labelStyle(.titleAndIcon)
        } primaryAction: {
            signIn()
        }
        .menuIndicator(.hidden)
        .buttonStyle(.glassProminent)
        .controlSize(.large)
        .fixedSize()
        .disabled(workspace.selectedEnvironment == nil && existingProfile == nil)
        .help(existingProfile.map { "Sign in with the \"\($0)\" auth profile" }
              ?? "This is the sign-in endpoint of \(scheme.name): create an auth profile from the spec and sign in")
        .alert("Client ID for \(scheme.name)", isPresented: $askingClientID) {
            TextField("Client ID", text: $clientID)
            Button("Create Profile and Sign In") { create(clientID: clientID) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The spec does not name the client registered for this API (x-client-id). The redirect URI is \(RedirectURIChoice.standard.absoluteString); change it in Auth Profiles.")
        }
    }

    private func signIn() {
        if let id = existingProfile {
            workspace.updateSettings(for: session.collection) { $0.authProfile = id }
            workspace.perform(.signIn, profile: id)
        } else if AuthProfileDerivation.suggestion(for: scheme).needsClientID {
            askingClientID = true
        } else {
            create(clientID: nil)
        }
    }

    private func create(clientID: String?) {
        guard let id = workspace.createAuthProfile(from: scheme, collection: session.collection, clientID: clientID) else { return }
        workspace.perform(.signIn, profile: id)
    }
}

/// Auth Profiles ▸ Add OpenID Connect…: Keycloak (server + realm) or any issuer, checked through
/// discovery and written as a `Security.Auth` profile of the selected environment.
struct OIDCSetupSheet: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    enum Provider: String, CaseIterable, Identifiable { case keycloak = "Keycloak", issuer = "Other (issuer URL)"; var id: String { rawValue } }
    enum Field: Hashable { case base, issuer }

    @State private var provider: Provider = .keycloak
    @State private var baseURL = ""
    @State private var realm = ""
    @State private var issuer = ""
    @State private var profileID = "oidc"
    @State private var clientID = ""
    @State private var scope = "openid profile email"
    @State private var audience = ""
    @State private var idpHint = ""
    @State private var forceLogin = false
    @State private var ephemeral = false
    @State private var redirectURI = RedirectURIChoice.standard.absoluteString
    @State private var discovery: OIDCDiscovery?
    @State private var checking = false
    @State private var error: String?
    @FocusState private var focus: Field?

    init() {}

    /// Opened from Find OpenAPI on an OpenID Connect configuration: "Other (issuer URL)" filled in.
    init(issuer: String) {
        _provider = State(initialValue: .issuer)
        _issuer = State(initialValue: issuer)
    }

    private var resolvedIssuer: String? {
        switch provider {
        case .keycloak: KeycloakPreset.issuer(baseURL: baseURL, realm: realm)
        case .issuer: issuer.trimmingCharacters(in: .whitespaces).isEmpty ? nil : issuer.trimmingCharacters(in: .whitespaces)
        }
    }

    private var redirect: URL? {
        RedirectURIChoice.problem(with: redirectURI, anyPort: RedirectURIField.isAnyPort(redirectURI)) == nil
            ? URL(string: redirectURI.trimmingCharacters(in: .whitespaces)) : nil
    }

    private var isValid: Bool {
        resolvedIssuer != nil && redirect != nil && !clientID.trimmingCharacters(in: .whitespaces).isEmpty
            && !profileID.isEmpty && profileID.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }
    }

    var body: some View {
        Form {
            Section {
                Picker("Provider", selection: $provider) {
                    ForEach(Provider.allCases) { Text($0.rawValue).tag($0) }
                }
                if provider == .keycloak {
                    TextField("Server", text: $baseURL, prompt: Text("https://id.example.com"))
                        .codeInput(ascii: true).focused($focus, equals: .base)
                    TextField("Realm", text: $realm, prompt: Text("my-realm")).codeInput(ascii: true)
                } else {
                    TextField("Issuer", text: $issuer, prompt: Text("https://id.example.com/realms/my-realm"))
                        .codeInput(ascii: true).focused($focus, equals: .issuer)
                }
                if let i = resolvedIssuer {
                    LabeledContent("Issuer") { Text(i).font(.caption.monospaced()).textSelection(.enabled) }
                }
            } footer: {
                discoveryStatus
            }
            Section {
                TextField("Profile name", text: $profileID).codeInput(ascii: true)
                TextField("Client ID", text: $clientID, prompt: Text("public client with PKCE")).codeInput(ascii: true)
                TextField("Scopes", text: $scope).codeInput(ascii: true)
                TextField("Audience", text: $audience, prompt: Text("optional")).codeInput(ascii: true)
                if provider == .keycloak {
                    TextField("Identity provider hint", text: $idpHint, prompt: Text("optional kc_idp_hint")).codeInput(ascii: true)
                }
                Toggle("Always ask for credentials (prompt=login)", isOn: $forceLogin)
                Toggle("Private browser session (no shared cookies)", isOn: $ephemeral)
            } footer: {
                Text("Used in requests as {{$auth.token(\"\(profileID)\")}}. No secret is written: confidential clients put {{clientSecret}} in http-client.private.env.json.")
            }
            Section {
                RedirectURIField(text: $redirectURI)
            } header: {
                Text("Redirect URI")
            } footer: {
                Text("Sent as redirect_uri exactly as written; Teapot listens on this host and port. Register the same URI with the client (copy it). \(RedirectURIChoice.customScheme.absoluteString) also works.")
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
        }
        .formStyle(.grouped)
        .onMac { $0.frame(width: 520) }
        .navigationTitle("Add OpenID Connect Sign-In")
        .initialFocus($focus, provider == .keycloak ? .base : .issuer)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Add Profile", action: save).keyboardShortcut(.defaultAction).disabled(!isValid || checking)
            }
        }
        .task(id: resolvedIssuer) { await discover() }
        #if DEBUG
        .onAppear {
            if let i = UserDefaults.standard.string(forKey: "TeapotOIDCIssuer") {
                provider = .keycloak
                baseURL = i
                realm = "kettle"
                profileID = "kettle"
                clientID = "kettle-desktop"
                audience = "fleet-api"
                forceLogin = true
            }
        }
        #endif
    }

    @ViewBuilder
    private var discoveryStatus: some View {
        if checking {
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Reading .well-known/openid-configuration…") }
        } else if let d = discovery {
            Label("Found: sign-in, token\(d.endSessionEndpoint != nil ? ", sign-out" : "")\(d.scopesSupported.isEmpty ? "" : " · \(d.scopesSupported.count) scopes")",
                  systemImage: "checkmark.circle.fill").foregroundStyle(Theme.statusColor(200))
        } else if resolvedIssuer != nil {
            Text("Discovery is checked as you type; the profile works without it when the server is not reachable from here.")
        }
    }

    private func discover() async {
        discovery = nil
        guard let i = resolvedIssuer, let url = OIDCDiscovery.discoveryURL(forIssuer: i) else { return }
        try? await Task.sleep(for: .milliseconds(500))
        if Task.isCancelled { return }
        checking = true
        defer { checking = false }
        do {
            discovery = try await OAuthClient().discover(url)
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = "Discovery failed: \(error)"
        }
    }

    private func save() {
        guard isValid, let i = resolvedIssuer, let redirect, let env = workspace.selectedEnvironment else { return }
        var draft = OIDCProfileDraft(issuer: i, clientID: clientID.trimmingCharacters(in: .whitespaces), redirectURL: redirect)
        draft.discovery = discovery
        draft.scope = scope
        draft.audience = audience.isEmpty ? nil : audience
        draft.identityProviderHint = idpHint.isEmpty ? nil : idpHint
        draft.forceLogin = forceLogin
        draft.ephemeralSession = ephemeral
        workspace.writeAuthProfile(draft.entry, id: profileID, env: env)
        dismiss()
    }
}
