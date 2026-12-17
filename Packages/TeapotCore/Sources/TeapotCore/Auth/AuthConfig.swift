import Foundation

/// One JetBrains `Security.Auth` configuration from `http-client.env.json`:
///
/// ```json
/// "dev": {
///   "Security": {
///     "Auth": {
///       "teapot": {
///         "Type": "OAuth2",
///         "Grant Type": "Authorization Code",
///         "Auth URL": "https://id.teapot.example/authorize",
///         "Token URL": "https://id.teapot.example/token",
///         "Client ID": "teapot-cli",
///         "Scope": "openid profile",
///         "Redirect URL": "http://127.0.0.1:41800/callback",
///         "PKCE": true
///       } } } }
/// ```
///
/// Used in requests as `{{$auth.token("teapot")}}` / `{{$auth.idToken("teapot")}}`.
/// Values may contain `{{variables}}` (e.g. `"Password": "{{password}}"`).
/// Teapot extension: `"Issuer"` (or `"Discovery URL"`) fills missing endpoints from
/// `<issuer>/.well-known/openid-configuration`.
public struct AuthConfig: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable { case oauth2 = "OAuth2", mock = "Mock" }

    public enum GrantType: String, Hashable, Sendable, CaseIterable {
        case authorizationCode = "Authorization Code"
        case clientCredentials = "Client Credentials"
        case password = "Password"
        case deviceAuthorization = "Device Authorization"
        case implicit = "Implicit"
    }

    public enum ClientCredentialsMode: String, Hashable, Sendable {
        case basic, inBody = "in body", none
    }

    public enum ParameterUse: String, Hashable, Sendable {
        case everywhere = "Everywhere"
        case authRequest = "In Auth Request"
        case tokenRequest = "In Token Request"
    }

    public struct CustomValue: Hashable, Sendable {
        public var name: String
        public var values: [String]
        public var use: ParameterUse
    }

    public struct PKCE: Hashable, Sendable {
        public enum Method: String, Hashable, Sendable { case s256 = "S256", plain }
        public var method: Method = .s256
        /// Fixed verifier from the config; generated per sign-in when `nil`.
        public var verifier: String?
    }

    public var id: String
    public var kind: Kind
    public var grantType: GrantType?
    public var authURL: URL?
    public var tokenURL: URL?
    public var deviceAuthURL: URL?
    public var discoveryURL: URL?
    public var clientID: String?
    public var clientSecret: String?
    public var clientCredentials: ClientCredentialsMode = .basic
    public var redirectURL: URL?
    public var scope: String?
    public var pkce: PKCE?
    public var username: String?
    public var password: String?
    public var useIDToken = false
    public var acquireAutomatically = true
    public var openCompleteURI = false
    public var customParameters: [CustomValue] = []
    public var customHeaders: [CustomValue] = []
    /// `"Type": "Mock"` tokens.
    /// OpenID Connect sign-out (`end_session_endpoint`; from discovery when not set).
    public var endSessionURL: URL?
    /// Where the IdP returns after sign-out (`dev.sagan.teapot:/oauth/logout`).
    public var postLogoutRedirectURL: URL?
    /// A private browser session for sign-in (no shared cookies; Teapot extension).
    public var ephemeralSession = false

    public var mockToken: String?
    public var mockIDToken: String?
    /// Problems found while reading the config (shown in the Auth profiles UI).
    public var issues: [String] = []

    /// Default when no `Redirect URL` is configured: a loopback listener (RFC 8252 §7.3).
    /// Without a Redirect URL: the Mac listens on a fixed loopback port (older profiles were
    /// registered with it); iOS cannot receive loopback redirects, so it uses the app's scheme.
    #if os(iOS)
    public static let defaultRedirectURL = RedirectURIChoice.customScheme
    #else
    public static let defaultRedirectURL = URL(string: "http://127.0.0.1:41800/callback")!
    #endif

    public init(id: String, kind: Kind = .oauth2) {
        self.id = id
        self.kind = kind
    }

    /// Parses a config; every string goes through `resolve` (for `{{variables}}`).
    public static func parse(id: String, json: OrderedJSON, resolve: (String) -> String = { $0 }) -> AuthConfig {
        func str(_ key: String) -> String? {
            guard let v = json[key]?.scalarText else { return nil }
            let r = resolve(v).trimmingCharacters(in: .whitespacesAndNewlines)
            return r.isEmpty ? nil : r
        }
        func url(_ key: String) -> URL? {
            str(key).flatMap { URL(string: $0) }
        }
        func bool(_ key: String) -> Bool? {
            if let b = json[key]?.boolValue { return b }
            if let s = str(key)?.lowercased() { return s == "true" ? true : s == "false" ? false : nil }
            return nil
        }

        var c = AuthConfig(id: id, kind: (str("Type")?.lowercased() == "mock") ? .mock : .oauth2)
        if let t = str("Type"), !["oauth2", "mock"].contains(t.lowercased()) {
            c.issues.append("Unsupported Type \"\(t)\"")
        }
        if let g = str("Grant Type") {
            c.grantType = GrantType.allCases.first { $0.rawValue.caseInsensitiveCompare(g) == .orderedSame }
            if c.grantType == nil { c.issues.append("Unknown Grant Type \"\(g)\"") }
        }
        c.authURL = url("Auth URL")
        c.tokenURL = url("Token URL")
        c.deviceAuthURL = url("Device Auth URL")
        if let d = url("Discovery URL") {
            c.discoveryURL = d
        } else if let issuer = str("Issuer") {
            c.discoveryURL = OIDCDiscovery.discoveryURL(forIssuer: issuer)
        }
        c.clientID = str("Client ID")
        c.clientSecret = str("Client Secret")
        if let mode = str("Client Credentials")?.lowercased() {
            c.clientCredentials = ClientCredentialsMode(rawValue: mode) ?? .basic
        }
        c.redirectURL = url("Redirect URL")
        c.scope = str("Scope")
        if let p = json["PKCE"] {
            switch p {
            case .bool(true): c.pkce = PKCE()
            case .object:
                var pk = PKCE()
                if let m = p["Code Challenge Method"]?.scalarText?.lowercased() {
                    pk.method = (m == "plain") ? .plain : .s256
                }
                pk.verifier = p["Code Verifier"]?.scalarText.map(resolve).flatMap { $0.isEmpty ? nil : $0 }
                c.pkce = pk
            default: break
            }
        }
        c.username = str("Username")
        c.password = str("Password")
        c.useIDToken = bool("Use ID Token") ?? false
        c.acquireAutomatically = bool("Acquire Automatically") ?? true
        c.openCompleteURI = bool("Open Complete URI") ?? false
        c.customParameters = customValues(json["Custom Request Parameters"], resolve: resolve)
        c.customHeaders = customValues(json["Custom Request Headers"], resolve: resolve)
        c.endSessionURL = url("End Session URL")
        c.postLogoutRedirectURL = url("Post Logout Redirect URL")
        c.ephemeralSession = bool("Ephemeral Session") ?? false
        c.mockToken = str("Token")
        c.mockIDToken = str("ID Token")

        if c.kind == .oauth2 {
            if c.grantType == nil, str("Grant Type") == nil { c.issues.append("Grant Type is missing") }
            if c.clientID == nil { c.issues.append("Client ID is missing") }
            if c.grantType == .implicit { c.issues.append("Implicit grant is not supported (use Authorization Code + PKCE)") }
        }
        return c
    }

    private static func customValues(_ json: OrderedJSON?, resolve: (String) -> String) -> [CustomValue] {
        (json?.objectPairs ?? []).compactMap { name, value in
            switch value {
            case .array(let items):
                return CustomValue(name: name, values: items.compactMap(\.scalarText).map(resolve), use: .everywhere)
            case .object:
                let use = value["Use"]?.scalarText.flatMap { ParameterUse(rawValue: $0) } ?? .everywhere
                let v = value["Value"]
                let values: [String]
                if case .array(let items)? = v { values = items.compactMap(\.scalarText).map(resolve) } else { values = v?.scalarText.map { [resolve($0)] } ?? [] }
                return CustomValue(name: name, values: values, use: use)
            default:
                return value.scalarText.map { CustomValue(name: name, values: [resolve($0)], use: .everywhere) }
            }
        }
    }

    public var effectiveRedirectURL: URL { redirectURL ?? Self.defaultRedirectURL }

    /// Changing any of these invalidates cached tokens.
    public var fingerprint: String {
        [kind.rawValue, grantType?.rawValue ?? "", tokenURL?.absoluteString ?? "", discoveryURL?.absoluteString ?? "",
         clientID ?? "", scope ?? "", username ?? ""].joined(separator: "|")
    }

    /// Human-readable summary (Auth profiles list).
    public var summary: String {
        if kind == .mock { return "Mock token" }
        return [grantType?.rawValue ?? "OAuth 2", scope.map { "scope \($0)" }].compactMap { $0 }.joined(separator: " · ")
    }
}

/// `$auth.token("id")` / `$auth.idToken("id")` inside `{{…}}`.
public struct AuthCall: Hashable, Sendable {
    public enum Kind: String, Sendable, Hashable { case token, idToken }
    public var kind: Kind
    public var id: String

    public init(kind: Kind, id: String) {
        self.kind = kind
        self.id = id
    }

    /// Parses `$auth.token("name")`, `$auth.token('name')` or `$auth.idToken(name)`.
    public init?(variable: String) {
        let s = variable.trimmingCharacters(in: .whitespaces)
        guard s.hasPrefix("$auth."), let (fn, args) = DynamicVariables.call(s), args.count == 1 else { return nil }
        switch fn {
        case "$auth.token": kind = .token
        case "$auth.idToken": kind = .idToken
        default: return nil
        }
        var arg = args[0]
        if arg.count >= 2, let f = arg.first, f == arg.last, f == "\"" || f == "'" { arg = String(arg.dropFirst().dropLast()) }
        guard !arg.isEmpty else { return nil }
        id = arg
    }

    public var key: String { "\(kind.rawValue):\(id)" }

    /// Every `$auth.*` call inside `{{…}}` in `text`.
    public static func calls(in text: String) -> [AuthCall] {
        var seen = Set<AuthCall>()
        return VariableResolver.variableNames(in: text).compactMap(AuthCall.init(variable:)).filter { seen.insert($0).inserted }
    }
}
