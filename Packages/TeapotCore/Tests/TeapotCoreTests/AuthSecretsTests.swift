import Foundation
import Testing
@testable import TeapotCore

@Suite("Auth tab: literal secrets move to the environment's secrets")
struct AuthSecretsTests {
    @Test func literalsAndReferences() {
        #expect(AuthSecrets.isLiteral("wJalrXUtnFEMI/K7MDENG"))
        #expect(AuthSecrets.isLiteral("pre-{{x}}"))
        #expect(!AuthSecrets.isLiteral("{{awsSecretKey}}"))
        #expect(!AuthSecrets.isLiteral(" {{a}}{{b}} "))
        #expect(!AuthSecrets.isLiteral(""))
        let auth = RequestAuth.awsSigV4([.init("accessKey", "AKIA1"), .init("secretKey", "plain"), .init("sessionToken", "{{st}}")])
        // The access key is an identifier, not a secret.
        #expect(AuthSecrets.literalFields(of: auth).map(\.key) == ["secretKey"])
        #expect(AuthSecrets.fields(of: .bearer(token: "x")).isEmpty)
        #expect(AuthSecrets.uniqueName("awsSecretKey", value: "v", existing: [:]) == "awsSecretKey")
        #expect(AuthSecrets.uniqueName("awsSecretKey", value: "v", existing: ["awsSecretKey": "v"]) == "awsSecretKey")
        #expect(AuthSecrets.uniqueName("awsSecretKey", value: "v", existing: ["awsSecretKey": "w", "awsSecretKey2": "u"]) == "awsSecretKey3")
    }

    @Test func acceptingMovesTheSecretOutOfTheFile() throws {
        let secret = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
        let text = "### s3\n# @aws-sigv4 accessKey=AKIA1 secretKey={{awsSecretKey}} region=eu-west-1 service=s3\nGET https://b.s3.amazonaws.com/x\n"
        // The tab got a literal in the Secret key field: it proposes a variable instead of writing it.
        let typed = RequestAuth.awsSigV4([.init("accessKey", "AKIA1"), .init("secretKey", secret),
                                          .init("region", "eu-west-1"), .init("service", "s3")])
        let proposal = try #require(AuthSecrets.literalFields(of: typed).first)
        #expect(proposal.key == "secretKey" && proposal.suggestedName == "awsSecretKey")

        let secrets = InMemorySecretStore()
        var store = EnvironmentStore(publicDocument: nil, privateDocument: nil, workspaceID: "ws-auth-secrets")
        store.directory = nil
        let out = try AuthSecrets.move(value: secret, key: "secretKey", name: "s3Secret", env: "dev",
                                       location: .keychain(synchronizable: false), requestIndex: 0, in: text,
                                       store: &store, secrets: secrets).text
        #expect(out == "### s3\n# @aws-sigv4 accessKey=AKIA1 secretKey={{s3Secret}} region=eu-west-1 service=s3\nGET https://b.s3.amazonaws.com/x\n")
        #expect(!out.contains(secret))
        #expect(try secrets.read(account: store.account(env: "dev", name: "s3Secret")) == secret)
        #expect(store.variables(for: "dev", secrets: secrets)["s3Secret"] == secret)
        // Neither env file holds the value: the private one only references the Keychain item.
        #expect(store.publicDocument?.text.contains(secret) != true)
        #expect(store.privateDocument?.text.contains(secret) == false)
    }

    @Test func aLiteralAlreadyInTheFileMovesToThePrivateFile() throws {
        let text = "# @oauth1 consumerKey=ck consumerSecret=s3cr3t token={{oauthToken}}\nGET /a\n"
        let def = HTTPFileParser().parse(text).requests[0]
        let auth = RequestAuth(headers: [], tags: def.tags)
        #expect(AuthSecrets.literalFields(of: auth).map(\.key) == ["consumerSecret"])
        let secrets = InMemorySecretStore()
        var store = EnvironmentStore(publicDocument: nil, privateDocument: nil, workspaceID: "ws-auth-secrets-2")
        store.directory = nil
        let out = try AuthSecrets.move(value: "s3cr3t", key: "consumerSecret", name: "consumerSecret", env: EnvironmentSet.sharedKey,
                                       location: .privateFile, requestIndex: 0, in: text, store: &store, secrets: secrets).text
        #expect(out == "# @oauth1 consumerKey=ck consumerSecret={{consumerSecret}} token={{oauthToken}}\nGET /a\n")
        #expect(store.privateDocument?.text.contains("s3cr3t") == true)
        #expect(store.publicDocument == nil)
        // A bad name changes nothing.
        #expect(throws: AuthSecrets.MoveError.invalidName("a b")) {
            try AuthSecrets.move(value: "x", key: "consumerSecret", name: "a b", env: "dev", location: .privateFile,
                                 requestIndex: 0, in: text, store: &store, secrets: secrets)
        }
    }

    // MARK: Transaction (the path the app uses)

    private struct Boom: Error {}

    /// Fails every write (a locked Keychain).
    private final class FailingSecrets: SecretStore, @unchecked Sendable {
        let inner = InMemorySecretStore()
        func read(account: String) throws -> String? { try inner.read(account: account) }
        func write(_ value: String, account: String, synchronizable: Bool) throws { throw Boom() }
        func delete(account: String) throws { try inner.delete(account: account) }
    }

    private static let text = "# @aws-sigv4 accessKey=AK secretKey={{awsSecretKey}} region=eu-west-1 service=s3\nGET /x\n"

    private func emptyStore(_ id: String) -> EnvironmentStore {
        var store = EnvironmentStore(publicDocument: nil, privateDocument: nil, workspaceID: id)
        store.directory = nil
        return store
    }

    @Test func aFailedFileWriteUndoesTheSecret() throws {
        let secrets = InMemorySecretStore()
        var store = emptyStore("ws-tx-1")
        var saved: [EnvironmentStore] = []
        #expect(throws: Boom.self) {
            try AuthSecrets.move(value: "plain", key: "secretKey", name: "s3Secret", env: "dev", location: .keychain(synchronizable: false),
                                 requestIndex: 0, in: Self.text, store: &store, secrets: secrets,
                                 saveStore: { saved.append($0) }, writeFile: { _ in throw Boom() })
        }
        // No stray secret, the store as before, and the env files saved back to it.
        #expect(try secrets.read(account: store.account(env: "dev", name: "s3Secret")) == nil)
        #expect(store.variables(for: "dev", secrets: secrets)["s3Secret"] == nil)
        #expect(saved.count == 2 && saved.last?.privateDocument == nil)
    }

    @Test func aFailedEnvSaveOrSecretWriteChangesNothing() throws {
        let secrets = InMemorySecretStore()
        var store = emptyStore("ws-tx-2")
        var wrote = false
        #expect(throws: Boom.self) {
            try AuthSecrets.move(value: "plain", key: "secretKey", name: "s3Secret", env: "dev", location: .keychain(synchronizable: false),
                                 requestIndex: 0, in: Self.text, store: &store, secrets: secrets,
                                 saveStore: { _ in throw Boom() }, writeFile: { _ in wrote = true })
        }
        #expect(!wrote)
        #expect(try secrets.read(account: store.account(env: "dev", name: "s3Secret")) == nil)
        #expect(throws: Boom.self) {
            try AuthSecrets.move(value: "plain", key: "secretKey", name: "s3Secret", env: "dev", location: .keychain(synchronizable: false),
                                 requestIndex: 0, in: Self.text, store: &store, secrets: FailingSecrets(),
                                 writeFile: { _ in wrote = true })
        }
        #expect(!wrote && store.privateDocument == nil)
    }

    @Test func anExistingNameIsNotOverwritten() throws {
        let secrets = InMemorySecretStore()
        var store = emptyStore("ws-tx-3")
        try store.set("other", name: "s3Secret", env: "dev", location: .keychain(synchronizable: false), secrets: secrets)
        try store.set("shared-one", name: "region", env: EnvironmentSet.sharedKey, location: .publicFile, secrets: secrets)
        var wrote = false
        #expect(throws: AuthSecrets.MoveError.nameTaken("s3Secret")) {
            try AuthSecrets.move(value: "plain", key: "secretKey", name: "s3Secret", env: "dev", location: .keychain(synchronizable: false),
                                 requestIndex: 0, in: Self.text, store: &store, secrets: secrets, writeFile: { _ in wrote = true })
        }
        // A shared value and a file @variable count too.
        #expect(throws: AuthSecrets.MoveError.nameTaken("region")) {
            try AuthSecrets.move(value: "plain", key: "secretKey", name: "region", env: "dev", location: .privateFile,
                                 requestIndex: 0, in: Self.text, store: &store, secrets: secrets)
        }
        #expect(throws: AuthSecrets.MoveError.nameTaken("fileVar")) {
            try AuthSecrets.move(value: "plain", key: "secretKey", name: "fileVar", env: "dev", location: .privateFile,
                                 requestIndex: 0, in: Self.text, alsoDefined: ["fileVar": "x"], store: &store, secrets: secrets)
        }
        #expect(!wrote)
        #expect(try secrets.read(account: store.account(env: "dev", name: "s3Secret")) == "other")
        // The same value under that name: only the reference is written.
        let out = try AuthSecrets.move(value: "other", key: "secretKey", name: "s3Secret", env: "dev", location: .keychain(synchronizable: false),
                                       requestIndex: 0, in: Self.text, store: &store, secrets: secrets)
        #expect(out.text.contains("secretKey={{s3Secret}}"))
        #expect(out.stillPlainIn.isEmpty)  // it was already in the Keychain
    }

    @Test func aValueAlreadyPlainElsewhereIsReported() throws {
        let secrets = InMemorySecretStore()
        var store = emptyStore("ws-tx-5")
        try store.set("plain", name: "sharedKey", env: EnvironmentSet.sharedKey, location: .publicFile, secrets: secrets)
        let moved = try AuthSecrets.move(value: "plain", key: "secretKey", name: "sharedKey", env: "dev", location: .keychain(synchronizable: false),
                                         requestIndex: 0, in: Self.text, store: &store, secrets: secrets)
        #expect(moved.text.contains("secretKey={{sharedKey}}"))
        #expect(moved.stillPlainIn == [EnvironmentSet.publicFileName])
        // Not stored a second time.
        #expect(try secrets.read(account: store.account(env: "dev", name: "sharedKey")) == nil)
        let fromFile = try AuthSecrets.move(value: "plain", key: "secretKey", name: "fileVar", env: "dev", location: .privateFile,
                                            requestIndex: 0, in: Self.text, alsoDefined: ["fileVar": "plain"], store: &store, secrets: secrets)
        #expect(fromFile.stillPlainIn == ["the .http file's @variables"])
    }

    @Test func aPreviousKeychainItemIsRestored() throws {
        let secrets = InMemorySecretStore()
        var store = emptyStore("ws-tx-4")
        // A stray item without a reference in the env files (not a defined variable).
        try secrets.write("stray", account: store.account(env: "dev", name: "s3Secret"), synchronizable: false)
        #expect(throws: Boom.self) {
            try AuthSecrets.move(value: "plain", key: "secretKey", name: "s3Secret", env: "dev", location: .keychain(synchronizable: false),
                                 requestIndex: 0, in: Self.text, store: &store, secrets: secrets, writeFile: { _ in throw Boom() })
        }
        #expect(try secrets.read(account: store.account(env: "dev", name: "s3Secret")) == "stray")
    }
}

@Suite("Private env file and .gitignore")
struct PrivateEnvIgnoreTests {
    @Test func covers() {
        let name = EnvironmentSet.privateFileName
        #expect(!GitIgnore.covers(fileName: name, in: ""))
        #expect(!GitIgnore.covers(fileName: name, in: "# \(name)\n.DS_Store\n"))
        #expect(GitIgnore.covers(fileName: name, in: ".DS_Store\n\(name)\n"))
        #expect(GitIgnore.covers(fileName: name, in: "/\(name)\n"))
        #expect(GitIgnore.covers(fileName: name, in: "**/\(name)\n"))
        #expect(GitIgnore.covers(fileName: name, in: "*.private.env.json\n"))
        #expect(!GitIgnore.covers(fileName: name, in: "*.private.env.json\n!\(name)\n"))
        #expect(!GitIgnore.covers(fileName: name, in: "api/\(name)\n"))
        // What the wizard appends is recognised.
        #expect(GitIgnore.covers(fileName: name, in: GitIgnore.appending([name], to: "build/\n")))
    }
}
