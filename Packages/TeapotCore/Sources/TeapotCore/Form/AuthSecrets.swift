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

    /// Stores `value` as `name` in `env` (Keychain or private file), saves the env files and the
    /// `.http` file, and returns the request's new text with `{{name}}` in place of the value.
    ///
    /// One transaction: the new text is made in memory first, then the secret is stored, then
    /// `saveStore` and `writeFile` run. If any step throws, `store` and the secret store are put
    /// back (the item's previous value, or none) and the error is rethrown, so a failed move
    /// never reports success and never leaves a stray secret behind.
    /// A `name` that already holds a different value (in `env`, the shared values or `alsoDefined`,
    /// e.g. the file's `@variables`) is refused instead of overwritten.
    public static func move(value: String, key: String, name: String, env: String, location: EnvironmentStore.Location,
                            requestIndex: Int, in text: String, alsoDefined: [String: String] = [:],
                            store: inout EnvironmentStore, secrets: SecretStore,
                            saveStore: (EnvironmentStore) throws -> Void = { _ in },
                            writeFile: (String) throws -> Void = { _ in }) throws -> Moved {
        guard location != .publicFile else { throw MoveError.publicFile }
        guard isValidName(name) else { throw MoveError.invalidName(name) }
        guard let form = RequestForm(text: text, requestIndex: requestIndex) else { throw MoveError.noRequest }
        let tags = HTTPFileParser().parse(text).requests[safeIndex: requestIndex]?.tags ?? [:]
        let auth = RequestAuth(headers: form.headers, tags: tags)
        guard field(key, of: auth) != nil else { throw MoveError.notASecretField(key) }
        let newText = try RequestFormEditor.apply(referencing(auth, key: key, name: name).edits(from: form.headers, tags: tags),
                                                  toRequest: requestIndex, in: text)

        let defined = store.variables(for: env == EnvironmentSet.sharedKey ? nil : env, secrets: secrets)
            .merging(alsoDefined) { a, _ in a }
        if let current = defined[name], current != value { throw MoveError.nameTaken(name) }
        // The same value under that name already: only the reference is written, and the caller
        // is told where the value is still plain text (it was not moved).
        let storeValue = defined[name] == nil
        var stillPlainIn: [String] = []
        if !storeValue {
            if alsoDefined[name] != nil { stillPlainIn.append("the .http file's @variables") }
            for e in Set([env, EnvironmentSet.sharedKey]) {
                if case .value? = store.publicDocument?.entry(name, in: e) { stillPlainIn.append(EnvironmentSet.publicFileName) }
                if case .value? = store.privateDocument?.entry(name, in: e) { stillPlainIn.append(EnvironmentSet.privateFileName) }
            }
        }

        let before = store
        let account = store.account(env: env, name: name)
        let previousSecret: String?? = storeValue && location != .privateFile ? .some(try secrets.read(account: account)) : .none
        func rollBack(savedStore: Bool) {
            store = before
            if savedStore { try? saveStore(before) }
            if case .some(let previous) = previousSecret {
                if let previous {
                    if case .keychain(let sync) = location { try? secrets.write(previous, account: account, synchronizable: sync) }
                } else {
                    try? secrets.delete(account: account)
                }
            }
        }
        if storeValue {
            do {
                try store.set(value, name: name, env: env, location: location, secrets: secrets)
                try saveStore(store)
            } catch {
                rollBack(savedStore: false)
                throw error
            }
        }
        do {
            try writeFile(newText)
        } catch {
            if storeValue { rollBack(savedStore: true) }
            throw error
        }
        return Moved(text: newText, stillPlainIn: Array(Set(stillPlainIn)).sorted())
    }

    public struct Moved: Sendable, Equatable {
        /// The request's text with `{{name}}`.
        public var text: String
        /// Where the same value is still written as plain text (the name already held it there):
        /// the `.http` file's `@variables`, `http-client.env.json`, the private env file.
        public var stillPlainIn: [String]
    }

    public enum MoveError: Error, Equatable, CustomStringConvertible {
        case invalidName(String)
        case nameTaken(String)
        case publicFile
        case noRequest
        case notASecretField(String)

        public var description: String {
            switch self {
            case .invalidName(let n): "“\(n)” is not a variable name"
            case .nameTaken(let n): "“\(n)” already holds another value. Pick another name (or change that variable in Variables)."
            case .publicFile: "Secrets do not go into the shared env file"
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
