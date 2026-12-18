import Foundation
import Testing
@testable import TeapotCore

/// M13: parameters and headers turned off and on by commenting their lines out (Form ↔ `.http`).
@Suite("Form: disabled parameters and headers")
struct RequestToggleTests {
    private func apply(_ e: RequestFormEdit, _ text: String, request: Int = 0) throws -> String {
        try RequestFormEditor.apply(e, toRequest: request, in: text)
    }

    @Test func commentedHeaderIsDisabledAndNotSent() throws {
        let text = """
        GET {{host}}/teas
        Accept: application/json
        # X-Debug: 1
        // X-Trace: {{$uuid}}
        # TODO: remove this
        # just a note

        """
        let form = try #require(RequestForm(text: text, requestIndex: 0))
        #expect(form.headers == [.init(name: "Accept", value: "application/json")])
        #expect(form.disabledHeaders == [.init(name: "X-Debug", value: "1"), .init(name: "X-Trace", value: "{{$uuid}}")])
        #expect(form.headerLines == [2])
        #expect(form.disabledHeaderLines == [3, 4])
        // The parser (and so the request that is sent) has only the enabled header.
        #expect(HTTPFileParser().parse(text).requests[0].headers.map(\.name) == ["Accept"])
    }

    @Test func headerTogglesInPlace() throws {
        let text = "GET {{host}}/teas\nAccept: application/json\nX-Debug: 1\n\n### next\nGET /b\n"
        let off = try apply(.disableHeader(1), text)
        #expect(off == "GET {{host}}/teas\nAccept: application/json\n# X-Debug: 1\n\n### next\nGET /b\n")
        let form = try #require(RequestForm(text: off, requestIndex: 0))
        #expect(form.headers.map(\.name) == ["Accept"])
        #expect(form.disabledHeaders.map(\.name) == ["X-Debug"])
        // Back on: exactly the original text.
        #expect(try apply(.enableHeader(0), off) == text)
        // `//` comments and extra spaces are removed too.
        let slashes = "GET /a\n//   X-Debug: 1\n"
        #expect(try apply(.enableHeader(0), slashes) == "GET /a\nX-Debug: 1\n")
        #expect(try apply(.removeDisabledHeader(0), off) == "GET {{host}}/teas\nAccept: application/json\n\n### next\nGET /b\n")
    }

    @Test func headerToggleKeepsCRLF() throws {
        let text = "GET /a\r\nAccept: */*\r\nX-A: 1\r\n"
        let off = try apply(.disableHeader(0), text)
        #expect(off == "GET /a\r\n# Accept: */*\r\nX-A: 1\r\n")
        #expect(try apply(.enableHeader(0), off) == text)
    }

    @Test func queryParameterOnTheRequestLineMovesUnderTheURL() throws {
        let text = "GET {{host}}/teas?limit=5&page=2 HTTP/1.1\nAccept: application/json\n"
        let off = try apply(.disableQuery(0), text)
        #expect(off == "GET {{host}}/teas?page=2 HTTP/1.1\n# &limit=5\nAccept: application/json\n")
        let form = try #require(RequestForm(text: off, requestIndex: 0))
        #expect(form.query == [.init(name: "page", value: "2")])
        #expect(form.disabledQuery == [.init(name: "limit", value: "5")])
        #expect(form.headers.map(\.name) == ["Accept"])
        #expect(HTTPFileParser().parse(off).requests[0].url == "{{host}}/teas?page=2")
        // Both off: the URL loses its `?`.
        let both = try apply(.disableQuery(0), off)
        #expect(both == "GET {{host}}/teas HTTP/1.1\n# &limit=5\n# &page=2\nAccept: application/json\n")
        // On again: appended to the query, the comment line goes.
        let on = try apply(.enableQuery(0), both)
        #expect(on == "GET {{host}}/teas?limit=5 HTTP/1.1\n# &page=2\nAccept: application/json\n")
        #expect(try apply(.enableQuery(0), on) == "GET {{host}}/teas?limit=5&page=2 HTTP/1.1\nAccept: application/json\n")
    }

    @Test func continuationLineParameter() throws {
        let text = "GET /teas\n    ?limit=5\n    &page=2\nAccept: */*\n"
        let off = try apply(.disableQuery(1), text)
        #expect(off == "GET /teas\n    ?limit=5\n# &page=2\nAccept: */*\n")
        #expect(try apply(.enableQuery(0), off) == text)
        // The first one: the next one inherits the `?`, the comment goes after the URL lines.
        let first = try apply(.disableQuery(0), text)
        #expect(first == "GET /teas\n    ?page=2\n# &limit=5\nAccept: */*\n")
        #expect(HTTPFileParser().parse(first).requests[0].url == "/teas?page=2")
    }

    @Test func requestWithoutHeadersAndWithBody() throws {
        let text = "POST /orders?dry=1\n\n{\"tea\": \"Sencha\"}\n"
        let off = try apply(.disableQuery(0), text)
        #expect(off == "POST /orders\n# &dry=1\n\n{\"tea\": \"Sencha\"}\n")
        let parsed = HTTPFileParser().parse(off).requests[0]
        #expect(parsed.body?.sourceText == "{\"tea\": \"Sencha\"}")
        #expect(try apply(.enableQuery(0), off) == text)
    }

    @Test func severalParametersOnOneCommentLine() throws {
        let text = "GET /a?x=1\n# &b=2&c=3\n"
        let form = try #require(RequestForm(text: text, requestIndex: 0))
        #expect(form.disabledQuery.map(\.name) == ["b", "c"])
        #expect(try apply(.enableQuery(0), text) == "GET /a?x=1&b=2\n# &c=3\n")
        #expect(try apply(.enableQuery(1), text) == "GET /a?x=1&c=3\n# &b=2\n")
        #expect(try apply(.removeDisabledQuery(0), text) == "GET /a?x=1\n# &c=3\n")
        #expect(try apply(.removeDisabledQuery(0), "GET /a\n# &b=2\n") == "GET /a\n")
    }

    @Test func lastLineWithoutTerminator() throws {
        let text = "GET /a?x=1"
        let off = try apply(.disableQuery(0), text)
        #expect(off == "GET /a\n# &x=1")
        #expect(try apply(.enableQuery(0), off) == text)
        let h = "GET /a\nX-A: 1"
        #expect(try apply(.disableHeader(0), h) == "GET /a\n# X-A: 1")
    }

    @Test func otherRequestsAreUntouched() throws {
        let text = "### one\nGET /a?x=1\nX-A: 1\n\n### two\nGET /b?y=2\nX-B: 2\n"
        let out = try apply(.disableHeader(0), apply(.disableQuery(0), text, request: 1), request: 1)
        #expect(out == "### one\nGET /a?x=1\nX-A: 1\n\n### two\nGET /b\n# &y=2\n# X-B: 2\n")
        let first = HTTPFileParser().parse(out).requests[0]
        #expect(first.url == "/a?x=1" && first.headers.map(\.name) == ["X-A"])
    }

    @Test func tagsAndHandlersAreNotDisabledHeaders() throws {
        let text = """
        # @name list
        GET /a
        Accept: */*

        > {%
          // note: not a header
        %}
        """
        let form = try #require(RequestForm(text: text, requestIndex: 0))
        #expect(form.disabledHeaders.isEmpty)
        #expect(form.disabledQuery.isEmpty)
    }
}
