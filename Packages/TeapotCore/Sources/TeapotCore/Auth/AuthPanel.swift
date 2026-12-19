import Foundation

// The request Auth tab (M13): the session of the profile in effect, what is sent (masked) and
// the security requirements of the OpenAPI operation the request matches.

// MARK: - Sent as

extension RequestAuth {
    /// What replaces a secret on screen.
    public static let mask = "••••••••"

    /// The header the request sends, the secret masked: `Authorization: Bearer ••••••••`,
    /// `X-Api-Key: ••••••••`, `Authorization: Basic ••••••••`. Nil when nothing is sent.
    public var maskedHeader: String? {
        switch self {
        case .none, .disabled, .readOnly: nil
        case .bearer, .profile: "Authorization: Bearer \(Self.mask)"
        case .basic: "Authorization: Basic \(Self.mask)"
        case .digest(let user, _): "Authorization: Digest \(user) \(Self.mask)"
        case .apiKey(let header, _): "\(header): \(Self.mask)"
        case .oauth1(let p):
            switch (p.value("in") ?? "header").lowercased() {
            case "query": "oauth_* query parameters, signed (\(p.value("signatureMethod") ?? "HMAC-SHA1"))"
            case "body": "oauth_* form fields, signed (\(p.value("signatureMethod") ?? "HMAC-SHA1"))"
            default: "Authorization: OAuth oauth_signature=\"\(Self.mask)\" (\(p.value("signatureMethod") ?? "HMAC-SHA1"))"
            }
        case .awsSigV4(let p):
            "Authorization: AWS4-HMAC-SHA256 Credential=\(Self.mask)/\(p.value("region") ?? "us-east-1")/\(p.value("service") ?? "?")/aws4_request, X-Amz-Date"
        }
    }
}

// MARK: - Session

/// The session line of the "Active scheme" card: a status dot, who is signed in and how long the
/// tokens last.
public struct AuthSessionSummary: Hashable, Sendable {
    public enum Signal: Hashable, Sendable {
        /// Green: a token that is valid for more than `expiringSoon` seconds.
        case signedIn
        /// Amber: the access token expires within `expiringSoon` seconds.
        case expiringSoon
        /// Red: expired, signed out or not set up.
        case expired, signedOut
    }

    /// Five minutes, as the JWT signal of the request tab bar.
    public static let expiringSoon: TimeInterval = 300

    public var signal: Signal
    /// "Signed in as Earl Grey · mock".
    public var headline: String
    /// "Access token expires in 38 min · refresh token valid 29 days · auto-refresh on".
    public var detail: String
    /// The access token's scopes (`scope` of the token response, else the JWT's `scope` / `scp`).
    public var grantedScopes: [String]
    /// There is a session to end (not a mock token).
    public var canSignOut: Bool
    /// Signing in makes sense (OAuth profile without a token, or an expired one).
    public var canSignIn: Bool

    public init(state: AuthProfileStatus.State, config: AuthConfig, token: OAuthToken?, environment: String?,
                lastError: String? = nil, now: Date = Date()) {
        let env = environment.map { " · \($0)" } ?? ""
        switch state {
        case .mock:
            let access = config.mockToken ?? config.mockIDToken
            let name = TokenIdentity.displayName(of: config.mockIDToken) ?? TokenIdentity.displayName(of: access)
            let expiry = access.flatMap { try? JWT($0) }?.expiresAt
            signal = Self.signal(expiresAt: expiry, now: now)
            headline = (name.map { "Mock token for \($0)" } ?? "Mock token") + env
            detail = [Self.accessText(expiry, now: now), "a fixed token: nothing to refresh"].joined(separator: " · ")
            grantedScopes = Self.scopes(scope: nil, accessToken: access)
            canSignOut = false
            canSignIn = false
        case .misconfigured:
            signal = .signedOut
            headline = "Not set up" + env
            detail = lastError ?? config.issues.joined(separator: "; ")
            grantedScopes = []
            canSignOut = false
            canSignIn = false
        case .signedOut:
            signal = .signedOut
            headline = "Signed out" + env
            detail = lastError ?? (config.acquireAutomatically ? "Signs in on the first send" : "Sign in to send requests with this profile")
            grantedScopes = []
            canSignOut = false
            canSignIn = true
        case .valid, .expired:
            let name = TokenIdentity.displayName(of: token?.idToken) ?? TokenIdentity.displayName(of: token?.accessToken)
            let expiry = token?.expiresAt ?? token.flatMap { try? JWT($0.accessToken) }?.expiresAt
            let s = Self.signal(expiresAt: expiry, now: now)
            signal = state == .expired && s != .expired ? .expired : s
            headline = (name.map { "Signed in as \($0)" } ?? "Signed in") + env
            var parts = [Self.accessText(expiry, now: now), Self.refreshText(token?.refreshToken, now: now)]
            parts.append(token?.refreshToken == nil ? "auto-refresh off" : "auto-refresh on")
            if let lastError { parts.append(lastError) }
            detail = parts.joined(separator: " · ")
            grantedScopes = Self.scopes(scope: token?.scope, accessToken: token?.accessToken)
            canSignOut = token != nil
            canSignIn = signal == .expired
        }
    }

    static func signal(expiresAt: Date?, now: Date) -> Signal {
        guard let expiresAt else { return .signedIn }
        let left = expiresAt.timeIntervalSince(now)
        if left <= 0 { return .expired }
        return left < expiringSoon ? .expiringSoon : .signedIn
    }

    static func accessText(_ expiresAt: Date?, now: Date) -> String {
        guard let expiresAt else { return "Access token has no expiry" }
        let left = expiresAt.timeIntervalSince(now)
        return left > 0 ? "Access token expires in \(duration(left))" : "Access token expired \(duration(-left)) ago"
    }

    /// Keycloak's refresh tokens are JWTs with `exp`; opaque ones (and offline tokens without
    /// `exp`) are only "stored".
    static func refreshText(_ refreshToken: String?, now: Date) -> String {
        guard let refreshToken else { return "no refresh token" }
        guard let exp = (try? JWT(refreshToken))?.expiresAt else { return "refresh token stored" }
        let left = exp.timeIntervalSince(now)
        return left > 0 ? "refresh token valid \(duration(left))" : "refresh token expired"
    }

    /// "less than a minute", "38 min", "5 h", "29 days", "3 years".
    public static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, seconds)
        if s < 60 { return "less than a minute" }
        if s < 3600 { return "\(Int(s / 60)) min" }
        if s < 48 * 3600 { return "\(Int(s / 3600)) h" }
        let days = Int(s / 86400)
        if days < 365 { return "\(days) days" }
        let years = days / 365
        return years == 1 ? "1 year" : "\(years) years"
    }

    /// Space-separated `scope`, else the access token's `scope` / `scp` claim.
    public static func scopes(scope: String?, accessToken: String?) -> [String] {
        func split(_ s: String) -> [String] { s.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init) }
        if let scope, !scope.isEmpty { return split(scope) }
        guard let accessToken, let jwt = try? JWT(accessToken) else { return [] }
        for claim in ["scope", "scp"] {
            switch jwt.payload[claim] {
            case .string(let s)?: return split(s)
            case .array(let items)?:
                return items.compactMap { item -> String? in
                    if case .string(let s) = item { return s }
                    return nil
                }
            default: continue
            }
        }
        return []
    }
}

extension AuthConfig {
    /// "OpenID Connect · Authorization code + PKCE", "OAuth 2.0 · Client credentials", "Mock token".
    public var schemeDescription: String {
        if kind == .mock { return "Mock token" }
        let family = discoveryURL != nil ? "OpenID Connect" : "OAuth 2.0"
        let grant: String? = switch grantType {
        case .authorizationCode?: pkce != nil ? "Authorization code + PKCE" : "Authorization code"
        case .clientCredentials?: "Client credentials"
        case .password?: "Password"
        case .deviceAuthorization?: "Device authorization"
        case .implicit?: "Implicit (not supported)"
        case nil: nil
        }
        return [family, grant].compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - Matching a request to an OpenAPI operation

public enum OperationMatcher {
    /// The path segments of a request URL as written or resolved: without scheme and host, a
    /// leading `{{baseUrl}}`, the query and the fragment.
    public static func pathSegments(_ url: String) -> [String] {
        var s = Substring(url.trimmingCharacters(in: .whitespaces))
        if let r = s.range(of: "://") {
            s = s[r.upperBound...]
            s = s.firstIndex(of: "/").map { s[$0...] } ?? ""
        } else if s.hasPrefix("{{"), let close = s.range(of: "}}") {
            s = s[close.upperBound...]
        } else if !s.hasPrefix("/") {
            s = s.firstIndex(of: "/").map { s[$0...] } ?? ""
        }
        if let q = s.firstIndex(where: { $0 == "?" || $0 == "#" }) { s = s[..<q] }
        return s.split(separator: "/").map(String.init)
    }

    /// How well `template` (`/orders/{orderId}`) matches the end of `segments` (a server base
    /// path such as `/v1` may come before it): the number of literal segments that match, nil
    /// when it does not match. `{{variables}}` in the URL match any segment.
    public static func score(template: String, segments: [String]) -> Int? {
        let parts = template.split(separator: "/").map(String.init)
        guard segments.count >= parts.count else { return nil }
        if parts.isEmpty { return segments.isEmpty ? 0 : nil }
        let tail = segments.suffix(parts.count)
        var literals = 0
        for (p, s) in zip(parts, tail) {
            if p.hasPrefix("{"), p.hasSuffix("}") { continue }
            if s.contains("{{") { continue }
            guard p == s || p == s.removingPercentEncoding else { return nil }
            literals += 1
        }
        return literals
    }

    /// The operation of `operations` with the method whose path matches best (most literal
    /// segments, then the fewest segments before it). A path of parameters only (`/{a}/{b}`)
    /// would match any URL and is skipped.
    public static func match(method: String, url: String, in operations: [OpenAPIOperation]) -> (operation: OpenAPIOperation, score: Int)? {
        let segments = pathSegments(url)
        var best: (operation: OpenAPIOperation, score: Int)?
        for op in operations where op.method.caseInsensitiveCompare(method) == .orderedSame {
            let count = op.path.split(separator: "/").count
            guard let literals = score(template: op.path, segments: segments), literals > 0 || count == 0 else { continue }
            let prefix = segments.count - count
            let s = literals * 100 - prefix
            if best == nil || s > best!.score { best = (op, s) }
        }
        return best
    }
}

// MARK: - Security requirements

/// What the request sends, as far as security requirements care.
public struct SecurityCredential: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case none
        /// `Authorization: Bearer …` (typed or from an auth profile).
        case bearer
        case basic
        case digest
        case apiKey(header: String)
    }

    public var kind: Kind
    /// `oauth2` / `openIdConnect` schemes the bearer token stands for (see `ProfileSchemeMatcher`).
    public var oauthSchemes: Set<String>
    /// The token's scopes; nil when unknown (signed out, an opaque typed token).
    public var grantedScopes: Set<String>?

    public init(kind: Kind, oauthSchemes: Set<String> = [], grantedScopes: Set<String>? = nil) {
        self.kind = kind
        self.oauthSchemes = oauthSchemes
        self.grantedScopes = grantedScopes
    }

    public init(_ auth: RequestAuth, oauthSchemes: Set<String> = [], grantedScopes: Set<String>? = nil) {
        let kind: Kind = switch auth {
        case .none, .disabled, .readOnly: .none
        case .bearer, .profile: .bearer
        case .basic: .basic
        case .digest: .digest
        case .apiKey(let header, _): .apiKey(header: header)
        case .oauth1, .awsSigV4: .none
        }
        self.init(kind: kind, oauthSchemes: oauthSchemes, grantedScopes: grantedScopes)
    }
}

/// Which `oauth2` / `openIdConnect` schemes of a spec a bearer token belongs to.
public enum ProfileSchemeMatcher {
    /// A scheme matches when it is named like the profile (`AuthProfileDerivation` names profiles
    /// after their scheme), when the profile is the collection's default, or when the token's
    /// issuer (or the profile's discovery / token / auth URL) is on the scheme's host.
    public static func schemes(in document: OpenAPIDocument, profileID: String?, config: AuthConfig?,
                               accessToken: String?, collectionProfile: String?) -> Set<String> {
        var hosts = Set<String>()
        if let iss = accessToken.flatMap({ try? JWT($0) })?.issuer, let h = URL(string: iss)?.host() { hosts.insert(h.lowercased()) }
        for url in [config?.discoveryURL, config?.tokenURL, config?.authURL] {
            if let h = url?.host() { hosts.insert(h.lowercased()) }
        }
        var out = Set<String>()
        for scheme in document.securitySchemes {
            let schemeHosts: [String]
            switch scheme.kind {
            case .openIdConnect(let url): schemeHosts = [url]
            case .oauth2(let flows): schemeHosts = flows.flatMap { [$0.tokenURL, $0.authorizationURL].compactMap { $0 } }
            default: continue
            }
            if let profileID, profileID == scheme.name || profileID == collectionProfile {
                out.insert(scheme.name)
            } else if schemeHosts.contains(where: { url in
                guard let host = URL(string: url)?.host() else { return false }
                return hosts.contains(host.lowercased())
            }) {
                out.insert(scheme.name)
            }
        }
        return out
    }
}

/// The security requirements of an operation, checked against what the request sends.
public struct SecurityEvaluation: Hashable, Sendable {
    public enum Source: Hashable, Sendable {
        /// The operation's own `security`.
        case operation
        /// The document's top-level `security`.
        case document
        /// The spec declares no `securitySchemes`: the collection's default profile.
        case collectionDefault
    }

    public struct Entry: Hashable, Sendable {
        public enum State: Hashable, Sendable {
            case satisfied
            /// The right kind of credential, but the token lacks these scopes.
            case missingScopes([String])
            /// The right kind of credential; its scopes are unknown (e.g. signed out).
            case scopesUnknown
            /// The request does not send this scheme.
            case notSent
        }

        public var name: String
        public var scopes: [String]
        public var state: State
        public var isSatisfied: Bool { state == .satisfied }
    }

    /// One alternative (OR): its entries all apply (AND). No entries: anonymous access.
    public struct Alternative: Hashable, Sendable {
        public var entries: [Entry]
        public var isSatisfied: Bool { entries.allSatisfy(\.isSatisfied) }
        public var isAnonymous: Bool { entries.isEmpty }
    }

    /// `operationId`, else `GET /path`.
    public var operationName: String
    public var source: Source
    public var alternatives: [Alternative]

    /// The operation needs no auth (`security: []`).
    public var isPublic: Bool { source != .collectionDefault && alternatives.isEmpty }
    public var isSatisfied: Bool { isPublic || alternatives.contains(where: \.isSatisfied) }
}

public enum SecurityEvaluator {
    public static func evaluate(operation: OpenAPIOperation, in document: OpenAPIDocument, credential: SecurityCredential,
                                collectionProfile: String? = nil) -> SecurityEvaluation {
        let name = operation.operationId ?? "\(operation.method.uppercased()) \(operation.path)"
        if document.securitySchemes.isEmpty {
            let alternatives = collectionProfile.map { profile in
                [SecurityEvaluation.Alternative(entries: [entry(profile, scopes: [], scheme: nil, credential: credential)])]
            } ?? []
            return SecurityEvaluation(operationName: name, source: .collectionDefault, alternatives: alternatives)
        }
        let requirements = operation.security ?? document.security
        let alternatives = requirements.map { req in
            SecurityEvaluation.Alternative(entries: req.entries.map {
                entry($0.name, scopes: $0.scopes, scheme: document.securityScheme(named: $0.name), credential: credential)
            })
        }
        return SecurityEvaluation(operationName: name, source: operation.security == nil ? .document : .operation,
                                  alternatives: alternatives)
    }

    /// One scheme of a requirement. Scopes are checked for OAuth schemes (for others OpenAPI
    /// 3.1 lists roles, which a client cannot see).
    static func entry(_ name: String, scopes: [String], scheme: OpenAPISecurityScheme?, credential c: SecurityCredential) -> SecurityEvaluation.Entry {
        func result(_ sent: Bool, checkScopes: Bool) -> SecurityEvaluation.Entry {
            guard sent else { return .init(name: name, scopes: scopes, state: .notSent) }
            guard checkScopes, !scopes.isEmpty else { return .init(name: name, scopes: scopes, state: .satisfied) }
            guard let granted = c.grantedScopes else { return .init(name: name, scopes: scopes, state: .scopesUnknown) }
            let missing = scopes.filter { !granted.contains($0) }
            return .init(name: name, scopes: scopes, state: missing.isEmpty ? .satisfied : .missingScopes(missing))
        }
        guard let scheme else {
            // The collection's default profile (no scheme in the spec).
            return result(c.kind == .bearer && c.oauthSchemes.contains(name), checkScopes: true)
        }
        switch scheme.kind {
        case .http(let s, _):
            switch s.lowercased() {
            case "bearer": return result(c.kind == .bearer, checkScopes: false)
            case "basic": return result(c.kind == .basic, checkScopes: false)
            case "digest": return result(c.kind == .digest, checkScopes: false)
            default: return result(false, checkScopes: false)
            }
        case .apiKey(let header, let location):
            guard location == .header, case .apiKey(let sent) = c.kind else { return result(false, checkScopes: false) }
            return result(sent.caseInsensitiveCompare(header) == .orderedSame, checkScopes: false)
        case .oauth2, .openIdConnect:
            return result(c.kind == .bearer && c.oauthSchemes.contains(name), checkScopes: true)
        case .mutualTLS, .unknown:
            return result(false, checkScopes: false)
        }
    }

    /// The request auth that sends `scheme` ("Use this instead"): OAuth → the profile (`profileID`,
    /// else one named after the scheme), bearer / API key in a header → a `{{variable}}`, Basic /
    /// Digest → `{{username}} {{password}}`. Nil for what a header cannot carry (query, cookie,
    /// mutual TLS).
    public static func requestAuth(for scheme: OpenAPISecurityScheme, profileID: String? = nil) -> RequestAuth? {
        let suggestion = AuthProfileDerivation.suggestion(for: scheme)
        switch scheme.kind {
        case .oauth2, .openIdConnect:
            if case .unsupported = suggestion.kind, profileID == nil { return nil }
            return .profile(id: profileID ?? scheme.name)
        case .http(let s, _):
            switch s.lowercased() {
            case "bearer": return .bearer(token: "{{\(suggestion.variable ?? scheme.name + "Token")}}")
            case "basic": return .basic(username: "{{username}}", password: "{{password}}")
            case "digest": return .digest(username: "{{username}}", password: "{{password}}")
            default: return nil
            }
        case .apiKey(let name, let location):
            guard location == .header else { return nil }
            return .apiKey(header: name, value: "{{\(suggestion.variable ?? scheme.name)}}")
        case .mutualTLS, .unknown:
            return nil
        }
    }
}
