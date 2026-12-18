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
                                       store: &store, secrets: secrets)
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
                                       location: .privateFile, requestIndex: 0, in: text, store: &store, secrets: secrets)
        #expect(out == "# @oauth1 consumerKey=ck consumerSecret={{consumerSecret}} token={{oauthToken}}\nGET /a\n")
        #expect(store.privateDocument?.text.contains("s3cr3t") == true)
        #expect(store.publicDocument == nil)
        // A bad name changes nothing.
        #expect(throws: AuthSecrets.MoveError.invalidName("a b")) {
            try AuthSecrets.move(value: "x", key: "consumerSecret", name: "a b", env: "dev", location: .privateFile,
                                 requestIndex: 0, in: text, store: &store, secrets: secrets)
        }
    }
}
