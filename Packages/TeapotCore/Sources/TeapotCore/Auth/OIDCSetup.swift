import Foundation

/// Redirect URIs for interactive sign-in. Register them at the IdP:
/// - Mac: `http://127.0.0.1/callback` (any port, RFC 8252; never `localhost`) or a fixed port;
/// - iPad / iPhone (and the Mac when chosen): `dev.sagan.teapot:/oauth/callback`.
public enum RedirectURIChoice {
    public enum Platform: Sendable { case macOS, iOS }

    public static let customScheme = URL(string: "dev.sagan.teapot:/oauth/callback")!
    public static let postLogout = URL(string: "dev.sagan.teapot:/oauth/logout")!
    public static let appScheme = "dev.sagan.teapot"

    /// The Redirect URL a new OpenID Connect profile gets.
    public static func `default`(for platform: Platform) -> URL {
        switch platform {
        case .macOS: URL(string: "http://127.0.0.1/callback")!
        case .iOS: customScheme
        }
    }

    public static var current: Platform {
        #if os(iOS)
        .iOS
        #else
        .macOS
        #endif
    }

    public enum Kind: Equatable, Sendable {
        /// `http://127.0.0.1[:port]/…`; nil port = any free port.
        case loopback(port: Int?)
        /// `dev.sagan.teapot:/…` (or another app scheme): `ASWebAuthenticationSession` returns it.
        case customScheme(String)
        case unsupported(String)
    }

    public static func kind(of url: URL, on platform: Platform = current) -> Kind {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "http" {
            switch url.host?.lowercased() {
            case "127.0.0.1", "[::1]", "::1":
                return platform == .iOS
                    ? .unsupported("iPad and iPhone cannot receive loopback redirects; use \(customScheme.absoluteString)")
                    : .loopback(port: url.port)
            case "localhost":
                return .unsupported("Use http://127.0.0.1 instead of localhost (RFC 8252); many IdPs reject localhost")
            default:
                return .unsupported("An http redirect must go to 127.0.0.1")
            }
        }
        if scheme == "https" { return .unsupported("https redirects need a web server; use \(customScheme.absoluteString)") }
        if scheme.isEmpty { return .unsupported("The Redirect URL has no scheme") }
        return .customScheme(scheme)
    }

    /// `http://127.0.0.1/callback` + 53122 → `http://127.0.0.1:53122/callback`.
    public static func withPort(_ url: URL, port: Int) -> URL {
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

    public init(issuer: String, clientID: String, redirectURL: URL = RedirectURIChoice.default(for: RedirectURIChoice.current)) {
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
        if case .customScheme = RedirectURIChoice.kind(of: redirectURL, on: .macOS) {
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
