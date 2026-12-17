import Foundation
import Testing
@testable import TeapotCore

@Suite("cURL import")
struct CurlImportTests {
    func http(_ cmd: String) throws -> String { try CurlImporter.parse(cmd).httpText }

    @Test func digestAndAWSOptions() throws {
        let d = try CurlImporter.parse("curl --digest -u tea:pot https://tea.example.test/d").request
        #expect(d.header("Authorization") == "Digest tea pot")
        let a = try CurlImporter.parse(#"curl --aws-sigv4 "aws:amz:eu-west-1:execute-api" -u AK:SK https://tea.example.test/a"#)
        #expect(a.request.header("Authorization") == nil)
        #expect(a.request.tags == ["aws-sigv4 accessKey=AK secretKey=SK region=eu-west-1 service=execute-api"])
        #expect(a.warnings.isEmpty)
    }

    @Test func simpleGetAndDetection() throws {
        #expect(CurlImporter.looksLikeCurl("  curl https://tea.example.test"))
        #expect(CurlImporter.looksLikeCurl("$ curl -s x"))
        #expect(!CurlImporter.looksLikeCurl("GET https://x"))
        let r = try CurlImporter.parse("curl https://tea.example.test/teas").request
        #expect(r.method == "GET")
        #expect(r.url == "https://tea.example.test/teas")
    }

    @Test func bashQuotingContinuationsAndHeaders() throws {
        let cmd = #"""
        curl -X POST 'https://tea.example.test/orders?x=1' \
          -H 'Content-Type: application/json' \
          -H "Authorization: Bearer $'not'" \
          --data-raw '{"tea":"it'\''s sencha"}' \
          --compressed -L
        """#
        let r = try CurlImporter.parse(cmd)
        #expect(r.request.method == "POST")
        #expect(r.request.header("Content-Type") == "application/json")
        #expect(r.request.header("Authorization") == "Bearer $'not'")
        #expect(r.request.body == #"{"tea":"it's sencha"}"#)
        #expect(r.warnings.isEmpty)
    }

    @Test func ansiCQuotingAndShortClusters() throws {
        let r = try CurlImporter.parse(#"curl -sSLXPUT -HAccept:\ text/plain $'https://tea.example.test/a\x62c' -d $'line1\nline2'"#).request
        #expect(r.method == "PUT")
        #expect(r.url == "https://tea.example.test/abc")
        #expect(r.header("Accept") == "text/plain")
        #expect(r.body == "line1\nline2")
        #expect(r.header("Content-Type") == "application/x-www-form-urlencoded")
    }

    @Test func windowsCmdQuoting() throws {
        let cmd = """
        curl ^"https://tea.example.test/orders^" ^
          -H ^"accept: application/json^" ^
          --data-raw ^"^{^\\^"tea^\\^":^\\^"oolong^\\^"^}^"
        """
        let r = try CurlImporter.parse(cmd).request
        #expect(r.url == "https://tea.example.test/orders")
        #expect(r.header("accept") == "application/json")
        #expect(r.body == #"{"tea":"oolong"}"#)
        #expect(r.method == "POST")
    }

    @Test func dataVariantsGetAndUrlencode() throws {
        let r = try CurlImporter.parse("curl -G https://tea.example.test/search -d q=green --data-urlencode 'note=tea & cake'").request
        #expect(r.method == "GET")
        #expect(r.url == "https://tea.example.test/search?q=green&note=tea%20%26%20cake")
        #expect(r.body == nil)
        let file = try CurlImporter.parse("curl https://tea.example.test/up --data-binary @payload.json -H 'Content-Type: application/json'").request
        #expect(file.body == "< ./payload.json")
        let json = try CurlImporter.parse(#"curl --json '{"a":1}' https://tea.example.test/j"#).request
        #expect(json.header("Content-Type") == "application/json")
        #expect(json.header("Accept") == "application/json")
    }

    @Test func formUserCookiesInsecureAndHead() throws {
        let r = try CurlImporter.parse("curl -k -u alice:wonder -b 'theme=dark; sid=1' -F title=Sencha -F 'label=@./img/sencha.png;type=image/png' https://tea.example.test/labels")
        let req = r.request
        #expect(req.method == "POST")
        #expect(req.header("Authorization") == "Basic alice wonder")
        #expect(req.header("Cookie") == "theme=dark; sid=1")
        #expect(req.header("Content-Type") == "multipart/form-data; boundary=WebAppBoundary")
        let body = try #require(req.body)
        #expect(body.contains("Content-Disposition: form-data; name=\"title\"\n\nSencha"))
        #expect(body.contains("Content-Disposition: form-data; name=\"label\"; filename=\"sencha.png\"\nContent-Type: image/png\n\n< ./img/sencha.png"))
        #expect(body.hasSuffix("--WebAppBoundary--"))
        #expect(r.warnings.contains { $0.contains("insecure") })
        #expect(req.comments.first?.contains("curl -k") == true)
        #expect(try CurlImporter.parse("curl -I https://x.test").request.method == "HEAD")
    }

    @Test func producesParsableHTTP() throws {
        let text = try http("curl -X PATCH https://tea.example.test/teas/1 -H 'X-Trace: 7' -d '{\"stock\": 3}' -m 5")
        let file = HTTPFileParser().parse(text)
        let req = try #require(file.requests.first)
        #expect(req.method == "PATCH")
        #expect(req.headers.map(\.name) == ["X-Trace", "Content-Type"])
        #expect(req.body?.sourceText == #"{"stock": 3}"#)
        #expect(req.timeout == 5)
    }

    @Test func errors() {
        #expect(throws: CurlImporter.CurlError.notCurl) { try CurlImporter.parse("wget x") }
        #expect(throws: CurlImporter.CurlError.missingURL) { try CurlImporter.parse("curl -s") }
        #expect(throws: CurlImporter.CurlError.unterminatedQuote) { try CurlImporter.parse("curl 'https://x") }
    }
}

@Suite("Postman script translation")
struct PostmanScriptTranslationTests {
    func translate(_ code: String, kind: PostmanScriptTranslator.Kind = .test) -> PostmanScriptTranslator.Output {
        PostmanScriptTranslator(requestName: "List teas", kind: kind).translate(code)
    }

    /// Runs translated code as a response handler against a fake response.
    func run(_ code: String, status: Int = 200, body: String = #"[{"id": 7, "name": "Sencha"}]"#,
             headers: [HTTPHeader] = [HTTPHeader(name: "Content-Type", value: "application/json")],
             environment: [String: String] = [:]) -> (ScriptOutcome, GlobalVariableStore) {
        let globals = GlobalVariableStore()
        let def = HTTPFileParser().parse("GET http://localhost/teas\nX-Req: 1").requests[0]
        let response = ScriptResponseContext(status: status, headers: headers, bodyText: body, contentType: "application/json",
                                             cookies: [Cookie(name: "sid", value: "abc", domain: "localhost")])
        let outcome = ScriptEngine().run(code, sourceName: "t.http", request: ScriptRequestContext(definition: def),
                                         response: response, state: ScriptState(environment: environment, globals: globals))
        return (outcome, globals)
    }

    @Test func m9TranslationsRunWithoutTODOs() {
        let out = translate("""
        const schema = { type: "array", items: { type: "object", required: ["id", "name"], properties: { id: { type: "integer" } } } };
        pm.test("schema", function () {
            const valid = tv4.validate(pm.response.json(), schema);
            pm.expect(valid, tv4.error).to.be.true;
            pm.response.to.have.jsonSchema(schema);
            pm.expect(pm.response.json()[0]).to.have.jsonSchema({ type: "object", required: ["missing"] });
        });
        pm.test("fast", function () { pm.expect(pm.response.responseTime).to.be.below(5000); });
        tests["legacy fast"] = responseTime < 5000;
        pm.test("reason", () => { pm.expect(pm.response.status).to.equal("OK"); if (false) { pm.expect.fail("never"); } });
        pm.environment.set("who", "Sencha");
        pm.environment.set("greeting", pm.variables.replaceIn("Hello {{who}} from {{region}} {{$guid}}"));
        const r = tv4.validateResult([1], schema);
        client.log(r.valid, r.error.message);
        if (pm.response.code !== 200) { postman.setNextRequest(null); }
        pm.execution.setNextRequest(null);
        """)
        #expect(out.todoLines == 0, "\(out.code)")
        let (o, globals) = run(out.code, environment: ["region": "eu"])
        #expect(o.error == nil, "\(o.error.map(String.init(describing:)) ?? "")")
        #expect(o.tests.map(\.name) == ["schema", "fast", "legacy fast", "reason"])
        #expect(o.tests.map(\.passed) == [false, true, true, true])
        #expect(o.tests[0].message?.contains("missing") == true)
        #expect(globals.get("greeting") == .string("Hello Sencha from eu {{$guid}}"))
        #expect(o.console.map(\.text) == ["false $[0]: expected object, got integer"])
        let jump = translate(#"postman.setNextRequest("Login");"#)
        #expect(jump.todoLines == 1)
        #expect(jump.code.contains("requests run in file order"))
    }

    @Test func requestHeaderEditsInPreRequest() {
        let out = translate("""
        pm.request.headers.upsert({ key: "Authorization", value: "Basic abc" });
        pm.request.headers.add({ key: "X-Tea", value: "sencha" });
        pm.request.headers.remove("X-Req");
        pm.request.addHeader("X-Two: a:b");
        """, kind: .preRequest)
        #expect(out.todoLines == 0, "\(out.code)")
        let state = ScriptState(globals: GlobalVariableStore())
        let def = HTTPFileParser().parse("GET http://localhost/teas\nX-Req: 1").requests[0]
        let o = ScriptEngine().run(out.code, sourceName: "t.http", request: ScriptRequestContext(definition: def), state: state)
        #expect(o.error == nil)
        let headers = ScriptState.apply(state.headerEdits, to: def.headers)
        #expect(headers.map { "\($0.name): \($0.value)" } == ["Authorization: Basic abc", "X-Tea: sencha", "X-Two: a:b"])
    }

    @Test func variablesAndTests() {
        let out = translate("""
        pm.test("ok", function () {
            pm.response.to.have.status(200);
        });
        pm.environment.set("tea", pm.response.json()[0].name);
        const host = pm.environment.get("host");
        pm.globals.unset("old");
        """)
        #expect(out.code.contains(#"client.test("ok", function () {"#))
        #expect(out.code.contains(#"client.assert(response.status === 200, "Expected status " + 200 + " but got " + response.status);"#))
        #expect(out.code.contains(#"client.global.set("tea", response.body[0].name);"#))
        #expect(out.code.contains(#"const host = (client.global.get("host") ?? request.environment.get("host"));"#))
        #expect(out.code.contains(#"client.global.clear("old");"#))
        #expect(out.isComplete)
        #expect(out.translated == 6)
        let (outcome, globals) = run(out.code, environment: ["host": "localhost"])
        #expect(outcome.error == nil)
        #expect(outcome.tests.map(\.passed) == [true])
        #expect(globals.get("tea") == .string("Sencha"))
    }

    @Test func chaiExpectations() {
        let out = translate("""
        const data = pm.response.json();
        pm.test("shape", () => {
            pm.expect(data).to.be.an('array').that.is.not.empty;
            pm.expect(data[0]).to.have.property('name', 'Sencha');
            pm.expect(data[0].id).to.eql(7);
            pm.expect(data[0].name).to.include("Sen");
            pm.expect(data.length).to.be.above(0).and.below(5);
            pm.expect(data[0]).to.have.all.keys('id', 'name');
            pm.expect(data[0].name).to.be.oneOf(["Sencha", "Gyokuro"]);
            pm.expect(data[0].missing).to.not.exist;
            pm.expect(data[0].name, "custom message").to.be.a("string");
            pm.expect(pm.response.code).to.equal(200);
            pm.expect(data).to.have.lengthOf(1);
            pm.expect(pm.response).to.have.status(200);
        });
        pm.test("fails with a message", () => {
            pm.expect(data[0].id).to.equal(8);
        });
        """)
        #expect(out.isComplete, "\(out.code)")
        let (outcome, _) = run(out.code)
        #expect(outcome.error == nil, "\(outcome.error?.description ?? "")")
        #expect(outcome.tests.map(\.passed) == [true, false])
        #expect(outcome.tests.last?.message?.contains("expected data[0].id to to.equal(8)") == true || outcome.tests.last?.message?.contains("(actual: 7)") == true)
    }

    @Test func responseAssertionsHeadersCookiesAndInfo() {
        let out = translate("""
        pm.test(pm.info.requestName, () => {
            pm.response.to.be.ok;
            pm.response.to.have.header("Content-Type");
            pm.response.to.not.have.status(404);
            pm.response.to.be.json;
            pm.expect(pm.response.headers.get("Content-Type")).to.include("json");
            pm.expect(pm.cookies.get("sid")).to.equal("abc");
            pm.expect(pm.request.headers.get("X-Req")).to.equal("1");
        });
        """)
        #expect(out.isComplete, "\(out.code)")
        #expect(out.code.contains(#"client.test("List teas""#))
        let (outcome, _) = run(out.code)
        #expect(outcome.error == nil, "\(outcome.error?.description ?? "")")
        #expect(outcome.tests.map(\.passed) == [true])
    }

    @Test func legacyAPI() {
        let out = translate("""
        var json = JSON.parse(responseBody);
        tests["Status code is 200"] = responseCode.code === 200;
        tests["Has id"] = json[0].id === 7;
        postman.setGlobalVariable("first", json[0].name);
        """)
        #expect(out.isComplete, "\(out.code)")
        let (outcome, globals) = run(out.code)
        #expect(outcome.error == nil)
        #expect(outcome.tests.map(\.name) == ["Status code is 200", "Has id"])
        #expect(outcome.tests.allSatisfy { $0.passed })
        #expect(globals.get("first") == .string("Sencha"))
    }

    @Test func corpusFindings() {
        // `const response = …` shadows the JetBrains `response`; `responseBody.has`; `${}` in a TODO statement.
        let out = translate("""
        const response = pm.response.json();
        pm.test("Has Sencha", () => pm.expect(response[0].name).to.eql("Sencha"));
        tests["Body has Sencha"] = responseBody.has("Sencha");
        if (true) {
            pm.sendRequest({ url: `https://tea.example.test/${response[0].id}` });
        }
        client.log("after");
        """)
        #expect(out.code.contains("const pmResponse = response.body;"), "\(out.code)")
        #expect(out.todoLines == 1)
        let (outcome, _) = run(out.code)
        #expect(outcome.error == nil, "\(outcome.error?.description ?? "") \(out.code)")
        #expect(outcome.tests.map(\.passed) == [true, true])
        #expect(outcome.console.map(\.text) == ["after"])
    }

    @Test func untranslatableStatementsBecomeTODOComments() {
        let out = translate("""
        pm.sendRequest("https://tea.example.test/audit", function (err, res) {
            console.log(res.code);
        });
        const row = pm.iterationData.get("row");
        const _ = require('lodash');
        client.log("still runs", row);
        """)
        #expect(!out.isComplete)
        #expect(out.todoLines == 5)
        #expect(out.code.contains("// TODO(postman): pm.sendRequest has no JetBrains equivalent"))
        #expect(out.code.contains("    // console.log(res.code);"))
        #expect(out.code.contains("var row = undefined;"))
        #expect(out.code.contains("// TODO(postman): require() is not available"))
        let (outcome, _) = run(out.code)
        #expect(outcome.error == nil, "\(outcome.error?.description ?? "")")
        #expect(outcome.console.map(\.text) == ["still runs undefined"], "\(outcome.console.map(\.text)) \(out.code)")
    }

    @Test func stringsAndCommentsAreLeftAlone() {
        let out = translate("""
        // pm.environment.set("x", 1) in a comment
        const s = "pm.response.json() inside a string";
        const t = `template ${pm.response.code} end`;
        """)
        #expect(out.code.contains(#"// pm.environment.set("x", 1) in a comment"#))
        #expect(out.code.contains(#""pm.response.json() inside a string""#))
        #expect(out.code.contains("${response.status}"))
        #expect(out.isComplete)
    }
}

@Suite("Postman collection import")
struct PostmanImportTests {
    let fixtures = Bundle.module.url(forResource: "Fixtures", withExtension: nil)!.appendingPathComponent("postman")

    func load(_ name: String) throws -> Data { try Data(contentsOf: fixtures.appendingPathComponent(name)) }

    @Test func digestOAuth1AndAWSAuth() throws {
        let json = #"""
        {"info": {"name": "Signed", "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"},
         "item": [
          {"name": "Digest", "request": {"method": "GET", "url": "https://tea.example.test/digest",
            "auth": {"type": "digest", "digest": [{"key": "username", "value": "tea"}, {"key": "password", "value": "{{pw}}"},
                                                  {"key": "realm", "value": "{{realm}}"}, {"key": "algorithm", "value": "MD5"}]}}},
          {"name": "OAuth1", "request": {"method": "POST", "url": "https://tea.example.test/oauth1",
            "auth": {"type": "oauth1", "oauth1": [{"key": "consumerKey", "value": "ck"}, {"key": "consumerSecret", "value": "D+E $-%@"},
                                                  {"key": "signatureMethod", "value": "HMAC-SHA256"},
                                                  {"key": "addParamsToHeader", "value": false}]}}},
          {"name": "AWS", "request": {"method": "GET", "url": "https://tea.example.test/aws",
            "auth": {"type": "awsv4", "awsv4": {"accessKey": "{{ak}}", "secretKey": "{{sk}}", "region": "eu-west-1", "service": "execute-api"}}}}
         ]}
        """#
        let result = try PostmanImporter.importCollection(Data(json.utf8))
        let file = HTTPFileParser().parse(result.files[0].contents)
        #expect(file.requests[0].headers.first { $0.name == "Authorization" }?.value == "Digest tea {{pw}}")
        #expect(file.requests[1].tags["oauth1"] == #"consumerKey=ck consumerSecret="D+E $-%@" signatureMethod=HMAC-SHA256 in=body"#)
        #expect(file.requests[2].tags["aws-sigv4"] == "accessKey={{ak}} secretKey={{sk}} region=eu-west-1 service=execute-api")
        #expect(!result.report.warnings.contains { $0.message.contains("not supported") })
    }

    @Test func detectsKinds() throws {
        #expect(PostmanImporter.detect(try load("tea-shop.postman_collection.json")) == .collection)
        #expect(PostmanImporter.detect(try load("staging.postman_environment.json")) == .environment)
        #expect(PostmanImporter.detect(Data(#"{"name":"g","values":[],"_postman_variable_scope":"globals"}"#.utf8)) == .globals)
        #expect(PostmanImporter.detect(Data("[]".utf8)) == nil)
    }

    @Test func v21CollectionFilesAndReport() throws {
        let result = try PostmanImporter.importCollection(try load("tea-shop.postman_collection.json"))
        #expect(result.files.map(\.path) == ["Tea Shop/Tea Shop.http", "Tea Shop/Orders.http", "Tea Shop/Uploads.http"])
        let r = result.report
        #expect(r.requests == 7)
        #expect(r.folders == 3)
        #expect(r.files == 3)
        #expect(r.variables == 3) // accessToken is empty and not set by scripts → kept; orderId set by scripts → skipped
        #expect(r.secretVariables == 1)
        #expect(r.scripts == 9)
        #expect(r.warnings.contains { $0.message.contains("AWS Signature: the service name is empty") })
        #expect(r.warnings.contains { $0.message.contains("sendRequest") })
        #expect(r.warnings.contains { $0.message.contains("sencha.png") })

        // Every generated file parses back with the expected requests.
        let root = HTTPFileParser().parse(result.files[0].contents)
        #expect(root.requests.map(\.displayName) == ["List teas"])
        let list = root.requests[0]
        #expect(list.url == "{{baseUrl}}/teas?kind=green&limit=10")
        #expect(list.headers.map(\.name) == ["Accept", "Authorization"])
        #expect(list.headers.last?.value == "Bearer {{accessToken}}")
        #expect(list.preRequestScripts.count == 1)
        #expect(list.responseHandlers.count == 1)
        #expect(result.files[0].contents.contains("# Returns green teas."))
        #expect(result.files[0].contents.contains("# X-Debug: 1"))

        let orders = HTTPFileParser().parse(result.files[1].contents)
        #expect(orders.requests.map(\.displayName) == ["Create order", "Get order", "Archive order (no auth)"])
        let create = orders.requests[0]
        #expect(create.headers.first { $0.name == "Authorization" }?.value == "Basic {{user}} {{password}}")
        #expect(create.headers.first { $0.name == "Content-Type" }?.value == "application/json")
        #expect(create.body?.sourceText.contains("{{$randomInt}}") == true)
        #expect(orders.requests[1].url == "{{baseUrl}}/orders/{{orderId}}")
        let archive = orders.requests[2]
        #expect(archive.url == "{{baseUrl}}/orders/42/archive")
        #expect(archive.headers.map(\.name) == ["Content-Type"])
        #expect(archive.body?.sourceText == "reason=too%20much%20tea%20%26%20cake")
        #expect(!archive.followRedirects)
        #expect(result.files[1].contents.contains("# Folder: Orders / Archive"))

        let uploads = HTTPFileParser().parse(result.files[2].contents)
        let upload = uploads.requests[0]
        #expect(upload.url == "{{baseUrl}}/labels?api_key={{apiSecret}}")
        #expect(upload.body?.parts.contains(.file(path: "./sencha.png")) == true)
        let graphql = uploads.requests[1]
        #expect(graphql.method == "GRAPHQL")
        #expect(graphql.body?.sourceText.hasSuffix(#"{"kind": "GREEN"}"#) == true)

        // Variables.
        let pub = try #require(result.publicEnvironment)
        #expect(pub.entry("baseUrl", in: "$shared") == .value("https://tea.example.test"))
        #expect(pub.entry("orderId", in: "$shared") == nil)
        #expect(result.privateEnvironment?.entry("apiSecret", in: "$shared") == .value("s3cr3t-value"))
    }

    @Test func singleFileLayout() throws {
        let result = try PostmanImporter.importCollection(try load("tea-shop.postman_collection.json"), layout: .singleFile)
        #expect(result.files.map(\.path) == ["Tea Shop.http"])
        let parsed = HTTPFileParser().parse(result.files[0].contents)
        #expect(parsed.requests.count == 7)
        #expect(parsed.diagnostics.filter { $0.severity == .error }.isEmpty)
    }

    @Test func v20CollectionWithOAuthProfile() throws {
        var existing = EnvironmentDocument(kind: .publicFile)
        existing.addEnvironment("local")
        let result = try PostmanImporter.importCollection(try load("kettles-v2.0.postman_collection.json"), publicEnvironment: existing)
        let parsed = HTTPFileParser().parse(result.files[0].contents)
        let boil = parsed.requests[0]
        #expect(boil.method == "PUT")
        #expect(boil.headers.map(\.name) == ["Content-Type", "X-Kettle", "Authorization"])
        #expect(boil.headers.last?.value == "Bearer {{kettleToken}}")
        let oauth = parsed.requests[1]
        #expect(oauth.headers.first?.value == #"Bearer {{$auth.token("kettles-v2-0")}}"#)
        let pub = try #require(result.publicEnvironment)
        let profile = try #require(pub.authEntries(in: "local").first)
        #expect(profile.0 == "kettles-v2-0")
        #expect(profile.1["Grant Type"]?.stringValue == "Client Credentials")
        #expect(profile.1["Client Secret"] == nil) // goes to the private file
        #expect(result.privateEnvironment?.authEntries(in: "local").first?.1["Client Secret"]?.stringValue == "kettle-secret")
        #expect(result.report.authProfiles == 1)
        // The profile is a valid Teapot auth configuration.
        let store = EnvironmentStore(publicDocument: pub, privateDocument: result.privateEnvironment)
        #expect(store.authConfigurations(for: "local").count == 1)
    }

    @Test func environmentImportMergesIntoExistingFiles() throws {
        var pub = EnvironmentDocument(kind: .publicFile)
        pub.setString("keep", name: "existing", in: "staging")
        let result = try PostmanImporter.importEnvironment(try load("staging.postman_environment.json"), publicEnvironment: pub)
        let doc = try #require(result.publicEnvironment)
        #expect(doc.entry("existing", in: "staging") == .value("keep"))
        #expect(doc.entry("baseUrl", in: "staging") == .value("https://staging.tea.example.test"))
        #expect(doc.entry("unused", in: "staging") == nil)
        #expect(result.privateEnvironment?.entry("password", in: "staging") == .value("hunter2-fictional"))
        #expect(result.report.environments == ["staging"])
        #expect(result.files.isEmpty)
    }

    @Test func applyWritesFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = try PostmanImporter.importCollection(try load("tea-shop.postman_collection.json"))
        let written = try result.apply(to: dir)
        #expect(written.count == 5)
        let store = try EnvironmentStore.load(from: dir)
        #expect(store.variables(for: nil, secrets: InMemorySecretStore())["apiSecret"] == "s3cr3t-value")
    }

    @Test func rejectsNonPostmanAndV1() {
        #expect(throws: PostmanImporter.ImportError.notJSON) { try PostmanImporter.importCollection(Data("nope".utf8)) }
        #expect(throws: PostmanImporter.ImportError.notPostman) { try PostmanImporter.importCollection(Data("{}".utf8)) }
        #expect(throws: PostmanImporter.ImportError.unsupportedVersion("v1")) {
            try PostmanImporter.importCollection(Data(#"{"requests": [], "order": []}"#.utf8))
        }
    }

    @Test func importedCollectionRunsAgainstALocalServer() async throws {
        let server = try TestServer { req in
            switch (req.method, req.path) {
            case ("GET", "/teas?kind=green&limit=10"):
                return .init(status: 200, headers: ["Content-Type": "application/json"], body: Data(#"[{"id": 7, "name": "Sencha"}]"#.utf8))
            default:
                return .init(status: 404)
            }
        }
        let port = try await server.start()
        defer { server.stop() }
        let result = try PostmanImporter.importCollection(try load("tea-shop.postman_collection.json"))
        let file = HTTPFileParser().parse(result.files[0].contents)
        let context = RunContext(file: file, environment: ["baseUrl": "http://127.0.0.1:\(port)", "accessToken": "t"])
        let globals = GlobalVariableStore()
        let results = await RequestRunner(globals: globals).runAll(context: context)
        #expect(results.count == 1)
        #expect(results[0].response?.statusCode == 200)
        #expect(results[0].tests.map(\.passed) == [true, true])
        #expect(globals.get("orderId") == .number(7))
    }

    @Test func getBodiesArePrunedLikePostman() throws {
        let json = #"""
        {"info": {"name": "Prune", "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"},
         "item": [
          {"name": "Pruned", "request": {"method": "GET", "url": "https://tea.example.test/a",
            "body": {"mode": "formdata", "formdata": [{"key": "k", "value": "v"}]}}},
          {"name": "Kept", "protocolProfileBehavior": {"disableBodyPruning": true},
           "request": {"method": "GET", "url": "https://tea.example.test/b", "body": {"mode": "raw", "raw": "x"}}}
         ]}
        """#
        let result = try PostmanImporter.importCollection(Data(json.utf8))
        let text = result.files[0].contents
        #expect(!text.contains("WebAppBoundary"), "\(text)")
        #expect(text.contains("GET https://tea.example.test/b\n\nx"), "\(text)")
        #expect(result.report.warnings.contains { $0.message.contains("disableBodyPruning") })
    }
}
