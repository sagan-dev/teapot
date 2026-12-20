import Foundation

/// `.teapot/collections.json` in the opened folder: explicitly added specs and per-collection
/// settings. Plain, stable JSON (sorted keys) so it can be committed.
public struct CollectionsConfig: Codable, Hashable, Sendable {
    public struct Entry: Codable, Hashable, Sendable {
        /// Path relative to the workspace folder (files) …
        public var path: String?
        /// … or an `http(s)` URL that is downloaded on load.
        public var url: String?
        /// Display name override.
        public var name: String?
        /// Hidden from the sidebar (e.g. a discovered spec the user removed).
        public var hidden: Bool?

        public init(path: String? = nil, url: String? = nil, name: String? = nil, hidden: Bool? = nil) {
            self.path = path
            self.url = url
            self.name = name
            self.hidden = hidden
        }

        public var key: String { path ?? url ?? "" }

        /// Where the spec comes from, normalized: two entries with the same source are one spec
        /// (`HTTPS://Host:443/a.json#x` = `https://host/a.json`, `./specs//a.yaml` = `specs/a.yaml`).
        public var source: String {
            if let path { return "file:" + Self.normalize(path: path) }
            return "url:" + Self.normalize(url: url ?? "")
        }

        public static func normalize(path: String) -> String {
            var parts: [Substring] = []
            for p in path.split(separator: "/") where p != "." {
                if p == "..", let last = parts.last, last != ".." { parts.removeLast() } else { parts.append(p) }
            }
            return (path.hasPrefix("/") ? "/" : "") + parts.joined(separator: "/")
        }

        public static func normalize(url: String) -> String {
            let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard var c = URLComponents(string: trimmed) else { return trimmed }
            c.scheme = c.scheme?.lowercased()
            c.host = c.host?.lowercased()
            if (c.scheme == "https" && c.port == 443) || (c.scheme == "http" && c.port == 80) { c.port = nil }
            c.fragment = nil
            if c.path.count > 1, c.path.hasSuffix("/") { c.path.removeLast() }
            return c.string ?? trimmed
        }
    }

    /// Adds a spec once: an entry with the same source (`Entry.source`) is reused (shown again
    /// when it was hidden) instead of listed twice. `folder` attaches it. Returns the key in use.
    @discardableResult
    public mutating func add(_ entry: Entry, attachTo folder: String? = nil) -> String {
        let key: String
        if let i = collections.firstIndex(where: { $0.source == entry.source }) {
            collections[i].hidden = nil
            key = collections[i].key
        } else {
            collections.append(entry)
            key = entry.key
        }
        if let folder { settings[key, default: Settings()].folder = folder }
        return key
    }

    /// A file written before specs were added once may list a spec twice: the first entry stays.
    mutating func removeDuplicates() {
        var seen: [String: Int] = [:]
        var kept: [Entry] = []
        for entry in collections {
            if let i = seen[entry.source] {
                if entry.hidden != true { kept[i].hidden = nil }
                if settings[kept[i].key] == nil, let s = settings[entry.key] { settings[kept[i].key] = s }
            } else {
                seen[entry.source] = kept.count
                kept.append(entry)
            }
        }
        collections = kept
    }

    /// Per collection (keyed by `Entry.key` or the discovered relative path).
    public struct Settings: Codable, Hashable, Sendable {
        /// `nil` = first scheme of the spec's `security`; `"none"` = no auth.
        public var authScheme: String?
        public var authVariables: AuthVariables?
        /// `Security.Auth` profile used for `oauth2` / `openIdConnect` schemes
        /// (`Authorization: Bearer {{$auth.token("profile")}}`).
        public var authProfile: String?
        /// Index into `servers`; `nil` = environment `baseUrl` when defined, else the first server.
        public var server: Int?
        public var serverVariables: [String: String]?
        /// M14: the folder the spec is attached to (`""` = the opened folder); nil = worked out
        /// from the spec file's place and the requests that use it (`SpecAttachment`).
        public var folder: String?

        public init(authScheme: String? = nil, authVariables: AuthVariables? = nil, authProfile: String? = nil,
                    server: Int? = nil, serverVariables: [String: String]? = nil, folder: String? = nil) {
            self.folder = folder
            self.authScheme = authScheme
            self.authVariables = authVariables
            self.authProfile = authProfile
            self.server = server
            self.serverVariables = serverVariables
        }

        public var authSelection: AuthSelection {
            switch authScheme {
            case nil: .inherit
            case "none"?: .none
            case let s?: .scheme(s)
            }
        }
    }

    public var collections: [Entry]
    public var settings: [String: Settings]

    public init(collections: [Entry] = [], settings: [String: Settings] = [:]) {
        self.collections = collections
        self.settings = settings
    }

    public static let directoryName = ".teapot"
    public static let fileName = "collections.json"

    public static func fileURL(in folder: URL) -> URL {
        folder.appendingPathComponent(directoryName, isDirectory: true).appendingPathComponent(fileName)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        collections = try c.decodeIfPresent([Entry].self, forKey: .collections) ?? []
        settings = try c.decodeIfPresent([String: Settings].self, forKey: .settings) ?? [:]
        removeDuplicates()
    }

    public static func load(from folder: URL) throws -> CollectionsConfig {
        let url = fileURL(in: folder)
        guard FileManager.default.fileExists(atPath: url.path) else { return CollectionsConfig() }
        return try JSONDecoder().decode(CollectionsConfig.self, from: Data(contentsOf: url))
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(self)
        data.append(0x0A)
        return data
    }

    public func save(to folder: URL) throws {
        let url = Self.fileURL(in: folder)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoded().write(to: url, options: .atomic)
    }
}

/// Which files in a workspace folder are API specs.
public enum SpecDiscovery {
    public enum Kind: Sendable, Hashable { case openAPI, swagger2 }

    /// `*.openapi.{json,yaml,yml}`, `openapi.{json,yaml,yml}` → OpenAPI;
    /// `swagger.{json,yaml,yml}` → Swagger 2.0.
    public static func kind(ofFileNamed name: String) -> Kind? {
        let lower = name.lowercased()
        let exts = ["json", "yaml", "yml"]
        guard let ext = lower.split(separator: ".").last.map(String.init), exts.contains(ext) else { return nil }
        let stem = String(lower.dropLast(ext.count + 1))
        if stem == "openapi" || stem.hasSuffix(".openapi") { return .openAPI }
        if stem == "swagger" || stem.hasSuffix(".swagger") { return .swagger2 }
        return nil
    }
}
