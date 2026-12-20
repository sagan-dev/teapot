import SwiftUI
import TeapotCore

/// `Security.Auth` profiles of the selected environment with token status and actions.
struct AuthProfilesView: View {
    @Environment(Workspace.self) private var workspace
    @State private var addingOIDC = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auth Profiles").font(.title3.weight(.semibold))
                    Text("Security.Auth in http-client.env.json · \(workspace.selectedEnvironment ?? "no environment") · used as {{$auth.token(\"id\")}}")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Add OpenID Connect…", systemImage: "plus") { addingOIDC = true }
                    .disabled(workspace.selectedEnvironment == nil)
                    .help(workspace.selectedEnvironment == nil ? "Select an environment first" : "Keycloak or any OpenID Connect provider")
                EnvironmentPicker()
            }
            .padding(16)
            Divider()
            if workspace.authStatuses.isEmpty {
                ContentUnavailableView {
                    Label("No auth profiles", systemImage: "person.badge.key")
                } description: {
                    Text("Add a \"Security\": {\"Auth\": {…}} section to an environment in http-client.env.json, or create one from an OpenAPI oauth2 / openIdConnect scheme in the Auth settings of a folder spec (its badge ▸ Auth & Server…).")
                }
            } else {
                List {
                    ForEach(workspace.authStatuses) { status in
                        AuthProfileRow(status: status)
                    }
                }
                .listStyle(.inset)
            }
            Divider()
            Text("Sign-in opens a secure browser sheet; Teapot listens on the profile's redirect URI (default \(RedirectURIChoice.standard.absoluteString)) and sends it as redirect_uri exactly as written, so register exactly that URI with your identity provider. Tokens are cached in the Keychain and refreshed before they expire.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toolWindowFrame(minWidth: 640, minHeight: 420)
        .task {
            while !Task.isCancelled {
                await workspace.refreshAuthStatuses()
                try? await Task.sleep(for: .seconds(15))
            }
        }
        #if DEBUG
        .task { if UserDefaults.standard.string(forKey: "TeapotOIDCIssuer") != nil { addingOIDC = true } }
        #endif
        .dialog(isPresented: $addingOIDC) {
            OIDCSetupSheet()
        }
        .dialog(isPresented: Binding(get: { workspace.deviceCode != nil }, set: { if !$0 { workspace.deviceCode = nil } })) {
            if let dc = workspace.deviceCode { DeviceCodeSheet(profile: dc.profile, device: dc.device) }
        }
    }
}

private struct AuthProfileRow: View {
    @Environment(Workspace.self) private var workspace
    let status: AuthProfileStatus

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(color)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(status.id).font(.system(size: 13, weight: .semibold, design: .monospaced))
                    Text(stateText).font(.caption.weight(.semibold)).foregroundStyle(color)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(color.opacity(0.12), in: .capsule)
                }
                Text(status.config.summary).font(.callout).foregroundStyle(.secondary)
                if let t = status.token {
                    if let who = workspace.accountName(status) {
                        Text("Signed in as \(who)").font(.callout.weight(.medium))
                    }
                    if let exp = t.expiresAt {
                        Text("Valid until \(exp.formatted(date: .omitted, time: .standard)) · \(JWT.relative(exp))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let scope = t.scope { Text("Scopes: \(scope)").font(.caption).foregroundStyle(.secondary) }
                    Text([t.refreshToken != nil ? "refresh token" : nil, t.idToken != nil ? "ID token" : nil].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.tertiary)
                }
                if status.config.grantType == .authorizationCode {
                    ProfileRedirectURI(status: status)
                }
                if let e = workspace.authErrors[status.id] ?? status.lastError {
                    Text(e).font(.caption).foregroundStyle(.red).textSelection(.enabled).lineLimit(3)
                }
                ForEach(status.config.issues, id: \.self) { issue in
                    Label(issue, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            if workspace.authBusy.contains(status.id) {
                ProgressView().controlSize(.small)
            }
            if status.state != .mock {
                HStack(spacing: 6) {
                    Button(status.token == nil ? "Sign In" : "Sign In Again") { workspace.perform(.signIn, profile: status.id) }
                        .buttonStyle(.glassProminent)
                    Button("Refresh") { workspace.perform(.refresh, profile: status.id) }
                        .disabled(status.token?.refreshToken == nil)
                    Button("Sign Out") { workspace.perform(.signOut, profile: status.id) }
                        .disabled(status.token == nil)
                }
                .controlSize(.small)
                .disabled(workspace.authBusy.contains(status.id) || status.state == .misconfigured)
            }
        }
        .padding(.vertical, 6)
    }

    private var stateText: String {
        switch status.state {
        case .valid: "signed in"
        case .expired: status.token?.refreshToken != nil ? "expired · refreshes on use" : "expired"
        case .signedOut: status.config.acquireAutomatically ? "signs in on first use" : "signed out"
        case .mock: "mock"
        case .misconfigured: "check configuration"
        }
    }

    private var icon: String {
        switch status.state {
        case .valid: "checkmark.seal.fill"
        case .expired: "clock.badge.exclamationmark"
        case .signedOut: "person.crop.circle.badge.questionmark"
        case .mock: "theatermasks"
        case .misconfigured: "exclamationmark.triangle.fill"
        }
    }

    private var color: Color {
        switch status.state {
        case .valid: Theme.statusColor(200)
        case .expired, .misconfigured: .orange
        case .signedOut, .mock: .secondary
        }
    }
}

private struct DeviceCodeSheet: View {
    @Environment(Workspace.self) private var workspace
    let profile: String
    let device: DeviceAuthorization

    var body: some View {
        VStack(spacing: 14) {
            Text("Sign in to \(profile)").font(.headline)
            Text("Open the page below on any device and enter this code:").foregroundStyle(.secondary)
            Text(device.userCode)
                .font(.system(size: 30, weight: .bold, design: .monospaced))
                .textSelection(.enabled)
            Text(device.verificationURI.absoluteString).font(.callout.monospaced()).textSelection(.enabled)
            HStack {
                Button("Copy Code") {
                    Platform.copy(device.userCode)
                }
                Button("Open Page") { Platform.open(device.verificationURIComplete ?? device.verificationURI) }
                    .buttonStyle(.glassProminent)
            }
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Waiting for approval…").font(.caption).foregroundStyle(.secondary)
            }
            Button("Cancel") {
                workspace.perform(.signOut, profile: profile)
                workspace.deviceCode = nil
            }
            .linkButtonStyle()
        }
        .padding(24)
        .onMac { $0.frame(width: 380) }
        .navigationTitle("Sign In")
    }
}

/// A profile's Redirect URI, edited in place and written to `http-client.env.json`.
private struct ProfileRedirectURI: View {
    @Environment(Workspace.self) private var workspace
    let status: AuthProfileStatus
    @State private var text = ""

    private var saved: String { status.config.effectiveRedirectURL.absoluteString }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            RedirectURIField(text: $text, onSubmit: save)
            if text != saved {
                Button("Save", action: save)
                    .controlSize(.small)
                    .disabled(RedirectURIChoice.problem(with: text, anyPort: RedirectURIField.isAnyPort(text)) != nil)
            }
        }
        .onAppear { text = saved }
        .onChange(of: saved) { _, s in text = s }
    }

    private func save() {
        guard RedirectURIChoice.problem(with: text, anyPort: RedirectURIField.isAnyPort(text)) == nil else { return }
        workspace.setRedirectURI(text.trimmingCharacters(in: .whitespaces), profile: status.id)
    }
}

/// "Redirect URI" with Copy, "Any free port" and validation. The URI is sent as `redirect_uri`
/// exactly as written; Teapot listens on its host and port.
struct RedirectURIField: View {
    @Binding var text: String
    var onSubmit: () -> Void = {}

    static func isAnyPort(_ text: String) -> Bool {
        URL(string: text.trimmingCharacters(in: .whitespaces)).map { RedirectURIChoice.kind(of: $0) == .loopback(port: nil) } ?? false
    }

    var body: some View {
        let anyPort = Self.isAnyPort(text)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField("Redirect URI", text: $text, prompt: Text(RedirectURIChoice.standard.absoluteString))
                    .codeInput(ascii: true)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit(onSubmit)
                Button("Copy", systemImage: "doc.on.doc") { Platform.copy(text) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Copy the redirect URI to register it at the provider")
            }
            Toggle("Any free port", isOn: Binding(
                get: { anyPort },
                set: { on in
                    guard let url = URL(string: text.trimmingCharacters(in: .whitespaces)),
                          case .loopback = RedirectURIChoice.kind(of: url) else { return }
                    text = RedirectURIChoice.withPort(url, port: on ? nil : RedirectURIChoice.standardPort).absoluteString
                }
            ))
            .font(.caption)
            .help("RFC 8252: listen on any free loopback port (for providers such as Keycloak that ignore the port of 127.0.0.1)")
            if let problem = RedirectURIChoice.problem(with: text, anyPort: anyPort) {
                Text(problem).font(.caption).foregroundStyle(.red)
            }
        }
    }
}
