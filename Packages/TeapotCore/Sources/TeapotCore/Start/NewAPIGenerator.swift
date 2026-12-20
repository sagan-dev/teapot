import Foundation

/// File ▸ New API…: what the user entered.
public struct NewAPISpec: Hashable, Sendable {
    public struct Environment: Hashable, Sendable {
        public var name: String
        public var baseURL: String
        public init(name: String, baseURL: String) {
            self.name = name
            self.baseURL = baseURL
        }
    }

    public enum OAuthGrant: String, Hashable, Sendable, CaseIterable {
        case clientCredentials = "Client Credentials"
        case authorizationCode = "Authorization Code + PKCE"
    }

    public struct OAuth: Hashable, Sendable {
        public var grant: OAuthGrant
        public var authURL: String
        public var tokenURL: String
        public var clientID: String
        public var clientSecret: String
        public var scope: String

        public init(grant: OAuthGrant = .clientCredentials, authURL: String = "", tokenURL: String = "", clientID: String = "",
                    clientSecret: String = "", scope: String = "") {
            self.grant = grant
            self.authURL = authURL
            self.tokenURL = tokenURL
            self.clientID = clientID
            self.clientSecret = clientSecret
            self.scope = scope
        }
    }

    public enum Auth: Hashable, Sendable {
        case none
        case bearer(token: String)
        case basic(username: String, password: String)
        case apiKey(header: String, value: String)
        case oauth2(OAuth)
    }

    /// Where secrets go: `http-client.private.env.json` or the Keychain (never the committed file).
    public enum SecretStorage: String, Hashable, Sendable, CaseIterable {
        case privateFile = "Private env file"
        case keychain = "Keychain"
    }

    public var name: String
    public var environments: [Environment]
    public var auth: Auth
    public var secretStorage: SecretStorage
    public var createOpenAPI: Bool
    /// Add `http-client.private.env.json` to `.gitignore` (offered in git repositories).
    public var addToGitignore: Bool
    /// The `.http` file and the spec go into a new folder named like the API (`TreeFolder.newName`);
    /// env files stay in the opened folder.
    public var ownFolder = false

    public init(name: String, environments: [Environment] = NewAPISpec.defaultEnvironments, auth: Auth = .none,
                secretStorage: SecretStorage = .privateFile, createOpenAPI: Bool = false, addToGitignore: Bool = true) {
        self.name = name
        self.environments = environments
        self.auth = auth
        self.secretStorage = secretStorage
        self.createOpenAPI = createOpenAPI
        self.addToGitignore = addToGitignore
    }

    public static let defaultEnvironments = [
        Environment(name: "dev", baseURL: ""), Environment(name: "staging", baseURL: ""), Environment(name: "prod", baseURL: ""),
    ]
}

/// The folder the API is created in, as far as the generator needs it.
public struct NewAPIContext: Sendable {
    /// Both env files as loaded (a missing file = nil document).
    public var store: EnvironmentStore
    /// Folder-relative paths of every file (for name clashes), compared case-insensitively.
    public var existingPaths: Set<String>
    /// The folder already has requests or specs: the URL variable is `<name>Url`, not `baseUrl`.
    public var hasOtherAPIs: Bool
    public var isGitRepository: Bool
    /// The folder's `.gitignore` (nil = none).
    public var gitignore: String?
    public var collections: CollectionsConfig

    public init(store: EnvironmentStore, existingPaths: Set<String> = [], hasOtherAPIs: Bool = false, isGitRepository: Bool = false,
                gitignore: String? = nil, collections: CollectionsConfig = CollectionsConfig()) {
        self.store = store
        self.existingPaths = existingPaths
        self.hasOtherAPIs = hasOtherAPIs
        self.isGitRepository = isGitRepository
        self.gitignore = gitignore
        self.collections = collections
    }
}

/// The files New API creates or changes, previewed before Create.
public struct NewAPIPlan: Sendable {
    public struct FileChange: Hashable, Sendable, Identifiable {
        public enum Kind: String, Hashable, Sendable { case create = "new", modify = "changed" }
        public var path: String
        public var kind: Kind
        public var before: String?
        public var after: String
        /// Written by `EnvironmentStore.save()` (env files, `.teapot/workspace.json`), not by `write`.
        public var writtenByEnvironmentStore: Bool
        public var note: String?
        public var id: String { path }
    }

    public var files: [FileChange]
    /// The edited env files (saving it writes both and the Keychain id file).
    public var store: EnvironmentStore
    /// Keychain items to write on Create: account → value.
    public var keychainItems: [(account: String, value: String)]
    public var urlVariable: String
    public var profileID: String?
    public var httpPath: String
    public var openAPIPath: String?
    public var notes: [String]

    /// Writes the plain files (`.http`, spec, `.gitignore`, collections config) into `folder`.
    /// Env files are saved by the caller through the store (after the Keychain items are written).
    public func writePlainFiles(to folder: URL) throws {
        for f in files where !f.writtenByEnvironmentStore {
            let url = folder.appendingPathComponent(f.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if f.kind == .create, FileManager.default.fileExists(atPath: url.path) {
                throw NewAPIGenerator.PlanError.exists(f.path)
            }
            try f.after.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

public enum NewAPIGenerator {
    public enum PlanError: Error, Hashable, Sendable, CustomStringConvertible {
        case missingName
        case noEnvironment
        case invalidEnvironment(String)
        case duplicateEnvironment(String)
        case invalidURL(String)
        case missing(String)
        case exists(String)

        public var description: String {
            switch self {
            case .missingName: "Enter the API's name."
            case .noEnvironment: "Add at least one environment."
            case .invalidEnvironment(let n): "\"\(n)\" cannot be an environment name."
            case .duplicateEnvironment(let n): "The environment \"\(n)\" is listed twice."
            case .invalidURL(let env): "The base URL of \(env) must be an http(s) URL (or {{variable}})."
            case .missing(let what): "Enter the \(what)."
            case .exists(let path): "\(path) already exists."
            }
        }
    }

    // MARK: Names

    /// `Kettle Fleet API` → `kettle-fleet-api` (file names, profile ids).
    public static func slug(_ name: String) -> String {
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }.map { String($0).folding(options: .diacriticInsensitive, locale: nil) }
        let s = words.joined(separator: "-")
        return s.isEmpty ? "api" : s
    }

    /// `Kettle Fleet` → `kettleFleet`, `CIDAS` → `cidas` (variable prefix).
    public static func variablePrefix(_ name: String) -> String {
        let words = name.split { !$0.isLetter && !$0.isNumber }.map { String($0).folding(options: .diacriticInsensitive, locale: nil) }
        guard let first = words.first else { return "api" }
        var s = first.lowercased()
        for w in words.dropFirst() { s += w.prefix(1).uppercased() + w.dropFirst().lowercased() }
        if s.first?.isNumber == true { s = "api" + s }
        return s
    }

    // MARK: Plan

    public static func plan(_ spec: NewAPISpec, context: NewAPIContext) throws -> NewAPIPlan {
        let name = spec.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.contains(where: { $0.isLetter || $0.isNumber }) else { throw PlanError.missingName }
        guard !spec.environments.isEmpty else { throw PlanError.noEnvironment }
        var seen = Set<String>()
        for env in spec.environments {
            let n = env.name.trimmingCharacters(in: .whitespaces)
            guard !n.isEmpty, n != EnvironmentSet.sharedKey, !EnvironmentDocument.configurationKeys.contains(n) else { throw PlanError.invalidEnvironment(n) }
            guard seen.insert(n).inserted else { throw PlanError.duplicateEnvironment(n) }
            let url = env.baseURL.trimmingCharacters(in: .whitespaces)
            let ok = url.hasPrefix("{{") || (URL(string: url).map { ["http", "https"].contains($0.scheme?.lowercased() ?? "") && $0.host() != nil } ?? false)
            guard ok else { throw PlanError.invalidURL(n) }
        }
        if case .oauth2(let o) = spec.auth {
            if o.tokenURL.trimmingCharacters(in: .whitespaces).isEmpty { throw PlanError.missing("token URL") }
            if o.grant == .authorizationCode, o.authURL.trimmingCharacters(in: .whitespaces).isEmpty { throw PlanError.missing("authorization URL") }
            if o.clientID.trimmingCharacters(in: .whitespaces).isEmpty { throw PlanError.missing("client ID") }
        }
        if case .apiKey(let header, _) = spec.auth, header.trimmingCharacters(in: .whitespaces).isEmpty { throw PlanError.missing("API key header name") }

        let slug = slug(name)
        let prefix = variablePrefix(name)
        let existing = Set(context.existingPaths.map { $0.lowercased() })
        let dir = spec.ownFolder ? TreeFolder.newName(for: name, existing: context.existingPaths) + "/" : ""
        let httpPath = dir + slug + ".http"
        if existing.contains(httpPath) { throw PlanError.exists(httpPath) }
        let openAPIPath = spec.createOpenAPI ? dir + slug + ".openapi.yaml" : nil
        if let p = openAPIPath, existing.contains(p) { throw PlanError.exists(p) }

        let urlVariable = context.hasOtherAPIs ? prefix + "Url" : "baseUrl"
        var notes: [String] = []
        var store = context.store
        let staging = InMemorySecretStore()
        var keychain: [(String, String)] = []
        let beforePublic = store.publicDocument?.text
        let beforePrivate = store.privateDocument?.text

        func setSecret(_ value: String, name: String, env: String) throws {
            if spec.secretStorage == .keychain, !value.isEmpty {
                try store.set(value, name: name, env: env, location: .keychain(synchronizable: false), secrets: staging)
                keychain.append((store.account(env: env, name: name), value))
            } else {
                try store.set(value, name: name, env: env, location: .privateFile, secrets: staging)
            }
        }

        // Base URLs: public file. Secrets: private file or Keychain.
        let envNames = spec.environments.map { $0.name.trimmingCharacters(in: .whitespaces) }
        for (env, envName) in zip(spec.environments, envNames) {
            try store.set(trimURL(env.baseURL), name: urlVariable, env: envName, location: .publicFile, secrets: staging)
        }
        var authLine: String?
        var profileID: String?
        var secretNames: [String] = []
        switch spec.auth {
        case .none:
            break
        case .bearer(let token):
            let v = prefix + "Token"
            authLine = "Authorization: Bearer {{\(v)}}"
            for env in envNames { try setSecret(token, name: v, env: env) }
            secretNames = [v]
        case .basic(let username, let password):
            let u = prefix + "Username", p = prefix + "Password"
            // JetBrains encodes `Basic <user> <password>` itself.
            authLine = "Authorization: Basic {{\(u)}} {{\(p)}}"
            for env in envNames {
                try store.set(username, name: u, env: env, location: .privateFile, secrets: staging)
                try setSecret(password, name: p, env: env)
            }
            secretNames = [u, p]
        case .apiKey(let header, let value):
            let v = prefix + "ApiKey"
            authLine = "\(header.trimmingCharacters(in: .whitespaces)): {{\(v)}}"
            for env in envNames { try setSecret(value, name: v, env: env) }
            secretNames = [v]
        case .oauth2(let o):
            let id = slug
            profileID = id
            authLine = "Authorization: Bearer {{$auth.token(\"\(id)\")}}"
            let secretVar = prefix + "ClientSecret"
            let hasSecret = o.grant == .clientCredentials || !o.clientSecret.isEmpty
            var pairs: [(String, OrderedJSON)] = [("Type", .string("OAuth2")), ("Grant Type", .string(o.grant == .clientCredentials ? "Client Credentials" : "Authorization Code"))]
            if o.grant == .authorizationCode { pairs.append(("Auth URL", .string(o.authURL.trimmingCharacters(in: .whitespaces)))) }
            pairs.append(("Token URL", .string(o.tokenURL.trimmingCharacters(in: .whitespaces))))
            pairs.append(("Client ID", .string(o.clientID.trimmingCharacters(in: .whitespaces))))
            if hasSecret { pairs.append(("Client Secret", .string("{{\(secretVar)}}"))) }
            if !o.scope.trimmingCharacters(in: .whitespaces).isEmpty { pairs.append(("Scope", .string(o.scope.trimmingCharacters(in: .whitespaces)))) }
            if o.grant == .authorizationCode {
                pairs.append(("Redirect URL", .string(RedirectURIChoice.standard.absoluteString)))
                pairs.append(("PKCE", .bool(true)))
            }
            for env in envNames {
                var doc = store.publicDocument ?? EnvironmentDocument(kind: .publicFile)
                doc.setAuthEntry(.object(pairs), id: id, in: env)
                store.publicDocument = doc
                if hasSecret { try setSecret(o.clientSecret, name: secretVar, env: env) }
            }
            if hasSecret { secretNames = [secretVar] }
        }
        if !secretNames.isEmpty, spec.secretStorage == .keychain, keychain.isEmpty {
            notes.append("No secret entered: the private env file gets empty values to fill in later.")
        }

        // The .http file.
        var lines = [
            "# \(name) — started with 418 Teapot (New API)",
            "# Syntax: \(NewHTTPFile.syntaxURL)",
            "# {{\(urlVariable)}} comes from http-client.env.json (\(envNames.joined(separator: ", "))).",
        ]
        if !secretNames.isEmpty {
            lines.append("# Secrets live in http-client.private.env.json or the Keychain, never in http-client.env.json.")
        }
        lines += ["", "### \(name) – first request", "GET {{\(urlVariable)}}/", "Accept: application/json"]
        if let authLine { lines.append(authLine) }
        let http = lines.joined(separator: "\n") + "\n"

        var files: [NewAPIPlan.FileChange] = [
            .init(path: httpPath, kind: .create, before: nil, after: http, writtenByEnvironmentStore: false, note: "The starter request"),
        ]
        if let openAPIPath {
            files.append(.init(path: openAPIPath, kind: .create, before: nil,
                               after: openAPISkeleton(name: name, environments: Array(zip(envNames, spec.environments.map { trimURL($0.baseURL) })), auth: spec.auth),
                               writtenByEnvironmentStore: false, note: "OpenAPI 3.1 skeleton: shows up under Collections"))
        }
        if let doc = store.publicDocument {
            files.append(.init(path: EnvironmentSet.publicFileName, kind: beforePublic == nil ? .create : .modify, before: beforePublic,
                               after: doc.text, writtenByEnvironmentStore: true, note: "Base URLs" + (profileID != nil ? " and the OAuth profile" : "") + " (commit this)"))
        }
        if let doc = store.privateDocument, doc.text != beforePrivate {
            files.append(.init(path: EnvironmentSet.privateFileName, kind: beforePrivate == nil ? .create : .modify, before: beforePrivate,
                               after: doc.text, writtenByEnvironmentStore: true,
                               note: keychain.isEmpty ? "Secrets (never commit)" : "Keychain references (the values go to the Keychain)"))
        }
        if !keychain.isEmpty, store.isWorkspaceIDNew {
            files.append(.init(path: CollectionsConfig.directoryName + "/" + EnvironmentStore.workspaceFileName, kind: .create, before: nil,
                               after: OrderedJSON.object([("id", .string(store.workspaceID))]).formatted() + "\n",
                               writtenByEnvironmentStore: true, note: "Keychain id of this folder"))
        }
        let privateExists = store.privateDocument != nil
        if context.isGitRepository, spec.addToGitignore, privateExists {
            let before = context.gitignore ?? ""
            let after = GitIgnore.appending([EnvironmentSet.privateFileName], to: before)
            if after != before {
                files.append(.init(path: ".gitignore", kind: context.gitignore == nil ? .create : .modify, before: context.gitignore,
                                   after: after, writtenByEnvironmentStore: false, note: "Keeps the private env file out of git"))
            }
        }
        if let openAPIPath, let profileID {
            var config = context.collections
            config.settings[openAPIPath, default: CollectionsConfig.Settings()].authProfile = profileID
            let path = CollectionsConfig.directoryName + "/" + CollectionsConfig.fileName
            let before = existing.contains(path.lowercased()) ? (try? String(decoding: context.collections.encoded(), as: UTF8.self)) : nil
            files.append(.init(path: path, kind: before == nil ? .create : .modify, before: before,
                               after: String(decoding: try config.encoded(), as: UTF8.self), writtenByEnvironmentStore: false,
                               note: "The spec's operations use the OAuth profile"))
        }
        return NewAPIPlan(files: files, store: store, keychainItems: keychain, urlVariable: urlVariable, profileID: profileID,
                          httpPath: httpPath, openAPIPath: openAPIPath, notes: notes)
    }

    static func trimURL(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        while t.hasSuffix("/") { t.removeLast() }
        return t
    }

    // MARK: OpenAPI skeleton

    /// A minimal valid OpenAPI 3.1 document: info, one server per environment, the security
    /// scheme of the chosen auth and an empty `paths` object.
    public static func openAPISkeleton(name: String, environments: [(String, String)], auth: NewAPISpec.Auth) -> String {
        func q(_ s: String) -> String { SpecValue.quote(s) }
        var lines = ["openapi: 3.1.0", "info:", "  title: \(q(name))", "  version: 0.1.0", "servers:"]
        for (env, url) in environments {
            lines.append("  - url: \(q(url))")
            lines.append("    description: \(q(env))")
        }
        lines.append("paths: {}")
        var scheme: [String] = []
        let id: String
        switch auth {
        case .none:
            id = ""
        case .bearer:
            id = "bearerAuth"
            scheme = ["      type: http", "      scheme: bearer"]
        case .basic:
            id = "basicAuth"
            scheme = ["      type: http", "      scheme: basic"]
        case .apiKey(let header, _):
            id = "apiKey"
            scheme = ["      type: apiKey", "      in: header", "      name: \(q(header.trimmingCharacters(in: .whitespaces)))"]
        case .oauth2(let o):
            id = "oauth2"
            scheme = ["      type: oauth2", "      flows:"]
            if o.grant == .clientCredentials {
                scheme += ["        clientCredentials:", "          tokenUrl: \(q(o.tokenURL))", "          scopes: {}"]
            } else {
                scheme += ["        authorizationCode:", "          authorizationUrl: \(q(o.authURL))", "          tokenUrl: \(q(o.tokenURL))", "          scopes: {}"]
            }
        }
        if !id.isEmpty {
            lines += ["components:", "  securitySchemes:", "    \(id):"] + scheme
            lines += ["security:", "  - \(id): []"]
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
