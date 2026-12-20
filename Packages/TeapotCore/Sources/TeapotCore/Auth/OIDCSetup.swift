import Foundation

/// Redirect URIs for interactive sign-in. A profile's `Redirect URL` is sent as `redirect_uri`
/// exactly as written, and Teapot listens on its host and port (all platforms):
/// - `http://localhost:3000` (default for new profiles), `http://127.0.0.1:<port>`,
///   `http://[::1]:<port>`, with or without a path;
/// - the same without a port = any free port (RFC 8252 §7.3; e.g. Keycloak accepts it);
/// - `dev.sagan.teapot:/oauth/callback`: the app's own scheme, as a fallback.
public enum RedirectURIChoice {
    /// What a new profile gets: what most IdP clients already have registered for web dev.
    public static let standard = URL(string: "http://localhost:3000")!
    /// "Any free port" turned off on a port-less URI.
    public static let standardPort = 3000
    public static let customScheme = URL(string: "dev.sagan.teapot:/oauth/callback")!
    public static let postLogout = URL(string: "dev.sagan.teapot:/oauth/logout")!
    public static let appScheme = "dev.sagan.teapot"

    public enum Kind: Equatable, Sendable {
        /// `http://localhost|127.0.0.1|[::1][:port]/…`; nil port = any free port.
        case loopback(port: Int?)
        /// `dev.sagan.teapot:/…`: `ASWebAuthenticationSession` returns it.
        case customScheme(String)
        case unsupported(String)
    }

    /// `localhost`, `127.0.0.1`, `::1` (Foundation drops the brackets of `[::1]`).
    static func loopbackHost(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "http", let host = url.host?.lowercased() else { return nil }
        let h = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return ["localhost", "127.0.0.1", "::1"].contains(h) ? h : nil
    }

    public static func kind(of url: URL) -> Kind {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "http" {
            guard loopbackHost(url) != nil else {
                return .unsupported("An http redirect URI must go to localhost, 127.0.0.1 or [::1]")
            }
            if url.query != nil || url.fragment != nil { return .unsupported("A redirect URI has no query or fragment") }
            return .loopback(port: url.port)
        }
        if scheme == "https" { return .unsupported("https redirects need a web server; use http://localhost:\(standardPort)") }
        if scheme.isEmpty { return .unsupported("The redirect URI has no scheme") }
        if scheme != appScheme { return .unsupported("Only http://localhost:<port> or \(customScheme.absoluteString) can return to Teapot") }
        return .customScheme(scheme)
    }

    /// Why `text` cannot be a profile's redirect URI (nil = fine). A loopback URI needs a port
    /// unless the profile listens on any free port.
    public static func problem(with text: String, anyPort: Bool = false) -> String? {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, let url = URL(string: t) else { return "Enter a URI such as \(standard.absoluteString)" }
        switch kind(of: url) {
        case .loopback(nil) where !anyPort: return "Add the port registered at the provider, e.g. \(standard.absoluteString)"
        case .loopback(let p?) where anyPort: return "Any free port: remove :\(p)"
        case .loopback(let p?) where !(1...65535).contains(p): return "Port \(p) is out of range"
        case .unsupported(let why): return why
        default: return nil
        }
    }

    /// `http://127.0.0.1/callback` + 53122 → `http://127.0.0.1:53122/callback`; nil port drops it.
    public static func withPort(_ url: URL, port: Int?) -> URL {
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        c?.port = port
        return c?.url ?? url
    }
}

/// Keycloak: base URL + realm → issuer (`…/realms/<realm>`; old servers serve under `/auth`).
public enum KeycloakPreset {
    public static func issuer(baseURL: String, realm: String) -> String? {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let realm = realm.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !base.isEmpty, !realm.isEmpty, !realm.contains("/") else { return nil }
        if !base.contains("://") { base = "https://" + base }
        while base.hasSuffix("/") { base.removeLast() }
        // A pasted realm or issuer URL: keep what is before /realms/.
        if let r = base.range(of: "/realms/") { base = String(base[..<r.lowerBound]) }
        guard let url = URL(string: base), url.host != nil else { return nil }
        let encoded = realm.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? realm
        return "\(base)/realms/\(encoded)"
    }
}

/// "Sign in with OpenID Connect…": what the user enters plus what discovery found, written as an
/// auth profile of `http-client.env.json` (nothing secret: a client secret is a `{{variable}}`).
public struct OIDCProfileDraft: Hashable, Sendable {
    public var issuer: String
    public var clientID: String
    /// `{{name}}` of a private / Keychain variable, nil for public clients.
    public var clientSecretVariable: String?
    public var scope = "openid profile email"
    public var audience: String?
    /// Keycloak: `kc_idp_hint` (skip the IdP chooser).
    public var identityProviderHint: String?
    /// `prompt=login`: always ask for credentials.
    public var forceLogin = false
    public var ephemeralSession = false
    public var redirectURL: URL
    public var discovery: OIDCDiscovery?

    public init(issuer: String, clientID: String, redirectURL: URL = RedirectURIChoice.standard) {
        self.issuer = issuer
        self.clientID = clientID
        self.redirectURL = redirectURL
    }

    /// The scopes the server supports out of `wanted` (all of them when discovery lists none).
    public static func supportedScopes(_ wanted: [String], discovery: OIDCDiscovery?) -> [String] {
        guard let supported = discovery?.scopesSupported, !supported.isEmpty else { return wanted }
        return wanted.filter { supported.contains($0) }
    }

    public var usesPKCE: Bool {
        guard let methods = discovery?.codeChallengeMethodsSupported, !methods.isEmpty else { return true }
        return methods.contains("S256") || methods.contains("plain")
    }

    public var entry: OrderedJSON {
        var pairs: [(String, OrderedJSON)] = [
            ("Type", .string("OAuth2")),
            ("Grant Type", .string("Authorization Code")),
            ("Issuer", .string(issuer)),
        ]
        if let a = discovery?.authorizationEndpoint { pairs.append(("Auth URL", .string(a.absoluteString))) }
        if let t = discovery?.tokenEndpoint { pairs.append(("Token URL", .string(t.absoluteString))) }
        if let e = discovery?.endSessionEndpoint { pairs.append(("End Session URL", .string(e.absoluteString))) }
        pairs.append(("Client ID", .string(clientID)))
        if let s = clientSecretVariable { pairs.append(("Client Secret", .string("{{\(s)}}"))) }
        pairs.append(("Redirect URL", .string(redirectURL.absoluteString)))
        if case .customScheme = RedirectURIChoice.kind(of: redirectURL) {
            pairs.append(("Post Logout Redirect URL", .string(RedirectURIChoice.postLogout.absoluteString)))
        }
        let scopes = Self.supportedScopes(scope.split(separator: " ").map(String.init), discovery: discovery)
        if !scopes.isEmpty { pairs.append(("Scope", .string(scopes.joined(separator: " ")))) }
        if usesPKCE { pairs.append(("PKCE", .object([("Code Challenge Method", .string("S256"))]))) }
        var params: [(String, OrderedJSON)] = []
        if let a = audience, !a.isEmpty { params.append(("audience", .string(a))) }
        if let h = identityProviderHint, !h.isEmpty {
            params.append(("kc_idp_hint", .object([("Value", .string(h)), ("Use", .string("In Auth Request"))])))
        }
        if forceLogin { params.append(("prompt", .object([("Value", .string("login")), ("Use", .string("In Auth Request"))]))) }
        if !params.isEmpty { pairs.append(("Custom Request Parameters", .object(params))) }
        if ephemeralSession { pairs.append(("Ephemeral Session", .bool(true))) }
        return .object(pairs)
    }
}

/// "Signed in as …" from an ID token (or a JWT access token).
public enum TokenIdentity {
    public static func displayName(of token: String?) -> String? {
        guard let token, let jwt = try? JWT(token) else { return nil }
        for claim in ["preferred_username", "email", "name", "upn", "sub"] {
            if let v = jwt.payload[claim]?.stringValue, !v.isEmpty { return v }
        }
        return nil
    }
}

/// OpenID Connect RP-initiated logout.
public enum EndSession {
    public static func url(endpoint: URL, idToken: String?, clientID: String?, postLogoutRedirect: URL?) -> URL {
        var c = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        var items = c.queryItems ?? []
        if let idToken { items.append(URLQueryItem(name: "id_token_hint", value: idToken)) }
        if let clientID { items.append(URLQueryItem(name: "client_id", value: clientID)) }
        if let p = postLogoutRedirect { items.append(URLQueryItem(name: "post_logout_redirect_uri", value: p.absoluteString)) }
        c.queryItems = items
        return c.url ?? endpoint
    }
}
