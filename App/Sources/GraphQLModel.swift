import SwiftUI
import Foundation
import Observation
import TeapotCore

/// Schema of one GraphQL endpoint (or of `# @schema` files) as used by the editor.
struct GraphQLSchemaEntry {
    var schema: GQLSchema
    var source: String
    var note: String
    var isSubgraph: Bool
    var cacheURL: URL?
    var loadedAt: Date
}

/// A diagnostic of the editor (squiggle + gutter marker + status bar).
struct EditorDiagnostic: Hashable {
    var range: NSRange
    var line: Int
    var isError: Bool
    var message: String
}

/// Completion offered by the editor popup (`replaceRange` in file UTF-16 offsets).
struct EditorCompletion {
    var items: [GQLCompletionItem]
    var replaceRange: NSRange
}

/// GraphQL state of the workspace: schemas per endpoint, editor analysis, operation picks.
@Observable
@MainActor
final class GraphQLModel {
    /// Bumped whenever a schema is loaded, refreshed or dropped (views and caches depend on it).
    private(set) var schemaVersion = 0
    private(set) var loading: Set<String> = []
    private(set) var errors: [String: String] = [:]
    /// Operation chosen in the picker, per `file#requestIndex`.
    var pickedOperations: [String: String] = [:]
    /// Schema shown in the Schema Explorer (its key).
    var explorerKey: String?

    @ObservationIgnored private var entries: [String: GraphQLSchemaEntry] = [:]
    @ObservationIgnored private var diskChecked: Set<String> = []
    @ObservationIgnored private var autoFetched: Set<String> = []
    @ObservationIgnored private var analysisCache: [URL: (text: String, version: Int, result: [Int: GQLRequestAnalysis])] = [:]

    var folderURL: URL?

    func reset(folder: URL?) {
        folderURL = folder
        entries = [:]
        diskChecked = []
        autoFetched = []
        analysisCache = [:]
        errors = [:]
        explorerKey = nil
        schemaVersion += 1
    }

    // MARK: Keys

    /// Where a request's schema comes from: `# @schema ./a.graphqls[, ./b.graphqls]` files, or the
    /// endpoint (its cache file name).
    func schemaKey(for request: HTTPRequestDefinition, baseDirectory: URL?, resolver: VariableResolver) -> String? {
        if let files = schemaFiles(for: request, baseDirectory: baseDirectory) {
            return "files:" + files.map(\.path).joined(separator: "|")
        }
        guard let url = endpoint(for: request, resolver: resolver) else { return nil }
        return GQLSchemaStore.cacheFileName(for: url)
    }

    func schemaFiles(for request: HTTPRequestDefinition, baseDirectory: URL?) -> [URL]? {
        guard let tag = request.tags["schema"]?.trimmingCharacters(in: .whitespaces), !tag.isEmpty else { return nil }
        let base = baseDirectory ?? folderURL ?? URL(fileURLWithPath: "/")
        return tag.split(separator: ",").map { base.appendingPathComponent($0.trimmingCharacters(in: .whitespaces)).standardizedFileURL }
    }

    func endpoint(for request: HTTPRequestDefinition, resolver: VariableResolver) -> URL? {
        let r = resolver.resolve(request.url)
        guard r.unresolved.isEmpty, let url = URL(string: r.text.trimmingCharacters(in: .whitespaces)), url.host != nil else { return nil }
        return url
    }

    // MARK: Schemas

    func entry(_ key: String?) -> GraphQLSchemaEntry? {
        guard let key else { return nil }
        if let e = entries[key] { return e }
        guard !diskChecked.contains(key) else { return nil }
        diskChecked.insert(key)
        if key.hasPrefix("files:") {
            let files = key.dropFirst(6).split(separator: "|").map { URL(fileURLWithPath: String($0)) }
            loadFiles(files, key: key)
        } else if let folderURL {
            let url = folderURL.appendingPathComponent(".teapot/graphql", isDirectory: true).appendingPathComponent(key)
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                let built = GQLSchemaBuilder.build(sdl: [text], federation: nil)
                let subgraph = GQLFederation.looksLikeSubgraph(GQLParser.parse(text).document)
                entries[key] = GraphQLSchemaEntry(schema: built.schema, source: ".teapot/graphql/\(key)", note: "cached",
                                                  isSubgraph: subgraph, cacheURL: url, loadedAt: Date())
            }
        }
        return entries[key]
    }

    private func loadFiles(_ files: [URL], key: String) {
        do {
            let built = try GQLSchemaStore.load(files: files)
            let texts = files.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            let subgraph = texts.contains { GQLFederation.looksLikeSubgraph(GQLParser.parse($0).document) }
            entries[key] = GraphQLSchemaEntry(schema: built.schema, source: files.map(\.lastPathComponent).joined(separator: ", "),
                                              note: built.diagnostics.isEmpty ? "from file" : "from file, \(built.diagnostics.count) problem(s)",
                                              isSubgraph: subgraph, cacheURL: files.first, loadedAt: Date())
            setErrorLater(key, built.diagnostics.first.map { "Schema: \($0.message)" })
        } catch {
            setErrorLater(key, "Could not read the schema file: \(error.localizedDescription)")
        }
    }

    /// `entry(_:)` runs during view updates: observed state changes are deferred.
    private func setErrorLater(_ key: String, _ message: String?) {
        Task { @MainActor in self.errors[key] = message }
    }

    func schema(for request: HTTPRequestDefinition, baseDirectory: URL?, resolver: VariableResolver) -> GQLSchema? {
        entry(schemaKey(for: request, baseDirectory: baseDirectory, resolver: resolver))?.schema
    }

    /// Downloads the schema (introspection, or `_service { sdl }` for subgraphs) and caches it as
    /// `.teapot/graphql/<host>.graphql`; `# @schema` files are simply re-read.
    func refresh(request: HTTPRequestDefinition, baseDirectory: URL?, resolver: VariableResolver, executor: HTTPExecutor,
                 silent: Bool = false) {
        guard let key = schemaKey(for: request, baseDirectory: baseDirectory, resolver: resolver) else {
            if !silent { Platform.beep() }
            return
        }
        if key.hasPrefix("files:") {
            entries[key] = nil
            diskChecked.remove(key)
            _ = entry(key)
            schemaVersion += 1
            return
        }
        guard let endpoint = endpoint(for: request, resolver: resolver), !loading.contains(key) else { return }
        var unresolved: [String] = []
        let builder = RequestBuilder(resolver: resolver, baseDirectory: baseDirectory)
        let headers = builder.resolvedHeaders(request, unresolved: &unresolved)
        let folder = folderURL
        loading.insert(key)
        errors[key] = nil
        Task {
            defer { loading.remove(key) }
            do {
                let fetched = try await GQLSchemaFetcher(executor: executor).fetch(endpoint: endpoint, headers: headers)
                var cacheURL: URL?
                if let folder {
                    cacheURL = try? GQLSchemaStore.write(sdl: fetched.sdl, endpoint: GQLSchemaStore.httpEndpoint(endpoint), folder: folder, note: fetched.note)
                }
                entries[key] = GraphQLSchemaEntry(schema: fetched.schema, source: GQLSchemaStore.httpEndpoint(endpoint).absoluteString,
                                                  note: fetched.note, isSubgraph: fetched.isSubgraph, cacheURL: cacheURL, loadedAt: Date())
                diskChecked.insert(key)
                if explorerKey == nil { explorerKey = key }
            } catch {
                if !silent { errors[key] = String(describing: error) }
            }
            schemaVersion += 1
        }
    }

    /// After the first successful request to an endpoint without a schema, fetch it once.
    func fetchIfMissing(request: HTTPRequestDefinition, baseDirectory: URL?, resolver: VariableResolver, executor: HTTPExecutor) {
        guard let key = schemaKey(for: request, baseDirectory: baseDirectory, resolver: resolver),
              !key.hasPrefix("files:"), entry(key) == nil, !autoFetched.contains(key) else { return }
        autoFetched.insert(key)
        refresh(request: request, baseDirectory: baseDirectory, resolver: resolver, executor: executor, silent: true)
    }

    var explorerEntry: GraphQLSchemaEntry? { entry(explorerKey) }

    var knownKeys: [String] { entries.keys.sorted() }

    // MARK: Editor analysis

    /// Diagnostics and ranges of every GRAPHQL request in a file (memoized per text / schema).
    func analyses(for file: HTTPFileDocument, resolver: VariableResolver) -> [Int: GQLRequestAnalysis] {
        if let cached = analysisCache[file.url], cached.text == file.text, cached.version == schemaVersion { return cached.result }
        let base = file.url.deletingLastPathComponent()
        var out: [Int: GQLRequestAnalysis] = [:]
        for request in file.parsed.requests where request.method == "GRAPHQL" {
            let schema = schema(for: request, baseDirectory: base, resolver: resolver)
            var queryFileText: String?
            if let path = GQLRequestParts.split(request.body).queryFile {
                queryFileText = try? String(contentsOf: base.appendingPathComponent(path), encoding: .utf8)
            }
            out[request.index] = GQLRequestAnalysis.analyze(request, fileText: file.text, schema: schema, queryFileText: queryFileText)
        }
        analysisCache[file.url] = (file.text, schemaVersion, out)
        return out
    }

    func diagnostics(for file: HTTPFileDocument, resolver: VariableResolver) -> [EditorDiagnostic] {
        let source = GQLSource(file.text)
        return analyses(for: file, resolver: resolver).values.flatMap(\.diagnostics).map { d in
            let len = max(1, d.span.end - d.span.start)
            return EditorDiagnostic(range: NSRange(location: d.span.start, length: len), line: source.location(of: d.span.start).line,
                                    isError: d.severity == .error, message: d.message)
        }.sorted { $0.range.location < $1.range.location }
    }

    static func pickKey(_ file: HTTPFileDocument, _ request: HTTPRequestDefinition) -> String { "\(file.url.path)#\(request.index)" }

    /// The operation to send: picked in the bar, else the one under the caret.
    func operationToRun(file: HTTPFileDocument, request: HTTPRequestDefinition, cursorLine: Int, resolver: VariableResolver) -> String? {
        if let picked = pickedOperations[Self.pickKey(file, request)] { return picked }
        guard let analysis = analyses(for: file, resolver: resolver)[request.index], analysis.operations.count > 1,
              let range = analysis.queryRange else { return nil }
        let offset = GQLSource(file.text).offset(of: GQLLocation(line: cursorLine, column: 1))
        guard offset >= range.location, offset <= NSMaxRange(range) else { return nil }
        let local = offset - range.location
        // The operation containing the caret line, or the next one below it.
        let op = analysis.document.operation(at: local)
            ?? analysis.operations.first { $0.span.start >= local }
        return op?.name?.value
    }

    // MARK: Completion

    func completion(fileText: String, offset: Int, file: HTTPFileDocument, resolver: VariableResolver, manual: Bool) -> EditorCompletion? {
        let parsed = HTTPFileParser().parse(fileText)
        let source = GQLSource(fileText)
        let line = source.location(of: offset).line
        guard let request = parsed.request(atLine: line), request.method == "GRAPHQL" else { return nil }
        let base = file.url.deletingLastPathComponent()
        guard let analysis = GQLRequestAnalysis.analyze(request, fileText: fileText, schema: nil) else { return nil }
        if let q = analysis.queryRange, offset >= q.location, offset <= NSMaxRange(q) {
            guard let schema = schema(for: request, baseDirectory: base, resolver: resolver) else { return nil }
            let result = GQLCompletion.complete(analysis.queryText, offset: offset - q.location, schema: schema)
            guard !result.items.isEmpty else { return nil }
            return EditorCompletion(items: result.items, replaceRange: NSRange(location: q.location + result.replaceRange.start,
                                                                                length: result.replaceRange.end - result.replaceRange.start))
        }
        if let v = analysis.variablesRange, offset > v.location, offset <= NSMaxRange(v) {
            // Variable names in key position of the JSON block.
            let ns = fileText as NSString
            var start = offset
            while start > v.location, let c = Unicode.Scalar(ns.character(at: start - 1)), CharacterSet.alphanumerics.contains(c) || c == "_" { start -= 1 }
            if start > v.location, ns.character(at: start - 1) == 0x22 { start -= 1 } // opening quote
            var j = start - 1
            while j > v.location, let c = Unicode.Scalar(ns.character(at: j)), CharacterSet.whitespacesAndNewlines.contains(c) { j -= 1 }
            guard j >= v.location, [0x7B, 0x2C].contains(ns.character(at: j)) else { return nil } // `{` or `,`
            let op = GQLHTTP.selectOperation(in: analysis.document, preferred: request.tags["operation"])
            let prefix = ns.substring(with: NSRange(location: start, length: offset - start)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            let items = GQLCompletion.variableKeys(for: op, existing: analysis.parts.variablesText ?? "")
                .filter { prefix.isEmpty || $0.label.lowercased().hasPrefix(prefix.lowercased()) }
            guard !items.isEmpty else { return nil }
            return EditorCompletion(items: items, replaceRange: NSRange(location: start, length: offset - start))
        }
        return nil
    }
}
