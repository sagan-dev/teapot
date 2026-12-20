import Foundation
import Testing
@testable import TeapotCore

@Suite("New HTTP File")
struct NewHTTPFileTests {
    @Test func namesAreValidatedAndNeverOverwrite() {
        let existing: Set<String> = ["orders.http", "api/Kettles.http"]
        #expect(NewHTTPFile.validate("teas", existing: existing) == .success("teas.http"))
        #expect(NewHTTPFile.validate(" teas.http ", folder: "api/", existing: existing) == .success("api/teas.http"))
        #expect(NewHTTPFile.validate("Orders", existing: existing) == .failure(.exists("Orders.http")))
        #expect(NewHTTPFile.validate("kettles.http", folder: "api", existing: existing) == .failure(.exists("api/kettles.http")))
        #expect(NewHTTPFile.validate("", existing: []) == .failure(.empty))
        #expect(NewHTTPFile.validate("a/b", existing: []) == .failure(.invalidCharacters))
        #expect(NewHTTPFile.validate("a:b", existing: []) == .failure(.invalidCharacters))
        #expect(NewHTTPFile.validate(".hidden", existing: []) == .failure(.hidden))
        #expect(NewHTTPFile.fileName(for: "legacy.rest") == "legacy.rest")
    }

    @Test func templateIsOneExampleRequestWithACommentedHandler() {
        let t = NewHTTPFile.template(name: "kettles")
        #expect(t == """
        # kettles.http — HTTP requests (JetBrains HTTP Client format)
        # Syntax: https://www.jetbrains.com/help/idea/exploring-http-syntax.html
        # {{baseUrl}} comes from http-client.env.json; pick an environment in the toolbar.

        ### Example
        GET {{baseUrl}}/
        Accept: application/json
        # Uncomment to check the response (a response handler with a test):
        # > {%
        #     client.test("Status is 200", function () {
        #         client.assert(response.status === 200, "Expected 200, got " + response.status);
        #     });
        # %}

        """)
        let parsed = HTTPFileParser().parse(t)
        #expect(parsed.requests.count == 1)
        let r = parsed.requests[0]
        #expect(r.name == "Example" && r.method == "GET" && r.url == "{{baseUrl}}/")
        #expect(r.headers.map(\.name) == ["Accept"])
        #expect(r.body == nil && r.responseHandlers.isEmpty)
    }
}

@Suite("New API wizard")
struct NewAPITests {
    static let existingPublic = """
    {
        "dev": {
            "teaUrl": "http://127.0.0.1:4000"
        }
    }

    """

    static func context(public pub: String? = existingPublic, private priv: String? = nil, other: Bool = true, git: Bool = true,
                        gitignore: String? = "build/\n") throws -> NewAPIContext {
        let store = EnvironmentStore(publicDocument: try pub.map { try EnvironmentDocument(kind: .publicFile, text: $0) },
                                     privateDocument: try priv.map { try EnvironmentDocument(kind: .privateFile, text: $0) },
                                     workspaceID: "ws-1")
        return NewAPIContext(store: store, existingPaths: ["tea.http"], hasOtherAPIs: other, isGitRepository: git, gitignore: gitignore)
    }

    static let envs = [NewAPISpec.Environment(name: "dev", baseURL: "http://127.0.0.1:8080/"),
                       NewAPISpec.Environment(name: "staging", baseURL: "https://staging.kettle.example"),
                       NewAPISpec.Environment(name: "prod", baseURL: "https://api.kettle.example")]

    @Test func names() {
        #expect(NewAPIGenerator.slug("Kettle Fleet API") == "kettle-fleet-api")
        #expect(NewAPIGenerator.variablePrefix("Kettle Fleet") == "kettleFleet")
        #expect(NewAPIGenerator.variablePrefix("CIDAS") == "cidas")
        #expect(NewAPIGenerator.variablePrefix("2nd Kettle") == "api2ndKettle")
    }

    @Test func bearerTokenExactFilesAndMinimalEnvDiff() throws {
        let spec = NewAPISpec(name: "Kettle Fleet", environments: Self.envs, auth: .bearer(token: "fleet-token-123"))
        let plan = try NewAPIGenerator.plan(spec, context: try Self.context())
        #expect(plan.urlVariable == "kettleFleetUrl")
        #expect(plan.files.map(\.path) == ["kettle-fleet.http", "http-client.env.json", "http-client.private.env.json", ".gitignore"])
        #expect(plan.files[0].after == """
        # Kettle Fleet — started with 418 Teapot (New API)
        # Syntax: https://www.jetbrains.com/help/idea/exploring-http-syntax.html
        # {{kettleFleetUrl}} comes from http-client.env.json (dev, staging, prod).
        # Secrets live in http-client.private.env.json or the Keychain, never in http-client.env.json.

        ### Kettle Fleet – first request
        GET {{kettleFleetUrl}}/
        Accept: application/json
        Authorization: Bearer {{kettleFleetToken}}

        """)
        // The existing member and its 4-space indentation are kept; new members follow it.
        #expect(plan.files[1].kind == .modify)
        #expect(plan.files[1].after == """
        {
            "dev": {
                "teaUrl": "http://127.0.0.1:4000",
                "kettleFleetUrl": "http://127.0.0.1:8080"
            },
            "staging": {
                "kettleFleetUrl": "https://staging.kettle.example"
            },
            "prod": {
                "kettleFleetUrl": "https://api.kettle.example"
            }
        }

        """)
        #expect(!plan.files[1].after.contains("fleet-token-123"), "no secret in the committed file")
        #expect(plan.files[2].kind == .create)
        #expect(plan.files[2].after.contains(#""kettleFleetToken": "fleet-token-123""#))
        #expect(plan.files[3].after == "build/\n\n# Secrets — never commit (added by 418 Teapot)\nhttp-client.private.env.json\n")
        #expect(plan.keychainItems.isEmpty)
        let parsed = HTTPFileParser().parse(plan.files[0].after)
        #expect(parsed.requests.first?.url == "{{kettleFleetUrl}}/")
    }

    @Test func firstAPIOfAFolderUsesBaseUrlAndCreatesTheFiles() throws {
        let spec = NewAPISpec(name: "CIDAS", environments: [NewAPISpec.Environment(name: "local", baseURL: "http://127.0.0.1:9000")])
        let plan = try NewAPIGenerator.plan(spec, context: try Self.context(public: nil, other: false, git: false))
        #expect(plan.urlVariable == "baseUrl")
        #expect(plan.files.map(\.path) == ["cidas.http", "http-client.env.json"])
        #expect(plan.files[1].kind == .create)
        #expect(plan.files[1].after == "{\n  \"local\": {\n    \"baseUrl\": \"http://127.0.0.1:9000\"\n  }\n}\n")
        #expect(!plan.files[0].after.contains("Authorization"))
        #expect(!plan.files[0].after.contains("Secrets live"))
    }

    @Test func ownFolderHoldsTheRequestsAndTheSpecNotTheEnvFiles() throws {
        var spec = NewAPISpec(name: "Kettle Fleet", environments: [NewAPISpec.Environment(name: "local", baseURL: "http://127.0.0.1:9000")],
                              createOpenAPI: true)
        spec.ownFolder = true
        var context = try Self.context(public: nil, other: false, git: false)
        context.existingPaths.insert("Kettle Fleet")
        let plan = try NewAPIGenerator.plan(spec, context: context)
        #expect(plan.files.map(\.path) == ["Kettle Fleet 2/kettle-fleet.http", "Kettle Fleet 2/kettle-fleet.openapi.yaml", "http-client.env.json"])
        #expect(plan.httpPath == "Kettle Fleet 2/kettle-fleet.http" && plan.openAPIPath == "Kettle Fleet 2/kettle-fleet.openapi.yaml")
    }

    @Test func secretsGoToTheKeychainWhenChosen() throws {
        var spec = NewAPISpec(name: "Kettle Fleet", environments: Array(Self.envs.prefix(2)), auth: .apiKey(header: "X-Kettle-Key", value: "k-secret"))
        spec.secretStorage = .keychain
        let plan = try NewAPIGenerator.plan(spec, context: try Self.context(git: false))
        #expect(plan.files[0].after.contains("X-Kettle-Key: {{kettleFleetApiKey}}"))
        let priv = try #require(plan.files.first { $0.path == "http-client.private.env.json" })
        #expect(priv.after == "{\n  \"dev\": {\n    \"kettleFleetApiKey\": {\n      \"keychain\": true\n    }\n  },\n  \"staging\": {\n    \"kettleFleetApiKey\": {\n      \"keychain\": true\n    }\n  }\n}\n")
        #expect(plan.keychainItems.map(\.account) == ["ws-1/dev/kettleFleetApiKey", "ws-1/staging/kettleFleetApiKey"])
        #expect(plan.keychainItems.allSatisfy { $0.value == "k-secret" })
        for f in plan.files { #expect(!f.after.contains("k-secret"), "\(f.path)") }
    }

    @Test func basicAuthKeepsUserAndPasswordPrivate() throws {
        let spec = NewAPISpec(name: "Kettle", environments: [Self.envs[0]], auth: .basic(username: "kettle.ops", password: "pw-1"))
        let plan = try NewAPIGenerator.plan(spec, context: try Self.context())
        #expect(plan.files[0].after.contains("Authorization: Basic {{kettleUsername}} {{kettlePassword}}"))
        #expect(!plan.files[1].after.contains("kettle.ops") && !plan.files[1].after.contains("pw-1"))
        #expect(plan.files[2].after.contains("\"kettlePassword\": \"pw-1\""))
    }

    @Test func oauthClientCredentialsCreatesASecurityAuthProfile() throws {
        let oauth = NewAPISpec.OAuth(grant: .clientCredentials, tokenURL: "https://auth.kettle.example/token", clientID: "fleet-cli",
                                     clientSecret: "cs-42", scope: "kettles:read")
        var spec = NewAPISpec(name: "Kettle Fleet", environments: [Self.envs[0]], auth: .oauth2(oauth), createOpenAPI: true)
        spec.addToGitignore = false
        let plan = try NewAPIGenerator.plan(spec, context: try Self.context())
        #expect(plan.profileID == "kettle-fleet")
        #expect(plan.files[0].after.contains(#"Authorization: Bearer {{$auth.token("kettle-fleet")}}"#))
        let pub = plan.files.first { $0.path == "http-client.env.json" }!.after
        #expect(pub == """
        {
            "dev": {
                "teaUrl": "http://127.0.0.1:4000",
                "kettleFleetUrl": "http://127.0.0.1:8080",
                "Security": {
                    "Auth": {
                        "kettle-fleet": {
                            "Type": "OAuth2",
                            "Grant Type": "Client Credentials",
                            "Token URL": "https://auth.kettle.example/token",
                            "Client ID": "fleet-cli",
                            "Client Secret": "{{kettleFleetClientSecret}}",
                            "Scope": "kettles:read"
                        }
                    }
                }
            }
        }

        """)
        #expect(!pub.contains("cs-42"))
        #expect(plan.files.contains { $0.path == "http-client.private.env.json" && $0.after.contains("\"kettleFleetClientSecret\": \"cs-42\"") })
        #expect(!plan.files.contains { $0.path == ".gitignore" })
        // The profile parses as a JetBrains Security.Auth configuration.
        let config = AuthConfig.parse(id: "kettle-fleet", json: plan.store.authConfigurations(for: "dev")[0].json)
        #expect(config.grantType == .clientCredentials && config.clientID == "fleet-cli" && config.issues.isEmpty)
        // The OpenAPI skeleton is a valid 3.1 document whose collection uses the profile.
        let yaml = plan.files.first { $0.path == "kettle-fleet.openapi.yaml" }!.after
        let doc = try OpenAPIParser().parse(text: yaml)
        #expect(doc.openAPIVersion == "3.1.0" && doc.title == "Kettle Fleet" && doc.operations.isEmpty)
        #expect(doc.servers.map(\.url) == ["http://127.0.0.1:8080"])
        #expect(doc.securitySchemes.first?.name == "oauth2")
        let config2 = try JSONDecoder().decode(CollectionsConfig.self, from: Data(plan.files.first { $0.path == ".teapot/collections.json" }!.after.utf8))
        #expect(config2.settings["kettle-fleet.openapi.yaml"]?.authProfile == "kettle-fleet")
    }

    @Test func oauthAuthorizationCodeWithPKCE() throws {
        let oauth = NewAPISpec.OAuth(grant: .authorizationCode, authURL: "https://auth.kettle.example/authorize",
                                     tokenURL: "https://auth.kettle.example/token", clientID: "fleet-app")
        let plan = try NewAPIGenerator.plan(NewAPISpec(name: "Fleet", environments: [Self.envs[0]], auth: .oauth2(oauth)), context: try Self.context())
        let json = plan.store.authConfigurations(for: "dev")[0].json
        let config = AuthConfig.parse(id: "fleet", json: json)
        #expect(config.grantType == .authorizationCode && config.pkce != nil && config.redirectURL == RedirectURIChoice.standard)
        #expect(json["Client Secret"] == nil, "a public client has no secret")
        #expect(!plan.files.contains { $0.path == "http-client.private.env.json" })
    }

    @Test func validation() throws {
        let ctx = try Self.context()
        #expect(throws: NewAPIGenerator.PlanError.missingName) { try NewAPIGenerator.plan(NewAPISpec(name: " "), context: ctx) }
        #expect(throws: NewAPIGenerator.PlanError.invalidURL("dev")) { try NewAPIGenerator.plan(NewAPISpec(name: "K"), context: ctx) }
        #expect(throws: NewAPIGenerator.PlanError.exists("tea.http")) {
            try NewAPIGenerator.plan(NewAPISpec(name: "Tea", environments: [Self.envs[0]]), context: ctx)
        }
        #expect(throws: NewAPIGenerator.PlanError.duplicateEnvironment("dev")) {
            try NewAPIGenerator.plan(NewAPISpec(name: "K", environments: [Self.envs[0], Self.envs[0]]), context: ctx)
        }
        #expect(throws: NewAPIGenerator.PlanError.missing("token URL")) {
            try NewAPIGenerator.plan(NewAPISpec(name: "K", environments: [Self.envs[0]], auth: .oauth2(.init())), context: ctx)
        }
    }

    @Test func gitignoreAlreadyListingThePrivateFileIsLeftAlone() throws {
        let spec = NewAPISpec(name: "K", environments: [Self.envs[0]], auth: .bearer(token: "t"))
        let plan = try NewAPIGenerator.plan(spec, context: try Self.context(gitignore: "http-client.private.env.json\n"))
        #expect(!plan.files.contains { $0.path == ".gitignore" })
    }
}

@Suite("New Request, duplicate and move")
struct RequestInserterTests {
    static let file = """
    # Kettle requests
    GET {{baseUrl}}/kettles

    ### Boil
    # @name boil
    POST {{baseUrl}}/kettles/1/boil
    Content-Type: application/json

    {"temperature": 98}

    ### Firmware
    PUT {{baseUrl}}/firmware
    """

    @Test func blocksForEachMethod() {
        #expect(RequestInserter.block(for: RequestDraft(method: "get", url: "{{kettleFleetUrl}}/kettles", name: "listKettles")) == """
        ### listKettles
        # @name listKettles
        GET {{kettleFleetUrl}}/kettles
        """)
        #expect(RequestInserter.block(for: RequestDraft(method: "POST", url: "{{u}}/kettles", name: "Add a kettle", tag: "kettles")) == """
        ### Add a kettle
        # Tag: kettles
        POST {{u}}/kettles
        Content-Type: application/json

        {
          
        }
        """)
        #expect(RequestInserter.block(for: RequestDraft(method: "POST", url: "https://k.example/graphql")).contains(#""query": """#))
        #expect(RequestInserter.block(for: RequestDraft(method: "GRAPHQL", url: "{{u}}/graphql")).hasSuffix("\n\nquery {\n  __typename\n}"))
        #expect(RequestInserter.block(for: RequestDraft(method: "DELETE", url: "{{u}}/k/1")) == "###\nDELETE {{u}}/k/1")
    }

    @Test func appendKeepsTheFileAndAddsOneBlankLine() {
        let e = RequestInserter.append("### New\nGET {{u}}/x", to: Self.file)
        #expect(e.text == Self.file + "\n\n### New\nGET {{u}}/x\n")
        #expect(e.text.hasPrefix(Self.file))
        #expect(e.requestLine == 15)
        let withBlank = Self.file + "\n\n"
        #expect(RequestInserter.append("###\nGET /a", to: withBlank).text == withBlank + "###\nGET /a\n")
        #expect(RequestInserter.append("###\nGET /a", to: "").text == "###\nGET /a\n")
        let crlf = "GET /one\r\n"
        #expect(RequestInserter.append("###\nGET /a", to: crlf).text == "GET /one\r\n\r\n###\r\nGET /a\r\n")
        // The new request is parsed.
        #expect(HTTPFileParser().parse(e.text).requests.last?.url == "{{u}}/x")
    }

    @Test func insertBelowARequest() throws {
        let e = try RequestInserter.insert("### Added\nGET /added", after: 0, in: Self.file)
        let (before, after) = (Self.file.components(separatedBy: "### Boil")[0], "### Boil" + Self.file.components(separatedBy: "### Boil")[1])
        #expect(e.text == before + "### Added\nGET /added\n\n" + after)
        #expect(HTTPFileParser().parse(e.text).requests.map(\.url) == ["{{baseUrl}}/kettles", "/added", "{{baseUrl}}/kettles/1/boil", "{{baseUrl}}/firmware"])
        #expect(e.requestLine == 5)
        // After the last request: an append.
        let last = try RequestInserter.insert("###\nGET /z", after: 2, in: Self.file)
        #expect(last.text == Self.file + "\n\n###\nGET /z\n")
    }

    @Test func duplicateGivesACopyBelowWithAFreshName() throws {
        let e = try RequestInserter.duplicate(1, in: Self.file)
        let parsed = HTTPFileParser().parse(e.text)
        #expect(parsed.requests.map(\.name) == [nil, "Boil", "Boil (copy)", "Firmware"])
        #expect(parsed.requests[2].tags["name"] == "boil-copy")
        // Untouched text is byte-identical: the original plus one inserted block.
        let inserted = "### Boil (copy)\n# @name boil-copy\nPOST {{baseUrl}}/kettles/1/boil\nContent-Type: application/json\n\n{\"temperature\": 98}\n\n"
        let split = Self.file.range(of: "### Firmware")!.lowerBound
        #expect(e.text == String(Self.file[..<split]) + inserted + String(Self.file[split...]))
        // The first request has no ### of its own: the copy gets one.
        let first = try RequestInserter.duplicate(0, in: Self.file)
        #expect(HTTPFileParser().parse(first.text).requests[1].name == "GET {{baseUrl}}/kettles (copy)")
    }

    @Test func moveRemovesTheBlockAndAppendsItElsewhere() throws {
        let target = "### Other\nGET /other\n"
        let (source, edit) = try RequestInserter.move(1, from: Self.file, to: target)
        #expect(source == Self.file.replacingOccurrences(of: "### Boil\n# @name boil\nPOST {{baseUrl}}/kettles/1/boil\nContent-Type: application/json\n\n{\"temperature\": 98}\n\n", with: ""))
        #expect(edit.text == target + "\n### Boil\n# @name boil\nPOST {{baseUrl}}/kettles/1/boil\nContent-Type: application/json\n\n{\"temperature\": 98}\n")
        #expect(HTTPFileParser().parse(source).requests.map(\.url) == ["{{baseUrl}}/kettles", "{{baseUrl}}/firmware"])
        // Moving the last request leaves the rest intact.
        let (src2, _) = try RequestInserter.move(2, from: Self.file, to: "")
        #expect(src2 == Self.file.components(separatedBy: "### Firmware")[0])
        #expect(throws: RequestInserter.InsertError.noRequest) { try RequestInserter.move(9, from: Self.file, to: "") }
    }

    @Test func scratchIsKeptOutOfGit() {
        #expect(GitSafety.sensitivity(of: ".teapot/scratch.http")?.ignorePattern == ".teapot/scratch.http")
        #expect(GitSafety.sensitivity(of: "api/.teapot/scratch.http") != nil)
        #expect(GitSafety.sensitivity(of: "scratch.http") == nil)
        #expect(GitIgnore.appending([ScratchFile.relativePath], to: "") == "# Secrets — never commit (added by 418 Teapot)\n.teapot/scratch.http\n")
    }

    @Test func pastingCurlMakesAFullDraft() throws {
        let (d, _) = try #require(RequestDraft.fromCurl("curl -X POST 'https://api.kettle.example/kettles' -H 'Content-Type: application/json' -d '{\"name\":\"K1\"}'"))
        #expect(d.method == "POST" && d.url == "https://api.kettle.example/kettles")
        #expect(d.headers.contains { $0.name == "Content-Type" })
        #expect(RequestInserter.block(for: d).hasSuffix("\n\n{\"name\":\"K1\"}"))
        #expect(RequestDraft.fromCurl("https://not.curl.example") == nil)
    }
}

@Suite("Add Operation to Spec")
struct SpecOperationInserterTests {
    static let json = """
    {
      "openapi": "3.0.3",
      "info": { "title": "Kettle Fleet API", "version": "1.0.0" },
      "paths": {
        "/kettles": {
          "get": { "summary": "List kettles", "responses": { "200": { "description": "OK" } } }
        }
      }
    }

    """

    static let yaml = """
    openapi: 3.1.0
    info:
      title: Tea Shop
      version: '2.0'
    # Paths below
    paths:
      /teas:
        get:
          summary: List teas
          responses:
            '200':
              description: OK
      "/teas/{id}":
        get:
          responses:
            '200': {description: OK}
    components:
      schemas: {}

    """

    static let op = SpecOperationInserter.Operation(method: "POST", path: "/kettles/{id}/boil", summary: "Boil", tag: "kettles",
                                                    requestExample: #"{"temperature": 98}"#, responseExample: #"{"state": "boiling"}"#)

    @Test func jsonNewPathIsAppendedUnderPaths() throws {
        let out = try SpecOperationInserter.insert(Self.op, into: Self.json, isYAML: false)
        let marker = "      \"get\": { \"summary\": \"List kettles\", \"responses\": { \"200\": { \"description\": \"OK\" } } }\n    }"
        #expect(out.hasPrefix(String(Self.json[..<Self.json.range(of: marker)!.upperBound])))
        #expect(out.hasSuffix("\n  }\n}\n"))
        let doc = try OpenAPIParser().parse(text: out)
        let boil = try #require(doc.operation(id: "POST /kettles/{id}/boil"))
        #expect(boil.summary == "Boil" && boil.tags == ["kettles"])
        #expect(boil.parameters.map(\.name) == ["id"])
        #expect(boil.requestBody?.content.first?.example?["temperature"] == .int(98))
        #expect(doc.operations.count == 2)
    }

    @Test func jsonExistingPathGetsTheMethod() throws {
        let out = try SpecOperationInserter.insert(.init(method: "post", path: "/kettles", summary: "Add"), into: Self.json, isYAML: false)
        let doc = try OpenAPIParser().parse(text: out)
        #expect(doc.operations.map(\.id) == ["GET /kettles", "POST /kettles"])
        #expect(out.contains("\"get\": { \"summary\": \"List kettles\", \"responses\": { \"200\": { \"description\": \"OK\" } } },\n"))
        #expect(throws: SpecOperationInserter.InsertError.exists("GET /kettles")) {
            try SpecOperationInserter.insert(.init(method: "GET", path: "/kettles"), into: Self.json, isYAML: false)
        }
    }

    @Test func yamlNewPathGoesAtTheEndOfPathsInTheFilesIndentation() throws {
        let out = try SpecOperationInserter.insert(Self.op, into: Self.yaml, isYAML: true)
        let expectedInsert = """
          /kettles/{id}/boil:
            post:
              summary: "Boil"
              tags: ["kettles"]
              parameters:
                - name: "id"
                  in: "path"
                  required: true
                  schema:
                    type: "string"
              requestBody:
                content:
                  application/json:
                    example: {"temperature":98}
              responses:
                "200":
                  description: "OK"
                  content:
                    application/json:
                      example: {"state":"boiling"}

        """
        let split = Self.yaml.range(of: "components:")!.lowerBound
        #expect(out == String(Self.yaml[..<split]) + expectedInsert + String(Self.yaml[split...]))
        let doc = try OpenAPIParser().parse(text: out)
        #expect(doc.operations.map(\.id) == ["GET /teas", "GET /teas/{id}", "POST /kettles/{id}/boil"])
    }

    @Test func yamlExistingQuotedPathGetsTheMethod() throws {
        let out = try SpecOperationInserter.insert(.init(method: "DELETE", path: "/teas/{id}", summary: "Remove"), into: Self.yaml, isYAML: true)
        let anchor = "        '200': {description: OK}\n"
        let at = Self.yaml.range(of: anchor)!.upperBound
        let block = "    delete:\n      summary: \"Remove\"\n      parameters:\n        - name: \"id\"\n          in: \"path\"\n          required: true\n          schema:\n            type: \"string\"\n      responses:\n        \"200\":\n          description: \"OK\"\n"
        #expect(out == String(Self.yaml[..<at]) + block + String(Self.yaml[at...]))
        #expect(try OpenAPIParser().parse(text: out).operations.count == 3)
    }

    @Test func yamlEmptyPathsAndFourSpaceIndent() throws {
        let skeleton = NewAPIGenerator.openAPISkeleton(name: "Kettle", environments: [("dev", "http://127.0.0.1:8080")], auth: .none)
        let out = try SpecOperationInserter.insert(.init(method: "GET", path: "/kettles"), into: skeleton, isYAML: true)
        #expect(out == skeleton.replacingOccurrences(of: "paths: {}\n", with: "paths:\n  /kettles:\n    get:\n      responses:\n        \"200\":\n          description: \"OK\"\n"))
        let four = "openapi: 3.0.0\ninfo:\n    title: K\n    version: '1'\npaths:\n    /a:\n        get:\n            responses:\n                '200':\n                    description: ok\n"
        let out4 = try SpecOperationInserter.insert(.init(method: "GET", path: "/b"), into: four, isYAML: true)
        #expect(out4 == four + "    /b:\n        get:\n            responses:\n                \"200\":\n                    description: \"OK\"\n")
    }

    @Test func invalidInput() {
        #expect(throws: SpecOperationInserter.InsertError.invalidPath) { try SpecOperationInserter.insert(.init(method: "GET", path: "kettles"), into: Self.json, isYAML: false) }
        #expect(throws: SpecOperationInserter.InsertError.invalidExample("request")) {
            try SpecOperationInserter.insert(.init(method: "POST", path: "/x", requestExample: "{nope"), into: Self.json, isYAML: false)
        }
    }
}

@Suite("Delete request")
struct DeleteRequestTests {
    @Test func removingKeepsEveryOtherByte() throws {
        for nl in ["\n", "\r\n"] {
            let text = ["@host = https://kettle.example", "", "### List", "GET {{host}}/kettles", "", "### Boil", "POST {{host}}/kettles/1/boil",
                        "Content-Type: application/json", "", "{\"t\": 95}", "", "> {% client.test(\"ok\", () => {}) %}", "", "### Last", "GET {{host}}/last", ""]
                .joined(separator: nl)
            let out = try RequestInserter.removing(1, from: text)
            #expect(out == text.replacingOccurrences(of: ["### Boil", "POST {{host}}/kettles/1/boil", "Content-Type: application/json", "", "{\"t\": 95}", "",
                                                          "> {% client.test(\"ok\", () => {}) %}", "", ""].joined(separator: nl), with: ""))
            let parsed = HTTPFileParser().parse(out)
            #expect(parsed.requests.map(\.name) == ["List", "Last"])
            #expect(out.hasPrefix("@host = https://kettle.example" + nl))
        }
    }
}
