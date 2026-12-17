import Foundation
import Testing
@testable import TeapotCore

@Suite("Variables used by a request")
struct RequestVariableUsageTests {
    @Test func originsOfEveryName() throws {
        let text = """
        @host = https://kettle.example

        ### Login
        POST {{host}}/login

        > {% client.global.set("token", response.body.token) %}

        ### Boil
        < {% request.variables.set("temp", "95") %}
        POST {{host}}/kettles/{{kettleId}}/boil?t={{temp}}
        Authorization: Bearer {{token}}
        X-Request-Id: {{$uuid}}
        X-Auth: {{$auth.token("kettle-service")}}
        X-User: {{user.name}}
        X-Secret: {{apiKey}}
        """
        let file = HTTPFileParser().parse(text)
        let catalog = VariableCatalog.build(
            environment: "dev",
            store: EnvironmentStore(publicDocument: try EnvironmentDocument(kind: .publicFile, text: #"{"dev": {"apiKey": "k"}}"#)),
            secrets: InMemorySecretStore(), fileVariables: file.variables, fileName: "kettle.http"
        )
        let usage = RequestVariableUsage.usage(of: file.requests[1], in: file, fileText: text, catalog: catalog)
        let byName = Dictionary(uniqueKeysWithValues: usage.map { ($0.name, $0.origin) })
        #expect(usage.map(\.name) == ["host", "kettleId", "temp", "token", "$uuid", "$auth.token(\"kettle-service\")", "user.name", "apiKey"])
        if case .defined(let c)? = byName["host"] { #expect(c.source == .fileVariable) } else { Issue.record("host") }
        #expect(byName["kettleId"] == .unresolved)
        #expect(byName["temp"] == .preRequestScript)
        #expect(byName["token"] == .setByHandler(request: "Login"))
        #expect(byName["$uuid"] == .dynamic)
        #expect(byName["$auth.token(\"kettle-service\")"] == .authProfile("kettle-service"))
        #expect(byName["user.name"] == .path)
        if case .defined(let c)? = byName["apiKey"] { #expect(c.value == "k") } else { Issue.record("apiKey") }
    }
}
