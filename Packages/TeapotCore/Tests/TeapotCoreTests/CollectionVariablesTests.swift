import Foundation
import Testing
@testable import TeapotCore

/// Collection variables: the `$shared` values of a folder's `http-client(.private).env.json`
/// apply to the requests of the folder and its subfolders, nearest folder first.
@Suite("Collection variables")
struct CollectionVariablesTests {
    private func folder(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("collections-\(UUID().uuidString)", isDirectory: true)
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        return root
    }

    private let secrets = InMemorySecretStore()

    @Test func nearestCollectionOverridesItsParents() throws {
        let root = try folder([
            "http-client.env.json": #"{"$shared": {"baseUrl": "https://root.example", "agent": "teapot"}}"#,
            "payments/http-client.env.json": #"{"$shared": {"baseUrl": "https://pay.example"}}"#,
        ])
        var scopes = EnvironmentScopes(root: root)
        let vars = scopes.chain(forFolder: "payments").variables(for: nil, secrets: secrets)
        #expect(vars["baseUrl"] == "https://pay.example")
        // Names the collection does not define come from its parents.
        #expect(vars["agent"] == "teapot")
        #expect(scopes.chain(forFolder: "").variables(for: nil, secrets: secrets)["baseUrl"] == "https://root.example")
    }

    @Test func nestedFoldersInheritEveryLevel() throws {
        let root = try folder([
            "http-client.env.json": #"{"$shared": {"a": "root", "b": "root", "c": "root"}}"#,
            "api/http-client.env.json": #"{"$shared": {"b": "api", "c": "api"}}"#,
            "api/v2/http-client.private.env.json": #"{"$shared": {"c": "v2-private"}}"#,
            "api/v2/deep/x.http": "GET {{a}}/{{b}}/{{c}}",
        ])
        var scopes = EnvironmentScopes(root: root)
        let chain = scopes.chain(for: root.appendingPathComponent("api/v2/deep/x.http"))
        #expect(chain.folders == ["api/v2/deep", "api/v2", "api", ""])
        let vars = chain.variables(for: nil, secrets: secrets)
        #expect(vars["a"] == "root")
        #expect(vars["b"] == "api")
        #expect(vars["c"] == "v2-private")
        // A private collection value is a secret (masked) like any private value.
        #expect(chain.secretValues(for: nil, secrets: secrets) == ["v2-private"])
        // Every definition says which folder it comes from, highest priority first.
        let c = chain.definitions(for: nil, secrets: secrets).filter { $0.name == "c" }
        #expect(c.map(\.folder) == ["api/v2", "api", ""])
    }

    @Test func missingVariableStaysUnresolved() throws {
        let root = try folder([
            "http-client.env.json": #"{"$shared": {"a": "root"}}"#,
            "other/http-client.env.json": #"{"$shared": {"token": "other-only"}}"#,
            "api/x.http": "GET {{token}}",
        ])
        var scopes = EnvironmentScopes(root: root)
        let chain = scopes.chain(for: root.appendingPathComponent("api/x.http"))
        // A sibling collection's value is not visible.
        #expect(chain.variables(for: nil, secrets: secrets)["token"] == nil)
        #expect(chain.variables(for: "dev", secrets: secrets)["token"] == nil)
        let resolver = VariableResolver(fileVariables: [:], environment: chain.variables(for: nil, secrets: secrets))
        #expect(VariableCatalog.unresolved(in: "GET {{a}}/{{token}}", resolver: resolver) == ["token"])
    }

    @Test func movingARequestToAnotherCollectionChangesItsValues() throws {
        let root = try folder([
            "shop/http-client.env.json": #"{"$shared": {"baseUrl": "https://shop.example"}}"#,
            "pay/http-client.env.json": #"{"$shared": {"baseUrl": "https://pay.example"}}"#,
            "shop/orders.http": "GET {{baseUrl}}/orders",
        ])
        var scopes = EnvironmentScopes(root: root)
        let before = root.appendingPathComponent("shop/orders.http")
        #expect(scopes.chain(for: before).variables(for: nil, secrets: secrets)["baseUrl"] == "https://shop.example")
        let after = root.appendingPathComponent("pay/orders.http")
        try FileManager.default.moveItem(at: before, to: after)
        #expect(scopes.chain(for: after).variables(for: nil, secrets: secrets)["baseUrl"] == "https://pay.example")
        // Out of every collection: nothing.
        let top = root.appendingPathComponent("orders.http")
        try FileManager.default.moveItem(at: after, to: top)
        #expect(scopes.chain(for: top).variables(for: nil, secrets: secrets)["baseUrl"] == nil)
    }

    /// In its own folder an environment overrides the collection's defaults (`prod` has another
    /// `baseUrl`); an environment inherited from a parent does not override a subfolder's own
    /// collection values (an imported API keeps its `baseUrl` under the root's `dev`).
    @Test func environmentsAgainstCollectionVariables() throws {
        let root = try folder([
            "http-client.env.json": #"{"$shared": {"baseUrl": "https://root.example"}, "dev": {"baseUrl": "https://dev.root.example", "user": "dev-user"}}"#,
            "imported/http-client.env.json": #"{"$shared": {"baseUrl": "https://api.imported.example"}}"#,
            "own/http-client.env.json": #"{"$shared": {"baseUrl": "https://own.example"}, "prod": {"baseUrl": "https://prod.own.example"}}"#,
        ])
        var scopes = EnvironmentScopes(root: root)
        let rootDev = scopes.chain(forFolder: "").variables(for: "dev", secrets: secrets)
        #expect(rootDev["baseUrl"] == "https://dev.root.example")

        let imported = scopes.chain(forFolder: "imported")
        #expect(imported.environmentNames == ["dev"])
        #expect(imported.environmentOwnerIndex == 1)
        let importedDev = imported.variables(for: "dev", secrets: secrets)
        #expect(importedDev["baseUrl"] == "https://api.imported.example")
        #expect(importedDev["user"] == "dev-user")

        let own = scopes.chain(forFolder: "own")
        #expect(own.environmentOwnerIndex == 0)
        #expect(own.environmentNames == ["prod", "dev"])
        #expect(own.variables(for: "prod", secrets: secrets)["baseUrl"] == "https://prod.own.example")
        #expect(own.variables(for: nil, secrets: secrets)["baseUrl"] == "https://own.example")
        // The root's `dev` still applies to `own/` (it defines no `dev`), under `own`'s values.
        #expect(own.variables(for: "dev", secrets: secrets)["baseUrl"] == "https://own.example")
        #expect(own.variables(for: "dev", secrets: secrets)["user"] == "dev-user")
    }

    @Test func keychainCollectionValueOfASubfolder() throws {
        let root = try folder(["api/x.http": ""])
        var scopes = EnvironmentScopes(root: root)
        var store = scopes.store(at: "api")
        try store.set("s3cret", name: "apiKey", env: EnvironmentSet.sharedKey, location: .keychain(synchronizable: false), secrets: secrets)
        try scopes.save(store)
        let privateText = try String(contentsOf: root.appendingPathComponent("api/http-client.private.env.json"), encoding: .utf8)
        #expect(privateText.contains(#""keychain""#))
        #expect(!privateText.contains("s3cret"))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("api/http-client.env.json").path))
        let chain = scopes.chain(forFolder: "api")
        #expect(chain.variables(for: nil, secrets: secrets)["apiKey"] == "s3cret")
        #expect(chain.secretValues(for: nil, secrets: secrets) == ["s3cret"])
    }

    @Test func catalogShowsTheCollectionOfEachCandidate() throws {
        let root = try folder([
            "http-client.env.json": #"{"$shared": {"baseUrl": "https://root.example"}, "dev": {"baseUrl": "https://dev.example"}}"#,
            "api/http-client.env.json": #"{"$shared": {"baseUrl": "https://api.example"}}"#,
        ])
        var scopes = EnvironmentScopes(root: root)
        let catalog = VariableCatalog.build(environment: "dev", chain: scopes.chain(forFolder: "api"), secrets: secrets,
                                            fileVariables: ["baseUrl": "http://file"], fileName: "x.http")
        let row = try #require(catalog.row("baseUrl"))
        #expect(row.candidates.map(\.value) == ["http://file", "https://api.example", "https://dev.example", "https://root.example"])
        #expect(row.candidates.map(\.folder) == [nil, "api", "", ""])
        #expect(row.candidates.map(\.isCollectionVariable) == [false, true, false, true])
    }

    /// A spec's collection gets an environment per absolute server, `baseUrl` in each.
    @Test func environmentsFromSpecServers() {
        let envs = OpenAPIServer.environments([
            OpenAPIServer(url: "https://api.example.com/v1/", description: "Production server"),
            OpenAPIServer(url: "https://sandbox.example.com/v1"),
            OpenAPIServer(url: "https://{region}.example.com", variables: [.init(name: "region", defaultValue: "eu", enumValues: ["eu", "us"], description: nil)]),
            OpenAPIServer(url: "/relative"),
            OpenAPIServer(url: "https://api.example.com/v1", description: "Same URL again"),
        ])
        #expect(envs.map(\.name) == ["production-server", "default", "default-2"])
        #expect(envs.map(\.baseUrl) == ["https://api.example.com/v1", "https://sandbox.example.com/v1", "https://eu.example.com"])
    }
}
