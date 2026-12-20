import Foundation
import Observation
import SwiftUI
import TeapotCore

/// M12 "Start an API from zero": the sheets of File ▸ New and the sidebar "+" menus.
enum StartSheet: Identifiable {
    case newFile(NewFileModel)
    case newAPI(NewAPIModel)
    case findOpenAPI(FindOpenAPIModel)
    case newRequest(NewRequestModel)
    case addOperation(AddOperationModel)
    case newFolder(NewFolderModel)
    case template(TemplatePreviewModel)

    var id: ObjectIdentifier {
        switch self {
        case .template(let m): ObjectIdentifier(m)
        case .newFolder(let m): ObjectIdentifier(m)
        case .newFile(let m): ObjectIdentifier(m)
        case .newAPI(let m): ObjectIdentifier(m)
        case .findOpenAPI(let m): ObjectIdentifier(m)
        case .newRequest(let m): ObjectIdentifier(m)
        case .addOperation(let m): ObjectIdentifier(m)
        }
    }
}

// MARK: - New HTTP File

@Observable
@MainActor
final class NewFileModel {
    @ObservationIgnored private weak var workspace: Workspace?
    var name = ""
    /// Subfolder of the opened folder ("" = the folder itself).
    var folder = ""
    var error: String?

    init(workspace: Workspace, folder: String = "") {
        self.workspace = workspace
        self.folder = folder
    }

    var subfolders: [String] {
        guard let workspace else { return [""] }
        let dirs = Set(workspace.files.filter { !workspace.isScratch($0) }.map { ($0.relativePath as NSString).deletingLastPathComponent })
        return ([""] + dirs.filter { !$0.isEmpty }.sorted())
    }

    var validation: Result<String, NewHTTPFile.NameError> {
        NewHTTPFile.validate(name, folder: folder, existing: workspace?.existingRelativePaths(in: folder) ?? [])
    }

    func create() -> Bool {
        guard let workspace, let root = workspace.folderURL else { return false }
        switch validation {
        case .failure(let e):
            error = e.description
            return false
        case .success(let path):
            let url = root.appendingPathComponent(path)
            let variable = workspace.environmentVariables(for: workspace.selectedEnvironment, file: workspace.selectedFile?.url)["baseUrl"] != nil || workspace.collections.isEmpty ? "baseUrl" : "baseUrl"
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard !FileManager.default.fileExists(atPath: url.path) else { error = NewHTTPFile.NameError.exists(path).description; return false }
                try NewHTTPFile.template(name: (path as NSString).lastPathComponent, baseVariable: variable).write(to: url, atomically: true, encoding: .utf8)
            } catch {
                self.error = "Could not create \(path): \(error.localizedDescription)"
                return false
            }
            workspace.reload()
            workspace.openFile(url, line: 6)
            return true
        }
    }
}

// MARK: - New Folder

/// A subfolder of the opened folder; New HTTP File opens in it right away (a folder without
/// `.http` files does not show in the sidebar).
@Observable
@MainActor
final class NewFolderModel {
    @ObservationIgnored private weak var workspace: Workspace?
    var name = ""
    var error: String?

    init(workspace: Workspace) { self.workspace = workspace }

    var trimmed: String { name.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/")) }

    var isValid: Bool {
        !trimmed.isEmpty && !trimmed.hasPrefix(".") && !trimmed.contains("..") && trimmed.rangeOfCharacter(from: CharacterSet(charactersIn: ":\\")) == nil
    }

    func create() -> Bool {
        guard let workspace, let root = workspace.folderURL, isValid else { error = "Enter a folder name."; return false }
        let url = root.appendingPathComponent(trimmed, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            self.error = "Could not create \(trimmed): \(error.localizedDescription)"
            return false
        }
        let folder = trimmed
        workspace.startSheet = .newFile(NewFileModel(workspace: workspace, folder: folder))
        return true
    }
}

// MARK: - New Request

@Observable
@MainActor
final class NewRequestModel {
    enum Target: Hashable {
        case file(URL)
        case newFile
        case scratch
    }

    @ObservationIgnored private weak var workspace: Workspace?
    var method = "GET"
    var customMethod = ""
    var url = ""
    var name = ""
    var tag: String?
    var headers: [HTTPHeader] = []
    /// nil = the method's skeleton.
    var body: String?
    var target: Target
    /// For `.newFile`: folder-relative path of the file (`kettle-fleet.http`, `api/teas.http`).
    var newFilePath = ""
    /// Insert below this request of the target file instead of appending.
    var insertAfter: Int?
    /// Paths of the collection the request is created for (autocomplete after the base URL).
    var pathSuggestions: [String] = []
    var title = "New Request"
    /// Called after the request was written (an operation added from a spec: the tree stays put).
    @ObservationIgnored var onAdded: (() -> Void)?
    var note: String?
    var error: String?

    init(workspace: Workspace, target: Target) {
        self.workspace = workspace
        self.target = target
    }

    var effectiveMethod: String {
        method == "Custom…" ? customMethod.trimmingCharacters(in: .whitespaces).uppercased() : method
    }

    var draft: RequestDraft {
        RequestDraft(method: effectiveMethod, url: url, name: name, tag: tag, headers: headers, body: body)
    }

    var preview: String { RequestInserter.block(for: draft) }

    var canAdd: Bool { !effectiveMethod.isEmpty && !url.trimmingCharacters(in: .whitespaces).isEmpty }

    /// A cURL command typed or pasted into the URL field becomes the whole request.
    func urlChanged(_ text: String) {
        guard CurlImporter.looksLikeCurl(text), let (d, warnings) = RequestDraft.fromCurl(text) else { return }
        method = RequestDraft.methods.contains(d.method) ? d.method : "Custom…"
        if method == "Custom…" { customMethod = d.method }
        url = d.url
        headers = d.headers
        body = d.body
        note = "Converted from cURL" + (warnings.isEmpty ? "" : " – " + warnings.joined(separator: "; "))
    }

    /// `{{` completion: variables of the current environment matching the unfinished name.
    var variableSuggestions: [String] {
        guard let workspace, let open = url.range(of: "{{", options: .backwards), !url[open.upperBound...].contains("}") else { return [] }
        let typed = String(url[open.upperBound...]).trimmingCharacters(in: .whitespaces)
        let names = workspace.environmentVariables(for: workspace.selectedEnvironment, file: workspace.selectedFile?.url).keys
            .filter { !$0.hasPrefix("Security") && (typed.isEmpty || $0.localizedCaseInsensitiveContains(typed)) }
        let dynamic = ["$uuid", "$timestamp", "$randomInt"].filter { typed.isEmpty ? false : $0.hasPrefix(typed) }
        return (names.sorted() + dynamic).prefix(8).map { $0 }
    }

    func complete(variable: String) {
        guard let open = url.range(of: "{{", options: .backwards) else { return }
        url = String(url[..<open.upperBound]) + variable + "}}"
    }

    /// Spec paths matching what follows the base URL (`{{kettleFleetUrl}}/ket…`).
    var matchingPaths: [String] {
        guard !pathSuggestions.isEmpty else { return [] }
        let rest: String
        if let close = url.range(of: "}}", options: .backwards) { rest = String(url[close.upperBound...]) } else { rest = url }
        guard !pathSuggestions.contains(rest) else { return [] }
        return pathSuggestions.filter { rest.isEmpty || rest == "/" || $0.hasPrefix(rest) }.prefix(8).map { $0 }
    }

    func complete(path: String) {
        let base = url.range(of: "}}", options: .backwards).map { String(url[..<$0.upperBound]) } ?? ""
        // `{id}` → `{{id}}`: JetBrains variables the request can fill.
        url = base + path.replacingOccurrences(of: #"\{([^}/]+)\}"#, with: "{{$1}}", options: .regularExpression)
    }

    var targets: [(Target, String)] {
        guard let workspace else { return [] }
        var out: [(Target, String)] = workspace.files.filter { !workspace.isScratch($0) }.map { (.file($0.url), $0.relativePath) }
        out.append((.newFile, "New File…"))
        out.append((.scratch, "Scratch (not committed)"))
        return out
    }

    func add() -> Bool {
        guard let workspace else { return false }
        guard canAdd else { error = "Enter a method and a URL."; return false }
        let block = preview
        do {
            let file: HTTPFileDocument
            switch target {
            case .file(let url):
                guard let f = workspace.files.first(where: { $0.url == url }) else { error = "The file is not in the folder any more."; return false }
                file = f
            case .scratch:
                file = try workspace.scratchDocument()
            case .newFile:
                file = try workspace.createEmptyHTTPFile(newFilePath)
            }
            let edit: RequestInserter.Edit
            if let index = insertAfter, case .file = target {
                edit = try RequestInserter.insert(block, after: index, in: file.text)
            } else {
                edit = RequestInserter.append(block, to: file.text)
            }
            file.text = edit.text
            file.saveNow()
            workspace.openFile(file.url, line: edit.requestLine)
            onAdded?()
            return true
        } catch {
            self.error = String(describing: error)
            return false
        }
    }
}

// MARK: - Add Operation to Spec

@Observable
@MainActor
final class AddOperationModel {
    @ObservationIgnored private weak var workspace: Workspace?
    let collection: APICollection
    let fileURL: URL
    var method = "GET"
    var path = "/"
    var summary = ""
    var tag: String
    var requestExample = ""
    var responseExample = ""
    var error: String?

    init(workspace: Workspace, collection: APICollection, fileURL: URL, tag: String = "") {
        self.workspace = workspace
        self.collection = collection
        self.fileURL = fileURL
        self.tag = tag
    }

    var isYAML: Bool { ["yaml", "yml"].contains(fileURL.pathExtension.lowercased()) }

    /// The folder whose requests the spec describes.
    var workspaceFolder: String { workspace?.specFolder(collection) ?? "" }

    func save() -> Bool {
        do {
            let text = try String(contentsOf: fileURL, encoding: .utf8)
            let op = SpecOperationInserter.Operation(method: method, path: path, summary: summary, tag: tag,
                                                     requestExample: requestExample, responseExample: responseExample)
            let edited = try SpecOperationInserter.insert(op, into: text, isYAML: isYAML)
            try edited.write(to: fileURL, atomically: true, encoding: .utf8)
        } catch let e as SpecOperationInserter.InsertError {
            error = e.description
            return false
        } catch {
            self.error = error.localizedDescription
            return false
        }
        let collection = collection
        let opID = method.uppercased() + " " + path
        Task { [weak workspace] in
            await collection.load()
            workspace?.collectionDidLoad(collection)
            workspace?.select(.operation(collection.id, opID))
        }
        return true
    }
}

// MARK: - Find OpenAPI

@Observable
@MainActor
final class FindOpenAPIModel {
    @ObservationIgnored private weak var workspace: Workspace?
    var input: String
    var steps: [DiscoveryStep] = []
    var result: DiscoveryResult?
    var isRunning = false
    var sendAuth = false
    var authHeaderName = "Authorization"
    var authHeaderValue = ""
    /// Spec URL → what was done with it ("Added by URL", "Saved as kettle.openapi.json").
    var added: [String: String] = [:]
    /// The folder the spec is attached to (`""` = the opened folder): the requests it describes.
    var folder = ""
    /// The spec goes into a new folder named after the API, inside `folder` (default).
    var newFolder = true
    var error: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let autoStart: Bool

    init(workspace: Workspace, input: String = "", autoStart: Bool = false) {
        self.workspace = workspace
        self.input = input
        self.autoStart = autoStart
    }

    func startIfRequested() {
        if autoStart, result == nil, !isRunning { start() }
    }

    func start() {
        guard let workspace else { return }
        guard OpenAPIDiscovery.normalize(input) != nil else { error = "Enter an http(s) URL."; return }
        error = nil
        steps = []
        result = nil
        isRunning = true
        var options = DiscoveryOptions()
        options.catalogs = SpecCatalog.defaultSources
        options.catalogCacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("SpecCatalogs", isDirectory: true)
        if sendAuth, !authHeaderName.isEmpty {
            let value = workspace.resolver.resolve(authHeaderValue).text
            options.authHeader = (authHeaderName, value)
        }
        let discovery = OpenAPIDiscovery(options: options, fetcher: OpenAPIDiscovery.executorFetcher(HTTPExecutor(), network: workspace.settings.network))
        let input = input
        let progress: @Sendable (DiscoveryStep) -> Void = { [weak self] step in
            Task { @MainActor in self?.update(step) }
        }
        task = Task { [weak self] in
            let result = await discovery.run(input, progress: progress)
            guard let self else { return }
            // Let queued progress updates land first.
            try? await Task.sleep(for: .milliseconds(50))
            self.result = result
            self.steps = result.steps
            self.isRunning = false
        }
    }

    private func update(_ step: DiscoveryStep) {
        guard isRunning else { return }
        if let i = steps.firstIndex(where: { $0.id == step.id }) { steps[i] = step } else { steps.append(step) }
    }

    func cancel() {
        task?.cancel()
    }

    /// Attached by URL: refreshed whenever the folder opens (and with Refresh).
    func addByURL(_ spec: DiscoveredSpec) {
        guard let workspace, added[spec.id] == nil, !isRunning, !alreadyThere(spec) else { return }
        guard newFolder else {
            let existed = workspace.addSpecURL(spec.url.absoluteString, attachTo: folder)
            added[spec.id] = (existed ? "Already attached – refreshed, attached to " : "Attached by URL to ") + FolderLabel.text(folder)
            return
        }
        let existed = workspace.addSpecURLInNewFolder(spec.url.absoluteString, parent: folder)
        added[spec.id] = existed ? "Already attached – refreshed" : "Attached by URL in a new folder"
    }

    /// A spec with this very text is already in the tree: no second copy, no second folder.
    private func alreadyThere(_ spec: DiscoveredSpec) -> Bool {
        guard let workspace, let c = workspace.collections.first(where: { $0.contentHash == spec.contentHash }) else { return false }
        let f = workspace.specFolder(c)
        workspace.revealFolder(f)
        workspace.sidebarSelection = f.isEmpty ? .collection(c.id) : .folder(f)
        added[spec.id] = "Already attached to " + FolderLabel.text(f)
        return true
    }

    /// Saved into the chosen folder (committed with its requests) and attached to it. Saving the
    /// same spec again reuses its file.
    func download(_ spec: DiscoveredSpec) {
        guard added[spec.id] == nil, !isRunning, let workspace, let root = workspace.folderURL, !alreadyThere(spec),
              let target = newFolder ? workspace.makeAPIFolder(title: spec.title, in: self.folder) : self.folder,
              let folder = workspace.url(ofTreeFolder: target) else { return }
        let (url, exists) = spec.saveTarget(in: folder)
        let name = url.lastPathComponent
        if !exists {
            do {
                try spec.text.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                self.error = "Could not save \(name): \(error.localizedDescription)"
                return
            }
        }
        workspace.addSpecFile(url, folderURL: root, attachTo: target)
        added[spec.id] = (exists ? "Already saved as " : "Saved as ") + (target.isEmpty ? name : target + "/" + name)
    }
}

// MARK: - New API

@Observable
@MainActor
final class NewAPIModel {
    enum AuthKind: String, CaseIterable, Identifiable {
        case none = "None", bearer = "Bearer token", basic = "Basic", apiKey = "API key header", oauth2 = "OAuth 2"
        var id: String { rawValue }
    }

    struct EnvRow: Identifiable, Hashable {
        let id = UUID()
        var name: String
        var url: String
    }

    @ObservationIgnored private weak var workspace: Workspace?
    var name = ""
    var environments: [EnvRow] = NewAPISpec.defaultEnvironments.map { EnvRow(name: $0.name, url: "") }
    var authKind: AuthKind = .none
    var token = ""
    var username = ""
    var password = ""
    var apiKeyHeader = "X-API-Key"
    var apiKeyValue = ""
    var oauth = NewAPISpec.OAuth()
    var secretStorage: NewAPISpec.SecretStorage = .privateFile
    var createOpenAPI = false
    var addToGitignore = true
    /// The `.http` file (and the spec) go into a new folder named after the API.
    var ownFolder = true
    var error: String?

    init(workspace: Workspace) {
        self.workspace = workspace
    }

    var isGitRepository: Bool {
        guard let folder = workspace?.folderURL else { return false }
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git").path)
    }

    var spec: NewAPISpec {
        let auth: NewAPISpec.Auth = switch authKind {
        case .none: .none
        case .bearer: .bearer(token: token)
        case .basic: .basic(username: username, password: password)
        case .apiKey: .apiKey(header: apiKeyHeader, value: apiKeyValue)
        case .oauth2: .oauth2(oauth)
        }
        var spec = NewAPISpec(name: name, environments: environments.map { .init(name: $0.name.trimmingCharacters(in: .whitespaces), baseURL: $0.url) },
                              auth: auth, secretStorage: secretStorage, createOpenAPI: createOpenAPI, addToGitignore: addToGitignore)
        spec.ownFolder = ownFolder
        return spec
    }

    var context: NewAPIContext? {
        guard let workspace, let folder = workspace.folderURL else { return nil }
        let fm = FileManager.default
        let existing = Set((try? fm.contentsOfDirectory(atPath: folder.path)) ?? [])
        let gitignore = try? String(contentsOf: folder.appendingPathComponent(".gitignore"), encoding: .utf8)
        let others = workspace.files.contains { !workspace.isScratch($0) } || !workspace.collections.isEmpty
        return NewAPIContext(store: workspace.envStore, existingPaths: existing, hasOtherAPIs: others, isGitRepository: isGitRepository,
                             gitignore: gitignore, collections: workspace.collectionsConfig)
    }

    var plan: Result<NewAPIPlan, Error> {
        guard let context else { return .failure(NewAPIGenerator.PlanError.missingName) }
        return Result { try NewAPIGenerator.plan(spec, context: context) }
    }

    /// Set while (and after) Create writes the files: a second tap does not write them again.
    private(set) var isCreating = false

    func create() -> Bool {
        guard !isCreating, let workspace, let folder = workspace.folderURL else { return false }
        isCreating = true
        do {
            let plan = try plan.get()
            for item in plan.keychainItems {
                try workspace.secrets.write(item.value, account: item.account, synchronizable: false)
            }
            try plan.writePlainFiles(to: folder)
            var store = plan.store
            try store.save()
            workspace.reload()
            workspace.openFile(folder.appendingPathComponent(plan.httpPath), line: nil)
            if let first = workspace.selectedFile?.parsed.requests.first { workspace.reveal(line: first.requestLineRange.startLine) }
            return true
        } catch {
            self.error = String(describing: error)
            isCreating = false
            return false
        }
    }
}

// MARK: - Workspace actions

extension Workspace {
    var scratchURL: URL? { folderURL.map(ScratchFile.url(in:)) }

    func isScratch(_ file: HTTPFileDocument) -> Bool {
        file.url.standardizedFileURL == scratchURL?.standardizedFileURL
    }

    var scratchFile: HTTPFileDocument? { files.first(where: isScratch) }

    /// The scratch document, created on first use (and kept out of git).
    func scratchDocument() throws -> HTTPFileDocument {
        if let scratchFile { return scratchFile }
        guard let folder = folderURL, let url = scratchURL else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            try ScratchFile.header.write(to: url, atomically: true, encoding: .utf8)
        }
        // In a git repository the scratch file is listed in .gitignore right away.
        if FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git").path) {
            let ignoreURL = folder.appendingPathComponent(".gitignore")
            let current = (try? String(contentsOf: ignoreURL, encoding: .utf8)) ?? ""
            let updated = GitIgnore.appending([ScratchFile.relativePath], to: current)
            if updated != current { try? updated.write(to: ignoreURL, atomically: true, encoding: .utf8) }
        }
        let doc = HTTPFileDocument(url: url, relativePath: ScratchFile.relativePath, text: try String(contentsOf: url, encoding: .utf8))
        addFile(doc)
        return doc
    }

    /// A new, empty `.http` file (New Request ▸ New File…).
    func createEmptyHTTPFile(_ path: String) throws -> HTTPFileDocument {
        guard let folder = folderURL else { throw CocoaError(.fileNoSuchFile) }
        let dir = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        switch NewHTTPFile.validate(name, folder: dir, existing: existingRelativePaths(in: dir)) {
        case .failure(let e): throw e
        case .success(let rel):
            let url = folder.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "".write(to: url, atomically: true, encoding: .utf8)
            let doc = HTTPFileDocument(url: url, relativePath: rel, text: "")
            addFile(doc)
            return doc
        }
    }

    /// Folder-relative paths of the files in `subfolder` (name clashes, case-insensitive).
    func existingRelativePaths(in subfolder: String) -> Set<String> {
        guard let folder = folderURL else { return [] }
        let dir = subfolder.isEmpty ? folder : folder.appendingPathComponent(subfolder)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return Set(names.map { subfolder.isEmpty ? $0 : subfolder + "/" + $0 })
    }

    /// Selects a file (and the request at `line`): the editor on Mac / iPad, the card on iPhone.
    func openFile(_ url: URL, line: Int?) {
        selectedFileURL = url
        expandedFiles.insert(url)
        guard let file = files.first(where: { $0.url == url }) else { return }
        if let line, let request = file.parsed.requests.first(where: { $0.requestLineRange.startLine == line }) ?? file.parsed.request(atLine: line) {
            sidebarSelection = .request(url, request.index)
            reveal(line: request.requestLineRange.startLine)
            if isCompactLayout {
                compactPath = [.file(url), .request(RequestReference(fileURL: url, request: request))]
            }
        } else {
            sidebarSelection = .file(url)
            if let line { reveal(line: line) }
            if isCompactLayout { compactPath = [.file(url)] }
        }
    }

    // MARK: Presenting

    func presentNewFile(in folder: String? = nil) {
        guard folderURL != nil else { return }
        let target = folder ?? targetFolder
        startSheet = .newFile(NewFileModel(workspace: self, folder: target == CollectionsConfig.directoryName ? "" : target))
    }

    func presentNewAPI() {
        guard folderURL != nil else { return }
        startSheet = .newAPI(NewAPIModel(workspace: self))
    }

    /// Find OpenAPI…: the spec found is attached to `folder` (default: the selected folder).
    func presentFindOpenAPI(_ input: String = "", autoStart: Bool = false, attachTo folder: String? = nil) {
        guard folderURL != nil else { return }
        let model = FindOpenAPIModel(workspace: self, input: input, autoStart: autoStart)
        let target = folder ?? targetFolder
        model.folder = target == CollectionsConfig.directoryName ? "" : target
        startSheet = .findOpenAPI(model)
    }

    /// New Request (⌘T): into the selected file, or Scratch when there is none.
    func presentNewRequest(_ draft: RequestDraft = RequestDraft(), target: NewRequestModel.Target? = nil, insertAfter: Int? = nil) {
        guard folderURL != nil else { return }
        let fallback: NewRequestModel.Target = selectedFile.map { .file($0.url) } ?? (files.isEmpty ? .newFile : .scratch)
        let model = NewRequestModel(workspace: self, target: target ?? fallback)
        model.method = RequestDraft.methods.contains(draft.method.uppercased()) ? draft.method.uppercased() : (draft.method.isEmpty ? "GET" : "Custom…")
        if model.method == "Custom…" { model.customMethod = draft.method }
        model.url = draft.url.isEmpty ? (environmentVariables(for: selectedEnvironment, file: selectedFile?.url)["baseUrl"] != nil ? "{{baseUrl}}/" : "") : draft.url
        model.name = draft.name
        model.tag = draft.tag
        model.headers = draft.headers
        model.body = draft.body
        model.insertAfter = insertAfter
        if case .newFile = model.target { model.newFilePath = "requests.http" }
        startSheet = .newRequest(model)
    }

    /// "Add to File…" on an unused operation (or a new request for a spec): the URL starts with the
    /// spec's server as an environment variable (an existing one with the same value, or
    /// `<name>Url` added to the current environment); the target is a file of the spec's folder,
    /// else `<stem>.http` in it. The sheet previews the request before anything is written.
    func presentNewRequest(in collection: APICollection, tag: String? = nil, operation: OpenAPIOperation? = nil) {
        guard let folder = folderURL else { return }
        let base = serverVariable(for: collection)
        var draft = RequestDraft(method: operation?.method ?? "GET", url: base.map { "{{\($0)}}" } ?? "", tag: tag ?? operation?.tags.first)
        if let operation {
            draft.url += operation.path.replacingOccurrences(of: #"\{([^}/]+)\}"#, with: "{{$1}}", options: .regularExpression)
            // The request's name: the summary, else `METHOD /path`; the operationId as `# @name`
            // when another operation of the spec has the same summary.
            let summary = operation.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            draft.name = summary.isEmpty ? "\(operation.method.uppercased()) \(operation.path)" : summary
            if !summary.isEmpty, (collection.document?.operations.filter { $0.summary == operation.summary }.count ?? 0) > 1 {
                draft.id = operation.operationId
            }
            if let body = operation.requestBody, let media = body.content.first(where: \.isJSON) ?? body.content.first {
                draft.headers = [HTTPHeader(name: "Content-Type", value: media.contentType)]
                draft.body = media.allExamples.first?.value.map { $0.json(pretty: true) } ?? (media.isJSON ? "{\n  \n}" : "")
            }
            let query = operation.parameters.filter { $0.location == .query && $0.required }
            if !query.isEmpty { draft.url += "?" + query.map { "\($0.name)={{\($0.name)}}" }.joined(separator: "&") }
        } else {
            draft.url += "/"
        }
        // An operation goes to the request file of its path group (`OperationGroup`: folders per
        // static segment, `device.http` for `/…/device/{id}`); otherwise a file of the spec's
        // folder: the selected one, else the first; else `<stem>.http` there.
        let specFolder = specFolder(collection)
        let stem = collection.fileName.replacingOccurrences(of: #"(\.openapi|\.swagger)?\.(json|ya?ml)$"#, with: "", options: [.regularExpression, .caseInsensitive])
        var relative = operation.flatMap { OperationGroup.file(of: $0.path) } ?? ((stem.isEmpty ? NewAPIGenerator.slug(collection.name) : stem) + ".http")
        if !specFolder.isEmpty { relative = specFolder + "/" + relative }
        let groupFile = files.first { $0.url.standardizedFileURL == folder.appendingPathComponent(relative).standardizedFileURL }
        let inFolder = files.filter { !isScratch($0) && treeFolder(of: $0) == specFolder }
        let existing = operation.map { OperationGroup.file(of: $0.path) != nil } == true ? groupFile
            : (inFolder.first { $0.url == selectedFileURL } ?? inFolder.first ?? groupFile)
        presentNewRequest(draft, target: existing.map { .file($0.url) } ?? .newFile)
        if case .newRequest(let model)? = startSheet {
            model.newFilePath = relative
            model.pathSuggestions = Array(Set(collection.document?.operations.map(\.path) ?? [])).sorted()
            model.title = operation.map { "Add \($0.method) \($0.path) to File" } ?? "New Request in \(collection.name)"
            // The worked-out attachments are written once the user adds a request from the spec.
            model.onAdded = { [weak self] in self?.persistSpecAttachments() }
        }
    }

    /// The variable holding the collection's first server, in the env files of the spec's folder
    /// (the collection): one with that value is reused; a folder without `baseUrl` gets an
    /// environment per server (`addServerEnvironments`); else `<collection>Url` is added to the
    /// folder's environments.
    func serverVariable(for collection: APICollection) -> String? {
        let folder = specFolder(collection)
        let folderFile = url(ofTreeFolder: folder)?.appendingPathComponent("x.http")
        let visible = environmentVariables(for: environment(forFile: folderFile), file: folderFile)
        guard let doc = collection.document, let server = doc.servers.first?.resolvedURL([:]), server.contains("://") else {
            return visible["baseUrl"] != nil ? "baseUrl" : nil
        }
        if let (name, _) = visible.first(where: { $0.value == server || $0.value == server + "/" }) {
            return name
        }
        if addServerEnvironments(doc.servers, folder: folder) { return "baseUrl" }
        let name = NewAPIGenerator.variablePrefix(collection.name) + "Url"
        let store = envScopes.store(at: folder)
        let envs = store.environmentNames.isEmpty ? [EnvironmentSet.sharedKey] : store.environmentNames
        for env in envs where store.variables(for: env, secrets: secrets)[name] == nil {
            addVariable(name, env: env, folder: folder, value: server, location: .publicFile)
        }
        return name
    }

    /// A collection made from a spec: `http-client.env.json` of its folder gets an environment per
    /// server with `baseUrl` (`OpenAPIServer.environments`), unless the folder defines `baseUrl`
    /// already. The first one becomes the collection's environment. Returns whether it wrote any.
    @discardableResult
    func addServerEnvironments(_ servers: [OpenAPIServer], folder: String) -> Bool {
        let store = envScopes.store(at: folder)
        let defined = ([EnvironmentSet.sharedKey] + store.environmentNames).contains { env in
            store.documents.contains { $0.entry("baseUrl", in: env) != nil }
        }
        let envs = OpenAPIServer.environments(servers)
        guard !defined, !envs.isEmpty else { return false }
        for env in envs { addVariable("baseUrl", env: env.name, folder: folder, value: env.baseUrl, location: .publicFile) }
        // The new environments belong to the folder: its first one is the collection's choice.
        if rememberedEnvironment(owner: folder) == nil { rememberEnvironment(envs.first?.name, owner: folder) }
        if envChain.folders.contains(folder) { environmentScopeDidChange() }
        return true
    }

    func presentAddOperation(to collection: APICollection, tag: String = "") {
        guard case .file(let url) = collection.source else { return }
        startSheet = .addOperation(AddOperationModel(workspace: self, collection: collection, fileURL: url, tag: tag))
    }

    /// "Add Operation to Spec…" on an undocumented request: method and path from the request
    /// (`{{id}}` segments become `{id}`), the body as the request example.
    func presentAddOperation(to collection: APICollection, from request: HTTPRequestDefinition) {
        presentAddOperation(to: collection)
        guard case .addOperation(let model)? = startSheet else { return }
        model.method = request.method.uppercased()
        let segments = OperationMatcher.pathSegments(request.url).map { seg -> String in
            guard seg.hasPrefix("{{"), seg.hasSuffix("}}") else { return seg }
            return "{" + seg.dropFirst(2).dropLast(2).trimmingCharacters(in: .whitespaces) + "}"
        }
        model.path = "/" + segments.joined(separator: "/")
        model.summary = request.name ?? ""
        if let body = request.body?.sourceText, body.trimmingCharacters(in: .whitespaces).hasPrefix("{") { model.requestExample = body }
    }

    // MARK: Request actions (sidebar context menus)

    func duplicateRequest(_ index: Int, in file: HTTPFileDocument) {
        do {
            let edit = try RequestInserter.duplicate(index, in: file.text)
            file.text = edit.text
            file.saveNow()
            openFile(file.url, line: edit.requestLine)
        } catch {
            runError = String(describing: error)
        }
    }

    /// Move to…: a request (usually a scratch one) appended to another file.
    func moveRequest(_ index: Int, from source: HTTPFileDocument, to target: HTTPFileDocument) {
        guard source.url != target.url else { return }
        do {
            let (newSource, edit) = try RequestInserter.move(index, from: source.text, to: target.text)
            target.text = edit.text
            target.saveNow()
            source.text = newSource
            source.saveNow()
            openFile(target.url, line: edit.requestLine)
        } catch {
            runError = String(describing: error)
        }
    }

    /// Appends a document the scan does not see (scratch, a file created just now).
    func addFile(_ doc: HTTPFileDocument) {
        guard !files.contains(where: { $0.url.standardizedFileURL == doc.url.standardizedFileURL }) else { return }
        appendFile(doc)
    }
}
