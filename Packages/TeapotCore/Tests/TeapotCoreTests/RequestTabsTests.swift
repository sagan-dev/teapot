import Foundation
import Testing
@testable import TeapotCore

@Suite("Request tabs (M13)")
struct RequestTabsTests {
    // MARK: Tab bar

    @Test func emptyRequestKeepsEditorsEnabledAndHidesJWT() {
        let tabs = TabBarModel.arrange(RequestTabs.tabs(.init()))
        #expect(tabs.map(\.id) == ["Params", "Headers", "Body", "Auth", "Cookies", "Scripts", "Data", "Tests"])
        #expect(tabs.filter { !$0.isEnabled }.map(\.id) == ["Cookies"])
        #expect(tabs.allSatisfy { $0.indicator == nil })
    }

    @Test func dynamicTabsWithContentComeFirst() {
        let c = RequestTabs.Content(headers: 2, hasBody: true, jwtSignal: .expired, hasData: true, tests: .failed)
        let tabs = TabBarModel.arrange(RequestTabs.tabs(c))
        #expect(tabs.map(\.id) == ["Params", "Headers", "Body", "Auth", "Cookies", "JWT", "Data", "Tests", "Scripts"])
        #expect(tabs.first { $0.id == "JWT" }?.indicator == .red)
        #expect(tabs.first { $0.id == "Tests" }?.indicator == .red)
    }

    @Test func testsIndicator() {
        func indicator(_ s: RequestTabs.TestsState) -> TabBarModel.Indicator? {
            RequestTabs.tabs(.init(tests: s)).first { $0.id == "Tests" }?.indicator
        }
        #expect(indicator(.none) == nil)
        #expect(indicator(.defined) == nil)
        #expect(indicator(.passed) == .green)
        #expect(indicator(.failed) == .red)
    }

    @Test func countsOnlyInAccessibilityText() {
        let c = RequestTabs.Content(params: 1, headers: 3)
        #expect(RequestTabs.tabs(c).map(\.id).allSatisfy { !$0.contains(where: \.isNumber) })
        #expect(RequestTabs.countText(.headers, c) == "3 headers")
        #expect(RequestTabs.countText(.params, c) == "1 parameter")
        #expect(RequestTabs.countText(.cookies, c) == nil)
    }

    // MARK: JWT

    static func token(exp: Date?) -> String {
        func b64(_ s: String) -> String {
            Data(s.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let payload = exp.map { #"{"sub":"kettle","exp":\#(Int($0.timeIntervalSince1970))}"# } ?? #"{"sub":"kettle"}"#
        return b64(#"{"alg":"HS256","typ":"JWT"}"#) + "." + b64(payload) + ".c2lnbmF0dXJl"
    }

    @Test func signal() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(JWTSignal(tokens: [], now: now) == .none)
        #expect(JWTSignal(tokens: [Self.token(exp: now.addingTimeInterval(3600))], now: now) == .valid)
        #expect(JWTSignal(tokens: [Self.token(exp: now.addingTimeInterval(120))], now: now) == .expiringSoon)
        #expect(JWTSignal(tokens: [Self.token(exp: now.addingTimeInterval(-3600))], now: now) == .expired)
        #expect(JWTSignal(tokens: [Self.token(exp: nil)], now: now) == .valid)
    }

    @Test func findsTokensInEveryPlace() {
        let a = Self.token(exp: nil), b = Self.token(exp: Date(timeIntervalSince1970: 2_000_000_000))
        let found = OutgoingJWT.find(
            headers: [("Authorization", "Bearer \(a)"), ("Cookie", "theme=dark; session=\(b)"), ("X-Trace", "none")],
            query: [("id_token_hint", a)],
            body: #"{"name":"K1"}"#)
        #expect(found.map(\.location) == [.bearer, .cookie("session")])
        let inBody = OutgoingJWT.find(headers: [], query: [], body: #"{"refresh":"\#(b)","n":1}"#)
        #expect(inBody.map(\.location) == [.body("refresh")])
        #expect(OutgoingJWT.find(headers: [("Authorization", "Bearer not-a-jwt")], query: [], body: nil).isEmpty)
    }

    // MARK: Auth

    private func fields(_ pairs: [(String, String)]) -> [RequestForm.Field] { pairs.map { .init(name: $0.0, value: $0.1) } }

    @Test func detectsAuth() {
        #expect(RequestAuth(headers: fields([("Authorization", "Bearer {{token}}")])) == .bearer(token: "{{token}}"))
        #expect(RequestAuth(headers: fields([("Authorization", "Basic {{user}} {{password}}")])) == .basic(username: "{{user}}", password: "{{password}}"))
        #expect(RequestAuth(headers: fields([("Authorization", "Basic dXNlcjpwYXNz")])) == .readOnly("Basic with an encoded value"))
        #expect(RequestAuth(headers: fields([("Authorization", "Digest a b")])) == .digest(username: "a", password: "b"))
        #expect(RequestAuth(headers: fields([("X-API-Key", "{{key}}")])) == .apiKey(header: "X-API-Key", value: "{{key}}"))
        #expect(RequestAuth(headers: fields([("Authorization", #"Bearer {{$auth.token("kettle")}}"#)])) == .profile(id: "kettle"))
        #expect(RequestAuth(headers: [], tags: ["oauth1": ""]) == .oauth1([]))
        #expect(RequestAuth(headers: [], tags: ["oauth1": "", "aws-sigv4": ""]) == .readOnly("both # @oauth1 and # @aws-sigv4"))
        #expect(RequestAuth(headers: fields([("Accept", "*/*")])) == RequestAuth.none)
    }

    @Test func authEditsAreMinimal() throws {
        let text = """
        ### Kettles
        GET {{baseUrl}}/kettles
        Accept: application/json
        # the token comes from the login request
        Authorization: Bearer {{token}}
        X-Trace: 1

        """
        let form = try #require(RequestForm(text: text, requestIndex: 0))
        let edits = RequestAuth.bearer(token: "{{accessToken}}").edits(from: form.headers)
        let edited = try RequestFormEditor.apply(edits, toRequest: 0, in: text)
        #expect(edited == text.replacingOccurrences(of: "Bearer {{token}}", with: "Bearer {{accessToken}}"))

        let toKey = RequestAuth.apiKey(header: "X-API-Key", value: "{{key}}").edits(from: form.headers)
        let keyed = try RequestFormEditor.apply(toKey, toRequest: 0, in: text)
        #expect(!keyed.contains("Authorization"))
        #expect(keyed.contains("X-API-Key: {{key}}"))
        #expect(keyed.contains("# the token comes from the login request"))

        let removed = try RequestFormEditor.apply(RequestAuth.none.edits(from: form.headers), toRequest: 0, in: text)
        #expect(removed == text.replacingOccurrences(of: "Authorization: Bearer {{token}}\n", with: ""))
    }

    // MARK: Scripts

    private let withScripts = """
    ### Login
    < {%
        request.variables.set("t", "1")
    %}
    POST {{baseUrl}}/login
    Content-Type: application/json

    {"user": "kettle"}

    > {%
        client.global.set("token", response.body.token)
    %}

    ### Next
    GET {{baseUrl}}/next

    """

    @Test func readsEditableScripts() throws {
        let request = try #require(HTTPFileParser().parse(withScripts).requests.first)
        #expect(RequestScriptEditor.state(.preRequest, request: request, text: withScripts) == .editable(#"    request.variables.set("t", "1")"#))
        #expect(RequestScriptEditor.state(.responseHandler, request: request, text: withScripts)
            == .editable(#"    client.global.set("token", response.body.token)"#))
    }

    @Test func editsOnlyTheCodeLines() throws {
        let edited = try RequestScriptEditor.set(.responseHandler, to: "    client.global.set(\"token\", response.body.access_token)",
                                                 requestIndex: 0, in: withScripts)
        #expect(edited == withScripts.replacingOccurrences(of: "response.body.token)", with: "response.body.access_token)"))
        let same = try RequestScriptEditor.set(.preRequest, to: #"    request.variables.set("t", "1")"#, requestIndex: 0, in: withScripts)
        #expect(same == withScripts)
    }

    @Test func removesAndAddsBlocks() throws {
        let removed = try RequestScriptEditor.set(.preRequest, to: "", requestIndex: 0, in: withScripts)
        #expect(!removed.contains("request.variables.set"))
        #expect(removed.hasPrefix("### Login\nPOST {{baseUrl}}/login\n"))

        let added = try RequestScriptEditor.set(.preRequest, to: "console.log(1)", requestIndex: 1, in: withScripts)
        #expect(added.contains("### Next\n< {%\nconsole.log(1)\n%}\nGET {{baseUrl}}/next\n"))
        let reparsed = HTTPFileParser().parse(added).requests
        #expect(reparsed.count == 2)
        #expect(reparsed[1].preRequestScripts.count == 1)

        let handler = try RequestScriptEditor.set(.responseHandler, to: "client.test(\"ok\", () => {})", requestIndex: 1, in: withScripts)
        let reparsedHandler = HTTPFileParser().parse(handler).requests
        #expect(reparsedHandler[1].responseHandlers.count == 1)
        #expect(reparsedHandler[1].url == "{{baseUrl}}/next")
    }

    @Test func otherShapesAreReadOnly() throws {
        let text = """
        GET {{baseUrl}}/a
        > {% client.global.set("x", 1) %}
        > handler.js

        """
        let request = try #require(HTTPFileParser().parse(text).requests.first)
        guard case .readOnly = RequestScriptEditor.state(.responseHandler, request: request, text: text) else {
            Issue.record("two handlers should be read-only")
            return
        }
        #expect(throws: RequestScriptEditor.EditError.notEditable) {
            try RequestScriptEditor.set(.responseHandler, to: "x", requestIndex: 0, in: text)
        }
    }

    // MARK: Round trips of the other tabs (RequestFormEditor)

    @Test func duplicateHeadersAndCommentsAreKept() throws {
        let text = """
        GET {{baseUrl}}/teas
        Accept: application/json
        # Accept: text/csv
        X-{{tenant}}-Id: 7
        Accept: text/plain

        """
        let form = try #require(RequestForm(text: text, requestIndex: 0))
        #expect(form.headers.map(\.name) == ["Accept", "X-{{tenant}}-Id", "Accept"])
        let edited = try RequestFormEditor.apply(.headerValue(2, "text/html"), toRequest: 0, in: text)
        #expect(edited == text.replacingOccurrences(of: "Accept: text/plain", with: "Accept: text/html"))
        let renamed = try RequestFormEditor.apply(.headerName(1, "X-{{tenant}}-Ref"), toRequest: 0, in: text)
        #expect(renamed == text.replacingOccurrences(of: "X-{{tenant}}-Id", with: "X-{{tenant}}-Ref"))
    }

    @Test func fileBodyIsReadOnly() throws {
        let text = """
        POST {{baseUrl}}/upload
        Content-Type: application/json

        < ./kettle.json

        """
        let form = try #require(RequestForm(text: text, requestIndex: 0))
        guard case .readOnly = form.body else {
            Issue.record("a < file body is not edited in the form")
            return
        }
    }

    @Test func multilineTextBodyRoundTrip() throws {
        let text = """
        POST {{baseUrl}}/notes
        Content-Type: text/plain

        line one
        line two

        ### Next
        GET {{baseUrl}}/next

        """
        let form = try #require(RequestForm(text: text, requestIndex: 0))
        guard case .text(let body) = form.body else {
            Issue.record("expected a text body")
            return
        }
        #expect(try RequestFormEditor.apply(.bodyText(body), toRequest: 0, in: text) == text)
        let edited = try RequestFormEditor.apply(.bodyText(body.replacingOccurrences(of: "two", with: "2")), toRequest: 0, in: text)
        #expect(edited == text.replacingOccurrences(of: "line two", with: "line 2"))
    }
}
