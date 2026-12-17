import Foundation

/// Auth profiles from an OpenAPI document's `components.securitySchemes`:
/// - `openIdConnect` → Authorization Code + PKCE through discovery;
/// - `oauth2` flows → Authorization Code / Client Credentials / Password (`implicit`: unsupported);
/// - `http bearer` / `apiKey` → a token variable (a secret in the Keychain) and the header,
///   query parameter or cookie that carries it.
/// The client ID is not part of OpenAPI: `x-client-id` when the spec has it, else `{{clientId}}`.
public enum AuthProfileDerivation {
    public enum Kind: Hashable, Sendable {
        case openIDConnect(discoveryURL: String)
        case oauth2(grant: String)
        /// A static token: `{{variable}}` sent as `Authorization: Bearer …`, or as an API key.
        case tokenVariable(location: OpenAPIParameter.Location, name: String, prefix: String)
        case unsupported(String)
    }

    public struct Suggestion: Hashable, Sendable, Identifiable {
        /// The scheme key: also the profile id (`$auth.token("keycloakBearer")`).
        public var id: String
        public var kind: Kind
        /// The `Security.Auth` entry for `http-client.env.json` (nil for token variables).
        public var entry: OrderedJSON?
        /// The client ID still has to be entered (no `x-client-id`).
        public var needsClientID: Bool
        /// For token variables: the variable holding the secret.
        public var variable: String?
        public var note: String?

        /// "This API uses OpenID Connect – Set up sign-in".
        public var bannerTitle: String {
            switch kind {
            case .openIDConnect: "This API uses OpenID Connect"
            case .oauth2(let grant): "This API uses OAuth 2 (\(grant))"
            case .tokenVariable(let location, let name, _):
                location == .header && name.caseInsensitiveCompare("Authorization") == .orderedSame ? "This API uses a bearer token" : "This API uses an API key (\(location.rawValue) \(name))"
            case .unsupported(let why): why
            }
        }

        /// What a request of an operation needing the scheme sends.
        public var credential: (location: OpenAPIParameter.Location, name: String, value: String)? {
            switch kind {
            case .openIDConnect, .oauth2:
                return (.header, "Authorization", "Bearer {{$auth.token(\"\(id)\")}}")
            case .tokenVariable(let location, let name, let prefix):
                return (location, name, prefix + "{{\(variable ?? id)}}")
            case .unsupported:
                return nil
            }
        }
    }

    public static func suggestions(for document: OpenAPIDocument) -> [Suggestion] {
        document.securitySchemes.map { suggestion(for: $0, requiredScopes: requiredScopes(of: $0.name, in: document)) }
    }

    /// The union of scopes `security` requirements (document and operations) ask for.
    public static func requiredScopes(of scheme: String, in document: OpenAPIDocument) -> [String] {
        var seen = Set<String>(), out: [String] = []
        let lists = document.security + document.operations.flatMap { $0.security ?? [] }
        for req in lists {
            for entry in req.entries where entry.name == scheme {
                for s in entry.scopes where seen.insert(s).inserted { out.append(s) }
            }
        }
        return out
    }

    public static func suggestion(for scheme: OpenAPISecurityScheme, requiredScopes: [String] = []) -> Suggestion {
        let x = scheme.extensions
        let clientID = x["x-client-id"].flatMap { $0.isEmpty ? nil : $0 }
        let defaultScopes = x["x-scopes-default"].map { $0.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init) }
        let pkceExtension = (x["x-usePkce"] ?? x["x-pkce"]).map { !["false", "no", "0"].contains($0.lowercased()) }
        var pairs: [(String, OrderedJSON)] = [("Type", .string("OAuth2"))]
        func finish(_ kind: Kind, scopes: [String], pkce: Bool) -> Suggestion {
            if !scopes.isEmpty { pairs.append(("Scope", .string(scopes.joined(separator: " ")))) }
            pairs.append(("Client ID", .string(clientID ?? "{{clientId}}")))
            if pkce { pairs.append(("PKCE", .object([("Code Challenge Method", .string("S256"))]))) }
            var params: [(String, OrderedJSON)] = []
            if let a = x["x-audience"], !a.isEmpty { params.append(("audience", .string(a))) }
            if !params.isEmpty { pairs.append(("Custom Request Parameters", .object(params))) }
            return Suggestion(id: scheme.name, kind: kind, entry: .object(pairs), needsClientID: clientID == nil, variable: nil, note: nil)
        }
        switch scheme.kind {
        case .openIdConnect(let url):
            pairs += [("Grant Type", .string("Authorization Code")), ("Discovery URL", .string(url)),
                      ("Redirect URL", .string(RedirectURIChoice.default(for: RedirectURIChoice.current).absoluteString))]
            var scopes = defaultScopes ?? (["openid"] + requiredScopes.filter { $0 != "openid" })
            if !scopes.contains("openid") { scopes.insert("openid", at: 0) }
            return finish(.openIDConnect(discoveryURL: url), scopes: scopes, pkce: pkceExtension ?? true)
        case .oauth2(let flows):
            let order = ["authorizationCode", "clientCredentials", "password"]
            guard let flow = order.lazy.compactMap({ k in flows.first { $0.kind == k } }).first else {
                let note = flows.contains { $0.kind == "implicit" }
                    ? "The implicit flow is not supported (it is deprecated); ask for Authorization Code + PKCE"
                    : "No supported OAuth 2 flow"
                return Suggestion(id: scheme.name, kind: .unsupported(note), entry: nil, needsClientID: false, variable: nil, note: note)
            }
            let scopes = defaultScopes ?? (requiredScopes.isEmpty ? flow.scopes.map(\.key) : requiredScopes)
            switch flow.kind {
            case "authorizationCode":
                pairs.append(("Grant Type", .string("Authorization Code")))
                if let a = flow.authorizationURL { pairs.append(("Auth URL", .string(a))) }
                if let t = flow.tokenURL { pairs.append(("Token URL", .string(t))) }
                pairs.append(("Redirect URL", .string(RedirectURIChoice.default(for: RedirectURIChoice.current).absoluteString)))
                // Public clients use PKCE unless the spec says otherwise.
                return finish(.oauth2(grant: "Authorization Code"), scopes: scopes, pkce: pkceExtension ?? true)
            case "clientCredentials":
                pairs.append(("Grant Type", .string("Client Credentials")))
                if let t = flow.tokenURL { pairs.append(("Token URL", .string(t))) }
                pairs.append(("Client Secret", .string("{{clientSecret}}")))
                return finish(.oauth2(grant: "Client Credentials"), scopes: scopes, pkce: false)
            default:
                pairs.append(("Grant Type", .string("Password")))
                if let t = flow.tokenURL { pairs.append(("Token URL", .string(t))) }
                pairs += [("Username", .string("{{username}}")), ("Password", .string("{{password}}"))]
                return finish(.oauth2(grant: "Password"), scopes: scopes, pkce: false)
            }
        case .http(let s, _) where s.lowercased() == "bearer":
            let variable = x["x-tokenName"] ?? scheme.name + "Token"
            return Suggestion(id: scheme.name, kind: .tokenVariable(location: .header, name: "Authorization", prefix: "Bearer "),
                              entry: nil, needsClientID: false, variable: variable, note: nil)
        case .apiKey(let name, let location):
            let variable = x["x-tokenName"] ?? scheme.name
            return Suggestion(id: scheme.name, kind: .tokenVariable(location: location, name: name, prefix: ""),
                              entry: nil, needsClientID: false, variable: variable, note: nil)
        default:
            return Suggestion(id: scheme.name, kind: .unsupported(scheme.summary + " is not set up automatically"), entry: nil,
                              needsClientID: false, variable: nil, note: nil)
        }
    }

    /// The alternatives (OR) an operation offers, each a set of schemes applied together (AND).
    public static func alternatives(for operation: OpenAPIOperation, in document: OpenAPIDocument) -> [[String]] {
        (operation.security ?? document.security).map { $0.entries.map(\.name) }.filter { !$0.isEmpty }
    }
}
