import Foundation

/// Security schemes of a spec grouped by kind for a compact chooser: one header and icon per
/// kind, short names (the kind is not repeated) and the flows as a secondary line.
public enum SecuritySchemeMenu {
    public enum Category: Int, CaseIterable, Hashable, Sendable {
        case oauth, bearer, apiKey, other

        public var title: String {
            switch self {
            case .oauth: "OAuth 2 / OpenID Connect"
            case .bearer: "Bearer token"
            case .apiKey: "API key"
            case .other: "Basic & other"
            }
        }

        /// SF Symbol.
        public var symbol: String {
            switch self {
            case .oauth: "person.badge.key"
            case .bearer: "ticket"
            case .apiKey: "key"
            case .other: "lock"
            }
        }

        public init(_ kind: OpenAPISecurityScheme.Kind) {
            switch kind {
            case .oauth2, .openIdConnect: self = .oauth
            case .http(let s, _) where s.lowercased() == "bearer": self = .bearer
            case .apiKey: self = .apiKey
            default: self = .other
            }
        }
    }

    public struct Item: Hashable, Sendable, Identifiable {
        public var id: String { name }
        /// The scheme key (what is stored and sent).
        public var name: String
        /// `dcr_policy_oauth2.0` → `dcr_policy` under "OAuth 2 / OpenID Connect".
        public var label: String
        /// `code · client credentials`, `OpenID Connect`, `header X-Api-Key`, `JWT`.
        public var detail: String?
        public var category: Category
    }

    public struct Group: Hashable, Sendable, Identifiable {
        public var id: Category { category }
        public var category: Category
        public var items: [Item]
    }

    /// Groups in a fixed order (OAuth, Bearer, API key, other); the recently used scheme and its
    /// group come first.
    public static func groups(_ schemes: [OpenAPISecurityScheme], recent: String? = nil) -> [Group] {
        let short = schemes.map { s in
            Item(name: s.name, label: shortName(s.name), detail: detail(s), category: Category(s.kind))
        }
        // Short names that collide within a group fall back to the full names.
        let items = short.map { item in
            var i = item
            if short.contains(where: { $0.name != i.name && $0.category == i.category && $0.label == i.label }) { i.label = i.name }
            return i
        }
        var groups = Category.allCases.compactMap { c -> Group? in
            var members = items.filter { $0.category == c }
            if let r = members.firstIndex(where: { $0.name == recent }) { members.insert(members.remove(at: r), at: 0) }
            return members.isEmpty ? nil : Group(category: c, items: members)
        }
        if let g = groups.firstIndex(where: { $0.items.first?.name == recent }) { groups.insert(groups.remove(at: g), at: 0) }
        return groups
    }

    public static func item(named name: String, in schemes: [OpenAPISecurityScheme]) -> Item? {
        groups(schemes).lazy.flatMap(\.items).first { $0.name == name }
    }

    private static let kindSuffixes = ["oauth2.0", "oauth2_0", "oauth2", "oauth", "oidc", "openidconnect", "openid",
                                       "bearer", "bearerauth", "apikey", "api_key", "auth"]

    /// Drops a trailing kind word (`_oauth2.0`, `-bearer`, `ApiKey` after a separator).
    public static func shortName(_ name: String) -> String {
        let lower = name.lowercased()
        for suffix in kindSuffixes where lower.hasSuffix(suffix) && lower.count > suffix.count {
            let rest = name.dropLast(suffix.count)
            guard let sep = rest.last, "_-. ".contains(sep) else { continue }
            let trimmed = rest.dropLast()
            if !trimmed.isEmpty { return String(trimmed) }
        }
        return name
    }

    static let flowNames = ["authorizationCode": "code", "clientCredentials": "client credentials",
                            "password": "password", "implicit": "implicit"]

    public static func detail(_ s: OpenAPISecurityScheme) -> String? {
        switch s.kind {
        case .oauth2(let flows): flows.isEmpty ? nil : flows.map { flowNames[$0.kind] ?? $0.kind }.joined(separator: " · ")
        case .openIdConnect: "OpenID Connect"
        case .http(let scheme, let format): scheme.lowercased() == "bearer" ? format : scheme.capitalized
        case .apiKey(let name, let location): "\(location.rawValue) \(name)"
        case .mutualTLS: "mutual TLS"
        case .unknown(let t): t
        }
    }
}

/// "Sign in with this API": an operation of a spec that *is* the authorization endpoint of one of
/// its security schemes (oauth2 `authorizationCode.authorizationUrl`, or the
/// `authorization_endpoint` an openIdConnect scheme's discovery returned). Matched by URL only.
public enum AuthorizationEndpointMatch {
    /// - Parameter discovered: openIdConnect scheme name → its discovered authorization endpoint.
    public static func scheme(for operation: OpenAPIOperation, in document: OpenAPIDocument,
                              discovered: [String: URL] = [:]) -> OpenAPISecurityScheme? {
        let servers = operation.servers.isEmpty ? document.servers : operation.servers
        return document.securitySchemes.first { scheme in
            endpoints(of: scheme, discovered: discovered).contains { matches(operation.path, servers: servers, endpoint: $0) }
        }
    }

    static func endpoints(of scheme: OpenAPISecurityScheme, discovered: [String: URL]) -> [String] {
        switch scheme.kind {
        case .oauth2(let flows): flows.filter { $0.kind == "authorizationCode" }.compactMap(\.authorizationURL)
        case .openIdConnect: discovered[scheme.name].map { [$0.absoluteString] } ?? []
        default: []
        }
    }

    static func matches(_ path: String, servers: [OpenAPIServer], endpoint: String) -> Bool {
        guard let e = URLComponents(string: endpoint) else { return false }
        let bases = servers.isEmpty ? [OpenAPIServer(url: "")] : servers
        return bases.contains { server in
            let base = URLComponents(string: server.resolvedURL())
            guard normalized((base?.path ?? "") + path) == normalized(e.path) else { return false }
            // Hosts are compared when both are known (servers with {variables} may differ).
            guard let eh = e.host?.lowercased(), let bh = base?.host?.lowercased(), server.variables.isEmpty else { return true }
            return eh == bh
        }
    }

    static func normalized(_ p: String) -> String {
        var s = p.replacingOccurrences(of: "//", with: "/")
        while s.count > 1, s.hasSuffix("/") { s.removeLast() }
        return s.hasPrefix("/") ? s : "/" + s
    }
}
