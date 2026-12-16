import Foundation

/// Where schemas for GraphQL requests come from, and the per-endpoint SDL cache
/// `.teapot/graphql/<host>.graphql` (plain, git-friendly SDL).
public enum GQLSchemaStore {
    /// Cache file name for an endpoint: host, non-default port, and the path unless it is
    /// `/graphql` — `api.example.com.graphql`, `127.0.0.1-4000_subgraphs_reviews.graphql`.
    public static func cacheFileName(for endpoint: URL) -> String {
        var name = endpoint.host ?? "endpoint"
        let scheme = endpoint.scheme?.lowercased() ?? "http"
        if let port = endpoint.port, !((scheme == "http" || scheme == "ws") && port == 80) && !((scheme == "https" || scheme == "wss") && port == 443) {
            name += "-\(port)"
        }
        let path = endpoint.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !path.isEmpty, path != "graphql" {
            name += "_" + path.replacingOccurrences(of: "/", with: "_")
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        name = String(name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return name + ".graphql"
    }

    public static func cacheURL(folder: URL, endpoint: URL) -> URL {
        folder.appendingPathComponent(".teapot/graphql", isDirectory: true).appendingPathComponent(cacheFileName(for: endpoint))
    }

    /// `ws(s)://` → `http(s)://` (schemas are fetched over HTTP).
    public static func httpEndpoint(_ url: URL) -> URL {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        if c.scheme == "ws" { c.scheme = "http" } else if c.scheme == "wss" { c.scheme = "https" }
        return c.url ?? url
    }

    /// Builds a schema from SDL files (`.graphql`, `.graphqls`); several files are merged.
    public static func load(files: [URL]) throws -> GQLSchemaBuilder.SDLResult {
        let sources = try files.map { try String(contentsOf: $0, encoding: .utf8) }
        return GQLSchemaBuilder.build(sdl: sources)
    }

    /// Writes the cache file (creating `.teapot/graphql/`).
    public static func write(sdl: String, endpoint: URL, folder: URL, note: String) throws -> URL {
        let url = cacheURL(folder: folder, endpoint: endpoint)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let header = "# GraphQL schema of \(endpoint.absoluteString) (\(note)), cached by 418 Teapot.\n# Refresh with GraphQL ▸ Refresh Schema. Safe to commit.\n\n"
        try (header + sdl.trimmingCharacters(in: .whitespacesAndNewlines) + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}

public enum GQLSchemaFetchError: Error, CustomStringConvertible {
    case http(Int, String)
    case notGraphQL(String)
    case introspection(String)

    public var description: String {
        switch self {
        case .http(let code, let body): "Schema request failed with HTTP \(code)\(body.isEmpty ? "" : ": " + body.prefix(200))"
        case .notGraphQL(let s): "The endpoint did not return a GraphQL response: \(s.prefix(200))"
        case .introspection(let m): m
        }
    }
}

/// Downloads a schema: introspection (newest query first, older fallbacks for servers that do
/// not know `isRepeatable` / `specifiedByURL` / input value deprecation / `isOneOf`) and, for
/// federated subgraphs, the original SDL with directives via `{ _service { sdl } }`.
public struct GQLSchemaFetcher: Sendable {
    public struct Result: Sendable {
        public var schema: GQLSchema
        /// SDL to cache: the subgraph SDL as served, or the introspected schema printed.
        public var sdl: String
        public var isSubgraph: Bool
        /// How the schema was obtained (for the cache header and the UI).
        public var note: String
    }

    let executor: HTTPExecutor
    public init(executor: HTTPExecutor = HTTPExecutor()) { self.executor = executor }

    public func fetch(endpoint: URL, headers: [HTTPHeader], timeout: TimeInterval = 30) async throws -> Result {
        let url = GQLSchemaStore.httpEndpoint(endpoint)
        let attempts: [(String, String)] = [
            ("introspection", GQLSchemaBuilder.introspectionQuery(oneOf: true)),
            ("introspection", GQLSchemaBuilder.introspectionQuery()),
            ("introspection, legacy", GQLSchemaBuilder.introspectionQuery(specifiedByURL: false, directiveIsRepeatable: false,
                                                                         schemaDescription: false, inputValueDeprecation: false)),
        ]
        var lastError: Error = GQLSchemaFetchError.introspection("Introspection failed")
        var introspected: (GQLSchema, String)?
        for (note, query) in attempts {
            do {
                let response = try await post(url, query: query, headers: headers, timeout: timeout)
                if let data = response.data, data != .null {
                    introspected = (try GQLSchemaBuilder.build(introspection: data), note)
                    break
                }
                lastError = GQLSchemaFetchError.introspection("Introspection failed: " + response.errors.map(\.message).joined(separator: "; "))
            } catch let e as GQLSchemaFetchError {
                lastError = e
                if case .http(let code, _) = e, code != 400 { break }
            }
        }
        // Federation subgraph? The SDL keeps @key & co., which introspection cannot show.
        if let service = try? await post(url, query: GQLFederation.sdlQuery, headers: headers, timeout: timeout),
           let sdl = service.data?["_service"]?["sdl"]?.string, !sdl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let built = GQLSchemaBuilder.build(sdl: [sdl], federation: true)
            return Result(schema: built.schema, sdl: sdl, isSubgraph: true, note: "subgraph SDL via _service")
        }
        guard let (schema, note) = introspected else { throw lastError }
        return Result(schema: schema, sdl: GQLSchemaBuilder.printSDL(schema), isSubgraph: false, note: note)
    }

    private func post(_ url: URL, query: String, headers: [HTTPHeader], timeout: TimeInterval) async throws -> GQLResponse {
        var h = headers.filter { $0.name.lowercased() != "content-type" && $0.name.lowercased() != "content-length" }
        h.append(HTTPHeader(name: "Content-Type", value: "application/json"))
        let body = GQLHTTP.body(query: query, operationName: nil, variables: nil)
        let request = PreparedRequest(method: "POST", url: url, headers: h, body: Data(body.json(pretty: false).utf8), timeout: timeout)
        let record = try await executor.execute(request, settings: ExecutionSettings(followRedirects: true, timeout: timeout))
        guard let parsed = GQLResponse.parse(record.body)?.first else {
            if record.statusCode >= 400 { throw GQLSchemaFetchError.http(record.statusCode, record.bodyText) }
            throw GQLSchemaFetchError.notGraphQL(record.bodyText)
        }
        if record.statusCode >= 500 { throw GQLSchemaFetchError.http(record.statusCode, record.bodyText) }
        return parsed
    }
}
