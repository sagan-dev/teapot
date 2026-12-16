import Foundation
import Testing
@testable import TeapotCore
import TeapotGraphQLDemo

/// End-to-end: `.http` GRAPHQL requests run by `RequestRunner` against the in-process Tea Shop
/// server (HTTP + WebSocket on 127.0.0.1, no external network).
@Suite("GraphQL against the local Tea Shop server", .serialized)
struct GraphQLServerTests {
    final class Messages: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [GQLStreamMessage] = []
        func add(_ m: GQLStreamMessage) { lock.withLock { items.append(m) } }
        var all: [GQLStreamMessage] { lock.withLock { items } }
    }

    func withServer<T>(_ options: GraphQLDemoServer.Options = .init(eventInterval: 0.05),
                       _ body: (GraphQLDemoServer, String) async throws -> T) async throws -> T {
        let server = try GraphQLDemoServer.teaShop(samples: GraphQLSamples.directory, options: options)
        let port = try await server.start()
        defer { server.stop() }
        return try await body(server, "127.0.0.1:\(port)")
    }

    func run(_ text: String, host: String, operations: [Int: String] = [:], control: GQLSubscriptionControl? = nil,
             messages: Messages? = nil, base: URL? = nil) async -> ExchangeResult {
        let file = HTTPFileParser().parse(text)
        var context = RunContext(file: file, baseDirectory: base, environment: ["host": host], settings: ExecutionSettings(timeout: 10))
        context.graphQLOperations = operations
        context.subscriptionControl = control
        if let messages { context.onStreamMessage = { messages.add($0) } }
        let runner = RequestRunner(globals: GlobalVariableStore())
        return await runner.run(file.requests[0], context: context).first!
    }

    @Test func queryWithPartialDataAndErrorLocations() async throws {
        try await withServer { _, host in
            let r = await run("""
            ### Order with note
            GRAPHQL http://{{host}}/graphql

            query Order($id: ID!) {
              order(id: $id) {
                id
                note
                totalCents
              }
            }

            { "id": "o-1" }
            """, host: host)
            #expect(r.error == nil)
            #expect(r.response?.statusCode == 200)
            let g = try #require(r.graphQL?.first)
            #expect(g.isPartial)
            #expect(r.isSuccess)
            #expect(g.data?["order"]?["totalCents"] == .int(7100))
            #expect(g.errors.first?.pathText == "order.note")
            #expect(g.errors.first?.code == "FORBIDDEN")
            // Location → line 7 of the .http file (`note`).
            let loc = try #require(g.errors.first?.locations.first)
            #expect(r.prepared?.graphQL?.locationMapper.map(loc) == .httpFile(line: 7, column: 5))
        }
    }

    @Test func validationErrorsAreRequestErrors() async throws {
        try await withServer { _, host in
            let r = await run("GRAPHQL http://{{host}}/graphql\n\n{ teas { nme } }", host: host)
            let g = try #require(r.graphQL?.first)
            #expect(g.isRequestError)
            #expect(!r.isSuccess)
            #expect(g.errors.first?.message == #"Cannot query field "nme" on type "Tea". Did you mean "name"?"#)
            #expect(g.errors.first?.locations == [GQLLocation(line: 1, column: 10)])
        }
    }

    @Test func nullPropagationToNullableParent() throws {
        // A resolver returning null for a non-null field nulls the nearest nullable parent.
        let schema = GQLSchemaBuilder.build(sdl: "type Query { tea: Tea }\ntype Tea { name: String! id: ID! }").schema
        let exec = GQLExecutor(schema: schema, rootValue: .object([SpecMember("tea", .object([SpecMember("id", .string("1"))]))]))
        let result = exec.execute(query: "{ tea { id name } }")
        #expect(result.json(pretty: false) == #"{"errors":[{"message":"Cannot return null for non-nullable field Tea.name.","locations":[{"line":1,"column":12}],"path":["tea","name"]}],"data":{"tea":null}}"#)
    }

    @Test func mutationsAndInputValidation() async throws {
        try await withServer { _, host in
            let ok = await run("""
            GRAPHQL http://{{host}}/graphql

            mutation Place($input: PlaceOrderInput!) { placeOrder(input: $input) { id status totalCents items { tea { name } grams } } }

            { "input": { "items": [{ "teaId": "t-2", "grams": 250 }] } }
            """, host: host)
            let data = try #require(ok.graphQL?.first?.data)
            #expect(data["placeOrder"]?["status"]?.string == "PLACED")
            #expect(data["placeOrder"]?["totalCents"] == .int(3000))
            let bad = await run("""
            GRAPHQL http://{{host}}/graphql

            mutation Place($input: PlaceOrderInput!) { placeOrder(input: $input) { id } }

            { "input": { "items": [{ "teaId": "nope" }] } }
            """, host: host)
            #expect(bad.graphQL?.first?.errors.first?.message == #"Unknown tea "nope"."#)
            #expect(bad.graphQL?.first?.errors.first?.code == "BAD_USER_INPUT")
        }
    }

    @Test func operationPickerChoosesWhatIsSent() async throws {
        try await withServer { server, host in
            let text = """
            GRAPHQL http://{{host}}/graphql

            query Teas { teas(first: 1) { name } }
            query Search { search(text: "kettle") { __typename ... on Accessory { name } } }
            """
            let r = await run(text, host: host, operations: [0: "Search"])
            let results = r.graphQL?.first?.data?["search"]?.array ?? []
            #expect(results.compactMap { $0["name"]?.string } == ["Cast Iron Kettle"])
            #expect(results.compactMap { $0["__typename"]?.string } == ["Tea", "Accessory"])
            #expect(server.receivedBodies.last?["operationName"]?.string == "Search")
        }
    }

    @Test func automaticPersistedQueries() async throws {
        try await withServer { server, host in
            let text = "# @apq\nGRAPHQL http://{{host}}/graphql\n\nquery Kinds { teas { kind } }"
            let first = await run(text, host: host)
            #expect(first.graphQL?.first?.data?["teas"]?.array?.count == 6)
            #expect(first.console.contains { $0.text.contains("retrying with the full query") })
            let shape = server.receivedBodies
            #expect(shape.count == 2)
            #expect(shape[0]["query"] == nil && shape[0]["extensions"] != nil)
            #expect(shape[1]["query"] != nil && shape[1]["extensions"] != nil)
            let second = await run(text, host: host)
            #expect(second.graphQL?.first?.errors.isEmpty == true)
            #expect(second.console.contains { $0.text.contains("persisted query hit") })
            #expect(server.receivedBodies.count == 3)
            #expect(server.receivedBodies[2]["query"] == nil)
        }
    }

    @Test func batches() async throws {
        try await withServer { _, host in
            let r = await run("""
            # @batch
            GRAPHQL http://{{host}}/graphql

            query One { tea(by: { id: "t-1" }) { name } }
            query Two($id: ID!) { order(id: $id) { status } }

            { "id": "o-1" }
            """, host: host)
            #expect(r.graphQL?.count == 2)
            #expect(r.graphQL?[0].data?["tea"]?["name"]?.string == "Morning Mist Sencha")
            #expect(r.graphQL?[1].data?["order"]?["status"]?.string == "PLACED")
        }
    }

    @Test func introspectionOfTheServer() async throws {
        try await withServer { _, host in
            let r = await run("GRAPHQL http://{{host}}/graphql\n\n" + GQLSchemaBuilder.introspectionQuery(oneOf: true), host: host)
            let data = try #require(r.graphQL?.first?.data)
            let schema = try GQLSchemaBuilder.build(introspection: data)
            #expect(schema["TeaLookup"]?.isOneOf == true)
            #expect(schema.directives["cacheControl"] != nil)
            let stripped = GQLSchemaBuilder.printSDL(GraphQLSamples.teaShop).replacingOccurrences(of: " @cacheControl(maxAge: 60)", with: "")
            #expect(GQLSchemaBuilder.printSDL(schema) == stripped)
        }
    }

    @Test func schemaFetcherIntrospectsOrReadsSubgraphSDL() async throws {
        try await withServer { _, host in
            let fetcher = GQLSchemaFetcher()
            let shop = try await fetcher.fetch(endpoint: URL(string: "ws://\(host)/graphql")!, headers: [])
            #expect(!shop.isSubgraph)
            #expect(shop.note == "introspection")
            #expect(shop.schema["Order"]?.field("note") != nil)
            let reviews = try await fetcher.fetch(endpoint: URL(string: "http://\(host)/subgraphs/reviews")!, headers: [])
            #expect(reviews.isSubgraph)
            #expect(reviews.sdl.contains("@interfaceObject"))
            #expect(GQLFederation.entityInfo(reviews.schema).map(\.typeName) == ["Tea", "Review", "Customer", "Media"])

            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("gql-cache-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = try GQLSchemaStore.write(sdl: shop.sdl, endpoint: URL(string: "http://\(host)/graphql")!, folder: folder, note: shop.note)
            #expect(url.path.hasSuffix(".teapot/graphql/\(host.replacingOccurrences(of: ":", with: "-")).graphql"))
            let loaded = try GQLSchemaStore.load(files: [url])
            #expect(loaded.diagnostics.isEmpty)
            #expect(loaded.schema.subscriptionType == "Subscription")
        }
    }

    @Test func sampleFileRunsAndHasNoDiagnostics() async throws {
        let samples = GraphQLSamples.directory.deletingLastPathComponent()
        let original = try String(contentsOf: samples.appendingPathComponent("graphql.http"), encoding: .utf8)
        try await withServer { _, host in
            let text = original.replacingOccurrences(of: "127.0.0.1:4000", with: host)
            let file = HTTPFileParser().parse(text)
            #expect(file.diagnostics.isEmpty)
            let schemas: [String: GQLSchema] = [
                "/graphql": GraphQLSamples.teaShop,
                "/subgraphs/reviews": GQLSchemaBuilder.build(sdl: [GraphQLSamples.text("reviews.subgraph.graphqls")], federation: true).schema,
                "/subgraphs/catalog": GQLSchemaBuilder.build(sdl: [GraphQLSamples.text("catalog.subgraph.graphqls")], federation: true).schema,
            ]
            let runner = RequestRunner(globals: GlobalVariableStore())
            var ran = 0
            for request in file.requests where !request.url.contains("countries.trevorblades.com") {
                let path = schemas.keys.first { request.url.hasSuffix($0) }
                var queryFile: String?
                if let f = GQLRequestParts.split(request.body).queryFile {
                    queryFile = try String(contentsOf: samples.appendingPathComponent(f), encoding: .utf8)
                }
                let analysis = GQLRequestAnalysis.analyze(request, fileText: text, schema: path.flatMap { schemas[$0] }, queryFileText: queryFile)
                let messages = analysis?.diagnostics.map(\.message) ?? ["no analysis"]
                #expect(messages.isEmpty, "\(request.displayName): \(messages)")
                let context = RunContext(file: file, baseDirectory: samples, settings: ExecutionSettings(timeout: 10))
                let result = await runner.run(request, context: context).first!
                let problem = [request.displayName, result.error, result.stream?.error].compactMap { $0 }.joined(separator: ": ")
                let ok = result.isSuccess || request.displayName.hasPrefix("Partial")
                #expect(ok, "\(problem)")
                let testsPassed = result.tests.allSatisfy { $0.passed }
                #expect(testsPassed)
                ran += 1
            }
            #expect(ran == 11)
        }
    }

    // MARK: Subscriptions

    @Test func subscriptionOverGraphQLTransportWS() async throws {
        try await withServer { server, host in
            let messages = Messages()
            let r = await run("""
            GRAPHQL ws://{{host}}/graphql
            Authorization: Bearer demo-token

            subscription Watch($id: ID!) { orderStatusChanged(orderId: $id) { id status } }

            { "id": "o-1" }
            """, host: host, messages: messages)
            let log = try #require(r.stream)
            #expect(log.error == nil, "\(log.messages.map(\.text))")
            #expect(log.wsProtocol == .transportWS)
            #expect(log.results.compactMap { $0.data?["orderStatusChanged"]?["status"]?.string } == ["PLACED", "BREWING", "READY", "DELIVERED"])
            let types = log.messages.filter { $0.direction != .info }.map { "\($0.direction.rawValue):\($0.type)" }
            #expect(types == ["sent:connection_init", "received:connection_ack", "sent:subscribe",
                              "received:next", "received:next", "received:next", "received:next", "received:complete"])
            #expect(messages.all.count == log.messages.count)
            #expect(r.isSuccess)
            // Headers become the connection_init payload.
            #expect(server.connectionPayloads.first?["Authorization"]?.string == "Bearer demo-token")
        }
    }

    @Test func legacySubscriptionsTransportWS() async throws {
        try await withServer { _, host in
            let r = await run("""
            # @ws-protocol graphql-ws
            GRAPHQL ws://{{host}}/graphql

            subscription { orderStatusChanged(orderId: "o-1") { status } }
            """, host: host)
            let log = try #require(r.stream)
            #expect(log.wsProtocol == .legacy)
            #expect(log.results.count == 4)
            let sent = log.messages.filter { $0.direction == .sent }.map(\.type)
            #expect(sent == ["connection_init", "start", "connection_terminate"])
        }
    }

    @Test func stopSendsComplete() async throws {
        try await withServer(.init(eventInterval: 0.3)) { _, host in
            let control = GQLSubscriptionControl()
            let messages = Messages()
            let task = Task {
                await run("GRAPHQL ws://{{host}}/graphql\n\nsubscription { orderStatusChanged(orderId: \"o-1\") { status } }",
                          host: host, control: control, messages: messages)
            }
            for _ in 0..<100 where !messages.all.contains(where: { $0.type == "next" }) { try await Task.sleep(for: .milliseconds(20)) }
            control.stop()
            let r = await task.value
            let log = try #require(r.stream)
            #expect(log.stoppedByUser)
            #expect(log.results.count < 4)
            #expect(log.messages.contains { $0.direction == .info && $0.type == "stopped" })
        }
    }

    @Test func subscriptionErrorsAndRejectedConnections() async throws {
        try await withServer { _, host in
            let invalid = await run("GRAPHQL ws://{{host}}/graphql\n\nsubscription { orderStatusChanged { status } }", host: host)
            #expect(invalid.stream?.error?.contains("argument \"orderId\"") == true)
            #expect(invalid.stream?.messages.contains { $0.type == "error" } == true)
            #expect(!invalid.isSuccess)
        }
        try await withServer(.init(eventInterval: 0.05, requiredAuthorization: "Bearer right")) { _, host in
            let r = await run("GRAPHQL ws://{{host}}/graphql\nAuthorization: Bearer wrong\n\nsubscription { orderStatusChanged(orderId: \"o-1\") { status } }", host: host)
            #expect(r.stream?.closeCode == 4403)
            #expect(r.stream?.error != nil)
        }
    }

    @Test func protocolStateMachine() throws {
        var s = GQLWSSession(protocol: .transportWS, subscribePayload: .object([SpecMember("query", .string("subscription { a }"))]),
                             initPayload: .object([SpecMember("token", .string("x"))]))
        #expect(s.start().first?.json(pretty: false) == #"{"type":"connection_init","payload":{"token":"x"}}"#)
        #expect(s.stop().isEmpty) // not acknowledged yet → nothing to complete
        s = GQLWSSession(protocol: .transportWS, subscribePayload: .object([]), initPayload: nil)
        let ack = s.receive(#"{"type":"connection_ack"}"#)
        #expect(ack.send.first?.json(pretty: false) == #"{"id":"1","type":"subscribe","payload":{}}"#)
        #expect(s.receive(#"{"type":"ping","payload":{"t":1}}"#).send.first?.json(pretty: false) == #"{"type":"pong","payload":{"t":1}}"#)
        #expect(s.receive(#"{"id":"1","type":"next","payload":{"data":{"a":1}}}"#).result?.data?["a"] == .int(1))
        #expect(s.receive(#"{"id":"2","type":"next","payload":{"data":{}}}"#).problem != nil)
        #expect(s.receive("not json").problem == "Not a protocol message")
        #expect(s.stop().first?.json(pretty: false) == #"{"id":"1","type":"complete"}"#)
        #expect(s.finished)

        var e = GQLWSSession(protocol: .transportWS, subscribePayload: .object([]), initPayload: nil)
        _ = e.receive(#"{"type":"connection_ack"}"#)
        let err = e.receive(#"{"id":"1","type":"error","payload":[{"message":"boom","path":["a"]}]}"#)
        #expect(err.finished && err.errors.first?.message == "boom")

        #expect(GQLWSSession.connectionPayload(from: [HTTPHeader(name: "Authorization", value: "Bearer t"), HTTPHeader(name: "Content-Type", value: "x")])
            == .object([SpecMember("Authorization", .string("Bearer t"))]))
    }
}
