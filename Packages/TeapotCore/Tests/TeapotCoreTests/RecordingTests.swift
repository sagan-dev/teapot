import Foundation
import Testing
@testable import TeapotCore
import TeapotGraphQLDemo

/// A recorded exchange for engine tests.
func ex(_ id: Int, _ method: String, _ url: String, headers: [(String, String)] = [], body: String? = nil, type: String? = nil,
        status: Int = 200, resHeaders: [(String, String)] = [], resBody: String? = nil, resType: String? = "application/json",
        resource: String? = "fetch") -> RecordedExchange {
    var e = RecordedExchange(id: id, method: method, url: url)
    e.requestHeaders = headers.map { .init(name: $0.0, value: $0.1) }
    if let type { e.requestHeaders.append(.init(name: "Content-Type", value: type)) }
    e.requestBody = body
    e.resourceType = resource
    e.response = RecordedResponse(status: status, statusText: HTTPStatus.reasonPhrase(status),
                                  headers: resHeaders.map { .init(name: $0.0, value: $0.1) }, mimeType: resType, body: resBody)
    return e
}

let sampleJWT = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1LTEiLCJqdGkiOiJhYmMxMjMifQ.c2lnbmF0dXJlLWJ5dGVzLWhlcmU"

// MARK: - HAR

@Suite("Recording: HAR import")
struct HARParserTests {
    @Test func fixtureIsParsedInOrder() throws {
        let rec = try HARParser.parse(RecordingFixture.harData())
        #expect(rec.creator == "WebInspector 537.36")
        #expect(rec.warnings.isEmpty)
        #expect(rec.exchanges.count == 23)
        let dates = rec.exchanges.compactMap(\.startedAt)
        #expect(dates == dates.sorted())
        let login = try #require(rec.exchanges.first { $0.url.hasSuffix("/shop/api/login") && $0.method == "POST" })
        #expect(login.resourceType == "fetch")
        #expect(login.requestBody?.contains("\"password\"") == true)
        #expect(login.response?.isJSON == true)
        #expect(login.response?.header("set-cookie")?.hasPrefix("shop_session=") == true)
        #expect(rec.exchanges.first { $0.url.contains("sw-cache") }?.viaServiceWorker == true)
    }

    @Test func notHAR() {
        #expect(throws: HARParser.HARError.notJSON) { try HARParser.parse(Data("nope".utf8)) }
        #expect(throws: HARParser.HARError.notHAR) { try HARParser.parse(Data(#"{"info":{}}"#.utf8)) }
        #expect(!HARParser.looksLikeHAR(Data(#"{"item":[]}"#.utf8)))
    }

    @Test func firefoxAndSafariShapes() throws {
        // No `_resourceType`, base64 JSON content, out-of-order entries, a broken entry.
        let body = Data(#"{"token":"abc"}"#.utf8).base64EncodedString()
        let har = """
        {"log":{"version":"1.2","creator":{"name":"Firefox","version":"133.0"},"entries":[
          {"startedDateTime":"2026-12-17T10:00:02.000+01:00","request":{"method":"get","url":"https://shop.example/api/me","headers":[]},
           "response":{"status":200,"statusText":"OK","headers":[{"name":"Content-Type","value":"application/json"}],
                       "content":{"mimeType":"application/json","encoding":"base64","text":"\(body)"}}},
          {"startedDateTime":"2026-12-17T10:00:01.000+01:00","request":{"method":"POST","url":"https://shop.example/api/login",
           "headers":[{"name":"Content-Type","value":"application/x-www-form-urlencoded"}],
           "postData":{"mimeType":"application/x-www-form-urlencoded","params":[{"name":"user","value":"a b"}]}},
           "response":{"status":"302","statusText":"Found","headers":[],"content":{"mimeType":"image/png","encoding":"base64","text":"iVBORw0K"}}},
          {"startedDateTime":"2026-12-17T10:00:03.000+01:00"}
        ]}}
        """
        let rec = try HARParser.parse(Data(har.utf8))
        #expect(rec.creator == "Firefox 133.0")
        #expect(rec.exchanges.map(\.method) == ["POST", "GET"])
        #expect(rec.exchanges[0].formParams == [.init(name: "user", value: "a b")])
        #expect(rec.exchanges[0].response?.status == 302)
        #expect(rec.exchanges[0].response?.body == nil) // binary image dropped
        #expect(rec.exchanges[1].response?.body == #"{"token":"abc"}"#)
        #expect(rec.warnings.count == 1)
    }
}

// MARK: - Filter

@Suite("Recording: noise filter and hosts")
struct RecordingFilterTests {
    @Test func fixtureNoiseIsDropped() throws {
        let rec = try HARParser.parse(RecordingFixture.harData())
        var filter = RecordingFilter()
        filter.hosts = filter.defaultHosts(rec.exchanges)
        #expect(filter.hosts == ["127.0.0.1:4000"])
        let (kept, dropped) = filter.apply(rec.exchanges)
        #expect(kept.count == 9)
        #expect(kept.allSatisfy { $0.url.hasPrefix("http://127.0.0.1:4000/shop") })
        let reasons = Set(dropped.map(\.reason))
        #expect(reasons == [.staticAsset, .tracker, .nonHTTP, .preflight, .webSocket, .serviceWorker])
        #expect(dropped.first { $0.exchange.url.contains("favicon") }?.reason == .staticAsset)
        #expect(dropped.first { $0.exchange.url.contains("sentry.io") }?.reason == .tracker)
        #expect(dropped.first { $0.exchange.url.hasPrefix("chrome-extension:") }?.reason == .nonHTTP)
    }

    @Test func togglesAndHosts() throws {
        let rec = try HARParser.parse(RecordingFixture.harData())
        let all = RecordingFilter(dropStaticAssets: false, dropTrackers: false, dropBrowserInternals: false)
        #expect(all.apply(rec.exchanges).kept.count == rec.exchanges.count)
        let summaries = RecordingFilter().hostSummaries(rec.exchanges)
        #expect(summaries.map(\.host) == ["127.0.0.1:4000"]) // cdn / analytics are noise
        let noStatic = RecordingFilter(dropStaticAssets: false)
        let hosts = noStatic.hostSummaries(rec.exchanges)
        #expect(hosts.map(\.host).contains("cdn.kettle-and-leaf.example"))
        #expect(hosts.first { $0.host == "cdn.kettle-and-leaf.example" }?.looksLikeAPI == false)
        #expect(noStatic.defaultHosts(rec.exchanges) == ["127.0.0.1:4000"])
        let onlyCDN = RecordingFilter(dropStaticAssets: false, hosts: ["cdn.kettle-and-leaf.example"])
        #expect(onlyCDN.apply(rec.exchanges).kept.count == 4)
    }

    @Test func classificationWithoutResourceTypes() {
        func cls(_ e: RecordedExchange) -> RecordingFilter.Reason? { RecordingFilter.classify(e) }
        #expect(cls(ex(0, "GET", "https://a.example/logo", resType: "image/png", resource: nil)) == .staticAsset)
        #expect(cls(ex(0, "GET", "https://a.example/app.css?v=3", resType: "text/plain", resource: nil)) == .staticAsset)
        #expect(cls(ex(0, "GET", "https://a.example/api/items", resType: "application/json", resource: nil)) == nil)
        #expect(cls(ex(0, "OPTIONS", "https://a.example/api", headers: [("Access-Control-Request-Method", "POST")], resource: nil)) == .preflight)
        #expect(cls(ex(0, "OPTIONS", "https://a.example/api", resource: nil)) == nil) // a real OPTIONS call
        #expect(cls(ex(0, "POST", "https://stats.g.doubleclick.net/j/collect", resource: nil)) == .tracker)
        #expect(cls(ex(0, "POST", "https://api.segment.io/v1/t", resource: nil)) == .tracker)
        #expect(cls(ex(0, "GET", "blob:https://a.example/123", resource: nil)) == .nonHTTP)
        #expect(cls(ex(0, "GET", "wss://a.example/socket", resource: nil)) == .webSocket)
        #expect(cls(ex(0, "GET", "https://a.example/api", status: 0, resource: nil)) == .failed)
        var cached = ex(0, "GET", "https://a.example/api/x")
        cached.fromCache = true
        #expect(cls(cached) == .cached)
        #expect(cls(ex(0, "GET", "https://a.example/cdn-cgi/rum?x", resource: nil)) == .tracker)
    }

    @Test func defaultHostsFallBackToAllHosts() {
        let pages = [ex(0, "GET", "https://www.example.test/", resType: "text/html", resource: "document"),
                     ex(1, "GET", "https://www.example.test/about", resType: "text/html", resource: "document")]
        #expect(RecordingFilter().defaultHosts(pages) == ["www.example.test"])
        let mixed = pages + [ex(2, "GET", "https://api.example.test/v1/me")]
        #expect(RecordingFilter().defaultHosts(mixed) == ["api.example.test"])
    }
}

// MARK: - Several cURL commands

@Suite("Recording: multiple cURL commands")
struct MultiCurlTests {
    @Test func chromeCopyAllAsBash() {
        let text = """
        curl 'http://127.0.0.1:4000/shop/api/login' \\
          -H 'accept: application/json' \\
          -H 'content-type: application/json' \\
          -H 'sec-ch-ua-mobile: ?0' \\
          --data-raw $'{"email":"tea.lover@example.test","password":"it\\'s-secret"}' ;
        curl 'http://127.0.0.1:4000/shop/api/carts' \\
          -X 'POST' \\
          -H 'authorization: Bearer abc.def.ghi' \\
          -b 'shop_session=s1' \\
          --data-raw '{}' ;
        curl 'http://127.0.0.1:4000/shop/api/orders/ORD-1'
        """
        let commands = MultiCurlParser.split(text)
        #expect(commands.count == 3)
        #expect(commands.allSatisfy { !$0.hasSuffix(";") })
        let (exchanges, warnings) = MultiCurlParser.parse(text)
        #expect(warnings.isEmpty)
        #expect(exchanges.map(\.method) == ["POST", "POST", "GET"])
        #expect(exchanges[0].requestBody == #"{"email":"tea.lover@example.test","password":"it's-secret"}"#)
        #expect(exchanges[1].requestHeader("Cookie") == "shop_session=s1")
        #expect(exchanges.allSatisfy { $0.origin == .curl && $0.response == nil })
        #expect(MultiCurlParser.isMultiple(text))
    }

    @Test func chromeCopyAllAsCmd() {
        let text = "curl ^\"http://127.0.0.1:4000/a^\" ^\r\n  -H ^\"accept: */*^\" &\r\ncurl ^\"http://127.0.0.1:4000/b^\" ^\r\n  --data-raw ^\"x=1^\" &"
        let (exchanges, _) = MultiCurlParser.parse(text)
        #expect(exchanges.map(\.url) == ["http://127.0.0.1:4000/a", "http://127.0.0.1:4000/b"])
        #expect(exchanges[1].method == "POST")
        #expect(exchanges[1].requestBody == "x=1")
    }

    @Test func promptsAndAndAnd() {
        let text = """
        # login first
        $ curl -s https://api.example.test/login -d 'u=1' &&
        $ curl https://api.example.test/me
        curl
        """
        let split = MultiCurlParser.split(text)
        #expect(split.count == 3)
        let (exchanges, warnings) = MultiCurlParser.parse(text)
        #expect(exchanges.count == 2)
        #expect(warnings.contains { $0.hasPrefix("Command 3 skipped") })
        #expect(!MultiCurlParser.isMultiple("curl https://a.example"))
    }

    @Test func curlListBecomesAScenarioWithSecretsInThePrivateFile() {
        let text = """
        curl 'https://api.example.test/v1/login' -H 'content-type: application/json' --data-raw '{"username":"demo","password":"pa55-word"}' ;
        curl 'https://api.example.test/v1/reports?api_key=k-12345678' -u 'svc:hunter22' -H 'X-Tenant: tenant-4711' ;
        curl 'https://api.example.test/v1/export' -H 'X-Tenant: tenant-4711'
        """
        var session = RecordingImport.load(curlText: text)
        session.refresh()
        #expect(session.steps.count == 3)
        let built = session.build()
        #expect(!built.httpText.contains("pa55-word"))
        #expect(!built.httpText.contains("hunter22"))
        #expect(!built.httpText.contains("k-12345678"))
        #expect(built.httpText.contains(#""password": "{{password}}""#))
        #expect(built.httpText.contains("Authorization: Basic {{basicUser}} {{basicPassword}}"))
        #expect(built.httpText.contains("?api_key={{apiKey}}"))
        #expect(built.httpText.contains("X-Tenant: {{tenant}}"))
        let priv = built.importResult.privateEnvironment?.text ?? ""
        #expect(priv.contains("pa55-word") && priv.contains("hunter22") && priv.contains("k-12345678"))
        let pub = built.importResult.publicEnvironment?.text ?? ""
        #expect(pub.contains("\"username\": \"demo\"") && pub.contains("\"basicUser\": \"svc\"") && pub.contains("tenant-4711"))
        #expect(!pub.contains("pa55-word"))
        #expect(built.report.warnings.contains { $0.message.contains("no responses") })
    }
}

// MARK: - Correlation engine

@Suite("Recording: correlation engine")
struct CorrelationEngineTests {
    func analyze(_ steps: [RecordedExchange], reserved: Set<String> = []) -> CorrelationAnalysis {
        CorrelationEngine.analyze(steps, reservedNames: reserved)
    }

    @Test func bearerTokenFromLoginBody() throws {
        let a = analyze([
            ex(0, "POST", "https://api.example.test/login", body: #"{"email":"a@b.example","password":"secret-1"}"#, type: "application/json",
               resBody: "{\"token\":\"\(sampleJWT)\",\"user\":{\"id\":42}}"),
            ex(1, "GET", "https://api.example.test/me", headers: [("Authorization", "Bearer \(sampleJWT)")]),
        ])
        let c = try #require(a.correlations.first)
        #expect(a.correlations.count == 1)
        #expect(c.name == "token")
        #expect(c.kind == .jwt)
        #expect(c.source == .jsonBody([.key("token")]))
        #expect(c.uses == [.init(step: 1, location: .authorization(scheme: "Bearer"))])
        #expect(c.acceptedByDefault)
        #expect(c.maskedValue.hasPrefix("eyJh") && c.maskedValue.contains("…"))
        #expect(ScenarioBuilder.extraction(c.source, response: nil) == "response.body.token")
        // Credentials became variables, the password a secret.
        #expect(a.constants.map(\.name) == ["email", "password"])
        #expect(a.constants.first { $0.name == "password" }?.isSecret == true)
        #expect(a.constants.first { $0.name == "email" }?.isSecret == false)
    }

    @Test func snakeCaseTokenAndGenericIDsGetResourceNames() {
        let a = analyze([
            ex(0, "POST", "https://api.example.test/oauth/token", resBody: #"{"access_token":"tok_8f3kq9z2m1x7c4v6"}"#),
            ex(1, "POST", "https://api.example.test/carts", headers: [("Authorization", "Bearer tok_8f3kq9z2m1x7c4v6")],
               resBody: #"{"id":"c-77aa91"}"#),
            ex(2, "POST", "https://api.example.test/carts/c-77aa91/items", body: #"{"sku":"x"}"#, type: "application/json",
               resBody: #"{"data":{"id":"ln-55bb02"}}"#),
            ex(3, "DELETE", "https://api.example.test/lines/ln-55bb02"),
            ex(4, "POST", "https://api.example.test/orders", resBody: #"{"order":{"id":"o-9988"}}"#),
            ex(5, "GET", "https://api.example.test/orders/o-9988"),
        ])
        #expect(a.correlations.map(\.name) == ["accessToken", "cartId", "lineId", "orderId"])
        #expect(a.correlations[1].uses == [.init(step: 2, location: .pathSegment(1))])
        #expect(a.correlations[2].source == .jsonBody([.key("data"), .key("id")]))
    }

    @Test func headersLocationAndQuery() throws {
        let a = analyze([
            ex(0, "GET", "https://shop.example.test/session", resHeaders: [("X-CSRF-Token", "csrf-aa11bb22cc33"),
                                                                           ("Set-Cookie", "sid=cookie-value-123456; Path=/"),
                                                                           ("Date", "Thu, 17 Dec 2026 10:00:00 GMT")]),
            ex(1, "POST", "https://shop.example.test/orders", headers: [("X-CSRF-Token", "csrf-aa11bb22cc33")], status: 303,
               resHeaders: [("Location", "https://shop.example.test/orders/ORD-5512?step=pay&ticket=t%2Fq-778899")], resBody: nil),
            ex(2, "GET", "https://shop.example.test/orders/ORD-5512?ticket=t%2Fq-778899", headers: [("Cookie", "sid=cookie-value-123456")]),
        ])
        try #require(a.correlations.map(\.name) == ["csrfToken", "orderId", "ticket"])
        let csrf = a.correlations[0]
        #expect(csrf.source == .header("X-CSRF-Token"))
        #expect(csrf.uses == [.init(step: 1, location: .header("x-csrf-token"))])
        #expect(ScenarioBuilder.extraction(csrf.source, response: nil) == #"response.headers.valueOf("X-CSRF-Token")"#)
        let order = a.correlations[1]
        #expect(order.source == .urlPathSegment(header: "Location", anchor: "orders"))
        #expect(ScenarioBuilder.extraction(order.source, response: nil)
            == #"decodeURIComponent(response.headers.valueOf("Location").match(/\/orders\/([^\/?#]+)/)[1])"#)
        #expect(a.correlations[2].value == "t/q-778899")
        #expect(a.correlations[2].uses == [.init(step: 2, location: .query(name: "ticket", occurrence: 0))])
        // The cookie value is never correlated (the cookie jar sends it).
        #expect(!a.correlations.contains { $0.value.hasPrefix("cookie-value") })
    }

    @Test func htmlHiddenInputAndMeta() throws {
        let html = """
        <html><head><meta name="csrf-token" content="Zx9&amp;k2Lm8Qp4Rt7v"><meta name="viewport" content="width=device-width"></head>
        <body><form><input value="ref-7781aa" type="hidden" name="checkout_ref"><input type="text" name="q" value="tea-search-1"></form></body></html>
        """
        let a = analyze([
            ex(0, "GET", "https://shop.example.test/checkout", resBody: html, resType: "text/html", resource: "document"),
            ex(1, "POST", "https://shop.example.test/pay", headers: [("X-CSRF-Token", "Zx9&k2Lm8Qp4Rt7v")],
               body: "checkout_ref=ref-7781aa&q=tea-search-1", type: "application/x-www-form-urlencoded"),
        ])
        #expect(a.correlations.map(\.name) == ["csrfToken", "checkoutRef"])
        #expect(a.correlations[0].source == .htmlMeta("csrf-token"))
        #expect(a.correlations[1].source == .htmlHiddenInput("checkout_ref"))
        #expect(a.correlations[1].uses == [.init(step: 1, location: .formField(name: "checkout_ref", occurrence: 0))])
        // A visible text input is not a source.
        #expect(!a.correlations.contains { $0.value == "tea-search-1" })
    }

    @Test func echoedValuesAreNotCorrelated() {
        // The client chose the value (sent first); the server echoes it back.
        let a = analyze([
            ex(0, "POST", "https://api.example.test/notes", body: #"{"clientRef":"note-ref-2231"}"#, type: "application/json",
               resBody: #"{"clientRef":"note-ref-2231","id":"n-4455"}"#),
            ex(1, "GET", "https://api.example.test/notes/by-ref/note-ref-2231"),
            ex(2, "GET", "https://api.example.test/notes/n-4455"),
        ])
        #expect(a.correlations.map(\.value) == ["n-4455"])
        #expect(a.correlations.first?.name == "noteId")
    }

    @Test func trivialValuesAreIgnored() {
        let res = #"{"ok":true,"count":12,"price":"19.99","status":"active","type":"application/json","lang":"en","n":"abc","label":"Green Tea Sampler Box"}"#
        let a = analyze([
            ex(0, "GET", "https://api.example.test/info", resBody: res),
            ex(1, "POST", "https://api.example.test/x?count=12&status=active&lang=en", body:
                #"{"ok":true,"price":"19.99","type":"application/json","n":"abc","label":"Green Tea Sampler Box"}"#, type: "application/json"),
        ])
        #expect(a.correlations.isEmpty)
        #expect(CorrelationEngine.classify("abc") == nil)
        #expect(CorrelationEngine.classify("999") == nil)
        #expect(CorrelationEngine.classify("1000") == .numericID)
        #expect(CorrelationEngine.classify("12.50") == nil)
        #expect(CorrelationEngine.classify("pending") == nil)
        #expect(CorrelationEngine.classify("Kettleton Main Street") == nil)
        #expect(CorrelationEngine.classify("text/html") == nil)
        #expect(CorrelationEngine.classify("This is a long description of the product") == nil)
        #expect(CorrelationEngine.classify("Sencha-100") == .identifier)
        #expect(CorrelationEngine.classify("9b2c4f0e-1d3a-4c5b-8e7f-a1b2c3d4e5f6") == .uuid)
        #expect(CorrelationEngine.classify(sampleJWT) == .jwt)
        #expect(CorrelationEngine.classify("aB3dE5fG7hJ9kL1mN") == .token)
        #expect(CorrelationEngine.classify("abcdefghijklmnopqrstuv") == .token) // long letters-only opaque value
        #expect(CorrelationEngine.classify("2026-12-17T10:00:00Z") == .timestamp)
        #expect(CorrelationEngine.classify("1797500000") == .timestamp)
        #expect(CorrelationEngine.classify("1797500000123") == .timestamp)
        #expect(CorrelationEngine.classify("123456789012345678901234567890") == .token)
    }

    @Test func timestampsOnlyWhenReusedAndOffByDefault() {
        let single = analyze([
            ex(0, "GET", "https://api.example.test/a", resBody: #"{"at":"2026-12-17T10:00:00Z"}"#),
            ex(1, "GET", "https://api.example.test/b?since=2026-12-17T10:00:00Z"),
        ])
        #expect(single.correlations.isEmpty)
        let multi = analyze([
            ex(0, "GET", "https://api.example.test/a", resBody: #"{"version":"2026-12-17T10:00:00Z"}"#),
            ex(1, "GET", "https://api.example.test/b?since=2026-12-17T10:00:00Z"),
            ex(2, "PUT", "https://api.example.test/c", headers: [("If-Unmodified-Since", "2026-12-17T10:00:00Z")]),
        ])
        #expect(multi.correlations.count == 1)
        #expect(multi.correlations[0].kind == .timestamp)
        #expect(!multi.correlations[0].acceptedByDefault)
        #expect(multi.correlations[0].uses.count == 2)
    }

    @Test func numericIDsAndRepeatedUses() throws {
        let a = analyze([
            ex(0, "POST", "https://api.example.test/invoices", resBody: #"{"invoiceNumber":40871,"total":12}"#),
            ex(1, "GET", "https://api.example.test/invoices/40871"),
            ex(2, "POST", "https://api.example.test/payments", body: #"{"invoice":40871,"amount":12}"#, type: "application/json"),
            ex(3, "GET", "https://api.example.test/invoices/40871/pdf"),
        ])
        let c = try #require(a.correlations.first)
        #expect(a.correlations.count == 1)
        #expect(c.name == "invoiceNumber")
        #expect(c.kind == .numericID)
        #expect(c.uses.map(\.step) == [1, 2, 3])
        // Written unquoted in JSON bodies.
        let steps = [ex(2, "POST", "https://api.example.test/payments", body: #"{"invoice":40871,"amount":12}"#, type: "application/json")]
        let hosts = ScenarioBuilder.hostVariables(for: steps)
        let built = ScenarioBuilder.build(steps: steps, analysis: CorrelationAnalysis(correlations: [
            Correlation(id: "x", name: "invoiceNumber", value: "40871", kind: .numericID, producerStep: 0,
                        source: .jsonBody([.key("invoiceNumber")]), uses: [.init(step: 0, location: .jsonBody([.key("invoice")]))],
                        acceptedByDefault: true),
        ]), accepted: ["x"], hosts: hosts, options: ScenarioOptions(), sourceName: "t")
        #expect(built.httpText.contains(#""invoice": {{invoiceNumber}},"#))
    }

    @Test func refreshedTokensShareTheName() {
        let a = analyze([
            ex(0, "POST", "https://api.example.test/login", resBody: #"{"token":"tok-first-1234567890"}"#),
            ex(1, "GET", "https://api.example.test/a", headers: [("Authorization", "Bearer tok-first-1234567890")]),
            ex(2, "POST", "https://api.example.test/refresh", headers: [("Authorization", "Bearer tok-first-1234567890")],
               resBody: #"{"token":"tok-second-0987654321"}"#),
            ex(3, "GET", "https://api.example.test/b", headers: [("Authorization", "Bearer tok-second-0987654321")]),
        ])
        #expect(a.correlations.map(\.name) == ["token", "token"])
        #expect(a.correlations.map(\.producerStep) == [0, 2])
    }

    @Test func reservedNamesAreNotReused() {
        let a = analyze([
            ex(0, "POST", "https://api.example.test/login", resBody: #"{"token":"tok-first-1234567890"}"#),
            ex(1, "GET", "https://api.example.test/a", headers: [("Authorization", "Bearer tok-first-1234567890")]),
        ], reserved: ["token", "baseUrl"])
        #expect(a.correlations.map(\.name) == ["token2"])
    }

    @Test func secretsIdentitiesAndConstants() {
        let a = analyze([
            ex(0, "GET", "https://api.example.test/a?api_key=ak-55443322", headers: [("X-Api-Key", "hdr-key-998877"), ("X-Shop", "shop-0042")]),
            ex(1, "POST", "https://api.example.test/b", headers: [("Authorization", "Basic " + Data("svc:pw-1234".utf8).base64EncodedString()),
                                                                 ("X-Shop", "shop-0042")],
               body: "login=tea.lover&pin=4321&note=hello-there-123", type: "application/x-www-form-urlencoded"),
            ex(2, "GET", "https://api.example.test/c", headers: [("Authorization", "Bearer static-token-abcdef123")]),
        ])
        let byName = Dictionary(uniqueKeysWithValues: a.constants.map { ($0.name, $0) })
        #expect(byName["apiKey"]?.isSecret == true)
        #expect(byName["apiKey"]?.value == "ak-55443322")
        #expect(byName["apiKey2"]?.value == "hdr-key-998877")
        #expect(byName["shop"]?.isSecret == false) // a constant sent twice
        #expect(byName["basicUser"]?.isSecret == false)
        #expect(byName["basicPassword"]?.isSecret == true)
        #expect(byName["login"]?.isSecret == false)
        #expect(byName["pin"]?.isSecret == true)
        #expect(byName["authToken"]?.isSecret == true)
        #expect(byName["note"] == nil) // single-use, not a credential: stays literal
    }

    @Test func names() {
        #expect(CorrelationEngine.variableName(fromKey: "access_token") == "accessToken")
        #expect(CorrelationEngine.variableName(fromKey: "X-CSRF-Token") == "csrfToken")
        #expect(CorrelationEngine.variableName(fromKey: "csrf-token") == "csrfToken")
        #expect(CorrelationEngine.variableName(fromKey: "orderID") == "orderID")
        #expect(CorrelationEngine.variableName(fromKey: "ID") == "id")
        #expect(CorrelationEngine.variableName(fromKey: "2fa code") == "v2faCode")
        #expect(CorrelationEngine.variableName(fromKey: "---") == nil)
        #expect(CorrelationEngine.singular("categories") == "category")
        #expect(CorrelationEngine.singular("addresses") == "address")
        #expect(CorrelationEngine.singular("orders") == "order")
        #expect(CorrelationEngine.singular("status") == "status")
    }

    @Test func multipartTextFieldsAndFiles() throws {
        var upload = ex(1, "POST", "https://api.example.test/docs", body: nil, type: "multipart/form-data; boundary=----X")
        upload.formParams = [.init(name: "folder", value: "fld-778812"), .init(name: "file", value: "", fileName: "invoice.pdf", contentType: "application/pdf")]
        let steps = [ex(0, "POST", "https://api.example.test/folders", resBody: #"{"folderId":"fld-778812"}"#), upload]
        var session = RecordingImport(kind: .har, sourceName: "t.har", exchanges: steps)
        session.refresh()
        #expect(session.analysis.correlations.map(\.name) == ["folderId"])
        let text = session.build().httpText
        #expect(text.contains("Content-Type: multipart/form-data; boundary=WebAppBoundary"))
        #expect(text.contains("Content-Disposition: form-data; name=\"folder\"\n\n{{folderId}}"))
        #expect(text.contains("Content-Disposition: form-data; name=\"file\"; filename=\"invoice.pdf\"\nContent-Type: application/pdf\n\n< ./invoice.pdf"))
        #expect(session.build().report.warnings.contains { $0.message.contains("invoice.pdf") })
        // Raw multipart text (Chrome) is parsed the same way.
        let raw = "------X\r\nContent-Disposition: form-data; name=\"folder\"\r\n\r\nfld-778812\r\n------X\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.txt\"\r\nContent-Type: text/plain\r\n\r\nhello\r\n------X--\r\n"
        let fields = MultipartBody.parse(raw, contentType: "multipart/form-data; boundary=----X")
        #expect(fields.map(\.name) == ["folder", "file"])
        #expect(fields[0].value == "fld-778812")
        #expect(fields[1].fileName == "a.txt")
    }
}

// MARK: - Scenario writer

@Suite("Recording: .http scenario writer")
struct ScenarioBuilderTests {
    @Test func fixtureScenario() throws {
        let session = try RecordingFixture.importSession()
        #expect(session.analysis.correlations.map(\.name) == ["sku", "token", "csrfToken", "checkoutRef", "cartId", "orderId"])
        #expect(session.analysis.constants.map(\.name) == ["email", "password"])
        let built = session.build()
        let text = built.httpText
        let parsed = HTTPFileParser().parse(text)
        #expect(parsed.requests.count == 9)
        #expect(parsed.diagnostics.isEmpty)
        // No recorded secrets or server values in the file.
        let rec = try HARParser.parse(RecordingFixture.harData())
        let login = try #require(rec.exchanges.first { $0.url.hasSuffix("/login") && $0.method == "POST" })
        let token = try #require(login.response?.body.flatMap { try? OrderedJSON.parse($0) }?["token"]?.stringValue)
        #expect(!text.contains(token))
        #expect(!text.contains(ShopDemo.password))
        #expect(!text.contains("shop_session"))
        for c in session.analysis.correlations where c.name != "sku" { #expect(!text.contains(c.value), "\(c.name)") }
        // Browser noise headers are gone.
        for h in ["sec-ch-ua", "Sec-Fetch", "User-Agent", "Cookie:", "Accept-Encoding", "Referer", "Host:", "Content-Length"] {
            #expect(!text.contains(h), "\(h)")
        }
        #expect(text.contains("### 6. POST /shop/api/carts/{{cartId}}/items"))
        #expect(text.contains("Authorization: Bearer {{token}}"))
        #expect(text.contains("X-CSRF-Token: {{csrfToken}}"))
        #expect(text.contains("cart_id={{cartId}}&checkout_ref={{checkoutRef}}&payment_method=test-card"))
        #expect(text.contains("GET {{baseUrl}}/shop/api/orders/{{orderId}}"))
        #expect(text.contains("Goal: GET /shop/api/orders/{{orderId}} → 200"))
        #expect(text.contains("WARNING: running this flow again repeats its side effects"))
        // Env files: base URL and e-mail public, the password private.
        let pub = try #require(built.importResult.publicEnvironment)
        #expect(pub.entry("baseUrl", in: "shop") == .value("http://127.0.0.1:4000"))
        #expect(pub.entry("email", in: "shop") == .value(ShopDemo.email))
        #expect(pub.entry("password", in: "shop") == nil)
        #expect(built.importResult.privateEnvironment?.entry("password", in: "shop") == .value(ShopDemo.password))
        #expect(built.variables.map(\.name) == ["baseUrl", "email", "password"])
        #expect(built.summary == "9 requests · 6 correlated · 2 env variables (1 secret)")
    }

    @Test func options() throws {
        var session = try RecordingFixture.importSession()
        session.options.keepUserAgent = true
        session.options.saveResponseExamples = true
        session.options.goal = .none
        session.options.addStatusTests = false
        session.options.stopOnFailure = false
        session.options.freshCookieJar = false
        let cart = try #require(session.analysis.correlations.first { $0.name == "cartId" })
        session.setAccepted(cart.id, false)
        #expect(!session.isAccepted(cart))
        let built = session.build()
        let text = built.httpText
        #expect(text.contains("User-Agent: Mozilla/5.0"))
        #expect(!text.contains("client.test("))
        #expect(!text.contains("@scenario"))
        #expect(!text.contains("{{cartId}}"))
        #expect(text.contains(cart.value)) // rejected: the recorded value stays
        #expect(text.contains("<> ./responses/shop/05-post-shop-api-carts.201.json"))
        #expect(built.importResult.files.count == 10)
        #expect(built.importResult.files.contains { $0.path == "responses/shop/05-post-shop-api-carts.201.json" })
        let parsed = HTTPFileParser().parse(text)
        #expect(parsed.requests.count == 9)
        #expect(parsed.diagnostics.isEmpty)
        session.setAccepted(cart.id, true)
        #expect(session.isAccepted(cart))
    }

    @Test func existingEnvironmentNamesAreRespected() throws {
        var session = try RecordingImport.load(data: RecordingFixture.harData(), name: "kettle-and-leaf.har")
        session.options.environment = "local"
        let pub = try EnvironmentDocument(kind: .publicFile, text: #"{"local": {"baseUrl": "http://localhost:8080", "token": "x"}}"#)
        let priv = try EnvironmentDocument(kind: .privateFile, text: #"{"local": {"password": "other"}}"#)
        session.refresh(publicEnvironment: pub, privateEnvironment: priv)
        #expect(session.hosts.first?.name == "baseUrl2")
        #expect(session.analysis.correlations.contains { $0.name == "token2" })
        #expect(session.analysis.constants.contains { $0.name == "password2" })
        let built = session.build(publicEnvironment: pub, privateEnvironment: priv)
        #expect(built.importResult.publicEnvironment?.entry("baseUrl", in: "local") == .value("http://localhost:8080"))
        #expect(built.importResult.publicEnvironment?.entry("baseUrl2", in: "local") == .value("http://127.0.0.1:4000"))
        // Same origin already in the env: reused.
        let same = try EnvironmentDocument(kind: .publicFile, text: #"{"local": {"baseUrl": "http://127.0.0.1:4000"}}"#)
        session.refresh(publicEnvironment: same)
        #expect(session.hosts.first?.name == "baseUrl")
    }

    @Test func redirectsAndHostNames() {
        let steps = [
            ex(0, "POST", "https://www.example.test/login", status: 302, resHeaders: [("Location", "/home")], resType: "text/html"),
            ex(1, "GET", "https://api.example.test/v1/me"),
            ex(2, "GET", "https://auth.example.test/userinfo"),
        ]
        let hosts = ScenarioBuilder.hostVariables(for: steps)
        #expect(hosts.map(\.name) == ["baseUrl", "apiUrl", "authUrl"])
        let built = ScenarioBuilder.build(steps: steps, analysis: CorrelationAnalysis(), accepted: [], hosts: hosts,
                                          options: ScenarioOptions(), sourceName: "t")
        #expect(built.httpText.contains("# @no-redirect\nPOST {{baseUrl}}/login"))
        #expect(built.httpText.contains("Status 3xx (recorded 302)"))
        #expect(built.httpText.contains("GET {{apiUrl}}/v1/me"))
    }
}
