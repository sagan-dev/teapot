import SwiftUI
import AuthenticationServices
import Foundation
import TeapotCore

/// Variables, Keychain secrets and auth profiles of the opened folder (M4).
extension Workspace {
    // MARK: Redaction

    /// Masks Keychain / private values of the selected environment and tokens obtained this session.
    var redactor: Redactor {
        var r = Redactor(secrets: envChain.secretValues(for: selectedEnvironment, secrets: secrets))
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

    /// Every variable of the current collection in `environment`: the file's `@variables`, the
    /// env files of the collection and its parents, `client.global`.
    func variableCatalog(environment: String?, file: HTTPFileDocument? = nil) -> VariableCatalog {
        // The selected file's `@variables` count only while its folder is the collection shown.
        let file = file ?? selectedFile.flatMap { envScopes.chainDirectories(for: $0.url).first == envScopeFolder ? $0 : nil }
        return VariableCatalog.build(
            environment: environment, chain: envChain, secrets: secrets,
            fileVariables: file?.parsed.variables ?? [:], fileName: file?.name,
            globals: globals.variables
        )
    }

    /// The Data tab's variables table for `request` (selected environment, the file's folders).
    func variableUsage(of request: HTTPRequestDefinition, in file: HTTPFileDocument) -> [RequestVariableUsage] {
        RequestVariableUsage.usage(of: request, in: file.parsed, fileText: file.text,
                                   catalog: variableCatalog(environment: selectedEnvironment, file: file))
    }

    // MARK: Collections

    /// Folders of the current collection, nearest first ("" = the opened folder): where a
    /// collection variable can go.
    var collectionFolders: [String] { envChain.folders.isEmpty ? [""] : envChain.folders }

    /// "Collection “payments”", or "All folders" for the opened folder.
    func collectionTitle(_ folder: String) -> String {
        folder.isEmpty ? "All folders" : "Collection “\((folder as NSString).lastPathComponent)”"
    }

    /// Where a candidate comes from, for scope columns: the environment, the collection, …
    func scopeTitle(_ c: VariableCatalog.Candidate) -> String {
        guard c.isCollectionVariable, let folder = c.folder else { return c.scope }
        return collectionTitle(folder)
    }

    /// `api/http-client.env.json` · dev: the env file of a candidate.
    func envFileDescription(_ c: VariableCatalog.Candidate) -> String {
        let file = c.source == .publicEnv ? EnvironmentSet.publicFileName : EnvironmentSet.privateFileName
        let dir = c.folder ?? ""
        let path = dir.isEmpty ? file : "\(dir)/\(file)"
        let scope = c.isCollectionVariable ? "$shared · \(collectionTitle(dir))" : c.scope
        return c.source == .keychain ? "Keychain · \(dir.isEmpty ? "" : dir + " · ")\(scope)" : "\(path) · \(scope)"
    }

    /// `{{names}}` of the current `.http` file that nothing defines.
    var unresolvedInCurrentFile: [String] {
        guard let file = selectedFile else { return [] }
        return VariableCatalog.unresolved(in: file.text, resolver: resolver)
    }

    // MARK: Editing

    /// Edits the env files of `folder` (a collection), else the ones `env` belongs to for the
    /// current collection: the directory it is defined in, else the nearest directory with an env
    /// file, else the collection's own directory (new files).
    func mutateEnvironments(env: String?, folder: String? = nil, _ change: (inout EnvironmentStore) throws -> Void) {
        var store = folder.map { envScopes.store(at: $0) } ?? envStore(for: env)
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

    func updateVariable(_ name: String, env: String, folder: String? = nil, value: String) {
        mutateEnvironments(env: env, folder: folder) { try $0.update(value, name: name, env: env, secrets: secrets) }
    }

    /// `folder`: a collection variable (`env` = `$shared`) of that folder.
    func addVariable(_ name: String, env: String, folder: String? = nil, value: String, location: EnvironmentStore.Location) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        mutateEnvironments(env: env, folder: folder) { try $0.set(value, name: n, env: env, location: location, secrets: secrets) }
    }

    func removeVariable(_ name: String, env: String, folder: String? = nil) {
        mutateEnvironments(env: env, folder: folder) { try $0.remove(name, env: env, secrets: secrets) }
    }

    func moveToKeychain(_ name: String, env: String, folder: String? = nil, synchronizable: Bool) {
        mutateEnvironments(env: env, folder: folder) { try $0.moveToKeychain(name, env: env, synchronizable: synchronizable, secrets: secrets) }
    }

    func moveToPrivateFile(_ name: String, env: String, folder: String? = nil) {
        mutateEnvironments(env: env, folder: folder) { try $0.moveToPrivateFile(name, env: env, secrets: secrets) }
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
            scheduleProactiveRefresh()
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
                case .signOut:
                    // OpenID Connect: end the IdP session too (end_session_endpoint), then forget the token.
                    let endSession = await manager.endSessionURL(profile)
                    try await manager.signOut(profile)
                    if let endSession { await endIdentityProviderSession(endSession, profile: profile) }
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

    /// Writes a `Security.Auth` profile into the public env file of the selected environment's
    /// scope (minimal diff; nothing secret: secrets stay `{{variables}}`).
    func writeAuthProfile(_ entry: OrderedJSON, id: String, env: String) {
        mutateEnvironments(env: env) { store in
            var doc = store.publicDocument ?? EnvironmentDocument(kind: .publicFile)
            doc.setAuthEntry(entry, id: id, in: env)
            store.publicDocument = doc
        }
    }

    /// Sets a profile's `Redirect URL` in the env file that defines the profile (the public one
    /// unless only the private file has it); other keys are left alone.
    func setRedirectURI(_ uri: String, profile id: String) {
        guard let env = selectedEnvironment else { return }
        mutateEnvironments(env: env) { store in
            let inPrivate = store.privateDocument?.authEntries(in: env).contains { $0.0 == id } == true
                && store.publicDocument?.authEntries(in: env).contains { $0.0 == id } != true
            var doc = (inPrivate ? store.privateDocument : store.publicDocument) ?? EnvironmentDocument(kind: .publicFile)
            guard var entry = doc.authEntries(in: env).first(where: { $0.0 == id })?.1 else { return }
            entry["Redirect URL"] = .string(uri)
            doc.setAuthEntry(entry, id: id, in: env)
            if inPrivate { store.privateDocument = doc } else { store.publicDocument = doc }
        }
    }

    /// Creates a `Security.Auth` profile from an OpenAPI `oauth2` / `openIdConnect` scheme (named
    /// after the scheme key) and makes it the collection's profile. Discovery narrows the scopes to
    /// what the provider supports. Returns the profile id.
    @discardableResult
    func createAuthProfile(from scheme: OpenAPISecurityScheme, collection: APICollection, clientID: String? = nil) -> String? {
        guard let env = selectedEnvironment else {
            variablesError = "Select an environment first — auth profiles live in an environment."
            return nil
        }
        let document = collection.document
        let required = document.map { AuthProfileDerivation.requiredScopes(of: scheme.name, in: $0) } ?? []
        let suggestion = AuthProfileDerivation.suggestion(for: scheme, requiredScopes: required)
        guard var entry = suggestion.entry else {
            variablesError = suggestion.note ?? "\(scheme.summary) needs no auth profile"
            return nil
        }
        if let clientID, !clientID.isEmpty, case .object(var pairs) = entry,
           let i = pairs.firstIndex(where: { $0.0 == "Client ID" }) {
            pairs[i].1 = .string(clientID)
            entry = .object(pairs)
        }
        let id = suggestion.id
        writeAuthProfile(entry, id: id, env: env)
        updateSettings(for: collection) { $0.authProfile = id }
        if case .openIDConnect(let url) = suggestion.kind, let discoveryURL = URL(string: url) {
            narrowScopes(of: id, env: env, discoveryURL: discoveryURL)
        }
        return id
    }

    /// `openIdConnect`: keep only scopes listed in `scopes_supported` (when discovery lists any).
    private func narrowScopes(of id: String, env: String, discoveryURL: URL) {
        Task {
            guard let discovery = try? await OAuthClient().discover(discoveryURL),
                  let entry = envStore.authConfigurations(for: env).first(where: { $0.id == id })?.json,
                  case .object(var pairs) = entry, let i = pairs.firstIndex(where: { $0.0 == "Scope" }),
                  let scope = pairs[i].1.stringValue else { return }
            let wanted = scope.split(separator: " ").map(String.init)
            let kept = OIDCProfileDraft.supportedScopes(wanted, discovery: discovery)
            guard kept != wanted, !kept.isEmpty else { return }
            pairs[i].1 = .string(kept.joined(separator: " "))
            writeAuthProfile(.object(pairs), id: id, env: env)
        }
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
    func start(url: URL, redirectURL: URL, ephemeral: Bool = false) async throws -> URL? {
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
            // Shared cookies by default so an existing IdP session is reused; a profile can ask
            // for a private session ("Ephemeral Session": true).
            s.prefersEphemeralWebBrowserSession = ephemeral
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
        try await authorize(url: url, redirectURL: redirectURL, ephemeral: false)
    }

    func authorize(url: URL, redirectURL: URL, ephemeral: Bool) async throws -> URL? {
        try await withTaskCancellationHandler {
            try await agent.start(url: url, redirectURL: redirectURL, ephemeral: ephemeral)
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

extension Workspace {
    /// Completion after `run ` and `import `: request names of the file and its imports, and the
    /// other `.http` files of the folder, relative to the edited file.
    func runCompletion(text: String, offset: Int, file: HTTPFileDocument) -> EditorCompletion? {
        let dir = file.url.deletingLastPathComponent().standardizedFileURL
        let parsed = HTTPFileParser().parse(text)
        let imported = parsed.imports.compactMap { path in
            let url = URL(fileURLWithPath: path, relativeTo: dir).standardizedFileURL
            return files.first { $0.url.standardizedFileURL == url }?.parsed
        }
        let paths = files.filter { $0.url != file.url }.map { Self.relativePath(of: $0.url, from: dir) }.sorted()
        guard let result = RunCompletion.complete(text: text, offset: offset,
                                                  names: RunDirective.runnableNames(in: parsed, imported: imported), files: paths) else { return nil }
        return EditorCompletion(items: result.items, replaceRange: result.replaceRange)
    }

    /// `./x.http`, `./api/x.http`, `../x.http` from a directory.
    static func relativePath(of url: URL, from dir: URL) -> String {
        let target = url.standardizedFileURL.pathComponents
        let base = dir.standardizedFileURL.pathComponents
        var common = 0
        while common < min(target.count - 1, base.count), target[common] == base[common] { common += 1 }
        let up = Array(repeating: "..", count: base.count - common)
        let rest = target[common...]
        return up.isEmpty ? "./" + rest.joined(separator: "/") : (up + rest).joined(separator: "/")
    }
}
