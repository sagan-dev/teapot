import Foundation
import Testing
@testable import TeapotCore

@Suite("Env files per directory")
struct EnvironmentScopesTests {
    /// A temporary folder: `files` maps relative paths to contents.
    private func folder(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("scopes-\(UUID().uuidString)", isDirectory: true)
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        return root
    }

    private let secrets = InMemorySecretStore()

    @Test func rootOnlyAppliesToSubfolderFiles() throws {
        let root = try folder([
            "http-client.env.json": #"{"dev": {"host": "root.example"}}"#,
            "api/shop.http": "GET {{host}}/",
        ])
        var scopes = EnvironmentScopes(root: root)
        let chain = scopes.chain(for: root.appendingPathComponent("api/shop.http"))
        #expect(chain.stores.count == 2)
        #expect(chain.environmentNames == ["dev"])
        #expect(chain.variables(for: "dev", secrets: secrets)["host"] == "root.example")
    }

    @Test func subfolderOnlyIsInvisibleAtTheRoot() throws {
        let root = try folder([
            "Kettle Fleet/http-client.env.json": #"{"acc": {"domain": "acc.kettle.example"}, "prod": {"domain": "kettle.example"}}"#,
            "Kettle Fleet/ACC PL.http": "GET https://{{domain}}/",
            "top.http": "GET {{domain}}",
        ])
        var scopes = EnvironmentScopes(root: root)
        let sub = scopes.chain(for: root.appendingPathComponent("Kettle Fleet/ACC PL.http"))
        #expect(sub.environmentNames == ["acc", "prod"])
        #expect(sub.variables(for: "acc", secrets: secrets)["domain"] == "acc.kettle.example")
        let top = scopes.chain(for: root.appendingPathComponent("top.http"))
        #expect(top.environmentNames.isEmpty)
        #expect(top.variables(for: "acc", secrets: secrets)["domain"] == nil)
    }

    /// JetBrains: an environment comes from the nearest directory that defines it, whole.
    @Test func nearestDirectoryWinsPerEnvironment() throws {
        let root = try folder([
            "http-client.env.json": #"{"dev": {"host": "root", "only": "root-only"}, "stage": {"host": "root-stage"}}"#,
            "api/http-client.env.json": #"{"dev": {"host": "api"}}"#,
            "api/v2/x.http": "GET {{host}}",
        ])
        var scopes = EnvironmentScopes(root: root)
        let chain = scopes.chain(for: root.appendingPathComponent("api/v2/x.http"))
        #expect(chain.stores.count == 3)
        #expect(chain.environmentNames == ["dev", "stage"])
        let dev = chain.variables(for: "dev", secrets: secrets)
        #expect(dev["host"] == "api")
        #expect(dev["only"] == nil)
        #expect(chain.variables(for: "stage", secrets: secrets)["host"] == "root-stage")
    }

    @Test func privateAndPublicAtDifferentLevels() throws {
        let root = try folder([
            "http-client.private.env.json": #"{"dev": {"password": "root-secret"}}"#,
            "api/http-client.env.json": #"{"dev": {"user": "kettle"}}"#,
            "api/http-client.private.env.json": #"{"dev": {"user": "private-kettle"}}"#,
            "api/a.http": "",
            "b.http": "",
        ])
        var scopes = EnvironmentScopes(root: root)
        let api = scopes.chain(for: root.appendingPathComponent("api/a.http")).variables(for: "dev", secrets: secrets)
        #expect(api["user"] == "private-kettle")
        #expect(api["password"] == nil)
        let top = scopes.chain(for: root.appendingPathComponent("b.http")).variables(for: "dev", secrets: secrets)
        #expect(top["password"] == "root-secret")
        #expect(scopes.chain(for: root.appendingPathComponent("api/a.http")).secretValues(for: "dev", secrets: secrets) == ["private-kettle"])
    }

    /// `$shared` values are collection variables: the nearest folder's win, whichever directory
    /// the environment comes from (before collections, `dev` of the root hid `api`'s `$shared`).
    @Test func sharedIsACollectionVariableOfItsDirectory() throws {
        let root = try folder([
            "http-client.env.json": #"{"$shared": {"agent": "root"}, "dev": {}}"#,
            "api/http-client.env.json": #"{"$shared": {"agent": "api"}, "acc": {}}"#,
            "api/a.http": "",
        ])
        var scopes = EnvironmentScopes(root: root)
        let chain = scopes.chain(for: root.appendingPathComponent("api/a.http"))
        #expect(chain.variables(for: "acc", secrets: secrets)["agent"] == "api")
        #expect(chain.variables(for: "dev", secrets: secrets)["agent"] == "api")
        #expect(chain.variables(for: nil, secrets: secrets)["agent"] == "api")
        #expect(scopes.chain(for: root.appendingPathComponent("b.http")).variables(for: "dev", secrets: secrets)["agent"] == "root")
    }

    @Test func symlinkedPrivatePaths() throws {
        let root = try folder(["api/http-client.env.json": #"{"dev": {"host": "api"}}"#, "api/a.http": ""])
        // /var/folders/… vs /private/var/folders/…
        let other = URL(fileURLWithPath: "/private" + root.path)
        guard FileManager.default.fileExists(atPath: other.path) else { return }
        var scopes = EnvironmentScopes(root: root)
        #expect(scopes.chainDirectories(for: other.appendingPathComponent("api/a.http")) == ["api", ""])
        #expect(scopes.chain(for: other.appendingPathComponent("api/a.http")).variables(for: "dev", secrets: secrets)["host"] == "api")
    }

    @Test func filesOutsideTheFolderUseTheRoot() throws {
        let root = try folder(["http-client.env.json": #"{"dev": {"host": "root"}}"#])
        let scopes = EnvironmentScopes(root: root)
        #expect(scopes.chainDirectories(for: URL(fileURLWithPath: "/elsewhere/x.http")) == [""])
        #expect(scopes.chainDirectories(for: nil) == [""])
    }

    @Test func addVariableTarget() throws {
        let root = try folder([
            "http-client.env.json": #"{"dev": {"host": "root"}}"#,
            "api/http-client.env.json": #"{"acc": {"host": "api"}}"#,
            "api/a.http": "",
            "api/deep/b.http": "",
        ])
        var scopes = EnvironmentScopes(root: root)
        let chain = scopes.chain(for: root.appendingPathComponent("api/deep/b.http"))
        // The directory the environment comes from…
        #expect(chain.editTargetIndex(for: "dev") == 2)
        #expect(chain.editTargetIndex(for: "acc") == 1)
        // …else the nearest directory with an env file, never a new file next to the .http file.
        #expect(chain.editTargetIndex(for: "new") == 1)
        #expect(chain.editTargetIndex(for: nil) == 1)

        let bare = try folder(["Kettle Fleet/ACC PL.http": ""])
        var bareScopes = EnvironmentScopes(root: bare)
        let bareChain = bareScopes.chain(for: bare.appendingPathComponent("Kettle Fleet/ACC PL.http"))
        #expect(bareChain.editTargetIndex(for: "acc") == 0)
        #expect(bareChain.stores[0].directory?.lastPathComponent == "Kettle Fleet")
    }

    @Test func savingWritesTheSubfolderAndReloadsOnChange() throws {
        let root = try folder(["Kettle Fleet/ACC PL.http": ""])
        var scopes = EnvironmentScopes(root: root)
        var store = scopes.chain(for: root.appendingPathComponent("Kettle Fleet/ACC PL.http")).stores[0]
        try store.set("acc.kettle.example", name: "domain", env: "acc", location: .publicFile, secrets: secrets)
        try store.set("s3cret", name: "clientSecret", env: "acc", location: .keychain(synchronizable: false), secrets: secrets)
        try scopes.save(store)
        let written = try String(contentsOf: root.appendingPathComponent("Kettle Fleet/http-client.env.json"), encoding: .utf8)
        #expect(written.contains("acc.kettle.example"))
        // The subfolder's Keychain item is named after the root's persisted id.
        let id = try String(contentsOf: EnvironmentStore.workspaceFileURL(in: root), encoding: .utf8)
        #expect(id.contains(scopes.rootID))
        #expect(!FileManager.default.fileExists(atPath: EnvironmentStore.workspaceFileURL(in: root.appendingPathComponent("Kettle Fleet")).path))
        #expect(try secrets.read(account: "\(scopes.rootID)/Kettle Fleet/acc/clientSecret") == "s3cret")
        #expect(scopes.changedDirectories().isEmpty)

        // An external edit is picked up.
        try #"{"acc": {"domain": "edited.example"}}"#.write(to: root.appendingPathComponent("Kettle Fleet/http-client.env.json"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: root.appendingPathComponent("Kettle Fleet/http-client.env.json").path)
        #expect(scopes.changedDirectories() == ["Kettle Fleet"])
        let chain = scopes.chain(for: root.appendingPathComponent("Kettle Fleet/ACC PL.http"))
        #expect(chain.variables(for: "acc", secrets: secrets)["domain"] == "edited.example")
    }
}
