import Foundation

/// A canned response of the mock server.
public struct MockResponse: Hashable, Sendable {
    public var status: Int
    /// Header fields in order (the server adds `Content-Length`).
    public var headers: [HTTPHeader]
    public var body: Data

    public init(status: Int, headers: [HTTPHeader] = [], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public var contentType: String? {
        headers.last { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value
    }

    public var bodyText: String { String(decoding: body, as: UTF8.self) }

    /// Content type from a file extension (`.json`, `.xml`, `.html`, `.txt`, …).
    public static func contentType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "json": "application/json"
        case "xml": "application/xml"
        case "html", "htm": "text/html; charset=utf-8"
        case "txt", "text", "log": "text/plain; charset=utf-8"
        case "csv": "text/csv"
        case "yaml", "yml": "application/yaml"
        case "js": "text/javascript"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "svg": "image/svg+xml"
        case "pdf": "application/pdf"
        default: "application/octet-stream"
        }
    }
}

/// A URL path template: literal segments, `{{var}}` / `{param}` wildcards and partially
/// templated segments (`tea-{{id}}`).
public struct MockPathPattern: Hashable, Sendable, CustomStringConvertible {
    public enum Segment: Hashable, Sendable {
        case literal(String)
        case wildcard
        /// A segment with literal parts around placeholders, as an anchored regular expression.
        case partial(String)
    }

    public var segments: [Segment]
    /// The path as written (for the route list).
    public var template: String

    public init(segments: [Segment], template: String) {
        self.segments = segments
        self.template = template
    }

    /// From an `.http` path (`/teas/{{id}}`) or an OpenAPI path (`/teas/{id}`).
    public init(template: String) {
        self.template = template.isEmpty ? "/" : template
        segments = template.split(separator: "/", omittingEmptySubsequences: true).map { Self.segment(String($0)) }
    }

    static func segment(_ s: String) -> Segment {
        // Placeholders: `{{name}}` (http) and `{name}` (OpenAPI).
        let pattern = #"\{\{[^}]*\}\}|\{[^}/]*\}"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return .literal(s) }
        let ns = s as NSString
        let matches = regex.matches(in: s, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return .literal(s.removingPercentEncoding ?? s) }
        if matches.count == 1, matches[0].range.location == 0, matches[0].range.length == ns.length { return .wildcard }
        var out = "^"
        var last = 0
        for m in matches {
            out += NSRegularExpression.escapedPattern(for: ns.substring(with: NSRange(location: last, length: m.range.location - last)))
            out += "[^/]+"
            last = m.range.location + m.range.length
        }
        out += NSRegularExpression.escapedPattern(for: ns.substring(from: last)) + "$"
        return .partial(out)
    }

    /// Specificity of a match (higher wins): literal segments count most, then partial ones.
    public var specificity: Int {
        segments.reduce(0) { score, s in
            switch s {
            case .literal: score + 4
            case .partial: score + 2
            case .wildcard: score + 1
            }
        }
    }

    /// Whether the decoded `path` segments match.
    public func matches(_ pathSegments: [String]) -> Bool {
        guard pathSegments.count == segments.count else { return false }
        for (segment, value) in zip(segments, pathSegments) {
            switch segment {
            case .literal(let l): if l != value { return false }
            case .wildcard: if value.isEmpty { return false }
            case .partial(let pattern):
                guard value.range(of: pattern, options: .regularExpression) != nil else { return false }
            }
        }
        return true
    }

    /// Splits a request path (`/teas/42?x=1`) into decoded segments.
    public static func segments(ofRequestPath path: String) -> [String] {
        let p = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        let noFragment = p.split(separator: "#", maxSplits: 1).first.map(String.init) ?? p
        return noFragment.split(separator: "/", omittingEmptySubsequences: true).map { String($0).removingPercentEncoding ?? String($0) }
    }

    public var description: String { template }
}

/// Where a route comes from (shown in the route list and the request log).
public enum MockSource: Hashable, Sendable {
    /// A request of an `.http` file: file path relative to the folder, request name, line.
    case http(file: String, request: String, line: Int)
    /// An operation of an OpenAPI collection.
    case openAPI(collection: String, operation: String)

    public var label: String {
        switch self {
        case .http(let file, let request, let line): "\(file):\(line) · \(request)"
        case .openAPI(let collection, let operation): "\(collection) · \(operation)"
        }
    }
}

/// One mocked endpoint.
public struct MockRoute: Hashable, Sendable, Identifiable {
    /// What the response is built from.
    public enum Body: Hashable, Sendable {
        /// A fixed response (`# @mock` inline response or a `<>` / `# @mock` response file).
        case fixed(MockResponse)
        /// An OpenAPI operation: the response is chosen per request (`Prefer: code=…, example=…`).
        case openAPI(OpenAPIOperation)
    }

    public var id: String { "\(method) \(pattern.template) \(source.label)" }
    /// Upper-case method; `*` matches any method.
    public var method: String
    public var pattern: MockPathPattern
    public var source: MockSource
    public var body: Body
    /// Shown in the route list: `200 · inline`, `200 · 2026-01-01T120000.200.json`, `OpenAPI · 3 responses`.
    public var summary: String

    public init(method: String, pattern: MockPathPattern, source: MockSource, body: Body, summary: String) {
        self.method = method.uppercased()
        self.pattern = pattern
        self.source = source
        self.body = body
        self.summary = summary
    }

    /// The fixed status, if any (for `Prefer: code=` among several `.http` routes).
    public var fixedStatus: Int? {
        if case .fixed(let r) = body { return r.status }
        return nil
    }
}
