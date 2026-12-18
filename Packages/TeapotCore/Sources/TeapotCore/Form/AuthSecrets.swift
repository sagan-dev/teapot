import Foundation

/// Literal secrets in the Auth tab's signing directives (`# @oauth1`, `# @aws-sigv4`). A value typed
/// or pasted into a secret field is not written into the `.http` file as it is: the tab offers to
/// keep it in the environment's secrets (Keychain or the private env file, M4) and writes
/// `{{name}}` into the request instead.
public enum AuthSecrets {
    /// One secret key of a directive and the variable name it would get.
    public struct Field: Hashable, Sendable {
        public var key: String
        public var label: String
        public var suggestedName: String
    }

    /// The keys holding secrets (identifiers such as consumerKey, accessKey and region are not).
    public static func fields(of auth: RequestAuth) -> [Field] {
        switch auth {
        case .oauth1:
            return [Field(key: "consumerSecret", label: "Consumer secret", suggestedName: "consumerSecret"),
                    Field(key: "token", label: "Token", suggestedName: "oauthToken"),
                    Field(key: "tokenSecret", label: "Token secret", suggestedName: "oauthTokenSecret")]
        case .awsSigV4:
            return [Field(key: "secretKey", label: "Secret key", suggestedName: "awsSecretKey"),
                    Field(key: "sessionToken", label: "Session token", suggestedName: "awsSessionToken")]
        default:
            return []
        }
    }

    public static func field(_ key: String, of auth: RequestAuth) -> Field? {
        fields(of: auth).first { $0.key == key }
    }

    /// A value that holds a secret as written: something besides `{{variables}}` and spaces.
    public static func isLiteral(_ value: String) -> Bool {
        var rest = value
        while let open = rest.range(of: "{{"), let close = rest.range(of: "}}", range: open.upperBound..<rest.endIndex) {
            rest.removeSubrange(open.lowerBound..<close.upperBound)
        }
        return !rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The secret fields of `auth` whose current value is literal (already in the file).
    public static func literalFields(of auth: RequestAuth) -> [Field] {
        guard let pairs = auth.tagPairs else { return [] }
        return fields(of: auth).filter { pairs.value($0.key).map(isLiteral) ?? false }
    }

    /// `base`, or `base2`, `base3`… when `base` already names a different value.
    public static func uniqueName(_ base: String, value: String, existing: [String: String]) -> String {
        guard let current = existing[base], current != value else { return base }
        var n = 2
        while let other = existing["\(base)\(n)"], other != value { n += 1 }
        return "\(base)\(n)"
    }

    /// No spaces, braces or quotes, and not a `$dynamic` name (as the Variables tool).
    public static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("$") && name.rangeOfCharacter(from: CharacterSet(charactersIn: "{}\" \t")) == nil
    }

    /// `auth` with `key` pointing at `{{name}}`.
    public static func referencing(_ auth: RequestAuth, key: String, name: String) -> RequestAuth {
        switch auth {
        case .oauth1(let p): return .oauth1(p.setting(key, "{{\(name)}}"))
        case .awsSigV4(let p): return .awsSigV4(p.setting(key, "{{\(name)}}"))
        default: return auth
        }
    }

    /// Stores `value` as `name` in `env` (Keychain or private file) and returns the request's
    /// text with `{{name}}` in its place. The value is written to the store first, so a failure
    /// leaves the file untouched.
    public static func move(value: String, key: String, name: String, env: String, location: EnvironmentStore.Location,
                            requestIndex: Int, in text: String, store: inout EnvironmentStore, secrets: SecretStore) throws -> String {
        precondition(location != .publicFile, "secrets never go to the committed env file")
        guard isValidName(name) else { throw MoveError.invalidName(name) }
        guard let form = RequestForm(text: text, requestIndex: requestIndex) else { throw MoveError.noRequest }
        let tags = HTTPFileParser().parse(text).requests[safeIndex: requestIndex]?.tags ?? [:]
        let auth = RequestAuth(headers: form.headers, tags: tags)
        guard field(key, of: auth) != nil else { throw MoveError.notASecretField(key) }
        try store.set(value, name: name, env: env, location: location, secrets: secrets)
        let target = referencing(auth, key: key, name: name)
        return try RequestFormEditor.apply(target.edits(from: form.headers, tags: tags), toRequest: requestIndex, in: text)
    }

    public enum MoveError: Error, Equatable, CustomStringConvertible {
        case invalidName(String)
        case noRequest
        case notASecretField(String)

        public var description: String {
            switch self {
            case .invalidName(let n): "“\(n)” is not a variable name"
            case .noRequest: "The request is no longer in the file"
            case .notASecretField(let k): "\(k) is not a secret field"
            }
        }
    }
}

extension RequestAuth {
    /// The `key=value` pairs of a signing directive.
    public var tagPairs: [AuthTagPair]? {
        switch self {
        case .oauth1(let p), .awsSigV4(let p): p
        default: nil
        }
    }
}
