import Foundation

/// A request received by the mock server.
public struct MockRequest: Sendable {
    public var method: String
    /// Path with query, as sent (`/teas/42?x=1`).
    public var target: String
    public var headers: [HTTPHeader]
    public var body: Data

    public init(method: String, target: String, headers: [HTTPHeader] = [], body: Data = Data()) {
        self.method = method.uppercased()
        self.target = target
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? {
        headers.last { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// `Prefer: code=404, example=sencha` (the convention of common mock servers).
    public var preferences: [String: String] {
        var out: [String: String] = [:]
        for h in headers where h.name.caseInsensitiveCompare("Prefer") == .orderedSame {
            for part in h.value.split(whereSeparator: { $0 == "," || $0 == ";" }) {
                let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if kv.count == 2 { out[kv[0].lowercased()] = kv[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
            }
        }
        return out
    }
}

/// The answer to a mock request, with the route that produced it (nil: no route matched).
public struct MockResult: Sendable {
    public var response: MockResponse
    public var route: MockRoute?
    /// `example "sencha"`, `schema sample`, `inline`, …
    public var note: String
}

/// Matches requests against routes and builds responses.
public struct MockRouter: Sendable {
    public var routes: [MockRoute]

    public init(routes: [MockRoute]) {
        self.routes = routes
    }

    /// The best route: same method (HEAD uses GET routes), matching path, most specific
    /// pattern; among equally specific `.http` routes `Prefer: code=` picks by status.
    public func route(for request: MockRequest) -> MockRoute? {
        let segments = MockPathPattern.segments(ofRequestPath: request.target)
        let method = request.method == "HEAD" ? "GET" : request.method
        let candidates = routes.filter { ($0.method == method || $0.method == "*") && $0.pattern.matches(segments) }
        guard let best = candidates.map(\.pattern.specificity).max() else { return nil }
        let top = candidates.filter { $0.pattern.specificity == best }
        if let code = request.preferences["code"].flatMap(Int.init), let preferred = top.first(where: { $0.fixedStatus == code }) {
            return preferred
        }
        return top.first
    }

    public func respond(to request: MockRequest) -> MockResult {
        if request.method == "OPTIONS", request.header("Access-Control-Request-Method") != nil {
            return MockResult(response: MockResponse(status: 204, headers: Self.corsPreflightHeaders(request)), route: nil, note: "CORS preflight")
        }
        guard let route = route(for: request) else {
            let body = SpecValue.object([
                SpecMember("error", .string("No mock for \(request.method) \(request.target.split(separator: "?").first.map(String.init) ?? request.target)")),
                SpecMember("routes", .array(routes.prefix(50).map { .string("\($0.method) \($0.pattern.template)") })),
            ]).json(pretty: true)
            return MockResult(response: MockResponse(status: 404, headers: [HTTPHeader(name: "Content-Type", value: "application/json")],
                                                     body: Data(body.utf8)),
                              route: nil, note: "no route")
        }
        var result: MockResult
        switch route.body {
        case .fixed(let response):
            result = MockResult(response: response, route: route, note: route.summary)
        case .openAPI(let operation):
            let (response, note) = Self.openAPIResponse(operation, request: request)
            result = MockResult(response: response, route: route, note: note)
        }
        if request.method == "HEAD" { result.response.body = Data() }
        return result
    }

    static func corsPreflightHeaders(_ request: MockRequest) -> [HTTPHeader] {
        [
            HTTPHeader(name: "Access-Control-Allow-Methods", value: "GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS"),
            HTTPHeader(name: "Access-Control-Allow-Headers", value: request.header("Access-Control-Request-Headers") ?? "*"),
            HTTPHeader(name: "Access-Control-Max-Age", value: "600"),
        ]
    }

    // MARK: OpenAPI

    /// Picks the response (`Prefer: code=`, else the first 2xx, else `default`, else the
    /// first one), its media type (`Accept`, else JSON) and the body: the named example
    /// (`Prefer: example=`), the example, the first of `examples`, or a sample of the schema.
    static func openAPIResponse(_ op: OpenAPIOperation, request: MockRequest) -> (MockResponse, String) {
        let prefs = request.preferences
        let sorted = op.responses.sorted { $0.status < $1.status }
        let picked: OpenAPIResponse?
        if let code = prefs["code"], let r = op.responses.first(where: { $0.status == code }) ?? Int(code).flatMap({ op.response(for: $0) }) {
            picked = r
        } else {
            picked = sorted.first { $0.status.hasPrefix("2") } ?? op.responses.first { $0.status == "default" } ?? sorted.first
        }
        guard let picked else {
            return (MockResponse(status: 204), "OpenAPI · no responses documented")
        }
        let status = statusCode(picked.status, preferred: prefs["code"])
        let media = picked.content.isEmpty ? nil : accepted(picked.content, accept: request.header("Accept"))
        guard let media else {
            return (MockResponse(status: status), "OpenAPI · \(picked.status) without body")
        }
        let value: SpecValue
        let note: String
        let examples = media.allExamples
        if let name = prefs["example"], let ex = examples.first(where: { $0.name == name }), let v = ex.value {
            value = v
            note = "example \"\(name)\""
        } else if let v = media.example {
            value = v
            note = "example"
        } else if let ex = examples.first(where: { $0.value != nil }), let v = ex.value {
            value = v
            note = "example \"\(ex.name)\""
        } else if let schema = media.schema {
            value = SchemaSampler.sample(schema, direction: .response)
            note = "schema sample"
        } else {
            value = .null
            note = "empty"
        }
        let body: String
        if media.isJSON {
            body = value.json(pretty: true)
        } else if case .string(let s) = value {
            body = s
        } else {
            body = value.json(pretty: true)
        }
        return (MockResponse(status: status, headers: [HTTPHeader(name: "Content-Type", value: media.contentType)], body: Data(body.utf8)),
                "OpenAPI · \(picked.status) · \(note)")
    }

    static func statusCode(_ key: String, preferred: String?) -> Int {
        if let s = Int(key) { return s }
        if key.count == 3, key.uppercased().hasSuffix("XX"), let first = key.first?.wholeNumberValue { return first * 100 }
        // `default`: a preferred code that is not documented, else 200.
        return preferred.flatMap(Int.init).flatMap { (100...599).contains($0) ? $0 : nil } ?? 200
    }

    static func accepted(_ content: [OpenAPIMediaType], accept: String?) -> OpenAPIMediaType? {
        if let accept {
            for item in accept.split(separator: ",") {
                let type = MediaTypes.essence(String(item))
                if type == "*/*" || type.isEmpty { break }
                if let m = MediaTypes.bestMatch(type, in: content) { return m }
            }
        }
        return content.first(where: \.isJSON) ?? content.first
    }
}
