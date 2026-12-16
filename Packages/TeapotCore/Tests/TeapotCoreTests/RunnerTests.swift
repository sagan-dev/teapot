import Foundation
import Testing
@testable import TeapotCore

@Suite("Loop planning")
struct LoopPlannerTests {
    func plan(_ text: String, vars: [String: JSONValue], globals: [String: JSONValue] = [:], env: [String: String] = [:]) -> LoopPlan {
        let file = HTTPFileParser().parse(text)
        return LoopPlanner.plan(for: file.requests[0], requestVariables: vars, globals: globals, stringLayers: [file.variables, env])
    }

    @Test func noArraysMeansOneRun() {
        let p = plan("GET {{host}}/x?id={{id}}", vars: ["id": .number(1)])
        #expect(!p.isLoop)
        #expect(p.count == 1)
        #expect(p.warnings.isEmpty)
    }

    @Test func singleArrayLoops() {
        let p = plan("POST {{host}}/post\n\n{\"code\": \"{{cardCode}}\"}", vars: ["cardCode": .array([.string("A"), .string("B"), .string("C")])])
        #expect(p.isLoop)
        #expect(p.count == 3)
        #expect(p.layer(for: 1) == ["cardCode": "B"])
        #expect(p.templateValues(for: 2) == [.string("C")])
        #expect(p.summary(for: 0) == ["cardCode = A"])
    }

    @Test func parallelArraysAreZipped() {
        let p = plan("GET {{host}}/u/{{id}}?name={{name}}", vars: [
            "id": .array([.number(1), .number(2), .number(3)]),
            "name": .array([.string("Ann"), .string("Ben"), .string("Cid")]),
        ])
        #expect(p.count == 3)
        #expect(p.layer(for: 2) == ["id": "3", "name": "Cid"])
        #expect(p.templateValues(for: 1) == [.number(2), .string("Ben")])
        #expect(p.warnings.isEmpty)
    }

    @Test func lengthMismatchStopsAtShortestAndWarns() {
        let p = plan("GET {{host}}/u/{{id}}\nX-Name: {{name}}", vars: [
            "id": .array([.number(1), .number(2), .number(3)]),
            "name": .array([.string("Ann"), .string("Ben")]),
        ])
        #expect(p.count == 2)
        #expect(p.warnings.count == 1)
        #expect(p.warnings[0].contains("id: 3"))
        #expect(p.warnings[0].contains("name: 2"))
    }

    @Test func pathIntoArrayOfObjectsLoops() {
        let users: JSONValue = .array([.object(["id": .number(7), "name": .string("Ann")]), .object(["id": .number(8), "name": .string("Ben")])])
        let p = plan("GET {{host}}/users/{{users[*].id}}?n={{users.name}}", vars: ["users": users])
        #expect(p.count == 2)
        #expect(p.layer(for: 1) == ["users[*].id": "8", "users.name": "Ben"])
    }

    @Test func pathToSingleValueAndGlobals() {
        let p = plan("GET {{host}}/u/{{user.id}}?t={{auth.token}}", vars: ["user": .object(["id": .number(5)])],
                     globals: ["auth": .object(["token": .string("g")])])
        #expect(!p.isLoop)
        #expect(p.pathValues == ["user.id": "5", "auth.token": "g"])
    }

    @Test func arraysFromGlobalsOrEnvDoNotLoop() {
        let p = plan("GET {{host}}/{{ids}}/{{envList}}", vars: [:], globals: ["ids": .array([.number(1), .number(2)])], env: ["envList": "[1,2]"])
        #expect(!p.isLoop)
    }

    @Test func emptyArrayRunsNothing() {
        let p = plan("GET {{host}}/{{id}}", vars: ["id": .array([])])
        #expect(p.count == 0)
        #expect(p.warnings.contains { $0.contains("empty array") })
    }

    @Test func dynamicVariablesAreIgnored() {
        #expect(LoopPlanner.expressions(in: HTTPFileParser().parse("GET {{host}}/{{$uuid}}?a={{a}}&b={{a}}").requests[0]) == ["host", "a"])
    }
}

@Suite("Running requests with scripts against a local server", .serialized)
struct RunnerTests {
    static func route(_ req: TestServer.Request) -> TestServer.Response {
        let path = req.path.split(separator: "?").first.map(String.init) ?? req.path
        switch (req.method, path) {
        case ("POST", "/login"):
            return .init(status: 200, headers: ["Content-Type": "application/json"], body: Data(#"{"token":"secret-123","user":{"name":"Ann"}}"#.utf8))
        case ("GET", "/me"):
            let ok = req.headers["authorization"] == "Bearer secret-123"
            return .init(status: ok ? 200 : 401, headers: ["Content-Type": "application/json"],
                         body: Data((ok ? #"{"name":"Ann"}"# : #"{"error":"no token"}"#).utf8))
        case ("POST", "/stamp"):
            let obj = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]) ?? [:]
            let code = obj["cardCode"] as? String ?? ""
            let conflict = code.hasPrefix("B")
            let body: [String: Any] = ["cardCode": code, "stamped": !conflict]
            return .init(status: conflict ? 409 : 200, headers: ["Content-Type": "application/json"],
                         body: try! JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]))
        case ("GET", "/echo"):
            let obj: [String: Any] = ["path": req.path, "tenant": req.headers["x-tenant"] ?? ""]
            return .init(status: 200, headers: ["Content-Type": "application/json"],
                         body: try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]))
        default:
            return .init(status: 404)
        }
    }

    func withServer(_ body: (String) async throws -> Void) async throws {
        let server = try TestServer(handler: Self.route)
        let port = try await server.start()
        defer { server.stop() }
        try await body("http://127.0.0.1:\(port)")
    }

    func context(_ text: String, host: String, baseDirectory: URL? = nil) -> RunContext {
        RunContext(file: HTTPFileParser().parse(text), fileName: "flow.http", baseDirectory: baseDirectory,
                   environment: ["host": host], settings: .init(timeout: 5))
    }

    @Test func loopRunsOncePerElementWithHandlersPerIteration() async throws {
        try await withServer { host in
            let ctx = context("""
            ### Add a stamp to 3 cards (loop)
            < {%
              request.variables.set("cardCode", ["A7Q2", "B2M8", "Z9P1"])
            %}
            POST {{host}}/stamp
            Content-Type: application/json

            { "cardCode": "{{cardCode}}", "count": 1 }

            > {%
              client.test("stamped " + request.templateValue(0), () => {
                client.assert(response.status === 200, "status " + response.status);
              });
              client.log("iteration", request.iteration(), response.body.cardCode);
            %}
            """, host: host)
            let runner = RequestRunner(globals: GlobalVariableStore())
            let collected = Collected()
            let results = await runner.run(ctx.file.requests[0], context: ctx) { await collected.add($0) }
            #expect(results.count == 3)
            #expect(await collected.count == 3)
            #expect(results.map(\.iteration) == [0, 1, 2])
            #expect(results.map { $0.response?.statusCode } == [200, 409, 200])
            #expect(results.map(\.isSuccess) == [true, false, true])
            #expect(results[1].tests.first?.passed == false)
            #expect(results[1].tests.first?.message == "status 409")
            #expect(results[2].console.map(\.text) == ["iteration 2 Z9P1"])
            #expect(results[0].loopValues == ["cardCode = A7Q2"])
            #expect(results.allSatisfy { $0.iterationCount == 3 })
        }
    }

    @Test func parallelArraysZipInARun() async throws {
        try await withServer { host in
            let ctx = context("""
            < {%
              request.variables.set("id", [1, 2, 3]);
              request.variables.set("name", ["Ann", "Ben"]);
            %}
            GET {{host}}/echo?id={{id}}&name={{name}}
            """, host: host)
            let results = await RequestRunner(globals: GlobalVariableStore()).run(ctx.file.requests[0], context: ctx)
            #expect(results.count == 2)
            #expect(results[0].console.first?.kind == .warning)
            #expect(results.map { $0.prepared?.url.query } == ["id=1&name=Ann", "id=2&name=Ben"])
        }
    }

    @Test func loginFlowSharesGlobalsAcrossRunAll() async throws {
        try await withServer { host in
            let ctx = context("""
            ### Login
            POST {{host}}/login

            > {%
              client.global.set("auth_token", response.body.token);
              client.global.headers.set("X-Tenant", "demo");
            %}

            ### Me
            GET {{host}}/me
            Authorization: Bearer {{auth_token}}

            > {%
              client.test("authorized", () => client.assert(response.status === 200, "got " + response.status));
            %}

            ### Echo global header
            GET {{host}}/echo

            > {% client.log(response.body.tenant) %}
            """, host: host)
            let globals = GlobalVariableStore()
            let results = await RequestRunner(globals: globals).runAll(context: ctx)
            #expect(results.map(\.requestName) == ["Login", "Me", "Echo global header"])
            #expect(results.map { $0.response?.statusCode } == [200, 200, 200])
            #expect(results[1].tests.map(\.passed) == [true])
            #expect(results[2].console.map(\.text) == ["demo"])
            #expect(globals.get("auth_token") == .string("secret-123"))
        }
    }

    @Test func requestVariablesWinOverFileAndEnvironment() async throws {
        try await withServer { host in
            let ctx = context("""
            @who = file
            @other = file
            < {% request.variables.set("who", "script") %}
            GET {{host}}/echo?who={{who}}&other={{other}}&g={{g}}
            """, host: host)
            let globals = GlobalVariableStore()
            globals.set("g", .string("global"))
            globals.set("other", .string("global-loses"))
            let results = await RequestRunner(globals: globals).run(ctx.file.requests[0], context: ctx)
            #expect(results.first?.prepared?.url.query == "who=script&other=file&g=global")
        }
    }

    @Test func preRequestErrorStopsTheRequest() async throws {
        try await withServer { host in
            let ctx = context("""
            ### Broken
            < {%
              client.log("before");
              nope();
            %}
            GET {{host}}/echo
            """, host: host)
            let results = await RequestRunner(globals: GlobalVariableStore()).run(ctx.file.requests[0], context: ctx)
            #expect(results.count == 1)
            #expect(results[0].response == nil)
            #expect(results[0].scriptError?.line == 4)
            #expect(results[0].error?.contains("flow.http:4") == true)
            #expect(results[0].console.map(\.kind) == [.log, .error])
        }
    }

    @Test func handlerErrorKeepsTheResponse() async throws {
        try await withServer { host in
            let ctx = context("GET {{host}}/echo\n\n> {%\nresponse.body.missing.deeper\n%}", host: host)
            let results = await RequestRunner(globals: GlobalVariableStore()).run(ctx.file.requests[0], context: ctx)
            #expect(results[0].response?.statusCode == 200)
            #expect(results[0].scriptError?.line == 4)
            #expect(results[0].isSuccess == false)
        }
    }

    @Test func scriptFilesAreLoadedRelativeToTheHTTPFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("teapot-js-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try #"request.variables.set("id", ["x", "y"]);"#.write(to: dir.appendingPathComponent("pre.js"), atomically: true, encoding: .utf8)
        try "client.log(request.iteration());\n\nthrow new Error('second line')".write(to: dir.appendingPathComponent("post.js"), atomically: true, encoding: .utf8)
        try await withServer { host in
            let ctx = context("< ./pre.js\nGET {{host}}/echo?id={{id}}\n\n> ./post.js\n> ./missing.js", host: host, baseDirectory: dir)
            let results = await RequestRunner(globals: GlobalVariableStore()).run(ctx.file.requests[0], context: ctx)
            #expect(results.count == 2)
            #expect(results[1].console.first?.text == "1")
            #expect(results[1].scriptError?.source == "./post.js")
            #expect(results[1].scriptError?.line == 3)
        }
    }

    @Test func missingScriptFileIsReported() async throws {
        try await withServer { host in
            let ctx = context("< ./nope.js\nGET {{host}}/echo", host: host, baseDirectory: FileManager.default.temporaryDirectory)
            let results = await RequestRunner(globals: GlobalVariableStore()).run(ctx.file.requests[0], context: ctx)
            #expect(results[0].error?.contains("Script file not found") == true)
        }
    }

    @Test func timeoutInHandlerDoesNotStopTheLoop() async throws {
        try await withServer { host in
            let ctx = context("""
            < {% request.variables.set("i", [0, 1]) %}
            GET {{host}}/echo?i={{i}}

            > {% if (request.iteration() === 0) { while (true) {} } else { client.log("second ran") } %}
            """, host: host)
            let runner = RequestRunner(globals: GlobalVariableStore(), engine: ScriptEngine(timeout: 0.3))
            let results = await runner.run(ctx.file.requests[0], context: ctx)
            #expect(results.count == 2)
            #expect(results[0].scriptError?.isTimeout == true)
            #expect(results[1].console.map(\.text) == ["second ran"])
        }
    }

    @Test func cancellationStopsALoop() async throws {
        try await withServer { host in
            let ctx = context("""
            < {% request.variables.set("i", Array.from({length: 50}, (_, n) => n)) %}
            GET {{host}}/echo?i={{i}}
            """, host: host)
            let runner = RequestRunner(globals: GlobalVariableStore())
            let collected = Collected()
            let task = Task { await runner.run(ctx.file.requests[0], context: ctx) { await collected.add($0) } }
            while await collected.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
            task.cancel()
            let results = await task.value
            #expect(results.count < 50)
        }
    }
}

actor Collected {
    private(set) var items: [ExchangeResult] = []
    var count: Int { items.count }
    func add(_ r: ExchangeResult) { items.append(r) }
}
