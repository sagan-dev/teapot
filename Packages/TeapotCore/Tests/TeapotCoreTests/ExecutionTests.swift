import Foundation
import Testing
@testable import TeapotCore

@Suite("HTTP execution against a local server", .serialized)
struct ExecutionTests {
    static func route(_ req: TestServer.Request) -> TestServer.Response {
        switch (req.method, req.path) {
        case ("GET", "/json"):
            return .init(status: 200, headers: ["Content-Type": "application/json"], body: Data(#"{"zeta":1,"alpha":[true,null]}"#.utf8))
        case ("POST", "/echo"):
            let obj: [String: Any] = [
                "method": req.method,
                "contentType": req.headers["content-type"] ?? "",
                "auth": req.headers["authorization"] ?? "",
                "userAgent": req.headers["user-agent"] ?? "",
                "body": String(data: req.body, encoding: .utf8) ?? "",
            ]
            let data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
            return .init(status: 201, headers: ["Content-Type": "application/json", "X-Teapot": "short and stout"], body: data)
        case ("GET", "/redirect"):
            return .init(status: 302, headers: ["Location": "/json"])
        case ("GET", "/slow"):
            return .init(status: 200, body: Data("late".utf8), delay: 2)
        case ("GET", "/teapot"):
            return .init(status: 418, body: Data("I'm a teapot".utf8))
        default:
            return .init(status: 404)
        }
    }

    /// Parses `text`, builds the first request against a fresh server and runs it.
    func run(_ text: String, settings: ExecutionSettings = .init()) async throws -> HTTPResponseRecord {
        let server = try TestServer(handler: Self.route)
        let port = try await server.start()
        defer { server.stop() }
        let file = HTTPFileParser().parse(text)
        let builder = RequestBuilder(
            resolver: VariableResolver(fileVariables: file.variables, environment: ["host": "http://127.0.0.1:\(port)", "token": "t-123"]),
            baseDirectory: nil
        )
        let prepared = try builder.build(file.requests[0])
        return try await HTTPExecutor().execute(prepared, settings: settings)
    }

    @Test func getJSON() async throws {
        let r = try await run("GET {{host}}/json")
        #expect(r.statusCode == 200)
        #expect(r.contentType == "application/json")
        #expect(r.isJSON)
        #expect(r.bodySize == 30)
        #expect(r.headersSize > 0)
        #expect(r.duration > 0)
        #expect(r.duration < 10)
        #expect(JSONFormatter.prettyPrint(r.body) == "{\n  \"zeta\": 1,\n  \"alpha\": [\n    true,\n    null\n  ]\n}")
        #expect(r.rawText.hasPrefix("HTTP/1.1 200 OK"))
    }

    @Test func postWithHeadersAndBody() async throws {
        let r = try await run("""
        ### Echo
        POST {{host}}/echo
        Content-Type: application/json
        Authorization: Bearer {{token}}

        {"count": 1}
        """)
        #expect(r.statusCode == 201)
        #expect(r.header("x-teapot") == "short and stout")
        let obj = try JSONSerialization.jsonObject(with: r.body) as? [String: String]
        #expect(obj?["method"] == "POST")
        #expect(obj?["contentType"] == "application/json")
        #expect(obj?["auth"] == "Bearer t-123")
        #expect(obj?["userAgent"] == HTTPExecutor.defaultUserAgent)
        #expect(obj?["body"] == #"{"count": 1}"#)
    }

    @Test func followsRedirectsByDefault() async throws {
        let r = try await run("GET {{host}}/redirect")
        #expect(r.statusCode == 200)
        #expect(r.redirects.map(\.path) == ["/json"])
        #expect(r.finalURL?.path == "/json")
    }

    @Test func noRedirectTagStopsAtThe3xx() async throws {
        let r = try await run("# @no-redirect\nGET {{host}}/redirect")
        #expect(r.statusCode == 302)
        #expect(r.header("Location") == "/json")
        #expect(r.redirects.isEmpty)
    }

    @Test func settingsCanDisableRedirects() async throws {
        let r = try await run("GET {{host}}/redirect", settings: .init(followRedirects: false))
        #expect(r.statusCode == 302)
    }

    @Test func timeoutFails() async throws {
        await #expect(throws: HTTPExecutionError.self) {
            _ = try await run("GET {{host}}/slow", settings: .init(timeout: 0.5))
        }
    }

    @Test func timeoutTagOverridesSettings() async throws {
        await #expect(throws: HTTPExecutionError.self) {
            _ = try await run("# @timeout 0.5\nGET {{host}}/slow", settings: .init(timeout: 30))
        }
    }

    @Test func nonSuccessStatusIsAResponseNotAnError() async throws {
        let r = try await run("GET {{host}}/teapot")
        #expect(r.statusCode == 418)
        #expect(r.bodyText == "I'm a teapot")
        #expect(r.reasonPhrase == "I'm a teapot")
        #expect(r.isJSON == false)
    }

    @Test func connectionRefusedIsATransportError() async throws {
        // Bind a server, stop it, then hit the now-closed port.
        let server = try TestServer(handler: Self.route)
        let port = try await server.start()
        server.stop()
        try await Task.sleep(for: .milliseconds(100))
        let prepared = PreparedRequest(method: "GET", url: URL(string: "http://127.0.0.1:\(port)/json")!)
        await #expect(throws: HTTPExecutionError.self) {
            _ = try await HTTPExecutor().execute(prepared, settings: .init(timeout: 5))
        }
    }
}

@Suite("JSON formatter and highlighter")
struct FormatterTests {
    @Test func preservesKeyOrderAndStrings() {
        let s = JSONFormatter.prettyPrint(#"{"b":"x,{y}:\"z\"","a":[],"c":{}}"#)
        #expect(s == "{\n  \"b\": \"x,{y}:\\\"z\\\"\",\n  \"a\": [],\n  \"c\": {}\n}")
    }

    @Test func invalidJSONReturnsNil() {
        #expect(JSONFormatter.prettyPrint("{nope") == nil)
        #expect(JSONFormatter.prettyPrint("<html>") == nil)
    }

    @Test func highlighterFindsMainTokenKinds() {
        let text = """
        ### Create
        # @name create
        POST {{host}}/items HTTP/1.1
        Content-Type: application/json

        {"name": "teapot", "size": 2, "hot": true, "id": "{{id}}"}

        > {%
        client.log(1)
        %}
        """
        let tokens = SyntaxHighlighter.tokens(for: text)
        let ns = text as NSString
        func texts(_ kind: SyntaxToken.Kind) -> [String] {
            tokens.filter { $0.kind == kind }.map { ns.substring(with: $0.range) }
        }
        #expect(texts(.separator) == ["### Create"])
        #expect(texts(.tag) == ["# @name create"])
        #expect(texts(.method) == ["POST"])
        #expect(texts(.url) == ["{{host}}/items"])
        #expect(texts(.httpVersion) == ["HTTP/1.1"])
        #expect(texts(.headerName) == ["Content-Type"])
        #expect(texts(.variable) == ["{{host}}", "{{id}}"])
        #expect(texts(.jsonKey) == [#""name""#, #""size""#, #""hot""#, #""id""#])
        #expect(texts(.jsonNumber) == ["2"])
        #expect(texts(.jsonLiteral) == ["true"])
        #expect(texts(.scriptDelimiter) == ["> {%", "%}"])
        #expect(texts(.script) == ["client.log(1)"])
    }
}
