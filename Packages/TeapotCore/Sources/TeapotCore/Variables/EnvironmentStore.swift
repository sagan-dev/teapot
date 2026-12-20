import Foundation

/// A variable kept in the Keychain. In `http-client.private.env.json` it is written as
///
/// ```json
/// { "dev": { "token": { "keychain": true } } }
/// ```
///
/// (`"keychain": "icloud"` = synchronised through iCloud Keychain). The file stays valid
/// JSON, so the JetBrains client can still open it — it just sees an object instead of the value.
public struct SecretReference: Hashable, Sendable {
    public var synchronizable: Bool

    public init(synchronizable: Bool = false) { self.synchronizable = synchronizable }

    public static func parse(_ value: OrderedJSON) -> SecretReference? {
        guard case .object = value, let flag = value["keychain"] else { return nil }
        switch flag {
        case .bool(true): return SecretReference(synchronizable: false)
        case .string(let s) where s.lowercased() == "icloud": return SecretReference(synchronizable: true)
        default: return nil
        }
    }

    public var json: OrderedJSON {
        .object([("keychain", synchronizable ? .string("icloud") : .bool(true))])
    }
}

/// One `http-client(.private).env.json`, edited in place: a change rewrites only the member it
/// touches (`JSONTextEditor`), so indentation, spacing and key order of the rest of the file are
/// kept. A document without a source text (a new file) is written with a 2-space indent.
public struct EnvironmentDocument: Hashable, Sendable {
    public enum Kind: String, Sendable, Hashable { case publicFile, privateFile }

    public enum Entry: Hashable, Sendable {
        case value(String)
        case secret(SecretReference)
    }

    /// JetBrains keeps OAuth configurations under this key; it is not a variable.
    public static let securityKey = "Security"
    /// Objects under these keys configure the client (OAuth, TLS, proxy) and are not variables.
    public static let configurationKeys: Set<String> = [securityKey, "SSLConfiguration", "Proxy"]

    public var kind: Kind
    public var root: OrderedJSON {
        didSet { if !isPatching { source = nil } }
    }
    /// The file's text as read and patched since; nil once the document is only a JSON value.
    private var source: String?
    private var isPatching = false

    public init(kind: Kind, root: OrderedJSON = .object([])) {
        self.kind = kind
        self.root = root
    }

    public init(kind: Kind, text: String) throws {
        let root = try OrderedJSON.parse(text)
        guard case .object = root else { throw EnvironmentError.notAnObject }
        self.init(kind: kind, root: root)
        source = text
    }

    /// Changes `root` and, when possible, the source text with a minimal patch. The patched text
    /// must parse back to the new root; otherwise the document is formatted as a whole.
    private mutating func edit(_ change: (inout OrderedJSON) -> Void, patch: (String) -> String?) {
        let old = source
        isPatching = true
        change(&root)
        isPatching = false
        if let old, let patched = patch(old), (try? OrderedJSON.parse(patched)) == root {
            source = patched
        } else {
            source = nil
        }
    }

    public var fileName: String {
        kind == .publicFile ? EnvironmentSet.publicFileName : EnvironmentSet.privateFileName
    }

    /// Environment names in file order (without `$shared`).
    public var environmentNames: [String] {
        (root.objectPairs ?? []).compactMap { k, v in
            k != EnvironmentSet.sharedKey && v.objectPairs != nil ? k : nil
        }
    }

    /// Variables of `env` (`$shared` allowed) in file order. `null` values and the
    /// `Security` section are skipped.
    public func entries(in env: String) -> [(name: String, entry: Entry)] {
        guard let pairs = root[env]?.objectPairs else { return [] }
        return pairs.compactMap { name, value in
            if Self.configurationKeys.contains(name), value.objectPairs != nil { return nil }
            if let ref = SecretReference.parse(value) { return (name, .secret(ref)) }
            guard let text = value.scalarText else { return nil }
            return (name, .value(text))
        }
    }

    public func entry(_ name: String, in env: String) -> Entry? {
        entries(in: env).first { $0.name == name }?.entry
    }

    public mutating func set(_ value: OrderedJSON, name: String, in env: String) {
        edit({ root in
            var envObject = root[env] ?? .object([])
            if envObject.objectPairs == nil { envObject = .object([]) }
            envObject[name] = value
            root[env] = envObject
        }, patch: { JSONTextEditor.setting(value, at: [env, name], in: $0) })
    }

    public mutating func setString(_ value: String, name: String, in env: String) {
        set(.string(value), name: name, in: env)
    }

    /// Removes the variable; returns whether it existed.
    @discardableResult
    public mutating func remove(_ name: String, in env: String) -> Bool {
        guard var envObject = root[env], envObject[name] != nil else { return false }
        envObject[name] = nil
        edit({ $0[env] = envObject }, patch: { JSONTextEditor.removing(at: [env, name], in: $0) })
        return true
    }

    public mutating func addEnvironment(_ name: String) {
        guard root[name] == nil else { return }
        edit({ $0[name] = .object([]) }, patch: { JSONTextEditor.setting(.object([]), at: [name], in: $0) })
    }

    /// `Security.Auth` entries of `env` (id → JSON object).
    public func authEntries(in env: String) -> [(String, OrderedJSON)] {
        root[env]?[Self.securityKey]?["Auth"]?.objectPairs ?? []
    }

    public mutating func setAuthEntry(_ value: OrderedJSON?, id: String, in env: String) {
        let path = [env, Self.securityKey, "Auth", id]
        edit({ root in
            var envObject = root[env] ?? .object([])
            var security = envObject[Self.securityKey] ?? .object([])
            var auth = security["Auth"] ?? .object([])
            auth[id] = value
            security["Auth"] = auth
            envObject[Self.securityKey] = security
            root[env] = envObject
        }, patch: { text in
            value.map { JSONTextEditor.setting($0, at: path, in: text) } ?? JSONTextEditor.removing(at: path, in: text)
        })
    }

    /// The file contents: the patched source text, or the document formatted with a 2-space indent.
    public var text: String { source ?? root.formatted() + "\n" }
}

/// Where a variable value comes from (Variables screen "Source" column).
public enum VariableSource: String, Sendable, Hashable, CaseIterable {
    case script = "script"
    case fileVariable = "file @var"
    case privateEnv = "private.env.json"
    case keychain = "Keychain"
    case publicEnv = "env.json"
    case global = "global"
}

/// Both environment files of a workspace folder plus the Keychain items they reference.
public struct EnvironmentStore: Sendable {
    public var directory: URL?
    public var publicDocument: EnvironmentDocument?
    public var privateDocument: EnvironmentDocument?
    /// Stable id used in Keychain accounts (`<id>/<env>/<name>`); kept in `.teapot/workspace.json`.
    public var workspaceID: String
    private var workspaceIDIsNew: Bool
    /// A subfolder's store (`EnvironmentScopes`): its Keychain id derives from the opened folder's.
    public internal(set) var isSubfolder = false
    /// `.teapot/workspace.json` does not exist yet (`save()` writes it with the first Keychain value).
    public var isWorkspaceIDNew: Bool { workspaceIDIsNew }

    public static let workspaceFileName = "workspace.json"

    public init(publicDocument: EnvironmentDocument? = nil, privateDocument: EnvironmentDocument? = nil,
                workspaceID: String = UUID().uuidString.lowercased(), directory: URL? = nil) {
        self.publicDocument = publicDocument
        self.privateDocument = privateDocument
        self.workspaceID = workspaceID
        self.directory = directory
        workspaceIDIsNew = false
    }

    /// Reads both files from `directory` (missing files are fine; malformed files throw).
    public static func load(from directory: URL) throws -> EnvironmentStore {
        func doc(_ kind: EnvironmentDocument.Kind) throws -> EnvironmentDocument? {
            let name = kind == .publicFile ? EnvironmentSet.publicFileName : EnvironmentSet.privateFileName
            let url = directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            do {
                return try EnvironmentDocument(kind: kind, text: String(contentsOf: url, encoding: .utf8))
            } catch {
                throw EnvironmentError.invalidFile(name: name, underlying: String(describing: error))
            }
        }
        var store = EnvironmentStore(publicDocument: try doc(.publicFile), privateDocument: try doc(.privateFile), directory: directory)
        let idURL = workspaceFileURL(in: directory)
        if let data = try? Data(contentsOf: idURL), let json = try? OrderedJSON.parse(data), let id = json["id"]?.stringValue, !id.isEmpty {
            store.workspaceID = id
        } else {
            store.workspaceIDIsNew = true
        }
        return store
    }

    public static func workspaceFileURL(in directory: URL) -> URL {
        directory.appendingPathComponent(CollectionsConfig.directoryName, isDirectory: true).appendingPathComponent(workspaceFileName)
    }

    public var documents: [EnvironmentDocument] { [publicDocument, privateDocument].compactMap { $0 } }

    /// Environment names: public file order first, then private-only ones.
    public var environmentNames: [String] {
        var seen = Set<String>()
        return documents.flatMap(\.environmentNames).filter { seen.insert($0).inserted }
    }

    public func account(env: String, name: String) -> String { "\(workspaceID)/\(env)/\(name)" }

    // MARK: Values

    /// One definition of a variable in one place.
    public struct Definition: Hashable, Sendable {
        public var name: String
        /// `nil` when a Keychain item is missing or unreadable.
        public var value: String?
        public var source: VariableSource
        /// `$shared` or the environment name.
        public var env: String
        public var isSecret: Bool { source == .keychain }
        public var synchronizable = false
        public var error: String?
        /// The folder of the env files (relative to the opened folder, "" = the opened folder);
        /// set by `EnvironmentChain`. A `$shared` definition of a folder is a collection variable.
        public var folder: String?
    }

    /// Definitions for `env` from highest to lowest priority:
    /// private env > public env > private `$shared` > public `$shared`.
    /// Keychain references take the place of the private (or public) entry that holds them.
    public func definitions(for env: String?, secrets: SecretStore) -> [Definition] {
        (env.map { definitions(in: $0, secrets: secrets) } ?? []) + definitions(in: EnvironmentSet.sharedKey, secrets: secrets)
    }

    /// Definitions of one scope (an environment or `$shared`): private file first.
    public func definitions(in scope: String, secrets: SecretStore) -> [Definition] {
        var out: [Definition] = []
        for doc in [privateDocument, publicDocument].compactMap({ $0 }) {
            for (name, entry) in doc.entries(in: scope) {
                switch entry {
                case .value(let v):
                    out.append(Definition(name: name, value: v, source: doc.kind == .privateFile ? .privateEnv : .publicEnv, env: scope))
                case .secret(let ref):
                    var d = Definition(name: name, value: nil, source: .keychain, env: scope, synchronizable: ref.synchronizable)
                    do {
                        d.value = try secrets.read(account: account(env: scope, name: name))
                        if d.value == nil { d.error = "Not in Keychain on this Mac" }
                    } catch {
                        d.error = String(describing: error)
                    }
                    out.append(d)
                }
            }
        }
        return out
    }

    /// The flat `name → value` map of an environment (what requests see).
    public func variables(for env: String?, secrets: SecretStore) -> [String: String] {
        Self.flatten(definitions(for: env, secrets: secrets))
    }

    /// Values that must never appear in history, console output or exports:
    /// Keychain values and everything in the private file.
    public func secretValues(for env: String?, secrets: SecretStore) -> [String] {
        Self.secretValues(of: definitions(for: env, secrets: secrets))
    }

    /// `name → value` of definitions listed highest priority first.
    static func flatten(_ definitions: [Definition]) -> [String: String] {
        var result: [String: String] = [:]
        for d in definitions.reversed() {
            if let v = d.value { result[d.name] = v }
        }
        return result
    }

    static func secretValues(of definitions: [Definition]) -> [String] {
        definitions.filter { $0.source == .keychain || $0.source == .privateEnv }.compactMap(\.value)
    }

    /// Classic `EnvironmentSet` view (Keychain references resolved) for every environment.
    public func environmentSet(secrets: SecretStore) -> EnvironmentSet {
        var envs: [String: [String: String]] = [:]
        for name in environmentNames {
            envs[name] = variables(for: name, secrets: secrets)
        }
        return EnvironmentSet(environments: envs, shared: variables(for: nil, secrets: secrets))
    }

    // MARK: Editing

    public enum Location: Hashable, Sendable {
        case publicFile
        case privateFile
        case keychain(synchronizable: Bool)
    }

    /// Sets `name` in `env` at `location`. Keychain values are written to the store and the
    /// private file keeps a `{"keychain": true}` reference. A definition of the same name in
    /// another location of the same scope is removed, so exactly one place holds it.
    public mutating func set(_ value: String, name: String, env: String, location: Location, secrets: SecretStore) throws {
        try removeEverywhere(name, env: env, secrets: secrets, keepKeychain: location != .publicFile && location != .privateFile)
        switch location {
        case .publicFile:
            var doc = publicDocument ?? EnvironmentDocument(kind: .publicFile)
            doc.setString(value, name: name, in: env)
            publicDocument = doc
        case .privateFile:
            var doc = privateDocument ?? EnvironmentDocument(kind: .privateFile)
            doc.setString(value, name: name, in: env)
            privateDocument = doc
        case .keychain(let sync):
            try secrets.write(value, account: account(env: env, name: name), synchronizable: sync)
            var doc = privateDocument ?? EnvironmentDocument(kind: .privateFile)
            doc.set(SecretReference(synchronizable: sync).json, name: name, in: env)
            privateDocument = doc
        }
    }

    /// Changes the value in whichever place currently defines `name` in `env` (private file wins).
    public mutating func update(_ value: String, name: String, env: String, secrets: SecretStore) throws {
        if let entry = privateDocument?.entry(name, in: env) {
            if case .secret(let ref) = entry {
                try secrets.write(value, account: account(env: env, name: name), synchronizable: ref.synchronizable)
            } else {
                privateDocument?.setString(value, name: name, in: env)
            }
        } else if let entry = publicDocument?.entry(name, in: env) {
            if case .secret(let ref) = entry {
                try secrets.write(value, account: account(env: env, name: name), synchronizable: ref.synchronizable)
            } else {
                publicDocument?.setString(value, name: name, in: env)
            }
        } else {
            try set(value, name: name, env: env, location: .publicFile, secrets: secrets)
        }
    }

    public mutating func remove(_ name: String, env: String, secrets: SecretStore) throws {
        try removeEverywhere(name, env: env, secrets: secrets, keepKeychain: false)
    }

    private mutating func removeEverywhere(_ name: String, env: String, secrets: SecretStore, keepKeychain: Bool) throws {
        let hadSecret = documents.contains { doc in
            if case .secret = doc.entry(name, in: env) { true } else { false }
        }
        publicDocument?.remove(name, in: env)
        privateDocument?.remove(name, in: env)
        if hadSecret, !keepKeychain {
            try secrets.delete(account: account(env: env, name: name))
        }
    }

    /// "Move to Keychain": the value of `name` in the private file goes to the Keychain and the
    /// file keeps only the reference.
    public mutating func moveToKeychain(_ name: String, env: String, synchronizable: Bool = false, secrets: SecretStore) throws {
        guard case .value(let v)? = privateDocument?.entry(name, in: env) ?? publicDocument?.entry(name, in: env) else { return }
        try set(v, name: name, env: env, location: .keychain(synchronizable: synchronizable), secrets: secrets)
    }

    /// Back from the Keychain into the private file (the Keychain item is deleted).
    public mutating func moveToPrivateFile(_ name: String, env: String, secrets: SecretStore) throws {
        guard let value = try secrets.read(account: account(env: env, name: name)) else { return }
        try set(value, name: name, env: env, location: .privateFile, secrets: secrets)
        try secrets.delete(account: account(env: env, name: name))
    }

    /// Every private-file value of every scope (candidates for "Move all to Keychain").
    public var privatePlainValues: [(env: String, name: String)] {
        guard let doc = privateDocument else { return [] }
        return ([EnvironmentSet.sharedKey] + doc.environmentNames).flatMap { env in
            doc.entries(in: env).compactMap { name, entry in
                if case .value = entry { (env, name) } else { nil }
            }
        }
    }

    public mutating func addEnvironment(_ name: String) {
        var doc = publicDocument ?? EnvironmentDocument(kind: .publicFile)
        doc.addEnvironment(name)
        publicDocument = doc
    }

    /// Writes both files (and `.teapot/workspace.json` once a Keychain reference exists).
    public mutating func save() throws {
        guard let directory else { return }
        for doc in documents {
            try doc.text.write(to: directory.appendingPathComponent(doc.fileName), atomically: true, encoding: .utf8)
        }
        if hasSecretReferences, !isSubfolder { try persistWorkspaceID() }
    }

    /// Whether a file holds a `{"keychain": …}` reference.
    public var hasSecretReferences: Bool {
        documents.contains { doc in
            ([EnvironmentSet.sharedKey] + doc.environmentNames).contains { env in
                doc.entries(in: env).contains { if case .secret = $0.entry { true } else { false } }
            }
        }
    }

    /// Writes `.teapot/workspace.json` if the id is not on disk yet (a subfolder's Keychain item
    /// needs the opened folder's id to stay the same).
    public mutating func persistWorkspaceID() throws {
        guard let directory, workspaceIDIsNew, !isSubfolder else { return }
        do {
            let url = Self.workspaceFileURL(in: directory)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try OrderedJSON.object([("id", .string(workspaceID))]).formatted().appending("\n")
                .write(to: url, atomically: true, encoding: .utf8)
            workspaceIDIsNew = false
        }
    }

    // MARK: Auth

    /// `Security.Auth` configurations visible in `env`: public entries with private keys
    /// merged over them (so a Client Secret can live in the private file).
    public func authConfigurations(for env: String?) -> [(id: String, json: OrderedJSON)] {
        guard let env else { return [] }
        var ordered: [(String, OrderedJSON)] = []
        for doc in [publicDocument, privateDocument].compactMap({ $0 }) {
            for (id, json) in doc.authEntries(in: env) {
                if let i = ordered.firstIndex(where: { $0.0 == id }) {
                    var merged = ordered[i].1
                    for (k, v) in json.objectPairs ?? [] { merged[k] = v }
                    ordered[i].1 = merged
                } else {
                    ordered.append((id, json))
                }
            }
        }
        return ordered.map { (id: $0.0, json: $0.1) }
    }
}
