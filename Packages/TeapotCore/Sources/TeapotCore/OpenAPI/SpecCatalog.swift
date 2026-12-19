import CryptoKit
import Foundation

/// A directory of public API descriptions in the APIs.guru `list.json` format
/// (`key → {preferred, versions: {v: {swaggerUrl, swaggerYamlUrl, info: {x-origin: [{url}]}}}}`),
/// matched by host. Only the list (cached on disk per source) and the chosen specs are fetched.
public struct SpecCatalog: Sendable, Hashable {
    /// The directories Find OpenAPI consults, in order: APIs.guru, then the Teapot catalog
    /// (github.com/sagan-dev/teapot-catalog: APIs that APIs.guru lacks, in the same format).
    public static let defaultSources = [
        SpecCatalog(name: "APIs.guru", listURL: URL(string: "https://api.apis.guru/v2/list.json")!),
        SpecCatalog(name: "Teapot Catalog", listURL: URL(string: "https://raw.githubusercontent.com/sagan-dev/teapot-catalog/main/v2/list.json")!),
    ]

    /// Shown as the source of the specs it finds.
    public var name: String
    public var listURL: URL
    public var maxAge: TimeInterval

    public init(name: String, listURL: URL, maxAge: TimeInterval = 24 * 3600) {
        self.name = name
        self.listURL = listURL
        self.maxAge = maxAge
    }

    public struct Entry: Hashable, Sendable {
        /// `example.com`, `example.com:service`.
        public var key: String
        /// The preferred version's spec (`swaggerUrl`, else `swaggerYamlUrl`).
        public var specURL: URL
        /// The provider (the key before `:`) and the hosts of `info.x-origin` URLs.
        public var hosts: Set<String>
    }

    /// This source's file in `directory` (one per list URL).
    public func cacheFile(in directory: URL) -> URL {
        let hash = SHA256.hash(data: Data(listURL.absoluteString.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("catalog-\(hash).json")
    }

    /// The list: from the cache while fresh, else fetched (and cached); a stale cache when the
    /// fetch fails. `fetched` tells whether a request was made.
    func load(cacheDirectory: URL?, fetcher: @escaping DiscoveryFetcher, timeout: TimeInterval) async -> (entries: [Entry], fetched: Bool, error: String?) {
        let file = cacheDirectory.map(cacheFile(in:))
        var stale: Data?
        if let file, let data = try? Data(contentsOf: file) {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(modified) < maxAge { return (Self.entries(in: data), false, nil) }
            stale = data
        }
        let request = DiscoveryRequest(url: listURL, headers: ["Accept": "application/json"], timeout: timeout)
        do {
            let response = try await OpenAPIDiscovery.withTimeout(timeout) { try await fetcher(request) }
            guard (200..<300).contains(response.status) else { return (stale.map(Self.entries) ?? [], true, "\(response.status)") }
            let entries = Self.entries(in: response.body)
            if !entries.isEmpty, let file {
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? response.body.write(to: file, options: .atomic)
            }
            return (entries, true, nil)
        } catch {
            return (stale.map(Self.entries) ?? [], true, OpenAPIDiscovery.describe(error))
        }
    }

    static func entries(in data: Data) -> [Entry] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        return root.keys.sorted().compactMap { key in
            guard let api = root[key] as? [String: Any], let preferred = api["preferred"] as? String,
                  let version = (api["versions"] as? [String: Any])?[preferred] as? [String: Any],
                  let spec = ((version["swaggerUrl"] ?? version["swaggerYamlUrl"]) as? String).flatMap(URL.init(string:)) else { return nil }
            var hosts: Set<String> = [String(key.split(separator: ":")[0]).lowercased()]
            let origins = (version["info"] as? [String: Any])?["x-origin"] as? [[String: Any]] ?? []
            for o in origins { if let h = (o["url"] as? String).flatMap(URL.init(string:))?.host()?.lowercased() { hosts.insert(h) } }
            return Entry(key: key, specURL: spec, hosts: hosts)
        }
    }

    /// Entries for `host` or a parent domain (`api.example.com` → `example.com`), the closest
    /// first, at most `limit`.
    static func matches(_ entries: [Entry], host: String, limit: Int = 5) -> [Entry] {
        var labels = host.lowercased().split(separator: ".").map(String.init)
        if labels.first == "www" { labels.removeFirst() }
        var out: [Entry] = []
        while labels.count >= 2, out.count < limit {
            let candidate = labels.joined(separator: ".")
            out += entries.filter { $0.hosts.contains(candidate) && !out.contains($0) }.prefix(limit - out.count)
            labels.removeFirst()
        }
        return out
    }
}
