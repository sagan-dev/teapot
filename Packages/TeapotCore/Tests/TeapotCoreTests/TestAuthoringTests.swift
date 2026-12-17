import Foundation
import Testing
@testable import TeapotCore

@Suite("Tests tab authoring")
struct TestAuthoringTests {
    private let file = """
    ### List kettles
    GET https://kettle.example/kettles

    > {%
        client.test("status ok", () => client.assert(response.status === 200));
        client.test('has kettles', function () {});
    %}

    ### Boil
    POST https://kettle.example/kettles/1/boil

    ### One-liner
    GET https://kettle.example/ping

    > {% client.test(`pong`, () => {}) %}
    """

    @Test func declaredNamesWithLines() {
        let parsed = HTTPFileParser().parse(file)
        let tests = TestAuthoring.declaredTests(of: parsed.requests[0])
        #expect(tests.map(\.name) == ["status ok", "has kettles"])
        #expect(tests.map(\.line) == [5, 6])
        #expect(TestAuthoring.declaredTests(of: parsed.requests[2]).map(\.name) == ["pong"])
        #expect(TestAuthoring.declaredTests(of: parsed.requests[1]).isEmpty)
    }

    @Test func insertIntoExistingHandler() {
        for nl in ["\n", "\r\n"] {
            let text = file.replacingOccurrences(of: "\n", with: nl)
            let parsed = HTTPFileParser().parse(text)
            let out = TestAuthoring.insert("X;", into: parsed.requests[0], fileText: text)
            #expect(out == text.replacingOccurrences(of: "function () {});" + nl + "%}", with: "function () {});" + nl + "    X;" + nl + "%}"))
            let reparsed = HTTPFileParser().parse(out)
            #expect(reparsed.requests.count == 3)
        }
    }

    @Test func insertIntoOneLineHandler() {
        let parsed = HTTPFileParser().parse(file)
        let out = TestAuthoring.insert("X;", into: parsed.requests[2], fileText: file)
        #expect(out.hasSuffix("> {% client.test(`pong`, () => {}) X; %}"))
    }

    @Test func newHandlerAfterRequest() {
        let parsed = HTTPFileParser().parse(file)
        let out = TestAuthoring.insert("X;", into: parsed.requests[1], fileText: file)
        #expect(out.contains("POST https://kettle.example/kettles/1/boil\n\n> {%\n    X;\n%}\n\n### One-liner"))
        let reparsed = HTTPFileParser().parse(out)
        #expect(reparsed.requests[1].responseHandlers.count == 1)
        #expect(TestAuthoring.declaredTests(of: reparsed.requests[0]).count == 2)
    }

    @Test func snippets() {
        let path: [TestAuthoring.PathSegment] = [.key("items"), .index(0), .key("content-type")]
        #expect(TestAuthoring.accessor(path) == "response.body.items[0][\"content-type\"]")
        #expect(TestAuthoring.displayPath(path) == "$.items[0].content-type")
        #expect(TestAuthoring.snippet(.status(200)).hasPrefix("client.test(\"Status is 200\""))
        #expect(TestAuthoring.snippet(.jsonPathEquals([.key("id")], .number(7))).contains("JSON.stringify(7)"))
        #expect(TestAuthoring.snippet(.saveToGlobal([.key("token")], variable: "token")) == "client.global.set(\"token\", response.body.token);")
        #expect(TestAuthoring.snippet(.headerEquals("X-A", "say \"hi\"")).contains("\"say \\\"hi\\\"\""))
        let names = TestAuthoring.testNames(in: TestAuthoring.snippet(.bodyContains("tea")))
        #expect(names.map(\.name) == ["Body contains tea"])
    }

    @Test func jsonPaths() {
        let value = JSONValue.object(["b": .array([.number(1)]), "a": .string("x")])
        let paths = TestAuthoring.paths(in: value).map { TestAuthoring.displayPath($0.path) }
        #expect(paths == ["$.a", "$.b", "$.b[0]"])
    }

    @Test func valueUnderPointer() throws {
        let json = """
        {
          "items": [
            {"id": 7, "name": "Front \\"counter\\"", "ok": true}
          ]
        }
        """
        let ns = json as NSString
        let seven = try #require(TestAuthoring.value(at: ns.range(of: "7").location, in: json))
        #expect(TestAuthoring.displayPath(seven.path) == "$.items[0].id")
        #expect(seven.value == .number(7))
        let name = try #require(TestAuthoring.value(at: ns.range(of: "Front").location, in: json))
        #expect(TestAuthoring.displayPath(name.path) == "$.items[0].name")
        #expect(name.value == .string("Front \"counter\""))
        let key = try #require(TestAuthoring.value(at: ns.range(of: "\"ok\"").location + 1, in: json))
        #expect(key.value == .bool(true))
        #expect(TestAuthoring.value(at: 0, in: json)?.path == [])
    }

    @Test func builtNames() {
        let names = TestAuthoring.testNames(in: """
        client.test("stamp for " + id, () => {});
        client.test(`row ${n} ok`, () => {});
        client.test("plain", () => {});
        """)
        #expect(names.map(\.name) == ["stamp for ", "row ", "plain"])
        #expect(names.map(\.isPrefix) == [true, true, false])
        #expect(TestAuthoring.DeclaredTest(name: "stamp for ", line: 1, isPrefix: true).matches("stamp for K7"))
    }
}
