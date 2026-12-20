import Foundation

/// Presents the interactive parts of OAuth flows (implemented by the app with
/// `ASWebAuthenticationSession`; tests use a scripted agent).
public protocol AuthUserAgent: Sendable {
    /// Shows the authorization page. For a custom-scheme redirect it returns the callback URL;
    /// for a loopback redirect it may return `nil` (the local listener receives the redirect)
    /// and is dismissed with `dismiss()`.
    func authorize(url: URL, redirectURL: URL) async throws -> URL?
    /// `ephemeral`: a private browser session (no shared cookies), per profile.
    func authorize(url: URL, redirectURL: URL, ephemeral: Bool) async throws -> URL?
    func dismiss() async
    /// Device flow: show the user code and the verification page.
    func showDeviceCode(_ device: DeviceAuthorization, profile: String) async
    func deviceFlowFinished(profile: String) async
}

extension AuthUserAgent {
    public func authorize(url: URL, redirectURL: URL, ephemeral: Bool) async throws -> URL? {
        try await authorize(url: url, redirectURL: redirectURL)
    }
}

/// Resolves `{{$auth.token("id")}}` / `{{$auth.idToken("id")}}` before a request is built.
public protocol AuthTokenProviding: Sendable {
    func value(for call: AuthCall) async throws -> String
}

/// OAuth tokens per auth profile, cached in a `SecretStore` (the Keychain in the app)
/// under `<workspace>/<env>/$auth/<id>`.
public struct TokenCache: Sendable {
    public var store: SecretStore
    /// `<workspace id>/<environment>`.
    public var prefix: String

    public init(store: SecretStore, prefix: String) {
        self.store = store
        self.prefix = prefix
    }

    private struct Entry: Codable {
        var fingerprint: String
        var token: OAuthToken
    }

    func account(_ id: String) -> String { "\(prefix)/$auth/\(id)" }

    /// The cached token, unless the configuration changed since it was obtained.
    public func load(_ id: String, fingerprint: String) -> OAuthToken? {
        guard let text = try? store.read(account: account(id)),
              let entry = try? JSONDecoder.iso.decode(Entry.self, from: Data(text.utf8)),
              entry.fingerprint == fingerprint else { return nil }
        return entry.token
    }

    public func save(_ token: OAuthToken, id: String, fingerprint: String) throws {
        let data = try JSONEncoder.iso.encode(Entry(fingerprint: fingerprint, token: token))
        try store.write(String(decoding: data, as: UTF8.self), account: account(id), synchronizable: false)
    }

    public func remove(_ id: String) throws { try store.delete(account: account(id)) }
}

extension JSONEncoder {
    static var iso: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        e.outputFormatting = [.sortedKeys]
        return e
    }
}

extension JSONDecoder {
    static var iso: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }
}

/// Status of one auth profile (Auth profiles UI).
public struct AuthProfileStatus: Hashable, Sendable, Identifiable {
    public enum State: Hashable, Sendable { case signedOut, valid, expired, mock, misconfigured }
    public var id: String
    public var config: AuthConfig
    public var state: State
    public var token: OAuthToken?
    public var lastError: String?
}

/// Acquires, refreshes and caches tokens for the `Security.Auth` profiles of the
/// selected environment. Concurrent requests for the same profile share one flow.
public actor AuthManager: AuthTokenProviding {
    nonisolated public let client: OAuthClient
    private var configs: [String: AuthConfig] = [:]
    private var order: [String] = []
    private var cache: TokenCache
    private var userAgent: AuthUserAgent?
    private var inflight: [String: Task<OAuthToken, Error>] = [:]
    private var errors: [String: String] = [:]
    /// Called with every token obtained (the app adds them to its `Redactor`).
    private var onToken: (@Sendable (OAuthToken) -> Void)?
    /// How long a loopback listener waits for the redirect.
    let loopbackTimeout: TimeInterval = 600

    public init(client: OAuthClient = OAuthClient(), cache: TokenCache, userAgent: AuthUserAgent? = nil) {
        self.client = client
        self.cache = cache
        self.userAgent = userAgent
    }

    public func configure(_ configs: [AuthConfig], cache: TokenCache) {
        self.configs = Dictionary(configs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        order = configs.map(\.id)
        if cache.prefix != self.cache.prefix { inflight = [:] }
        self.cache = cache
    }

    public func setUserAgent(_ agent: AuthUserAgent?) { userAgent = agent }
    public func setTokenObserver(_ f: (@Sendable (OAuthToken) -> Void)?) { onToken = f }

    public func config(_ id: String) -> AuthConfig? { configs[id] }

    public func statuses() -> [AuthProfileStatus] {
        order.compactMap { id in
            guard let c = configs[id] else { return nil }
            if c.kind == .mock { return AuthProfileStatus(id: id, config: c, state: .mock, lastError: errors[id]) }
            if !c.issues.isEmpty, c.grantType == nil || c.grantType == .implicit {
                return AuthProfileStatus(id: id, config: c, state: .misconfigured, lastError: c.issues.joined(separator: "; "))
            }
            let t = cache.load(id, fingerprint: c.fingerprint)
            let state: AuthProfileStatus.State = t == nil ? .signedOut : (t!.isExpired(now: client.now(), leeway: 0) ? .expired : .valid)
            return AuthProfileStatus(id: id, config: c, state: state, token: t, lastError: errors[id])
        }
    }

    // MARK: AuthTokenProviding

    public func value(for call: AuthCall) async throws -> String {
        guard let c = configs[call.id] else {
            throw OAuthError.missingConfiguration("no auth configuration \"\(call.id)\" in Security.Auth of the selected environment")
        }
        if c.kind == .mock {
            let v = call.kind == .idToken ? (c.mockIDToken ?? c.mockToken) : (c.mockToken ?? c.mockIDToken)
            guard let v else { throw OAuthError.missingConfiguration("Token") }
            return v
        }
        let token = try await validToken(call.id, interactive: c.acquireAutomatically)
        switch call.kind {
        case .idToken:
            guard let id = token.idToken else { throw OAuthError.invalidResponse("the token response has no id_token (add the openid scope)") }
            return id
        case .token:
            if c.useIDToken, let id = token.idToken { return id }
            return token.accessToken
        }
    }

    // MARK: Actions

    /// A valid token: cached, refreshed, or (when `interactive`) newly acquired.
    public func validToken(_ id: String, interactive: Bool = true) async throws -> OAuthToken {
        guard let c = configs[id] else { throw OAuthError.missingConfiguration("auth configuration \"\(id)\"") }
        if let t = cache.load(id, fingerprint: c.fingerprint), !t.isExpired(now: client.now()) { return t }
        return try await run(id) { [self] in
            if let t = await self.cachedToken(id, c), t.refreshToken != nil {
                do {
                    return try await self.client.refresh(t, config: self.client.resolvingEndpoints(c))
                } catch {
                    // Refresh token expired/revoked: fall back to a full sign-in.
                    if !interactive { throw error }
                }
            }
            guard interactive else { throw OAuthError.notSignedIn(id) }
            return try await self.acquire(c)
        }
    }

    /// Runs the grant again, ignoring the cache ("Sign in" / "Force acquire").
    @discardableResult
    public func signIn(_ id: String) async throws -> OAuthToken {
        guard let c = configs[id] else { throw OAuthError.missingConfiguration("auth configuration \"\(id)\"") }
        inflight[id]?.cancel()
        inflight[id] = nil
        return try await run(id) { try await self.acquire(c) }
    }

    @discardableResult
    public func refresh(_ id: String) async throws -> OAuthToken {
        guard let c = configs[id] else { throw OAuthError.missingConfiguration("auth configuration \"\(id)\"") }
        guard let t = cache.load(id, fingerprint: c.fingerprint), t.refreshToken != nil else {
            return try await signIn(id)
        }
        return try await run(id) { try await self.client.refresh(t, config: self.client.resolvingEndpoints(c)) }
    }

    // MARK: Proactive refresh and sign-out

    /// Profiles whose cached token expires within `seconds` and can be refreshed silently.
    public func expiring(within seconds: TimeInterval, ids: [String]? = nil) -> [String] {
        let now = client.now()
        return (ids ?? Array(configs.keys)).sorted().filter { id in
            guard let c = configs[id], let t = cache.load(id, fingerprint: c.fingerprint), t.refreshToken != nil,
                  let exp = t.expiresAt else { return false }
            return exp.timeIntervalSince(now) <= seconds
        }
    }

    /// Refreshes tokens that expire within `seconds` (before a Run All that would cross the expiry,
    /// and ~30 s ahead for short-lived tokens). Never interactive; returns the failures.
    public func refreshExpiring(within seconds: TimeInterval, ids: [String]? = nil) async -> [String: String] {
        var failures: [String: String] = [:]
        for id in expiring(within: seconds, ids: ids) {
            guard let c = configs[id], let t = cache.load(id, fingerprint: c.fingerprint) else { continue }
            do {
                _ = try await run(id) { try await self.client.refresh(t, config: self.client.resolvingEndpoints(c)) }
            } catch {
                failures[id] = String(describing: error)
            }
        }
        return failures
    }

    /// When the next silent refresh is due (`lead` seconds before the earliest expiry).
    public func nextRefreshDate(lead: TimeInterval = 30) -> Date? {
        configs.values.compactMap { c -> Date? in
            guard let t = cache.load(c.id, fingerprint: c.fingerprint), t.refreshToken != nil, let exp = t.expiresAt else { return nil }
            return exp.addingTimeInterval(-lead)
        }.min()
    }

    /// The OpenID Connect end-session URL for the cached token (configured or from discovery);
    /// nil when the provider has none. Call before `signOut` (it needs the ID token).
    public func endSessionURL(_ id: String) async -> URL? {
        guard let c = configs[id] else { return nil }
        var endpoint = c.endSessionURL
        if endpoint == nil, let d = c.discoveryURL { endpoint = try? await client.discover(d).endSessionEndpoint }
        guard let endpoint else { return nil }
        let token = cache.load(id, fingerprint: c.fingerprint)
        return EndSession.url(endpoint: endpoint, idToken: token?.idToken, clientID: c.clientID, postLogoutRedirect: c.postLogoutRedirectURL)
    }

    public func signOut(_ id: String) throws {
        inflight[id]?.cancel()
        inflight[id] = nil
        errors[id] = nil
        try cache.remove(id)
    }

    private func cachedToken(_ id: String, _ c: AuthConfig) -> OAuthToken? {
        cache.load(id, fingerprint: c.fingerprint)
    }

    private func run(_ id: String, _ body: @escaping @Sendable () async throws -> OAuthToken) async throws -> OAuthToken {
        if let existing = inflight[id] { return try await existing.value }
        let task = Task { try await body() }
        inflight[id] = task
        defer { inflight[id] = nil }
        do {
            let token = try await task.value
            let c = configs[id]
            try cache.save(token, id: id, fingerprint: c?.fingerprint ?? "")
            errors[id] = nil
            onToken?(token)
            return token
        } catch {
            errors[id] = String(describing: error)
            throw error
        }
    }

    private func acquire(_ config: AuthConfig) async throws -> OAuthToken {
        let c = try await client.resolvingEndpoints(config)
        switch c.grantType {
        case .clientCredentials?: return try await client.clientCredentials(c)
        case .password?: return try await client.password(c)
        case .authorizationCode?: return try await authorizationCode(c)
        case .deviceAuthorization?: return try await device(c)
        case .implicit?: throw OAuthError.unsupported("Implicit grant is not supported; use Authorization Code with PKCE")
        case nil: throw OAuthError.missingConfiguration("Grant Type")
        }
    }

    private func authorizationCode(_ c: AuthConfig) async throws -> OAuthToken {
        guard let agent = userAgent else { throw OAuthError.unsupported("Interactive sign-in is not available here") }
        var request = try OAuthClient.authorizationRequest(c)
        let callback: URL
        if LoopbackRedirectServer.isLoopback(request.redirectURL) {
            // Mac, iPad and iPhone: a local listener on the profile's host and port receives the
            // redirect; the browser sheet keeps the app in the foreground meanwhile.
            let server = try LoopbackRedirectServer(redirectURL: request.redirectURL)
            let port = try await server.start()
            defer { server.stop() }
            if request.redirectURL.port == nil {
                // Any free port: the request names the port the listener got.
                var bound = c
                bound.redirectURL = RedirectURIChoice.withPort(request.redirectURL, port: Int(port))
                request = try OAuthClient.authorizationRequest(bound)
            }
            let started = request
            let timeout = loopbackTimeout
            callback = try await withThrowingTaskGroup(of: URL?.self) { group in
                group.addTask { try await server.waitForRedirect(timeout: timeout) }
                group.addTask {
                    // Returns early only if the user closed the sheet.
                    let r = try await agent.authorize(url: started.url, redirectURL: started.redirectURL, ephemeral: c.ephemeralSession)
                    if r == nil { throw OAuthError.cancelled }
                    return r
                }
                while let next = try await group.next() {
                    // Code received: cancelling the sheet's task closes it (not an error).
                    if let url = next { group.cancelAll(); return url }
                }
                throw OAuthError.cancelled
            }
            await agent.dismiss()
        } else {
            guard let url = try await agent.authorize(url: request.url, redirectURL: request.redirectURL, ephemeral: c.ephemeralSession) else {
                throw OAuthError.cancelled
            }
            callback = url
        }
        let code = try request.code(from: callback)
        return try await client.exchangeCode(code, request: request, config: c)
    }

    private func device(_ c: AuthConfig) async throws -> OAuthToken {
        let device = try await client.startDeviceAuthorization(c)
        await userAgent?.showDeviceCode(device, profile: c.id)
        do {
            let t = try await client.pollDeviceToken(device, config: c)
            await userAgent?.deviceFlowFinished(profile: c.id)
            return t
        } catch {
            await userAgent?.deviceFlowFinished(profile: c.id)
            throw error
        }
    }
}
