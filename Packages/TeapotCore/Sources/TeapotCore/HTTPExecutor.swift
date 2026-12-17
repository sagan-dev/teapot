import Foundation

public struct ExecutionSettings: Hashable, Sendable {
    /// Follow 3xx redirects. A request's `# @no-redirect` tag always disables this.
    public var followRedirects: Bool
    /// Seconds; a request's `# @timeout N` tag overrides it.
    public var timeout: TimeInterval
    /// Proxy and TLS settings of the selected environment.
    public var network: NetworkConfiguration

    public init(followRedirects: Bool = true, timeout: TimeInterval = 30, network: NetworkConfiguration = .default) {
        self.followRedirects = followRedirects
        self.timeout = timeout
        self.network = network
    }
}

public struct HTTPResponseRecord: Sendable, Identifiable {
    public let id = UUID()
    public var request: PreparedRequest
    public var statusCode: Int
    /// e.g. "http/1.1", "h2" (from task metrics, when available).
    public var protocolName: String?
    public var headers: [HTTPHeader]
    public var body: Data
    /// Wall-clock time from sending the request to receiving the last byte.
    public var duration: TimeInterval
    public var finalURL: URL?
    /// Locations followed (in order) when redirects were enabled.
    public var redirects: [URL]
    public var startedAt: Date
    /// `Set-Cookie` headers of the response and of redirect hops, parsed.
    public var cookies: [SetCookieEntry] = []
    /// `name=value` pairs sent in the `Cookie` header of the final request (jar + manual).
    public var sentCookies: [String] = []
    /// DNS / connect / TLS / TTFB per hop, from URLSession task metrics.
    public var timeline: ConnectionTimeline?
    /// `text/event-stream` responses: the events received.
    public var events: [SSEEvent]?
    /// The stream was stopped by the user (the body is what arrived until then).
    public var streamStopped = false
    /// `Authorization: Digest …`: the request was repeated after a `401` challenge.
    public var digestChallenged = false

    public init(request: PreparedRequest, statusCode: Int, protocolName: String? = nil, headers: [HTTPHeader], body: Data,
                duration: TimeInterval, finalURL: URL? = nil, redirects: [URL] = [], startedAt: Date = Date()) {
        self.request = request
        self.statusCode = statusCode
        self.protocolName = protocolName
        self.headers = headers
        self.body = body
        self.duration = duration
        self.finalURL = finalURL
        self.redirects = redirects
        self.startedAt = startedAt
    }

    public var bodySize: Int { body.count }
    /// Approximate size of the status line + headers as sent on the wire (HTTP/1.1 framing).
    public var headersSize: Int {
        statusLine.utf8.count + 2 + headers.reduce(0) { $0 + $1.name.utf8.count + 2 + $1.value.utf8.count + 2 } + 2
    }
    public var totalSize: Int { bodySize + headersSize }

    public var reasonPhrase: String { HTTPStatus.reasonPhrase(statusCode) }

    public var statusLine: String {
        let proto = (protocolName.map { $0 == "h2" ? "HTTP/2" : $0 == "h3" ? "HTTP/3" : $0.uppercased() }) ?? "HTTP/1.1"
        return "\(proto) \(statusCode) \(reasonPhrase)"
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    public var contentType: String? { header("Content-Type") }

    public var isJSON: Bool {
        guard let ct = contentType?.lowercased() else { return JSONFormatter.looksLikeJSON(body) }
        return ct.contains("json") || JSONFormatter.looksLikeJSON(body)
    }

    public var isEventStream: Bool { SSEParser.isEventStream(contentType: contentType) }

    public var bodyText: String {
        String(data: body, encoding: .utf8) ?? String(decoding: body, as: UTF8.self)
    }

    /// Status line, headers, blank line and body — like a raw HTTP message.
    public var rawText: String {
        var s = statusLine + "\n"
        for h in headers { s += "\(h.name): \(h.value)\n" }
        s += "\n"
        s += bodyText
        return s
    }
}

public enum HTTPExecutionError: Error, CustomStringConvertible {
    case notHTTPResponse
    case transport(String)

    public var description: String {
        switch self {
        case .notHTTPResponse: "The server response was not HTTP"
        case .transport(let message): message
        }
    }
}

/// Stops a streaming response (SSE) or a WebSocket gracefully; what arrived is kept.
public final class StreamControl: @unchecked Sendable { // guarded by `lock`
    private let lock = NSLock()
    private var stopped = false
    private var handlers: [@Sendable () -> Void] = []
    private var senders: [@Sendable (String) -> Void] = []
    private var dataSenders: [@Sendable (Data) -> Void] = []

    public init() {}

    public var isStopped: Bool { lock.withLock { stopped } }

    public func stop() {
        let hs: [@Sendable () -> Void] = lock.withLock {
            guard !stopped else { return [] }
            stopped = true
            return handlers
        }
        hs.forEach { $0() }
    }

    /// Runs `handler` on stop (immediately when already stopped).
    public func onStop(_ handler: @escaping @Sendable () -> Void) {
        let already: Bool = lock.withLock {
            if !stopped { handlers.append(handler) }
            return stopped
        }
        if already { handler() }
    }

    /// Interactive WebSocket send box.
    public func send(_ text: String) {
        lock.withLock { senders }.forEach { $0(text) }
    }

    public func onSend(_ handler: @escaping @Sendable (String) -> Void) {
        lock.withLock { senders.append(handler) }
    }

    /// Interactive WebSocket send box: a binary frame.
    public func send(_ data: Data) {
        lock.withLock { dataSenders }.forEach { $0(data) }
    }

    public func onSendData(_ handler: @escaping @Sendable (Data) -> Void) {
        lock.withLock { dataSenders.append(handler) }
    }
}

/// Receives Server-Sent Events while a `text/event-stream` response streams in.
public struct StreamSink: Sendable {
    public var control: StreamControl
    public var onEvent: @Sendable (SSEEvent) async -> Void

    public init(control: StreamControl = StreamControl(), onEvent: @escaping @Sendable (SSEEvent) async -> Void = { _ in }) {
        self.control = control
        self.onEvent = onEvent
    }
}

/// Cookie options of one execution.
public struct CookieOptions: Sendable {
    public var jar: CookieJar?
    /// `false` for `# @no-cookie-jar`: received cookies are not saved (jar cookies are still sent).
    public var save: Bool

    public init(jar: CookieJar?, save: Bool = true) {
        self.jar = jar
        self.save = save
    }

    public static let none = CookieOptions(jar: nil)
}

/// Sends prepared requests with URLSession and records status, headers, body, timing and size.
/// URLSession's own cookie handling is off: cookies come from the `CookieJar` passed in.
public final class HTTPExecutor: @unchecked Sendable { // sessions guarded by `lock`
    /// Sent unless the request sets its own `User-Agent`.
    public static let defaultUserAgent = "418-Teapot/0.1"
    private let baseConfiguration: URLSessionConfiguration
    private let lock = NSLock()
    private var sessions: [ProxySettings: URLSession] = [:]

    /// - Parameter configuration: override for tests (e.g. `protocolClasses`).
    public init(configuration: URLSessionConfiguration = .ephemeral) {
        baseConfiguration = Self.prepare(configuration)
    }

    static func prepare(_ configuration: URLSessionConfiguration) -> URLSessionConfiguration {
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        var extra = configuration.httpAdditionalHeaders ?? [:]
        if extra["User-Agent"] == nil { extra["User-Agent"] = HTTPExecutor.defaultUserAgent }
        configuration.httpAdditionalHeaders = extra
        return configuration
    }

    /// A session configuration with `proxy` applied (also used for WebSockets).
    public static func configuration(proxy: ProxySettings) -> URLSessionConfiguration {
        let c = prepare(.ephemeral)
        if let d = proxy.connectionProxyDictionary { c.connectionProxyDictionary = d }
        return c
    }

    deinit {
        for s in sessions.values { s.invalidateAndCancel() }
    }

    private func session(for proxy: ProxySettings) -> URLSession {
        lock.withLock {
            if let s = sessions[proxy] { return s }
            // swiftlint:disable:next force_cast
            let c = baseConfiguration.copy() as! URLSessionConfiguration
            if let d = proxy.connectionProxyDictionary { c.connectionProxyDictionary = d }
            let s = URLSession(configuration: c)
            sessions[proxy] = s
            return s
        }
    }

    public func execute(_ request: PreparedRequest, settings: ExecutionSettings = .init(),
                        cookies: CookieOptions = .none, stream: StreamSink? = nil) async throws -> HTTPResponseRecord {
        guard let credentials = request.digest else {
            return try await executeOnce(request, settings: settings, cookies: cookies, stream: stream)
        }
        // HTTP Digest: an unauthenticated request first, then the answer to its challenge.
        var first = request
        first.digest = nil
        let challengeResponse = try await executeOnce(first, settings: settings, cookies: cookies, stream: nil)
        guard challengeResponse.statusCode == 401,
              let challenge = DigestChallenge.parse(challengeResponse.headers
                  .filter { $0.name.caseInsensitiveCompare("WWW-Authenticate") == .orderedSame }.map(\.value)) else {
            return challengeResponse
        }
        guard let value = DigestAuth.authorization(challenge: challenge, credentials: credentials, method: request.method,
                                                   uri: DigestAuth.requestURI(request.url), body: request.body) else {
            throw HTTPExecutionError.transport("Digest algorithm \(challenge.algorithm) is not supported (MD5, SHA-256 and their -sess variants are)")
        }
        var second = first
        second.headers.removeAll { $0.name.caseInsensitiveCompare("Authorization") == .orderedSame }
        second.headers.append(HTTPHeader(name: "Authorization", value: value))
        var record = try await executeOnce(second, settings: settings, cookies: cookies, stream: stream)
        record.digestChallenged = true
        return record
    }

    private func executeOnce(_ request: PreparedRequest, settings: ExecutionSettings,
                             cookies: CookieOptions, stream: StreamSink?) async throws -> HTTPResponseRecord {
        var urlRequest = request.urlRequest
        urlRequest.timeoutInterval = request.timeout ?? settings.timeout
        let follow = settings.followRedirects && request.followRedirects
        let manualCookie = request.headers.filter { $0.name.caseInsensitiveCompare("Cookie") == .orderedSame }.map(\.value)
        var sentCookies: [String] = []
        if let jar = cookies.jar {
            let merged = CookieHeader.merge(manual: manualCookie, jar: jar.cookies(for: request.url))
            urlRequest.setValue(nil, forHTTPHeaderField: "Cookie")
            if !merged.isEmpty { urlRequest.setValue(merged.joined(separator: "; "), forHTTPHeaderField: "Cookie") }
            sentCookies = merged
        } else {
            sentCookies = CookieHeader.merge(manual: manualCookie, jar: [])
        }
        let challenges = ChallengeHandler(configuration: settings.network)
        let delegate = TaskDelegate(followRedirects: follow, cookies: cookies, manualCookie: manualCookie,
                                    originalHost: request.url.host, challenges: challenges)
        let started = Date()
        let clock = ContinuousClock()
        let t0 = clock.now
        let session = session(for: settings.network.proxy)
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: urlRequest, delegate: delegate)
        } catch let error as URLError {
            throw HTTPExecutionError.transport(Self.describe(error, notes: challenges.tlsNotes))
        }
        guard let http = response as? HTTPURLResponse else { throw HTTPExecutionError.notHTTPResponse }
        let contentType = http.value(forHTTPHeaderField: "Content-Type")

        var buffer: [UInt8] = []
        if http.expectedContentLength > 0 { buffer.reserveCapacity(Int(min(http.expectedContentLength, 64 << 20))) }
        var events: [SSEEvent]?
        var stopped = false
        do {
            if SSEParser.isEventStream(contentType: contentType) {
                var parser = SSEParser()
                var collected: [SSEEvent] = []
                var chunk: [UInt8] = []
                let task = bytes.task
                stream?.control.onStop { task.cancel() }
                do {
                    for try await b in bytes {
                        buffer.append(b)
                        chunk.append(b)
                        if b == 0x0A || b == 0x0D {
                            for e in parser.feed(Data(chunk)) {
                                collected.append(e)
                                await stream?.onEvent(e)
                            }
                            chunk.removeAll(keepingCapacity: true)
                        }
                    }
                    for e in parser.feed(Data(chunk)) { collected.append(e); await stream?.onEvent(e) }
                } catch {
                    guard stream?.control.isStopped == true || Task.isCancelled else { throw error }
                    stopped = true
                }
                events = collected
            } else {
                for try await b in bytes { buffer.append(b) }
            }
        } catch let error as URLError {
            throw HTTPExecutionError.transport(Self.describe(error, notes: challenges.tlsNotes))
        }
        let elapsed = clock.now - t0

        let headers = http.allHeaderFields
            .compactMap { k, v -> HTTPHeader? in
                guard let name = k as? String else { return nil }
                return HTTPHeader(name: name, value: "\(v)")
            }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        var record = HTTPResponseRecord(
            request: request,
            statusCode: http.statusCode,
            protocolName: nil,
            headers: headers,
            body: Data(buffer),
            duration: seconds,
            finalURL: http.url,
            redirects: delegate.redirects,
            startedAt: started
        )
        // Cookies of the final response (redirect hops were handled by the delegate).
        let finalURL = http.url ?? request.url
        let setCookies = SetCookieParser.headerValues(headers)
        var entries = delegate.cookieEntries
        let now = Date()
        for raw in setCookies {
            let r = SetCookieParser.parse(raw, url: finalURL, now: now)
            entries.append(SetCookieEntry(id: entries.count, raw: raw, cookie: r.cookie, maxAge: r.maxAge, rejection: r.rejection, url: finalURL))
            if let c = r.cookie, cookies.save { cookies.jar?.insert(c, now: now) }
        }
        record.cookies = entries
        record.sentCookies = sentCookies
        record.events = events
        record.streamStopped = stopped
        if let metrics = await delegate.waitForMetrics() {
            record.protocolName = metrics.transactionMetrics.last?.networkProtocolName
            record.timeline = TimelineBuilder.build(metrics, chains: challenges.certificateChains, notes: challenges.tlsNotes)
        }
        cookies.jar?.save()
        return record
    }

    static func describe(_ error: URLError, notes: [String]) -> String {
        var message = error.localizedDescription
        switch error.code {
        case .serverCertificateUntrusted, .serverCertificateHasUnknownRoot, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .secureConnectionFailed:
            message += " — trust a custom CA or (only for test servers) turn off certificate verification in Network Settings"
        case .clientCertificateRequired, .clientCertificateRejected:
            message += " — configure a client certificate (SSLConfiguration) for this environment"
        default: break
        }
        if !notes.isEmpty { message += "\n" + notes.joined(separator: "\n") }
        return message
    }
}

/// `Cookie` header handling: manual `Cookie` headers win over jar cookies with the same name.
public enum CookieHeader {
    /// `a=1; b=2` → `["a=1", "b=2"]`.
    public static func pairs(_ header: String) -> [String] {
        header.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func name(_ pair: String) -> String {
        pair.split(separator: "=", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? pair
    }

    /// Manual pairs first (in order), then jar cookies whose names were not set manually.
    public static func merge(manual: [String], jar: [Cookie]) -> [String] {
        let manualPairs = manual.flatMap(pairs)
        let names = Set(manualPairs.map(name))
        return manualPairs + jar.filter { !names.contains($0.name) }.map(\.pair)
    }
}

private final class TaskDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let followRedirects: Bool
    private let cookies: CookieOptions
    private let manualCookie: [String]
    private let originalHost: String?
    private let challenges: ChallengeHandler
    private var _redirects: [URL] = []
    private var _entries: [SetCookieEntry] = []
    private var _metrics: URLSessionTaskMetrics?
    private var metricsWaiters: [CheckedContinuation<URLSessionTaskMetrics?, Never>] = []

    init(followRedirects: Bool, cookies: CookieOptions, manualCookie: [String], originalHost: String?, challenges: ChallengeHandler) {
        self.followRedirects = followRedirects
        self.cookies = cookies
        self.manualCookie = manualCookie
        self.originalHost = originalHost
        self.challenges = challenges
    }

    var redirects: [URL] { lock.withLock { _redirects } }
    var cookieEntries: [SetCookieEntry] { lock.withLock { _entries } }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard followRedirects else { return nil }
        let now = Date()
        if let from = response.url {
            let headers = response.allHeaderFields.compactMap { k, v in (k as? String).map { HTTPHeader(name: $0, value: "\(v)") } }
            for raw in SetCookieParser.headerValues(headers) {
                let r = SetCookieParser.parse(raw, url: from, now: now)
                lock.withLock {
                    _entries.append(SetCookieEntry(id: _entries.count, raw: raw, cookie: r.cookie, maxAge: r.maxAge,
                                                   rejection: r.rejection, url: from))
                }
                if let c = r.cookie, cookies.save { cookies.jar?.insert(c, now: now) }
            }
        }
        var next = request
        if let url = request.url {
            lock.withLock { _redirects.append(url) }
            // Manual cookies only go back to the same host; jar cookies are matched per hop.
            let manual = url.host == originalHost ? manualCookie : []
            let merged = CookieHeader.merge(manual: manual, jar: cookies.jar?.cookies(for: url, now: now) ?? [])
            next.setValue(merged.isEmpty ? nil : merged.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        }
        return next
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        challenges.handle(challenge)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let waiters: [CheckedContinuation<URLSessionTaskMetrics?, Never>] = lock.withLock {
            _metrics = metrics
            defer { metricsWaiters = [] }
            return metricsWaiters
        }
        waiters.forEach { $0.resume(returning: metrics) }
    }

    /// Metrics usually arrive before the body ends; waits briefly when they do not.
    func waitForMetrics(timeout: Duration = .milliseconds(300)) async -> URLSessionTaskMetrics? {
        if let m = lock.withLock({ _metrics }) { return m }
        return await withCheckedContinuation { (c: CheckedContinuation<URLSessionTaskMetrics?, Never>) in
            let ready: URLSessionTaskMetrics?? = lock.withLock {
                if let m = _metrics { return .some(m) }
                metricsWaiters.append(c)
                return .none
            }
            if case .some(let m) = ready { c.resume(returning: m); return }
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard let self else { return }
                let pending: [CheckedContinuation<URLSessionTaskMetrics?, Never>] = self.lock.withLock {
                    defer { self.metricsWaiters = [] }
                    return self.metricsWaiters
                }
                pending.forEach { $0.resume(returning: nil) }
            }
        }
    }
}

/// Standard reason phrases (RFC 9110 + common extensions).
public enum HTTPStatus {
    static let phrases: [Int: String] = [
        100: "Continue", 101: "Switching Protocols", 103: "Early Hints",
        200: "OK", 201: "Created", 202: "Accepted", 203: "Non-Authoritative Information", 204: "No Content",
        205: "Reset Content", 206: "Partial Content", 207: "Multi-Status",
        300: "Multiple Choices", 301: "Moved Permanently", 302: "Found", 303: "See Other", 304: "Not Modified",
        307: "Temporary Redirect", 308: "Permanent Redirect",
        400: "Bad Request", 401: "Unauthorized", 402: "Payment Required", 403: "Forbidden", 404: "Not Found",
        405: "Method Not Allowed", 406: "Not Acceptable", 407: "Proxy Authentication Required", 408: "Request Timeout",
        409: "Conflict", 410: "Gone", 411: "Length Required", 412: "Precondition Failed", 413: "Content Too Large",
        414: "URI Too Long", 415: "Unsupported Media Type", 416: "Range Not Satisfiable", 417: "Expectation Failed",
        418: "I'm a teapot", 421: "Misdirected Request", 422: "Unprocessable Content", 423: "Locked",
        425: "Too Early", 426: "Upgrade Required", 428: "Precondition Required", 429: "Too Many Requests",
        431: "Request Header Fields Too Large", 451: "Unavailable For Legal Reasons",
        500: "Internal Server Error", 501: "Not Implemented", 502: "Bad Gateway", 503: "Service Unavailable",
        504: "Gateway Timeout", 505: "HTTP Version Not Supported", 507: "Insufficient Storage", 511: "Network Authentication Required",
    ]

    public static func reasonPhrase(_ code: Int) -> String {
        phrases[code] ?? HTTPURLResponse.localizedString(forStatusCode: code).capitalized
    }
}
