import Foundation
import Network

/// One request handled by the mock server (the request log).
public struct MockLogEntry: Identifiable, Sendable, Hashable {
    public let id: UUID
    public var date: Date
    public var method: String
    public var target: String
    public var status: Int
    /// The matched route (`GET /teas/{{id}}`), nil when nothing matched.
    public var route: String?
    public var source: String?
    public var note: String
    public var duration: TimeInterval

    public init(id: UUID = UUID(), date: Date, method: String, target: String, status: Int, route: String?, source: String?,
                note: String, duration: TimeInterval) {
        self.id = id
        self.date = date
        self.method = method
        self.target = target
        self.status = status
        self.route = route
        self.source = source
        self.note = note
        self.duration = duration
    }
}

public enum MockServerError: Error, CustomStringConvertible, Equatable {
    case invalidPort(Int)
    case failed(String)

    public var description: String {
        switch self {
        case .invalidPort(let p): "Port \(p) is not valid: choose 1024–65535 (or 0 for any free port)."
        case .failed(let m): m
        }
    }
}

/// A local HTTP/1.1 mock server on `127.0.0.1` (never on other interfaces), built on
/// `NWListener`. Routes can be replaced while it runs (files edited, collections reloaded).
public final class MockServer: @unchecked Sendable {
    public typealias LogHandler = @Sendable (MockLogEntry) -> Void

    private let listener: NWListener
    private let queue = DispatchQueue(label: "dev.sagan.teapot.mock")
    private let lock = NSLock()
    private var router: MockRouter
    private let onRequest: LogHandler?
    /// Largest request accepted (headers + body).
    static let maxRequestSize = 8 << 20

    public init(port: Int, routes: [MockRoute], onRequest: LogHandler? = nil) throws {
        guard port == 0 || (1024...65535).contains(port), let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw MockServerError.invalidPort(port)
        }
        router = MockRouter(routes: routes)
        self.onRequest = onRequest
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port == 0 ? .any : nwPort)
        do {
            listener = try NWListener(using: params)
        } catch {
            throw MockServerError.failed("Could not listen on 127.0.0.1:\(port): \(error.localizedDescription)")
        }
    }

    public var routes: [MockRoute] { lock.withLock { router.routes } }

    public func update(routes: [MockRoute]) {
        lock.withLock { router = MockRouter(routes: routes) }
    }

    /// Starts listening and returns the bound port.
    public func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            let once = MockOnce()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: if once.fire() { cont.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let e):
                    if once.fire() { cont.resume(throwing: MockServerError.failed("Could not listen on 127.0.0.1: \(e.localizedDescription)")) }
                case .waiting(let e):
                    // Typically "address already in use": report it instead of waiting forever.
                    if once.fire() {
                        listener.cancel()
                        cont.resume(throwing: MockServerError.failed("Could not listen on 127.0.0.1: \(e.localizedDescription)"))
                    }
                case .cancelled: if once.fire() { cont.resume(throwing: MockServerError.failed("Cancelled")) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    public func stop() {
        listener.newConnectionHandler = nil
        listener.cancel()
    }

    // MARK: Connections

    private func accept(_ conn: NWConnection) {
        // Loopback only: the listener is bound to 127.0.0.1, so remote peers cannot connect.
        conn.start(queue: queue)
        read(conn, buffer: Data(), started: Date())
    }

    private func read(_ conn: NWConnection, buffer: Data, started: Date) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, done, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            switch Self.parse(buf) {
            case .complete(let request):
                self.handle(conn, request, started: started)
            case .invalid:
                self.send(conn, MockResponse(status: 400, headers: [HTTPHeader(name: "Content-Type", value: "text/plain")], body: Data("Bad request\n".utf8)))
            case .incomplete:
                if done || error != nil || buf.count > Self.maxRequestSize {
                    conn.cancel()
                } else {
                    self.read(conn, buffer: buf, started: started)
                }
            }
        }
    }

    enum ParseResult {
        case complete(MockRequest)
        case incomplete
        case invalid
    }

    /// Parses one HTTP/1.1 request (headers + `Content-Length` body).
    static func parse(_ data: Data) -> ParseResult {
        guard let headEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return .incomplete }
        guard let head = String(data: data[data.startIndex..<headEnd.lowerBound], encoding: .utf8) else { return .invalid }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return .invalid }
        var headers: [HTTPHeader] = []
        for l in lines {
            guard let c = l.firstIndex(of: ":") else { continue }
            headers.append(HTTPHeader(name: String(l[..<c]), value: l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)))
        }
        let length = headers.last { $0.name.lowercased() == "content-length" }.flatMap { Int($0.value) } ?? 0
        let bodyStart = headEnd.upperBound
        guard data.distance(from: bodyStart, to: data.endIndex) >= length else { return .incomplete }
        let body = Data(data[bodyStart..<data.index(bodyStart, offsetBy: length)])
        return .complete(MockRequest(method: String(first[0]), target: String(first[1]), headers: headers, body: body))
    }

    private func handle(_ conn: NWConnection, _ request: MockRequest, started: Date) {
        let router = lock.withLock { self.router }
        let result = router.respond(to: request)
        send(conn, result.response, request: request)
        onRequest?(MockLogEntry(
            date: started, method: request.method, target: request.target, status: result.response.status,
            route: result.route.map { "\($0.method) \($0.pattern.template)" }, source: result.route?.source.label,
            note: result.note, duration: Date().timeIntervalSince(started)))
    }

    private func send(_ conn: NWConnection, _ response: MockResponse, request: MockRequest? = nil) {
        conn.send(content: Self.serialize(response, request: request), completion: .contentProcessed { _ in conn.cancel() })
    }

    /// The response bytes: status line, headers (plus `Content-Length`, CORS and
    /// `Connection: close`), body.
    static func serialize(_ response: MockResponse, request: MockRequest? = nil) -> Data {
        var head = "HTTP/1.1 \(response.status) \(HTTPStatus.reasonPhrase(response.status))\r\n"
        var names = Set<String>()
        for h in response.headers where h.name.lowercased() != "content-length" {
            head += "\(h.name): \(h.value)\r\n"
            names.insert(h.name.lowercased())
        }
        if !names.contains("access-control-allow-origin") {
            head += "Access-Control-Allow-Origin: \(request?.header("Origin") ?? "*")\r\n"
        }
        // HEAD keeps the length of the body it would have had (already emptied by the router).
        head += "Content-Length: \(response.body.count)\r\n"
        head += "X-Teapot-Mock: 1\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + response.body
    }
}

private final class MockOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func fire() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
}
