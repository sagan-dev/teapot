import Foundation
import Network
import Testing
@testable import TeapotCore

@Suite("Redirect URI in auth profiles")
struct RedirectURITests {
    private func profile(_ pairs: [(String, OrderedJSON)]) -> AuthConfig {
        AuthConfig.parse(id: "p", json: .object([("Type", .string("OAuth2")), ("Grant Type", .string("Authorization Code")),
                                                 ("Auth URL", .string("https://id.teapot.example/authorize")),
                                                 ("Client ID", .string("teapot-web"))] + pairs))
    }

    private func query(_ url: URL, _ name: String) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    @Test func redirectURIIsSentExactly() throws {
        for uri in ["http://localhost:3000", "http://localhost:3000/", "http://127.0.0.1:8080/callback", "http://[::1]:3000/cb",
                    "dev.sagan.teapot:/oauth/callback"] {
            let c = profile([("Redirect URL", .string(uri))])
            let request = try OAuthClient.authorizationRequest(c, state: "s1")
            #expect(query(request.url, "redirect_uri") == uri)
            #expect(request.redirectURL.absoluteString == uri)
        }
        // Any free port: the bound port is added, the path kept.
        let any = RedirectURIChoice.withPort(URL(string: "http://127.0.0.1/callback")!, port: 53122)
        #expect(any.absoluteString == "http://127.0.0.1:53122/callback")
        #expect(RedirectURIChoice.withPort(URL(string: "http://localhost:3000")!, port: nil).absoluteString == "http://localhost")
    }

    @Test func validation() {
        for ok in ["http://localhost:3000", "http://127.0.0.1:3000/callback", "http://[::1]:3000", "dev.sagan.teapot:/oauth/callback"] {
            #expect(RedirectURIChoice.problem(with: ok) == nil, "\(ok)")
        }
        for bad in ["", "https://localhost:3000", "http://example.com:3000", "http://192.168.1.2:3000", "myapp:/cb",
                    "http://localhost:3000/?x=1", "localhost:3000", "http://localhost:70000"] {
            #expect(RedirectURIChoice.problem(with: bad) != nil, "\(bad)")
        }
        // A port is required unless the profile listens on any free port.
        #expect(RedirectURIChoice.problem(with: "http://localhost") != nil)
        #expect(RedirectURIChoice.problem(with: "http://127.0.0.1/callback", anyPort: true) == nil)
        #expect(RedirectURIChoice.problem(with: "http://127.0.0.1:3000/callback", anyPort: true) != nil)
        #expect(RedirectURIChoice.kind(of: URL(string: "http://localhost:3000")!) == .loopback(port: 3000))
        #expect(RedirectURIChoice.kind(of: URL(string: "http://127.0.0.1/callback")!) == .loopback(port: nil))
        #expect(RedirectURIChoice.kind(of: RedirectURIChoice.customScheme) == .customScheme("dev.sagan.teapot"))
    }

    @Test func callbackParsing() throws {
        let head = "GET /?code=c1&state=s1 HTTP/1.1\r\nHost: localhost:3000"
        let url = try #require(LoopbackRedirectServer.callback(inRequestHead: head, path: "/", port: 3000))
        let request = AuthorizationCodeRequest(url: URL(string: "https://id.teapot.example/authorize")!, state: "s1",
                                               codeVerifier: nil, redirectURL: URL(string: "http://localhost:3000")!)
        #expect(try request.code(from: url) == "c1")
        // Other requests on the port are not the redirect.
        #expect(LoopbackRedirectServer.callback(inRequestHead: "GET /favicon.ico HTTP/1.1", path: "/", port: 3000) == nil)
        #expect(LoopbackRedirectServer.callback(inRequestHead: "GET / HTTP/1.1", path: "/", port: 3000) == nil)
        #expect(LoopbackRedirectServer.callback(inRequestHead: "POST /?code=x HTTP/1.1", path: "/", port: 3000) == nil)
        #expect(LoopbackRedirectServer.callback(inRequestHead: "GET /callback/?code=x&state=s1 HTTP/1.1", path: "/callback", port: 1) != nil)
        // state is checked, errors are reported.
        let forged = try #require(LoopbackRedirectServer.callback(inRequestHead: "GET /?code=c1&state=evil HTTP/1.1", path: "/", port: 3000))
        #expect(throws: OAuthError.stateMismatch) { try request.code(from: forged) }
        let denied = try #require(LoopbackRedirectServer.callback(
            inRequestHead: "GET /?error=access_denied&error_description=No%20way&state=s1 HTTP/1.1", path: "/", port: 3000))
        #expect(throws: OAuthError.authorizationDenied("access_denied: No way")) { try request.code(from: denied) }
    }

    @Test func busyPortIsAnError() async throws {
        // Another app listening on [::1] only (like a dev server bound to localhost).
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "::1", port: .any)
        let other = try NWListener(using: params)
        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            other.stateUpdateHandler = { state in
                if case .ready = state { cont.resume(returning: other.port?.rawValue ?? 0); other.stateUpdateHandler = nil }
                if case .failed(let e) = state { cont.resume(throwing: e); other.stateUpdateHandler = nil }
            }
            other.newConnectionHandler = { $0.cancel() }
            other.start(queue: .global())
        }
        defer { other.cancel() }
        let server = try LoopbackRedirectServer(redirectURL: URL(string: "http://localhost:\(port)")!)
        await #expect(throws: OAuthError.portInUse(Int(port))) { _ = try await server.start() }
        #expect(OAuthError.portInUse(3000).description
            == "Port 3000 is in use (another app is listening). Stop it or change the redirect URI in the profile.")
    }

    @Test func listensOnIPv4AndIPv6ForLocalhost() async throws {
        let server = try LoopbackRedirectServer(redirectURL: URL(string: "http://localhost/cb")!)
        let port = try await server.start()
        defer { server.stop() }
        async let redirect = server.waitForRedirect(timeout: 10)
        // IPv6 here, IPv4 in LoopbackTests: one listener serves both.
        let (data, response) = try await URLSession(configuration: .ephemeral)
            .data(from: URL(string: "http://[::1]:\(port)/cb?code=c6&state=s")!)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self).contains("You can return to Teapot"))
        #expect(try await redirect.query == "code=c6&state=s")
    }

    @Test func timesOut() async throws {
        let server = try LoopbackRedirectServer(redirectURL: URL(string: "http://127.0.0.1/cb")!)
        _ = try await server.start()
        defer { server.stop() }
        await #expect(throws: OAuthError.timedOut) { _ = try await server.waitForRedirect(timeout: 0.1) }
    }

    @Test func migrationOfExistingProfiles() throws {
        // No Redirect URL: the behaviour from before (Mac 127.0.0.1:41800, iOS the app scheme).
        let old = profile([])
        #expect(old.redirectURL == nil)
        #expect(old.effectiveRedirectURL == AuthConfig.defaultRedirectURL)
        #if os(macOS)
        #expect(old.effectiveRedirectURL.absoluteString == "http://127.0.0.1:41800/callback")
        #endif
        // RFC 8252 profiles keep listening on any free port; fixed ports and schemes stay.
        let anyPort = profile([("Redirect URL", .string("http://127.0.0.1/callback"))])
        #expect(RedirectURIChoice.kind(of: anyPort.effectiveRedirectURL) == .loopback(port: nil))
        #expect(profile([("Redirect URL", .string("dev.sagan.teapot:/oauth/callback"))]).effectiveRedirectURL == RedirectURIChoice.customScheme)
        // New profiles: http://localhost:3000, written explicitly.
        let draft = OIDCProfileDraft(issuer: "https://id.teapot.example", clientID: "teapot-web")
        #expect(draft.entry["Redirect URL"]?.stringValue == "http://localhost:3000")
        #expect(draft.entry["Post Logout Redirect URL"] == nil)
    }
}

@Suite("Security schemes in a spec")
struct SecuritySchemeSpecTests {
    static let spec = """
    openapi: 3.0.3
    info: {title: Identity, version: "1"}
    servers: [{url: "https://id.teapot.example"}]
    paths:
      /authz-srv/authz:
        get: {summary: Authorization request, responses: {"302": {description: redirect}}}
      /token-srv/token:
        post: {summary: Token, responses: {"200": {description: ok}}}
      /v1/users:
        get: {summary: Users, responses: {"200": {description: ok}}}
    components:
      securitySchemes:
        users_oauth2.0:
          type: oauth2
          flows:
            authorizationCode:
              authorizationUrl: https://id.teapot.example/authz-srv/authz
              tokenUrl: https://id.teapot.example/token-srv/token
              scopes: {"users:read": read}
            clientCredentials:
              tokenUrl: https://id.teapot.example/token-srv/token
              scopes: {}
        login:
          type: openIdConnect
          openIdConnectUrl: https://login.teapot.example/.well-known/openid-configuration
        initialAccessToken: {type: http, scheme: bearer, bearerFormat: JWT}
        api_key: {type: apiKey, in: header, name: X-Api-Key}
        basic: {type: http, scheme: basic}
    """

    @Test func authorizationEndpointIsRecognisedByURL() throws {
        let doc = try OpenAPIParser().parse(text: Self.spec)
        let authz = try #require(doc.operation(id: "GET /authz-srv/authz"))
        #expect(AuthorizationEndpointMatch.scheme(for: authz, in: doc)?.name == "users_oauth2.0")
        #expect(AuthorizationEndpointMatch.scheme(for: try #require(doc.operation(id: "POST /token-srv/token")), in: doc) == nil)
        #expect(AuthorizationEndpointMatch.scheme(for: try #require(doc.operation(id: "GET /v1/users")), in: doc) == nil)
        // openIdConnect: through the authorization_endpoint its discovery returned.
        let users = try #require(doc.operation(id: "GET /v1/users"))
        let discovered = ["login": URL(string: "https://id.teapot.example/v1/users/")!]
        #expect(AuthorizationEndpointMatch.scheme(for: users, in: doc, discovered: discovered)?.name == "login")
        // Another host is not the same endpoint.
        var other = doc
        other.servers = [OpenAPIServer(url: "https://api.other.example")]
        #expect(AuthorizationEndpointMatch.scheme(for: authz, in: other) == nil)
    }

    @Test func groupsAndShortNames() throws {
        let doc = try OpenAPIParser().parse(text: Self.spec)
        let groups = SecuritySchemeMenu.groups(doc.securitySchemes)
        #expect(groups.map(\.category) == [.oauth, .bearer, .apiKey, .other])
        #expect(groups[0].items.map(\.label) == ["users", "login"])
        #expect(groups[0].items.map(\.detail) == ["code · client credentials", "OpenID Connect"])
        #expect(groups[1].items.first?.label == "initialAccessToken")
        #expect(groups[2].items.first?.detail == "header X-Api-Key")
        #expect(groups[3].items.first?.detail == "Basic")
        #expect(groups.allSatisfy { !$0.category.symbol.isEmpty })
        // The recently used scheme and its group come first.
        let recent = SecuritySchemeMenu.groups(doc.securitySchemes, recent: "api_key")
        #expect(recent.first?.category == .apiKey)
        let recentOAuth = SecuritySchemeMenu.groups(doc.securitySchemes, recent: "login")
        #expect(recentOAuth.first?.items.first?.name == "login")
        #expect(SecuritySchemeMenu.shortName("dcr_policy_oauth2.0") == "dcr_policy")
        #expect(SecuritySchemeMenu.shortName("oauth2") == "oauth2")
        #expect(SecuritySchemeMenu.shortName("petstore-auth") == "petstore")
        #expect(SecuritySchemeMenu.shortName("bearerAuth") == "bearerAuth")
        // Colliding short names keep the full scheme names.
        let a = OpenAPISecurityScheme(name: "x_oauth", kind: .oauth2(flows: []))
        let b = OpenAPISecurityScheme(name: "x_oauth2", kind: .oauth2(flows: []))
        #expect(SecuritySchemeMenu.groups([a, b])[0].items.map(\.label) == ["x_oauth", "x_oauth2"])
    }
}
