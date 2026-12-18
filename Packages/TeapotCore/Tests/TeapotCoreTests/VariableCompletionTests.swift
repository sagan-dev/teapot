import Foundation
import Testing
@testable import TeapotCore

@Suite("{{variable}} completion in value fields")
struct VariableCompletionTests {
    private func caret(_ s: String) -> (String, Int) {
        let r = s.range(of: "|")!
        let text = s.replacingCharacters(in: r, with: "")
        return (text, s.utf16.distance(from: s.startIndex, to: r.lowerBound))
    }

    @Test func contextAfterOpenBraces() throws {
        var (t, c) = caret("Bearer {{to|")
        #expect(VariableCompletion.context(in: t, caret: c) == .init(start: 7, end: 11, prefix: "to"))
        (t, c) = caret("{{|")
        #expect(VariableCompletion.context(in: t, caret: c)?.prefix == "")
        (t, c) = caret("{{host}}/teas|")
        #expect(VariableCompletion.context(in: t, caret: c) == nil)
        (t, c) = caret("{{a b|")
        #expect(VariableCompletion.context(in: t, caret: c) == nil)
        (t, c) = caret("{{$random.integer(1, |")
        #expect(VariableCompletion.context(in: t, caret: c)?.prefix == "$random.integer(1,")
        (t, c) = caret("{{host}}/{{i|d}}")
        #expect(VariableCompletion.context(in: t, caret: c) == .init(start: 9, end: 12, prefix: "i"))
        // Emoji before the braces: offsets are UTF-16.
        (t, c) = caret("🫖 {{h|")
        #expect(VariableCompletion.context(in: t, caret: c)?.start == 3)
    }

    @Test func insertCloses() throws {
        var (t, c) = caret("Bearer {{to|")
        var ctx = try #require(VariableCompletion.context(in: t, caret: c))
        var out = VariableCompletion.insert("token", into: t, context: ctx)
        #expect(out.text == "Bearer {{token}}")
        #expect(out.caret == 16)
        // Existing closing braces are reused.
        (t, c) = caret("{{host}}/{{i|d}}/x")
        ctx = try #require(VariableCompletion.context(in: t, caret: c))
        out = VariableCompletion.insert("orderId", into: t, context: ctx)
        #expect(out.text == "{{host}}/{{orderId}}/x")
        #expect(out.caret == 20)
    }

    @Test func matchesPrefixFirst() {
        let items = ["host", "authHost", "hostname", "token"].map { VariableCompletion.Item(name: $0, kind: .environment, detail: "") }
        #expect(VariableCompletion.matches(items, prefix: "ho").map(\.name) == ["host", "hostname", "authHost"])
        #expect(VariableCompletion.matches(items, prefix: "HOST").map(\.name) == ["host", "hostname", "authHost"])
        #expect(VariableCompletion.matches(items, prefix: "token").isEmpty)
        #expect(VariableCompletion.matches(items, prefix: "").count == 4)
    }

    @Test func itemsFromEveryLayerWithSecretsMasked() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try #"{"dev": {"host": "http://127.0.0.1:4000"}}"#.write(to: dir.appendingPathComponent("http-client.env.json"), atomically: true, encoding: .utf8)
        try #"{"dev": {"password": "s3cret"}}"#.write(to: dir.appendingPathComponent("http-client.private.env.json"), atomically: true, encoding: .utf8)
        let store = try EnvironmentStore.load(from: dir)
        let catalog = VariableCatalog.build(environment: "dev", store: store, secrets: InMemorySecretStore(),
                                            fileVariables: ["page": "2"], fileName: "a.http", globals: ["orderId": .string("o-1")])
        let items = VariableCompletion.items(catalog: catalog, requestScriptNames: ["qty"], handlerNames: ["token", "orderId"],
                                             authProfiles: ["kettle"])
        let names = items.map(\.name)
        #expect(Array(names.prefix(6)) == ["qty", "page", "host", "password", "orderId", "token"])
        #expect(names.contains("$auth.token(\"kettle\")"))
        #expect(names.contains("$uuid"))
        #expect(items.first { $0.name == "password" }?.detail.hasPrefix("••••••") == true)
        #expect(items.first { $0.name == "host" }?.detail == "http://127.0.0.1:4000 · dev")
        #expect(items.first { $0.name == "orderId" }?.kind == .global)
    }
}
