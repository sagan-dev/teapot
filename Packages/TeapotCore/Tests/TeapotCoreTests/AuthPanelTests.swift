import Foundation
import Testing
@testable import TeapotCore

@Suite("Auth tab (M13)")
struct AuthPanelTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// An unsigned, fictional JWT with `claims`.
    static func jwt(_ claims: [String: Any]) -> String {
        func b64(_ d: Data) -> String {
            d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = try! JSONSerialization.data(withJSONObject: ["alg": "HS256", "typ": "JWT"], options: .sortedKeys)
        let payload = try! JSONSerialization.data(withJSONObject: claims, options: .sortedKeys)
        return b64(header) + "." + b64(payload) + ".c2ln"
    }

    static func oidcConfig() -> AuthConfig {
        var c = AuthConfig(id: "tea-shop")
        c.grantType = .authorizationCode
        c.discoveryURL = URL(string: "https://auth.teashop.example/.well-known/openid-configuration")
        c.pkce = AuthConfig.PKCE()
        return c
    }

    // MARK: Sent as

    @Test func masksTheSecret() {
        #expect(RequestAuth.bearer(token: "{{token}}").maskedHeader == "Authorization: Bearer ••••••••")
        #expect(RequestAuth.profile(id: "demo-mock").maskedHeader == "Authorization: Bearer ••••••••")
        #expect(RequestAuth.basic(username: "earl", password: "grey").maskedHeader == "Authorization: Basic ••••••••")
        #expect(RequestAuth.apiKey(header: "X-Api-Key", value: "k-123").maskedHeader == "X-Api-Key: ••••••••")
        #expect(RequestAuth.digest(username: "earl", password: "grey").maskedHeader == "Authorization: Digest earl ••••••••")
        #expect(RequestAuth.none.maskedHeader == nil)
        #expect(RequestAuth.disabled.maskedHeader == nil)
        for auth in [RequestAuth.bearer(token: "s3cret"), .basic(username: "u", password: "s3cret"), .apiKey(header: "X-Api-Key", value: "s3cret")] {
            #expect(auth.maskedHeader?.contains("s3cret") == false)
        }
    }

    // MARK: No auth (# @no-auth)

    @Test func noAuthTagRoundTrips() throws {
        let text = """
        ### Kettles
        # @name list
        GET {{baseUrl}}/kettles
        Authorization: Bearer {{token}}
        Accept: application/json

        """
        let form = try #require(RequestForm(text: text, requestIndex: 0))
        let edits = RequestAuth.disabled.edits(from: form.headers)
        let disabled = try RequestFormEditor.apply(edits, toRequest: 0, in: text)
        #expect(disabled == """
        ### Kettles
        # @name list
        # @no-auth
        GET {{baseUrl}}/kettles
        Accept: application/json

        """)
        let parsed = try #require(HTTPFileParser().parse(disabled).requests.first)
        let after = try #require(RequestForm(text: disabled, requestIndex: 0))
        #expect(RequestAuth(headers: after.headers, tags: parsed.tags) == .disabled)
        // Back to inherit: only the tag line goes.
        let inherit = try RequestFormEditor.apply(RequestAuth.none.edits(from: after.headers, tags: parsed.tags), toRequest: 0, in: disabled)
        #expect(inherit == """
        ### Kettles
        # @name list
        GET {{baseUrl}}/kettles
        Accept: application/json

        """)
        // To a profile: the tag goes, the header comes.
        let profile = try RequestFormEditor.apply(RequestAuth.profile(id: "tea-shop").edits(from: after.headers, tags: parsed.tags), toRequest: 0, in: disabled)
        #expect(profile.contains(#"Authorization: Bearer {{$auth.token("tea-shop")}}"#))
        #expect(!profile.contains("@no-auth"))
        // Adding the tag twice changes nothing.
        #expect(try RequestFormEditor.apply(.addTag("no-auth"), toRequest: 0, in: disabled) == disabled)
    }

    // MARK: Session

    @Test func sessionSignals() {
        let c = Self.oidcConfig()
        let refresh = Self.jwt(["exp": Self.now.timeIntervalSince1970 + 29 * 86400 + 60])
        let access = Self.jwt(["preferred_username": "earl.grey", "scope": "openid orders:read"])
        let token = OAuthToken(accessToken: access, refreshToken: refresh, expiresAt: Self.now.addingTimeInterval(38 * 60 + 5), obtainedAt: Self.now)
        let s = AuthSessionSummary(state: .valid, config: c, token: token, environment: "local", now: Self.now)
        #expect(s.signal == .signedIn)
        #expect(s.headline == "Signed in as earl.grey · local")
        #expect(s.detail == "Access token expires in 38 min · refresh token valid 29 days · auto-refresh on")
        #expect(s.grantedScopes == ["openid", "orders:read"])
        #expect(s.canSignOut && !s.canSignIn)

        var soon = token
        soon.expiresAt = Self.now.addingTimeInterval(299)
        soon.refreshToken = nil
        let amber = AuthSessionSummary(state: .valid, config: c, token: soon, environment: nil, now: Self.now)
        #expect(amber.signal == .expiringSoon)
        #expect(amber.detail == "Access token expires in 4 min · no refresh token · auto-refresh off")

        var past = token
        past.expiresAt = Self.now.addingTimeInterval(-120)
        let red = AuthSessionSummary(state: .expired, config: c, token: past, environment: nil, now: Self.now)
        #expect(red.signal == .expired)
        #expect(red.detail.hasPrefix("Access token expired 2 min ago"))
        #expect(red.canSignIn)

        let out = AuthSessionSummary(state: .signedOut, config: c, token: nil, environment: "local", now: Self.now)
        #expect(out.signal == .signedOut && out.headline == "Signed out · local" && out.canSignIn && !out.canSignOut)
    }

    @Test func mockSessionReadsTheJWT() {
        var c = AuthConfig(id: "demo-mock", kind: .mock)
        c.mockToken = Self.jwt(["name": "Earl Grey", "scope": "orders:read orders:write", "exp": Self.now.timeIntervalSince1970 + 3 * 365 * 86400 + 100])
        let s = AuthSessionSummary(state: .mock, config: c, token: nil, environment: "mock", now: Self.now)
        #expect(s.signal == .signedIn)
        #expect(s.headline == "Mock token for Earl Grey · mock")
        #expect(s.detail == "Access token expires in 3 years · a fixed token: nothing to refresh")
        #expect(s.grantedScopes == ["orders:read", "orders:write"])
        #expect(!s.canSignOut && !s.canSignIn)
        #expect(c.schemeDescription == "Mock token")
        #expect(Self.oidcConfig().schemeDescription == "OpenID Connect · Authorization code + PKCE")
    }

    @Test func durations() {
        #expect(AuthSessionSummary.duration(30) == "less than a minute")
        #expect(AuthSessionSummary.duration(38 * 60) == "38 min")
        #expect(AuthSessionSummary.duration(5 * 3600) == "5 h")
        #expect(AuthSessionSummary.duration(29 * 86400) == "29 days")
        #expect(AuthSessionSummary.duration(400 * 86400) == "1 year")
        #expect(AuthSessionSummary.scopes(scope: nil, accessToken: Self.jwt(["scp": ["a", "b"]])) == ["a", "b"])
    }

    // MARK: Operation matching

    @Test func matchesTheOperation() {
        let ops = [
            OpenAPIOperation(method: "GET", path: "/orders/{orderId}", operationId: "getOrder"),
            OpenAPIOperation(method: "POST", path: "/orders/{orderId}/cancel", operationId: "cancelOrder"),
            OpenAPIOperation(method: "GET", path: "/orders", operationId: "listOrders"),
            OpenAPIOperation(method: "GET", path: "/{any}/{thing}", operationId: "catchAll"),
        ]
        #expect(OperationMatcher.pathSegments("{{baseUrl}}/orders/ord_8K2Q?x=1") == ["orders", "ord_8K2Q"])
        #expect(OperationMatcher.pathSegments("http://127.0.0.1:4180/v1/orders#top") == ["v1", "orders"])
        #expect(OperationMatcher.match(method: "GET", url: "{{baseUrl}}/orders/ord_8K2Q", in: ops)?.operation.operationId == "getOrder")
        #expect(OperationMatcher.match(method: "get", url: "http://127.0.0.1:4180/v1/orders/{{id}}", in: ops)?.operation.operationId == "getOrder")
        #expect(OperationMatcher.match(method: "POST", url: "{{baseUrl}}/orders/ord_8K2Q/cancel", in: ops)?.operation.operationId == "cancelOrder")
        #expect(OperationMatcher.match(method: "DELETE", url: "{{baseUrl}}/orders/ord_8K2Q", in: ops) == nil)
        #expect(OperationMatcher.match(method: "GET", url: "{{baseUrl}}/teas", in: ops) == nil)
        // A path of parameters only matches nothing.
        #expect(OperationMatcher.match(method: "GET", url: "https://api.kettle.example/a/b", in: ops) == nil)
    }

    // MARK: Requirements

    static func shopDocument(schemes: Bool = true) -> OpenAPIDocument {
        let oidc = OpenAPISecurityScheme(name: "oidc", kind: .openIdConnect(url: "https://auth.teashop.example/.well-known/openid-configuration"))
        let apiKey = OpenAPISecurityScheme(name: "apiKey", kind: .apiKey(name: "X-Api-Key", location: .header))
        let bearer = OpenAPISecurityScheme(name: "bearerAuth", kind: .http(scheme: "bearer", bearerFormat: "JWT"))
        let op = OpenAPIOperation(method: "GET", path: "/orders/{orderId}", operationId: "getOrder", security: [
            SecurityRequirement(entries: [.init(name: "oidc", scopes: ["orders:read"])]),
            SecurityRequirement(entries: [.init(name: "apiKey", scopes: [])]),
            SecurityRequirement(entries: [.init(name: "bearerAuth", scopes: []), .init(name: "apiKey", scopes: [])]),
        ])
        return OpenAPIDocument(openAPIVersion: "3.1.0", title: "Tea Shop", version: "1", operations: [op],
                               securitySchemes: schemes ? [oidc, apiKey, bearer] : [],
                               security: [SecurityRequirement(entries: [.init(name: "bearerAuth", scopes: [])])])
    }

    @Test func orAlternativesAndAndGroups() throws {
        let doc = Self.shopDocument()
        let op = try #require(doc.operations.first)
        // An OpenID Connect profile with the scope: the first alternative.
        let signedIn = SecurityCredential(.profile(id: "tea-shop"), oauthSchemes: ["oidc"], grantedScopes: ["orders:read"])
        let e = SecurityEvaluator.evaluate(operation: op, in: doc, credential: signedIn)
        #expect(e.operationName == "getOrder" && e.source == .operation)
        #expect(e.alternatives.map(\.isSatisfied) == [true, false, false])
        #expect(e.isSatisfied)

        // Missing scope.
        let narrow = SecurityCredential(.profile(id: "tea-shop"), oauthSchemes: ["oidc"], grantedScopes: ["teas:read"])
        let m = SecurityEvaluator.evaluate(operation: op, in: doc, credential: narrow)
        #expect(m.alternatives[0].entries[0].state == .missingScopes(["orders:read"]))
        #expect(!m.isSatisfied)

        // Signed out: the scopes are unknown.
        let unknown = SecurityCredential(.profile(id: "tea-shop"), oauthSchemes: ["oidc"], grantedScopes: nil)
        #expect(SecurityEvaluator.evaluate(operation: op, in: doc, credential: unknown).alternatives[0].entries[0].state == .scopesUnknown)

        // API key in the right header: the second alternative; case-insensitive.
        let key = SecurityCredential(.apiKey(header: "x-api-key", value: "{{apiKey}}"))
        #expect(SecurityEvaluator.evaluate(operation: op, in: doc, credential: key).alternatives.map(\.isSatisfied) == [false, true, false])

        // AND: a bearer token alone does not satisfy bearerAuth + apiKey.
        let bearer = SecurityCredential(.bearer(token: "{{token}}"))
        let b = SecurityEvaluator.evaluate(operation: op, in: doc, credential: bearer)
        #expect(b.alternatives[2].entries.map(\.isSatisfied) == [true, false])
        #expect(!b.isSatisfied)

        // Nothing sent.
        #expect(!SecurityEvaluator.evaluate(operation: op, in: doc, credential: SecurityCredential(.none)).isSatisfied)
    }

    @Test func documentSecurityPublicAndCollectionDefault() {
        var doc = Self.shopDocument()
        let inherits = OpenAPIOperation(method: "GET", path: "/teas/{id}")
        let e = SecurityEvaluator.evaluate(operation: inherits, in: doc, credential: SecurityCredential(.bearer(token: "t")))
        #expect(e.source == .document && e.operationName == "GET /teas/{id}" && e.isSatisfied)

        let open = OpenAPIOperation(method: "GET", path: "/teas", security: [])
        let p = SecurityEvaluator.evaluate(operation: open, in: doc, credential: SecurityCredential(.none))
        #expect(p.isPublic && p.isSatisfied)

        doc = Self.shopDocument(schemes: false)
        let d = SecurityEvaluator.evaluate(operation: inherits, in: doc, credential: SecurityCredential(.profile(id: "staff"), oauthSchemes: ["staff"], grantedScopes: []),
                                           collectionProfile: "staff")
        #expect(d.source == .collectionDefault && !d.isPublic)
        #expect(d.alternatives.map { $0.entries.map(\.name) } == [["staff"]])
        #expect(d.isSatisfied)
        let none = SecurityEvaluator.evaluate(operation: inherits, in: doc, credential: SecurityCredential(.none), collectionProfile: nil)
        #expect(none.alternatives.isEmpty && !none.isPublic && !none.isSatisfied)
    }

    @Test func profileSchemesByNameDefaultOrIssuer() {
        let doc = Self.shopDocument()
        #expect(ProfileSchemeMatcher.schemes(in: doc, profileID: "oidc", config: nil, accessToken: nil, collectionProfile: nil) == ["oidc"])
        #expect(ProfileSchemeMatcher.schemes(in: doc, profileID: "shop", config: nil, accessToken: nil, collectionProfile: "shop") == ["oidc"])
        let token = Self.jwt(["iss": "https://auth.teashop.example"])
        #expect(ProfileSchemeMatcher.schemes(in: doc, profileID: "demo-mock", config: nil, accessToken: token, collectionProfile: nil) == ["oidc"])
        #expect(ProfileSchemeMatcher.schemes(in: doc, profileID: "tea-shop", config: Self.oidcConfig(), accessToken: nil, collectionProfile: nil) == ["oidc"])
        let other = Self.jwt(["iss": "https://id.kettle.example/realms/kettle"])
        #expect(ProfileSchemeMatcher.schemes(in: doc, profileID: "kettle", config: nil, accessToken: other, collectionProfile: nil).isEmpty)
    }

    @Test func useThisInstead() {
        let doc = Self.shopDocument()
        #expect(SecurityEvaluator.requestAuth(for: doc.securityScheme(named: "oidc")!) == .profile(id: "oidc"))
        #expect(SecurityEvaluator.requestAuth(for: doc.securityScheme(named: "oidc")!, profileID: "tea-shop") == .profile(id: "tea-shop"))
        #expect(SecurityEvaluator.requestAuth(for: doc.securityScheme(named: "apiKey")!) == .apiKey(header: "X-Api-Key", value: "{{apiKey}}"))
        #expect(SecurityEvaluator.requestAuth(for: doc.securityScheme(named: "bearerAuth")!) == .bearer(token: "{{bearerAuthToken}}"))
        let query = OpenAPISecurityScheme(name: "key", kind: .apiKey(name: "key", location: .query))
        #expect(SecurityEvaluator.requestAuth(for: query) == nil)
    }

    @Test func sampleSpecHasAlternatives() throws {
        let doc = try SampleSpecs.teaShop()
        let get = try #require(doc.operations.first { $0.operationId == "getOrder" })
        #expect(AuthProfileDerivation.alternatives(for: get, in: doc) == [["oidc"], ["apiKey"]])
        let patch = try #require(doc.operations.first { $0.operationId == "updatePickup" })
        #expect(AuthProfileDerivation.alternatives(for: patch, in: doc) == [["oauth"], ["bearerAuth", "apiKey"]])
        // The demo-mock token (issuer auth.teashop.example, scope orders:read orders:write).
        let token = Self.jwt(["iss": "https://auth.teashop.example", "scope": "orders:read orders:write"])
        let schemes = ProfileSchemeMatcher.schemes(in: doc, profileID: "demo-mock", config: nil, accessToken: token, collectionProfile: nil)
        #expect(schemes == ["oidc", "oauth"])
        let credential = SecurityCredential(.profile(id: "demo-mock"), oauthSchemes: schemes, grantedScopes: ["orders:read", "orders:write"])
        #expect(SecurityEvaluator.evaluate(operation: get, in: doc, credential: credential).alternatives.map(\.isSatisfied) == [true, false])
    }
}
