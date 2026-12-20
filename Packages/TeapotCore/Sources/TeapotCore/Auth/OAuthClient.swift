import CryptoKit
import Foundation
import Security

/// Tokens returned by a token endpoint.
public struct OAuthToken: Codable, Hashable, Sendable {
    public var accessToken: String
    public var tokenType: String?
    public var refreshToken: String?
    public var idToken: String?
    public var scope: String?
    public var expiresAt: Date?
    public var obtainedAt: Date

    public init(accessToken: String, tokenType: String? = "Bearer", refreshToken: String? = nil, idToken: String? = nil,
                scope: String? = nil, expiresAt: Date? = nil, obtainedAt: Date = Date()) {
        self.accessToken = accessToken
        self.tokenType = tokenType
        self.refreshToken = refreshToken
        self.idToken = idToken
        self.scope = scope
        self.expiresAt = expiresAt
        self.obtainedAt = obtainedAt
    }

    /// Expired (or expiring within `leeway` seconds). Tokens without `expires_in` never expire here.
    public func isExpired(now: Date = Date(), leeway: TimeInterval = 30) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt.timeIntervalSince(now) <= leeway
    }

    /// From a token endpoint JSON response.
    public static func from(json: OrderedJSON, now: Date, previous: OAuthToken? = nil) throws -> OAuthToken {
        guard let access = json["access_token"]?.scalarText, !access.isEmpty else {
            throw OAuthError.invalidResponse("no access_token in the token response")
        }
        var t = OAuthToken(accessToken: access, tokenType: json["token_type"]?.scalarText, obtainedAt: now)
        // A refresh response may omit refresh_token / id_token: keep the previous ones.
        t.refreshToken = json["refresh_token"]?.scalarText ?? previous?.refreshToken
        t.idToken = json["id_token"]?.scalarText ?? previous?.idToken
        t.scope = json["scope"]?.scalarText ?? previous?.scope
        if let e = json["expires_in"]?.scalarText.flatMap(Double.init) { t.expiresAt = now.addingTimeInterval(e) }
        return t
    }
}

public enum OAuthError: Error, Equatable, CustomStringConvertible {
    /// RFC 6749 §5.2 error response.
    case server(code: String, description: String?, status: Int)
    case invalidResponse(String)
    case missingConfiguration(String)
    case stateMismatch
    case authorizationDenied(String)
    case deviceCodeExpired
    case cancelled
    case notSignedIn(String)
    case unsupported(String)
    /// The redirect URI's port is taken by another app (never replaced by another port).
    case portInUse(Int)
    /// No redirect arrived at the loopback listener in time.
    case timedOut

    public var description: String {
        switch self {
        case .server(let code, let d, let status): "Token endpoint returned \(status) \(code)" + (d.map { ": \($0)" } ?? "")
        case .invalidResponse(let s): "Invalid response: \(s)"
        case .missingConfiguration(let s): "Missing configuration: \(s)"
        case .stateMismatch: "The authorization response state does not match the request (possible CSRF)"
        case .authorizationDenied(let s): "Authorization failed: \(s)"
        case .deviceCodeExpired: "The device code expired before the user signed in"
        case .cancelled: "Sign-in was cancelled"
        case .notSignedIn(let id): "Not signed in to \"\(id)\" (Acquire Automatically is off) — sign in from Auth Profiles"
        case .unsupported(let s): s
        case .portInUse(let p): "Port \(p) is in use (another app is listening). Stop it or change the redirect URI in the profile."
        case .timedOut: "Sign-in timed out: no redirect arrived"
        }
    }
}

/// RFC 7636 code verifier / challenge.
public enum PKCEGenerator {
    static let unreserved = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// 64 characters from the unreserved set (43…128 allowed).
    public static func makeVerifier(length: Int = 64) -> String {
        var bytes = [UInt8](repeating: 0, count: length)
        _ = SecRandomCopyBytes(kSecRandomDefault, length, &bytes)
        return String(bytes.map { unreserved[Int($0) % unreserved.count] })
    }

    public static func challenge(for verifier: String, method: AuthConfig.PKCE.Method = .s256) -> String {
        switch method {
        case .plain: verifier
        case .s256: Base64URL.encode(Data(SHA256.hash(data: Data(verifier.utf8))))
        }
    }

    public static func makeState() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Base64URL.encode(Data(bytes))
    }
}

public enum Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ string: String) -> Data? {
        var s = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard !s.contains("=") || s.hasSuffix("=") else { return nil }
        s = s.replacingOccurrences(of: "=", with: "")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }
}

/// `.well-known/openid-configuration`.
public struct OIDCDiscovery: Hashable, Sendable {
    public var issuer: String?
    public var authorizationEndpoint: URL?
    public var tokenEndpoint: URL?
    public var deviceAuthorizationEndpoint: URL?
    public var jwksURI: URL?
    public var userinfoEndpoint: URL?
    public var scopesSupported: [String] = []
    public var endSessionEndpoint: URL?
    public var revocationEndpoint: URL?
    public var codeChallengeMethodsSupported: [String] = []
    public var grantTypesSupported: [String] = []

    public init(json: OrderedJSON) {
        func url(_ k: String) -> URL? { json[k]?.stringValue.flatMap(URL.init(string:)) }
        issuer = json["issuer"]?.stringValue
        authorizationEndpoint = url("authorization_endpoint")
        tokenEndpoint = url("token_endpoint")
        deviceAuthorizationEndpoint = url("device_authorization_endpoint")
        jwksURI = url("jwks_uri")
        userinfoEndpoint = url("userinfo_endpoint")
        if case .array(let a)? = json["scopes_supported"] { scopesSupported = a.compactMap(\.stringValue) }
        endSessionEndpoint = url("end_session_endpoint")
        revocationEndpoint = url("revocation_endpoint")
        if case .array(let a)? = json["code_challenge_methods_supported"] { codeChallengeMethodsSupported = a.compactMap(\.stringValue) }
        if case .array(let a)? = json["grant_types_supported"] { grantTypesSupported = a.compactMap(\.stringValue) }
    }

    /// `https://id.example/realms/x` → `https://id.example/realms/x/.well-known/openid-configuration`.
    public static func discoveryURL(forIssuer issuer: String) -> URL? {
        if issuer.contains("/.well-known/") { return URL(string: issuer) }
        var s = issuer
        while s.hasSuffix("/") { s.removeLast() }
        return URL(string: s + "/.well-known/openid-configuration")
    }
}

/// RFC 8628 device authorization response.
public struct DeviceAuthorization: Hashable, Sendable {
    public var deviceCode: String
    public var userCode: String
    public var verificationURI: URL
    public var verificationURIComplete: URL?
    public var expiresAt: Date
    public var interval: TimeInterval
}

/// A prepared authorization-code request: open `url`, then hand the redirect to `code(from:)`.
public struct AuthorizationCodeRequest: Hashable, Sendable {
    public var url: URL
    public var state: String
    public var codeVerifier: String?
    public var redirectURL: URL

    /// Validates the redirect (state, error) and returns the authorization code.
    public func code(from callback: URL) throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let error = value("error") {
            throw OAuthError.authorizationDenied([error, value("error_description")].compactMap { $0 }.joined(separator: ": "))
        }
        guard value("state") == state else { throw OAuthError.stateMismatch }
        guard let code = value("code"), !code.isEmpty else { throw OAuthError.invalidResponse("no code in the redirect") }
        return code
    }
}

/// Talks to authorization servers: discovery, token endpoint grants, device flow.
public final class OAuthClient: Sendable {
    let session: URLSession
    public let now: @Sendable () -> Date
    /// Waits between device-flow polls (injected so tests don't sleep).
    public let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(configuration: URLSessionConfiguration = .ephemeral,
                now: @escaping @Sendable () -> Date = { Date() },
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration)
        self.now = now
        self.sleep = sleep
    }

    deinit { session.invalidateAndCancel() }

    // MARK: Discovery

    public func discover(_ url: URL) async throws -> OIDCDiscovery {
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw OAuthError.invalidResponse("discovery returned \(status)") }
        return OIDCDiscovery(json: try OrderedJSON.parse(data))
    }

    /// Fills missing endpoints from discovery (when the config has a discovery URL / issuer).
    public func resolvingEndpoints(_ config: AuthConfig) async throws -> AuthConfig {
        guard let d = config.discoveryURL else { return config }
        let needs = config.tokenURL == nil || (config.grantType == .authorizationCode && config.authURL == nil)
            || (config.grantType == .deviceAuthorization && config.deviceAuthURL == nil)
        guard needs else { return config }
        let disc = try await discover(d)
        var c = config
        c.tokenURL = c.tokenURL ?? disc.tokenEndpoint
        c.authURL = c.authURL ?? disc.authorizationEndpoint
        c.deviceAuthURL = c.deviceAuthURL ?? disc.deviceAuthorizationEndpoint
        return c
    }

    // MARK: Authorization code

    public static func authorizationRequest(_ config: AuthConfig, state: String = PKCEGenerator.makeState(),
                                            verifier: String? = nil) throws -> AuthorizationCodeRequest {
        guard let authURL = config.authURL else { throw OAuthError.missingConfiguration("Auth URL") }
        guard let clientID = config.clientID else { throw OAuthError.missingConfiguration("Client ID") }
        var comps = URLComponents(url: authURL, resolvingAgainstBaseURL: false)!
        var items = comps.queryItems ?? []
        items += [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: config.effectiveRedirectURL.absoluteString),
        ]
        if let scope = config.scope { items.append(URLQueryItem(name: "scope", value: scope)) }
        items.append(URLQueryItem(name: "state", value: state))
        var codeVerifier: String?
        if let pkce = config.pkce {
            let v = verifier ?? pkce.verifier ?? PKCEGenerator.makeVerifier()
            codeVerifier = v
            items.append(URLQueryItem(name: "code_challenge", value: PKCEGenerator.challenge(for: v, method: pkce.method)))
            items.append(URLQueryItem(name: "code_challenge_method", value: pkce.method.rawValue))
        }
        for p in config.customParameters where p.use != .tokenRequest {
            items += p.values.map { URLQueryItem(name: p.name, value: $0) }
        }
        comps.queryItems = items
        // `+` is legal in a query but many servers read it as a space.
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return AuthorizationCodeRequest(url: comps.url!, state: state, codeVerifier: codeVerifier, redirectURL: config.effectiveRedirectURL)
    }

    public func exchangeCode(_ code: String, request: AuthorizationCodeRequest, config: AuthConfig) async throws -> OAuthToken {
        var form = [("grant_type", "authorization_code"), ("code", code), ("redirect_uri", request.redirectURL.absoluteString)]
        if let v = request.codeVerifier { form.append(("code_verifier", v)) }
        return try await tokenRequest(config, form: form)
    }

    // MARK: Other grants

    public func clientCredentials(_ config: AuthConfig) async throws -> OAuthToken {
        var form = [("grant_type", "client_credentials")]
        if let s = config.scope { form.append(("scope", s)) }
        return try await tokenRequest(config, form: form)
    }

    public func password(_ config: AuthConfig) async throws -> OAuthToken {
        guard let u = config.username else { throw OAuthError.missingConfiguration("Username") }
        var form = [("grant_type", "password"), ("username", u), ("password", config.password ?? "")]
        if let s = config.scope { form.append(("scope", s)) }
        return try await tokenRequest(config, form: form)
    }

    public func refresh(_ token: OAuthToken, config: AuthConfig) async throws -> OAuthToken {
        guard let rt = token.refreshToken else { throw OAuthError.invalidResponse("no refresh token") }
        var form = [("grant_type", "refresh_token"), ("refresh_token", rt)]
        if let s = config.scope { form.append(("scope", s)) }
        return try await tokenRequest(config, form: form, previous: token)
    }

    // MARK: Device authorization (RFC 8628)

    public func startDeviceAuthorization(_ config: AuthConfig) async throws -> DeviceAuthorization {
        guard let url = config.deviceAuthURL else { throw OAuthError.missingConfiguration("Device Auth URL") }
        var form: [(String, String)] = []
        if let s = config.scope { form.append(("scope", s)) }
        let (json, status) = try await post(url, form: form, config: config)
        guard (200..<300).contains(status) else { throw Self.error(from: json, status: status) }
        guard let device = json["device_code"]?.scalarText, let user = json["user_code"]?.scalarText,
              let verification = (json["verification_uri"] ?? json["verification_url"])?.scalarText.flatMap(URL.init(string:)) else {
            throw OAuthError.invalidResponse("incomplete device authorization response")
        }
        let expires = json["expires_in"]?.scalarText.flatMap(Double.init) ?? 600
        return DeviceAuthorization(
            deviceCode: device, userCode: user, verificationURI: verification,
            verificationURIComplete: json["verification_uri_complete"]?.scalarText.flatMap(URL.init(string:)),
            expiresAt: now().addingTimeInterval(expires),
            interval: json["interval"]?.scalarText.flatMap(Double.init) ?? 5
        )
    }

    /// Polls the token endpoint until the user approves (handles `authorization_pending`, `slow_down`).
    public func pollDeviceToken(_ device: DeviceAuthorization, config: AuthConfig) async throws -> OAuthToken {
        var interval = device.interval
        while now() < device.expiresAt {
            try Task.checkCancellation()
            do {
                return try await tokenRequest(config, form: [
                    ("grant_type", "urn:ietf:params:oauth:grant-type:device_code"),
                    ("device_code", device.deviceCode),
                ])
            } catch OAuthError.server(let code, _, _) where code == "authorization_pending" {
                try await sleep(interval)
            } catch OAuthError.server(let code, _, _) where code == "slow_down" {
                interval += 5
                try await sleep(interval)
            } catch OAuthError.server(let code, _, _) where code == "expired_token" {
                throw OAuthError.deviceCodeExpired
            }
        }
        throw OAuthError.deviceCodeExpired
    }

    // MARK: Token endpoint

    func tokenRequest(_ config: AuthConfig, form: [(String, String)], previous: OAuthToken? = nil) async throws -> OAuthToken {
        guard let tokenURL = config.tokenURL else { throw OAuthError.missingConfiguration("Token URL") }
        var form = form
        for p in config.customParameters where p.use != .authRequest {
            form += p.values.map { (p.name, $0) }
        }
        let (json, status) = try await post(tokenURL, form: form, config: config)
        guard (200..<300).contains(status) else { throw Self.error(from: json, status: status) }
        return try OAuthToken.from(json: json, now: now(), previous: previous)
    }

    private func post(_ url: URL, form: [(String, String)], config: AuthConfig) async throws -> (OrderedJSON, Int) {
        var form = form
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let clientID = config.clientID {
            switch config.clientCredentials {
            case .basic where config.clientSecret != nil:
                let pair = "\(Self.formEncode(clientID)):\(Self.formEncode(config.clientSecret!))"
                req.setValue("Basic " + Data(pair.utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
            case .inBody:
                form.append(("client_id", clientID))
                if let s = config.clientSecret { form.append(("client_secret", s)) }
            default:
                form.append(("client_id", clientID))
            }
        }
        for h in config.customHeaders where h.use != .authRequest {
            for v in h.values { req.addValue(v, forHTTPHeaderField: h.name) }
        }
        req.httpBody = Data(form.map { "\(Self.formEncode($0.0))=\(Self.formEncode($0.1))" }.joined(separator: "&").utf8)
        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? OrderedJSON.parse(data)) ?? .object([])
        if json.objectPairs == nil || (json.objectPairs?.isEmpty ?? true), (200..<300).contains(status) {
            throw OAuthError.invalidResponse("token endpoint did not return JSON")
        }
        return (json, status)
    }

    static func error(from json: OrderedJSON, status: Int) -> OAuthError {
        .server(code: json["error"]?.scalarText ?? "http_\(status)", description: json["error_description"]?.scalarText, status: status)
    }

    /// `application/x-www-form-urlencoded` (RFC 6749 Appendix B).
    static func formEncode(_ s: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._* ")
        return (s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s).replacingOccurrences(of: " ", with: "+")
    }
}
