import SwiftUI
import AuthenticationServices
import Foundation
import TeapotCore

/// Variables, Keychain secrets and auth profiles of the opened folder (M4).
extension Workspace {
    // MARK: Redaction

    /// Masks Keychain / private values of the selected environment and tokens obtained this session.
    var redactor: Redactor {
        var r = Redactor(secrets: envStore.secretValues(for: selectedEnvironment, secrets: secrets))
        r.add(obtainedTokens)
        // Cookie values of the jar are masked too (Settings ▸ "Mask cookie values").
        if UserDefaults.standard.object(forKey: "maskCookieValues") as? Bool ?? true, let jar = currentCookieJar {
            r.add(jar.all().map(\.value))
        }
        return r
    }

    func copyCurrentRequestAsCurl(includeSecrets: Bool) {
        guard let req = currentRequest, let file = selectedFile else { return }
        let builder = RequestBuilder(resolver: resolver, baseDirectory: file.url.deletingLastPathComponent())
        guard let prepared = try? builder.build(req) else { return }
        Platform.copy(prepared.curlCommand(redactor: redactor, includeSecrets: includeSecrets))
    }

    // MARK: Catalog

    func variableCatalog(environment: String?) -> VariableCatalog {
        VariableCatalog.build(
            environment: environment, store: envStore(for: environment), secrets: secrets,
            fileVariables: selectedFile?.parsed.variables ?? [:], fileName: selectedFile?.name,
            globals: globals.variables
        )
    }

    /// The Data tab's variables table for `request` (selected environment, the file's folders).
    func variableUsage(of request: HTTPRequestDefinition, in file: HTTPFileDocument) -> [RequestVariableUsage] {
        let catalog = VariableCatalog.build(
            environment: selectedEnvironment, store: envStore(for: selectedEnvironment), secrets: secrets,
            fileVariables: file.parsed.variables, fileName: file.name, globals: globals.variables
        )
        return RequestVariableUsage.usage(of: request, in: file.parsed, fileText: file.text, catalog: catalog)
    }

    /// `{{names}}` of the current `.http` file that nothing defines.
    var unresolvedInCurrentFile: [String] {
        guard let file = selectedFile else { return [] }
        return VariableCatalog.unresolved(in: file.text, resolver: resolver)
    }

    // MARK: Editing

    /// Edits the env files `env` belongs to for the selected file: the directory it is defined
    /// in, else the nearest directory with an env file, else the file's own directory (new files).
    func mutateEnvironments(env: String?, _ change: (inout EnvironmentStore) throws -> Void) {
        var store = envStore(for: env)
        do {
            try change(&store)
            try envScopes.save(store)
            rebuildEnvChain()
            variablesError = nil
        } catch {
            variablesError = String(describing: error)
        }
        refreshEnvironmentValues()
        configureAuth()
    }

    func updateVariable(_ name: String, env: String, value: String) {
        mutateEnvironments(env: env) { try $0.update(value, name: name, env: env, secrets: secrets) }
    }

    func addVariable(_ name: String, env: String, value: String, location: EnvironmentStore.Location) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        mutateEnvironments(env: env) { try $0.set(value, name: n, env: env, location: location, secrets: secrets) }
    }

    func removeVariable(_ name: String, env: String) {
        mutateEnvironments(env: env) { try $0.remove(name, env: env, secrets: secrets) }
    }

    func moveToKeychain(_ name: String, env: String, synchronizable: Bool) {
        mutateEnvironments(env: env) { try $0.moveToKeychain(name, env: env, synchronizable: synchronizable, secrets: secrets) }
    }

    func moveToPrivateFile(_ name: String, env: String) {
        mutateEnvironments(env: env) { try $0.moveToPrivateFile(name, env: env, secrets: secrets) }
    }

    /// Migration helper: every plain value of `http-client.private.env.json` → Keychain.
    func moveAllPrivateValuesToKeychain() {
        for var store in envChain.stores where !store.privatePlainValues.isEmpty {
            do {
                for item in store.privatePlainValues {
                    try store.moveToKeychain(item.name, env: item.env, secrets: secrets)
                }
                try envScopes.save(store)
            } catch {
                variablesError = String(describing: error)
            }
        }
        rebuildEnvChain()
        configureAuth()
    }

    func addEnvironment(_ name: String) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, n != EnvironmentSet.sharedKey else { return }
        mutateEnvironments(env: nil) { $0.addEnvironment(n) }
    }

    func clearGlobal(_ name: String) {
        globals.clear(name)
        globals.save()
        // Globals are not observable; nudge views.
        obtainedTokens = obtainedTokens
    }

    /// Demo mode: Keychain references get fictional in-memory values.
    func seedDemoSecretsIfNeeded() {
        guard let demo = secrets as? InMemorySecretStore else { return }
        for store in envChain.stores {
          for doc in store.documents {
            for env in [EnvironmentSet.sharedKey] + doc.environmentNames {
                for (name, entry) in doc.entries(in: env) {
                    guard case .secret = entry else { continue }
                    let account = store.account(env: env, name: name)
                    if (try? demo.read(account: account)) == nil {
                        try? demo.write("demo-\(name)-7f3a9c41e2b8", account: account, synchronizable: false)
                    }
                }
            }
          }
        }
    }

    // MARK: Auth profiles

    /// Parses `Security.Auth` of the selected environment and hands it to the auth manager.
    func configureAuth() {
        let env = selectedEnvironment
        let resolver = self.resolver
        let configs = envStore.authConfigurations(for: env).map { entry in
            AuthConfig.parse(id: entry.id, json: entry.json) { resolver.resolve($0).text }
        }
        let cache = TokenCache(store: secrets, prefix: "\(envStore.workspaceID)/\(env ?? EnvironmentSet.sharedKey)")
        let manager = authManager
        Task {
            await manager.configure(configs, cache: cache)
            await refreshAuthStatuses()
        }
    }

    func refreshAuthStatuses() async {
        authStatuses = await authManager.statuses()
    }

    enum AuthAction { case signIn, refresh, signOut }

    func perform(_ action: AuthAction, profile: String) {
        authBusy.insert(profile)
        authErrors[profile] = nil
        let manager = authManager
        Task {
            do {
                switch action {
                case .signIn: try await manager.signIn(profile)
                case .refresh: try await manager.refresh(profile)
                case .signOut: try await manager.signOut(profile)
                }
            } catch OAuthError.cancelled {
                // The user closed the sign-in sheet.
            } catch is CancellationError {
            } catch {
                authErrors[profile] = String(describing: error)
            }
            authBusy.remove(profile)
            await refreshAuthStatuses()
        }
    }

    var authProfileIDs: [String] { envStore.authConfigurations(for: selectedEnvironment).map(\.id) }

    /// Creates a `Security.Auth` profile in `http-client.env.json` from an OpenAPI
    /// `oauth2` / `openIdConnect` scheme and returns its id.
    @discardableResult
    func createAuthProfile(from scheme: OpenAPISecurityScheme, collection: APICollection) -> String? {
        guard let env = selectedEnvironment else {
            variablesError = "Select an environment first — auth profiles live in an environment."
            return nil
        }
        let id = scheme.name
        var pairs: [(String, OrderedJSON)] = [("Type", .string("OAuth2"))]
        switch scheme.kind {
        case .oauth2(let flows):
            let flow = flows.first { $0.kind == "authorizationCode" } ?? flows.first { $0.kind == "clientCredentials" }
                ?? flows.first { $0.kind == "password" } ?? flows.first
            let grant: String = switch flow?.kind {
            case "clientCredentials": "Client Credentials"
            case "password": "Password"
            default: "Authorization Code"
            }
            pairs.append(("Grant Type", .string(grant)))
            if let a = flow?.authorizationURL { pairs.append(("Auth URL", .string(a))) }
            if let t = flow?.tokenURL { pairs.append(("Token URL", .string(t))) }
            if let scopes = flow?.scopes.map(\.key), !scopes.isEmpty { pairs.append(("Scope", .string(scopes.joined(separator: " ")))) }
            if grant == "Authorization Code" {
                pairs.append(("Redirect URL", .string(AuthConfig.defaultRedirectURL.absoluteString)))
                pairs.append(("PKCE", .bool(true)))
            }
            if grant == "Password" {
                pairs.append(("Username", .string("{{username}}")))
                pairs.append(("Password", .string("{{password}}")))
            }
            pairs.append(("Client ID", .string("{{clientId}}")))
            if grant == "Client Credentials" { pairs.append(("Client Secret", .string("{{clientSecret}}"))) }
        case .openIdConnect(let url):
            pairs += [
                ("Grant Type", .string("Authorization Code")),
                ("Discovery URL", .string(url)),
                ("Client ID", .string("{{clientId}}")),
                ("Scope", .string("openid profile")),
                ("Redirect URL", .string(AuthConfig.defaultRedirectURL.absoluteString)),
                ("PKCE", .bool(true)),
            ]
        default:
            return nil
        }
        mutateEnvironments(env: env) { store in
            var doc = store.publicDocument ?? EnvironmentDocument(kind: .publicFile)
            doc.setAuthEntry(.object(pairs), id: id, in: env)
            store.publicDocument = doc
        }
        updateSettings(for: collection) { $0.authProfile = id }
        return id
    }
}

// MARK: - Interactive sign-in

/// Presents `ASWebAuthenticationSession` for authorization-code sign-in.
@MainActor
final class WebAuthAgent: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            #if os(macOS)
            NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible } ?? NSWindow()
            #else
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first.map { UIWindow(windowScene: $0) } ?? UIWindow()
            #endif
        }
    }

    /// Custom-scheme redirects complete the session; loopback redirects never match the
    /// placeholder scheme, so the session stays open until `cancel()`.
    func start(url: URL, redirectURL: URL) async throws -> URL? {
        let scheme = redirectURL.scheme?.lowercased() ?? ""
        let callback: ASWebAuthenticationSession.Callback = ["http", "https"].contains(scheme)
            ? .customScheme("dev.sagan.teapot.loopback")
            : .customScheme(scheme)
        return try await withCheckedThrowingContinuation { cont in
            let s = ASWebAuthenticationSession(url: url, callback: callback) { callbackURL, error in
                if let callbackURL {
                    cont.resume(returning: callbackURL)
                } else if let e = error as? ASWebAuthenticationSessionError, e.code == .canceledLogin {
                    cont.resume(throwing: OAuthError.cancelled)
                } else {
                    cont.resume(throwing: error ?? OAuthError.cancelled)
                }
            }
            s.presentationContextProvider = self
            // Share cookies with Safari so an existing IdP session can be reused.
            s.prefersEphemeralWebBrowserSession = false
            session = s
            if !s.start() {
                cont.resume(throwing: OAuthError.unsupported("Could not start the sign-in session"))
            }
        }
    }

    func cancel() {
        session?.cancel()
        session = nil
    }
}

/// Bridges `AuthManager` (actor) to the main-actor UI.
struct AppAuthUserAgent: AuthUserAgent {
    let agent: WebAuthAgent
    weak var workspace: Workspace?

    func authorize(url: URL, redirectURL: URL) async throws -> URL? {
        try await withTaskCancellationHandler {
            try await agent.start(url: url, redirectURL: redirectURL)
        } onCancel: {
            Task { @MainActor in agent.cancel() }
        }
    }

    func dismiss() async {
        await agent.cancel()
    }

    func showDeviceCode(_ device: DeviceAuthorization, profile: String) async {
        await MainActor.run {
            workspace?.deviceCode = (profile, device)
            let config = workspace?.authStatuses.first { $0.id == profile }?.config
            if config?.openCompleteURI == true, let complete = device.verificationURIComplete {
                Platform.open(complete)
            }
        }
    }

    func deviceFlowFinished(profile: String) async {
        await MainActor.run {
            if workspace?.deviceCode?.profile == profile { workspace?.deviceCode = nil }
        }
    }
}
