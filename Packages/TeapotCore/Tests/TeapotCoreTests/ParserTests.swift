import Foundation
import Testing
@testable import TeapotCore

@Suite("HTTP file parser")
struct ParserTests {
    let parser = HTTPFileParser()

    @Test func bareURLDefaultsToGET() {
        let file = parser.parse("https://example.com/items")
        #expect(file.requests.count == 1)
        #expect(file.requests[0].method == "GET")
        #expect(file.requests[0].url == "https://example.com/items")
        #expect(file.requests[0].body == nil)
    }

    @Test func separatorsNamesAndLineRanges() {
        let text = """
        ### First
        GET https://example.com/a

        ### Second request
        POST https://example.com/b
        Content-Type: text/plain

        hello

        ###
        DELETE https://example.com/c
        """
        let file = parser.parse(text)
        #expect(file.requests.map(\.method) == ["GET", "POST", "DELETE"])
        #expect(file.requests.map(\.name) == ["First", "Second request", nil])
        #expect(file.requests[0].requestLineRange.startLine == 2)
        #expect(file.requests[1].requestLineRange.startLine == 5)
        #expect(file.requests[2].requestLineRange.startLine == 11)
        #expect(file.requests[0].range.startLine == 1)
        #expect(file.requests[0].range.endLine == 3)
        #expect(file.requests[1].range.startLine == 4)
        #expect(file.requests[1].range.endLine == 9)
        #expect(file.requests[1].body?.parts == [.text("hello")])
        #expect(file.requests[1].requestLineRange.startColumn == 1)
        #expect(file.requests[1].requestLineRange.endColumn == "POST https://example.com/b".utf16.count + 1)
    }

    @Test func requestAtLineMapsCursorToBlock() {
        let text = "### A\nGET http://a\n\n\n### B\nGET http://b\nAccept: */*\n"
        let file = parser.parse(text)
        #expect(file.request(atLine: 1)?.name == "A")
        #expect(file.request(atLine: 4)?.name == "A")
        #expect(file.request(atLine: 5)?.name == "B")
        #expect(file.request(atLine: 7)?.name == "B")
        #expect(file.request(atLine: 99) == nil)
    }

    @Test func nameTagAndOtherTags() {
        let text = """
        ###
        # @name addStamp
        // @no-redirect
        # @timeout 5
        POST {{host}}/stamps
        """
        let r = parser.parse(text).requests[0]
        #expect(r.name == "addStamp")
        #expect(r.tags["name"] == "addStamp")
        #expect(r.followRedirects == false)
        #expect(r.timeout == 5)
    }

    @Test func separatorTitleWinsOverNameTagForDisplay() {
        let r = parser.parse("### Add stamp\n# @name addStamp\nPOST http://x/y").requests[0]
        #expect(r.name == "Add stamp")
        #expect(r.tags["name"] == "addStamp")
    }

    @Test func headersBodyAndTrimming() {
        let text = """
        POST https://example.com/api HTTP/1.1
        Content-Type: application/json
        Authorization: Bearer {{token}}
        X-Empty:


        {
          "count": 1
        }



        """
        let r = parser.parse(text).requests[0]
        #expect(r.httpVersion == "HTTP/1.1")
        #expect(r.url == "https://example.com/api")
        #expect(r.headers.map(\.name) == ["Content-Type", "Authorization", "X-Empty"])
        #expect(r.headers[1].value == "Bearer {{token}}")
        #expect(r.headers[2].value == "")
        #expect(r.headers[1].line == 3)
        #expect(r.body?.parts == [.text("{\n  \"count\": 1\n}")])
        #expect(r.body?.range.startLine == 7)
        #expect(r.body?.range.endLine == 9)
    }

    @Test func commentsAreIgnoredOutsideBody() {
        let text = """
        # A comment
        // Another comment
        GET https://example.com
        # header comment
        Accept: application/json
        // another
        """
        let r = parser.parse(text).requests[0]
        #expect(r.headers == [HTTPHeader(name: "Accept", value: "application/json", line: 5)])
    }

    @Test func commentLikeLinesInsideBodyAreKept() {
        let text = "POST http://x\n\nline1\n# not a comment\n// neither"
        let r = parser.parse(text).requests[0]
        #expect(r.body?.parts == [.text("line1\n# not a comment\n// neither")])
    }

    @Test func urlContinuationLines() {
        let text = """
        GET https://example.com/search
            ?q=teapot
            &limit=10
        Accept: */*
        """
        let r = parser.parse(text).requests[0]
        #expect(r.url == "https://example.com/search?q=teapot&limit=10")
        #expect(r.headers.count == 1)
    }

    @Test func bodyFromFileAndMixedParts() {
        let text = """
        POST http://localhost/upload
        Content-Type: multipart/form-data; boundary=B

        --B
        Content-Disposition: form-data; name="file"; filename="payload.json"

        < ./payload.json
        --B--
        """
        let r = parser.parse(text).requests[0]
        #expect(r.body?.parts == [
            .text("--B\nContent-Disposition: form-data; name=\"file\"; filename=\"payload.json\"\n"),
            .file(path: "./payload.json"),
            .text("--B--"),
        ])
    }

    @Test func bodyFileOnly() {
        let r = parser.parse("POST http://x\nContent-Type: application/json\n\n< ./data/body.json\n").requests[0]
        #expect(r.body?.parts == [.file(path: "./data/body.json")])
    }

    @Test func scriptsAreParsedAndKept() {
        let text = """
        ### With scripts
        < {%
          request.variables.set("id", "42")
        %}
        POST http://localhost/items
        Content-Type: application/json

        { "id": "{{id}}" }

        > {%
          client.test("ok", () => {
            client.assert(response.status === 200);
          });
        %}
        > ./handlers/check.js
        <> 2024-01-01T000000.200.json
        """
        let file = parser.parse(text)
        #expect(file.diagnostics.isEmpty)
        let r = file.requests[0]
        #expect(r.preRequestScripts.count == 1)
        #expect(r.preRequestScripts[0].kind == .preRequest)
        #expect(r.preRequestScripts[0].source == .inline("  request.variables.set(\"id\", \"42\")"))
        #expect(r.preRequestScripts[0].range == SourceRange(startLine: 2, endLine: 4, endColumn: 3))
        #expect(r.body?.parts == [.text("{ \"id\": \"{{id}}\" }")])
        #expect(r.responseHandlers.count == 2)
        #expect(r.responseHandlers[0].range.startLine == 10)
        #expect(r.responseHandlers[0].range.endLine == 14)
        if case .inline(let code) = r.responseHandlers[0].source {
            #expect(code.contains("client.assert(response.status === 200);"))
        } else {
            Issue.record("expected inline handler")
        }
        #expect(r.responseHandlers[1].source == .file(path: "./handlers/check.js"))
        #expect(r.range.endLine == 16)
    }

    @Test func singleLineScriptsAndPreRequestFile() {
        let text = "< ./pre.js\n< {% client.global.set(\"a\", 1) %}\nGET http://x\n\n> {% client.log(response.status) %}"
        let r = parser.parse(text).requests[0]
        #expect(r.preRequestScripts.map(\.source) == [.file(path: "./pre.js"), .inline("client.global.set(\"a\", 1)")])
        #expect(r.responseHandlers.map(\.source) == [.inline("client.log(response.status)")])
        #expect(r.body == nil)
    }

    @Test func handlerDirectlyAfterHeaders() {
        let r = parser.parse("GET http://x\nAccept: */*\n> {% client.log(1) %}").requests[0]
        #expect(r.headers.count == 1)
        #expect(r.responseHandlers.count == 1)
        #expect(r.body == nil)
    }

    @Test func unterminatedScriptProducesDiagnostic() {
        let file = parser.parse("GET http://x\n\n> {%\nclient.log(1)\n")
        #expect(file.diagnostics.contains { $0.severity == .error && $0.line == 3 })
        #expect(file.requests[0].responseHandlers.count == 1)
    }

    @Test func inPlaceVariables() {
        let text = """
        @host = https://api.example.com
        @token=abc
        ###
        GET {{host}}/me
        """
        let file = parser.parse(text)
        #expect(file.variables == ["host": "https://api.example.com", "token": "abc"])
        #expect(file.requests.count == 1)
        #expect(file.requests[0].url == "{{host}}/me")
    }

    @Test func blocksWithoutRequestAreSkipped() {
        let file = parser.parse("### Notes\n# only comments here\n\n### Real\nGET http://x\n")
        #expect(file.requests.count == 1)
        #expect(file.requests[0].name == "Real")
        #expect(file.requests[0].index == 0)
    }

    @Test func emptyAndWhitespaceFiles() {
        #expect(parser.parse("").requests.isEmpty)
        #expect(parser.parse("\n\n   \n").requests.isEmpty)
        #expect(parser.parse("###\n###\n").requests.isEmpty)
    }

    @Test func crlfLineEndings() {
        let r = parser.parse("### A\r\nPOST http://x\r\nA: b\r\n\r\nbody\r\n").requests[0]
        #expect(r.headers == [HTTPHeader(name: "A", value: "b", line: 3)])
        #expect(r.body?.parts == [.text("body")])
    }

    @Test func separatorEndsBody() {
        let file = parser.parse("POST http://x\n\n{\"a\":1}\n### next\nGET http://y")
        #expect(file.requests.count == 2)
        #expect(file.requests[0].body?.parts == [.text("{\"a\":1}")])
    }

    @Test func customUppercaseMethodAndGraphQL() {
        let file = parser.parse("PROPFIND http://x/dav\n###\nGRAPHQL http://x/graphql\n\nquery { me { id } }")
        #expect(file.requests[0].method == "PROPFIND")
        #expect(file.requests[1].method == "GRAPHQL")
    }

    @Test func malformedHeaderIsReported() {
        let file = parser.parse("GET http://x\nthis is not a header\nAccept: */*")
        #expect(file.requests[0].headers.count == 1)
        #expect(file.diagnostics.contains { $0.line == 2 })
    }

    @Test func displayNameFallsBackToPath() {
        let file = parser.parse("GET {{host}}/api/v1/cards/{{code}}\n###\nGET https://example.com/a?b=1\n###\nGET /relative")
        #expect(file.requests[0].displayName == "/api/v1/cards/{{code}}")
        #expect(file.requests[1].displayName == "/a?b=1")
        #expect(file.requests[2].displayName == "/relative")
    }

    @Test func indentedRequestLineColumns() {
        let r = parser.parse("  GET http://x").requests[0]
        #expect(r.requestLineRange.startColumn == 3)
    }

    @Test func requestLineWithSpacesInURL() {
        let r = parser.parse("GET http://x/a b HTTP/2").requests[0]
        #expect(r.url == "http://x/a b")
        #expect(r.httpVersion == "HTTP/2")
    }
}
