import Foundation
import Testing
@testable import TeapotCore

/// In-process identity provider on 127.0.0.1: discovery, authorize (302 with code),
/// token endpoint (all grants used by Teapot) and device authorization.
final class MockIdP: @unchecked Sendable {
    private let lock = NSLock()
    private var server: TestServer!
    private(set) var port: UInt16 = 0
    var base: String { "http://127.0.0.1:\(port)" }

    // Behaviour knobs / observations.
    private var _tokenRequests: [[String: String]] = []
    private var _authorizations: [String: String] = [:]   // code → code_challenge
    private var _issued = 0
    var pendingPolls = 2
    var expiresIn = 3600
    var requireBasicAuth = true

    var tokenRequests: [[String: String]] { lock.withLock { _tokenRequests } }

    static func start() async throws -> MockIdP {
        let idp = MockIdP()
        idp.server = try TestServer { [unowned idp] req in idp.handle(req) }
        idp.port = try await idp.server.start()
        return idp
    }

    func stop() { server.stop() }

    static func form(_ body: Data) -> [String: String] {
        var out: [String: String] = [:]
        for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String($0) }
            out[kv[0]] = kv.count > 1 ? kv[1] : ""
        }
        return out
    }

    private func json(_ status: Int, _ text: String) -> TestServer.Response {
        .init(status: status, headers: ["Content-Type": "application/json"], body: Data(text.utf8))
    }

    private func handle(_ req: TestServer.Request) -> TestServer.Response {
        let path = String(req.path.split(separator: "?").first ?? "")
        switch path {
        case "/.well-known/openid-configuration":
            return json(200, #"{"issuer":"\#(base)","authorization_endpoint":"\#(base)/authorize","token_endpoint":"\#(base)/token","device_authorization_endpoint":"\#(base)/device","jwks_uri":"\#(base)/certs"}"#)
        case "/authorize":
            let items = URLComponents(string: req.path)!.queryItems ?? []
            func q(_ n: String) -> String? { items.first { $0.name == n }?.value }
            guard q("response_type") == "code", q("client_id") == "teapot-cli", let redirect = q("redirect_uri"), let state = q("state") else {
                return json(400, #"{"error":"invalid_request"}"#)
            }
            let code = "code-\(UUID().uuidString.prefix(8))"
            lock.withLock { _authorizations[code] = q("code_challenge") ?? "" }
            return .init(status: 302, headers: ["Location": "\(redirect)?code=\(code)&state=\(state)"])
        case "/device":
            return json(200, #"{"device_code":"dev-code-1","user_code":"TEA-POT","verification_uri":"\#(base)/activate","verification_uri_complete":"\#(base)/activate?user_code=TEA-POT","expires_in":600,"interval":1}"#)
        case "/token":
            return token(req)
        default:
            return .init(status: 404)
        }
    }

    private func token(_ req: TestServer.Request) -> TestServer.Response {
        var f = Self.form(req.body)
        if let auth = req.headers["authorization"], auth.hasPrefix("Basic "),
           let decoded = Data(base64Encoded: String(auth.dropFirst(6))).map({ String(decoding: $0, as: UTF8.self) }) {
            let parts = decoded.split(separator: ":", maxSplits: 1).map(String.init)
            f["client_id"] = parts[0]
            f["client_secret"] = parts.count > 1 ? parts[1] : ""
            f["_basic"] = "1"
        }
        lock.withLock { _tokenRequests.append(f) }
        let n = lock.withLock { () -> Int in _issued += 1; return _issued }
        let ok = json(200, #"{"access_token":"at-\#(n)","token_type":"Bearer","expires_in":\#(expiresIn),"refresh_token":"rt-\#(n)","id_token":"id-\#(n)","scope":"brew"}"#)
        switch f["grant_type"] {
        case "client_credentials":
            if requireBasicAuth, f["_basic"] == nil { return json(401, #"{"error":"invalid_client"}"#) }
            guard f["client_secret"] == "kettle-secret" else { return json(401, #"{"error":"invalid_client","error_description":"bad secret"}"#) }
            return ok
        case "password":
            guard f["username"] == "earl.grey", f["password"] == "fictional-pass" else { return json(400, #"{"error":"invalid_grant"}"#) }
            return ok
        case "refresh_token":
            guard f["refresh_token"]?.hasPrefix("rt-") == true else { return json(400, #"{"error":"invalid_grant"}"#) }
            // Refresh responses often omit refresh_token / id_token.
            return json(200, #"{"access_token":"at-\#(n)","token_type":"Bearer","expires_in":\#(expiresIn)}"#)
        case "authorization_code":
            guard let code = f["code"], let challenge = lock.withLock({ _authorizations.removeValue(forKey: code) }) else {
                return json(400, #"{"error":"invalid_grant"}"#)
            }
            if !challenge.isEmpty, PKCEGenerator.challenge(for: f["code_verifier"] ?? "") != challenge {
                return json(400, #"{"error":"invalid_grant","error_description":"PKCE verification failed"}"#)
            }
            return ok
        case "urn:ietf:params:oauth:grant-type:device_code":
            let pending = lock.withLock { () -> Bool in
                if pendingPolls > 0 { pendingPolls -= 1; return true }
                return false
            }
            return pending ? json(400, #"{"error":"authorization_pending"}"#) : ok
        default:
            return json(400, #"{"error":"unsupported_grant_type"}"#)
        }
    }
}

/// Plays the browser: loads the authorize URL (the mock IdP answers with a 302 to the
/// redirect URL) and delivers the redirect — to the loopback listener, or back to the caller.
final class ScriptedBrowser: AuthUserAgent, @unchecked Sendable {
    let lock = NSLock()
    var deviceCodes: [String] = []
    var openedURL: URL?

    func authorize(url: URL, redirectURL: URL) async throws -> URL? {
        lock.withLock { openedURL = url }
        let config = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        let (_, response) = try await session.data(from: url)
        guard let location = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"), let target = URL(string: location) else {
            throw OAuthError.invalidResponse("no redirect")
        }
        if LoopbackRedirectServer.isLoopback(redirectURL) {
            _ = try await URLSession(configuration: .ephemeral).data(from: target)
            // Like ASWebAuthenticationSession: stays open until dismissed.
            try await Task.sleep(for: .seconds(30))
            return nil
        }
        return target
    }

    func dismiss() async {}
    func showDeviceCode(_ device: DeviceAuthorization, profile: String) async { lock.withLock { deviceCodes.append(device.userCode) } }
    func deviceFlowFinished(profile: String) async {}
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var t = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { t } }
    func advance(_ s: TimeInterval) { lock.withLock { t += s } }
}

private func config(_ id: String, _ pairs: [(String, OrderedJSON)]) -> AuthConfig {
    AuthConfig.parse(id: id, json: .object(pairs))
}

@Suite("OAuth 2 / OIDC")
struct OAuthTests {
    /// Expected challenge computed independently (Python hashlib + urlsafe base64, no padding).
    @Test func pkceMatchesReferenceVector() {
        #expect(PKCEGenerator.challenge(for: "dBjftJeZ4CVP-mJ92K1MEuX5IKbGW7I6vpw54TN3nxk") == "09-HY0DG6sb5gJv4H8k-D59UyOrmziySYFCO0z7tUf8")
        #expect(PKCEGenerator.challenge(for: "plain-verifier", method: .plain) == "plain-verifier")
        let v = PKCEGenerator.makeVerifier()
        #expect(v.count == 64)
        #expect(v.allSatisfy { PKCEGenerator.unreserved.contains($0) })
        #expect(PKCEGenerator.makeState() != PKCEGenerator.makeState())
    }

    @Test func parsesJetBrainsConfiguration() throws {
        let json = try OrderedJSON.parse("""
        {
          "Type": "OAuth2",
          "Grant Type": "Authorization Code",
          "Auth URL": "https://id.teapot.example/authorize",
          "Token URL": "https://id.teapot.example/token",
          "Client ID": "teapot-cli",
          "Client Secret": "{{clientSecret}}",
          "Client Credentials": "in body",
          "Redirect URL": "dev.sagan.teapot:/oauth/callback",
          "Scope": "openid brew",
          "PKCE": {"Code Challenge Method": "Plain", "Code Verifier": "fixed-verifier"},
          "Use ID Token": true,
          "Acquire Automatically": false,
          "Custom Request Parameters": {
            "audience": {"Value": "https://api.teapot.example", "Use": "In Token Request"},
            "resource": ["r1", "r2"],
            "prompt": "login"
          }
        }
        """)
        let c = AuthConfig.parse(id: "kettle", json: json) { $0.replacingOccurrences(of: "{{clientSecret}}", with: "resolved-secret") }
        #expect(c.grantType == .authorizationCode)
        #expect(c.clientSecret == "resolved-secret")
        #expect(c.clientCredentials == .inBody)
        #expect(c.pkce == AuthConfig.PKCE(method: .plain, verifier: "fixed-verifier"))
        #expect(c.useIDToken)
        #expect(!c.acquireAutomatically)
        #expect(c.customParameters.map(\.name) == ["audience", "resource", "prompt"])
        #expect(c.customParameters[0].use == .tokenRequest)
        #expect(c.customParameters[1].values == ["r1", "r2"])
        #expect(c.issues.isEmpty)
        let bad = AuthConfig.parse(id: "x", json: try OrderedJSON.parse(#"{"Type":"OAuth2","Grant Type":"Magic"}"#))
        #expect(bad.issues == ["Unknown Grant Type \"Magic\"", "Client ID is missing"])
    }

    @Test func authCallParsing() {
        #expect(AuthCall(variable: #"$auth.token("kettle")"#) == AuthCall(kind: .token, id: "kettle"))
        #expect(AuthCall(variable: "$auth.idToken('kettle')") == AuthCall(kind: .idToken, id: "kettle"))
        #expect(AuthCall(variable: "$auth.token()") == nil)
        #expect(AuthCall(variable: "$uuid") == nil)
        #expect(AuthCall.calls(in: #"{{$auth.token("a")}} {{ $auth.token("a") }} {{$auth.idToken("b")}}"#).map(\.key) == ["token:a", "idToken:b"])
    }

    @Test func authorizationURLAndCallbackValidation() throws {
        let c = config("kettle", [
            ("Grant Type", .string("Authorization Code")), ("Auth URL", .string("https://id.teapot.example/authorize?tenant=t1")),
            ("Client ID", .string("teapot-cli")), ("Scope", .string("openid brew+pour")), ("PKCE", .bool(true)),
            ("Custom Request Parameters", .object([("prompt", .string("login")), ("audience", .object([("Value", .string("aud")), ("Use", .string("In Token Request"))]))])),
        ])
        let req = try OAuthClient.authorizationRequest(c, state: "st-1", verifier: "dBjftJeZ4CVP-mJ92K1MEuX5IKbGW7I6vpw54TN3nxk")
        let items = URLComponents(url: req.url, resolvingAgainstBaseURL: false)!.queryItems!
        func q(_ n: String) -> String? { items.first { $0.name == n }?.value }
        #expect(q("tenant") == "t1")
        #expect(q("response_type") == "code")
        #expect(q("redirect_uri") == "http://127.0.0.1:41800/callback")
        #expect(q("scope") == "openid brew+pour")
        #expect(req.url.absoluteString.contains("brew%2Bpour"))
        #expect(q("code_challenge") == "09-HY0DG6sb5gJv4H8k-D59UyOrmziySYFCO0z7tUf8")
        #expect(q("code_challenge_method") == "S256")
        #expect(q("prompt") == "login")
        #expect(q("audience") == nil)

        let ok = URL(string: "http://127.0.0.1:41800/callback?code=abc&state=st-1")!
        #expect(try req.code(from: ok) == "abc")
        #expect(throws: OAuthError.stateMismatch) { try req.code(from: URL(string: "http://127.0.0.1:41800/callback?code=abc&state=evil")!) }
        #expect(throws: OAuthError.authorizationDenied("access_denied: User said no")) {
            try req.code(from: URL(string: "x:/cb?error=access_denied&error_description=User%20said%20no&state=st-1")!)
        }
    }

    @Test func discoveryAndClientCredentials() async throws {
        let idp = try await MockIdP.start()
        defer { idp.stop() }
        let client = OAuthClient()
        let disc = try await client.discover(OIDCDiscovery.discoveryURL(forIssuer: idp.base + "/")!)
        #expect(disc.tokenEndpoint?.absoluteString == idp.base + "/token")
        #expect(disc.jwksURI?.absoluteString == idp.base + "/certs")

        let c = config("svc", [("Grant Type", .string("Client Credentials")), ("Issuer", .string(idp.base)),
                               ("Client ID", .string("kettle-svc")), ("Client Secret", .string("kettle-secret")), ("Scope", .string("brew"))])
        let resolved = try await client.resolvingEndpoints(c)
        let token = try await client.clientCredentials(resolved)
        #expect(token.accessToken == "at-1")
        #expect(idp.tokenRequests.last?["_basic"] == "1")
        #expect(idp.tokenRequests.last?["scope"] == "brew")

        var inBody = resolved
        inBody.clientCredentials = .inBody
        idp.requireBasicAuth = false
        _ = try await client.clientCredentials(inBody)
        #expect(idp.tokenRequests.last?["_basic"] == nil)
        #expect(idp.tokenRequests.last?["client_secret"] == "kettle-secret")

        var wrong = resolved
        wrong.clientSecret = "nope"
        await #expect(throws: OAuthError.server(code: "invalid_client", description: "bad secret", status: 401)) {
            try await client.clientCredentials(wrong)
        }
    }

    @Test func passwordGrantAndRefreshKeepsRefreshToken() async throws {
        let idp = try await MockIdP.start()
        defer { idp.stop() }
        let clock = Clock()
        let client = OAuthClient(now: { clock.now })
        let c = config("user", [("Grant Type", .string("Password")), ("Token URL", .string(idp.base + "/token")),
                                ("Client ID", .string("teapot-cli")), ("Username", .string("earl.grey")), ("Password", .string("fictional-pass"))])
        let t = try await client.password(c)
        #expect(t.expiresAt == clock.now.addingTimeInterval(3600))
        #expect(!t.isExpired(now: clock.now))
        #expect(t.isExpired(now: clock.now.addingTimeInterval(3590)))
        let r = try await client.refresh(t, config: c)
        #expect(r.accessToken == "at-2")
        #expect(r.refreshToken == "rt-1")
        #expect(r.idToken == "id-1")
    }

    @Test func deviceAuthorizationPolls() async throws {
        let idp = try await MockIdP.start()
        defer { idp.stop() }
        let sleeps = Counter()
        let client = OAuthClient(sleep: { _ in sleeps.increment() })
        let c = config("tv", [("Grant Type", .string("Device Authorization")), ("Issuer", .string(idp.base)), ("Client ID", .string("teapot-tv"))])
        let browser = ScriptedBrowser()
        let manager = AuthManager(client: client, cache: TokenCache(store: InMemorySecretStore(), prefix: "ws/dev"), userAgent: browser)
        await manager.configure([c], cache: TokenCache(store: InMemorySecretStore(), prefix: "ws/dev"))
        let token = try await manager.signIn("tv")
        #expect(token.accessToken == "at-3")
        #expect(sleeps.value == 2)
        #expect(browser.deviceCodes == ["TEA-POT"])
        #expect(idp.tokenRequests.last?["device_code"] == "dev-code-1")
    }

    @Test func authorizationCodeWithPKCEOverLoopback() async throws {
        let idp = try await MockIdP.start()
        defer { idp.stop() }
        let browser = ScriptedBrowser()
        let c = config("web", [("Grant Type", .string("Authorization Code")), ("Issuer", .string(idp.base)),
                               ("Client ID", .string("teapot-cli")), ("PKCE", .bool(true)), ("Scope", .string("openid")),
                               ("Redirect URL", .string("http://127.0.0.1:0/callback"))])
        let cache = TokenCache(store: InMemorySecretStore(), prefix: "ws/dev")
        let manager = AuthManager(cache: cache, userAgent: browser)
        await manager.configure([c], cache: cache)
        // Port 0 is not usable as a fixed redirect; use a real free port instead.
        let probe = try TestServer { _ in .init(status: 200) }
        let port = try await probe.start()
        probe.stop()
        try await Task.sleep(for: .milliseconds(50))
        var fixed = c
        fixed.redirectURL = URL(string: "http://127.0.0.1:\(port)/callback")
        await manager.configure([fixed], cache: cache)

        let token = try await manager.signIn("web")
        #expect(token.accessToken.hasPrefix("at-"))
        #expect(token.idToken != nil)
        let req = try #require(idp.tokenRequests.last)
        #expect(req["grant_type"] == "authorization_code")
        #expect(req["code_verifier"]?.count == 64)
        #expect(browser.openedURL?.query?.contains("code_challenge_method=S256") == true)
    }

    @Test func loopbackWithoutPortUsesAnyFreePort() async throws {
        let idp = try await MockIdP.start()
        defer { idp.stop() }
        let browser = ScriptedBrowser()
        let c = config("web", [("Grant Type", .string("Authorization Code")), ("Issuer", .string(idp.base)),
                               ("Client ID", .string("teapot-cli")), ("PKCE", .bool(true)), ("Scope", .string("openid")),
                               ("Redirect URL", .string("http://127.0.0.1/callback"))])
        let cache = TokenCache(store: InMemorySecretStore(), prefix: "ws/dev")
        let manager = AuthManager(cache: cache, userAgent: browser)
        await manager.configure([c], cache: cache)
        let token = try await manager.signIn("web")
        #expect(token.accessToken.hasPrefix("at-"))
        let redirect = try #require(idp.tokenRequests.last?["redirect_uri"])
        let port = try #require(URL(string: redirect)?.port)
        #expect(port > 0)
        #expect(redirect == "http://127.0.0.1:\(port)/callback")
        let opened = try #require(browser.openedURL)
        #expect(URLComponents(url: opened, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "redirect_uri" }?.value == redirect)
    }

    @Test func proactiveRefreshAndEndSession() async throws {
        let idp = try await MockIdP.start()
        defer { idp.stop() }
        idp.expiresIn = 300
        let clock = Clock()
        let client = OAuthClient(now: { clock.now })
        let cache = TokenCache(store: InMemorySecretStore(), prefix: "ws/dev")
        let c = config("user", [("Grant Type", .string("Password")), ("Token URL", .string(idp.base + "/token")),
                                ("Client ID", .string("teapot-cli")), ("Username", .string("earl.grey")), ("Password", .string("fictional-pass")),
                                ("End Session URL", .string(idp.base + "/logout")),
                                ("Post Logout Redirect URL", .string("dev.sagan.teapot:/oauth/logout"))])
        let manager = AuthManager(client: client, cache: cache)
        await manager.configure([c], cache: cache)
        _ = try await manager.signIn("user")
        #expect(await manager.nextRefreshDate() == clock.now.addingTimeInterval(270))
        #expect(await manager.expiring(within: 60).isEmpty)
        clock.advance(250)
        #expect(await manager.expiring(within: 60) == ["user"])
        let failures = await manager.refreshExpiring(within: 60)
        #expect(failures.isEmpty)
        #expect(idp.tokenRequests.last?["grant_type"] == "refresh_token")
        #expect(await manager.expiring(within: 60).isEmpty)
        let logout = try #require(await manager.endSessionURL("user"))
        #expect(logout.query?.contains("post_logout_redirect_uri=dev.sagan.teapot:/oauth/logout") == true)
        #expect(logout.query?.contains("id_token_hint=") == true)
    }

    @Test func authorizationCodeWithCustomSchemeRedirect() async throws {
        let idp = try await MockIdP.start()
        defer { idp.stop() }
        let c = config("app", [("Grant Type", .string("Authorization Code")), ("Auth URL", .string(idp.base + "/authorize")),
                               ("Token URL", .string(idp.base + "/token")), ("Client ID", .string("teapot-cli")), ("PKCE", .bool(true)),
                               ("Redirect URL", .string("dev.sagan.teapot:/oauth/callback"))])
        let cache = TokenCache(store: InMemorySecretStore(), prefix: "ws/dev")
        let manager = AuthManager(cache: cache, userAgent: ScriptedBrowser())
        await manager.configure([c], cache: cache)
        let t = try await manager.signIn("app")
        #expect(t.accessToken.hasPrefix("at-"))
    }

    @Test func managerCachesRefreshesAndSignsOut() async throws {
        let idp = try await MockIdP.start()
        defer { idp.stop() }
        idp.expiresIn = 300
        let clock = Clock()
        let client = OAuthClient(now: { clock.now })
        let store = InMemorySecretStore()
        let cache = TokenCache(store: store, prefix: "ws/dev")
        let c = config("svc", [("Grant Type", .string("Client Credentials")), ("Token URL", .string(idp.base + "/token")),
                               ("Client ID", .string("kettle-svc")), ("Client Secret", .string("kettle-secret"))])
        let manager = AuthManager(client: client, cache: cache)
        await manager.configure([c], cache: cache)

        #expect(await manager.statuses().first?.state == .signedOut)
        let v1 = try await manager.value(for: AuthCall(kind: .token, id: "svc"))
        let v2 = try await manager.value(for: AuthCall(kind: .token, id: "svc"))
        #expect(v1 == "at-1")
        #expect(v2 == "at-1") // cached
        #expect(idp.tokenRequests.count == 1)
        #expect(store.accounts == ["ws/dev/$auth/svc"])
        #expect(try store.read(account: "ws/dev/$auth/svc")?.contains("at-1") == true)
        #expect(await manager.statuses().first?.state == .valid)
        #expect(try await manager.value(for: AuthCall(kind: .idToken, id: "svc")) == "id-1")

        clock.advance(400)
        #expect(await manager.statuses().first?.state == .expired)
        let v3 = try await manager.value(for: AuthCall(kind: .token, id: "svc"))
        #expect(v3 == "at-2")
        #expect(idp.tokenRequests.last?["grant_type"] == "refresh_token")

        // A changed configuration invalidates the cached token.
        var changed = c
        changed.scope = "pour"
        await manager.configure([changed], cache: cache)
        #expect(await manager.statuses().first?.state == .signedOut)

        try await manager.signOut("svc")
        #expect(store.accounts.isEmpty)
    }

    @Test func acquireAutomaticallyOffRequiresSignIn() async throws {
        let c = config("manual", [("Grant Type", .string("Client Credentials")), ("Token URL", .string("http://127.0.0.1:9/token")),
                                  ("Client ID", .string("x")), ("Acquire Automatically", .bool(false))])
        let cache = TokenCache(store: InMemorySecretStore(), prefix: "ws/dev")
        let manager = AuthManager(cache: cache)
        await manager.configure([c], cache: cache)
        await #expect(throws: OAuthError.notSignedIn("manual")) { try await manager.value(for: AuthCall(kind: .token, id: "manual")) }
    }

    @Test func mockProfiles() async throws {
        let c = config("mock", [("Type", .string("Mock")), ("Token", .string("mock-access")), ("ID Token", .string("mock-id"))])
        let cache = TokenCache(store: InMemorySecretStore(), prefix: "p")
        let manager = AuthManager(cache: cache)
        await manager.configure([c], cache: cache)
        #expect(try await manager.value(for: AuthCall(kind: .token, id: "mock")) == "mock-access")
        #expect(try await manager.value(for: AuthCall(kind: .idToken, id: "mock")) == "mock-id")
        await #expect(throws: OAuthError.self) { try await manager.value(for: AuthCall(kind: .token, id: "unknown")) }
    }

    @Test func requestsUseAuthTokensAndMaskThem() async throws {
        let idp = try await MockIdP.start()
        defer { idp.stop() }
        let seen = HeaderBox()
        let api = try TestServer { req in
            seen.value = req.headers["authorization"]
            return .init(status: 200, body: Data("{}".utf8))
        }
        let port = try await api.start()
        defer { api.stop() }
        let c = config("svc", [("Grant Type", .string("Client Credentials")), ("Token URL", .string(idp.base + "/token")),
                               ("Client ID", .string("kettle-svc")), ("Client Secret", .string("kettle-secret"))])
        let cache = TokenCache(store: InMemorySecretStore(), prefix: "ws/dev")
        let manager = AuthManager(cache: cache)
        await manager.configure([c], cache: cache)
        let file = HTTPFileParser().parse("""
        GET http://127.0.0.1:\(port)/kettles
        Authorization: {{authHeader}}

        > {% client.log("sent " + request.headers.findByName("Authorization").getRawValue()) %}
        """)
        let ctx = RunContext(file: file, environment: ["authHeader": #"Bearer {{$auth.token("svc")}}"#], auth: manager)
        let results = await RequestRunner(globals: GlobalVariableStore()).run(file.requests[0], context: ctx)
        #expect(results[0].error == nil)
        #expect(seen.value == "Bearer at-1")
        #expect(results[0].console.first?.text.contains("at-1") == false)

        // Unknown profile → a clear error, nothing sent.
        let bad = HTTPFileParser().parse("GET http://127.0.0.1:\(port)/x\nAuthorization: Bearer {{$auth.token(\"nope\")}}\n")
        let r2 = await RequestRunner(globals: GlobalVariableStore()).run(bad.requests[0], context: RunContext(file: bad, auth: manager))
        #expect(r2[0].response == nil)
        #expect(r2[0].error?.hasPrefix("Auth \"nope\"") == true)
    }

    @Test func openAPISchemesUseAuthProfile() throws {
        let doc = try OpenAPIParser().parse(text: """
        {"openapi":"3.1.0","info":{"title":"Kettles","version":"1"},
         "components":{"securitySchemes":{"oidc":{"type":"openIdConnect","openIdConnectUrl":"https://id.teapot.example/.well-known/openid-configuration"}}},
         "security":[{"oidc":[]}],
         "paths":{"/kettles":{"get":{"operationId":"listKettles","responses":{"200":{"description":"ok"}}}}}}
        """)
        let op = try #require(doc.operations.first)
        let gen = OperationRequestGenerator(document: doc, operation: op)
        let auth = gen.effectiveAuth(operationChoice: .inherit, collectionChoice: .inherit)
        let r = gen.generate(gen.initialState(), baseURL: "{{baseUrl}}", auth: auth, authProfile: "kettle")
        #expect(r.headers.contains(HTTPHeader(name: "Authorization", value: #"Bearer {{$auth.token("kettle")}}"#)))
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.withLock { n } }
    func increment() { lock.withLock { n += 1 } }
}

final class HeaderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var v: String?
    var value: String? {
        get { lock.withLock { v } }
        set { lock.withLock { v = newValue } }
    }
}

@Suite("Loopback redirect listener")
struct LoopbackTests {
    @Test func receivesTheRedirect() async throws {
        let probe = try TestServer { _ in .init(status: 200) }
        let port = try await probe.start()
        probe.stop()
        try await Task.sleep(for: .milliseconds(50))
        let server = try LoopbackRedirectServer(redirectURL: URL(string: "http://127.0.0.1:\(port)/callback")!)
        _ = try await server.start()
        defer { server.stop() }
        async let redirect = server.waitForRedirect()
        let (data, response) = try await URLSession(configuration: .ephemeral)
            .data(from: URL(string: "http://127.0.0.1:\(port)/callback?code=c1&state=s1")!)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self).contains("You can return to Teapot"))
        let url = try await redirect
        #expect(url.query == "code=c1&state=s1")
        #expect(!LoopbackRedirectServer.isLoopback(URL(string: "https://id.teapot.example/cb")!))
        #expect(LoopbackRedirectServer.isLoopback(URL(string: "http://localhost:8123/cb")!))
    }
}
