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
                                                lastStatus: nil, now: now))
        #expect(f.reason == .expired(location: "Authorization: Bearer", at: now.addingTimeInterval(-600)))
        #expect(f.fix == .rerun(requestIndex: 0, name: "Sign in", variable: "token"))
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
        #expect(f.fix == .rerun(requestIndex: 0, name: "Sign in", variable: "token"))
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
}
