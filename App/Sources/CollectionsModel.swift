import SwiftUI
import CryptoKit
import Foundation
import Observation
import TeapotCore
import UniformTypeIdentifiers

/// One OpenAPI spec shown in the sidebar.
@Observable
@MainActor
final class APICollection: Identifiable {
    enum Source: Hashable {
        case file(URL)
        case remote(URL)
    }

    /// Config key: path relative to the workspace folder, or the URL string.
    let id: String
    let source: Source
    /// Listed in `.teapot/collections.json` (otherwise discovered by file name).
    let isExplicit: Bool
    var nameOverride: String?
    private(set) var document: OpenAPIDocument?
    private(set) var error: String?
    private(set) var isLoading = false
    /// Specs added by URL: the folder's `.teapot/cache/` (conditional refreshes, offline copy).
    @ObservationIgnored var cache: SpecCache?
    /// When the spec was last fetched (200 or 304).
    private(set) var fetchedAt: Date?
    /// The last refresh failed; the cached copy is shown.
    private(set) var refreshError: String?
    /// "3 operations added, 1 removed" after a refresh that changed the spec.
    private(set) var lastChange: String?
    /// When the spec was last read or fetched successfully (the badge's "2m").
    private(set) var loadedAt: Date?
    /// Bumped on every load (the tree's links are recomputed).
    private(set) var revision = 0
    /// SHA-256 of the loaded text: two specs of one folder with the same text are duplicates.
    private(set) var contentHash: String?

    static let refreshOnOpenKey = "TeapotRefreshCollectionsOnOpen"
    /// Settings ▸ Requests: specs added by URL are fetched again whenever the folder opens.
    static var refreshesOnOpen: Bool { UserDefaults.standard.object(forKey: refreshOnOpenKey) as? Bool ?? true }

    init(id: String, source: Source, isExplicit: Bool, nameOverride: String? = nil) {
        self.id = id
        self.source = source
        self.isExplicit = isExplicit
        self.nameOverride = nameOverride
    }

    var name: String {
        nameOverride ?? document?.title ?? fileName
    }

    var fileName: String {
        switch source {
        case .file(let url): url.lastPathComponent
        case .remote(let url): url.lastPathComponent.isEmpty ? (url.host() ?? url.absoluteString) : url.lastPathComponent
        }
    }

    var operationCount: Int { document?.operations.count ?? 0 }

    /// Short badge text for the sidebar (`TS` for "Tea Shop API").
    var initials: String {
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).filter { $0.lowercased() != "api" }
        let letters = words.prefix(2).compactMap(\.first).map { String($0).uppercased() }
        return letters.isEmpty ? "API" : letters.joined()
    }

    /// - Parameter network: for a spec added by URL, ask the server (conditional GET) instead of
    ///   reading the cached copy.
    func load(network: Bool = true) async {
        isLoading = true
        defer { isLoading = false }
        do {
            let doc: OpenAPIDocument
            let data: Data?
            switch source {
            case .file(let url):
                doc = try await Task.detached { try OpenAPIParser().parse(fileAt: url) }.value
                data = try? Data(contentsOf: url)
            case .remote(let url):
                let text = try await fetchRemote(url, network: network)
                doc = try await Task.detached { try OpenAPIParser().parse(text: text, url: url) }.value
                data = Data(text.utf8)
                if let old = document {
                    let summary = OpenAPIDiff.summary(old: old.operations.map { "\($0.method) \($0.path)" },
                                                      new: doc.operations.map { "\($0.method) \($0.path)" })
                    lastChange = summary == "No changes" ? nil : summary
                }
            }
            document = doc
            contentHash = data.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
            error = nil
            loadedAt = Date()
        } catch let e as OpenAPIError {
            document = nil
            contentHash = nil
            error = e.description
        } catch {
            document = nil
            contentHash = nil
            self.error = error.localizedDescription
        }
        revision += 1
    }

    private func fetchRemote(_ url: URL, network: Bool) async throws -> String {
        guard let cache else { return try await Self.download(url) }
        if !network, let body = cache.body(for: url) {
            fetchedAt = cache.entry(for: url)?.fetchedAt
            return body
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        for (name, value) in cache.conditionalHeaders(for: url) { request.setValue(value, forHTTPHeaderField: name) }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let http = response as? HTTPURLResponse
            if http?.statusCode == 304, let body = cache.body(for: url) {
                try? cache.touch(url)
                fetchedAt = Date()
                refreshError = nil
                lastChange = nil
                return body
            }
            if let http, !(200..<300).contains(http.statusCode) { throw OpenAPIError.io("HTTP \(http.statusCode)") }
            try? cache.store(data, etag: http?.value(forHTTPHeaderField: "ETag"),
                             lastModified: http?.value(forHTTPHeaderField: "Last-Modified"), for: url)
            fetchedAt = Date()
            refreshError = nil
            return String(decoding: data, as: UTF8.self)
        } catch {
            guard let body = cache.body(for: url) else { throw error }
            fetchedAt = cache.entry(for: url)?.fetchedAt
            refreshError = "Refresh failed (\((error as? OpenAPIError)?.description ?? error.localizedDescription)); showing the last good copy"
            return body
        }
    }

    /// Downloads a spec; the last good copy is cached in Application Support for offline use.
    static func download(_ url: URL) async throws -> String {
        let key = SHA256.hash(data: Data(url.absoluteString.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
        let cache = URL.applicationSupportDirectory.appendingPathComponent("SpecCache", isDirectory: true)
            .appendingPathComponent(key + ".txt")
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw OpenAPIError.io("Download failed: HTTP \(http.statusCode)")
            }
            let text = String(decoding: data, as: UTF8.self)
            try? FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cache, options: .atomic)
            return text
        } catch {
            if let cached = try? String(contentsOf: cache, encoding: .utf8) { return cached }
            throw error
        }
    }
}

extension Workspace {
    // MARK: - Discovery & config

    /// Discovered spec files (by name) + specs listed in `.teapot/collections.json`.
    func reloadCollections() {
        guard let folderURL else { collections = []; forgetRemovedCollections(); return }
        do {
            collectionsConfig = try CollectionsConfig.load(from: folderURL)
            collectionsError = nil
        } catch {
            collectionsConfig = CollectionsConfig()
            collectionsError = "\(CollectionsConfig.directoryName)/\(CollectionsConfig.fileName): \(error.localizedDescription)"
        }
        let hidden = Set(collectionsConfig.collections.filter { $0.hidden == true }.map(\.source))
        var list: [APICollection] = []
        var seen = Set<String>()
        for entry in collectionsConfig.collections where entry.hidden != true {
            if let path = entry.path {
                let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : folderURL.appendingPathComponent(path)
                list.append(APICollection(id: path, source: .file(url), isExplicit: true, nameOverride: entry.name))
                seen.insert(entry.source)
            } else if let s = entry.url, let url = URL(string: s) {
                let c = APICollection(id: s, source: .remote(url), isExplicit: true, nameOverride: entry.name)
                c.cache = SpecCache(directory: folderURL.appendingPathComponent(CollectionsConfig.directoryName + "/cache", isDirectory: true))
                list.append(c)
            }
        }
        for url in Self.scanSpecs(folderURL) {
            let rel = FolderPath.display(url, in: folderURL)
            let source = CollectionsConfig.Entry(path: rel).source
            guard !seen.contains(source), !hidden.contains(source) else { continue }
            list.append(APICollection(id: rel, source: .file(url), isExplicit: false))
        }
        // Keep loaded collections (document, cache state) that are still listed the same way, so
        // a remove / hide / add reloads nothing else and the outline keeps its rows.
        let previous = Dictionary(collections.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let network = APICollection.refreshesOnOpen
        var fresh: [APICollection] = []
        list = list.map { c in
            if let old = previous[c.id], old.source == c.source, old.isExplicit == c.isExplicit, old.nameOverride == c.nameOverride,
               old.document != nil || old.isLoading {
                return old
            }
            fresh.append(c)
            return c
        }
        collections = list
        forgetRemovedCollections()
        // Only the folder's first load expands the first rows; later reloads keep the user's state.
        expandedCollections = SidebarExpansion.reloaded(expandedCollections, seeded: &collectionsExpansionSeeded,
                                                        ids: list.map(\.id), defaultExpanded: 2)
        // New rows load; kept spec files are re-read in place (the file may have changed).
        let freshIDs = Set(fresh.map(\.id))
        for c in list {
            if freshIDs.contains(c.id) {
                Task { [weak self] in await c.load(network: network); self?.collectionDidLoad(c) }
            } else if case .file = c.source, !c.isLoading {
                Task { [weak self] in await c.load(network: false); self?.collectionDidLoad(c) }
            }
        }
        resolveSpecAttachments()
    }

    /// Drops what still points at a spec that is no longer listed (a top-level API folder moved
    /// to the Trash, Remove Collection, Hide from Sidebar): the selected spec or operation row,
    /// its operation sessions and a pending "new folder named after the API".
    func forgetRemovedCollections() {
        let listed = Dictionary(collections.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        switch sidebarSelection {
        case .collection(let id)?, .operation(let id, _)?:
            if listed[id] == nil { sidebarSelection = nil }
        default: break
        }
        sessions = sessions.filter { listed[$0.value.collection.id] === $0.value.collection }
        pendingAPIFolders = pendingAPIFolders.filter { listed[$0.key] != nil }
    }

    /// Refresh (⌘R on a spec): a conditional GET for a spec added by URL, a re-read for a file.
    func refreshCollection(_ collection: APICollection) {
        Task { [weak self] in await collection.load(network: true); self?.collectionDidLoad(collection) }
    }

    /// The spec of the selected row (⌘R refreshes it): a spec badge, an operation, a folder with a spec.
    var selectedCollection: APICollection? {
        switch sidebarSelection {
        case .collection(let id)?, .operation(let id, _)?: return collections.first { $0.id == id }
        case .folder(let path)?: return specs(attachedTo: path).first
        default: return nil
        }
    }

    func refreshAllCollections() {
        for c in collections { refreshCollection(c) }
    }

    static func scanSpecs(_ root: URL) -> [URL] {
        let skip: Set<String> = ["node_modules", ".git", ".build", "build", "DerivedData", "Pods", CollectionsConfig.directoryName]
        guard let e = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        var out: [URL] = []
        for case let url as URL in e {
            if skip.contains(url.lastPathComponent) { e.skipDescendants(); continue }
            if e.level > 6 { e.skipDescendants(); continue }
            if SpecDiscovery.kind(ofFileNamed: url.lastPathComponent) != nil { out.append(url) }
        }
        return out.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    func saveCollectionsConfig() {
        guard let folderURL else { return }
        do {
            try collectionsConfig.save(to: folderURL)
        } catch {
            collectionsError = "Could not save \(CollectionsConfig.fileName): \(error.localizedDescription)"
        }
    }

    func settings(for collection: APICollection) -> CollectionsConfig.Settings {
        collectionsConfig.settings[collection.id] ?? CollectionsConfig.Settings()
    }

    func updateSettings(for collection: APICollection, _ change: (inout CollectionsConfig.Settings) -> Void) {
        var s = settings(for: collection)
        change(&s)
        collectionsConfig.settings[collection.id] = s
        saveCollectionsConfig()
    }

    // MARK: - Adding & removing

    /// Adds a spec file. Files outside the workspace are copied into `.teapot/specs/` so the
    /// collection stays reachable (sandbox) and the config stays relative and git-friendly.
    func addSpecFile(attachTo folder: String? = nil) {
        guard let folderURL else { return }
        pickFile(types: [.json, .yaml], directory: url(ofTreeFolder: folder ?? "") ?? folderURL,
                 message: "Choose an OpenAPI 3.0 / 3.1 or Swagger 2.0 file (JSON or YAML)") { [weak self] url in
            self?.addSpecFile(url, folderURL: folderURL, attachTo: folder)
        }
    }

    /// Adds a spec file; `attachTo` sets the folder it describes (else worked out: its own folder,
    /// or the folder whose requests use it).
    func addSpecFile(_ url: URL, folderURL: URL, attachTo folder: String? = nil) {
        var relative: String
        if let inside = FolderPath.relative(url, to: folderURL) {
            relative = inside
        } else {
            let dir = folderURL.appendingPathComponent(CollectionsConfig.directoryName).appendingPathComponent("specs", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent(url.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            do { try FileManager.default.copyItem(at: url, to: dest) } catch {
                collectionsError = "Could not copy \(url.lastPathComponent): \(error.localizedDescription)"
                return
            }
            relative = "\(CollectionsConfig.directoryName)/specs/\(url.lastPathComponent)"
        }
        addSpec(.init(path: relative), attachTo: folder)
    }

    /// Adds a spec by URL, attached to `folder` (else worked out from the requests that use it).
    /// Returns true when the folder already had it (it is refreshed and selected instead).
    @discardableResult
    func addSpecURL(_ text: String, attachTo folder: String? = nil) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme == "http" || url.scheme == "https" else {
            collectionsError = "Enter an http(s) URL of an OpenAPI document."
            return false
        }
        return addSpec(.init(url: trimmed), attachTo: folder)
    }

    /// Adds a spec by URL in a new folder inside `parent`, named after the spec's title once it
    /// has loaded (`TreeFolder.newName`). A URL that is already listed stays where it is.
    @discardableResult
    func addSpecURLInNewFolder(_ text: String, parent: String) -> Bool {
        let source = CollectionsConfig.Entry(url: text.trimmingCharacters(in: .whitespacesAndNewlines)).source
        if collectionsConfig.collections.contains(where: { $0.source == source && $0.hidden != true }) { return addSpecURL(text) }
        let existed = addSpecURL(text, attachTo: parent)
        if let key = collectionsConfig.collections.first(where: { $0.source == source })?.key { pendingAPIFolders[key] = parent }
        return existed
    }

    /// A new folder for an API inside `parent` (`""` = the opened folder), created on disk;
    /// its folder-relative path, nil when it could not be created.
    func makeAPIFolder(title: String, in parent: String) -> String? {
        guard let parentURL = url(ofTreeFolder: parent) else { return nil }
        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: parentURL.path)) ?? [])
        let name = TreeFolder.newName(for: title, existing: existing)
        do {
            try FileManager.default.createDirectory(at: parentURL.appendingPathComponent(name, isDirectory: true), withIntermediateDirectories: true)
        } catch {
            collectionsError = "Could not create the folder \(name): \(error.localizedDescription)"
            return nil
        }
        return parent.isEmpty ? name : parent + "/" + name
    }

    /// Adds a spec once (`CollectionsConfig.add`): one already listed with the same source is
    /// refreshed and selected instead of listed twice. Returns true when it was already there.
    @discardableResult
    private func addSpec(_ entry: CollectionsConfig.Entry, attachTo folder: String?) -> Bool {
        let existing = collection(id: collectionsConfig.collections.first { $0.source == entry.source }?.key ?? entry.key)
        let key = collectionsConfig.add(entry, attachTo: folder)
        saveCollectionsConfig()
        reloadCollections()
        expandedCollections.insert(key)
        revealFolder(folder)
        guard let existing, existing === collection(id: key) else { return false }
        refreshCollection(existing)
        let attached = specFolder(existing)
        select(attached.isEmpty ? .collection(key) : .folder(attached))
        return true
    }

    func revealFolder(_ folder: String?) {
        guard let folder, !folder.isEmpty else { return }
        expandedFolders.formUnion(TreeFolder.chain(folder).filter { !$0.isEmpty })
    }

    func removeCollection(_ collection: APICollection) {
        collectionsConfig.collections.removeAll { $0.key == collection.id }
        if !collection.isExplicit {
            collectionsConfig.collections.append(.init(path: collection.id, hidden: true))
        }
        collectionsConfig.settings[collection.id] = nil
        saveCollectionsConfig()
        reloadCollections()
    }

    /// Specs removed from the sidebar (`hidden` in `.teapot/collections.json`).
    /// Only files still in the folder count (a hidden file deleted since has nothing to show).
    var hiddenCollectionPaths: [String] {
        guard let folderURL else { return [] }
        return collectionsConfig.collections.filter { $0.hidden == true }.map(\.key).filter {
            FileManager.default.fileExists(atPath: $0.hasPrefix("/") ? $0 : folderURL.appendingPathComponent($0).path)
        }
    }

    /// Brings every removed spec back (the sidebar's "+" menu and its empty state).
    func showHiddenCollections() {
        collectionsConfig.collections.removeAll { $0.hidden == true }
        saveCollectionsConfig()
        reloadCollections()
    }

    func collection(id: String) -> APICollection? { collections.first { $0.id == id } }

    /// The spec a duplicate repeats: another spec of the same folder with the same text (`SpecDuplicates`).
    func duplicateOriginal(of spec: APICollection) -> APICollection? {
        let originals = SpecDuplicates.originals(collections.map { ($0.id, specFolder($0), $0.contentHash) })
        return originals[spec.id].flatMap(collection(id:))
    }

    // MARK: - Search

    var searchItems: [OperationSearchItem] {
        collections.flatMap { c in
            (c.document?.operations ?? []).map { OperationSearchItem(collectionID: c.id, collectionName: c.name, operation: $0) }
        }
    }

    // MARK: - Operations

    /// The editable request of an operation (created on first open, kept for the app session).
    func session(collectionID: String, operationID: String) -> OperationSession? {
        let key = collectionID + " " + operationID
        guard let c = collection(id: collectionID) else { return nil }
        // A session of an earlier instance of the spec (removed, then added again) is not reused.
        if let s = sessions[key], s.collection === c { return s }
        guard let doc = c.document, let op = doc.operation(id: operationID) else { return nil }
        let s = OperationSession(collection: c, document: doc, operation: op)
        sessions[key] = s
        return s
    }

    var activeSession: OperationSession? {
        guard case .operation(let cid, let oid) = sidebarSelection else { return nil }
        return session(collectionID: cid, operationID: oid)
    }

    /// Base URL for a collection: chosen server, else `{{baseUrl}}` when the environment
    /// defines it, else the first server (relative servers are appended to `{{baseUrl}}`).
    func baseURL(for collection: APICollection, document: OpenAPIDocument, operation: OpenAPIOperation? = nil) -> String {
        let s = settings(for: collection)
        let servers = (operation?.servers.isEmpty == false ? operation!.servers : document.servers)
        let envHasBase = environments.variables(for: selectedEnvironment)["baseUrl"] != nil
        if let index = s.server, servers.indices.contains(index) {
            return Self.absolute(servers[index].resolvedURL(s.serverVariables ?? [:]))
        }
        if envHasBase || servers.isEmpty { return "{{baseUrl}}" }
        return Self.absolute(servers[0].resolvedURL(s.serverVariables ?? [:]))
    }

    static func absolute(_ server: String) -> String {
        if server.contains("://") || server.hasPrefix("{{") { return server }
        return "{{baseUrl}}" + (server == "/" ? "" : server)
    }

    func runOperation(_ session: OperationSession) {
        let text = session.httpText(in: self)
        let parsed = HTTPFileParser().parse(text)
        guard let request = parsed.requests.first else {
            runError = "The generated request could not be parsed."
            return
        }
        lastOperationKey = session.key
        session.attemptedSend = true
        // The spec's folder: the operation runs with the variables of its collection.
        let base = url(ofTreeFolder: specFolder(session.collection)) ?? folderURL
        let name = (session.operation.operationId ?? "operation") + ".http"
        startDetached(title: "\(request.method) \(session.operation.path)", file: parsed, fileName: name, baseDirectory: base) { runner, context, onResult in
            await runner.run(request, context: context, onResult: onResult)
        }
    }

    /// Appends the operation's request to an `.http` file (with `# @name operationId`).
    func saveOperation(_ session: OperationSession, to file: HTTPFileDocument) {
        var text = file.text
        if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
        if !text.isEmpty { text += "\n" }
        text += session.httpText(in: self, includeHeader: true)
        file.text = text
        file.saveNow()
        session.savedNote = "Saved to \(file.relativePath)"
    }

    func saveOperationToNewFile(_ session: OperationSession) {
        guard let folderURL else { return }
        let name = (session.operation.operationId ?? "requests") + ".http"
        #if os(macOS)
        let panel = NSSavePanel()
        panel.directoryURL = folderURL
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [.init(filenameExtension: "http") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        #else
        // iPad: a new file in the opened folder (a free name: requests.http, requests-2.http, …).
        var url = folderURL.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folderURL.appendingPathComponent("\((name as NSString).deletingPathExtension)-\(n).http")
            n += 1
        }
        #endif
        let text = session.httpText(in: self, includeHeader: true)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            reload()
            session.savedNote = "Saved to \(url.lastPathComponent)"
        } catch {
            runError = "Could not save: \(error.localizedDescription)"
        }
    }
}

/// The editable request created by opening an operation.
@Observable
@MainActor
final class OperationSession: Identifiable {
    let collection: APICollection
    let document: OpenAPIDocument
    let operation: OpenAPIOperation
    var state: OperationFormState
    /// Text typed into the `.http` tab; when set it is sent instead of the form.
    var httpOverride: String?
    var savedNote: String?
    /// Missing required fields are flagged only after the first Send.
    var attemptedSend = false

    var key: String { collection.id + " " + operation.id }
    nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }

    init(collection: APICollection, document: OpenAPIDocument, operation: OpenAPIOperation) {
        self.collection = collection
        self.document = document
        self.operation = operation
        let gen = OperationRequestGenerator(document: document, operation: operation)
        state = gen.initialState()
    }

    var generator: OperationRequestGenerator { OperationRequestGenerator(document: document, operation: operation) }

    var validation: [String: [String]] { generator.validate(state) }

    func auth(in workspace: Workspace) -> OpenAPISecurityScheme? {
        generator.effectiveAuth(operationChoice: state.auth, collectionChoice: workspace.settings(for: collection).authSelection)
    }

    func generated(in workspace: Workspace) -> GeneratedRequest {
        let settings = workspace.settings(for: collection)
        return generator.generate(state, baseURL: workspace.baseURL(for: collection, document: document, operation: operation),
                                  auth: auth(in: workspace), authVariables: settings.authVariables ?? AuthVariables(),
                                  authProfile: settings.authProfile)
    }

    /// The `.http` text that is sent (the edited text when the user changed it).
    func httpText(in workspace: Workspace, includeHeader: Bool = true) -> String {
        if let httpOverride { return httpOverride }
        return generated(in: workspace).httpText(title: includeHeader ? operation.displayName : nil,
                                                 name: includeHeader ? operation.operationId : nil)
    }

    /// Validates an actual response against the response schema of the operation.
    func contractCheck(for response: HTTPResponseRecord) -> ContractCheck? {
        guard let spec = operation.response(for: response.statusCode) else {
            return ContractCheck(status: response.statusCode, issues: [], note: "Status \(response.statusCode) is not documented")
        }
        guard let media = MediaTypes.bestMatch(response.contentType, in: spec.content), let schema = media.schema else {
            return nil
        }
        guard media.isJSON else { return nil }
        guard let value = try? SpecValue.parseJSON(response.bodyText) else {
            return ContractCheck(status: response.statusCode, issues: [], note: "Body is not valid JSON")
        }
        let issues = SchemaValidator(direction: .response).validate(value, against: schema)
        return ContractCheck(status: response.statusCode, issues: issues, note: nil, responseKey: spec.status, contentType: media.contentType)
    }
}

struct ContractCheck {
    var status: Int
    var issues: [SchemaIssue]
    /// Undocumented status, invalid JSON.
    var note: String?
    var responseKey: String?
    var contentType: String?

    var passed: Bool { issues.isEmpty && note == nil }
    var title: String {
        if let note { return note }
        return issues.isEmpty ? "Matches schema" : issues.count == 1 ? "1 issue" : "\(issues.count) issues"
    }
}
