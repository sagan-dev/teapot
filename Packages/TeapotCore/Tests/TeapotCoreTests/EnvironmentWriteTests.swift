import Foundation
import Testing
@testable import TeapotCore

/// Writes behind "add a missing variable" (inline popover, Add all…, Environments window):
/// minimal-diff edits of the env files and the Keychain path.
@Suite("Environment file writes")
struct EnvironmentWriteTests {
    static let custom = """
    {
        "$shared": { "apiKey": "public-demo-key" },
        "local": {
            "localUrl": "http://127.0.0.1:8080",
            "port":    8080,
            "ratio": 1.50
        },
        "empty": {}
    }

    """

    @Test func replacingAValueChangesOnlyThatValue() throws {
        let out = try #require(JSONTextEditor.setting(.string("http://127.0.0.1:9090"), at: ["local", "localUrl"], in: Self.custom))
        #expect(out == Self.custom.replacingOccurrences(of: "http://127.0.0.1:8080", with: "http://127.0.0.1:9090"))
    }

    @Test func newMemberFollowsTheIndentationOfItsSiblings() throws {
        let out = try #require(JSONTextEditor.setting(.string("tea.lover"), at: ["local", "username"], in: Self.custom))
        #expect(out == Self.custom.replacingOccurrences(of: "\"ratio\": 1.50\n", with: "\"ratio\": 1.50,\n        \"username\": \"tea.lover\"\n"))
        // Spacing and number spelling elsewhere are kept.
        #expect(out.contains("\"port\":    8080"))
    }

    @Test func oneLineObjectsStayOnOneLine() throws {
        let out = try #require(JSONTextEditor.setting(.string("x"), at: ["$shared", "region"], in: Self.custom))
        #expect(out.contains(#"{ "apiKey": "public-demo-key", "region": "x" }"#))
    }

    @Test func emptyObjectsAndNewEnvironments() throws {
        let filled = try #require(JSONTextEditor.setting(.string("1"), at: ["empty", "a"], in: Self.custom))
        #expect(filled.contains("\"empty\": {\n        \"a\": \"1\"\n    }"))
        let added = try #require(JSONTextEditor.setting(.string("pw"), at: ["staging", "password"], in: Self.custom))
        #expect(added.contains("\"empty\": {},\n    \"staging\": {\n        \"password\": \"pw\"\n    }\n}"))
        #expect(try OrderedJSON.parse(added)["staging"]?["password"]?.stringValue == "pw")
    }

    @Test func removingKeepsTheRest() throws {
        let middle = try #require(JSONTextEditor.removing(at: ["local", "port"], in: Self.custom))
        #expect(middle == Self.custom.replacingOccurrences(of: ",\n        \"port\":    8080", with: ""))
        let first = try #require(JSONTextEditor.removing(at: ["local", "localUrl"], in: Self.custom))
        #expect(first.contains("\"local\": {\n        \"port\":    8080,"))
        let only = try #require(JSONTextEditor.removing(at: ["$shared", "apiKey"], in: Self.custom))
        #expect(only.contains("\"$shared\": {},"))
        #expect(JSONTextEditor.removing(at: ["local", "missing"], in: Self.custom) == Self.custom)
    }

    @Test func crlfFilesKeepCRLF() throws {
        let crlf = Self.custom.replacingOccurrences(of: "\n", with: "\r\n")
        let out = try #require(JSONTextEditor.setting(.string("v"), at: ["local", "user"], in: crlf))
        #expect(!out.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
        #expect(out.contains("1.50,\r\n        \"user\": \"v\"\r\n"))
    }

    @Test func documentPatchesTheFileAndFallsBackToFormatting() throws {
        var doc = try EnvironmentDocument(kind: .publicFile, text: Self.custom)
        doc.setString("tea.lover", name: "username", in: "local")
        #expect(doc.text.contains("\"port\":    8080"))
        #expect(doc.text.hasPrefix("{\n    \"$shared\": { \"apiKey\""))
        doc.addEnvironment("prod")
        #expect(doc.text.contains("\"prod\": {}"))
        let removed = doc.remove("port", in: "local")
        #expect(removed)
        #expect(!doc.text.contains("port"))
        doc.setAuthEntry(.object([("Type", .string("Mock"))]), id: "demo", in: "local")
        #expect(try OrderedJSON.parse(doc.text)["local"]?["Security"]?["Auth"]?["demo"]?["Type"]?.stringValue == "Mock")
        doc.setAuthEntry(nil, id: "demo", in: "local")
        #expect(try OrderedJSON.parse(doc.text) == doc.root)
        // A new document has no source text: formatted output.
        var fresh = EnvironmentDocument(kind: .privateFile)
        fresh.setString("pw", name: "password", in: "local")
        #expect(fresh.text == "{\n  \"local\": {\n    \"password\": \"pw\"\n  }\n}\n")
    }

    @Test func storeWritesEveryLocation() throws {
        let secrets = InMemorySecretStore()
        var store = EnvironmentStore(publicDocument: try EnvironmentDocument(kind: .publicFile, text: Self.custom),
                                     privateDocument: nil, workspaceID: "ws-write")
        store.directory = nil
        try store.set("alice", name: "username", env: "local", location: .publicFile, secrets: secrets)
        try store.set("s3cr3t", name: "password", env: "local", location: .privateFile, secrets: secrets)
        try store.set("tok", name: "token", env: "local", location: .keychain(synchronizable: false), secrets: secrets)
        try store.set("shared-v", name: "region", env: EnvironmentSet.sharedKey, location: .publicFile, secrets: secrets)
        let vars = store.variables(for: "local", secrets: secrets)
        #expect(vars["username"] == "alice")
        #expect(vars["password"] == "s3cr3t")
        #expect(vars["token"] == "tok")
        #expect(vars["region"] == "shared-v")
        // Secrets never reach the committed file; the Keychain value is only a reference.
        let publicText = try #require(store.publicDocument?.text)
        #expect(!publicText.contains("s3cr3t") && !publicText.contains("tok\""))
        #expect(publicText.contains("\"port\":    8080"))
        let privateText = try #require(store.privateDocument?.text)
        #expect(privateText.contains("\"password\": \"s3cr3t\""))
        #expect(privateText.contains("\"token\": {\n      \"keychain\": true\n    }") || privateText.contains("\"keychain\": true"))
        #expect(try secrets.read(account: store.account(env: "local", name: "token")) == "tok")
    }

    @Test func suggestedLocationKeepsSecretsOutOfTheCommittedFile() {
        #expect(VariableCatalog.suggestedLocation(for: "password") == .keychain(synchronizable: false))
        #expect(VariableCatalog.suggestedLocation(for: "apiToken", keychainAvailable: false) == .privateFile)
        #expect(VariableCatalog.suggestedLocation(for: "username") == .publicFile)
        #expect(VariableCatalog.suggestedLocation(for: "localUrl") == .publicFile)
    }

    @Test func unresolvedOfOneRequestOnly() throws {
        let text = """
        ### Login
        POST {{baseUrl}}/login
        Content-Type: application/json

        {"user": "{{username}}", "password": "{{password}}"}

        > {% client.global.set("session", response.body.id); %}

        ### Kettles
        GET {{baseUrl}}/kettles?session={{session}}
        X-Trace: {{traceId}}

        """
        let file = HTTPFileParser().parse(text)
        let resolver = VariableResolver(fileVariables: [:], environment: ["baseUrl": "http://127.0.0.1:4180"])
        #expect(VariableCatalog.unresolved(in: file.requests[0], fileText: text, resolver: resolver) == ["username", "password"])
        #expect(VariableCatalog.unresolved(in: file.requests[1], fileText: text, resolver: resolver) == ["traceId"])
    }
}
