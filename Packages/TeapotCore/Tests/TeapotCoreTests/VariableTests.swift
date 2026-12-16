import Foundation
import Testing
@testable import TeapotCore

private let fixedDynamic = DynamicVariables(
    now: { Date(timeIntervalSince1970: 1_700_000_000) },
    uuid: { UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")! },
    randomInt: { $0.lowerBound },
    processEnvironment: { ["TEAPOT_TEST": "brewing"] }
)

@Suite("Variable substitution")
struct VariableTests {
    @Test func substitutesFromLayersInOrder() {
        let r = VariableResolver(fileVariables: ["host": "file-host"], environment: ["host": "env-host", "token": "t0k"])
        #expect(r.resolve("{{host}}/a?t={{token}}").text == "file-host/a?t=t0k")
    }

    @Test func whitespaceInsideBracesIsAllowed() {
        let r = VariableResolver(layers: [["id": "7"]])
        #expect(r.resolve("/items/{{ id }}").text == "/items/7")
    }

    @Test func unresolvedVariablesAreKeptAndReported() {
        let r = VariableResolver(layers: [["a": "1"]])
        let res = r.resolve("{{a}}-{{missing}}-{{missing}}-{{other}}")
        #expect(res.text == "1-{{missing}}-{{missing}}-{{other}}")
        #expect(res.unresolved == ["missing", "other"])
    }

    @Test func recursiveValuesResolve() {
        let r = VariableResolver(layers: [["base": "https://{{domain}}/v{{version}}", "domain": "api.example.com", "version": "2"]])
        #expect(r.resolve("{{base}}/me").text == "https://api.example.com/v2/me")
    }

    @Test func cyclesTerminate() {
        let r = VariableResolver(layers: [["a": "{{b}}", "b": "{{a}}"]])
        let res = r.resolve("{{a}}")
        #expect(res.text.contains("{{"))
    }

    @Test func unclosedBracesAreLiteral() {
        let r = VariableResolver(layers: [["a": "1"]])
        #expect(r.resolve("x {{a}} {{ y").text == "x 1 {{ y")
        #expect(r.resolve("{{}}").text == "{{}}")
    }

    @Test func dynamicVariables() {
        let r = VariableResolver(layers: [], dynamic: fixedDynamic)
        #expect(r.resolve("{{$uuid}}").text == "6f9619ff-8b86-d011-b42d-00c04fc964ff")
        #expect(r.resolve("{{$random.uuid}}").text == "6f9619ff-8b86-d011-b42d-00c04fc964ff")
        #expect(r.resolve("{{$timestamp}}").text == "1700000000")
        #expect(r.resolve("{{$isoTimestamp}}").text == "2023-11-14T22:13:20.000Z")
        #expect(r.resolve("{{$randomInt}}").text == "0")
        #expect(r.resolve("{{$random.integer(5, 10)}}").text == "5")
        #expect(r.resolve("{{$random.hexadecimal(4)}}").text == "0000")
        #expect(r.resolve("{{$random.alphabetic(3)}}").text == "aaa")
        #expect(r.resolve("{{$random.email}}").text == "aaaaaaaa@example.com")
        #expect(r.resolve("{{$env.TEAPOT_TEST}}").text == "brewing")
        #expect(r.resolve("{{$nope}}").unresolved == ["$nope"])
    }

    @Test func variableNamesAreListed() {
        #expect(VariableResolver.variableNames(in: "{{a}}/{{ b }}/{{$uuid}}") == ["a", "b", "$uuid"])
    }
}

@Suite("Environments")
struct EnvironmentTests {
    @Test func parsesJetBrainsEnvFile() throws {
        let json = """
        { "$shared": { "version": "v1", "retries": 3 },
          "dev": { "host": "http://localhost:8080", "debug": true, "nested": {"x": 1} },
          "prod": { "host": "https://api.example.com" } }
        """
        let set = try EnvironmentSet.parse(Data(json.utf8))
        #expect(set.names == ["dev", "prod"])
        #expect(set.shared == ["version": "v1", "retries": "3"])
        let dev = set.variables(for: "dev")
        #expect(dev["host"] == "http://localhost:8080")
        #expect(dev["debug"] == "true")
        #expect(dev["nested"] == "{\"x\":1}")
        #expect(dev["version"] == "v1")
        #expect(set.variables(for: nil) == set.shared)
        #expect(set.variables(for: "unknown") == set.shared)
    }

    @Test func privateOverridesPublicPerVariable() throws {
        let pub = try EnvironmentSet.parse(Data(#"{"dev": {"host": "h", "token": "public"}, "$shared": {"a": "1"}}"#.utf8))
        let priv = try EnvironmentSet.parse(Data(#"{"dev": {"token": "secret"}, "staging": {"token": "s"}, "$shared": {"b": "2"}}"#.utf8))
        let merged = pub.merging(priv)
        #expect(merged.variables(for: "dev") == ["host": "h", "token": "secret", "a": "1", "b": "2"])
        #expect(merged.names == ["dev", "staging"])
    }

    @Test func environmentOverridesShared() throws {
        let set = try EnvironmentSet.parse(Data(#"{"$shared": {"host": "shared"}, "dev": {"host": "dev"}}"#.utf8))
        #expect(set.variables(for: "dev")["host"] == "dev")
    }

    @Test func loadsFromDirectory() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("env-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"dev": {"host": "http://localhost", "token": "placeholder"}}"#.utf8)
            .write(to: dir.appendingPathComponent(EnvironmentSet.publicFileName))
        try Data(#"{"dev": {"token": "from-private"}}"#.utf8)
            .write(to: dir.appendingPathComponent(EnvironmentSet.privateFileName))
        let set = try EnvironmentSet.load(from: dir)
        #expect(set.variables(for: "dev") == ["host": "http://localhost", "token": "from-private"])
    }

    @Test func missingFilesGiveEmptySet() throws {
        let set = try EnvironmentSet.load(from: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)"))
        #expect(set.names.isEmpty)
    }

    @Test func malformedFileThrows() {
        #expect(throws: (any Error).self) { try EnvironmentSet.parse(Data("{ nope".utf8)) }
        #expect(throws: EnvironmentError.notAnObject) { try EnvironmentSet.parse(Data("[1,2]".utf8)) }
    }
}

@Suite("Request builder")
struct RequestBuilderTests {
    let fixtures = Bundle.module.url(forResource: "Fixtures", withExtension: nil)!

    func build(_ text: String, env: [String: String] = [:]) throws -> PreparedRequest {
        let file = HTTPFileParser().parse(text)
        let builder = RequestBuilder(
            resolver: VariableResolver(fileVariables: file.variables, environment: env, dynamic: fixedDynamic),
            baseDirectory: fixtures
        )
        return try builder.build(file.requests[0])
    }

    @Test func substitutesEverywhere() throws {
        let p = try build("""
        @path = /items
        ###
        POST {{host}}{{path}}?id={{$randomInt}}
        Authorization: Bearer {{token}}
        X-{{hname}}: 1

        {"token": "{{token}}", "missing": "{{nope}}"}
        """, env: ["host": "https://api.example.com", "token": "abc", "hname": "Trace"])
        #expect(p.url.absoluteString == "https://api.example.com/items?id=0")
        #expect(p.headers.map(\.name) == ["Authorization", "X-Trace"])
        #expect(p.headers[0].value == "Bearer abc")
        #expect(String(data: p.body!, encoding: .utf8) == #"{"token": "abc", "missing": "{{nope}}"}"#)
        #expect(p.unresolvedVariables == ["nope"])
    }

    @Test func unresolvedURLVariableIsAnError() {
        #expect(throws: RequestBuildError.unresolvedVariables(["host"])) { try build("GET {{host}}/x") }
    }

    @Test func schemeDefaultsToHTTP() throws {
        #expect(try build("GET localhost:8080/health").url.absoluteString == "http://localhost:8080/health")
    }

    @Test func percentEncodesLiteralSpaces() throws {
        #expect(try build("GET http://x/a b?q=c d").url.absoluteString == "http://x/a%20b?q=c%20d")
    }

    @Test func bodyFileIsReadRelativeToBaseDirectory() throws {
        let p = try build("POST http://x/upload\n\n< ./payload.json")
        #expect(String(data: p.body!, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) == #"{"hello":"world"}"#)
    }

    @Test func missingBodyFileIsAnError() {
        #expect(throws: RequestBuildError.bodyFileNotFound("./nope.json")) { try build("POST http://x\n\n< ./nope.json") }
    }

    @Test func graphQLBecomesJSONPost() throws {
        let p = try build("GRAPHQL http://x/graphql\n\nquery { me { id } }")
        #expect(p.method == "POST")
        let obj = try JSONSerialization.jsonObject(with: p.body!) as? [String: String]
        #expect(obj == ["query": "query { me { id } }"])
        #expect(p.headers.contains { $0.name == "Content-Type" && $0.value == "application/json" })
    }

    @Test func tagsCarryOverToPreparedRequest() throws {
        let p = try build("# @no-redirect\n# @timeout 2.5\nGET http://x")
        #expect(p.followRedirects == false)
        #expect(p.timeout == 2.5)
    }

    @Test func curlExport() throws {
        let p = try build("POST http://x/a\nContent-Type: text/plain\n\nit's")
        #expect(p.curlCommand == #"curl -X POST 'http://x/a' -H 'Content-Type: text/plain' --data-raw 'it'\''s' -L"#)
    }
}
