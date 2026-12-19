import Foundation
import Testing
@testable import TeapotCore

@Suite("Request bar: expired token chip")
struct ExpiredTokenTests {
    private func jwt(exp: TimeInterval) -> String {
        func b64(_ s: String) -> String {
            Data(s.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        }
        return b64(#"{"alg":"HS256","typ":"JWT"}"#) + "." + b64(#"{"sub":"earl","exp":\#(Int(exp))}"#) + ".c2ln"
    }

    private let file = HTTPFileParser().parse("""
    ### Sign in
    POST {{host}}/login

    {"user": "earl"}

    > {% client.global.set("token", response.body.token); %}

    ### Orders
    GET {{host}}/orders
    Authorization: Bearer {{token}}

    ### Profile
    GET {{host}}/me
    Authorization: Bearer {{$auth.token("kettle")}}

    ### Static
    GET {{host}}/static
    X-API-Key: {{apiKey}}
    """)

    @Test func expiredJWTWithAProducer() throws {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let token = jwt(exp: now.timeIntervalSince1970 - 600)
        let orders = file.requests[1]
        let f = try #require(ExpiredToken.check(request: orders, in: file, tokens: [OutgoingJWT(token: token, location: .bearer)],
                                                lastStatus: nil, now: now, resolve: { ["token": token, "host": "https://api"][$0] }))
        #expect(f.reason == .expired(location: "Authorization: Bearer", at: now.addingTimeInterval(-600)))
        #expect(f.fix == .rerun(requestIndex: 0, name: "Sign in", variable: "token", method: "POST", url: "{{host}}/login"))
        #expect(f.fix?.needsConfirmation == false)
        #expect(f.title(now: now) == "Token expired 10 min ago")
    }

    @Test func validTokenNoChip() {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let token = jwt(exp: now.timeIntervalSince1970 + 600)
        #expect(ExpiredToken.check(request: file.requests[1], in: file, tokens: [OutgoingJWT(token: token, location: .bearer)],
                                   lastStatus: 200, now: now) == nil)
    }

    @Test func unauthorizedOpaqueToken() throws {
        let f = try #require(ExpiredToken.check(request: file.requests[1], in: file, tokens: [], lastStatus: 401))
        #expect(f.reason == .unauthorized)
        #expect(f.fix == .rerun(requestIndex: 0, name: "Sign in", variable: "token", method: "POST", url: "{{host}}/login"))
        // A 401 to a request without credentials is not about a token.
        #expect(ExpiredToken.check(request: file.requests[0], in: file, tokens: [], lastStatus: 401) == nil)
    }

    @Test func authProfileAndStaticKey() throws {
        let p = try #require(ExpiredToken.check(request: file.requests[2], in: file, tokens: [], lastStatus: 401))
        #expect(p.fix == .refreshProfile("kettle"))
        let s = try #require(ExpiredToken.check(request: file.requests[3], in: file, tokens: [], lastStatus: 401))
        #expect(s.fix == nil)
        #expect(s.variable == "apiKey")
    }

    @Test func producerBelowAndVariables() {
        let f = HTTPFileParser().parse("GET /a\nAuthorization: Bearer {{t}}\n\n### login\nPOST /login\n\n> {% client.global.set('t', 1) %}\n")
        #expect(ExpiredToken.producer(of: "t", in: f, for: f.requests[0])?.index == 1)
        #expect(ExpiredToken.tokenVariables(in: f.requests[0]) == ["t"])
    }

    @Test func onlyTheVariableHoldingTheExpiredToken() throws {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let old = jwt(exp: now.timeIntervalSince1970 - 60)
        let f = HTTPFileParser().parse("""
        ### Make order
        POST /orders

        > {% client.global.set("orderRef", response.body.id); %}

        ### Login
        POST /login

        > {% client.global.set("token", response.body.token); %}

        ### Use
        GET /orders/{{orderRef}}
        Authorization: Bearer {{token}}
        """)
        let tokens = [OutgoingJWT(token: old, location: .bearer)]
        // The JWT comes from {{token}}: its producer, not the one of {{orderRef}}.
        let found = try #require(ExpiredToken.check(request: f.requests[2], in: f, tokens: tokens, lastStatus: nil, now: now,
                                                    resolve: { ["token": old, "orderRef": "42"][$0] }))
        #expect(found.fix == .rerun(requestIndex: 1, name: "Login", variable: "token", method: "POST", url: "/login"))
        // When no variable holds it (typed in the file / env), nothing is re-run.
        let none = try #require(ExpiredToken.check(request: f.requests[2], in: f, tokens: tokens, lastStatus: nil, now: now,
                                                   resolve: { ["orderRef": "42"][$0] }))
        #expect(none.fix == nil)
        // A 401 only looks at the credential headers, not at the URL's {{orderRef}}.
        let unauthorized = try #require(ExpiredToken.check(request: f.requests[2], in: f, tokens: [], lastStatus: 401))
        #expect(unauthorized.variable == "token")
    }

    @Test func confirmationForProducersThatMayChangeData() {
        func fix(_ m: String, _ name: String, _ url: String) -> ExpiredToken.Fix {
            .rerun(requestIndex: 0, name: name, variable: "t", method: m, url: url)
        }
        #expect(!fix("GET", "Me", "/me").needsConfirmation)
        #expect(!fix("POST", "Sign in", "/session").needsConfirmation)
        #expect(!fix("POST", "3. POST /shop/api/login", "{{baseUrl}}/shop/api/login").needsConfirmation)
        #expect(fix("POST", "Create order", "/orders").needsConfirmation)
        #expect(fix("PUT", "Login", "/login").needsConfirmation)
        #expect(fix("DELETE", "Logout", "/session").needsConfirmation)
        #expect(!ExpiredToken.Fix.refreshProfile("kettle").needsConfirmation)
    }

    @Test func signInByPathSegments() {
        func signIn(_ name: String, _ url: String) -> Bool { ExpiredToken.Fix.looksLikeSignIn(name: name, url: url) }
        // Positive: whole segments or words.
        #expect(signIn("", "{{host}}/login"))
        #expect(signIn("", "https://id.example/oauth/token?grant_type=password"))
        #expect(signIn("", "/api/v1/auth/session"))
        #expect(signIn("", "/session"))
        #expect(signIn("", "/realms/kettle/protocol/openid-connect/token"))
        #expect(signIn("Sign in", "/users/me/x"))
        #expect(signIn("3. POST /shop/api/login", "{{baseUrl}}/shop/api/login"))
        // Negative: the word inside another one.
        #expect(!signIn("", "/authors"))
        #expect(!signIn("", "/sessions/1/terminate"))
        #expect(!signIn("", "/tokenizer/run"))
        #expect(!signIn("", "/blog/login-tips-2024"))
        #expect(!signIn("Create order", "/orders"))
        #expect(!signIn("Authors", "/books?q=login"))
        #expect(!signIn("", "{{loginHost}}/orders"))
        #expect(ExpiredToken.Fix.rerun(requestIndex: 0, name: "Terminate", variable: "t", method: "POST", url: "/sessions/1/terminate").needsConfirmation)
    }
}
