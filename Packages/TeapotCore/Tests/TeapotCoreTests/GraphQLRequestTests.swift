import Foundation
import Testing
@testable import TeapotCore

@Suite("GraphQL requests (.http)")
struct GraphQLRequestTests {
    func build(_ text: String, env: [String: String] = [:], operation: String? = nil, base: URL? = nil) throws -> PreparedRequest {
        let file = HTTPFileParser().parse(text)
        var builder = RequestBuilder(resolver: VariableResolver(fileVariables: file.variables, environment: env), baseDirectory: base)
        builder.graphQLOperationName = operation
        return try builder.build(file.requests[0])
    }

    func body(_ p: PreparedRequest) throws -> SpecValue { try SpecValue.parseJSON(String(decoding: p.body!, as: UTF8.self)) }

    @Test func jetBrainsBodyShape() throws {
        let p = try build("""
        GRAPHQL http://x/graphql
        Authorization: Bearer abc

        query ($name: String!, $capital: String!) {
          country(name: $name, capital: $capital) { name }
        }

        {
          "name": "{{country}}",
          "capital": "Paris"
        }
        """, env: ["country": "France"])
        #expect(p.method == "POST")
        #expect(p.headers.contains { $0.name == "Content-Type" && $0.value == "application/json" })
        #expect(p.headers.contains { $0.name == "Authorization" })
        let b = try body(p)
        #expect(b.members?.map(\.key) == ["query", "variables"])
        #expect(b["query"]?.string?.hasPrefix("query ($name: String!") == true)
        #expect(b["query"]?.string?.hasSuffix("}") == true)
        #expect(b["variables"] == .object([SpecMember("name", .string("France")), SpecMember("capital", .string("Paris"))]))
        #expect(p.graphQL?.operationName == nil)
        #expect(p.graphQL?.locationMapper.queryStartLine == 4)
    }

    @Test func namedOperationsSendOperationName() throws {
        let text = """
        GRAPHQL http://x/graphql

        query First { a }
        query Second { b }
        """
        let first = try body(try build(text))
        #expect(first.members?.map(\.key) == ["query", "operationName"])
        #expect(first["operationName"]?.string == "First")
        #expect(try body(try build(text, operation: "Second"))["operationName"]?.string == "Second")
        #expect(try body(try build("# @operation Second\n" + text))["operationName"]?.string == "Second")
        #expect(throws: RequestBuildError.graphQLOperationNotFound("Third")) { try build(text, operation: "Third") }
    }

    @Test func templatesInQueryAndVariablesAndInvalidJSON() throws {
        let p = try build("GRAPHQL {{gql}}\n\n{ teas(first: {{limit}}) { id } }\n\n{ \"x\": {{limit}} }", env: ["gql": "http://h/graphql", "limit": "2"])
        let b = try body(p)
        #expect(b["query"]?.string == "{ teas(first: 2) { id } }")
        #expect(b["variables"]?["x"] == .int(2))
        #expect(throws: RequestBuildError.self) { try build("GRAPHQL http://h\n\n{ a }\n\n{ \"x\": nope }") }
    }

    @Test func queryFromFile() throws {
        let dir = GraphQLSamples.directory
        let p = try build("GRAPHQL http://h/graphql\n\n< ./queries/tea-card.graphql\n\n{ \"id\": \"t-1\" }", base: dir)
        let b = try body(p)
        #expect(b["query"]?.string?.contains("query TeaCard($id: ID!)") == true)
        #expect(b["operationName"]?.string == "TeaCard")
        #expect(b["variables"]?["id"]?.string == "t-1")
        #expect(p.graphQL?.locationMapper.queryFile == "./queries/tea-card.graphql")
        #expect(throws: RequestBuildError.graphQLQueryFileNotFound("./missing.graphql")) {
            try build("GRAPHQL http://h/graphql\n\n< ./missing.graphql", base: dir)
        }
    }

    @Test func variablesSplitIsTokenAware() {
        let (q1, v1, _) = GQLRequestParts.splitText("mutation { placeOrder(input: { items: [] }) { id } }\n{\"a\": 1}")
        #expect(q1 == "mutation { placeOrder(input: { items: [] }) { id } }")
        #expect(v1 == "{\"a\": 1}")
        let (q2, v2, _) = GQLRequestParts.splitText("{ a }\n{ b }")
        #expect(v2 == nil && q2 == "{ a }\n{ b }")
        let (_, v3, _) = GQLRequestParts.splitText("query { a } {}")
        #expect(v3 == "{}")
        let (_, v4, _) = GQLRequestParts.splitText("# comment with { \"brace\"\nquery { a(s: \"}\") }")
        #expect(v4 == nil)
    }

    @Test func apqAndBatchBodies() throws {
        let apq = try body(try build("# @apq\nGRAPHQL http://h/graphql\n\nquery Q { a }"))
        #expect(apq["query"] == nil)
        #expect(apq["extensions"]?["persistedQuery"]?["version"] == .int(1))
        #expect(apq["extensions"]?["persistedQuery"]?["sha256Hash"]?.string == GQLHTTP.sha256Hex("query Q { a }"))
        let full = try { () throws -> PreparedRequest in
            let file = HTTPFileParser().parse("# @apq\nGRAPHQL http://h/graphql\n\nquery Q { a }")
            var b = RequestBuilder(resolver: VariableResolver(layers: []), baseDirectory: nil)
            b.persistedQuery = .register
            return try b.build(file.requests[0])
        }()
        #expect(try body(full)["query"]?.string == "query Q { a }")
        #expect(GQLHTTP.sha256Hex("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")

        let batch = try body(try build("# @batch\nGRAPHQL http://h/graphql\n\nquery A($x: Int) { a(x: $x) }\nquery B { b }\n\n{ \"x\": 1 }"))
        #expect(batch.array?.count == 2)
        #expect(batch.array?[0]["operationName"]?.string == "A")
        #expect(batch.array?[0]["variables"]?["x"] == .int(1))
        #expect(batch.array?[1]["variables"] == nil)
    }

    @Test func webSocketRequestsAndCurl() throws {
        let ws = try build("GRAPHQL ws://h:4000/graphql\nAuthorization: Bearer t\n\nsubscription { orderStatusChanged(orderId: \"o-1\") { status } }")
        #expect(ws.graphQL?.isWebSocket == true)
        #expect(ws.graphQL?.operationType == .subscription)
        #expect(!ws.headers.contains { $0.name == "Content-Type" })
        #expect(ws.curlCommand.hasPrefix("# GraphQL subscription over WebSocket"))
        let http = try build("GRAPHQL http://h/graphql\n\n{ a }")
        #expect(http.curlCommand == #"curl -X POST 'http://h/graphql' -H 'Content-Type: application/json' --data-raw '{"query":"{ a }"}' -L"#)
    }

    @Test func responsesErrorsAndLocationMapping() throws {
        let json = #"""
        {"errors":[{"message":"Not authorized","locations":[{"line":3,"column":5}],"path":["order","items",0,"note"],"extensions":{"code":"FORBIDDEN"}}],
         "data":{"order":{"items":[{"note":null}]}}}
        """#
        let r = try #require(GQLResponse.parse(Data(json.utf8))?.first)
        #expect(r.isPartial)
        #expect(!r.isRequestError)
        #expect(r.errors[0].pathText == "order.items[0].note")
        #expect(r.errors[0].code == "FORBIDDEN")
        #expect(r.errors[0].locations == [GQLLocation(line: 3, column: 5)])
        let mapper = GQLLocationMapper(queryStartLine: 10)
        #expect(mapper.map(GQLLocation(line: 3, column: 5)) == .httpFile(line: 12, column: 5))
        #expect(GQLLocationMapper(queryStartLine: nil, queryFile: "./q.graphql").map(GQLLocation(line: 2, column: 1)) == .queryFile(path: "./q.graphql", line: 2, column: 1))

        let requestError = try #require(GQLResponse.parse(Data(#"{"errors":[{"message":"Syntax Error"}]}"#.utf8))?.first)
        #expect(requestError.isRequestError)
        #expect(GQLResponse.parse(Data(#"[{"data":{"a":1}},{"data":{"b":2}}]"#.utf8))?.count == 2)
        #expect(GQLResponse.parse(Data(#"{"hello":"world"}"#.utf8)) == nil)
        #expect(GQLHTTP.isPersistedQueryNotFound(GQLResponse(try SpecValue.parseJSON(#"{"errors":[{"message":"PersistedQueryNotFound"}]}"#))))
    }
}
