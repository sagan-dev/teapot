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
        /// Run `requestIndex` (its handler sets `variable`), then the request again.
        case rerun(requestIndex: Int, name: String, variable: String)
        /// Refresh (or sign in to) the auth profile, then send.
        case refreshProfile(String)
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
    public static func check(request: HTTPRequestDefinition, in file: HTTPFile, tokens: [OutgoingJWT], lastStatus: Int?,
                             now: Date = Date()) -> Finding? {
        let reason: Reason
        if let expired = tokens.lazy.compactMap({ t -> (OutgoingJWT, Date)? in
            guard let jwt = try? JWT(t.token), case .expired = jwt.timeValidity(now: now), let at = jwt.expiresAt else { return nil }
            return (t, at)
        }).first {
            reason = .expired(location: expired.0.locationText, at: expired.1)
        } else if lastStatus == 401, carriesCredentials(request) || !tokens.isEmpty {
            reason = .unauthorized
        } else {
            return nil
        }
        if let profile = profileID(in: request) {
            return Finding(reason: reason, fix: .refreshProfile(profile), variable: nil)
        }
        let names = tokenVariables(in: request)
        for name in names {
            if let p = producer(of: name, in: file, for: request) {
                return Finding(reason: reason, fix: .rerun(requestIndex: p.index, name: p.displayName, variable: name), variable: name)
            }
        }
        return Finding(reason: reason, fix: nil, variable: names.first)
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
