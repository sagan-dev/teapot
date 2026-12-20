import Foundation
import Testing
@testable import TeapotCore

@Suite("Mock server: routes from .http files")
struct MockHTTPRouteTests {
    func routes(_ text: String, base: URL? = nil, variables: [String: String] = [:], extra: [URL] = []) -> ([MockRoute], [MockRouteBuilder.Problem]) {
        var problems: [MockRouteBuilder.Problem] = []
        let file = HTTPFileParser().parse(text)
        let r = MockRouteBuilder.routes(file: file, text: text, relativePath: "teas.http", baseDirectory: base,
                                        variables: variables, extraDirectories: extra, problems: &problems)
        return (r, problems)
    }

    @Test func pathOfURLDropsSchemeHostQueryAndHostVariable() {
        #expect(MockRouteBuilder.path(ofURL: "https://api.example.com/v1/teas?limit=2") == "/v1/teas")
        #expect(MockRouteBuilder.path(ofURL: "{{host}}/teas/{{id}}") == "/teas/{{id}}")
        #expect(MockRouteBuilder.path(ofURL: "localhost:8080/teas") == "/teas")
        #expect(MockRouteBuilder.path(ofURL: "/teas#top") == "/teas")
        #expect(MockRouteBuilder.path(ofURL: "https://example.com") == "/")
        #expect(MockRouteBuilder.path(ofURL: "{{baseUrl}}/teas", variables: ["baseUrl": "http://127.0.0.1:8080/api"]) == "/api/teas")
    }

    @Test func inlineMockWithHeadersAndJSONBody() throws {
        let text = """
        ### Get tea
        # @mock 200
        # | Content-Type: application/json
        # | X-Brew: green
        # |
        # | {"id": 1, "name": "Sencha"}
        GET {{host}}/teas/{{id}}
        """
        let (routes, problems) = routes(text)
        #expect(problems.isEmpty)
        let route = try #require(routes.first)
        #expect(route.method == "GET")
        #expect(route.pattern.template == "/teas/{{id}}")
        guard case .fixed(let r) = route.body else { Issue.record("not fixed"); return }
        #expect(r.status == 200)
        #expect(r.headers.map(\.name) == ["Content-Type", "X-Brew"])
        #expect(r.bodyText == #"{"id": 1, "name": "Sencha"}"#)
        #expect(route.summary == "200 · inline")
        #expect(route.source == .http(file: "teas.http", request: "Get tea", line: 7))
    }

    @Test func inlineBodyWithoutHeadersGetsAContentType() throws {
        let text = """
        ###
        # @mock 201
        # | {"id": 42}
        POST /orders
        """
        let route = try #require(routes(text).0.first)
        guard case .fixed(let r) = route.body else { Issue.record("not fixed"); return }
        #expect(r.status == 201)
        #expect(r.contentType == "application/json")
        #expect(r.bodyText == #"{"id": 42}"#)
    }

    @Test func statusOnlyMockAndBadStatus() {
        let text = """
        ### Missing
        # @mock 404
        GET /teas/0

        ### Broken
        # @mock teapot
        GET /teas/1
        """
        let (routes, problems) = routes(text)
        #expect(routes.count == 1)
        #expect(routes.first?.fixedStatus == 404)
        #expect(problems.count == 1)
        #expect(problems.first?.message.contains("not an HTTP status") == true)
    }

    @Test func requestsWithoutResponsesAreNotRoutes() {
        #expect(routes("GET https://example.com/teas\n").0.isEmpty)
        #expect(routes("GRAPHQL /graphql\n# @mock 200\n\nquery { teas { id } }\n").0.isEmpty)
    }

    @Test func jetBrainsResponseReferenceUsesStatusFromFileName() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"teas":[]}"#.utf8).write(to: dir.appendingPathComponent("2026-01-01T120000.200.json"))
        try Data("missing".utf8).write(to: dir.appendingPathComponent("2026-01-02T090000.404.txt"))
        let text = """
        ### List
        GET {{host}}/teas

        <> 2026-01-01T120000.200.json
        <> 2026-01-02T090000.404.txt

        ### Gone
        GET {{host}}/gone

        <> ./2026-01-02T090000.404.txt
        """
        let (routes, problems) = routes(text, base: dir)
        #expect(problems.isEmpty)
        #expect(routes.count == 2)
        guard case .fixed(let list) = routes[0].body, case .fixed(let gone) = routes[1].body else { Issue.record("not fixed"); return }
        #expect(list.status == 200)
        #expect(list.contentType == "application/json")
        #expect(list.bodyText == #"{"teas":[]}"#)
        #expect(gone.status == 404)
        #expect(gone.contentType == "text/plain; charset=utf-8")
    }

    @Test func responseReferenceIsAlsoFoundInExtraDirectories() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mock-\(UUID().uuidString)")
        let idea = dir.appendingPathComponent(".idea/httpRequests")
        try FileManager.default.createDirectory(at: idea, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("<ok/>".utf8).write(to: idea.appendingPathComponent("2026-01-01T120000.201.xml"))
        let (routes, problems) = routes("POST /teas\n\n<> 2026-01-01T120000.201.xml\n", base: dir, extra: [idea])
        #expect(problems.isEmpty)
        #expect(routes.first?.fixedStatus == 201)
    }

    @Test func missingResponseFileIsAProblem() {
        let (routes, problems) = routes("GET /teas\n\n<> nowhere.200.json\n", base: FileManager.default.temporaryDirectory)
        #expect(routes.isEmpty)
        #expect(problems.first?.message == "Response file nowhere.200.json not found.")
    }

    @Test func mockDirectiveWithFileOverridesStatus() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"error":"sold out"}"#.utf8).write(to: dir.appendingPathComponent("sold-out.json"))
        let text = """
        ###
        # @mock 409 ./sold-out.json
        POST /orders

        <> ignored.200.json
        """
        let (routes, problems) = routes(text, base: dir)
        #expect(problems.isEmpty)
        #expect(routes.first?.fixedStatus == 409)
        #expect(routes.first?.summary == "409 · sold-out.json")
    }

    @Test func statusInFileNames() {
        #expect(MockRouteBuilder.status(inFileName: "2026-01-01T120000.200.json") == 200)
        #expect(MockRouteBuilder.status(inFileName: "2026-01-01T120000.418.txt") == 418)
        #expect(MockRouteBuilder.status(inFileName: "tea.json") == nil)
        #expect(MockRouteBuilder.status(inFileName: "x.999.json") == nil)
    }
}

@Suite("Mock server: matching")
struct MockRouterTests {
    func fixed(_ method: String, _ path: String, _ status: Int, _ body: String = "") -> MockRoute {
        MockRoute(method: method, pattern: MockPathPattern(template: path), source: .http(file: "t.http", request: path, line: 1),
                  body: .fixed(MockResponse(status: status, body: Data(body.utf8))), summary: "\(status)")
    }

    @Test func patternsMatchLiteralWildcardAndPartialSegments() {
        let p = MockPathPattern(template: "/teas/{{id}}/brew-{{n}}")
        #expect(p.matches(["teas", "7", "brew-3"]))
        #expect(!p.matches(["teas", "7", "steep-3"]))
        #expect(!p.matches(["teas", "7"]))
        #expect(MockPathPattern(template: "/teas/{id}").segments == [.literal("teas"), .wildcard])
        #expect(MockPathPattern.segments(ofRequestPath: "/tea%20pots/1?x=1") == ["tea pots", "1"])
    }

    @Test func mostSpecificRouteWins() {
        let router = MockRouter(routes: [fixed("GET", "/teas/{{id}}", 200, "one"), fixed("GET", "/teas/featured", 200, "featured")])
        #expect(router.respond(to: MockRequest(method: "GET", target: "/teas/featured")).response.bodyText == "featured")
        #expect(router.respond(to: MockRequest(method: "GET", target: "/teas/9")).response.bodyText == "one")
    }

    @Test func methodMustMatchAndHeadUsesGetWithoutBody() {
        let router = MockRouter(routes: [fixed("GET", "/teas", 200, "list")])
        #expect(router.respond(to: MockRequest(method: "POST", target: "/teas")).response.status == 404)
        let head = router.respond(to: MockRequest(method: "HEAD", target: "/teas"))
        #expect(head.response.status == 200)
        #expect(head.response.body.isEmpty)
    }

    @Test func preferCodePicksAmongEquallySpecificRoutes() {
        let router = MockRouter(routes: [fixed("GET", "/teas/{{id}}", 200, "ok"), fixed("GET", "/teas/{{id}}", 404, "missing")])
        #expect(router.respond(to: MockRequest(method: "GET", target: "/teas/1")).response.status == 200)
        let r = router.respond(to: MockRequest(method: "GET", target: "/teas/1", headers: [HTTPHeader(name: "Prefer", value: "code=404")]))
        #expect(r.response.status == 404)
    }

    @Test func unmatchedRequestListsRoutes() throws {
        let r = MockRouter(routes: [fixed("GET", "/teas", 200)]).respond(to: MockRequest(method: "GET", target: "/coffee?x=1"))
        #expect(r.response.status == 404)
        #expect(r.route == nil)
        let json = try SpecValue.parseJSON(r.response.bodyText)
        #expect(json["error"]?.string == "No mock for GET /coffee")
        #expect(json["routes"]?.array?.first?.string == "GET /teas")
    }

    @Test func corsPreflightIsAnswered() {
        let r = MockRouter(routes: []).respond(to: MockRequest(method: "OPTIONS", target: "/teas", headers: [
            HTTPHeader(name: "Access-Control-Request-Method", value: "POST"),
            HTTPHeader(name: "Access-Control-Request-Headers", value: "content-type"),
        ]))
        #expect(r.response.status == 204)
        #expect(r.response.headers.contains { $0.name == "Access-Control-Allow-Headers" && $0.value == "content-type" })
    }

    @Test func requestParsing() {
        guard case .incomplete = MockServer.parse(Data("GET / HTTP/1.1\r\nHost: x\r\n".utf8)) else { Issue.record("expected incomplete"); return }
        guard case .incomplete = MockServer.parse(Data("POST / HTTP/1.1\r\nContent-Length: 4\r\n\r\nab".utf8)) else { Issue.record("expected incomplete"); return }
        guard case .complete(let r) = MockServer.parse(Data("POST /orders?x=1 HTTP/1.1\r\nContent-Length: 2\r\nPrefer: code=201\r\n\r\nhi".utf8)) else {
            Issue.record("expected complete"); return
        }
        #expect(r.method == "POST")
        #expect(r.target == "/orders?x=1")
        #expect(r.body == Data("hi".utf8))
        #expect(r.preferences["code"] == "201")
        guard case .invalid = MockServer.parse(Data("NONSENSE\r\n\r\n".utf8)) else { Issue.record("expected invalid"); return }
    }

    @Test func serializedResponseHasLengthAndCORS() {
        let data = MockServer.serialize(MockResponse(status: 201, headers: [HTTPHeader(name: "Content-Type", value: "application/json")], body: Data("{}".utf8)))
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 201 Created\r\n"))
        #expect(text.contains("Content-Length: 2\r\n"))
        #expect(text.contains("Access-Control-Allow-Origin: *\r\n"))
        #expect(text.hasSuffix("\r\n\r\n{}"))
    }
}

@Suite("Mock server: OpenAPI")
struct MockOpenAPITests {
    static let spec = """
    openapi: 3.1.0
    info: { title: Tea Shop, version: "1.0" }
    servers:
      - url: https://api.example.com/v1
    paths:
      /teas/{id}:
        get:
          operationId: getTea
          parameters:
            - { name: id, in: path, required: true, schema: { type: integer } }
          responses:
            "200":
              description: A tea
              content:
                application/json:
                  examples:
                    sencha: { value: { id: 1, name: Sencha } }
                    gyokuro: { value: { id: 2, name: Gyokuro } }
            "404":
              description: Not found
              content:
                application/problem+json:
                  schema:
                    type: object
                    properties:
                      title: { type: string, example: Not Found }
                      status: { type: integer, example: 404 }
      /teas:
        post:
          operationId: addTea
          responses:
            "201":
              description: Created
              content:
                application/json:
                  schema:
                    type: object
                    properties:
                      id: { type: integer }
                      name: { type: string, example: Matcha }
        delete:
          operationId: clearTeas
          responses:
            "204": { description: Gone }
    """

    func router() throws -> MockRouter {
        let doc = try OpenAPIParser().parse(text: Self.spec)
        return MockRouter(routes: MockRouteBuilder.routes(openAPI: doc, collection: "Tea Shop"))
    }

    @Test func operationsAreMountedWithAndWithoutServerPath() throws {
        let r = try router()
        #expect(Set(r.routes.map { "\($0.method) \($0.pattern.template)" }) == [
            "GET /teas/{id}", "GET /v1/teas/{id}", "POST /teas", "POST /v1/teas", "DELETE /teas", "DELETE /v1/teas",
        ])
        #expect(r.respond(to: MockRequest(method: "GET", target: "/v1/teas/1")).response.status == 200)
    }

    @Test func firstExampleOfFirst2xxResponse() throws {
        let r = try router().respond(to: MockRequest(method: "GET", target: "/teas/5"))
        #expect(r.response.status == 200)
        #expect(r.response.contentType == "application/json")
        let json = try SpecValue.parseJSON(r.response.bodyText)
        #expect(json["name"]?.string == "Sencha")
        #expect(r.note == "OpenAPI · 200 · example \"sencha\"")
        #expect(r.route?.source == .openAPI(collection: "Tea Shop", operation: "getTea"))
    }

    @Test func preferExampleAndCode() throws {
        let router = try router()
        let named = router.respond(to: MockRequest(method: "GET", target: "/teas/5", headers: [HTTPHeader(name: "Prefer", value: "example=gyokuro")]))
        #expect(try SpecValue.parseJSON(named.response.bodyText)["name"]?.string == "Gyokuro")
        let missing = router.respond(to: MockRequest(method: "GET", target: "/teas/5", headers: [HTTPHeader(name: "Prefer", value: "code=404")]))
        #expect(missing.response.status == 404)
        #expect(missing.response.contentType == "application/problem+json")
        #expect(try SpecValue.parseJSON(missing.response.bodyText)["title"]?.string == "Not Found")
        #expect(missing.note.hasSuffix("schema sample"))
    }

    @Test func schemaSampleAndNoContent() throws {
        let router = try router()
        let created = router.respond(to: MockRequest(method: "POST", target: "/teas"))
        #expect(created.response.status == 201)
        #expect(try SpecValue.parseJSON(created.response.bodyText)["name"]?.string == "Matcha")
        let gone = router.respond(to: MockRequest(method: "DELETE", target: "/teas"))
        #expect(gone.response.status == 204)
        #expect(gone.response.body.isEmpty)
    }

    @Test func statusKeys() {
        #expect(MockRouter.statusCode("201", preferred: nil) == 201)
        #expect(MockRouter.statusCode("4XX", preferred: nil) == 400)
        #expect(MockRouter.statusCode("default", preferred: "503") == 503)
        #expect(MockRouter.statusCode("default", preferred: nil) == 200)
    }
}

@Suite("Mock server: over the network")
struct MockServerNetworkTests {
    @Test func servesRoutesOnLoopbackAndLogsRequests() async throws {
        let log = MockLogCollector()
        let route = MockRoute(method: "GET", pattern: MockPathPattern(template: "/teas/{{id}}"),
                              source: .http(file: "teas.http", request: "Get tea", line: 3),
                              body: .fixed(MockResponse(status: 200, headers: [HTTPHeader(name: "Content-Type", value: "application/json")],
                                                        body: Data(#"{"id":1}"#.utf8))),
                              summary: "200 · inline")
        let server = try MockServer(port: 0, routes: [route]) { log.add($0) }
        let port = try await server.start()
        defer { server.stop() }
        #expect(port > 0)

        let session = URLSession(configuration: .ephemeral)
        let (data, response) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/teas/1")!)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(http.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(http.value(forHTTPHeaderField: "X-Teapot-Mock") == "1")
        #expect(String(decoding: data, as: UTF8.self) == #"{"id":1}"#)

        var post = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/nothing")!)
        post.httpMethod = "POST"
        post.httpBody = Data(#"{"a":1}"#.utf8)
        let (_, missing) = try await session.data(for: post)
        #expect((missing as? HTTPURLResponse)?.statusCode == 404)

        // Routes can be replaced while running.
        server.update(routes: [])
        let (_, after) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/teas/1")!)
        #expect((after as? HTTPURLResponse)?.statusCode == 404)

        for _ in 0..<50 where log.entries.count < 3 { try await Task.sleep(for: .milliseconds(20)) }
        let entries = log.entries
        #expect(entries.count == 3)
        #expect(entries.first?.route == "GET /teas/{{id}}")
        #expect(entries.first?.source == "teas.http:3 · Get tea")
        #expect(entries.dropFirst().first?.status == 404)
    }

    @Test func invalidPortIsRejected() {
        #expect(throws: MockServerError.invalidPort(80)) { try MockServer(port: 80, routes: []) }
        #expect(throws: MockServerError.invalidPort(70000)) { try MockServer(port: 70000, routes: []) }
    }

    @Test func busyPortReportsAnError() async throws {
        let first = try MockServer(port: 0, routes: [])
        let port = try await first.start()
        defer { first.stop() }
        let second = try MockServer(port: Int(port), routes: [])
        await #expect(throws: MockServerError.self) { _ = try await second.start() }
        second.stop()
    }
}

final class MockLogCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var _entries: [MockLogEntry] = []
    var entries: [MockLogEntry] { lock.withLock { _entries } }
    func add(_ e: MockLogEntry) { lock.withLock { _entries.append(e) } }
}

@Suite("Mock server: samples")
struct MockSampleTests {
    static let samples = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("samples")

    @Test func mockSampleAnswersFromDirectivesResponseFilesAndOpenAPI() throws {
        let text = try String(contentsOf: Self.samples.appendingPathComponent("mock.http"), encoding: .utf8)
        let file = HTTPFileParser().parse(text)
        var problems: [MockRouteBuilder.Problem] = []
        var routes = MockRouteBuilder.routes(file: file, text: text, relativePath: "mock.http", baseDirectory: Self.samples, problems: &problems)
        #expect(problems.isEmpty)
        #expect(routes.map { "\($0.method) \($0.pattern.template)" } == ["GET /teas", "POST /coffee", "GET /teas/99", "GET /teapot.html"])
        let spec = try OpenAPIParser().parse(fileAt: Self.samples.appendingPathComponent("teashop.openapi.yaml"))
        routes += MockRouteBuilder.routes(openAPI: spec, collection: "Tea Shop")
        let router = MockRouter(routes: routes)

        let teas = router.respond(to: MockRequest(method: "GET", target: "/teas"))
        #expect(teas.response.status == 200)
        #expect(try SpecValue.parseJSON(teas.response.bodyText)["items"]?.array?.count == 3)
        // The inline answer is what the spec describes, so the sample shows no spec issue.
        let listTeas = try #require(spec.operation(id: "GET /teas"))
        #expect(SpecCheck.response(status: 200, contentType: teas.response.contentType, body: teas.response.bodyText, operation: listTeas).isEmpty)
        #expect(router.respond(to: MockRequest(method: "POST", target: "/coffee")).response.status == 418)
        let page = router.respond(to: MockRequest(method: "GET", target: "/teapot.html"))
        #expect(page.response.contentType == "text/html; charset=utf-8")
        #expect(MarkupFormatter.format(page.response.bodyText)?.contains("\n    <title>418 I'm a teapot</title>\n") == true)
        let missing = router.respond(to: MockRequest(method: "GET", target: "/teas/99"))
        #expect(missing.response.status == 404)
        #expect(try SpecValue.parseJSON(missing.response.bodyText)["title"]?.string == "Tea not found")
        // A literal route beats the OpenAPI template `/teas/{teaId}`; other ids use the spec.
        #expect(router.respond(to: MockRequest(method: "GET", target: "/teas/7")).route?.source == .openAPI(collection: "Tea Shop", operation: "getTea"))
        let order = router.respond(to: MockRequest(method: "GET", target: "/orders/ord_8K2Q"))
        #expect(order.response.status == 200)
        #expect(order.response.contentType == "application/json")
        #expect(router.respond(to: MockRequest(method: "GET", target: "/kombucha")).response.status == 404)
    }
}
