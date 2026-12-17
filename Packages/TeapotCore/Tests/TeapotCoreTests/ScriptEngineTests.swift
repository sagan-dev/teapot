import Foundation
import Testing
@testable import TeapotCore

@Suite("Script engine (JavaScriptCore)")
struct ScriptEngineTests {
    let def = HTTPFileParser().parse("""
    POST {{host}}/items?x={{x}}
    Content-Type: application/json
    X-Trace: {{trace}}

    {"name": "{{name}}"}
    """).requests[0]

    func run(_ code: String, response: ScriptResponseContext? = nil, state: ScriptState? = nil,
             request: ScriptRequestContext? = nil, timeout: TimeInterval = 5,
             mode: ScriptEngine.TimeoutMode = ScriptEngine.defaultTimeoutMode) -> (ScriptOutcome, ScriptState) {
        let st = state ?? ScriptState(environment: ["host": "http://h.test", "region": "eu"], globals: GlobalVariableStore())
        let engine = ScriptEngine(timeout: timeout, dynamic: DynamicVariables(uuid: { UUID(uuidString: "00000000-0000-0000-0000-00000000000A")! }),
                                  timeoutMode: mode)
        let outcome = engine.run(code, sourceName: "test.http", firstLine: 10,
                                 request: request ?? ScriptRequestContext(definition: def), response: response, state: st)
        return (outcome, st)
    }

    static let jsonResponse = ScriptResponseContext(
        status: 201,
        headers: [HTTPHeader(name: "Content-Type", value: "application/json; charset=UTF-8"),
                  HTTPHeader(name: "X-Request-Id", value: "abc")],
        bodyText: #"{"token":"t-1","items":[1,2,3],"nested":{"ok":true}}"#,
        contentType: "application/json; charset=UTF-8")

    // MARK: client

    @Test func clientLogFormatsValues() {
        let (o, _) = run(#"client.log("a", 1, {b: [true, null]}, undefined); console.log("c")"#)
        #expect(o.error == nil)
        #expect(o.console.map(\.text) == [#"a 1 {"b":[true,null]} undefined"#, "c"])
        #expect(o.console.allSatisfy { $0.kind == .log })
    }

    @Test func globalSetGetClearIsEmpty() {
        let globals = GlobalVariableStore()
        let state = ScriptState(globals: globals)
        let (o, _) = run("""
        client.assert(client.global.isEmpty(), "starts empty");
        client.global.set("token", "abc");
        client.global.set("obj", {a: 1, list: [1, 2]});
        client.global.set("n", 42);
        client.log(client.global.get("token"), client.global.get("obj").list.length, client.global.get("n") + 1);
        client.log(client.global.get("missing") === null);
        client.global.clear("n");
        client.log(client.global.isEmpty());
        """, state: state)
        #expect(o.error == nil)
        #expect(o.tests.isEmpty)
        #expect(o.console.map(\.text) == ["abc 2 43", "true", "false"])
        #expect(globals.get("token") == .string("abc"))
        #expect(globals.get("obj") == .object(["a": .number(1), "list": .array([.number(1), .number(2)])]))
        #expect(globals.get("n") == nil)

        _ = run("client.global.clearAll()", state: state)
        #expect(globals.isEmpty)
    }

    @Test func globalHeaders() {
        let globals = GlobalVariableStore()
        _ = run(#"client.global.headers.set("X-Tenant", "acme"); client.global.headers.set("X-Old", 1); client.global.headers.clear("x-old")"#,
                state: ScriptState(globals: globals))
        #expect(globals.headers == ["X-Tenant": "acme"])
    }

    @Test func globalsPersistToDisk() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("teapot-globals-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("globals.json")
        let store = GlobalVariableStore(fileURL: url)
        _ = run(#"client.global.set("token", "persisted"); client.global.set("ids", [1, 2])"#, state: ScriptState(globals: store))
        store.save()
        let reloaded = GlobalVariableStore(fileURL: url)
        #expect(reloaded.get("token") == .string("persisted"))
        #expect(reloaded.get("ids") == .array([.number(1), .number(2)]))
    }

    @Test func testsPassAndFail() {
        let (o, _) = run("""
        client.test("passes", () => { client.assert(1 + 1 === 2, "math"); });
        client.test("fails", function () { client.assert(false, "expected 200 but got 500"); });
        client.test("throws", () => { null.x; });
        client.log("after tests");
        """)
        #expect(o.error == nil)
        #expect(o.tests.map(\.name) == ["passes", "fails", "throws"])
        #expect(o.tests.map(\.passed) == [true, false, false])
        #expect(o.tests[1].message == "expected 200 but got 500")
        #expect(o.tests[2].message?.contains("null") == true)
        #expect(o.console.map(\.text) == ["after tests"])
    }

    @Test func assertOutsideTestIsAFailedTest() {
        let (o, _) = run("client.log(1);\nclient.assert(false, \"nope\");\nclient.log(2)")
        #expect(o.error == nil)
        #expect(o.tests.count == 1)
        #expect(o.tests[0].passed == false)
        #expect(o.tests[0].message == "nope")
        #expect(o.tests[0].name == "Assertion (line 11)")
        #expect(o.console.map(\.text) == ["1"])
    }

    @Test func exitStopsTheScript() {
        let (o, _) = run(#"client.log("a"); client.exit(); client.log("b")"#)
        #expect(o.error == nil)
        #expect(o.exited)
        #expect(o.console.map(\.text) == ["a"])
    }

    // MARK: request

    @Test func requestVariablesAndEnvironment() {
        let (o, st) = run("""
        request.variables.set("limit", 10);
        request.variables.set("ids", [1, 2, 3]);
        client.log(request.variables.get("limit"), request.variables.get("ids").length, request.variables.get("nope"));
        client.log(request.environment.get("region"), request.environment.get("missing"));
        """)
        #expect(o.error == nil)
        #expect(o.console.map(\.text) == ["10 3 null", "eu null"])
        #expect(st.requestVariables["limit"] == .number(10))
        #expect(st.requestVariables["ids"]?.arrayValue?.count == 3)
    }

    @Test func requestReadAccessInPreRequest() {
        let state = ScriptState(environment: ["host": "http://h.test"], globals: GlobalVariableStore())
        state.substitute = { text in VariableResolver(layers: [state.requestVariables.mapValues(\.stringValue), state.environment]).resolve(text).text }
        let (o, _) = run("""
        request.variables.set("x", "7");
        client.log(request.method);
        client.log(request.url.getRaw());
        client.log(request.url.tryGetSubstituted());
        client.log(request.headers.all().map(h => h.name).join(","));
        client.log(request.headers.findByName("content-type").getRawValue());
        client.log(request.headers.findByName("X-Trace").tryGetSubstitutedValue());
        client.log(request.headers.findByName("nope"));
        client.log(request.body.getRaw());
        client.log(request.iteration());
        """, state: state)
        #expect(o.error == nil)
        #expect(o.console.map(\.text) == [
            "POST", "{{host}}/items?x={{x}}", "http://h.test/items?x=7", "Content-Type,X-Trace",
            "application/json", "{{trace}}", "null", #"{"name": "{{name}}"}"#, "0",
        ])
    }

    @Test func requestInResponseHandlerSeesSentValues() {
        let sent = PreparedRequest(method: "POST", url: URL(string: "http://h.test/items?x=1")!,
                                   headers: [HTTPHeader(name: "Content-Type", value: "application/json"), HTTPHeader(name: "X-Trace", value: "t9")],
                                   body: Data(#"{"name": "Ann"}"#.utf8))
        let ctx = ScriptRequestContext(definition: def, sent: sent, iteration: 2, templateValues: [.string("Ann"), .number(5)])
        let (o, _) = run("""
        client.log(request.url());
        client.log(request.body());
        client.log(request.headers.all()[1].value());
        client.log(request.iteration(), request.templateValue(0), request.templateValue(1), request.templateValue(9));
        """, response: Self.jsonResponse, request: ctx)
        #expect(o.error == nil)
        #expect(o.console.map(\.text) == ["http://h.test/items?x=1", #"{"name": "Ann"}"#, "t9", "2 Ann 5 null"])
    }

    // MARK: response

    @Test func responseJSONBodyHeadersAndContentType() {
        let (o, _) = run("""
        client.test("status", () => client.assert(response.status === 201));
        client.test("json body", () => {
          client.assert(response.body.token === "t-1", "token");
          client.assert(response.body.items.length === 3, "items");
          client.assert(response.body.nested.ok === true, "nested");
        });
        client.log(response.headers.valueOf("x-request-id"), response.headers.valueOf("nope"));
        client.log(JSON.stringify(response.headers.valuesOf("X-Request-Id")), response.headers.valuesOf("nope").length);
        client.log(response.contentType.mimeType, response.contentType.charset);
        client.global.set("token", response.body.token);
        """, response: Self.jsonResponse)
        #expect(o.error == nil)
        #expect(o.tests.allSatisfy { $0.passed })
        #expect(o.tests.count == 2)
        #expect(o.console.map(\.text) == ["abc null", #"["abc"] 0"#, "application/json utf-8"])
    }

    @Test func nonJSONBodyIsAString() {
        let r = ScriptResponseContext(status: 200, headers: [], bodyText: "{\"looks\":\"like json\"}", contentType: "text/plain")
        let (o, _) = run(#"client.log(typeof response.body, response.body.length, response.contentType.mimeType)"#, response: r)
        #expect(o.console.map(\.text) == ["string 21 text/plain"])
    }

    @Test func invalidJSONStaysText() {
        let r = ScriptResponseContext(status: 200, headers: [], bodyText: "{oops", contentType: "application/problem+json")
        let (o, _) = run(#"client.log(typeof response.body, response.body)"#, response: r)
        #expect(o.console.map(\.text) == ["string {oops"])
    }

    @Test func responseIsUndefinedInPreRequestScripts() {
        let (o, _) = run(#"client.log(typeof response)"#)
        #expect(o.console.map(\.text) == ["undefined"])
    }

    // MARK: helpers

    @Test func cryptoHashes() {
        let (o, _) = run("""
        client.log(crypto.md5().updateWithText("abc").digest().toHex());
        client.log(crypto.sha1().updateWithText("abc").digest().toHex());
        client.log(crypto.sha256().updateWithText("a").updateWithText("bc").digest().toHex());
        client.log(crypto.sha512().updateWithText("abc").digest().toHex().length);
        client.log(crypto.sha256().updateWithHex("616263").digest().toBase64());
        client.log(crypto.sha256().updateWithBase64("YWJj").digest().toBase64(true));
        client.log(crypto.hmac.sha256().withTextSecret("key").updateWithText("The quick brown fox jumps over the lazy dog").digest().toHex());
        """)
        #expect(o.error == nil)
        #expect(o.console.map(\.text) == [
            "900150983cd24fb0d6963f7d28e17f72",
            "a9993e364706816aba3e25717850c26c9cd0d89d",
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            "128",
            "ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0=",
            "ungWv48Bz-pBQUDeXa4iI7ADYaOWF3qctBD_YfIAFa0",
            "f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8",
        ])
    }

    @Test func randomHelpers() {
        let (o, _) = run("""
        client.log($random.uuid, $uuid);
        const n = $random.integer(5, 6);
        client.log(n, typeof $timestamp, $random.alphabetic(4).length, /^[0-9a-f]{6}$/.test($random.hexadecimal(6)));
        client.log($random.email.endsWith("@example.com"));
        """)
        #expect(o.error == nil)
        #expect(o.console.map(\.text) == [
            "00000000-0000-0000-0000-00000000000a 00000000-0000-0000-0000-00000000000a", "5 number 4 true", "true",
        ])
    }

    // MARK: errors and timeouts

    @Test func runtimeErrorReportsFileLine() {
        let (o, _) = run("client.log('ok');\n\nundefinedFunction();")
        #expect(o.error?.line == 12)
        #expect(o.error?.source == "test.http")
        #expect(o.error?.message.contains("undefinedFunction") == true)
        #expect(o.console.last?.kind == .error)
        #expect(o.console.last?.text.hasPrefix("test.http:12:") == true)
    }

    @Test func errorInsideNestedFunctionUsesUserLine() {
        let (o, _) = run("function f() {\n  throw new Error('boom');\n}\nf();")
        #expect(o.error?.line == 11)
        #expect(o.error?.message == "boom")
    }

    @Test func syntaxErrorReportsLine() {
        let (o, _) = run("client.log(1);\nlet = = 2;")
        #expect(o.error != nil)
        #expect(o.error?.line == 11)
        #expect(o.error?.message.contains("SyntaxError") == true)
    }

    @Test func thrownNonErrorValue() {
        let (o, _) = run("throw 'plain string'")
        #expect(o.error?.message == "plain string")
    }

    @Test func runawayScriptTimesOut() {
        #expect(ScriptEngine.supportsTimeouts)
        let start = Date()
        let (o, _) = run("client.log('start'); while (true) {}", timeout: 0.3)
        #expect(Date().timeIntervalSince(start) < 5)
        #expect(o.error?.isTimeout == true)
        #expect(o.console.first?.text == "start")
    }

    @Test func timeoutInsideTestIsNotSwallowed() {
        let (o, _) = run("client.test('spin', () => { for (;;) {} })", timeout: 0.3)
        #expect(o.error?.isTimeout == true)
    }

    // The App Store (Release) strategy: no private API, the script thread is abandoned.
    @Test func abandonedThreadTimesOut() {
        let start = Date()
        let (o, st) = run("client.log('start'); request.variables.set('a', 1); while (true) {}",
                          timeout: 0.3, mode: .abandonThread)
        #expect(Date().timeIntervalSince(start) < 3)
        #expect(o.error?.isTimeout == true)
        #expect(o.error?.message.contains("discarded") == true)
        #expect(o.console.first?.text == "start")
        #expect(st.requestVariables["a"] == .number(1))
    }

    @Test func abandonedScriptCannotWriteState() async throws {
        // The loop keeps calling into Swift; after the deadline those calls must be refused.
        let (o, st) = run("let i = 0; while (true) { request.variables.set('n', i++); }",
                          timeout: 0.2, mode: .abandonThread)
        #expect(o.error?.isTimeout == true)
        let snapshot = st.requestVariables["n"]
        try await Task.sleep(for: .milliseconds(200))
        #expect(st.requestVariables["n"] == snapshot)
    }

    @Test func threadModeRunsNormalScripts() {
        let (o, st) = run("request.variables.set('x', 5); client.test('ok', () => client.assert(true))", mode: .abandonThread)
        #expect(o.error == nil)
        #expect(o.tests.count == 1 && o.tests[0].passed)
        #expect(st.requestVariables["x"] == .number(5))
    }
}

@Suite("JSON values and variable paths")
struct JSONValueTests {
    @Test func stringValues() {
        #expect(JSONValue.number(3).stringValue == "3")
        #expect(JSONValue.number(2.5).stringValue == "2.5")
        #expect(JSONValue.bool(true).stringValue == "true")
        #expect(JSONValue.null.stringValue == "null")
        #expect(JSONValue.array([.number(1), .string("a")]).stringValue == #"[1,"a"]"#)
        #expect(JSONValue.object(["b": .number(1), "a": .null]).stringValue == #"{"a":null,"b":1}"#)
    }

    @Test func paths() {
        let vars: [String: JSONValue] = [
            "users": .array([.object(["name": .string("Ann"), "id": .number(1)]), .object(["name": .string("Ben"), "id": .number(2)])]),
            "user": .object(["name": .string("Cid"), "tags": .array([.string("x"), .string("y")])]),
            "dotted.key": .string("d"),
        ]
        #expect(VariablePath.resolve("user.name", in: [vars]) == .string("Cid"))
        #expect(VariablePath.resolve("user.tags[1]", in: [vars]) == .string("y"))
        #expect(VariablePath.resolve("users[*].name", in: [vars]) == .array([.string("Ann"), .string("Ben")]))
        #expect(VariablePath.resolve("users.id", in: [vars]) == .array([.number(1), .number(2)]))
        #expect(VariablePath.resolve("$.users[0].name", in: [vars]) == .string("Ann"))
        #expect(VariablePath.resolve("users[-1].name", in: [vars]) == .string("Ben"))
        #expect(VariablePath.resolve("['dotted.key']", in: [vars]) == .string("d"))
        #expect(VariablePath.resolve("user.missing", in: [vars]) == nil)
        #expect(VariablePath.resolve("nobody", in: [vars]) == nil)
    }
}

@Suite("JSON Schema in scripts")
struct JSONSchemaScriptTests {
    @Test func draft07Subset() {
        let schema = #"""
        {"$schema": "http://json-schema.org/draft-07/schema#", "type": "object", "required": ["id", "tea", "tags"],
         "properties": {"id": {"type": "integer", "minimum": 1}, "tea": {"$ref": "#/definitions/tea"},
                        "tags": {"type": "array", "items": {"type": "string"}, "maxItems": 2, "uniqueItems": true},
                        "price": {"type": "number", "exclusiveMaximum": 10, "multipleOf": 0.5}},
         "additionalProperties": false,
         "definitions": {"tea": {"type": "string", "enum": ["sencha", "matcha"], "minLength": 3}}}
        """#
        #expect(JSONSchemaCheck.validate(instanceJSON: #"{"id": 1, "tea": "sencha", "tags": ["a"], "price": 9.5}"#, schemaJSON: schema).isEmpty)
        let problems = JSONSchemaCheck.validate(instanceJSON: #"{"id": 0, "tea": "earl", "tags": ["a", "a", "b"], "price": 10, "x": 1}"#,
                                                schemaJSON: schema)
        let paths = Set(problems.map(\.path))
        #expect(paths.isSuperset(of: ["$.id", "$.tea", "$.tags", "$.price"]), "\(problems)")
        #expect(problems.contains { $0.path == "$.x" && $0.message == "property is not allowed" })
        #expect(JSONSchemaCheck.validate(instanceJSON: "{}", schemaJSON: "{").first?.message.contains("not valid JSON") == true)
    }

    @Test func scriptAPI() {
        let def = HTTPFileParser().parse("GET http://h.test/").requests[0]
        let code = """
        const r = jsonSchema.validate({ id: "7" }, { type: "object", properties: { id: { type: "integer" } } });
        client.log(r.valid, r.errors.length, r.error.dataPath, jsonSchema.lastError);
        client.log(jsonSchema.validate([1, 2], { type: "array", items: { type: "number" } }).valid, jsonSchema.lastError);
        """
        let o = ScriptEngine().run(code, sourceName: "t.http", request: ScriptRequestContext(definition: def),
                                   state: ScriptState(globals: GlobalVariableStore()))
        #expect(o.error == nil)
        #expect(o.console.map(\.text) == ["false 1 $.id $.id: expected integer, got string", "true null"])
    }
}
