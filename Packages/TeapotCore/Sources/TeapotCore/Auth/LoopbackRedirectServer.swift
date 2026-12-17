import Foundation
import Network

/// Receives one OAuth redirect on `http://127.0.0.1:<port>/<path>` (RFC 8252 §7.3 loopback
/// redirect) and answers with a small "you can close this window" page.
public final class LoopbackRedirectServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "dev.sagan.teapot.loopback")
    private let path: String
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var result: Result<URL, Error>?

    /// - Parameter redirectURL: e.g. `http://127.0.0.1:41800/callback`; port 0 = any free port.
    public init(redirectURL: URL) throws {
        guard Self.isLoopback(redirectURL) else {
            throw OAuthError.unsupported("Not a loopback redirect URL: \(redirectURL.absoluteString)")
        }
        path = redirectURL.path.isEmpty ? "/" : redirectURL.path
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        // No port (`http://127.0.0.1/callback`): any free port (RFC 8252 §7.3; the request then
        // names the bound port).
        let port = redirectURL.port.flatMap { NWEndpoint.Port(rawValue: UInt16($0)) } ?? .any
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        listener = try NWListener(using: params)
    }

    public static func isLoopback(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "http", let host = url.host?.lowercased() else { return false }
        return ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
    }

    /// Starts listening; returns the bound port.
    public func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            let once = Once()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: if once.fire() { cont.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let e): if once.fire() { cont.resume(throwing: e) }
                case .cancelled: if once.fire() { cont.resume(throwing: OAuthError.cancelled) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    /// Waits for the redirect (full URL with query) until `stop()` / task cancellation.
    public func waitForRedirect() async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
                lock.lock()
                if let result {
                    lock.unlock()
                    cont.resume(with: result)
                } else {
                    continuation = cont
                    lock.unlock()
                }
            }
        } onCancel: {
            self.finish(.failure(OAuthError.cancelled))
        }
    }

    public func stop() {
        finish(.failure(OAuthError.cancelled))
        listener.cancel()
    }

    private func finish(_ r: Result<URL, Error>) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = r
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(with: r)
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, complete, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                self.handle(conn, head: String(decoding: buf[..<end.lowerBound], as: UTF8.self))
            } else if complete || error != nil || buf.count > 65536 {
                conn.cancel()
            } else {
                self.receive(conn, buffer: buf)
            }
        }
    }

    private func handle(_ conn: NWConnection, head: String) {
        let parts = head.split(separator: "\r\n", maxSplits: 1).first?.split(separator: " ") ?? []
        let target = parts.count >= 2 ? String(parts[1]) : "/"
        let targetPath = String(target.split(separator: "?", maxSplits: 1).first ?? "/")
        let matches = parts.first == "GET" && targetPath == path
        let body = matches
            ? "<!doctype html><meta charset=utf-8><title>418 Teapot</title><body style=\"font:15px -apple-system;margin:3em;text-align:center\"><h2>Signed in</h2><p>You can close this window and return to 418 Teapot.</p>"
            : "Not found"
        let head = "HTTP/1.1 \(matches ? "200 OK" : "404 Not Found")\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in conn.cancel() })
        if matches, let url = URL(string: "http://127.0.0.1:\(listener.port?.rawValue ?? 0)\(target)") {
            finish(.success(url))
        }
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func fire() -> Bool { lock.withLock { defer { fired = true }; return !fired } }
}
