import AuthenticationServices
import SwiftUI
import TeapotCore

/// OpenID Connect session handling: proactive refresh, "Session expired" banner, sign-out at
/// the identity provider, account names.
extension Workspace {
    /// Seconds before expiry a token is refreshed silently (a 300 s Keycloak token: at 270 s).
    static let refreshLead: TimeInterval = 30

    /// Refreshes the token that expires next ~30 s ahead, then waits for the following one.
    func scheduleProactiveRefresh() {
        proactiveRefreshTask?.cancel()
        let manager = authManager
        proactiveRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let due = await manager.nextRefreshDate(lead: Self.refreshLead) else { return }
                let wait = due.timeIntervalSinceNow
                if wait > 0 { try? await Task.sleep(for: .seconds(min(wait, 600))) }
                if Task.isCancelled { return }
                if due.timeIntervalSinceNow > 1 { continue }
                let failures = await manager.refreshExpiring(within: Self.refreshLead + 1)
                await MainActor.run { self?.noteRefreshFailures(failures) }
                await self?.refreshAuthStatuses()
                if !failures.isEmpty {
                    // Do not retry in a loop; the banner offers Sign In.
                    try? await Task.sleep(for: .seconds(60))
                }
            }
        }
    }

    /// Before Run All: refresh tokens of the profiles the file uses that would expire during the
    /// run (estimated generously), so a long run does not cross the expiry half-way.
    func refreshTokensBeforeRun(text: String, requestCount: Int) async {
        let ids = Array(Set(AuthCall.calls(in: text).map(\.id)))
        guard !ids.isEmpty else { return }
        let window = Self.refreshLead + Double(requestCount) * 2
        let failures = await authManager.refreshExpiring(within: window, ids: ids)
        noteRefreshFailures(failures)
    }

    func noteRefreshFailures(_ failures: [String: String]) {
        guard let (profile, error) = failures.sorted(by: { $0.key < $1.key }).first else { return }
        authErrors[profile] = error
        expiredSession = profile
    }

    /// Opens the IdP's end-session page in the sign-in sheet; it closes on the post-logout
    /// redirect (`dev.sagan.teapot:/oauth/logout`) or when the user closes it.
    func endIdentityProviderSession(_ url: URL, profile: String) async {
        let config = authStatuses.first { $0.id == profile }?.config
        let redirect = config?.postLogoutRedirectURL ?? RedirectURIChoice.postLogout
        _ = try? await authAgent.start(url: url, redirectURL: redirect, ephemeral: config?.ephemeralSession ?? false)
    }

    /// "Signed in as earl.grey" for a profile with a token.
    func accountName(_ status: AuthProfileStatus) -> String? {
        guard let t = status.token else { return nil }
        return TokenIdentity.displayName(of: t.idToken) ?? TokenIdentity.displayName(of: t.accessToken)
    }

    /// Profiles worth showing in the toolbar's environment menu (not mocks).
    var accountStatuses: [AuthProfileStatus] { authStatuses.filter { $0.state != .mock } }
}

/// "Session expired – Sign in again" (non-blocking, top of the window).
struct SessionExpiredBanner: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        if let profile = workspace.expiredSession {
            HStack(spacing: 10) {
                Image(systemName: "person.badge.clock.fill").foregroundStyle(.orange)
                Text("Session expired – \(profile)").lineLimit(1)
                Button("Sign In Again") {
                    workspace.expiredSession = nil
                    workspace.perform(.signIn, profile: profile)
                }
                .fontWeight(.semibold)
                Button {
                    workspace.expiredSession = nil
                } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss")
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: .capsule)
            .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

/// Signed-in accounts in the toolbar's environment menu.
struct AccountMenuItems: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        let statuses = workspace.accountStatuses
        if !statuses.isEmpty {
            Section("Sign-In") {
                ForEach(statuses) { status in
                    if status.token != nil {
                        Menu {
                            if let exp = status.token?.expiresAt {
                                Text("Token valid until \(exp.formatted(date: .omitted, time: .shortened))")
                            }
                            Button("Refresh Token") { workspace.perform(.refresh, profile: status.id) }
                                .disabled(status.token?.refreshToken == nil)
                            Button("Sign Out") { workspace.perform(.signOut, profile: status.id) }
                        } label: {
                            Text(workspace.accountName(status).map { "\(status.id): signed in as \($0)" } ?? "\(status.id): signed in")
                        }
                    } else {
                        Button("Sign In to \(status.id)…") { workspace.perform(.signIn, profile: status.id) }
                            .disabled(status.state == .misconfigured)
                    }
                }
            }
        }
    }
}
