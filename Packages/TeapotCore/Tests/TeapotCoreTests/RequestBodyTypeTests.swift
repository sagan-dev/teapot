import Foundation
import Testing
@testable import TeapotCore

@Suite("Body tab: type picker")
struct RequestBodyTypeTests {
    private func switched(_ text: String, to type: RequestBodyType, request: Int = 0) throws -> String {
        try RequestFormEditor.apply(type.edits(text: text, requestIndex: request), toRequest: request, in: text)
    }

    @Test func detectsTypes() {
        func t(_ s: String) -> RequestBodyType? { RequestBodyType(text: s, requestIndex: 0) }
        #expect(t("GET /a\n") == RequestBodyType.none)
        #expect(t("POST /a\nContent-Type: application/json\n\n{\"a\": 1}\n") == .json)
        #expect(t("POST /a\n\n{\"a\": 1}\n") == .json)
        #expect(t("POST /a\nContent-Type: application/x-www-form-urlencoded\n\na=1\n") == .form)
        #expect(t("POST /a\nContent-Type: multipart/form-data; boundary=x\n\n--x\n") == .multipart)
        #expect(t("POST /a\nContent-Type: text/plain\n\nhello\n") == .text)
        #expect(t("GRAPHQL /graphql\n\nquery { a }\n") == .graphQL)
        #expect(t("POST /a\nContent-Type: image/png\n\n< ./tea.png\n") == .file)
        #expect(t("POST /a\nContent-Type: application/json\n\n< ./payload.json\n") == .json)
    }

    @Test func jsonToFormAndBack() throws {
        let text = "### order\nPOST /orders\nContent-Type: application/json\n\n{\"tea\": \"Sencha\", \"qty\": 2}\n\n> {% client.log(1) %}\n"
        let form = try switched(text, to: .form)
        #expect(form == "### order\nPOST /orders\nContent-Type: application/x-www-form-urlencoded\n\ntea=Sencha&qty=2\n\n> {% client.log(1) %}\n")
        #expect(HTTPFileParser().parse(form).requests[0].responseHandlers.count == 1)
        let json = try switched(form, to: .json)
        #expect(json == "### order\nPOST /orders\nContent-Type: application/json\n\n{\n  \"tea\": \"Sencha\",\n  \"qty\": 2\n}\n\n> {% client.log(1) %}\n")
    }

    @Test func noneRemovesBodyAndContentType() throws {
        let text = "POST /a\nContent-Type: text/plain\nAccept: */*\n\nhello\n\n### b\nGET /b\n"
        #expect(try switched(text, to: .none) == "POST /a\nAccept: */*\n\n### b\nGET /b\n")
    }

    @Test func addingABodyToAGet() throws {
        let text = "GET {{host}}/a\nAccept: */*\n"
        let out = try switched(text, to: .json)
        #expect(out == "POST {{host}}/a\nAccept: */*\nContent-Type: application/json\n\n{\n  \"name\": \"value\"\n}\n")
        // A bare URL gets a method.
        #expect(try switched("{{host}}/a", to: .text) == "POST {{host}}/a\nContent-Type: text/plain\n\ntext")
    }

    @Test func graphQLAndBack() throws {
        let text = "POST /graphql\nContent-Type: application/json\n\n{\"query\": \"{ a }\"}\n"
        let gql = try switched(text, to: .graphQL)
        #expect(gql == "GRAPHQL /graphql\n\nquery {\n  __typename\n}\n")
        #expect(RequestBodyType(text: gql, requestIndex: 0) == .graphQL)
        let back = try switched(gql, to: .text)
        #expect(back == "POST /graphql\nContent-Type: text/plain\n\ntext\n")
    }

    @Test func fileAndMultipartTemplates() throws {
        let file = try switched("POST /upload\n", to: .file)
        #expect(file == "POST /upload\nContent-Type: application/octet-stream\n\n< ./file.bin\n")
        #expect(HTTPFileParser().parse(file).requests[0].body?.parts == [.file(path: "./file.bin")])
        // The path is changed through replaceBody (the form does not edit file bodies).
        let other = try RequestFormEditor.apply(.replaceBody("< ./tea.png"), toRequest: 0, in: file)
        #expect(other.hasSuffix("\n\n< ./tea.png\n"))
        let multi = try switched("POST /upload\n", to: .multipart)
        #expect(RequestBodyType(text: multi, requestIndex: 0) == .multipart)
        #expect(multi.contains("Content-Type: multipart/form-data; boundary=TeapotBoundary\n\n--TeapotBoundary\n"))
    }

    @Test func keepsCRLFAndDisabledHeaders() throws {
        let text = "POST /a\r\n# X-Off: 1\r\n"
        let out = try switched(text, to: .text)
        #expect(out == "POST /a\r\nContent-Type: text/plain\r\n# X-Off: 1\r\n\r\ntext\r\n", "\(out.debugDescription)")
    }

    @Test func sameTypeChangesNothing() throws {
        let text = "POST /a\nContent-Type: application/json\n\n{}\n"
        #expect(try RequestBodyType.json.edits(text: text, requestIndex: 0).isEmpty)
    }
}
