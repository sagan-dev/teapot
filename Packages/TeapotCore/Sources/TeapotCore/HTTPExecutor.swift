import Foundation

public struct ExecutionSettings: Hashable, Sendable {
    /// Follow 3xx redirects. A request's `# @no-redirect` tag always disables this.
    public var followRedirects: Bool
    /// Seconds; a request's `# @timeout N` tag overrides it.
    public var timeout: TimeInterval

    public init(followRedirects: Bool = true, timeout: TimeInterval = 30) {
        self.followRedirects = followRedirects
        self.timeout = timeout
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

/// Sends prepared requests with URLSession and records status, headers, body, timing and size.
public final class HTTPExecutor: Sendable {
    /// Sent unless the request sets its own `User-Agent`.
    public static let defaultUserAgent = "418-Teapot/0.1"
    private let session: URLSession

    /// - Parameter configuration: override for tests (e.g. `protocolClasses`).
    public init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = true
        var extra = configuration.httpAdditionalHeaders ?? [:]
        if extra["User-Agent"] == nil { extra["User-Agent"] = HTTPExecutor.defaultUserAgent }
        configuration.httpAdditionalHeaders = extra
        session = URLSession(configuration: configuration)
    }

    deinit { session.invalidateAndCancel() }

    public func execute(_ request: PreparedRequest, settings: ExecutionSettings = .init()) async throws -> HTTPResponseRecord {
        var urlRequest = request.urlRequest
        urlRequest.timeoutInterval = request.timeout ?? settings.timeout
        let follow = settings.followRedirects && request.followRedirects
        let delegate = TaskDelegate(followRedirects: follow)
        let started = Date()
        let clock = ContinuousClock()
        let t0 = clock.now
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest, delegate: delegate)
        } catch let error as URLError {
            throw HTTPExecutionError.transport(error.localizedDescription)
        }
        let elapsed = clock.now - t0
        guard let http = response as? HTTPURLResponse else { throw HTTPExecutionError.notHTTPResponse }

        let headers = http.allHeaderFields
            .compactMap { k, v -> HTTPHeader? in
                guard let name = k as? String else { return nil }
                return HTTPHeader(name: name, value: "\(v)")
            }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return HTTPResponseRecord(
            request: request,
            statusCode: http.statusCode,
            protocolName: delegate.protocolName,
            headers: headers,
            body: data,
            duration: seconds,
            finalURL: http.url,
            redirects: delegate.redirects,
            startedAt: started
        )
    }
}

private final class TaskDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let followRedirects: Bool
    private var _redirects: [URL] = []
    private var _protocolName: String?

    init(followRedirects: Bool) { self.followRedirects = followRedirects }

    var redirects: [URL] { lock.withLock { _redirects } }
    var protocolName: String? { lock.withLock { _protocolName } }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard followRedirects else { return nil }
        if let url = request.url { lock.withLock { _redirects.append(url) } }
        return request
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let name = metrics.transactionMetrics.last?.networkProtocolName
        lock.withLock { _protocolName = name }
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
