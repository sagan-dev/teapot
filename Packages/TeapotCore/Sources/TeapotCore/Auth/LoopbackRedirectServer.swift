import Foundation
import Network

/// Receives one OAuth redirect on a loopback redirect URI (`http://localhost:3000`,
/// `http://127.0.0.1:<port>/callback`, …; RFC 8252 §7.3) with Network.framework, on the Mac,
/// iPad and iPhone alike, and answers with a short "You can return to Teapot" page.
/// One listener restricted to the loopback interface serves 127.0.0.1 and ::1 (`localhost` may
/// resolve to either) and is unreachable from the network. The port is never changed silently:
/// a busy port (another app on 127.0.0.1, ::1 or a wildcard address) is `OAuthError.portInUse`.
public final class LoopbackRedirectServer: @unchecked Sendable {
    private let listener: NWListener
    private let requestedPort: Int
    private let queue = DispatchQueue(label: "dev.sagan.teapot.loopback")
    private let path: String
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var result: Result<URL, Error>?
    private var boundPort: UInt16 = 0

    /// - Parameter redirectURL: e.g. `http://localhost:3000`; no port = any free port.
    public init(redirectURL: URL) throws {
        guard RedirectURIChoice.loopbackHost(redirectURL) != nil else {
            throw OAuthError.unsupported("Not a loopback redirect URL: \(redirectURL.absoluteString)")
        }
        path = redirectURL.path.isEmpty ? "/" : redirectURL.path
        requestedPort = redirectURL.port ?? 0
        let params = NWParameters.tcp
        // Never share a port with another app's listener.
        params.allowLocalEndpointReuse = false
        params.requiredInterfaceType = .loopback
        listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: UInt16(clamping: requestedPort)) ?? .any)
    }

    public static func isLoopback(_ url: URL) -> Bool {
        RedirectURIChoice.loopbackHost(url) != nil
    }

    /// Starts listening; returns the bound port. Throws `OAuthError.portInUse` when another app
    /// listens there.
    public func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        let wanted = requestedPort
        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            let once = Once()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: if once.fire() { cont.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let e), .waiting(let e):
                    if once.fire() {
                        listener.cancel()
                        cont.resume(throwing: Self.isPortInUse(e) ? OAuthError.portInUse(wanted) : e)
                    }
                case .cancelled: if once.fire() { cont.resume(throwing: OAuthError.cancelled) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
        lock.withLock { boundPort = port }
        return port
    }

    static func isPortInUse(_ e: NWError) -> Bool {
        if case .posix(let code) = e { return code == .EADDRINUSE }
        return false
    }

    /// Waits for the redirect (full URL with query) until `stop()`, task cancellation or `timeout`.
    public func waitForRedirect(timeout: TimeInterval = 600) async throws -> URL {
        let timer = Task { [weak self] in
            try await Task.sleep(for: .seconds(timeout))
            self?.finish(.failure(OAuthError.timedOut))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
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
        // The listener ends with the flow (code received, cancelled or timed out).
        if case .success = r { queue.asyncAfter(deadline: .now() + 1) { [listener] in listener.cancel() } }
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

    /// The redirect in an HTTP request head: a `GET` of `path` whose query carries `code` or
    /// `error` (other requests, e.g. `/favicon.ico` or a bare `/`, are not the redirect).
    public static func callback(inRequestHead head: String, path: String, port: UInt16) -> URL? {
        let parts = head.split(separator: "\r\n", maxSplits: 1).first?.split(separator: " ") ?? []
        guard parts.count >= 2, parts[0] == "GET" else { return nil }
        let target = String(parts[1])
        let targetPath = String(target.split(separator: "?", maxSplits: 1).first ?? "/")
        let normalized = { (p: String) in p.count > 1 && p.hasSuffix("/") ? String(p.dropLast()) : p }
        guard normalized(targetPath) == normalized(path),
              let url = URL(string: "http://127.0.0.1:\(port)\(target)"),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.contains(where: { $0.name == "code" || $0.name == "error" }) else { return nil }
        return url
    }

    static let page = """
        <!doctype html><meta charset=utf-8><meta name=viewport content="width=device-width"><title>418 Teapot</title>\
        <body style="font:16px -apple-system,system-ui;margin:3em 1.5em;text-align:center;color-scheme:light dark">\
        <h2>You can return to Teapot</h2><p>Sign-in finished; this page can be closed.</p>
        """

    private func handle(_ conn: NWConnection, head: String) {
        let url = Self.callback(inRequestHead: head, path: path, port: lock.withLock { boundPort })
        let body = url != nil ? Self.page : "Not found"
        let head = "HTTP/1.1 \(url != nil ? "200 OK" : "404 Not Found")\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        conn.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in conn.cancel() })
        if let url { finish(.success(url)) }
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func fire() -> Bool { lock.withLock { defer { fired = true }; return !fired } }
}
