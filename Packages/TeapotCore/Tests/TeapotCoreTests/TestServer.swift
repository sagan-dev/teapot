import Foundation
import Network

/// Minimal in-process HTTP/1.1 server on 127.0.0.1 for execution tests (no external network).
final class TestServer: @unchecked Sendable {
    struct Request: Sendable {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
    }

    struct Response: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var body: Data = Data()
        var delay: TimeInterval = 0
        /// Headers that may repeat (e.g. several `Set-Cookie`).
        var multiHeaders: [(String, String)] = []
        /// Streamed body chunks (no Content-Length; the connection closes after the last one).
        var chunks: [Data] = []
        var chunkInterval: TimeInterval = 0.05
    }

    typealias Handler = @Sendable (Request) -> Response

    private let listener: NWListener
    private let queue = DispatchQueue(label: "test-server")
    private let handler: Handler

    init(handler: @escaping Handler) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        self.handler = handler
    }

    /// Starts listening and returns the bound port.
    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            let once = OnceFlag()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    if once.fire() { cont.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let error):
                    if once.fire() { cont.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let request = Self.parse(buf) {
                self.respond(conn, to: request)
            } else if isComplete || error != nil {
                conn.cancel()
            } else {
                self.receive(conn, buffer: buf)
            }
        }
    }

    private func respond(_ conn: NWConnection, to request: Request) {
        let response = handler(request)
        var head = "HTTP/1.1 \(response.status) \(HTTPURLResponse.localizedString(forStatusCode: response.status))\r\n"
        var headers = response.headers
        if response.chunks.isEmpty { headers["Content-Length"] = String(response.body.count) }
        headers["Connection"] = "close"
        for (k, v) in headers.sorted(by: { $0.key < $1.key }) { head += "\(k): \(v)\r\n" }
        for (k, v) in response.multiHeaders { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        if !response.chunks.isEmpty {
            conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
            for (i, chunk) in response.chunks.enumerated() {
                let last = i == response.chunks.count - 1
                queue.asyncAfter(deadline: .now() + response.chunkInterval * Double(i + 1)) {
                    conn.send(content: chunk, completion: .contentProcessed { _ in if last { conn.cancel() } })
                }
            }
            return
        }
        let out = Data(head.utf8) + response.body
        queue.asyncAfter(deadline: .now() + response.delay) {
            conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
        }
    }

    /// Returns a request once headers and the full Content-Length body have arrived.
    static func parse(_ data: Data) -> Request? {
        let sep = Data("\r\n\r\n".utf8)
        guard let headEnd = data.range(of: sep) else { return nil }
        guard let head = String(data: data[..<headEnd.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = data[headEnd.upperBound...]
        guard body.count >= length else { return nil }
        return Request(method: String(requestLine[0]), path: String(requestLine[1]), headers: headers, body: Data(body.prefix(length)))
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func fire() -> Bool { lock.withLock { defer { fired = true }; return !fired } }
}
