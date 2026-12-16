import AppKit
import Foundation
import Observation
import TeapotCore

/// One `.http` file in the opened folder.
@Observable
@MainActor
final class HTTPFileDocument: Identifiable {
    let url: URL
    let relativePath: String
    private(set) var parsed: HTTPFile
    private(set) var isDirty = false
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    nonisolated var id: URL { url }
    var name: String { url.lastPathComponent }

    var text: String {
        didSet {
            guard text != oldValue else { return }
            parsed = HTTPFileParser().parse(text)
            isDirty = true
            scheduleSave()
        }
    }

    init(url: URL, relativePath: String, text: String) {
        self.url = url
        self.relativePath = relativePath
        self.text = text
        parsed = HTTPFileParser().parse(text)
    }

    /// Debounced autosave — the folder is the source of truth (JetBrains / git compatible).
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    func saveNow() {
        guard isDirty else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            isDirty = false
        } catch {
            NSLog("Teapot: save failed for \(url.path): \(error)")
        }
    }
}

struct HistoryEntry: Identifiable {
    let id = UUID()
    let method: String
    let title: String
    let status: Int?
    let fileURL: URL
    let requestIndex: Int
}

enum SidebarItem: Hashable {
    case file(URL)
    case request(URL, Int)
}

@Observable
@MainActor
final class Workspace {
    // Folder & files
    private(set) var folderURL: URL?
    private(set) var files: [HTTPFileDocument] = []
    var selectedFileURL: URL?
    var sidebarSelection: SidebarItem?
    var expandedFiles: Set<URL> = []
    private(set) var folderError: String?

    // Environments
    private(set) var environments = EnvironmentSet()
    private(set) var environmentError: String?
    var selectedEnvironment: String? {
        didSet { UserDefaults.standard.set(selectedEnvironment, forKey: Keys.environment) }
    }

    // Editor state
    var cursorLine = 1
    /// Bumped to ask the editor to move the caret to a line (e.g. sidebar click).
    private(set) var revealRequest: (line: Int, token: Int)?

    // Response state
    private(set) var response: HTTPResponseRecord?
    private(set) var responseRequestTitle: String?
    private(set) var runError: String?
    private(set) var isRunning = false
    private(set) var history: [HistoryEntry] = []
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private let executor = HTTPExecutor()
    @ObservationIgnored private var accessedURL: URL?

    private enum Keys {
        static let bookmark = "folderBookmark"
        static let environment = "selectedEnvironment"
        static let followRedirects = "followRedirects"
        static let timeout = "requestTimeout"
    }

    init() {
        UserDefaults.standard.register(defaults: [Keys.followRedirects: true, Keys.timeout: 30.0])
        selectedEnvironment = UserDefaults.standard.string(forKey: Keys.environment)
    }

    var selectedFile: HTTPFileDocument? {
        files.first { $0.url == selectedFileURL }
    }

    var currentRequest: HTTPRequestDefinition? {
        selectedFile?.parsed.request(atLine: cursorLine)
    }

    var settings: ExecutionSettings {
        let d = UserDefaults.standard
        return ExecutionSettings(followRedirects: d.bool(forKey: Keys.followRedirects), timeout: max(1, d.double(forKey: Keys.timeout)))
    }

    var resolver: VariableResolver {
        VariableResolver(
            fileVariables: selectedFile?.parsed.variables ?? [:],
            environment: environments.variables(for: selectedEnvironment)
        )
    }

    // MARK: - Folder handling

    func restore() {
        if UserDefaults.standard.bool(forKey: "TeapotOpenSamples") {
            openSamples()
            return
        }
        guard let data = UserDefaults.standard.data(forKey: Keys.bookmark) else { return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            UserDefaults.standard.removeObject(forKey: Keys.bookmark)
            return
        }
        open(folder: url, saveBookmark: stale)
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        panel.message = "Choose a folder with .http files"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(folder: url, saveBookmark: true)
    }

    /// Copies the bundled samples into the app container (so they are editable) and opens them.
    func openSamples() {
        guard let bundled = Bundle.main.url(forResource: "samples", withExtension: nil) else { return }
        let fm = FileManager.default
        let target = URL.applicationSupportDirectory.appendingPathComponent("Samples", isDirectory: true)
        if !fm.fileExists(atPath: target.path) {
            try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.copyItem(at: bundled, to: target)
        }
        open(folder: target, saveBookmark: true)
    }

    func open(folder url: URL, saveBookmark: Bool) {
        accessedURL?.stopAccessingSecurityScopedResource()
        accessedURL = url.startAccessingSecurityScopedResource() ? url : nil
        folderURL = url
        if saveBookmark {
            let data = (try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil))
                ?? (try? url.bookmarkData())
            UserDefaults.standard.set(data, forKey: Keys.bookmark)
        }
        reload()
    }

    func reload() {
        guard let folderURL else { return }
        for f in files { f.saveNow() }
        folderError = nil
        files = Self.scan(folderURL).compactMap { fileURL in
            do {
                let text = try String(contentsOf: fileURL, encoding: .utf8)
                let rel = fileURL.path.replacingOccurrences(of: folderURL.path + "/", with: "")
                return HTTPFileDocument(url: fileURL, relativePath: rel, text: text)
            } catch {
                folderError = "Could not read \(fileURL.lastPathComponent): \(error.localizedDescription)"
                return nil
            }
        }
        loadEnvironments()
        if selectedFile == nil { selectedFileURL = files.first?.url }
        expandedFiles.formUnion(files.prefix(3).map(\.url))
    }

    func loadEnvironments() {
        guard let folderURL else { return }
        do {
            environments = try EnvironmentSet.load(from: folderURL)
            environmentError = nil
        } catch {
            environments = EnvironmentSet()
            environmentError = String(describing: error)
        }
        if let sel = selectedEnvironment, !environments.names.contains(sel) { selectedEnvironment = nil }
        if selectedEnvironment == nil { selectedEnvironment = environments.names.first }
    }

    static func scan(_ root: URL) -> [URL] {
        let skip: Set<String> = ["node_modules", ".git", ".build", "build", "DerivedData", "Pods"]
        guard let e = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        var out: [URL] = []
        for case let url as URL in e {
            if skip.contains(url.lastPathComponent) { e.skipDescendants(); continue }
            if e.level > 6 { e.skipDescendants(); continue }
            if ["http", "rest"].contains(url.pathExtension.lowercased()) { out.append(url) }
        }
        return out.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    // MARK: - Navigation

    func select(_ item: SidebarItem?) {
        sidebarSelection = item
        switch item {
        case .file(let url):
            selectedFileURL = url
        case .request(let url, let index):
            selectedFileURL = url
            if let req = selectedFile?.parsed.requests[safeIndex: index] {
                reveal(line: req.requestLineRange.startLine)
            }
        case nil: break
        }
    }

    func reveal(line: Int) {
        cursorLine = line
        revealRequest = (line, (revealRequest?.token ?? 0) + 1)
    }

    // MARK: - Running

    func runAtCursor() {
        guard let file = selectedFile, let req = file.parsed.request(atLine: cursorLine) ?? file.parsed.requests.first else {
            runError = "Place the cursor inside a request to run it."
            return
        }
        run(req, in: file)
    }

    func run(_ request: HTTPRequestDefinition, in file: HTTPFileDocument) {
        runTask?.cancel()
        runError = nil
        isRunning = true
        responseRequestTitle = "\(request.method) \(request.displayName)"
        let builder = RequestBuilder(
            resolver: VariableResolver(fileVariables: file.parsed.variables, environment: environments.variables(for: selectedEnvironment)),
            baseDirectory: file.url.deletingLastPathComponent()
        )
        let settings = settings
        runTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isRunning = false }
            do {
                let prepared = try builder.build(request)
                let result = try await executor.execute(prepared, settings: settings)
                guard !Task.isCancelled else { return }
                response = result
                record(request, file: file, status: result.statusCode)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                response = nil
                runError = String(describing: error)
                record(request, file: file, status: nil)
            }
        }
    }

    func cancelRun() {
        runTask?.cancel()
        isRunning = false
    }

    private func record(_ request: HTTPRequestDefinition, file: HTTPFileDocument, status: Int?) {
        history.insert(HistoryEntry(method: request.method, title: request.displayName, status: status,
                                    fileURL: file.url, requestIndex: request.index), at: 0)
        if history.count > 20 { history.removeLast(history.count - 20) }
    }

    /// Runs a request by name once the folder is loaded (used for demo screenshots).
    func autoRunIfRequested() {
        guard let name = UserDefaults.standard.string(forKey: "TeapotAutoRun") else { return }
        for file in files {
            if let req = file.parsed.requests.first(where: { $0.name == name || $0.tags["name"] == name }) {
                selectedFileURL = file.url
                sidebarSelection = .request(file.url, req.index)
                reveal(line: req.requestLineRange.startLine)
                run(req, in: file)
                return
            }
        }
    }
}

extension Array {
    subscript(safeIndex index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
