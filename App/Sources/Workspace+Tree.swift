import SwiftUI
import CryptoKit
import TeapotCore

// M14 "One tree": folders → .http files → requests, with an optional OpenAPI spec attached to a
// folder. The spec describes how to send the requests of the folder; the `.http` file is the
// request. Linking, drift and attachment live in TeapotCore (`SpecLinker`, `SpecAttachment`).

/// The linked state of the tree, recomputed when files, specs or attachments change.
struct TreeState {
    var files: [RequestTree.File]
    var linker: SpecLinker
    var links: [TreeRequestKey: SpecLink]
}

/// The operation a `.http` request sends, in the spec of its folder.
struct LinkedOperation {
    let collection: APICollection
    let document: OpenAPIDocument
    let operation: OpenAPIOperation
}

extension Workspace {
    /// Removed operations are remembered per opened folder, outside it (never in the user's repo).
    static func specSnapshotsURL(for folder: URL) -> URL {
        let key = SHA256.hash(data: Data(folder.standardizedFileURL.path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return URL.applicationSupportDirectory
            .appendingPathComponent("SpecSnapshots", isDirectory: true)
            .appendingPathComponent("\(folder.lastPathComponent)-\(key).json")
    }

    // MARK: Files and requests of the tree

    var treeFiles: [RequestTree.File] {
        files.map { f in
            RequestTree.File(path: f.relativePath, name: f.name, requests: f.parsed.requests.map {
                TreeRequest(file: f.relativePath, index: $0.index, method: $0.method, url: $0.url, name: $0.displayName)
            })
        }
    }

    func file(atTreePath path: String) -> HTTPFileDocument? { files.first { $0.relativePath == path } }

    /// The folder of a file (`""` = the opened folder).
    func treeFolder(of file: HTTPFileDocument) -> String { TreeFolder.of(file: file.relativePath) }

    /// Where an action of the "+" menu goes: the selected folder, or the folder of the selected file.
    var targetFolder: String {
        switch sidebarSelection {
        case .folder(let path)?: return path
        case .file(let url)?, .request(let url, _)?:
            return files.first { $0.url == url }.map(treeFolder(of:)) ?? ""
        case .operation(let cid, _)?, .collection(let cid)?:
            return specFolders[cid] ?? ""
        default:
            return selectedFile.map(treeFolder(of:)) ?? ""
        }
    }

    func url(ofTreeFolder folder: String) -> URL? {
        guard let folderURL else { return nil }
        return folder.isEmpty ? folderURL : folderURL.appendingPathComponent(folder, isDirectory: true)
    }

    /// Every folder that holds an `.http` file (and its parents), for pickers.
    var treeFolders: [String] {
        var set: Set<String> = [""]
        for f in files where !isScratch(f) { set.formUnion(TreeFolder.chain(treeFolder(of: f))) }
        for folder in specFolders.values { set.formUnion(TreeFolder.chain(folder)) }
        return set.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    // MARK: Specs of folders

    /// The folder a spec is attached to.
    func specFolder(_ collection: APICollection) -> String {
        specFolders[collection.id] ?? fileFolder(of: collection) ?? ""
    }

    func fileFolder(of collection: APICollection) -> String? {
        guard case .file = collection.source else { return nil }
        return SpecAttachment.fileFolder(of: collection.id)
    }

    /// Specs attached to exactly this folder.
    func specs(attachedTo folder: String) -> [APICollection] {
        collections.filter { specFolder($0) == folder }
    }

    /// The linked tree (cached until a file, a spec or an attachment changes).
    var treeState: TreeState {
        var h = Hasher()
        for f in files {
            h.combine(f.relativePath)
            for r in f.parsed.requests { h.combine(r.method); h.combine(r.url) }
        }
        for c in collections {
            h.combine(c.id)
            h.combine(c.document?.operations.count ?? -1)
            h.combine(c.document?.operations.first?.id)
            h.combine(c.document?.operations.last?.id)
            h.combine(c.revision)
        }
        h.combine(specFolders)
        h.combine(specRemoved)
        let key = h.finalize()
        if let cache = treeCache, cache.key == key { return cache.state }
        let tree = treeFiles
        let linker = SpecLinker(specs: collections.map { c in
            let servers = (c.document?.servers ?? []).map(\.url)
            return FolderSpec(id: c.id, folder: specFolder(c), operations: c.document?.operations,
                              removed: specRemoved[c.id] ?? [], servers: servers)
        })
        let state = TreeState(files: tree, linker: linker, links: linker.links(for: tree.flatMap(\.requests)))
        treeCache = (key, state)
        return state
    }

    func link(_ request: HTTPRequestDefinition, in file: HTTPFileDocument) -> SpecLink {
        treeState.links[TreeRequestKey(file: file.relativePath, index: request.index)] ?? .none
    }

    func linkedOperation(_ request: HTTPRequestDefinition, in file: HTTPFileDocument) -> LinkedOperation? {
        guard case .linked(let sid, let oid) = link(request, in: file), let c = collection(id: sid), let doc = c.document,
              let op = doc.operation(id: oid) else { return nil }
        return LinkedOperation(collection: c, document: doc, operation: op)
    }

    /// Operations of the specs that apply to a file (its folder's, then its parents').
    func specOperations(for file: HTTPFileDocument) -> [OpenAPIOperation] {
        let chain = TreeFolder.chain(treeFolder(of: file))
        return chain.flatMap { folder in specs(attachedTo: folder).flatMap { $0.document?.operations ?? [] } }
    }

    func unusedOperations(of collection: APICollection) -> [OpenAPIOperation] {
        let state = treeState
        return state.linker.unusedOperations(of: collection.id, links: state.links)
    }

    // MARK: Attaching

    /// Works out the folder of every spec (`SpecAttachment`): the user's choice, else the folder
    /// whose requests use it, else its file's folder or the root. Nothing is written.
    func resolveSpecAttachments() {
        let tree = treeFiles
        var folders = Set<String>([""])
        for f in tree { folders.formUnion(TreeFolder.chain(TreeFolder.of(file: f.path))) }
        // Folders without .http files count too when they exist on disk (a spec chosen for them).
        for c in collections {
            if let configured = settings(for: c).folder, let url = url(ofTreeFolder: configured),
               FileManager.default.fileExists(atPath: url.path) { folders.insert(configured) }
        }
        let candidates = collections.map { c in
            SpecAttachment.Candidate(id: c.id, fileFolder: fileFolder(of: c), configured: settings(for: c).folder,
                                     operations: c.document?.operations, servers: (c.document?.servers ?? []).map(\.url))
        }
        let resolved = SpecAttachment.resolve(candidates, requests: tree.flatMap(\.requests), folders: folders)
        if resolved != specFolders { specFolders = resolved }
    }

    /// A spec finished loading: remember its operations (removed ones are flagged on requests)
    /// and attach it again (its operations decide where).
    func collectionDidLoad(_ collection: APICollection) {
        // Removed (or replaced by a reload) while it was loading: nothing of it is shown any more.
        guard collections.contains(where: { $0 === collection }) else { return }
        if let doc = collection.document {
            let removed = specSnapshots?.record(specID: collection.id, operations: doc.operations) ?? []
            if specRemoved[collection.id] != removed { specRemoved[collection.id] = removed }
        }
        if let parent = pendingAPIFolders.removeValue(forKey: collection.id), let doc = collection.document,
           let folder = makeAPIFolder(title: doc.title, in: parent) {
            attachSpec(collection, to: folder)
            // The collection's environments: one per server, `baseUrl` in each.
            addServerEnvironments(doc.servers, folder: folder)
            sidebarSelection = .folder(folder)
            return
        }
        resolveSpecAttachments()
    }

    /// Writes the worked-out folders into `.teapot/collections.json`, so the tree stays put once
    /// the user adds a request from a spec (nothing is written before that).
    func persistSpecAttachments() {
        var changed = false
        for c in collections where settings(for: c).folder == nil {
            guard let folder = specFolders[c.id] else { continue }
            var s = settings(for: c)
            s.folder = folder
            collectionsConfig.settings[c.id] = s
            changed = true
        }
        if changed { saveCollectionsConfig() }
    }

    /// "Attach to Folder": the user's choice, saved.
    func attachSpec(_ collection: APICollection, to folder: String) {
        persistSpecAttachments()
        updateSettings(for: collection) { $0.folder = folder }
        resolveSpecAttachments()
        if !folder.isEmpty { expandedFolders.formUnion(TreeFolder.chain(folder).filter { !$0.isEmpty }) }
    }

    /// A removed operation that should not be flagged any more.
    func forgetRemovedOperation(_ operation: String, specID: String) {
        specSnapshots?.forget(specID: specID, operation: operation)
        specRemoved[specID]?.remove(operation)
    }

    /// "Auth & Server…" of a spec: its settings live in the Auth tab of an operation preview.
    func showSpecSettings(_ collection: APICollection) {
        guard let op = unusedOperations(of: collection).first ?? collection.document?.operations.first else { return }
        operationTabRequest = .auth
        sidebarSelection = .operation(collection.id, op.id)
    }

    // MARK: Adding an operation to a file

    /// "Add to File…" on an unused operation: the New Request sheet with the operation's method,
    /// path (`{id}` → `{{id}}`), required query, body example and a preview, into a file of the
    /// spec's folder (or a new `<spec>.http` there).
    func presentAddToFile(_ collection: APICollection, operation: OpenAPIOperation) {
        presentNewRequest(in: collection, operation: operation)
    }

    /// "Add to File…" in the operation preview: the request as the form has it now.
    func presentAddToFile(_ session: OperationSession) {
        presentNewRequest(in: session.collection, operation: session.operation)
        guard case .newRequest(let model)? = startSheet,
              let request = HTTPFileParser().parse(session.httpText(in: self, includeHeader: false)).requests.first else { return }
        model.url = request.url
        model.headers = request.headers
        model.body = request.body?.sourceText ?? ""
        model.onAdded = { [weak self, weak session] in
            self?.persistSpecAttachments()
            session?.savedNote = "Added to a file"
        }
    }

    // MARK: Spec check of the request and the response

    /// The request's issues against its operation, with variables resolved where possible.
    func specIssues(_ request: HTTPRequestDefinition, in file: HTTPFileDocument, operation: OpenAPIOperation) -> [SpecIssue] {
        let resolver = resolver
        let url = resolver.resolve(request.url).text
        let headers = request.headers.map { (name: $0.name, value: resolver.resolve($0.value).text) }
        let body = request.body.map { b in
            b.parts.map { part -> String in
                switch part {
                case .text(let t): t
                case .file(let p): "< " + p
                }
            }.joined(separator: "\n")
        }
        return SpecCheck.request(method: request.method, url: url, headers: headers, body: body, operation: operation)
    }

    /// The spec check of the response of the last `.http` run (nil when it has no operation).
    func specResponseCheck(for result: ExchangeResult) -> (operation: LinkedOperation, issues: [SpecIssue])? {
        guard lastOperationKey == nil, let url = lastRunFileURL, let file = files.first(where: { $0.url == url }),
              let request = file.parsed.requests[safeIndex: result.requestIndex], let response = result.response,
              let linked = linkedOperation(request, in: file) else { return nil }
        return (linked, SpecCheck.response(status: response.statusCode, contentType: response.contentType,
                                           body: response.bodyText, operation: linked.operation))
    }
}
