import Foundation
import Testing
@testable import TeapotCore

/// `new` is `old` with exactly `removed` replaced by `inserted` at one position (the rest of
/// the text is byte-identical).
private func isSingleChange(_ old: String, _ new: String, removed: String, inserted: String) -> Bool {
    let a = Array(old.utf16), b = Array(new.utf16), r = Array(removed.utf16), ins = Array(inserted.utf16)
    guard b.count == a.count - r.count + ins.count else { return false }
    for p in 0...(a.count - r.count) where Array(a[p..<(p + r.count)]) == r {
        if Array(a[..<p]) + ins + Array(a[(p + r.count)...]) == b { return true }
    }
    return false
}

/// Applies an edit, checks the exact change and that the re-parsed form is `expect`'s result.
@discardableResult
private func edit(
    _ text: String, _ e: RequestFormEdit, request: Int = 0, removed: String, inserted: String,
    sourceLocation: SourceLocation = #_sourceLocation
) throws -> String {
    let out = try RequestFormEditor.apply(e, toRequest: request, in: text)
    #expect(isSingleChange(text, out, removed: removed, inserted: inserted), "\(out.debugDescription)", sourceLocation: sourceLocation)
    // The other requests parse exactly as before (same count, same content).
    let before = HTTPFileParser().parse(text).requests
    let after = HTTPFileParser().parse(out).requests
    #expect(before.count == after.count, sourceLocation: sourceLocation)
    for (x, y) in zip(before, after) where x.index != request {
        #expect(x.method == y.method && x.url == y.url && x.headers.map(\.value) == y.headers.map(\.value)
                && x.body?.sourceText == y.body?.sourceText && x.preRequestScripts.map(\.source) == y.preRequestScripts.map(\.source)
                && x.responseHandlers.map(\.source) == y.responseHandlers.map(\.source) && x.tags == y.tags,
                sourceLocation: sourceLocation)
    }
    return out
}

private let shop = """
@host = http://127.0.0.1:4000
# Tea shop requests (fictional)

### List teas
# @name listTeas
# @timeout 5
GET {{host}}/teas?limit=5&page=2 HTTP/1.1
Accept: application/json
X-Trace: {{$uuid}}

> {%
  client.test("ok", () => client.assert(response.status === 200));
%}

### Order a tea
// @no-redirect
< {%
  request.variables.set("qty", "2");
%}
POST {{host}}/orders
Content-Type: application/json
Authorization: Bearer {{token}}

{
  "tea": "Sencha",
  "quantity": {{qty}},
  "gift": false,
  "note": "Leave at the \\"door\\""
}

> {% client.global.set("orderId", response.body.id); %}

### Sign in (form)
POST {{host}}/login
Content-Type: application/x-www-form-urlencoded

user=ann&password={{password}}&remember=1

### Plain text
PUT {{host}}/notes/1
Content-Type: text/plain

Brew at 80 °C
for two minutes.
"""

@Suite("Form ↔ .http: reading")
struct RequestFormReadTests {
    @Test func readsMethodURLQueryHeaders() throws {
        let form = try #require(RequestForm(text: shop, requestIndex: 0))
        #expect(form.method == "GET")
        #expect(form.hasExplicitMethod)
        #expect(form.url == "{{host}}/teas")
        #expect(form.query == [.init(name: "limit", value: "5"), .init(name: "page", value: "2")])
        #expect(form.headers == [.init(name: "Accept", value: "application/json"), .init(name: "X-Trace", value: "{{$uuid}}")])
        #expect(form.body == RequestForm.Body.none)
        #expect(form.fullURL == "{{host}}/teas?limit=5&page=2")
    }

    @Test func readsJSONFieldsWithVariablesAndEscapes() throws {
        let form = try #require(RequestForm(text: shop, requestIndex: 1))
        guard case .json(let fields) = form.body else { Issue.record("not JSON: \(form.body)"); return }
        #expect(fields.map(\.name) == ["tea", "quantity", "gift", "note"])
        #expect(fields.map(\.rawValue) == ["\"Sencha\"", "{{qty}}", "false", "\"Leave at the \\\"door\\\"\""])
        #expect(fields[0].value == .string("Sencha"))
        #expect(fields[1].value == .raw("{{qty}}"))
        #expect(fields[3].stringValue == "Leave at the \"door\"")
    }

    @Test func readsFormFields() throws {
        let form = try #require(RequestForm(text: shop, requestIndex: 2))
        #expect(form.body == .form([.init(name: "user", value: "ann"), .init(name: "password", value: "{{password}}"),
                                    .init(name: "remember", value: "1")]))
    }

    @Test func readsTextBody() throws {
        let form = try #require(RequestForm(text: shop, requestIndex: 3))
        #expect(form.body == .text("Brew at 80 °C\nfor two minutes."))
    }

    @Test func bareURLIsGETWithoutExplicitMethod() throws {
        let form = try #require(RequestForm(text: "http://127.0.0.1/a?x=1#top\n", requestIndex: 0))
        #expect(form.method == "GET")
        #expect(!form.hasExplicitMethod)
        #expect(form.url == "http://127.0.0.1/a")
        #expect(form.query == [.init(name: "x", value: "1")])
    }

    @Test func continuationLinesAreQueryParameters() throws {
        let text = "GET http://127.0.0.1/search\n    ?q=green tea\n    &lang=en&page=1\nAccept: */*\n"
        let form = try #require(RequestForm(text: text, requestIndex: 0))
        #expect(form.url == "http://127.0.0.1/search")
        #expect(form.query == [.init(name: "q", value: "green tea"), .init(name: "lang", value: "en"), .init(name: "page", value: "1")])
        #expect(form.headers == [.init(name: "Accept", value: "*/*")])
    }

    @Test func fileBodiesAndGraphQLAreReadOnly() throws {
        let file = "POST http://127.0.0.1/upload\nContent-Type: application/json\n\n< ./payload.json\n"
        guard case .readOnly = try #require(RequestForm(text: file, requestIndex: 0)).body else { Issue.record("editable"); return }
        let gql = "GRAPHQL http://127.0.0.1/graphql\n\nquery { teas { id } }\n"
        guard case .readOnly = try #require(RequestForm(text: gql, requestIndex: 0)).body else { Issue.record("editable"); return }
        let multipart = "POST http://127.0.0.1/u\nContent-Type: multipart/form-data; boundary=b\n\n--b\nContent-Disposition: form-data; name=\"a\"\n\n1\n--b--\n"
        guard case .readOnly = try #require(RequestForm(text: multipart, requestIndex: 0)).body else { Issue.record("editable"); return }
    }

    @Test func jsonArraysAndBrokenJSONAreText() throws {
        let array = "POST http://127.0.0.1/a\nContent-Type: application/json\n\n[1, 2]\n"
        #expect(try #require(RequestForm(text: array, requestIndex: 0)).body == .text("[1, 2]"))
        let broken = "POST http://127.0.0.1/a\nContent-Type: application/json\n\n{\"a\": 1,, }\n"
        #expect(try #require(RequestForm(text: broken, requestIndex: 0)).body == .text("{\"a\": 1,, }"))
        let trailing = "POST http://127.0.0.1/a\n\n{\"a\": 1} x\n"
        #expect(try #require(RequestForm(text: trailing, requestIndex: 0)).body == .text("{\"a\": 1} x"))
    }

    @Test func nestedValuesAndTemplatesStayRaw() throws {
        let text = """
        POST http://127.0.0.1/a
        Content-Type: application/json

        {"items": [{"id": {{id}}, "tags": ["a", "}"]}], "meta": {{meta}}, "empty": {}, "s": "{{name}}"}
        """
        let form = try #require(RequestForm(text: text, requestIndex: 0))
        guard case .json(let f) = form.body else { Issue.record("not JSON"); return }
        #expect(f.map(\.name) == ["items", "meta", "empty", "s"])
        #expect(f.map(\.rawValue) == ["[{\"id\": {{id}}, \"tags\": [\"a\", \"}\"]}]", "{{meta}}", "{}", "\"{{name}}\""])
        #expect(f[3].stringValue == "{{name}}")
    }

    @Test func missingRequestIsNil() {
        #expect(RequestForm(text: shop, requestIndex: 9) == nil)
        #expect(throws: RequestFormError.requestNotFound(9)) { try RequestFormEditor.apply(.url("x"), toRequest: 9, in: shop) }
    }
}

@Suite("Form ↔ .http: minimal-diff writes")
struct RequestFormWriteTests {
    // MARK: Method and URL

    @Test func methodIsReplacedInPlace() throws {
        let out = try edit(shop, .method("HEAD"), removed: "GET", inserted: "HEAD")
        #expect(RequestForm(text: out, requestIndex: 0)?.method == "HEAD")
    }

    @Test func methodIsInsertedBeforeABareURL() throws {
        let out = try edit("http://127.0.0.1/a\n", .method("DELETE"), removed: "", inserted: "DELETE ")
        #expect(out == "DELETE http://127.0.0.1/a\n")
    }

    @Test func urlKeepsQueryVersionAndVariables() throws {
        let out = try edit(shop, .url("{{host}}/v2/teas"), removed: "", inserted: "v2/")
        #expect(out.contains("GET {{host}}/v2/teas?limit=5&page=2 HTTP/1.1"))
        let form = try #require(RequestForm(text: out, requestIndex: 0))
        #expect(form.url == "{{host}}/v2/teas")
        #expect(form.query.count == 2)
    }

    @Test func urlKeepsFragment() throws {
        let out = try edit("GET http://127.0.0.1/a?x=1#top\n", .url("http://127.0.0.1/b"), removed: "a", inserted: "b")
        #expect(out == "GET http://127.0.0.1/b?x=1#top\n")
    }

    // MARK: Query

    @Test func queryValueAndName() throws {
        var out = try edit(shop, .queryValue(1, "3"), removed: "2", inserted: "3")
        out = try edit(out, .queryName(0, "max"), removed: "limit", inserted: "max")
        #expect(RequestForm(text: out, requestIndex: 0)?.query == [.init(name: "max", value: "5"), .init(name: "page", value: "3")])
    }

    @Test func queryValueOnAFlagAddsEquals() throws {
        let out = try edit("GET http://127.0.0.1/a?debug&x=1\n", .queryValue(0, "on"), removed: "", inserted: "=on")
        #expect(out == "GET http://127.0.0.1/a?debug=on&x=1\n")
    }

    @Test func addQueryToURLWithoutQuery() throws {
        let out = try edit("POST http://127.0.0.1/orders HTTP/1.1\n", .addQuery(name: "dryRun", value: "true"), removed: "", inserted: "?dryRun=true")
        #expect(out == "POST http://127.0.0.1/orders?dryRun=true HTTP/1.1\n")
    }

    @Test func addQueryAfterAnEmptyQuestionMarkAndBeforeFragment() throws {
        #expect(try edit("GET http://127.0.0.1/a?\n", .addQuery(name: "x", value: "1"), removed: "", inserted: "x=1") == "GET http://127.0.0.1/a?x=1\n")
        #expect(try edit("GET http://127.0.0.1/a#f\n", .addQuery(name: "x", value: "1"), removed: "", inserted: "?x=1") == "GET http://127.0.0.1/a?x=1#f\n")
    }

    @Test func addQueryAppendsToTheRequestLine() throws {
        let out = try edit(shop, .addQuery(name: "sort", value: "{{order}}"), removed: "", inserted: "&sort={{order}}")
        #expect(out.contains("GET {{host}}/teas?limit=5&page=2&sort={{order}} HTTP/1.1"))
    }

    @Test func addQueryAsAContinuationLineWithTheSameIndent() throws {
        let text = "GET http://127.0.0.1/search\n\t?q=tea\n\t&lang=en\nAccept: */*\n"
        let out = try edit(text, .addQuery(name: "page", value: "2"), removed: "", inserted: "\n\t&page=2")
        #expect(out == "GET http://127.0.0.1/search\n\t?q=tea\n\t&lang=en\n\t&page=2\nAccept: */*\n")
    }

    @Test func removeFirstQueryParameterPassesTheQuestionMarkOn() throws {
        let out = try edit(shop, .removeQuery(0), removed: "limit=5&", inserted: "")
        #expect(out.contains("GET {{host}}/teas?page=2 HTTP/1.1"))
    }

    @Test func removeLastQueryParameter() throws {
        let out = try edit(shop, .removeQuery(1), removed: "&page=2", inserted: "")
        #expect(out.contains("GET {{host}}/teas?limit=5 HTTP/1.1"))
    }

    @Test func removeOnlyQueryParameter() throws {
        #expect(try edit("GET http://127.0.0.1/a?x=1\n", .removeQuery(0), removed: "?x=1", inserted: "") == "GET http://127.0.0.1/a\n")
    }

    @Test func removeContinuationLines() throws {
        let text = "GET http://127.0.0.1/search\n    ?q=tea\n    &lang=en\nAccept: */*\n"
        var out = try edit(text, .removeQuery(1), removed: "    &lang=en\n", inserted: "")
        #expect(out == "GET http://127.0.0.1/search\n    ?q=tea\nAccept: */*\n")
        out = try RequestFormEditor.apply(.removeQuery(0), toRequest: 0, in: text)
        #expect(out == "GET http://127.0.0.1/search\n    ?lang=en\nAccept: */*\n")
        #expect(RequestForm(text: out, requestIndex: 0)?.query == [.init(name: "lang", value: "en")])
    }

    @Test func removeFromALineWithSeveralParameters() throws {
        let text = "GET http://127.0.0.1/search\n  ?q=tea&lang=en\n"
        #expect(try edit(text, .removeQuery(1), removed: "&lang=en", inserted: "") == "GET http://127.0.0.1/search\n  ?q=tea\n")
    }

    @Test func requestLineParameterBeforeContinuationLines() throws {
        let text = "GET http://127.0.0.1/a?x=1\n  &y=2\n"
        let out = try RequestFormEditor.apply(.removeQuery(0), toRequest: 0, in: text)
        #expect(out == "GET http://127.0.0.1/a\n  ?y=2\n")
        #expect(RequestForm(text: out, requestIndex: 0)?.query == [.init(name: "y", value: "2")])
    }

    // MARK: Headers

    @Test func headerValueAndName() throws {
        var out = try edit(shop, .headerValue(0, "text/plain"), removed: "application/json", inserted: "text/plain")
        out = try edit(out, .headerName(1, "X-Request-Id"), removed: "Trace", inserted: "Request-Id")
        #expect(RequestForm(text: out, requestIndex: 0)?.headers == [.init(name: "Accept", value: "text/plain"),
                                                                       .init(name: "X-Request-Id", value: "{{$uuid}}")])
    }

    @Test func headerValueKeepsOddSpacing() throws {
        let text = "GET http://127.0.0.1/a\nAccept :   */*   \n"
        #expect(try edit(text, .headerValue(0, "text/html"), removed: "*/*", inserted: "text/html") == "GET http://127.0.0.1/a\nAccept :   text/html   \n")
    }

    @Test func emptyHeaderValueGetsASpace() throws {
        let text = "GET http://127.0.0.1/a\nX-Empty:\n"
        #expect(try edit(text, .headerValue(0, "1"), removed: "", inserted: " 1") == "GET http://127.0.0.1/a\nX-Empty: 1\n")
    }

    @Test func addHeaderAfterTheLastHeader() throws {
        let out = try edit(shop, .addHeader(name: "Accept-Language", value: "en"), request: 1, removed: "", inserted: "\nAccept-Language: en")
        #expect(out.contains("Authorization: Bearer {{token}}\nAccept-Language: en\n\n{"))
        guard case .json = RequestForm(text: out, requestIndex: 1)?.body else { Issue.record("body lost"); return }
    }

    @Test func addHeaderToARequestWithoutHeaders() throws {
        let text = "GET http://127.0.0.1/a\n\n> {% client.log(1) %}\n"
        let out = try edit(text, .addHeader(name: "Accept", value: "*/*"), removed: "", inserted: "\nAccept: */*")
        #expect(out == "GET http://127.0.0.1/a\nAccept: */*\n\n> {% client.log(1) %}\n")
        #expect(HTTPFileParser().parse(out).requests[0].responseHandlers.count == 1)
    }

    @Test func addHeaderAfterContinuationLines() throws {
        let text = "GET http://127.0.0.1/a\n  ?x=1\n"
        #expect(try edit(text, .addHeader(name: "A", value: "b"), removed: "", inserted: "\nA: b") == "GET http://127.0.0.1/a\n  ?x=1\nA: b\n")
    }

    @Test func addHeaderAtTheEndOfAFileWithoutFinalNewline() throws {
        #expect(try edit("GET http://127.0.0.1/a", .addHeader(name: "A", value: "b"), removed: "", inserted: "\nA: b") == "GET http://127.0.0.1/a\nA: b")
    }

    @Test func removeHeaderKeepsCommentsAndOthers() throws {
        let text = "GET http://127.0.0.1/a\nAccept: */*\n# keep me\nX-A: 1\n"
        #expect(try edit(text, .removeHeader(1), removed: "X-A: 1\n", inserted: "") == "GET http://127.0.0.1/a\nAccept: */*\n# keep me\n")
        #expect(try edit("GET http://127.0.0.1/a\nX-A: 1", .removeHeader(0), removed: "\nX-A: 1", inserted: "") == "GET http://127.0.0.1/a")
    }

    // MARK: JSON body

    @Test func jsonStringValueIsEscaped() throws {
        let out = try edit(shop, .bodyFieldValue(0, .string("Gyokuro \"premium\"")), request: 1,
                           removed: "Sencha", inserted: "Gyokuro \\\"premium\\\"")
        guard case .json(let f) = RequestForm(text: out, requestIndex: 1)?.body else { Issue.record("not JSON"); return }
        #expect(f[0].stringValue == "Gyokuro \"premium\"")
    }

    @Test func jsonRawValueKeepsTemplates() throws {
        let out = try edit(shop, .bodyFieldValue(1, .raw("{{qty2}}")), request: 1, removed: "", inserted: "2")
        #expect(out.contains("\"quantity\": {{qty2}},"))
        _ = try edit(shop, .bodyFieldValue(2, .raw("true")), request: 1, removed: "fals", inserted: "tru")
    }

    @Test func jsonKeyRename() throws {
        _ = try edit(shop, .bodyFieldName(2, "isGift"), request: 1, removed: "g", inserted: "isG")
    }

    @Test func jsonAddFieldMultilineUsesTheIndent() throws {
        let out = try edit(shop, .addBodyField(name: "rush", value: .raw("true")), request: 1,
                           removed: "", inserted: ",\n  \"rush\": true")
        #expect(out.contains("  \"note\": \"Leave at the \\\"door\\\"\",\n  \"rush\": true\n}"))
    }

    @Test func jsonAddFieldInlineUsesTheSeparators() throws {
        let text = "POST http://127.0.0.1/a\n\n{\"a\":1,\"b\":2}\n"
        #expect(try edit(text, .addBodyField(name: "c", value: .string("x")), removed: "", inserted: ",\"c\":\"x\"")
                == "POST http://127.0.0.1/a\n\n{\"a\":1,\"b\":2,\"c\":\"x\"}\n")
        let single = "POST http://127.0.0.1/a\n\n{ \"a\": 1 }\n"
        #expect(try edit(single, .addBodyField(name: "b", value: .raw("2")), removed: "", inserted: ", \"b\": 2")
                == "POST http://127.0.0.1/a\n\n{ \"a\": 1, \"b\": 2 }\n")
    }

    @Test func jsonAddFieldToEmptyObjects() throws {
        #expect(try edit("POST http://127.0.0.1/a\n\n{}\n", .addBodyField(name: "a", value: .raw("1")), removed: "", inserted: "\"a\": 1")
                == "POST http://127.0.0.1/a\n\n{\"a\": 1}\n")
        #expect(try edit("POST http://127.0.0.1/a\n\n{\n}\n", .addBodyField(name: "a", value: .raw("1")), removed: "", inserted: "\n  \"a\": 1")
                == "POST http://127.0.0.1/a\n\n{\n  \"a\": 1\n}\n")
    }

    @Test func jsonRemoveFields() throws {
        // Middle: the comma before it goes too.
        var out = try edit(shop, .removeBodyField(2), request: 1, removed: ",\n  \"gift\": false", inserted: "")
        #expect(out.contains("\"quantity\": {{qty}},\n  \"note\""))
        // First: up to the next key.
        out = try edit(shop, .removeBodyField(0), request: 1, removed: "\"tea\": \"Sencha\",\n  ", inserted: "")
        #expect(out.contains("{\n  \"quantity\": {{qty}},"))
        // Last.
        out = try edit(shop, .removeBodyField(3), request: 1, removed: ",\n  \"note\": \"Leave at the \\\"door\\\"\"", inserted: "")
        #expect(out.contains("\"gift\": false\n}"))
        // Only.
        #expect(try edit("POST http://127.0.0.1/a\n\n{ \"a\": 1 }\n", .removeBodyField(0), removed: " \"a\": 1 ", inserted: "")
                == "POST http://127.0.0.1/a\n\n{}\n")
    }

    @Test func jsonEditsKeepScriptsAroundTheBody() throws {
        let out = try RequestFormEditor.apply([.bodyFieldValue(0, .string("Matcha")), .addBodyField(name: "size", value: .string("L")),
                                               .removeBodyField(2)], toRequest: 1, in: shop)
        let r = HTTPFileParser().parse(out).requests[1]
        #expect(r.preRequestScripts.count == 1)
        #expect(r.responseHandlers.count == 1)
        #expect(r.tags["no-redirect"] != nil)
        #expect(out.contains("> {% client.global.set(\"orderId\", response.body.id); %}"))
        guard case .json(let f) = RequestForm(text: out, requestIndex: 1)?.body else { Issue.record("not JSON"); return }
        #expect(f.map(\.name) == ["tea", "quantity", "note", "size"])
        #expect(f.map(\.value) == [.string("Matcha"), .raw("{{qty}}"), .string("Leave at the \"door\""), .string("L")])
    }

    // MARK: Form body

    @Test func formFieldEdits() throws {
        var out = try edit(shop, .bodyFieldValue(0, .string("bo")), request: 2, removed: "ann", inserted: "bo")
        out = try edit(out, .addBodyField(name: "otp", value: .raw("{{otp}}")), request: 2, removed: "", inserted: "&otp={{otp}}")
        out = try edit(out, .removeBodyField(1), request: 2, removed: "&password={{password}}", inserted: "")
        out = try edit(out, .removeBodyField(0), request: 2, removed: "user=bo&", inserted: "")
        out = try edit(out, .bodyFieldName(0, "keep"), request: 2, removed: "remember", inserted: "keep")
        #expect(RequestForm(text: out, requestIndex: 2)?.body == .form([.init(name: "keep", value: "1"), .init(name: "otp", value: "{{otp}}")]))
    }

    @Test func multilineFormBody() throws {
        let text = "POST http://127.0.0.1/a\nContent-Type: application/x-www-form-urlencoded\n\na=1\n&b=2\n"
        #expect(RequestForm(text: text, requestIndex: 0)?.body == .form([.init(name: "a", value: "1"), .init(name: "b", value: "2")]))
        #expect(try edit(text, .removeBodyField(1), removed: "\n&b=2", inserted: "").hasSuffix("\n\na=1\n"))
        #expect(try edit(text, .bodyFieldValue(1, .raw("3")), removed: "2", inserted: "3").hasSuffix("&b=3\n"))
    }

    // MARK: Text body

    @Test func textBodyIsReplacedWithTheFileNewlines() throws {
        try edit(shop, .bodyText("Brew at 70 °C\nfor three minutes."), request: 3,
                 removed: "Brew at 80 °C\nfor two minutes.", inserted: "Brew at 70 °C\nfor three minutes.")
        let crlf = "PUT http://127.0.0.1/n\r\nContent-Type: text/plain\r\n\r\nold\r\n\r\n### next\r\nGET http://127.0.0.1/x\r\n"
        let out2 = try RequestFormEditor.apply(.bodyText("line 1\nline 2"), toRequest: 0, in: crlf)
        #expect(out2 == "PUT http://127.0.0.1/n\r\nContent-Type: text/plain\r\n\r\nline 1\r\nline 2\r\n\r\n### next\r\nGET http://127.0.0.1/x\r\n")
    }

    @Test func bodyIsAddedToARequestWithoutOne() throws {
        let text = "POST http://127.0.0.1/a\nContent-Type: application/json\n\n> {% client.log(1) %}\n"
        let out = try edit(text, .bodyText("{\"a\": 1}"), removed: "", inserted: "\n\n{\"a\": 1}")
        let r = HTTPFileParser().parse(out).requests[0]
        #expect(r.body?.sourceText == "{\"a\": 1}")
        #expect(r.responseHandlers.count == 1)
    }

    @Test func readOnlyBodiesRefuseEdits() {
        let file = "POST http://127.0.0.1/upload\n\n< ./payload.json\n"
        #expect(throws: RequestFormError.self) { try RequestFormEditor.apply(.bodyText("x"), toRequest: 0, in: file) }
        #expect(throws: RequestFormError.self) { try RequestFormEditor.apply(.addBodyField(name: "a", value: .raw("1")), toRequest: 0, in: shop) }
        #expect(throws: RequestFormError.noSuchField("header", 5)) { try RequestFormEditor.apply(.removeHeader(5), toRequest: 0, in: shop) }
    }

    // MARK: Round trips

    @Test func settingEveryFieldToItsOwnValueChangesNothing() throws {
        for index in 0..<4 {
            let form = try #require(RequestForm(text: shop, requestIndex: index))
            var edits: [RequestFormEdit] = [.method(form.method), .url(form.url)]
            for (i, q) in form.query.enumerated() { edits += [.queryName(i, q.name), .queryValue(i, q.value)] }
            for (i, h) in form.headers.enumerated() { edits += [.headerName(i, h.name), .headerValue(i, h.value)] }
            switch form.body {
            case .json(let f): for (i, m) in f.enumerated() { edits += [.bodyFieldValue(i, .raw(m.rawValue))] }
            case .form(let f): for (i, m) in f.enumerated() { edits += [.bodyFieldName(i, m.name), .bodyFieldValue(i, .raw(m.value))] }
            case .text(let t): edits.append(.bodyText(t))
            default: break
            }
            #expect(try RequestFormEditor.apply(edits, toRequest: index, in: shop) == shop)
        }
    }

    @Test func addThenRemoveRestoresTheText() throws {
        for (edit, undo) in [(RequestFormEdit.addHeader(name: "X-A", value: "1"), RequestFormEdit.removeHeader(2)),
                             (.addQuery(name: "q", value: "1"), .removeQuery(2))] {
            let added = try RequestFormEditor.apply(edit, toRequest: 0, in: shop)
            #expect(try RequestFormEditor.apply(undo, toRequest: 0, in: added) == shop)
        }
        let added = try RequestFormEditor.apply(.addBodyField(name: "x", value: .raw("1")), toRequest: 1, in: shop)
        #expect(try RequestFormEditor.apply(.removeBodyField(4), toRequest: 1, in: added) == shop)
    }

    @Test func parseEditSerializeParseMatchesTheExpectedForm() throws {
        let edits: [RequestFormEdit] = [.method("POST"), .url("{{host}}/teas/search"), .queryValue(0, "10"), .removeQuery(1),
                                        .addQuery(name: "q", value: "{{term}}"), .headerValue(0, "application/xml"),
                                        .addHeader(name: "Content-Type", value: "application/json"), .bodyText("{\"tea\": \"Oolong\"}")]
        let out = try RequestFormEditor.apply(edits, toRequest: 0, in: shop)
        let form = try #require(RequestForm(text: out, requestIndex: 0))
        #expect(form.method == "POST")
        #expect(form.url == "{{host}}/teas/search")
        #expect(form.query == [.init(name: "limit", value: "10"), .init(name: "q", value: "{{term}}")])
        #expect(form.headers.map(\.name) == ["Accept", "X-Trace", "Content-Type"])
        #expect(form.body == .json([.init(name: "tea", rawValue: "\"Oolong\"")]))
        // The scripts, tags and comments of the request survive.
        let r = HTTPFileParser().parse(out).requests[0]
        #expect(r.tags["name"] == "listTeas" && r.tags["timeout"] == "5")
        #expect(r.responseHandlers.count == 1)
        #expect(r.httpVersion == "HTTP/1.1")
        #expect(out.hasPrefix("@host = http://127.0.0.1:4000\n# Tea shop requests (fictional)\n"))
        // Text after the request is byte-identical.
        let tail = shop[shop.range(of: "### Order a tea")!.lowerBound...]
        #expect(out.hasSuffix(String(tail)))
    }

    @Test func crlfFilesStayCRLF() throws {
        let crlf = shop.replacingOccurrences(of: "\n", with: "\r\n")
        let out = try RequestFormEditor.apply([.addHeader(name: "A", value: "1"), .addBodyField(name: "b", value: .raw("2"))],
                                              toRequest: 1, in: crlf)
        #expect(!out.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
        #expect(out.contains("Authorization: Bearer {{token}}\r\nA: 1\r\n\r\n{"))
        #expect(out.contains("\"note\": \"Leave at the \\\"door\\\"\",\r\n  \"b\": 2\r\n}"))
    }

    @Test func unicodeBeforeTheEditIsKept() throws {
        let text = "### Zamówienie ☕️ 🍵\nPOST http://127.0.0.1/zamówienia\n\n{\"herbata\": \"żółta 🍵\", \"ilość\": 1}\n"
        let out = try edit(text, .bodyFieldValue(1, .raw("2")), removed: "1", inserted: "2")
        #expect(out == "### Zamówienie ☕️ 🍵\nPOST http://127.0.0.1/zamówienia\n\n{\"herbata\": \"żółta 🍵\", \"ilość\": 2}\n")
        guard case .json(let f) = RequestForm(text: out, requestIndex: 0)?.body else { Issue.record("not JSON"); return }
        #expect(f[0].stringValue == "żółta 🍵")
    }

    @Test func everySampleRequestRoundTrips() throws {
        // Every request of every sample file: reading the form and writing every field back
        // unchanged leaves the file byte-identical.
        let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("samples")
        let files = (try? FileManager.default.contentsOfDirectory(at: samples, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "http" } ?? []
        #expect(files.count >= 5)
        var checked = 0
        for url in files {
            let text = try String(contentsOf: url, encoding: .utf8)
            for r in HTTPFileParser().parse(text).requests {
                let form = try #require(RequestForm(text: text, requestIndex: r.index))
                var edits: [RequestFormEdit] = [.url(form.url)]
                for (i, q) in form.query.enumerated() { edits.append(.queryValue(i, q.value)) }
                for (i, h) in form.headers.enumerated() { edits.append(.headerValue(i, h.value)) }
                if case .json(let f) = form.body { for (i, m) in f.enumerated() { edits.append(.bodyFieldValue(i, m.value)) } }
                #expect(try RequestFormEditor.apply(edits, toRequest: r.index, in: text) == text, "\(url.lastPathComponent) #\(r.index)")
                checked += 1
            }
        }
        #expect(checked > 30)
    }
}

@Suite("Adaptive layout and fold continuity")
struct AdaptiveLayoutTests {
    @Test func layoutForSizeClasses() {
        #expect(AdaptiveLayout.resolve(horizontalCompact: true, verticalCompact: false) == .compact)   // iPhone / folded Duo portrait
        #expect(AdaptiveLayout.resolve(horizontalCompact: false, verticalCompact: true) == .compact)   // large iPhone landscape
        #expect(AdaptiveLayout.resolve(horizontalCompact: true, verticalCompact: true) == .compact)    // small iPhone landscape
        #expect(AdaptiveLayout.resolve(horizontalCompact: false, verticalCompact: false) == .regular)  // iPad / unfolded Duo
    }

    @Test func requestNearTheCaret() {
        let file = HTTPFileParser().parse(shop)
        #expect(file.request(nearLine: 7)?.index == 0)     // GET line
        #expect(file.request(nearLine: 30)?.index == 1)    // inside the JSON body
        #expect(file.request(nearLine: 1)?.index == 0)     // file preamble → first request
        #expect(file.request(nearLine: 999)?.index == 3)
        #expect(HTTPFileParser().parse("").request(nearLine: 1) == nil)
    }

    @Test func referenceSurvivesARequestAddedAbove() throws {
        let file = HTTPFileParser().parse(shop)
        let ref = RequestReference(fileURL: URL(fileURLWithPath: "/tmp/shop.http"), request: file.requests[1])
        let edited = HTTPFileParser().parse("### New\nGET http://127.0.0.1/new\n\n" + shop)
        #expect(ref.resolve(in: edited)?.name == "Order a tea")
        #expect(ref.resolve(in: edited)?.index == 2)
    }

    @Test func referenceOfAnUnnamedRequestFollowsMethodAndURL() throws {
        let text = "GET http://127.0.0.1/a\n\n###\nPOST http://127.0.0.1/b\n"
        let ref = RequestReference(fileURL: URL(fileURLWithPath: "/tmp/x.http"), request: HTTPFileParser().parse(text).requests[1])
        let edited = HTTPFileParser().parse("PUT http://127.0.0.1/z\n\n###\n" + text)
        #expect(ref.resolve(in: edited)?.url == "http://127.0.0.1/b")
        #expect(ref.resolve(in: HTTPFileParser().parse("GET http://127.0.0.1/only\n"))?.url == "http://127.0.0.1/only")
    }

    @Test func formEditsKeepTheReference() throws {
        let file = HTTPFileParser().parse(shop)
        let ref = RequestReference(fileURL: URL(fileURLWithPath: "/tmp/shop.http"), request: file.requests[2])
        let out = try RequestFormEditor.apply(.addBodyField(name: "x", value: .raw("1")), toRequest: 2, in: shop)
        #expect(ref.resolve(in: HTTPFileParser().parse(out))?.index == 2)
    }
}

@Suite("CSV document editing (Data table)")
struct CSVDocumentTests {
    @Test func untouchedRowsKeepTheirText() throws {
        let text = "tea;\"qty\"\r\n\"Sencha\";2\r\nEarl Grey;  1\r\n"
        var doc = try CSVDocument(text: text)
        #expect(doc.columns == ["tea", "qty"])
        #expect(doc.rows == [["Sencha", "2"], ["Earl Grey", "  1"]])
        doc.setValue("3", row: 0, column: 1)
        #expect(doc.text == "tea;\"qty\"\r\nSencha;3\r\nEarl Grey;  1\r\n")
        doc.setValue("3", row: 0, column: 1) // same value: no change
        #expect(doc.text == "tea;\"qty\"\r\nSencha;3\r\nEarl Grey;  1\r\n")
    }

    @Test func addAndDeleteRows() throws {
        var doc = try CSVDocument(text: "a,b\n1,2\n")
        #expect(doc.addRow(["x, y", "say \"hi\""]) == 1)
        #expect(doc.text == "a,b\n1,2\n\"x, y\",\"say \"\"hi\"\"\"\n")
        doc.deleteRow(0)
        #expect(doc.text == "a,b\n\"x, y\",\"say \"\"hi\"\"\"\n")
        #expect(try CSVParser.parse(doc.text).rows == [["x, y", "say \"hi\""]])
    }

    @Test func fileWithoutFinalNewline() throws {
        var doc = try CSVDocument(text: "a,b\n1,2")
        doc.addRow(["3"])
        #expect(doc.text == "a,b\n1,2\n3,")
        doc.deleteRow(1)
        #expect(doc.text == "a,b\n1,2")
        doc.setValue("9", row: 0, column: 0)
        #expect(doc.text == "a,b\n9,2")
    }

    @Test func blankLinesAndQuotedNewlinesStay() throws {
        let text = "a,b\n\n\"multi\nline\",1\n\n2,3\n"
        var doc = try CSVDocument(text: text)
        #expect(doc.rows == [["multi\nline", "1"], ["2", "3"]])
        doc.setValue("4", row: 1, column: 1)
        #expect(doc.text == "a,b\n\n\"multi\nline\",1\n\n2,4\n")
        doc.deleteRow(0)
        #expect(doc.text == "a,b\n\n\n2,4\n")
    }

    @Test func encodingAndBOMArePreserved() throws {
        var utf8 = Data([0xEF, 0xBB, 0xBF]); utf8.append(Data("név,db\nzöld,1\n".utf8))
        var doc = try CSVDocument(data: utf8)
        doc.setValue("2", row: 0, column: 1)
        #expect(doc.data().prefix(3) == Data([0xEF, 0xBB, 0xBF]))
        #expect(try CSVParser.parse(data: doc.data()).rows == [["zöld", "2"]])

        let utf16 = try #require("tea\tqty\nSencha\t1\n".data(using: .utf16))
        var doc16 = try CSVDocument(data: utf16)
        doc16.addRow(["Bancha", "4"])
        #expect(try CSVParser.parse(data: doc16.data()).rows == [["Sencha", "1"], ["Bancha", "4"]])

        let cp = try #require("tea,note\nCaf\u{E9},1\n".data(using: .windowsCP1252))
        var docCP = try CSVDocument(data: cp)
        docCP.setValue("2", row: 0, column: 1)
        #expect(docCP.data() == "tea,note\nCaf\u{E9},2\n".data(using: .windowsCP1252))
    }

    @Test func sampleOrdersRoundTrip() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("samples/data/orders.csv")
        let data = try Data(contentsOf: url)
        let doc = try CSVDocument(data: data)
        #expect(doc.data() == data)
        #expect(doc.rows == (try CSVParser.parse(data: data)).rows)
    }
}

@Suite("Folder-relative paths")
struct FolderPathTests {
    @Test func privateVarAndVarAreTheSameFolder() {
        let folder = URL(fileURLWithPath: "/var/mobile/Containers/Data/Application/ABC/Library/Application Support/Samples")
        let file = URL(fileURLWithPath: "/private/var/mobile/Containers/Data/Application/ABC/Library/Application Support/Samples/kettle.openapi.json")
        #expect(FolderPath.relative(file, to: folder) == "kettle.openapi.json")
        #expect(FolderPath.relative(URL(fileURLWithPath: "/var/mobile/Containers/Data/Application/ABC/Library/Application Support/Samples/api/auth.http"),
                                    to: URL(fileURLWithPath: "/private/var/mobile/Containers/Data/Application/ABC/Library/Application Support/Samples")) == "api/auth.http")
    }

    @Test func outsideAndSiblingFolders() {
        let folder = URL(fileURLWithPath: "/private/var/x/Samples")
        #expect(FolderPath.relative(URL(fileURLWithPath: "/var/x/Samples2/a.http"), to: folder) == nil)
        #expect(FolderPath.relative(URL(fileURLWithPath: "/var/x/Samples"), to: folder) == nil)
        #expect(FolderPath.display(URL(fileURLWithPath: "/tmp/elsewhere/b.http"), in: folder) == "b.http")
        #expect(FolderPath.relative(URL(fileURLWithPath: "/var/x/Samples/./sub/../c.http"), to: folder) == "c.http")
    }
}
