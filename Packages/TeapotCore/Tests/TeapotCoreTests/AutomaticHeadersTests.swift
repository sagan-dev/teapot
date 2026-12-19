import Foundation
import Testing
@testable import TeapotCore

@Suite("Headers tab: headers added when sent")
struct AutomaticHeadersTests {
    private func build(_ text: String, vars: [String: String] = [:]) throws -> (HTTPRequestDefinition, PreparedRequest) {
        let def = try #require(HTTPFileParser().parse(text).requests.first)
        let builder = RequestBuilder(resolver: VariableResolver(fileVariables: [:], environment: vars), baseDirectory: nil)
        return (def, try builder.build(def))
    }

    @Test func plainGet() throws {
        let (def, prepared) = try build("GET http://127.0.0.1:4000/teas\nAccept: application/json\n")
        let items = AutomaticHeaders.items(declared: def.headers.map { ($0.name, $0.value) }, prepared: prepared, url: prepared.url,
                                           method: def.method, hasBody: false, cookies: [], tags: def.tags)
        #expect(items.map(\.name) == ["Host", "User-Agent", "Accept-Encoding", "Connection"])
        #expect(items[0].value == "127.0.0.1:4000")
        #expect(items[1].value == HTTPExecutor.defaultUserAgent)
    }

    @Test func bodyCookiesAndOverrides() throws {
        let (def, prepared) = try build("POST https://api.example/orders\nUser-Agent: curl/8\n\n{\"tea\": \"Sencha\"}\n")
        let items = AutomaticHeaders.items(declared: def.headers.map { ($0.name, $0.value) }, prepared: prepared, url: prepared.url,
                                           method: def.method, hasBody: true, cookies: ["session=abc", "theme=dark"], tags: def.tags)
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })
        #expect(byName["Host"]?.value == "api.example")
        #expect(byName["User-Agent"] == nil) // set in the request
        #expect(byName["Content-Length"]?.value == "17")
        #expect(byName["Content-Length"]?.canOverride == false)
        #expect(byName["Content-Type"]?.value == "application/x-www-form-urlencoded")
        #expect(byName["Cookie"]?.value == "session=••••; theme=••••")
    }

    @Test func sigV4SignedHeadersAreMasked() throws {
        let text = "# @aws-sigv4 accessKey=AKIDEXAMPLE secretKey=secret region=eu-west-1 service=s3\nGET https://bucket.s3.amazonaws.com/tea.txt\n"
        let (def, prepared) = try build(text)
        let items = AutomaticHeaders.items(declared: def.headers.map { ($0.name, $0.value) }, prepared: prepared, url: prepared.url,
                                           method: def.method, hasBody: false, cookies: [], tags: def.tags)
        let auth = try #require(items.first { $0.name == "Authorization" })
        #expect(auth.value.contains("••••") && !auth.value.contains("AKIDEXAMPLE"))
        #expect(auth.source == "# @aws-sigv4")
        #expect(items.contains { $0.name.caseInsensitiveCompare("X-Amz-Date") == .orderedSame })
    }

    @Test func graphQLAndUnbuildable() throws {
        let items = AutomaticHeaders.items(declared: [], prepared: nil, url: URL(string: "http://localhost:80/graphql"), method: "GRAPHQL",
                                           hasBody: true, cookies: [], tags: ["oauth1": "consumerKey=k"])
        #expect(items.first?.value == "localhost")
        #expect(items.first { $0.name == "Content-Type" }?.value == "application/json")
        #expect(items.first { $0.name == "Authorization" }?.value == "signed when sent")
    }
}
