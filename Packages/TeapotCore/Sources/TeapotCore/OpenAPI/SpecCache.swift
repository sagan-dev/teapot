import Foundation

/// The last good copy of every spec added by URL (`.teapot/cache/` of the folder), with its
/// `ETag` / `Last-Modified` for conditional refreshes and the time it was last fetched.
public struct SpecCache: Sendable {
    public struct Entry: Codable, Sendable, Equatable {
        public var url: String
        public var etag: String?
        public var lastModified: String?
        /// The last successful fetch (200 or 304).
        public var fetchedAt: Date
    }

    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    /// A stable file name for `url` (FNV-1a, hex).
    public static func key(for url: URL) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in url.absoluteString.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return String(format: "%016llx", hash)
    }

    private func bodyURL(_ url: URL) -> URL { directory.appendingPathComponent(Self.key(for: url) + ".spec") }
    private func metaURL(_ url: URL) -> URL { directory.appendingPathComponent(Self.key(for: url) + ".json") }

    public func entry(for url: URL) -> Entry? {
        guard let data = try? Data(contentsOf: metaURL(url)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Entry.self, from: data)
    }

    public func body(for url: URL) -> String? {
        try? String(contentsOf: bodyURL(url), encoding: .utf8)
    }

    /// `If-None-Match` / `If-Modified-Since` for a refresh (empty without a cached copy).
    public func conditionalHeaders(for url: URL) -> [String: String] {
        guard body(for: url) != nil, let e = entry(for: url) else { return [:] }
        var headers: [String: String] = [:]
        if let etag = e.etag { headers["If-None-Match"] = etag }
        if let modified = e.lastModified { headers["If-Modified-Since"] = modified }
        return headers
    }

    /// A 200: the new body and validators.
    public func store(_ body: Data, etag: String?, lastModified: String?, for url: URL, at date: Date = Date()) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try body.write(to: bodyURL(url), options: .atomic)
        try write(Entry(url: url.absoluteString, etag: etag, lastModified: lastModified, fetchedAt: date), for: url)
    }

    /// A 304: the cached body is current.
    public func touch(_ url: URL, at date: Date = Date()) throws {
        guard var e = entry(for: url) else { return }
        e.fetchedAt = date
        try write(e, for: url)
    }

    public func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: bodyURL(url))
        try? FileManager.default.removeItem(at: metaURL(url))
    }

    private func write(_ e: Entry, for url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(e).write(to: metaURL(url), options: .atomic)
    }
}

/// "3 operations added, 1 removed" after a refresh (operations as `METHOD /path`).
public enum OpenAPIDiff {
    public static func summary(old: [String], new: [String]) -> String {
        let before = Set(old), after = Set(new)
        let added = after.subtracting(before).count, removed = before.subtracting(after).count
        switch (added, removed) {
        case (0, 0): return "No changes"
        case (_, 0): return "\(added) operation\(added == 1 ? "" : "s") added"
        case (0, _): return "\(removed) operation\(removed == 1 ? "" : "s") removed"
        default: return "\(added) operation\(added == 1 ? "" : "s") added, \(removed) removed"
        }
    }
}
