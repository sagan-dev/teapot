import Foundation
import Testing
@testable import TeapotCore
import TeapotGraphQLDemo

/// The committed HAR fixture (`Fixtures/recording/kettle-and-leaf.har`, also in
/// `samples/recordings/`): a Chrome-style recording of the fictional demo shop on
/// 127.0.0.1:4000 — the real flow plus the usual noise (assets, analytics, a preflight, …).
///
/// Regenerate it (and `samples/shop.http`) with
/// `TEAPOT_WRITE_RECORDING_FIXTURES=1 swift test --filter RecordingFixtureGenerator`.
enum RecordingFixture {
    static var directory: URL { Bundle.module.url(forResource: "Fixtures", withExtension: nil)!.appendingPathComponent("recording") }
    static var harURL: URL { directory.appendingPathComponent("kettle-and-leaf.har") }
    static func harData() throws -> Data { try Data(contentsOf: harURL) }

    static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    /// The scenario import used by the sample and the end-to-end test.
    static func importSession() throws -> RecordingImport {
        var session = try RecordingImport.load(data: harData(), name: "kettle-and-leaf.har")
        session.options.fileName = "shop"
        session.options.environment = "shop"
        session.refresh()
        return session
    }
}

/// Records the demo shop flow like Chrome's "Save all as HAR" would.
struct HARRecorder {
    var entries: [[String: Any]] = []
    var clock = Date(timeIntervalSince1970: 1_797_500_000) // fixed start, 0.4 s apart
    let host: String
    var cookie: String?

    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    init(host: String) { self.host = host }

    static func headerList(_ pairs: [(String, String)]) -> [[String: Any]] { pairs.map { ["name": $0.0, "value": $0.1] } }

    mutating func browserHeaders(fetch: Bool, extra: [(String, String)]) -> [(String, String)] {
        var h: [(String, String)] = [
            ("sec-ch-ua", "\"Chromium\";v=\"131\", \"Not_A Brand\";v=\"24\""), ("sec-ch-ua-mobile", "?0"), ("sec-ch-ua-platform", "\"macOS\""),
            ("User-Agent", Self.userAgent), ("Accept-Encoding", "gzip, deflate, br, zstd"), ("Accept-Language", "en-US,en;q=0.9"),
            ("Sec-Fetch-Site", "same-origin"), ("Sec-Fetch-Mode", fetch ? "cors" : "navigate"), ("Sec-Fetch-Dest", fetch ? "empty" : "document"),
            ("Connection", "keep-alive"), ("Host", host),
        ]
        if fetch { h.append(("Referer", "http://\(host)/shop/checkout")) }
        if let cookie { h.append(("Cookie", cookie)) }
        return h + extra
    }

    mutating func next() -> String {
        clock = clock.addingTimeInterval(0.4)
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: clock)
    }

    /// Sends a real request to the demo server and records it.
    mutating func send(_ method: String, _ path: String, type: String, headers: [(String, String)] = [], body: String? = nil,
                       contentType: String? = nil) async throws -> (status: Int, headers: [String: String], body: String) {
        var req = URLRequest(url: URL(string: "http://\(host)\(path)")!)
        req.httpMethod = method
        var sent = browserHeaders(fetch: type != "document", extra: headers)
        if let contentType { sent.append(("Content-Type", contentType)) }
        if let body { sent.append(("Content-Length", "\(body.utf8.count)")); req.httpBody = Data(body.utf8) }
        for (k, v) in sent where !["Host", "Connection", "Content-Length", "Accept-Encoding"].contains(k) { req.setValue(v, forHTTPHeaderField: k) }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        let (data, response) = try await URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil).data(for: req)
        let http = response as! HTTPURLResponse
        var resHeaders: [String: String] = [:]
        for (k, v) in http.allHeaderFields { resHeaders["\(k)"] = "\(v)" }
        let text = String(decoding: data, as: UTF8.self)
        if let set = http.value(forHTTPHeaderField: "Set-Cookie"), let pair = set.split(separator: ";").first { cookie = String(pair) }
        var request: [String: Any] = ["method": method, "url": "http://\(host)\(path)", "httpVersion": "HTTP/1.1",
                                      "headers": Self.headerList(sent), "queryString": [], "cookies": [], "headersSize": -1,
                                      "bodySize": body?.utf8.count ?? 0]
        if let body { request["postData"] = ["mimeType": contentType ?? "text/plain", "text": body] }
        let mime = http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
        let ordered = ["Content-Type", "Location", "Set-Cookie", "Content-Length", "Connection"].compactMap { k in
            http.value(forHTTPHeaderField: k).map { (k, $0) }
        }
        entries.append([
            "_resourceType": type, "_priority": "High", "cache": [:], "connection": "4711", "serverIPAddress": "127.0.0.1",
            "startedDateTime": next(), "time": 6.2, "request": request,
            "response": ["status": http.statusCode, "statusText": HTTPStatus.reasonPhrase(http.statusCode), "httpVersion": "HTTP/1.1",
                         "headers": Self.headerList(ordered), "cookies": [], "redirectURL": http.value(forHTTPHeaderField: "Location") ?? "",
                         "headersSize": -1, "bodySize": data.count, "_transferSize": data.count + 180,
                         "content": ["size": data.count, "mimeType": mime.components(separatedBy: ";")[0], "text": text]] as [String: Any],
            "timings": ["blocked": 0.4, "dns": -1, "ssl": -1, "connect": -1, "send": 0.1, "wait": 5.3, "receive": 0.4],
        ])
        return (http.statusCode, resHeaders, text)
    }

    /// Noise that a browser records around the flow (never sent anywhere).
    mutating func noise(_ url: String, method: String = "GET", type: String, status: Int = 200, mime: String, body: String? = nil,
                        requestHeaders: [(String, String)] = [], extra: [String: Any] = [:]) {
        var entry: [String: Any] = [
            "_resourceType": type, "cache": [:], "startedDateTime": next(), "time": 3.1,
            "request": ["method": method, "url": url, "httpVersion": "HTTP/1.1", "headers": Self.headerList(requestHeaders),
                        "queryString": [], "cookies": [], "headersSize": -1, "bodySize": 0] as [String: Any],
            "response": ["status": status, "statusText": HTTPStatus.reasonPhrase(status), "httpVersion": "HTTP/1.1", "headers": [],
                         "cookies": [], "redirectURL": "", "headersSize": -1, "bodySize": 0,
                         "content": ["size": body?.utf8.count ?? 0, "mimeType": mime, "text": body ?? ""]] as [String: Any],
            "timings": ["send": 0.1, "wait": 2.0, "receive": 1.0],
        ]
        for (k, v) in extra { entry[k] = v }
        entries.append(entry)
    }

    func har() throws -> Data {
        let root: [String: Any] = ["log": [
            "version": "1.2", "creator": ["name": "WebInspector", "version": "537.36"],
            "pages": [["startedDateTime": "2026-12-17T09:33:20.000Z", "id": "page_1", "title": "http://\(host)/shop/",
                       "pageTimings": ["onContentLoad": 120, "onLoad": 180]]],
            "entries": entries,
        ] as [String: Any]]
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    /// The whole recording: page load, assets, analytics, then login → order.
    static func recordShopFlow(host: String) async throws -> Data {
        var r = HARRecorder(host: host)
        let cdn = "https://cdn.kettle-and-leaf.example"
        _ = try await r.send("GET", "/shop/", type: "document", headers: [("Accept", "text/html,application/xhtml+xml")])
        r.noise("\(cdn)/assets/app.3f9c.css", type: "stylesheet", mime: "text/css", body: "body{font-family:serif}")
        r.noise("\(cdn)/assets/app.81d2.js", type: "script", mime: "application/javascript", body: "console.log('shop')")
        r.noise("\(cdn)/fonts/leaf.woff2", type: "font", mime: "font/woff2")
        r.noise("\(cdn)/img/sencha.webp", type: "image", mime: "image/webp")
        r.noise("data:image/svg+xml;base64,PHN2Zy8+", type: "image", mime: "image/svg+xml")
        r.noise("https://www.googletagmanager.com/gtag/js?id=G-DEMO000", type: "script", mime: "application/javascript")
        r.noise("https://region1.google-analytics.com/g/collect?v=2&tid=G-DEMO000&en=page_view", method: "POST", type: "ping", status: 204,
                mime: "text/plain")
        r.noise("chrome-extension://abcdefghijklmnop/inject.js", type: "script", mime: "application/javascript")
        r.noise("http://\(host)/shop/favicon.ico", type: "image", status: 404, mime: "image/x-icon")
        _ = try await r.send("GET", "/shop/api/products", type: "fetch", headers: [("Accept", "application/json")])
        r.noise("http://\(host)/shop/api/login", method: "OPTIONS", type: "preflight", status: 204, mime: "text/plain",
                requestHeaders: [("Access-Control-Request-Method", "POST"), ("Access-Control-Request-Headers", "content-type"),
                                 ("Origin", "http://\(host)")])
        let login = try await r.send("POST", "/shop/api/login", type: "fetch",
                                     headers: [("Accept", "application/json"), ("Origin", "http://\(host)")],
                                     body: #"{"email":"\#(ShopDemo.email)","password":"\#(ShopDemo.password)"}"#, contentType: "application/json")
        let bearer = ((try? JSONSerialization.jsonObject(with: Data(login.body.utf8))) as? [String: Any])?["token"] as? String ?? ""
        let page = try await r.send("GET", "/shop/checkout", type: "document", headers: [("Accept", "text/html")])
        let csrf = HTMLScan.tags("meta", in: page.body).first { $0["name"] == "csrf-token" }?["content"] ?? ""
        let ref = HTMLScan.tags("input", in: page.body).first { $0["name"] == "checkout_ref" }?["value"] ?? ""
        r.noise("ws://\(host)/shop/live", type: "websocket", status: 101, mime: "", requestHeaders: [("Upgrade", "websocket")])
        r.noise("http://\(host)/shop/sw-cache/menu.json", type: "fetch", mime: "application/json", body: "{\"cached\":true}",
                extra: ["response": ["status": 200, "statusText": "OK", "httpVersion": "HTTP/1.1", "headers": [], "cookies": [],
                                     "redirectURL": "", "headersSize": -1, "bodySize": 0, "_fetchedViaServiceWorker": true,
                                     "content": ["size": 15, "mimeType": "application/json", "text": "{\"cached\":true}"]] as [String: Any]])
        let api: [(String, String)] = [("Accept", "application/json"), ("Authorization", "Bearer \(bearer)"), ("X-CSRF-Token", csrf),
                                       ("Origin", "http://\(host)")]
        let cart = try await r.send("POST", "/shop/api/carts", type: "fetch", headers: api, body: "{}", contentType: "application/json")
        let cartID = ((try? JSONSerialization.jsonObject(with: Data(cart.body.utf8))) as? [String: Any])?["id"] as? String ?? ""
        r.noise("https://region1.google-analytics.com/g/collect?v=2&tid=G-DEMO000&en=add_to_cart", method: "POST", type: "ping",
                status: 204, mime: "text/plain")
        _ = try await r.send("POST", "/shop/api/carts/\(cartID)/items", type: "fetch", headers: api,
                             body: #"{"sku":"SENCHA-100","quantity":2}"#, contentType: "application/json")
        _ = try await r.send("PUT", "/shop/api/carts/\(cartID)/address", type: "fetch", headers: api,
                             body: #"{"name":"Tea Lover","street":"1 Teapot Lane","city":"Kettleton","postalCode":"00-418","country":"PL"}"#,
                             contentType: "application/json")
        let order = try await r.send("POST", "/shop/api/orders", type: "fetch", headers: api,
                                     body: "cart_id=\(cartID)&checkout_ref=\(ref)&payment_method=test-card",
                                     contentType: "application/x-www-form-urlencoded")
        let orderID = ((try? JSONSerialization.jsonObject(with: Data(order.body.utf8))) as? [String: Any])?["orderId"] as? String ?? ""
        _ = try await r.send("GET", "/shop/api/orders/\(orderID)", type: "fetch",
                             headers: [("Accept", "application/json"), ("Authorization", "Bearer \(bearer)")])
        r.noise("https://o0.ingest.sentry.io/api/1/envelope/", method: "POST", type: "fetch", status: 200, mime: "application/json")
        return try r.har()
    }
}

@Suite("Recording fixture generator", .serialized)
struct RecordingFixtureGenerator {
    /// Writes the fixture, `samples/recordings/` and `samples/shop.http` when asked to.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TEAPOT_WRITE_RECORDING_FIXTURES"] != nil))
    func writeFixtures() async throws {
        let server = try GraphQLDemoServer.teaShop(samples: GraphQLSamples.directory)
        let port = try await server.start()
        defer { server.stop() }
        var data = try await HARRecorder.recordShopFlow(host: "127.0.0.1:\(port)")
        data = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "127.0.0.1:\(port)", with: "127.0.0.1:4000").utf8)
        let root = RecordingFixture.repositoryRoot
        let fixture = root.appendingPathComponent("Packages/TeapotCore/Tests/TeapotCoreTests/Fixtures/recording/kettle-and-leaf.har")
        try FileManager.default.createDirectory(at: fixture.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fixture)
        let samples = root.appendingPathComponent("samples")
        try FileManager.default.createDirectory(at: samples.appendingPathComponent("recordings"), withIntermediateDirectories: true)
        try data.write(to: samples.appendingPathComponent("recordings/kettle-and-leaf.har"))
        var session = try RecordingImport.load(data: data, name: "kettle-and-leaf.har")
        session.options.fileName = "shop"
        session.options.environment = "shop"
        session.refresh()
        let built = session.build()
        try built.httpText.write(to: samples.appendingPathComponent("shop.http"), atomically: true, encoding: .utf8)
    }
}
