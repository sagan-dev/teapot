import SwiftUI
import TeapotCore

/// `Security.Auth` profiles of the selected environment with token status and actions.
struct AuthProfilesView: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auth Profiles").font(.title3.weight(.semibold))
                    Text("Security.Auth in http-client.env.json · \(workspace.selectedEnvironment ?? "no environment") · used as {{$auth.token(\"id\")}}")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                EnvironmentPicker()
            }
            .padding(16)
            Divider()
            if workspace.authStatuses.isEmpty {
                ContentUnavailableView {
                    Label("No auth profiles", systemImage: "person.badge.key")
                } description: {
                    Text("Add a \"Security\": {\"Auth\": {…}} section to an environment in http-client.env.json, or create one from an OpenAPI oauth2 / openIdConnect scheme in the collection's Auth tab.")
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
            Text("Authorization Code sign-in opens a secure browser sheet. Register the redirect URL \(AuthConfig.defaultRedirectURL.absoluteString) (default) or a custom scheme such as dev.sagan.teapot:/oauth/callback with your identity provider. Tokens are cached in the Keychain.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 640, minHeight: 420)
        .task {
            while !Task.isCancelled {
                await workspace.refreshAuthStatuses()
                try? await Task.sleep(for: .seconds(15))
            }
        }
        .sheet(isPresented: Binding(get: { workspace.deviceCode != nil }, set: { if !$0 { workspace.deviceCode = nil } })) {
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
                    if let exp = t.expiresAt {
                        Text("Valid until \(exp.formatted(date: .omitted, time: .standard)) · \(JWT.relative(exp))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let scope = t.scope { Text("Scopes: \(scope)").font(.caption).foregroundStyle(.secondary) }
                    Text([t.refreshToken != nil ? "refresh token" : nil, t.idToken != nil ? "ID token" : nil].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.tertiary)
                }
                if status.config.grantType == .authorizationCode {
                    Text("Redirect: \(status.config.effectiveRedirectURL.absoluteString)").font(.caption).foregroundStyle(.tertiary).textSelection(.enabled)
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
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(device.userCode, forType: .string)
                }
                Button("Open Page") { NSWorkspace.shared.open(device.verificationURIComplete ?? device.verificationURI) }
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
            .buttonStyle(.link)
        }
        .padding(24)
        .frame(width: 380)
    }
}
