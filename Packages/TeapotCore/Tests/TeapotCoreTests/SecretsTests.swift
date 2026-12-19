import Foundation
import Testing
@testable import TeapotCore

private let publicEnv = """
{
    "$shared": {"apiVersion": "v1", "region": "eu-tea"},
    "dev": {
        "host": "http://localhost:8080",
        "port": 8080,
        "Security": {"Auth": {"kettle": {"Type": "OAuth2", "Grant Type": "Client Credentials", "Client ID": "kettle-cli"}}}
    },
    "prod": {"host": "https://api.teapot.example"}
}
"""

private let privateEnv = """
{
  "$shared": {"region": "eu-private"},
  "dev": {
    "password": "pa55-for-dev",
    "token": {"keychain": true},
    "Security": {"Auth": {"kettle": {"Client Secret": "kettle-secret-dev"}}}
  }
}
"""

private func makeStore(secrets: InMemorySecretStore) throws -> EnvironmentStore {
    var store = EnvironmentStore(
        publicDocument: try EnvironmentDocument(kind: .publicFile, text: publicEnv),
        privateDocument: try EnvironmentDocument(kind: .privateFile, text: privateEnv),
        workspaceID: "ws-test"
    )
    try secrets.write("tok-from-keychain", account: store.account(env: "dev", name: "token"), synchronizable: false)
    store.directory = nil
    return store
}

@Suite("Ordered JSON")
struct OrderedJSONTests {
    @Test func roundTripKeepsKeyOrderAndNumbers() throws {
        let text = #"{"zeta": 1, "alpha": {"b": [1, 2.50, true, null], "a": "x\"y\n"}, "empty": {}, "list": []}"#
        let json = try OrderedJSON.parse(text)
        #expect(json.keys == ["zeta", "alpha", "empty", "list"])
        #expect(json.formatted() == """
        {
          "zeta": 1,
          "alpha": {
            "b": [
              1,
              2.50,
              true,
              null
            ],
            "a": "x\\"y\\n"
          },
          "empty": {},
          "list": []
        }
        """)
        #expect(try OrderedJSON.parse(json.formatted()) == json)
    }

    @Test func unicodeEscapes() throws {
        let json = try OrderedJSON.parse(#"{"cup": "☕ 🫖"}"#)
        #expect(json["cup"]?.stringValue == "☕ 🫖")
    }

    @Test func reportsErrors() {
        #expect(throws: OrderedJSON.ParseError.self) { try OrderedJSON.parse(#"{"a": }"#) }
        #expect(throws: OrderedJSON.ParseError.self) { try OrderedJSON.parse(#"{"a": 1} x"#) }
    }
}

@Suite("Environments, Keychain references and precedence")
struct EnvironmentStoreTests {
    @Test func legacyEnvironmentSetSkipsSecurityAndKeychainReferences() throws {
        let set = try EnvironmentSet.parse(Data(privateEnv.utf8))
        #expect(set.environments["dev"] == ["password": "pa55-for-dev"])
        let pub = try EnvironmentSet.parse(Data(publicEnv.utf8))
        #expect(pub.environments["dev"]?["Security"] == nil)
        #expect(pub.environments["dev"]?["port"] == "8080")
    }

    @Test func definitionsFollowResolutionOrder() throws {
        let secrets = InMemorySecretStore()
        let store = try makeStore(secrets: secrets)
        let vars = store.variables(for: "dev", secrets: secrets)
        #expect(vars["host"] == "http://localhost:8080")
        #expect(vars["token"] == "tok-from-keychain")
        #expect(vars["region"] == "eu-private") // private $shared over public $shared
        #expect(vars["apiVersion"] == "v1")
        #expect(vars["Security"] == nil)
        let defs = store.definitions(for: "dev", secrets: secrets).filter { $0.name == "region" }
        #expect(defs.map(\.source) == [.privateEnv, .publicEnv])
        #expect(store.environmentNames == ["dev", "prod"])
    }

    @Test func missingKeychainItemIsReported() throws {
        let secrets = InMemorySecretStore()
        var store = try makeStore(secrets: secrets)
        try secrets.delete(account: store.account(env: "dev", name: "token"))
        let def = store.definitions(for: "dev", secrets: secrets).first { $0.name == "token" }
        #expect(def?.value == nil)
        #expect(def?.error == "Not in Keychain on this Mac")
        store.workspaceID = "other"
        #expect(store.variables(for: "dev", secrets: secrets)["token"] == nil)
    }

    @Test func catalogShowsWinnerAndOverriddenValues() throws {
        let secrets = InMemorySecretStore()
        let store = try makeStore(secrets: secrets)
        let catalog = VariableCatalog.build(
            environment: "dev", store: store, secrets: secrets,
            fileVariables: ["host": "http://file-host"], fileName: "demo.http",
            globals: ["host": .string("global-host"), "sessionId": .number(7)]
        )
        let host = try #require(catalog.row("host"))
        #expect(host.winner.source == .fileVariable)
        #expect(host.candidates.map(\.source) == [.fileVariable, .publicEnv, .global])
        let token = try #require(catalog.row("token"))
        #expect(token.isSecret)
        #expect(token.winner.value == "tok-from-keychain")
        #expect(catalog.row("sessionId")?.winner.value == "7")
        #expect(catalog.row("sessionId")?.winner.scope == "global")
    }

    @Test func unresolvedNamesInFile() {
        let r = VariableResolver(layers: [["host": "h"]])
        let text = "GET {{host}}/a/{{id}}?x={{$uuid}}&t={{$auth.token(\"x\")}}&u={{user.name}}&again={{id}}&{{missing}}"
        #expect(VariableCatalog.unresolved(in: text, resolver: r) == ["id", "missing"])
    }

    @Test func writeBackKeepsOrderAndIndent() throws {
        let secrets = InMemorySecretStore()
        var store = try makeStore(secrets: secrets)
        try store.update("http://localhost:9090", name: "host", env: "dev", secrets: secrets)
        try store.set("42", name: "kettleId", env: "dev", location: .publicFile, secrets: secrets)
        try store.remove("port", env: "dev", secrets: secrets)
        store.addEnvironment("staging")
        // Minimal diff: only the changed members; the file's own layout (4 spaces, one-line
        // objects) is kept.
        #expect(store.publicDocument!.text == """
        {
            "$shared": {"apiVersion": "v1", "region": "eu-tea"},
            "dev": {
                "host": "http://localhost:9090",
                "Security": {"Auth": {"kettle": {"Type": "OAuth2", "Grant Type": "Client Credentials", "Client ID": "kettle-cli"}}},
                "kettleId": "42"
            },
            "prod": {"host": "https://api.teapot.example"},
            "staging": {}
        }
        """)
    }

    @Test func moveToKeychainLeavesOnlyAReference() throws {
        let secrets = InMemorySecretStore()
        var store = try makeStore(secrets: secrets)
        #expect(store.privatePlainValues.map { "\($0.env)/\($0.name)" } == ["$shared/region", "dev/password"])
        try store.moveToKeychain("password", env: "dev", secrets: secrets)
        #expect(!store.privateDocument!.text.contains("pa55-for-dev"))
        #expect(store.privateDocument!.text.contains(#""password": {\#n      "keychain": true\#n    }"#))
        #expect(try secrets.read(account: "ws-test/dev/password") == "pa55-for-dev")
        #expect(store.variables(for: "dev", secrets: secrets)["password"] == "pa55-for-dev")
        // The private file still parses (JetBrains compatibility).
        _ = try EnvironmentSet.parse(Data(store.privateDocument!.text.utf8))

        try store.update("new-pass", name: "password", env: "dev", secrets: secrets)
        #expect(try secrets.read(account: "ws-test/dev/password") == "new-pass")
        #expect(!store.privateDocument!.text.contains("new-pass"))

        try store.moveToPrivateFile("password", env: "dev", secrets: secrets)
        #expect(try secrets.read(account: "ws-test/dev/password") == nil)
        #expect(store.privateDocument!.entry("password", in: "dev") == .value("new-pass"))
    }

    @Test func iCloudReferenceAndRemoval() throws {
        let secrets = InMemorySecretStore()
        var store = try makeStore(secrets: secrets)
        try store.set("sync-me", name: "apiKey", env: "prod", location: .keychain(synchronizable: true), secrets: secrets)
        #expect(secrets.isSynchronizable("ws-test/prod/apiKey"))
        #expect(store.privateDocument!.entry("apiKey", in: "prod") == .secret(SecretReference(synchronizable: true)))
        #expect(store.privateDocument!.text.contains(#""keychain": "icloud""#))
        try store.remove("apiKey", env: "prod", secrets: secrets)
        #expect(try secrets.read(account: "ws-test/prod/apiKey") == nil)
        #expect(store.privateDocument!.entry("apiKey", in: "prod") == nil)
    }

    @Test func saveWritesFilesAndWorkspaceID() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("env-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try publicEnv.write(to: dir.appendingPathComponent(EnvironmentSet.publicFileName), atomically: true, encoding: .utf8)
        let secrets = InMemorySecretStore()
        var store = try EnvironmentStore.load(from: dir)
        #expect(store.privateDocument == nil)
        try store.set("s3cret-value", name: "token", env: "dev", location: .keychain(synchronizable: false), secrets: secrets)
        try store.save()
        let reloaded = try EnvironmentStore.load(from: dir)
        #expect(reloaded.workspaceID == store.workspaceID)
        #expect(reloaded.variables(for: "dev", secrets: secrets)["token"] == "s3cret-value")
        let privateText = try String(contentsOf: dir.appendingPathComponent(EnvironmentSet.privateFileName), encoding: .utf8)
        #expect(!privateText.contains("s3cret-value"))
    }

    @Test func authConfigurationsMergePrivateKeys() throws {
        let store = try makeStore(secrets: InMemorySecretStore())
        let configs = store.authConfigurations(for: "dev")
        #expect(configs.map(\.id) == ["kettle"])
        let c = AuthConfig.parse(id: "kettle", json: configs[0].json)
        #expect(c.clientSecret == "kettle-secret-dev")
        #expect(c.grantType == .clientCredentials)
        #expect(store.authConfigurations(for: "prod").isEmpty)
    }
}

@Suite("Redaction")
struct RedactionTests {
    let redactor = Redactor(secrets: ["tok-from-keychain", "pa55", "abc"])

    @Test func masksCredentialHeadersKeepingScheme() {
        #expect(redactor.redactHeader(name: "Authorization", value: "Bearer eyJhbGciOi.x.y") == "Bearer ••••••")
        #expect(redactor.redactHeader(name: "authorization", value: "Basic dXNlcjpwYXNz") == "Basic ••••••")
        #expect(redactor.redactHeader(name: "X-API-Key", value: "k-123") == "••••••")
        #expect(redactor.redactHeader(name: "Accept", value: "application/json") == "application/json")
        #expect(redactor.redactHeader(name: "X-Trace", value: "id=tok-from-keychain") == "id=••••••")
    }

    @Test func shortValuesAreNotMasked() {
        #expect(redactor.secrets == ["tok-from-keychain", "pa55"])
        #expect(redactor.redact("abc pa55") == "abc ••••••")
    }

    @Test func curlExportIsMaskedUnlessRequested() throws {
        let req = PreparedRequest(method: "POST", url: URL(string: "https://api.teapot.example/brew?key=tok-from-keychain")!,
                                  headers: [HTTPHeader(name: "Authorization", value: "Bearer tok-from-keychain"),
                                            HTTPHeader(name: "Content-Type", value: "application/json")],
                                  body: Data(#"{"password":"pa55"}"#.utf8))
        let masked = req.curlCommand(redactor: redactor)
        #expect(!masked.contains("tok-from-keychain"))
        #expect(!masked.contains("pa55"))
        #expect(masked.contains("'Authorization: Bearer ••••••'"))
        #expect(masked.contains("key=••••••"))
        #expect(req.curlCommand(redactor: redactor, includeSecrets: true) == req.curlCommand)
    }

    @Test func consoleLinesFromScriptsAreMasked() async throws {
        let server = try TestServer { _ in .init(status: 200, body: Data("{}".utf8)) }
        let port = try await server.start()
        defer { server.stop() }
        let file = HTTPFileParser().parse("""
        GET http://127.0.0.1:\(port)/brew
        Authorization: Bearer {{token}}

        > {%
          client.log("token is " + request.environment.get("token"));
        %}
        """)
        let runner = RequestRunner(globals: GlobalVariableStore())
        let ctx = RunContext(file: file, environment: ["token": "tok-from-keychain"], redactor: redactor)
        let results = await runner.run(file.requests[0], context: ctx)
        #expect(results[0].console.map(\.text) == ["token is ••••••"])
        // The request itself still carries the real value.
        #expect(results[0].prepared?.headers.first?.value == "Bearer tok-from-keychain")
    }
}

/// Exercises the real Keychain once, under a test-only service, and always cleans up.
@Suite("Keychain (real)")
struct RealKeychainTests {
    @Test func writeReadDeleteUnderTestService() throws {
        let store = KeychainSecretStore(service: "dev.sagan.teapot.tests")
        let account = "unit-\(UUID().uuidString)/dev/token"
        defer { try? store.delete(account: account) }
        do {
            try store.write("fictional-value-1", account: account, synchronizable: false)
        } catch let SecretStoreError.keychain(status, _) where status == errSecInteractionNotAllowed || status == errSecNotAvailable {
            // Locked / unavailable keychain (headless CI) — nothing to test here.
            return
        }
        #expect(try store.read(account: account) == "fictional-value-1")
        try store.write("fictional-value-2", account: account, synchronizable: false)
        #expect(try store.read(account: account) == "fictional-value-2")
        try store.delete(account: account)
        #expect(try store.read(account: account) == nil)
        try store.delete(account: account) // deleting twice is fine
    }

    /// Local → iCloud → local under a test service. Without iCloud Keychain (an unsigned build,
    /// no keychain access group) the switch is refused and the local value must survive.
    @Test func switchingLocalAndICloudKeepsAValue() throws {
        let store = KeychainSecretStore(service: "dev.sagan.teapot.tests")
        let account = "unit-\(UUID().uuidString)/dev/switch"
        defer { try? store.delete(account: account) }
        do {
            try store.write("v1", account: account, synchronizable: false)
        } catch let SecretStoreError.keychain(status, _) where status == errSecInteractionNotAllowed || status == errSecNotAvailable {
            return
        }
        do {
            try store.write("v2", account: account, synchronizable: true)
            #expect(try store.read(account: account) == "v2")
            try store.write("v3", account: account, synchronizable: false)
            #expect(try store.read(account: account) == "v3")
        } catch {
            #expect(try store.read(account: account) == "v1")
        }
    }
}
