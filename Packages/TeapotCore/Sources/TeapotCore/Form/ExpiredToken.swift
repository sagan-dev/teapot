import Foundation

/// M13: the "expired token" chip of the request bar. Before sending, a JWT the request carries
/// may already be expired (`exp`), or the last answer to the request was 401. The chip offers
/// a way to get a fresh token: re-run the request whose response handler sets the variable
/// (`client.global.set("token", …)`) and then this one, or refresh the auth profile of
/// `{{$auth.token("id")}}`.
public enum ExpiredToken {
    public enum Reason: Hashable, Sendable {
        /// A JWT in the request has expired (`exp` in the past).
        case expired(location: String, at: Date)
        /// The last response to this request was 401 Unauthorized.
        case unauthorized
    }

    public enum Fix: Hashable, Sendable {
        /// Run `requestIndex` (its handler sets `variable`), then the request again. `method` and
        /// `url` (as written) are shown on the chip, so it is clear what runs.
        case rerun(requestIndex: Int, name: String, variable: String, method: String, url: String)
        /// Refresh (or sign in to) the auth profile, then send.
        case refreshProfile(String)

        /// Running the producer needs a confirmation: anything but a GET or a POST that looks
        /// like signing in (login, token, auth, session …) may change data.
        public var needsConfirmation: Bool {
            guard case .rerun(_, let name, _, let method, let url) = self else { return false }
            switch method.uppercased() {
            case "GET": return false
            case "POST": return !Fix.looksLikeSignIn(name: name, url: url)
            default: return true
            }
        }

        /// Path segments (and words of the request's name) that mean signing in. Whole segments
        /// only: `/authors` or `/sessions/1/terminate` are not sign-ins.
        static let signInSegments: Set<String> = [
            "login", "log-in", "log_in", "signin", "sign-in", "sign_in", "token", "oauth", "oauth2",
            "auth", "authenticate", "authorize", "session",
        ]

        static func looksLikeSignIn(name: String, url: String) -> Bool {
            var path = url
            if let q = path.firstIndex(where: { $0 == "?" || $0 == "#" }) { path = String(path[..<q]) }
            if let scheme = path.range(of: "://") { path = String(path[scheme.upperBound...]) }
            let segments = path.split(separator: "/").map { $0.lowercased() }.filter { !$0.contains("{{") }
            if segments.contains(where: signInSegments.contains) { return true }
            // The name: words, with "sign in" / "log in" as one.
            let words = name.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "_" }.map(String.init)
            let joined = zip(words, words.dropFirst()).map { $0 + $1 }
            return (words + joined).contains(where: signInSegments.contains)
        }
    }

    public struct Finding: Hashable, Sendable {
        public var reason: Reason
        /// Nil when the token comes from a place Teapot cannot renew (an environment value).
        public var fix: Fix?
        /// The variable that holds the token, when it is one.
        public var variable: String?

        /// "Token expired 12 min ago" / "401 Unauthorized".
        public func title(now: Date = Date()) -> String {
            switch reason {
            case .expired(_, let at):
                let minutes = Int(now.timeIntervalSince(at) / 60)
                let ago = minutes < 1 ? "just now" : minutes < 60 ? "\(minutes) min ago" : minutes < 48 * 60 ? "\(minutes / 60) h ago" : "\(minutes / 1440) days ago"
                return "Token expired \(ago)"
            case .unauthorized:
                return "401 Unauthorized: the token may have expired"
            }
        }
    }

    /// The finding for `request`, or nil when its tokens look fine.
    /// - Parameters:
    ///   - tokens: the JWTs of the resolved request (`OutgoingJWT.find`).
    ///   - lastStatus: the status of the last response to this request.
    ///   - resolve: the current value of a variable; an expired JWT is traced to the variable that
    ///     holds it, and only that variable's producer is offered.
    public static func check(request: HTTPRequestDefinition, in file: HTTPFile, tokens: [OutgoingJWT], lastStatus: Int?,
                             now: Date = Date(), resolve: (String) -> String? = { _ in nil }) -> Finding? {
        let reason: Reason
        let candidates: [String]
        if let expired = tokens.lazy.compactMap({ t -> (OutgoingJWT, Date)? in
            guard let jwt = try? JWT(t.token), case .expired = jwt.timeValidity(now: now), let at = jwt.expiresAt else { return nil }
            return (t, at)
        }).first {
            reason = .expired(location: expired.0.locationText, at: expired.1)
            // Only the variable whose value is (or contains) the expired token.
            candidates = tokenVariables(in: request).filter { name in
                guard let value = resolve(name), !value.isEmpty else { return false }
                return value.contains(expired.0.token)
            }
        } else if lastStatus == 401, carriesCredentials(request) || !tokens.isEmpty {
            reason = .unauthorized
            // Only what the credential headers carry.
            candidates = credentialVariables(in: request)
        } else {
            return nil
        }
        if let profile = profileID(in: request) {
            return Finding(reason: reason, fix: .refreshProfile(profile), variable: nil)
        }
        for name in candidates {
            if let p = producer(of: name, in: file, for: request) {
                return Finding(reason: reason, fix: .rerun(requestIndex: p.index, name: p.displayName, variable: name, method: p.method, url: p.url),
                               variable: name)
            }
        }
        return Finding(reason: reason, fix: nil, variable: candidates.first)
    }

    /// `{{names}}` of the credential headers (Authorization, Cookie, API keys).
    static func credentialVariables(in request: HTTPRequestDefinition) -> [String] {
        var out: [String] = []
        for h in request.headers where credentialHeaders.contains(h.name.lowercased()) {
            for n in VariableResolver.variableNames(in: h.value) where !n.hasPrefix("$") && !out.contains(n) { out.append(n) }
        }
        return out
    }

    /// Header names that carry credentials.
    static let credentialHeaders: Set<String> = Set(["authorization", "cookie", "proxy-authorization"]).union(RequestAuth.apiKeyHeaders)

    static func carriesCredentials(_ request: HTTPRequestDefinition) -> Bool {
        request.headers.contains { credentialHeaders.contains($0.name.lowercased()) }
    }

    /// `$auth.token("id")` / `$auth.idToken("id")` in a header of the request.
    static func profileID(in request: HTTPRequestDefinition) -> String? {
        for h in request.headers {
            for name in VariableResolver.variableNames(in: h.value) where name.hasPrefix("$auth.") {
                let parts = name.split(whereSeparator: { $0 == "\"" || $0 == "'" })
                if parts.count >= 2 { return String(parts[1]) }
            }
        }
        return nil
    }

    /// `{{names}}` in the credential headers first (Authorization, Cookie, API keys), then in
    /// other headers and the URL; `$` built-ins left out.
    public static func tokenVariables(in request: HTTPRequestDefinition) -> [String] {
        var out: [String] = []
        func add(_ text: String) {
            for n in VariableResolver.variableNames(in: text) where !n.hasPrefix("$") && !out.contains(n) { out.append(n) }
        }
        for h in request.headers where credentialHeaders.contains(h.name.lowercased()) { add(h.value) }
        for h in request.headers where !credentialHeaders.contains(h.name.lowercased()) { add(h.value) }
        add(request.url)
        return out
    }

    /// The request whose response handler sets `name` with `client.global.set`: the nearest one
    /// above `request`, else one below it.
    public static func producer(of name: String, in file: HTTPFile, for request: HTTPRequestDefinition) -> HTTPRequestDefinition? {
        func sets(_ r: HTTPRequestDefinition) -> Bool {
            guard r.index != request.index else { return false }
            let code = r.responseHandlers.compactMap(\.inlineCode).joined(separator: "\n")
            return globalSets(in: code).contains(name)
        }
        if let above = file.requests.filter({ $0.index < request.index }).last(where: sets) { return above }
        return file.requests.first { $0.index > request.index && sets($0) }
    }

    /// Names of `client.global.set("name", …)` calls.
    static func globalSets(in code: String) -> Set<String> {
        var names = Set<String>()
        var rest = code[...]
        while let r = rest.range(of: "client.global.set(") {
            rest = rest[r.upperBound...]
            let trimmed = rest.drop { $0 == " " }
            guard let quote = trimmed.first, quote == "\"" || quote == "'" else { continue }
            let body = trimmed.dropFirst()
            if let close = body.firstIndex(of: quote) { names.insert(String(body[..<close])) }
        }
        return names
    }
}
