import Foundation

/// A parsed OpenAPI 3.0 / 3.1 document with every `$ref` resolved and `allOf` merged.
public struct OpenAPIDocument: Sendable {
    /// `3.0.3`, `3.1.0`, …
    public var openAPIVersion: String
    public var title: String
    public var version: String
    public var description: String?
    public var servers: [OpenAPIServer]
    public var tags: [OpenAPITag]
    public var operations: [OpenAPIOperation]
    public var securitySchemes: [OpenAPISecurityScheme]
    /// Top-level `security` (alternatives; an empty list means no auth).
    public var security: [SecurityRequirement]
    /// Problems that did not stop parsing (unresolved `$ref`s, unknown parameter styles…).
    public var warnings: [String]
    /// The source was a Swagger 2.0 document, converted to OpenAPI 3.0 on load.
    public var convertedFromSwagger2 = false

    public init(openAPIVersion: String, title: String, version: String, description: String? = nil,
                servers: [OpenAPIServer] = [], tags: [OpenAPITag] = [], operations: [OpenAPIOperation] = [],
                securitySchemes: [OpenAPISecurityScheme] = [], security: [SecurityRequirement] = [], warnings: [String] = []) {
        self.openAPIVersion = openAPIVersion
        self.title = title
        self.version = version
        self.description = description
        self.servers = servers
        self.tags = tags
        self.operations = operations
        self.securitySchemes = securitySchemes
        self.security = security
        self.warnings = warnings
    }

    public var isVersion31: Bool { openAPIVersion.hasPrefix("3.1") }

    public func securityScheme(named name: String) -> OpenAPISecurityScheme? {
        securitySchemes.first { $0.name == name }
    }

    public func operation(id: String) -> OpenAPIOperation? { operations.first { $0.id == id } }

    /// Operations grouped by their first tag, in the order of the `tags` list (then first use);
    /// untagged operations come last under "default".
    public var operationsByTag: [(tag: String, operations: [OpenAPIOperation])] {
        var order = tags.map(\.name)
        var groups: [String: [OpenAPIOperation]] = [:]
        for op in operations {
            let tag = op.tags.first ?? "default"
            if !order.contains(tag) { order.append(tag) }
            groups[tag, default: []].append(op)
        }
        if let i = order.firstIndex(of: "default"), groups["default"] != nil {
            order.remove(at: i)
            order.append("default")
        }
        return order.compactMap { tag in groups[tag].map { (tag, $0) } }
    }
}

public struct OpenAPITag: Hashable, Sendable {
    public var name: String
    public var description: String?
}

public struct OpenAPIServer: Hashable, Sendable {
    public struct Variable: Hashable, Sendable {
        public var name: String
        public var defaultValue: String
        public var enumValues: [String]
        public var description: String?
    }

    public var url: String
    public var description: String?
    public var variables: [Variable]

    public init(url: String, description: String? = nil, variables: [Variable] = []) {
        self.url = url
        self.description = description
        self.variables = variables
    }

    /// The URL with `{variable}`s replaced (missing values use the defaults); no trailing `/`.
    public func resolvedURL(_ values: [String: String] = [:]) -> String {
        var s = url
        for v in variables {
            let value = values[v.name].flatMap { $0.isEmpty ? nil : $0 } ?? v.defaultValue
            s = s.replacingOccurrences(of: "{\(v.name)}", with: value)
        }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// Base URLs to offer for a variable such as `{{baseUrl}}`: every absolute server, once per
    /// value of its enum variables (the others at their defaults). Relative servers are left out.
    public static func suggestions(_ servers: [OpenAPIServer], limit: Int = 8) -> [String] {
        var out: [String] = []
        for server in servers {
            var urls = [server.resolvedURL()]
            for v in server.variables { urls += v.enumValues.map { server.resolvedURL([v.name: $0]) } }
            for url in urls where url.contains("://") && !out.contains(url) { out.append(url) }
        }
        return Array(out.prefix(limit))
    }
}

public enum HTTPMethodName {
    public static let all = ["get", "put", "post", "delete", "options", "head", "patch", "trace"]
}

public struct OpenAPIOperation: Identifiable, Hashable, Sendable {
    /// `POST /orders` — unique within a document.
    public var id: String { "\(method) \(path)" }
    /// Upper-case HTTP method.
    public var method: String
    public var path: String
    public var operationId: String?
    public var summary: String?
    public var description: String?
    public var tags: [String]
    public var deprecated: Bool
    public var parameters: [OpenAPIParameter]
    public var requestBody: OpenAPIRequestBody?
    public var responses: [OpenAPIResponse]
    /// `nil` = inherit the document's `security`; `[]` = explicitly no auth.
    public var security: [SecurityRequirement]?
    public var servers: [OpenAPIServer]

    public init(method: String, path: String, operationId: String? = nil, summary: String? = nil, description: String? = nil,
                tags: [String] = [], deprecated: Bool = false, parameters: [OpenAPIParameter] = [],
                requestBody: OpenAPIRequestBody? = nil, responses: [OpenAPIResponse] = [],
                security: [SecurityRequirement]? = nil, servers: [OpenAPIServer] = []) {
        self.method = method
        self.path = path
        self.operationId = operationId
        self.summary = summary
        self.description = description
        self.tags = tags
        self.deprecated = deprecated
        self.parameters = parameters
        self.requestBody = requestBody
        self.responses = responses
        self.security = security
        self.servers = servers
    }

    public var displayName: String { summary ?? operationId ?? "\(method) \(path)" }

    public func parameters(in location: OpenAPIParameter.Location) -> [OpenAPIParameter] {
        parameters.filter { $0.location == location }
    }

    /// The response for a status code: exact match, then `4XX`-style ranges, then `default`.
    public func response(for status: Int) -> OpenAPIResponse? {
        responses.first { $0.status == String(status) }
            ?? responses.first { $0.status.uppercased() == "\(status / 100)XX" }
            ?? responses.first { $0.status == "default" }
    }
}

public struct OpenAPIParameter: Hashable, Sendable, Identifiable {
    public enum Location: String, Hashable, Sendable, CaseIterable { case path, query, header, cookie }

    public var id: String { "\(location.rawValue).\(name)" }
    public var name: String
    public var location: Location
    public var description: String?
    public var required: Bool
    public var deprecated: Bool
    public var schema: Schema?
    public var style: ParameterStyle
    public var explode: Bool
    public var allowReserved: Bool
    public var example: SpecValue?
    public var examples: [NamedExample]
    /// Set when the parameter uses `content` instead of `schema` (value is serialised as JSON).
    public var contentType: String?

    public init(name: String, location: Location, description: String? = nil, required: Bool = false, deprecated: Bool = false,
                schema: Schema? = nil, style: ParameterStyle? = nil, explode: Bool? = nil, allowReserved: Bool = false,
                example: SpecValue? = nil, examples: [NamedExample] = [], contentType: String? = nil) {
        self.name = name
        self.location = location
        self.description = description
        self.required = location == .path ? true : required
        self.deprecated = deprecated
        self.schema = schema
        let st = style ?? ParameterStyle.defaultStyle(for: location)
        self.style = st
        self.explode = explode ?? (st == .form)
        self.allowReserved = allowReserved
        self.example = example
        self.examples = examples
        self.contentType = contentType
    }

    /// First example of the parameter or its schema (shown as a placeholder).
    public var exampleValue: SpecValue? {
        example ?? examples.first?.value ?? schema?.example ?? schema?.examples.first
    }
}

public enum ParameterStyle: String, Hashable, Sendable, CaseIterable {
    case matrix, label, form, simple, spaceDelimited, pipeDelimited, deepObject

    public static func defaultStyle(for location: OpenAPIParameter.Location) -> ParameterStyle {
        switch location {
        case .query, .cookie: .form
        case .path, .header: .simple
        }
    }
}

public struct NamedExample: Hashable, Sendable {
    public var name: String
    public var summary: String?
    public var description: String?
    public var value: SpecValue?
    public var externalValue: String?

    public init(name: String, summary: String? = nil, description: String? = nil, value: SpecValue? = nil, externalValue: String? = nil) {
        self.name = name
        self.summary = summary
        self.description = description
        self.value = value
        self.externalValue = externalValue
    }
}

public struct OpenAPIMediaType: Hashable, Sendable {
    public var contentType: String
    public var schema: Schema?
    public var example: SpecValue?
    public var examples: [NamedExample]

    public init(contentType: String, schema: Schema? = nil, example: SpecValue? = nil, examples: [NamedExample] = []) {
        self.contentType = contentType
        self.schema = schema
        self.example = example
        self.examples = examples
    }

    /// `example`, named `examples` (in order) — each with a label.
    public var allExamples: [NamedExample] {
        var out: [NamedExample] = []
        if let example { out.append(NamedExample(name: "example", value: example)) }
        out += examples
        return out
    }

    public var isJSON: Bool { MediaTypes.isJSON(contentType) }
}

public enum MediaTypes {
    /// `application/json`, `application/problem+json`, `text/json`, `*/*+json`.
    public static func isJSON(_ contentType: String) -> Bool {
        let m = essence(contentType)
        return m.hasSuffix("/json") || m.hasSuffix("+json")
    }

    public static func essence(_ contentType: String) -> String {
        (contentType.split(separator: ";").first.map(String.init) ?? contentType).trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// Picks the media type of `available` that best matches an actual `Content-Type`.
    public static func bestMatch(_ contentType: String?, in available: [OpenAPIMediaType]) -> OpenAPIMediaType? {
        guard !available.isEmpty else { return nil }
        let m = essence(contentType ?? "")
        if let exact = available.first(where: { essence($0.contentType) == m }) { return exact }
        if let type = m.split(separator: "/").first,
           let wildcard = available.first(where: { essence($0.contentType) == "\(type)/*" }) { return wildcard }
        if isJSON(m), let json = available.first(where: { $0.isJSON }) { return json }
        return available.first { essence($0.contentType) == "*/*" } ?? (contentType == nil ? available.first : nil)
    }
}

public struct OpenAPIRequestBody: Hashable, Sendable {
    public var description: String?
    public var required: Bool
    public var content: [OpenAPIMediaType]

    public init(description: String? = nil, required: Bool = false, content: [OpenAPIMediaType] = []) {
        self.description = description
        self.required = required
        self.content = content
    }

    /// JSON first, then form-urlencoded, multipart, anything else.
    public var preferredMediaType: OpenAPIMediaType? {
        content.first { $0.isJSON }
            ?? content.first { MediaTypes.essence($0.contentType) == "application/x-www-form-urlencoded" }
            ?? content.first { MediaTypes.essence($0.contentType) == "multipart/form-data" }
            ?? content.first
    }
}

public struct OpenAPIResponse: Hashable, Sendable, Identifiable {
    public var id: String { status }
    /// `200`, `4XX`, `default`.
    public var status: String
    public var description: String?
    public var content: [OpenAPIMediaType]
    public var headers: [String]

    public init(status: String, description: String? = nil, content: [OpenAPIMediaType] = [], headers: [String] = []) {
        self.status = status
        self.description = description
        self.content = content
        self.headers = headers
    }
}

public struct OpenAPISecurityScheme: Hashable, Sendable, Identifiable {
    public enum Kind: Hashable, Sendable {
        /// `http` with `scheme` (`basic`, `bearer`, `digest`, …).
        case http(scheme: String, bearerFormat: String?)
        case apiKey(name: String, location: OpenAPIParameter.Location)
        case oauth2(flows: [OAuthFlow])
        case openIdConnect(url: String)
        case mutualTLS
        case unknown(String)
    }

    public var id: String { name }
    /// Key in `components.securitySchemes`.
    public var name: String
    public var kind: Kind
    public var description: String?
    /// `x-…` vendor extensions with scalar values (`x-client-id`, `x-audience`, `x-usePkce`, …).
    public var extensions: [String: String] = [:]

    public init(name: String, kind: Kind, description: String? = nil, extensions: [String: String] = [:]) {
        self.name = name
        self.kind = kind
        self.description = description
        self.extensions = extensions
    }

    /// "Bearer (JWT)", "Basic", "API key (header X-Api-Key)", "OAuth 2 (clientCredentials)".
    public var summary: String {
        switch kind {
        case .http(let scheme, let format):
            let s = scheme.lowercased() == "bearer" ? "Bearer" : scheme.lowercased() == "basic" ? "Basic" : "HTTP \(scheme)"
            return format.map { "\(s) (\($0))" } ?? s
        case .apiKey(let name, let location): return "API key (\(location.rawValue) \(name))"
        case .oauth2(let flows): return "OAuth 2" + (flows.isEmpty ? "" : " (\(flows.map(\.kind).joined(separator: ", ")))")
        case .openIdConnect: return "OpenID Connect"
        case .mutualTLS: return "Mutual TLS"
        case .unknown(let t): return t
        }
    }
}

public struct OAuthFlow: Hashable, Sendable {
    /// `authorizationCode`, `clientCredentials`, `implicit`, `password`.
    public var kind: String
    public var authorizationURL: String?
    public var tokenURL: String?
    public var refreshURL: String?
    public var scopes: [SpecMember]
}

/// One alternative of a `security` list: every scheme listed must be applied (AND).
public struct SecurityRequirement: Hashable, Sendable {
    public var schemes: [(name: String, scopes: [String])] { entries.map { ($0.name, $0.scopes) } }
    public var entries: [Entry]

    public struct Entry: Hashable, Sendable {
        public var name: String
        public var scopes: [String]
    }

    public init(entries: [Entry]) { self.entries = entries }
    public var isAnonymous: Bool { entries.isEmpty }
}

extension OpenAPIServer {
    /// The environments of a collection made from a spec: one per absolute server, named after its
    /// description (`Production server` → `production-server`), else `default` (`default-2`, …),
    /// each with the server as `baseUrl`. Relative servers have no host and give none.
    public static func environments(_ servers: [OpenAPIServer]) -> [(name: String, baseUrl: String)] {
        var out: [(name: String, baseUrl: String)] = []
        for server in servers {
            let url = server.resolvedURL()
            guard url.contains("://"), !out.contains(where: { $0.baseUrl == url }) else { continue }
            let description = server.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let slug = String(NewAPIGenerator.slug(description).split(separator: "-").prefix(4).joined(separator: "-"))
            let base = description.isEmpty ? "default" : slug
            var name = base, n = 2
            while out.contains(where: { $0.name == name }) || name == EnvironmentSet.sharedKey { name = "\(base)-\(n)"; n += 1 }
            out.append((name, url))
        }
        return out
    }
}
