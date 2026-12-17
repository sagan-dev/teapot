import Foundation
import Testing
@testable import TeapotCore

@Suite struct OIDCSetupTests {
    let discoveryJSON = """
    {"issuer":"https://id.kettle.example/realms/fleet",
     "authorization_endpoint":"https://id.kettle.example/realms/fleet/protocol/openid-connect/auth",
     "token_endpoint":"https://id.kettle.example/realms/fleet/protocol/openid-connect/token",
     "end_session_endpoint":"https://id.kettle.example/realms/fleet/protocol/openid-connect/logout",
     "revocation_endpoint":"https://id.kettle.example/realms/fleet/protocol/openid-connect/revoke",
     "scopes_supported":["openid","profile","email","offline_access"],
     "code_challenge_methods_supported":["plain","S256"],
     "grant_types_supported":["authorization_code","refresh_token"]}
    """

    @Test func discoveryParsing() throws {
        let d = OIDCDiscovery(json: try OrderedJSON.parse(Data(discoveryJSON.utf8)))
        #expect(d.issuer == "https://id.kettle.example/realms/fleet")
        #expect(d.endSessionEndpoint?.path == "/realms/fleet/protocol/openid-connect/logout")
        #expect(d.revocationEndpoint != nil)
        #expect(d.codeChallengeMethodsSupported == ["plain", "S256"])
        #expect(d.scopesSupported.contains("offline_access"))
        #expect(OIDCDiscovery.discoveryURL(forIssuer: "https://id.kettle.example/realms/fleet/")?.absoluteString
                == "https://id.kettle.example/realms/fleet/.well-known/openid-configuration")
    }

    @Test func keycloakPreset() {
        #expect(KeycloakPreset.issuer(baseURL: "https://id.kettle.example", realm: "fleet") == "https://id.kettle.example/realms/fleet")
        #expect(KeycloakPreset.issuer(baseURL: "id.kettle.example/", realm: "/fleet/") == "https://id.kettle.example/realms/fleet")
        // Legacy /auth context path is kept.
        #expect(KeycloakPreset.issuer(baseURL: "https://id.kettle.example/auth", realm: "fleet") == "https://id.kettle.example/auth/realms/fleet")
        // A pasted issuer is cut back to the server.
        #expect(KeycloakPreset.issuer(baseURL: "https://id.kettle.example/realms/old", realm: "fleet") == "https://id.kettle.example/realms/fleet")
        #expect(KeycloakPreset.issuer(baseURL: "", realm: "fleet") == nil)
        #expect(KeycloakPreset.issuer(baseURL: "https://id.kettle.example", realm: "a/b") == nil)
    }

    @Test func redirectSelectionPerPlatform() {
        #expect(RedirectURIChoice.default(for: .macOS).absoluteString == "http://127.0.0.1/callback")
        #expect(RedirectURIChoice.default(for: .iOS).absoluteString == "dev.sagan.teapot:/oauth/callback")
        let loopback = URL(string: "http://127.0.0.1/callback")!
        #expect(RedirectURIChoice.kind(of: loopback, on: .macOS) == .loopback(port: nil))
        #expect(RedirectURIChoice.kind(of: URL(string: "http://127.0.0.1:41800/callback")!, on: .macOS) == .loopback(port: 41800))
        if case .unsupported = RedirectURIChoice.kind(of: loopback, on: .iOS) {} else { Issue.record("loopback must be refused on iOS") }
        if case .unsupported = RedirectURIChoice.kind(of: URL(string: "http://localhost:8080/cb")!, on: .macOS) {} else { Issue.record("localhost must be refused") }
        #expect(RedirectURIChoice.kind(of: RedirectURIChoice.customScheme, on: .macOS) == .customScheme("dev.sagan.teapot"))
        #expect(RedirectURIChoice.kind(of: RedirectURIChoice.customScheme, on: .iOS) == .customScheme("dev.sagan.teapot"))
        #expect(RedirectURIChoice.withPort(loopback, port: 53122).absoluteString == "http://127.0.0.1:53122/callback")
    }

    @Test func profileDraftEntry() throws {
        var draft = OIDCProfileDraft(issuer: "https://id.kettle.example/realms/fleet", clientID: "teapot-desktop",
                                     redirectURL: RedirectURIChoice.customScheme)
        draft.discovery = OIDCDiscovery(json: try OrderedJSON.parse(Data(discoveryJSON.utf8)))
        draft.scope = "openid profile groups"
        draft.audience = "fleet-api"
        draft.identityProviderHint = "corp-sso"
        draft.forceLogin = true
        let entry = draft.entry
        #expect(entry["Scope"]?.stringValue == "openid profile")       // "groups" is not offered
        #expect(entry["Post Logout Redirect URL"]?.stringValue == "dev.sagan.teapot:/oauth/logout")
        #expect(entry["PKCE"]?["Code Challenge Method"]?.stringValue == "S256")
        #expect(entry["Client Secret"] == nil)
        let config = AuthConfig.parse(id: "fleet", json: entry)
        #expect(config.issues.isEmpty)
        #expect(config.discoveryURL?.absoluteString == "https://id.kettle.example/realms/fleet/.well-known/openid-configuration")
        #expect(config.endSessionURL?.lastPathComponent == "logout")
        let request = try OAuthClient.authorizationRequest(config, state: "s", verifier: String(repeating: "v", count: 43))
        let items = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.contains { $0.name == "kc_idp_hint" && $0.value == "corp-sso" })
        #expect(items.contains { $0.name == "prompt" && $0.value == "login" })
        #expect(items.contains { $0.name == "audience" && $0.value == "fleet-api" })
        #expect(items.contains { $0.name == "redirect_uri" && $0.value == "dev.sagan.teapot:/oauth/callback" })
    }

    @Test func endSessionURL() {
        let url = EndSession.url(endpoint: URL(string: "https://id.kettle.example/logout")!, idToken: "abc",
                                 clientID: "teapot-desktop", postLogoutRedirect: RedirectURIChoice.postLogout)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.map(\.name) == ["id_token_hint", "client_id", "post_logout_redirect_uri"])
        #expect(items.last?.value == "dev.sagan.teapot:/oauth/logout")
    }
}

@Suite struct AuthProfileDerivationTests {
    let spec = """
    {"openapi":"3.0.3","info":{"title":"Kettle Fleet","version":"1.0"},
     "security":[{"keycloak":["fleet.read"]}],
     "paths":{
       "/kettles":{"get":{"operationId":"listKettles","responses":{"200":{"description":"ok"}}}},
       "/kettles/{id}/boil":{"post":{"operationId":"boil",
          "security":[{"keycloak":["fleet.write"]},{"service":[],"apiKey":[]}],
          "parameters":[{"name":"id","in":"path","required":true,"schema":{"type":"string"}}],
          "responses":{"204":{"description":"ok"}}}}},
     "components":{"securitySchemes":{
       "keycloak":{"type":"openIdConnect","openIdConnectUrl":"https://id.kettle.example/realms/fleet/.well-known/openid-configuration",
                   "x-client-id":"kettle-cli","x-audience":"fleet-api"},
       "service":{"type":"oauth2","flows":{"clientCredentials":{"tokenUrl":"https://id.kettle.example/token","scopes":{"fleet.admin":"Admin"}}}},
       "legacy":{"type":"oauth2","flows":{"implicit":{"authorizationUrl":"https://id.kettle.example/auth","scopes":{}}}},
       "bearer":{"type":"http","scheme":"bearer","bearerFormat":"JWT","x-tokenName":"fleetToken"},
       "apiKey":{"type":"apiKey","in":"header","name":"X-Kettle-Key"}}}}
    """

    func document() throws -> OpenAPIDocument { try OpenAPIParser().parse(text: spec) }

    @Test func openIDConnectUsesRequiredScopesAndExtensions() throws {
        let doc = try document()
        let s = try #require(AuthProfileDerivation.suggestions(for: doc).first { $0.id == "keycloak" })
        #expect(s.kind == .openIDConnect(discoveryURL: "https://id.kettle.example/realms/fleet/.well-known/openid-configuration"))
        #expect(!s.needsClientID)
        let entry = try #require(s.entry)
        #expect(entry["Scope"]?.stringValue == "openid fleet.read fleet.write")
        #expect(entry["Client ID"]?.stringValue == "kettle-cli")
        #expect(entry["Custom Request Parameters"]?["audience"]?.stringValue == "fleet-api")
        #expect(s.credential?.value == "Bearer {{$auth.token(\"keycloak\")}}")
        #expect(AuthConfig.parse(id: "keycloak", json: entry).issues.isEmpty)
    }

    @Test func oauth2Flows() throws {
        let all = AuthProfileDerivation.suggestions(for: try document())
        let service = try #require(all.first { $0.id == "service" })
        #expect(service.kind == .oauth2(grant: "Client Credentials"))
        #expect(service.needsClientID)
        #expect(service.entry?["Client Secret"]?.stringValue == "{{clientSecret}}")
        #expect(service.entry?["Scope"]?.stringValue == "fleet.admin")
        let legacy = try #require(all.first { $0.id == "legacy" })
        if case .unsupported(let why) = legacy.kind { #expect(why.contains("implicit")) } else { Issue.record("implicit must be unsupported") }
    }

    @Test func tokenVariables() throws {
        let all = AuthProfileDerivation.suggestions(for: try document())
        let bearer = try #require(all.first { $0.id == "bearer" })
        #expect(bearer.credential?.name == "Authorization")
        #expect(bearer.credential?.value == "Bearer {{fleetToken}}")
        let key = try #require(all.first { $0.id == "apiKey" })
        #expect(key.credential?.name == "X-Kettle-Key")
        #expect(key.credential?.value == "{{apiKey}}")
    }

    @Test func securityAlternatives() throws {
        let doc = try document()
        let boil = try #require(doc.operations.first { $0.operationId == "boil" })
        #expect(AuthProfileDerivation.alternatives(for: boil, in: doc) == [["keycloak"], ["service", "apiKey"]])
        let list = try #require(doc.operations.first { $0.operationId == "listKettles" })
        #expect(AuthProfileDerivation.alternatives(for: list, in: doc) == [["keycloak"]])
    }
}
