import SwiftUI
import CryptoKit
import UniformTypeIdentifiers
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
            try save()
        } catch {
            NSLog("Teapot: save failed for \(url.path): \(error)")
        }
    }

    /// Writes the text now; throws when the file cannot be written.
    func save() throws {
        saveTask?.cancel()
        try text.write(to: url, atomically: true, encoding: .utf8)
        isDirty = false
        // Other windows (iPad / iPhone Duo scenes) showing the same file pick the text up.
        NotificationCenter.default.post(name: Self.didSave, object: self, userInfo: ["url": url, "text": text])
    }

    /// Posted after a document was written; `userInfo` has the `url` and the saved `text`.
    static let didSave = Notification.Name("TeapotDocumentDidSave")

    /// Takes the text another window saved, unless this copy has unsaved edits of its own.
    func adoptSavedText(_ newText: String) {
        guard !isDirty, newText != text else { return }
        text = newText
        saveTask?.cancel()
        isDirty = false
    }
}

struct HistoryEntry: Identifiable {
    let id = UUID()
    let method: String
    let title: String
    let status: Int?
    /// What selecting the entry opens (an `.http` request or an OpenAPI operation).
    let item: SidebarItem
}

enum SidebarItem: Hashable {
    case file(URL)
    case request(URL, Int)
    /// A spec (formerly a collection) attached to the opened folder: its badge row.
    case collection(String)
    /// M14: a folder of the one tree, by its folder-relative path.
    case folder(String)
    /// Spec id + operation id (`POST /orders`): an unused operation, greyed in the tree.
    case operation(String, String)
    /// A History row: its own selection value (selecting it opens the entry's item).
    case history(UUID)
}

@Observable
@MainActor
final class Workspace {
    // Folder & files
    private(set) var folderURL: URL?
    private(set) var files: [HTTPFileDocument] = []
    /// File ▸ New and the sidebar "+" menus (New HTTP File, New Request, New Folder, …).
    var startSheet: StartSheet?
    /// "Removed … – Undo" at the bottom of the window (⌘Z while it shows).
    var undoToast: UndoToast?
    /// The window's undo manager (set by the root view): Form edits of a file's text are
    /// registered here, so Edit ▸ Undo (⌘Z) takes them back, in the editor or the Form.
    @ObservationIgnored weak var undoManager: UndoManager?
    /// Collapsed sidebar sections ("collections", "files", "history"), per device.
    var collapsedSections: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "TeapotCollapsedSections") ?? ["templates"]) {
        didSet { UserDefaults.standard.set(Array(collapsedSections).sorted(), forKey: "TeapotCollapsedSections") }
    }
    var selectedFileURL: URL? {
        didSet {
            if oldValue?.deletingLastPathComponent() != selectedFileURL?.deletingLastPathComponent() { updateEnvironmentScope() }
        }
    }
    var sidebarSelection: SidebarItem? {
        didSet { if oldValue != sidebarSelection { updateEnvironmentScope() } }
    }
    var expandedFiles: Set<URL> = []
    private(set) var folderError: String?

    // OpenAPI collections
    var collections: [APICollection] = []
    var collectionsConfig = CollectionsConfig()
    var collectionsError: String?
    var expandedCollections: Set<String> = []
    /// The first load of the opened folder expanded its first rows (later reloads do not).
    @ObservationIgnored var collectionsExpansionSeeded = false
    @ObservationIgnored var filesExpansionSeeded = false
    /// `collectionID + " " + tag`.
    var expandedTags: Set<String> = []
    // M14 one tree
    /// Expanded folder rows (folder-relative paths).
    var expandedFolders: Set<String> = []
    /// Specs added by URL that move into a new folder named after their title once loaded: id → parent folder.
    @ObservationIgnored var pendingAPIFolders: [String: String] = [:]
    @ObservationIgnored var foldersExpansionSeeded = false
    /// The folder each spec is attached to (worked out, or chosen in `.teapot/collections.json`).
    var specFolders: [String: String] = [:]
    /// Operations each spec lost since an earlier load (from `specSnapshots`).
    var specRemoved: [String: Set<String>] = [:]
    @ObservationIgnored var specSnapshots: SpecSnapshotStore?
    @ObservationIgnored var treeCache: (key: Int, state: TreeState)?
    /// The tree's filter menu: unused operations of the specs (default hidden, counted on the folder).
    var showUnusedOperations = UserDefaults.standard.bool(forKey: "TeapotShowUnusedOperations") {
        didSet { UserDefaults.standard.set(showUnusedOperations, forKey: "TeapotShowUnusedOperations") }
    }
    /// The tree's filter menu: only requests whose operation was removed or that are undocumented.
    var showOnlyDrift = false
    /// The operation documentation panel next to the editor.
    var showSpecDocs = UserDefaults.standard.object(forKey: "TeapotShowSpecDocs") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showSpecDocs, forKey: "TeapotShowSpecDocs") }
    }
    /// The operation preview opens on this tab (Auth & Server… of a spec).
    var operationTabRequest: OperationTab?
    /// The file of the last `.http` run (the response's spec check).
    var lastRunFileURL: URL?
    @ObservationIgnored var sessions: [String: OperationSession] = [:]
    /// The operation whose request ran last (for the contract check in the response panel).
    var lastOperationKey: String?

    // Environments
    private(set) var environments = EnvironmentSet()
    private(set) var environmentError: String?
    /// The environment of the current collection (remembered per collection on this device).
    var selectedEnvironment: String? {
        didSet {
            UserDefaults.standard.set(selectedEnvironment, forKey: Keys.environment)
            rememberEnvironment(selectedEnvironment, owner: environmentOwner)
            if oldValue != selectedEnvironment {
                configureAuth()
                refreshNetworkWarnings()
                cookieRevision += 1
            }
        }
    }

    // Variables & secrets (M4)
    /// The env files of every directory of the folder, loaded per directory on first use.
    @ObservationIgnored var envScopes = EnvironmentScopes(root: URL(fileURLWithPath: NSTemporaryDirectory()))
    /// The env files that apply to the current collection (`envScopeFolder`): its directory, then
    /// each parent up to the opened folder (JetBrains: the nearest directory that defines an
    /// environment wins; `$shared` values are collection variables, nearest folder first).
    private(set) var envChain = EnvironmentChain(stores: [EnvironmentStore()])
    /// The current collection: the folder of the selected file, the selected folder, or the folder
    /// the selected spec is attached to ("" = the opened folder).
    private(set) var envScopeFolder = ""
    /// Shown under the environment picker when the selected file's directories do not define the
    /// environment that was selected for the previous file.
    private(set) var environmentScopeNote: String?
    @ObservationIgnored private var envWatchTask: Task<Void, Never>?

    /// The env files `selectedEnvironment` is read from and edited in (both files of one directory).
    var envStore: EnvironmentStore {
        get { envStore(for: selectedEnvironment) }
        set { envScopes.update(newValue, at: envScopes.relativeDirectory(of: newValue)); rebuildEnvChain() }
    }

    func envStore(for env: String?) -> EnvironmentStore {
        envChain.stores[envChain.editTargetIndex(for: env)]
    }

    /// "From api/http-client.env.json": where the selected environment is read from.
    var environmentSourceDescription: String {
        let store = envStore
        guard !store.documents.isEmpty else {
            return "No http-client.env.json in this file's folder or its parents"
        }
        let dir = envScopes.relativeDirectory(of: store)
        let names = store.documents.map(\.fileName).joined(separator: " + ")
        return "From " + (dir.isEmpty ? names : "\(dir)/ – \(names)")
    }

    /// Environments the selected file can use (nearest directory first).
    var environmentNames: [String] { envChain.environmentNames }
    @ObservationIgnored let secrets: SecretStore
    /// OAuth tokens obtained this session — masked like other secrets.
    var obtainedTokens: [String] = []
    var variablesError: String?

    // Auth profiles (M4)
    @ObservationIgnored let authManager: AuthManager
    @ObservationIgnored let authAgent = WebAuthAgent()
    var authStatuses: [AuthProfileStatus] = []
    var authBusy: Set<String> = []
    var authErrors: [String: String] = [:]
    var deviceCode: (profile: String, device: DeviceAuthorization)?
    /// A silent refresh failed: "Session expired – Sign in again".
    var expiredSession: String?
    @ObservationIgnored var templateCatalog: [TemplateInfo]?
    /// Files the user changed in the Samples copy of 1.0 (the one-time "Save…" banner).
    var editedSamples: [String] = []
    /// Collections whose "Set up sign-in" banner was dismissed (this run).
    var dismissedAuthBanners: Set<String> = []
    /// openIdConnect discovery URL → its `authorization_endpoint` ("Sign in with this API").
    var discoveredAuthEndpoints: [String: URL] = [:]
    @ObservationIgnored var proactiveRefreshTask: Task<Void, Never>?

    // JWT inspector (M4)
    var jwtInput = ""

    // GraphQL (M5)
    let graphQL = GraphQLModel()
    /// Messages of the running subscription (the result arrives when it ends).
    private(set) var liveStream: [GQLStreamMessage] = []
    @ObservationIgnored private var subscriptionControl: GQLSubscriptionControl?
    /// Edits for the editor (undoable): insert at caret, replace ranges, select.
    private(set) var editorCommand: (command: EditorCommand, token: Int)?

    // Everyday essentials (M6)
    /// Cookie jars of the opened folder, one per environment (Application Support).
    @ObservationIgnored var cookieStore: CookieJarStore?
    /// Bumped when a jar changes (jars are not observable).
    var cookieRevision = 0
    /// Server-Sent Events of the running request.
    var liveEvents: [SSEEvent] = []
    /// Messages of the running WebSocket (single runs stay open until Stop).
    var liveWebSocket: [WebSocketMessage] = []
    /// The running request is a `WEBSOCKET` (its log is shown live, with a send box).
    var isWebSocketRunning = false
    @ObservationIgnored var streamControl: StreamControl?
    /// Problems loading certificates / proxy settings of the selected environment.
    var networkWarnings: [String] = []
    /// File ▸ Import… sheet (also opened by dropping a Postman file on the sidebar).
    var importModel: ImportModel?

    // Data and git (M7)
    /// Editor area of an `.http` file: the request text or its Data tab.
    var editorTab: EditorTab = EditorTab(rawValue: UserDefaults.standard.string(forKey: "TeapotEditorTab") ?? "") ?? .request {
        didSet {
            UserDefaults.standard.set(editorTab.rawValue, forKey: "TeapotEditorTab")
            if !editorTab.isRaw { lastRequestTab = editorTab }
        }
    }
    /// The tab the Tabs view returns to (Raw | Tabs toggle).
    var lastRequestTab: EditorTab = EditorTab(rawValue: UserDefaults.standard.string(forKey: "TeapotRequestTab") ?? "").flatMap { $0.isRaw ? nil : $0 } ?? .params {
        didSet { UserDefaults.standard.set(lastRequestTab.rawValue, forKey: "TeapotRequestTab") }
    }
    /// Latest result per loop iteration of each request (kept across single-row runs).
    var rowResults: [RowKey: [Int: ExchangeResult]] = [:]
    /// The latest result of every request run in this session (the Tests tab's last run).
    var lastRuns: [RowKey: ExchangeResult] = [:]
    /// The environment each of `lastRuns` was sent in ("" = none), so a token or a 401 from
    /// one environment is not acted on in another (e.g. a dev login re-run against prod).
    var lastRunEnvironments: [RowKey: String] = [:]
    /// The last "Re-run with a fresh token" that failed (sign-in error …), shown on the chip.
    var tokenRerunError: String?
    /// Bumped when a data file changes (bind / unbind / refresh) so previews recompute.
    var dataRevision = 0
    #if os(macOS)
    /// Source control state of the opened folder (macOS only: iPadOS has no git binary).
    let git = GitModel()
    #endif

    // Recorded flows and schedules (M10)
    /// Scheduled scenario runs of the opened folder (while the app runs).
    let schedules = ScheduleModel()

    // iPad and extras (M8)
    /// A file the user is asked to pick (the iPad app presents the document picker for it).
    var fileRequest: FileRequest?
    /// The built-in mock server.
    let mock = MockServerModel()
    #if os(iOS)
    /// The tool shown as a sheet (windows on macOS).
    var presentedTool: PadTool?
    #endif

    // iPhone and iPhone Duo (M11)
    /// The window shows the compact layout (set by the iOS root view on every size-class change).
    var isCompactLayout = false
    /// The compact layout's navigation stack (kept while the layout switches, e.g. Duo fold / unfold).
    var compactPath: [CompactRoute] = []
    /// The response tab (kept across layouts). `-TeapotResponseTab Tests` preselects one.
    /// The unresolved variable whose inline "Add Variable" form is open (request bar / card).
    var inlineVariable: String?
    var responseTab: String = UserDefaults.standard.string(forKey: "TeapotResponseTab") ?? "Body"
    /// The response pane shows the raw message instead of tabs (per window; default Tabs).
    var responseRaw = false
    /// The request card's section (Response, Form, Data, .http).
    var cardTab: CardTab = CardTab(rawValue: UserDefaults.standard.string(forKey: "TeapotCardTab") ?? "") ?? .response
    /// A request pasted as a single cURL command (not saved until added to a file).
    var quickRequest: QuickRequest?
    /// Scroll offsets of compact screens by key, restored when a screen comes back.
    @ObservationIgnored var scrollOffsets: [String: CGFloat] = [:]
    @ObservationIgnored private var saveObserver: NSObjectProtocol?

    // Editor state
    var cursorLine = 1
    /// Per window: a selected request row shows the whole file instead of only its block.
    var showWholeFile = false
    /// Bumped to ask the editor to move the caret to a line (e.g. sidebar click).
    private(set) var revealRequest: (line: Int, token: Int)?
    /// Column for the next reveal (GraphQL error locations); nil = start of the line.
    @ObservationIgnored private(set) var revealColumn: Int?

    // Run state: one entry per HTTP exchange (a request, a loop iteration, or each
    // request of "Run All").
    private(set) var results: [ExchangeResult] = []
    var selectedResultID: ExchangeResult.ID?
    private(set) var runTitle: String?
    private(set) var isRunAll = false
    var runError: String?
    private(set) var isRunning = false
    private(set) var history: [HistoryEntry] = []
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var runID = UUID()
    @ObservationIgnored private var runItem: ((ExchangeResult) -> SidebarItem)?
    @ObservationIgnored private let executor = HTTPExecutor()
    @ObservationIgnored private(set) var runner: RequestRunner
    @ObservationIgnored private var accessedURL: URL?

    /// The exchange shown in Body / Headers / Raw.
    var selectedResult: ExchangeResult? {
        results.first { $0.id == selectedResultID } ?? results.first
    }

    var response: HTTPResponseRecord? { selectedResult?.response }

    var okCount: Int { results.filter(\.isSuccess).count }
    var failedCount: Int { results.count - okCount }

    private enum Keys {
        static let bookmark = "folderBookmark"
        static let environment = "selectedEnvironment"
        /// `<opened folder>|<collection folder>` → environment (device-local, never in the folder).
        static let collectionEnvironments = "TeapotCollectionEnvironments"
        static let followRedirects = "followRedirects"
        static let timeout = "requestTimeout"
    }

    init() {
        UserDefaults.standard.register(defaults: [Keys.followRedirects: true, Keys.timeout: 30.0])
        selectedEnvironment = UserDefaults.standard.string(forKey: Keys.environment)
        runner = RequestRunner(globals: GlobalVariableStore(), executor: executor)
        // `-TeapotDemoSecrets YES` keeps "Keychain" values in memory (screenshots, demos).
        secrets = UserDefaults.standard.bool(forKey: "TeapotDemoSecrets") ? InMemorySecretStore() : KeychainSecretStore()
        authManager = AuthManager(cache: TokenCache(store: secrets, prefix: "none"))
        connectAuthManager()
        observeOtherWindows()
    }

    /// Several windows (scenes) each have a workspace; a file saved in one is reloaded in the
    /// others unless they have unsaved edits of their own.
    private func observeOtherWindows() {
        saveObserver = NotificationCenter.default.addObserver(forName: HTTPFileDocument.didSave, object: nil, queue: .main) { [weak self] note in
            guard let url = note.userInfo?["url"] as? URL, let text = note.userInfo?["text"] as? String else { return }
            let sender = (note.object as? HTTPFileDocument).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self else { return }
                for file in self.files where file.url.standardizedFileURL == url.standardizedFileURL && ObjectIdentifier(file) != sender {
                    file.adoptSavedText(text)
                }
            }
        }
    }

    private func connectAuthManager() {
        let agent = authAgent
        let manager = authManager
        let userAgent = AppAuthUserAgent(agent: agent, workspace: self)
        let observer: @Sendable (OAuthToken) -> Void = { [weak self] token in
            Task { @MainActor in
                self?.obtainedTokens += [token.accessToken, token.idToken, token.refreshToken].compactMap { $0 }
            }
        }
        Task {
            await manager.setUserAgent(userAgent)
            await manager.setTokenObserver(observer)
        }
    }

    /// `client.global` values of the opened folder (persisted in Application Support).
    var globals: GlobalVariableStore { runner.globals }

    /// Globals are kept per folder, outside the folder itself (never in the user's repo).
    static func globalsURL(for folder: URL) -> URL {
        let key = SHA256.hash(data: Data(folder.standardizedFileURL.path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return URL.applicationSupportDirectory
            .appendingPathComponent("Globals", isDirectory: true)
            .appendingPathComponent("\(folder.lastPathComponent)-\(key).json")
    }

    func clearGlobals() {
        globals.clearAll()
        globals.save()
    }

    var selectedFile: HTTPFileDocument? {
        files.first { $0.url == selectedFileURL }
    }

    var currentRequest: HTTPRequestDefinition? {
        selectedFile?.parsed.request(atLine: cursorLine)
    }

    var settings: ExecutionSettings {
        let d = UserDefaults.standard
        return ExecutionSettings(followRedirects: d.bool(forKey: Keys.followRedirects), timeout: max(1, d.double(forKey: Keys.timeout)),
                                 network: networkConfiguration)
    }

    var resolver: VariableResolver {
        VariableResolver(
            fileVariables: selectedFile?.parsed.variables ?? [:],
            environment: environments.variables(for: selectedEnvironment).merging(globals.stringValues) { env, _ in env }
        )
    }

    // MARK: - Folder handling

    func restore() {
        if UserDefaults.standard.bool(forKey: "TeapotOpenSamples") {
            openTemplates()
            return
        }
        guard let data = UserDefaults.standard.data(forKey: Keys.bookmark) else { checkSamplesMigration(); return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: Self.bookmarkOptions, relativeTo: nil, bookmarkDataIsStale: &stale) else {
            UserDefaults.standard.removeObject(forKey: Keys.bookmark)
            checkSamplesMigration()
            return
        }
        if url.standardizedFileURL.path == Self.templatesFolder.standardizedFileURL.path {
            openTemplates()   // refreshed from the app bundle
        } else {
            open(folder: url, saveBookmark: stale)
        }
        checkSamplesMigration()
    }

    /// Security-scoped bookmarks: explicit on macOS (App Sandbox), implicit on iPadOS (URLs
    /// from the document picker carry their scope; the option does not exist there).
    #if os(macOS)
    static let bookmarkOptions: URL.BookmarkResolutionOptions = [.withSecurityScope]
    static let bookmarkCreationOptions: URL.BookmarkCreationOptions = [.withSecurityScope]
    #else
    static let bookmarkOptions: URL.BookmarkResolutionOptions = []
    static let bookmarkCreationOptions: URL.BookmarkCreationOptions = []
    #endif

    /// Open panel on macOS; on iPad the document picker (iCloud Drive, On My iPad, or a
    /// file provider such as a git client's repositories).
    func chooseFolder() {
        pickFile(types: [.folder], message: "Choose a folder with .http files") { [weak self] url in
            self?.open(folder: url, saveBookmark: true)
        }
    }

    /// The Kettle and Tea Shop collections of the samples have no public server: they run against
    /// the built-in mock server (`mock` environment, `baseUrl` = 127.0.0.1:4180). Samples copied
    /// by 1.0 get the environment added (one member, the rest of the file untouched). On iOS —
    /// without the Mac's demo server — the templates select it and starts the mock server; on the
    /// Mac the selection stays and the operation shows a Start hint while the mock is stopped.
    func prepareSampleMockEnvironment() {
        let base = "http://127.0.0.1:\(mock.port)"
        if !environmentNames.contains("mock") {
            addVariable("baseUrl", env: "mock", value: base, location: .publicFile)
        }
        #if os(iOS)
        selectedEnvironment = "mock"
        if !mock.isRunning { mock.start(self) }
        #endif
        #if DEBUG
        // `-TeapotSampleEnvironment httpbin`: screenshots of another environment of the samples.
        if let env = UserDefaults.standard.string(forKey: "TeapotSampleEnvironment") { selectedEnvironment = env }
        #endif
    }

    func open(folder url: URL, saveBookmark: Bool) {
        accessedURL?.stopAccessingSecurityScopedResource()
        accessedURL = url.startAccessingSecurityScopedResource() ? url : nil
        if folderURL?.standardizedFileURL != url.standardizedFileURL {
            // Another folder: its rows start from the defaults again.
            collections = []
            expandedCollections = []
            expandedFiles = []
            expandedTags = []
            expandedFolders = []
            foldersExpansionSeeded = false
            specFolders = [:]
            specRemoved = [:]
            treeCache = nil
            collectionsExpansionSeeded = false
            filesExpansionSeeded = false
        }
        folderURL = url
        runTask?.cancel()
        results = []
        sessions = [:]
        lastOperationKey = nil
        runner = RequestRunner(globals: GlobalVariableStore(fileURL: Self.globalsURL(for: url)), executor: executor)
        cookieStore = CookieJarStore(directory: Self.cookiesDirectory(for: url))
        specSnapshots = SpecSnapshotStore(fileURL: Self.specSnapshotsURL(for: url))
        cookieRevision += 1
        graphQL.reset(folder: url)
        #if os(macOS)
        git.reset(folder: url)
        #endif
        rowResults = [:]
        schedules.reset(folder: url, workspace: self)
        if saveBookmark {
            let data = (try? url.bookmarkData(options: Self.bookmarkCreationOptions, includingResourceValuesForKeys: nil, relativeTo: nil))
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
                let rel = FolderPath.display(fileURL, in: folderURL)
                return HTTPFileDocument(url: fileURL, relativePath: rel, text: text)
            } catch {
                folderError = "Could not read \(fileURL.lastPathComponent): \(error.localizedDescription)"
                return nil
            }
        }
        // The scratch file lives in the hidden `.teapot/` folder the scan skips.
        let scratch = ScratchFile.url(in: folderURL)
        if let text = try? String(contentsOf: scratch, encoding: .utf8),
           !files.contains(where: { $0.url.standardizedFileURL == scratch.standardizedFileURL }) {
            files.append(HTTPFileDocument(url: scratch, relativePath: ScratchFile.relativePath, text: text))
        }
        loadEnvironments()
        reloadCollections()
        mock.refreshRoutes(self)
        if selectedFile == nil { selectedFileURL = files.first?.url }
        expandedFiles = SidebarExpansion.reloaded(expandedFiles, seeded: &filesExpansionSeeded, ids: files.map(\.url), defaultExpanded: 3)
        // Folders start expanded (the tree's first level); later reloads keep the user's state.
        let folders = Set(treeFiles.flatMap { TreeFolder.chain(TreeFolder.of(file: $0.path)) }).filter { !$0.isEmpty }
        expandedFolders = SidebarExpansion.reloaded(expandedFolders, seeded: &foldersExpansionSeeded, ids: folders.sorted(), defaultExpanded: folders.count)
    }

    func loadEnvironments() {
        guard let folderURL else { return }
        envScopes = EnvironmentScopes(root: folderURL)
        watchEnvironmentFiles()
        envScopeFolder = currentScopeFolder
        rebuildEnvChain()
        if let remembered = rememberedEnvironment(owner: environmentOwner), environmentNames.contains(remembered) {
            selectedEnvironment = remembered
        }
        if let sel = selectedEnvironment, !environments.names.contains(sel) { selectedEnvironment = nil }
        if selectedEnvironment == nil { selectedEnvironment = environmentNames.first }
        configureAuth()
        refreshNetworkWarnings()
    }

    /// Recomputes the flat environment values (after edits or Keychain changes).
    func refreshEnvironmentValues() {
        environments = envChain.environmentSet(secrets: secrets)
    }

    /// Reads the chain of the current collection (cached per directory) and its values.
    func rebuildEnvChain() {
        envChain = envScopes.chain(forFolder: envScopeFolder)
        let dirs = envChain.folders
        environmentError = dirs.compactMap { dir in
            envScopes.errors[dir].map { dir.isEmpty ? $0 : "\(dir): \($0)" }
        }.first
        seedDemoSecretsIfNeeded()
        refreshEnvironmentValues()
    }

    /// The collection of the selection: a spec's folder for a spec or an operation, a folder row,
    /// else the selected file's folder.
    var currentScopeFolder: String {
        switch sidebarSelection {
        case .operation(let cid, _)?, .collection(let cid)?:
            return collection(id: cid).map(specFolder) ?? specFolders[cid] ?? ""
        case .folder(let path)?:
            return path
        case .file(let url)?, .request(let url, _)?:
            return envScopes.chainDirectories(for: url).first ?? ""
        default:
            return envScopes.chainDirectories(for: selectedFileURL).first ?? ""
        }
    }

    /// Switches the env files when the selection moved to another collection.
    func updateEnvironmentScope() {
        guard folderURL != nil, currentScopeFolder != envScopeFolder else { return }
        environmentScopeDidChange()
    }

    /// The folder whose environments the selection uses: the nearest one that defines any
    /// ("" when none does). Subfolders without environments share their parent's selection.
    var environmentOwner: String { envChain.environmentOwnerIndex.map { envChain.folder(at: $0) } ?? "" }

    private func environmentMemoryKey(_ owner: String) -> String? {
        folderURL.map { $0.standardizedFileURL.path + "|" + owner }
    }

    func rememberedEnvironment(owner: String) -> String? {
        guard let key = environmentMemoryKey(owner) else { return nil }
        return (UserDefaults.standard.dictionary(forKey: Keys.collectionEnvironments) as? [String: String])?[key]
    }

    func rememberEnvironment(_ env: String?, owner: String) {
        guard let key = environmentMemoryKey(owner) else { return }
        var all = UserDefaults.standard.dictionary(forKey: Keys.collectionEnvironments) as? [String: String] ?? [:]
        guard all[key] != env else { return }
        all[key] = env
        UserDefaults.standard.set(all, forKey: Keys.collectionEnvironments)
    }

    /// The environment a file runs in: the one chosen for its collection, else the selected one.
    func environment(forFile file: URL?) -> String? {
        let chain = envScopes.chain(for: file)
        let names = chain.environmentNames
        let owner = chain.environmentOwnerIndex.map { chain.folder(at: $0) } ?? ""
        if owner == environmentOwner, let sel = selectedEnvironment, names.contains(sel) { return sel }
        if let remembered = rememberedEnvironment(owner: owner), names.contains(remembered) { return remembered }
        return selectedEnvironment
    }

    /// Another collection's env files apply now: its remembered environment, else keep the
    /// environment if it exists there, else take the first one and say so.
    func environmentScopeDidChange() {
        guard folderURL != nil else { return }
        envScopeFolder = currentScopeFolder
        rebuildEnvChain()
        let names = environmentNames
        if let remembered = rememberedEnvironment(owner: environmentOwner), names.contains(remembered) {
            environmentScopeNote = nil
            if selectedEnvironment != remembered { selectedEnvironment = remembered }
        } else if let sel = selectedEnvironment, !names.contains(sel) {
            let next = names.first
            environmentScopeNote = next.map { "No “\(sel)” for this file – using “\($0)”" } ?? "No “\(sel)” for this file"
            selectedEnvironment = next
        } else {
            if selectedEnvironment == nil, let first = names.first { selectedEnvironment = first }
            environmentScopeNote = nil
        }
        configureAuth()
        refreshNetworkWarnings()
    }

    /// Checks the loaded directories' env files every 2 s (a `stat` of two files each).
    private func watchEnvironmentFiles() {
        guard envWatchTask == nil else { return }
        envWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                self?.reloadChangedEnvironmentFiles()
            }
        }
    }

    /// Env files changed on disk (another editor, git): reload the affected directories.
    func reloadChangedEnvironmentFiles() {
        guard folderURL != nil, !envScopes.changedDirectories().isEmpty else { return }
        rebuildEnvChain()
        configureAuth()
        refreshNetworkWarnings()
    }

    /// Variables of `env` for a file that is not necessarily the selected one (Run All of another
    /// file, schedules, scenarios).
    func environmentVariables(for env: String?, file: URL?) -> [String: String] {
        envScopes.chain(for: file).variables(for: env, secrets: secrets)
    }

    #if os(macOS)
    private static let scanOptions: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants]
    #else
    /// Hidden files are skipped by hand: iCloud placeholders are hidden files too.
    private static let scanOptions: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
    #endif

    /// Removes a history entry; returns it with its position (for Undo).
    func removeHistoryEntry(_ id: HistoryEntry.ID) -> (HistoryEntry, Int)? {
        guard let i = history.firstIndex(where: { $0.id == id }) else { return nil }
        return (history.remove(at: i), i)
    }

    func restoreHistoryEntry(_ entry: HistoryEntry, at index: Int) {
        history.insert(entry, at: min(index, history.count))
    }

    /// A document the folder scan does not list (scratch, a file created just now).
    func appendFile(_ doc: HTTPFileDocument) {
        files.append(doc)
        files.sort { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
    }

    static func scan(_ root: URL) -> [URL] {
        let skip: Set<String> = ["node_modules", ".git", ".build", "build", "DerivedData", "Pods"]
        guard let e = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: scanOptions
        ) else { return [] }
        var out: [URL] = []
        for case let url as URL in e {
            if skip.contains(url.lastPathComponent) { e.skipDescendants(); continue }
            #if os(iOS)
            // iCloud Drive placeholders (`.name.http.icloud`) are hidden: ask for a download.
            if url.pathExtension == "icloud", url.lastPathComponent.hasPrefix(".") {
                let real = url.deletingLastPathComponent().appendingPathComponent(String(url.deletingPathExtension().lastPathComponent.dropFirst()))
                if ["http", "rest"].contains(real.pathExtension.lowercased()) {
                    try? FileManager.default.startDownloadingUbiquitousItem(at: real)
                }
                continue
            }
            if url.lastPathComponent.hasPrefix(".") { e.skipDescendants(); continue }
            #endif
            if e.level > 6 { e.skipDescendants(); continue }
            if ["http", "rest"].contains(url.pathExtension.lowercased()) { out.append(url) }
        }
        return out.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    // MARK: - Navigation

    /// The request whose block the editor shows alone (a request row is selected and the window
    /// is not in "whole file" mode); nil = the whole file.
    var focusedRequest: HTTPRequestDefinition? {
        guard !showWholeFile, case .request(let url, let index)? = sidebarSelection, url == selectedFileURL else { return nil }
        return selectedFile?.parsed.requests[safeIndex: index]
    }

    /// ⌃⌘↓ / ⌃⌘↑: the next / previous request of the file.
    func selectNeighbourRequest(step: Int) {
        guard let file = selectedFile else { return }
        let current: Int
        if case .request(let url, let index)? = sidebarSelection, url == file.url { current = index }
        else { current = file.parsed.request(atLine: cursorLine)?.index ?? (step > 0 ? -1 : file.parsed.requests.count) }
        guard let next = RequestFocus.neighbour(of: current, step: step, count: file.parsed.requests.count) else { return }
        expandedFiles.insert(file.url)
        select(.request(file.url, next))
    }

    func select(_ item: SidebarItem?) {
        if case .history(let id)? = item {
            guard let entry = history.first(where: { $0.id == id }) else { return }
            select(entry.item)
            return
        }
        // One tree: an operation that a request already sends opens that request.
        if case .operation(let cid, let oid)? = item,
           let key = treeState.links.filter({ $0.value == .linked(specID: cid, operationID: oid) }).keys
               .min(by: { ($0.file, $0.index) < ($1.file, $1.index) }),
           let file = file(atTreePath: key.file) {
            expandedFiles.insert(file.url)
            expandedFolders.formUnion(TreeFolder.chain(treeFolder(of: file)).filter { !$0.isEmpty })
            select(.request(file.url, key.index))
            return
        }
        sidebarSelection = item
        switch item {
        case .file(let url):
            selectedFileURL = url
        case .request(let url, let index):
            selectedFileURL = url
            if let req = selectedFile?.parsed.requests[safeIndex: index] {
                reveal(line: req.requestLineRange.startLine)
            }
        case .collection:
            break
        case .folder(let path):
            if expandedFolders.contains(path) { expandedFolders.remove(path) } else { expandedFolders.insert(path) }
        case .operation(let cid, let oid):
            expandedCollections.insert(cid)
            if let folder = specFolders[cid] { expandedFolders.formUnion(TreeFolder.chain(folder).filter { !$0.isEmpty }) }
            // The path groups of the operation open too (state, not a forced getter, so they can
            // be collapsed again).
            if let op = collection(id: cid)?.document?.operation(id: oid) {
                expandedTags.formUnion(Self.groupKeys(cid, path: op.path))
            }
        case .history, nil: break
        }
    }

    static func tagKey(_ collectionID: String, _ tag: String) -> String { collectionID + " " + tag }

    /// The expansion keys of every path group an operation is in (its folders and its file).
    static func groupKeys(_ collectionID: String, path: String) -> [String] {
        let s = OperationGroup.segments(of: path)
        guard !s.isEmpty else { return [] }
        return (1..<s.count).map { tagKey(collectionID, s.prefix($0).joined(separator: "/")) }
            + [tagKey(collectionID, s.joined(separator: "/") + ".http")]
    }

    func toggleTag(_ collectionID: String, _ tag: String) {
        let key = Self.tagKey(collectionID, tag)
        if expandedTags.contains(key) { expandedTags.remove(key) } else { expandedTags.insert(key) }
    }

    func reveal(line: Int, column: Int? = nil) {
        cursorLine = line
        revealColumn = column
        revealRequest = (line, (revealRequest?.token ?? 0) + 1)
    }

    func send(_ command: EditorCommand) {
        editorCommand = (command, (editorCommand?.token ?? 0) + 1)
    }

    // MARK: - Running

    func runAtCursor() {
        if let session = activeSession {
            runOperation(session)
            return
        }
        guard let file = selectedFile, let req = file.parsed.request(atLine: cursorLine) ?? file.parsed.requests.first else {
            runError = "Place the cursor inside a request to run it."
            return
        }
        run(req, in: file)
    }

    func run(_ request: HTTPRequestDefinition, in file: HTTPFileDocument, rows: Set<Int>? = nil) {
        var operations: [Int: String] = [:]
        if request.method == "GRAPHQL",
           let op = graphQL.operationToRun(file: file, request: request, cursorLine: cursorLine, resolver: resolver) {
            operations[request.index] = op
        }
        var title = "\(request.method) \(request.displayName)" + (operations[request.index].map { " · \($0)" } ?? "")
        if let rows {
            title += rows.count == 1 ? " · row \(rows.first! + 1)" : " · \(rows.count) rows"
        } else {
            rowResults[RowKey(url: file.url, index: request.index)] = nil
        }
        isWebSocketRunning = request.method == "WEBSOCKET"
        start(title: title, runAll: false, file: file, graphQLOperations: operations, rows: rows) { runner, context, onResult in
            await runner.run(request, context: context, onResult: onResult)
        }
    }

    /// Runs every request of the selected file in order (⇧⌘↩), sharing globals between them.
    /// A file with `# @scenario` (or `asScenario`) runs as a scenario: it stops at the first
    /// failing request, and `fresh-cookies` starts from an empty in-memory cookie jar.
    /// Run All from a file row: runs that file; the selection and expansion stay as they are.
    func runAll(in file: HTTPFileDocument) {
        runAllInFile(file: file)
    }

    func runAllInFile(asScenario: Bool = false, file chosen: HTTPFileDocument? = nil) {
        // ⇧⌘↩ on a focused request: show the whole file first, so it is clear what runs.
        if chosen == nil, focusedRequest != nil { showWholeFile = true }
        guard let file = chosen ?? selectedFile, !file.parsed.requests.isEmpty else {
            runError = "The file has no requests."
            return
        }
        var operations: [Int: String] = [:]
        for r in file.parsed.requests where r.method == "GRAPHQL" {
            if let picked = graphQL.pickedOperations[GraphQLModel.pickKey(file, r)] { operations[r.index] = picked }
        }
        isWebSocketRunning = false
        for key in rowResults.keys where key.url == file.url { rowResults[key] = nil }
        let directive = ScenarioDirective.parse(file.text) ?? (asScenario ? ScenarioDirective(stopOnFailure: true, freshCookies: true) : nil)
        let stop = directive?.stopOnFailure ?? false
        let title = directive == nil ? "Run all · \(file.name)" : "Scenario · \(file.name)" + (stop ? " · stops at the first failure" : "")
        // Scenario runs go to the folder's run history (.teapot/runs/) like scheduled ones.
        var finish: (([ExchangeResult], Date) -> Void)?
        if directive != nil, let folder = folderURL {
            let relative = FolderPath.relative(file.url, to: folder) ?? file.name
            let environment = selectedEnvironment
            let count = file.parsed.requests.filter { $0.method != "GRPC" }.count
            let redactor = redactor
            finish = { [weak self] exchanges, started in
                let result = ScenarioRunResult(startedAt: started, duration: Date().timeIntervalSince(started), exchanges: exchanges,
                                               requestCount: count)
                self?.schedules.log(result.record(file: relative, environment: environment, scheduleID: nil, trigger: .runAll,
                                                  redactor: redactor))
            }
        }
        let text = file.text, requestCount = file.parsed.requests.count
        start(title: title, runAll: true, file: file, graphQLOperations: operations,
              cookieJar: directive?.freshCookies == true ? CookieJar() : nil, onFinish: finish) { [weak self] runner, context, onResult in
            await self?.refreshTokensBeforeRun(text: text, requestCount: requestCount)
            return await runner.runAll(context: context, stopOnFailure: stop, onResult: onResult)
        }
    }

    private func start(
        title: String, runAll: Bool, file: HTTPFileDocument, graphQLOperations: [Int: String] = [:], rows: Set<Int>? = nil,
        cookieJar: CookieJar? = nil, onFinish: (([ExchangeResult], Date) -> Void)? = nil,
        body: @escaping @Sendable (RequestRunner, RunContext, @escaping RequestRunner.ResultHandler) async -> [ExchangeResult]
    ) {
        file.saveNow()
        lastOperationKey = nil
        lastRunFileURL = file.url
        let fileURL = file.url
        startDetached(title: title, runAll: runAll, file: file.parsed, fileName: file.name,
                      baseDirectory: file.url.deletingLastPathComponent(),
                      graphQLOperations: graphQLOperations, rows: rows, cookieJar: cookieJar, onFinish: onFinish,
                      item: { .request(fileURL, $0.requestIndex) }, body: body)
    }

    /// Runs requests of a parsed file (an `.http` document or a request generated from an operation).
    func startDetached(
        title: String, runAll: Bool = false, file: HTTPFile, fileName: String, baseDirectory: URL?,
        graphQLOperations: [Int: String] = [:], rows: Set<Int>? = nil, cookieJar: CookieJar? = nil,
        onFinish: (([ExchangeResult], Date) -> Void)? = nil,
        item: ((ExchangeResult) -> SidebarItem)? = nil,
        body: @escaping @Sendable (RequestRunner, RunContext, @escaping RequestRunner.ResultHandler) async -> [ExchangeResult]
    ) {
        runTask?.cancel()
        runError = nil
        results = []
        selectedResultID = nil
        isRunAll = runAll
        isRunning = true
        runTitle = title
        var context = RunContext(
            file: file, fileName: fileName, baseDirectory: baseDirectory,
            // The env files of the run file's own collection chain (Run All of any file, scenarios,
            // operations of a spec: its folder), in the environment chosen for that collection.
            environment: environmentVariables(for: environment(forFile: baseDirectory?.appendingPathComponent(fileName)),
                                              file: baseDirectory?.appendingPathComponent(fileName)),
            settings: settings,
            auth: authManager, redactor: redactor
        )
        let runner = runner
        let id = UUID()
        runID = id
        // GraphQL: operation picks, Stop for subscriptions, live stream messages.
        context.graphQLOperations = graphQLOperations
        context.iterations = rows
        let control = GQLSubscriptionControl()
        subscriptionControl = control
        context.subscriptionControl = control
        liveStream = []
        context.onStreamMessage = { [weak self] message in
            await MainActor.run {
                guard let self, self.runID == id else { return }
                self.liveStream.append(message)
            }
        }
        // Cookies, Server-Sent Events and WebSockets.
        // A scenario with `fresh-cookies` brings its own empty jar.
        context.cookieJar = cookieJar ?? currentCookieJar
        let stream = StreamControl()
        streamControl = stream
        context.streamControl = stream
        context.keepWebSocketsOpen = !runAll
        liveEvents = []
        liveWebSocket = []
        context.onServerEvent = { [weak self] event in
            await MainActor.run {
                guard let self, self.runID == id else { return }
                self.liveEvents.append(event)
            }
        }
        context.onWebSocketMessage = { [weak self] message in
            await MainActor.run {
                guard let self, self.runID == id else { return }
                self.liveWebSocket.append(message)
            }
        }
        let selection = sidebarSelection
        runItem = item ?? { _ in selection ?? .collection("") }
        let sink: RequestRunner.ResultHandler = { [weak self] result in
            await self?.append(result, runID: id)
        }
        let started = Date()
        runTask = Task { [weak self] in
            let final = await body(runner, context, sink)
            guard let self, !Task.isCancelled, runID == id else { return }
            onFinish?(final, started)
            isRunning = false
            isWebSocketRunning = false
            cookieStore?.saveAll()
            // Jump to the first failure so a red iteration is visible right away.
            if final.count > 1, let failed = final.first(where: { !$0.isSuccess }) { selectedResultID = failed.id }
            if final.isEmpty { runError = "Nothing was sent." }
        }
    }

    private func append(_ result: ExchangeResult, runID id: UUID) {
        guard isRunning, runID == id else { return }
        let item = runItem?(result) ?? .collection("")
        results.append(result)
        if case .request(let url, let index) = item {
            let key = RowKey(url: url, index: index)
            // A loop keeps its first failing iteration, else the latest one.
            if result.iteration ?? 0 == 0 || lastRuns[key]?.tests.allSatisfy({ $0.passed }) != false {
                lastRuns[key] = result
                lastRunEnvironments[key] = selectedEnvironment ?? ""
            }
        }
        if case .request(let url, let index) = item, let iteration = result.iteration {
            rowResults[RowKey(url: url, index: index), default: [:]][iteration] = result
        }
        if result.graphQL != nil || result.stream != nil, result.isSuccess, case .request(let url, let index) = item,
           let file = files.first(where: { $0.url == url }), let request = file.parsed.requests[safeIndex: index] {
            graphQL.fetchIfMissing(request: request, baseDirectory: url.deletingLastPathComponent(), resolver: resolver, executor: executor)
        }
        if selectedResultID == nil { selectedResultID = result.id }
        // One history entry per request; a loop shows its worst status so far.
        let status = result.response?.statusCode
        if result.iteration ?? 0 > 0, let first = history.first, first.item == item {
            let worst = [first.status, status].compactMap { $0 }.max()
            history[0] = HistoryEntry(method: first.method, title: first.title, status: status == nil ? nil : worst, item: item)
        } else {
            history.insert(HistoryEntry(method: result.method, title: result.requestName, status: status, item: item), at: 0)
            if history.count > 20 { history.removeLast(history.count - 20) }
        }
    }

    /// Shows earlier results (e.g. the latest result of every row of a data-driven request).
    func showResults(_ list: [ExchangeResult], select id: ExchangeResult.ID?, title: String) {
        guard !isRunning else { return }
        results = list
        selectedResultID = id
        isRunAll = false
        runTitle = title
        runError = nil
    }

    func cancelRun() {
        // A running subscription is stopped gracefully (`complete` is sent) and keeps its log.
        if !liveStream.isEmpty, let control = subscriptionControl, !control.isStopped {
            control.stop()
            return
        }
        // An event stream or a WebSocket is closed gracefully and keeps what arrived.
        if isLiveHTTPStream, let control = streamControl, !control.isStopped {
            control.stop()
            return
        }
        runTask?.cancel()
        isRunning = false
        isWebSocketRunning = false
    }

    var isStreaming: Bool { isRunning && !liveStream.isEmpty }

    /// Sends a file's bytes as one binary WebSocket frame (send box).
    func sendWebSocketFile() {
        pickFile(types: [.data], directory: folderURL, message: "Choose a file to send as one binary frame", prompt: "Send") { [weak self] url in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { return }
            self?.streamControl?.send(data)
        }
    }

    /// Runs a request by name once the folder is loaded (used for demo screenshots).
    func autoRunIfRequested() {
        openOperationIfRequested()
        guard let name = UserDefaults.standard.string(forKey: "TeapotAutoRun") else { return }
        for file in files {
            if let req = file.parsed.requests.first(where: { $0.name == name || $0.tags["name"] == name }) {
                selectedFileURL = file.url
                sidebarSelection = .request(file.url, req.index)
                reveal(line: req.requestLineRange.startLine)
                // The compact layout shows the request's card.
                compactPath = [.file(file.url), .request(RequestReference(fileURL: file.url, request: req))]
                run(req, in: file)
                return
            }
        }
    }
}

extension Workspace {
    /// `-TeapotOpenOperation placeOrder` opens an operation once collections are loaded
    /// (used for screenshots).
    func openOperationIfRequested() {
        guard let opID = UserDefaults.standard.string(forKey: "TeapotOpenOperation") else { return }
        Task {
            for _ in 0..<50 {
                for c in collections {
                    if let op = c.document?.operations.first(where: { $0.operationId == opID }) {
                        select(.operation(c.id, op.id))
                        let defaults = UserDefaults.standard
                        if defaults.bool(forKey: "TeapotFillExample"), let s = activeSession,
                           let example = s.generator.mediaType(s.state)?.allExamples.first?.value {
                            s.generator.applyBodyExample(example, to: &s.state)
                        }
                        if defaults.bool(forKey: "TeapotSendOperation"), let s = activeSession { runOperation(s) }
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }
}

extension Array {
    subscript(safeIndex index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
