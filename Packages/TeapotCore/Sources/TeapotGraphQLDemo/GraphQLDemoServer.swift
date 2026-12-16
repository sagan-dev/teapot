import CryptoKit
import Foundation
import Network
import TeapotCore

/// A local GraphQL server for demos and tests: GraphQL over HTTP (POST, batches, APQ) and
/// subscriptions over WebSocket (graphql-transport-ws and the legacy graphql-ws protocol),
/// implemented directly on `NWListener` (RFC 6455 framing by hand, no dependencies).
///
/// Endpoints: `/graphql` (Tea Shop), `/subgraphs/catalog`, `/subgraphs/reviews`.
public final class GraphQLDemoServer: @unchecked Sendable {
    public struct Endpoint: Sendable {
        public var handler: GQLHTTPHandler
        /// Root values for a subscription operation: one per event.
        public var events: @Sendable (_ field: String, _ arguments: SpecValue) -> [SpecValue]
    }

    public struct Options: Sendable {
        /// Delay between subscription events.
        public var eventInterval: TimeInterval = 0.6
        /// When set, `connection_init` must carry `{"Authorization": value}` (else close 4403).
        public var requiredAuthorization: String?
        public init(eventInterval: TimeInterval = 0.6, requiredAuthorization: String? = nil) {
            self.eventInterval = eventInterval
            self.requiredAuthorization = requiredAuthorization
        }
    }

    public let endpoints: [String: Endpoint]
    public var options: Options
    private let listener: NWListener
    private let queue = DispatchQueue(label: "graphql-demo-server")
    private let lock = NSLock()
    private var _connectionPayloads: [SpecValue] = []
    private var _requests: [SpecValue] = []

    /// `connection_init` payloads received (tests check auth forwarding).
    public var connectionPayloads: [SpecValue] { lock.withLock { _connectionPayloads } }
    /// Raw HTTP request bodies received (tests check the request shape).
    public var receivedBodies: [SpecValue] { lock.withLock { _requests } }

    public init(endpoints: [String: Endpoint], port: UInt16 = 0, options: Options = Options()) throws {
        self.endpoints = endpoints
        self.options = options
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port == 0 ? .any : NWEndpoint.Port(rawValue: port)!)
        listener = try NWListener(using: params)
    }

    /// The Tea Shop server built from the sample schemas in `directory` (`samples/graphql`).
    public static func teaShop(samples directory: URL, port: UInt16 = 0, options: Options = Options()) throws -> GraphQLDemoServer {
        let data = TeaShopData()
        func load(_ name: String) throws -> String { try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8) }
        let shopSDL = try load("teashop.graphqls")
        let catalogSDL = try load("catalog.subgraph.graphqls")
        let reviewsSDL = try load("reviews.subgraph.graphqls")
        let shop = GQLSchemaBuilder.build(sdl: shopSDL).schema
        let catalog = GQLSchemaBuilder.build(sdl: catalogSDL).schema
        let reviews = GQLSchemaBuilder.build(sdl: reviewsSDL).schema
        let none: @Sendable (String, SpecValue) -> [SpecValue] = { _, _ in [] }
        return try GraphQLDemoServer(endpoints: [
            "/graphql": Endpoint(
                handler: GQLHTTPHandler(executor: GQLExecutor(schema: shop, resolver: data.teaShopResolver())),
                events: { field, args in
                    field == "orderStatusChanged" ? data.statusEvents(orderID: args["orderId"]?.string ?? "") : []
                }),
            "/subgraphs/catalog": Endpoint(handler: GQLHTTPHandler(executor: GQLExecutor(schema: catalog, resolver: data.catalogResolver(sdl: catalogSDL))), events: none),
            "/subgraphs/reviews": Endpoint(handler: GQLHTTPHandler(executor: GQLExecutor(schema: reviews, resolver: data.reviewsResolver(sdl: reviewsSDL))), events: none),
        ], port: port, options: options)
    }

    /// Starts listening and returns the bound port.
    public func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            let once = Once()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: if once.fire() { cont.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let e): if once.fire() { cont.resume(throwing: e) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    public func stop() { listener.cancel() }

    // MARK: HTTP

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        readRequest(conn, buffer: Data())
    }

    private struct HTTPRequest {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
        var rest: Data
    }

    private func readRequest(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let req = Self.parseHTTP(buf) {
                self.route(conn, req)
            } else if done || error != nil {
                conn.cancel()
            } else {
                self.readRequest(conn, buffer: buf)
            }
        }
    }

    private static func parseHTTP(_ data: Data) -> HTTPRequest? {
        guard let headEnd = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[data.startIndex..<headEnd.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for l in lines {
            guard let c = l.firstIndex(of: ":") else { continue }
            headers[l[..<c].lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headEnd.upperBound
        guard data.count - (bodyStart - data.startIndex) >= length else { return nil }
        let body = data[bodyStart..<(bodyStart + length)]
        return HTTPRequest(method: String(first[0]), path: String(first[1]), headers: headers, body: Data(body),
                           rest: Data(data[(bodyStart + length)...]))
    }

    private func respond(_ conn: NWConnection, status: Int, contentType: String = "application/json", body: Data) {
        let reason = HTTPURLResponse.localizedString(forStatusCode: status).capitalized
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func route(_ conn: NWConnection, _ req: HTTPRequest) {
        let path = String(req.path.split(separator: "?").first ?? "")
        if req.headers["upgrade"]?.lowercased() == "websocket" {
            guard let endpoint = endpoints[path] else { return respond(conn, status: 404, body: Data()) }
            upgrade(conn, req, endpoint: endpoint)
            return
        }
        guard let endpoint = endpoints[path] else {
            let list = endpoints.keys.sorted().joined(separator: "\n")
            return respond(conn, status: path == "/" ? 200 : 404, contentType: "text/plain", body: Data("Tea Shop GraphQL demo\n\(list)\n".utf8))
        }
        guard req.method == "POST" else {
            return respond(conn, status: 405, body: Data(#"{"errors":[{"message":"Use POST"}]}"#.utf8))
        }
        if let v = try? SpecValue.parseJSON(String(decoding: req.body, as: UTF8.self)) { lock.withLock { _requests.append(v) } }
        let (status, body) = endpoint.handler.handle(req.body)
        respond(conn, status: status, body: body)
    }

    // MARK: WebSocket

    private func upgrade(_ conn: NWConnection, _ req: HTTPRequest, endpoint: Endpoint) {
        guard let key = req.headers["sec-websocket-key"] else { return respond(conn, status: 400, body: Data()) }
        let offered = (req.headers["sec-websocket-protocol"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let chosen = offered.first { $0 == GQLWSProtocol.transportWS.rawValue } ?? offered.first { $0 == GQLWSProtocol.legacy.rawValue }
        guard let chosen, let proto = GQLWSProtocol(rawValue: chosen) else {
            return respond(conn, status: 400, contentType: "text/plain", body: Data("Unsupported WebSocket sub-protocol".utf8))
        }
        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        let head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(accept)\r\nSec-WebSocket-Protocol: \(chosen)\r\n\r\n"
        let socket = WSConnection(conn: conn, queue: queue, proto: proto, endpoint: endpoint, server: self)
        conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in socket.readFrames(req.rest) })
    }

    fileprivate func recordConnectionPayload(_ v: SpecValue) { lock.withLock { _connectionPayloads.append(v) } }
}

/// One WebSocket connection speaking a GraphQL subscription protocol.
private final class WSConnection: @unchecked Sendable {
    let conn: NWConnection
    let queue: DispatchQueue
    let proto: GQLWSProtocol
    let endpoint: GraphQLDemoServer.Endpoint
    weak var server: GraphQLDemoServer?
    var acknowledged = false
    var cancelled = Set<String>()
    var closed = false

    init(conn: NWConnection, queue: DispatchQueue, proto: GQLWSProtocol, endpoint: GraphQLDemoServer.Endpoint, server: GraphQLDemoServer) {
        self.conn = conn
        self.queue = queue
        self.proto = proto
        self.endpoint = endpoint
        self.server = server
    }

    func readFrames(_ buffer: Data) {
        var buf = buffer
        while let (opcode, payload, used) = Self.parseFrame(buf) {
            buf = Data(buf.dropFirst(used))
            switch opcode {
            case 0x1: handle(String(decoding: payload, as: UTF8.self))
            case 0x8: close(1000, ""); return
            case 0x9: sendFrame(opcode: 0xA, payload: payload)
            default: break
            }
        }
        guard !closed else { return }
        let pending = buf
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [self] data, _, done, error in
            var next = pending
            if let data { next.append(data) }
            if done || error != nil { closed = true; conn.cancel(); return }
            readFrames(next)
        }
    }

    static func parseFrame(_ d: Data) -> (UInt8, Data, Int)? {
        let b = [UInt8](d.prefix(14))
        guard b.count >= 2 else { return nil }
        let opcode = b[0] & 0x0F
        let masked = b[1] & 0x80 != 0
        var len = Int(b[1] & 0x7F)
        var offset = 2
        if len == 126 {
            guard b.count >= 4 else { return nil }
            len = Int(b[2]) << 8 | Int(b[3])
            offset = 4
        } else if len == 127 {
            guard b.count >= 10 else { return nil }
            len = (2..<10).reduce(0) { $0 << 8 | Int(b[$1]) }
            offset = 10
        }
        let maskLen = masked ? 4 : 0
        guard d.count >= offset + maskLen + len else { return nil }
        let bytes = [UInt8](d)
        var payload = [UInt8](bytes[(offset + maskLen)..<(offset + maskLen + len)])
        if masked {
            let key = Array(bytes[offset..<(offset + 4)])
            for i in payload.indices { payload[i] ^= key[i % 4] }
        }
        return (opcode, Data(payload), offset + maskLen + len)
    }

    func sendFrame(opcode: UInt8, payload: Data) {
        guard !closed else { return }
        var frame = Data([0x80 | opcode])
        if payload.count < 126 {
            frame.append(UInt8(payload.count))
        } else if payload.count < 65536 {
            frame.append(126)
            frame.append(UInt8(payload.count >> 8))
            frame.append(UInt8(payload.count & 0xFF))
        } else {
            frame.append(127)
            for i in (0..<8).reversed() { frame.append(UInt8((payload.count >> (8 * i)) & 0xFF)) }
        }
        frame.append(payload)
        conn.send(content: frame, completion: .contentProcessed { _ in })
    }

    func send(_ value: SpecValue) { sendFrame(opcode: 0x1, payload: Data(value.json(pretty: false).utf8)) }

    func message(_ type: String, id: String? = nil, payload: SpecValue? = nil) -> SpecValue {
        var m: [SpecMember] = []
        if let id { m.append(SpecMember("id", .string(id))) }
        m.append(SpecMember("type", .string(type)))
        if let payload { m.append(SpecMember("payload", payload)) }
        return .object(m)
    }

    func close(_ code: UInt16, _ reason: String) {
        guard !closed else { return }
        var payload = Data([UInt8(code >> 8), UInt8(code & 0xFF)])
        payload.append(Data(reason.utf8))
        sendFrame(opcode: 0x8, payload: payload)
        closed = true
        queue.asyncAfter(deadline: .now() + 0.2) { [conn] in conn.cancel() }
    }

    func handle(_ text: String) {
        guard let msg = try? SpecValue.parseJSON(text), let type = msg["type"]?.string else {
            close(4400, "Invalid message received")
            return
        }
        let id = msg["id"]?.string
        switch type {
        case "connection_init":
            let payload = msg["payload"] ?? .null
            server?.recordConnectionPayload(payload)
            if let required = server?.options.requiredAuthorization, payload["Authorization"]?.string != required {
                close(4403, "Forbidden")
                return
            }
            acknowledged = true
            send(message("connection_ack"))
            if proto == .legacy { send(message("ka")) }
        case "ping":
            send(message("pong"))
        case "pong", "connection_terminate":
            if type == "connection_terminate" { close(1000, "") }
        case "subscribe", "start":
            guard acknowledged else { close(4401, "Unauthorized"); return }
            guard let id, let payload = msg["payload"] else { close(4400, "Invalid message received"); return }
            runSubscription(id: id, payload: payload)
        case "complete", "stop":
            if let id { cancelled.insert(id) }
        default:
            close(4400, "Invalid message received")
        }
    }

    private func runSubscription(id: String, payload: SpecValue) {
        let executor = endpoint.handler.executor
        let query = payload["query"]?.string ?? ""
        let opName = payload["operationName"]?.string
        let variables = payload["variables"]
        // Validate first (and find the root field) by executing once without events.
        let parsed = GQLParser.parse(query)
        let op = parsed.document.operation(named: opName)
        let probe = executor.execute(query: query, operationName: opName, variables: variables)
        if probe["data"] == nil || op == nil {
            let errors = probe["errors"] ?? .array([])
            send(message("error", id: id, payload: proto == .transportWS ? errors : (errors.array?.first ?? errors)))
            return
        }
        guard case .field(let root)? = op?.selectionSet.selections.first else { return }
        var args: [SpecMember] = []
        for a in root.arguments {
            let v = executor.literal(a.value, variables: Dictionary((variables?.members ?? []).map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a }))
            args.append(SpecMember(a.name.value, v))
        }
        let events = endpoint.events(root.name.value, .object(args))
        let interval = server?.options.eventInterval ?? 0.5
        let nextType = proto == .transportWS ? "next" : "data"
        for (i, event) in events.enumerated() {
            queue.asyncAfter(deadline: .now() + interval * Double(i + 1)) { [self] in
                guard !cancelled.contains(id), !closed else { return }
                let result = executor.execute(query: query, operationName: opName, variables: variables,
                                              rootValue: .object([SpecMember(root.name.value, event)]))
                send(message(nextType, id: id, payload: result))
                if i == events.count - 1 { send(message("complete", id: id)) }
            }
        }
        if events.isEmpty { send(message("complete", id: id)) }
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func fire() -> Bool { lock.withLock { defer { fired = true }; return !fired } }
}
