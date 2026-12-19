import SwiftUI
import TeapotCore

struct ContentView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.openWindow) private var openWindow
    @Environment(\.undoManager) private var undoManager
    #if DEBUG
    @Environment(\.openSettings) private var openSettings
    #endif

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 380)
        } detail: {
            detail
        }
        .navigationTitle(workspace.folderURL?.lastPathComponent ?? "418 Teapot")
        .navigationSubtitle(workspace.activeSession.map { "\($0.collection.name) · \($0.operation.id)" } ?? workspace.selectedFile?.relativePath ?? "")
        .toolbar { toolbar }
        .frame(minWidth: 900, minHeight: 560)
        .modifier(RefreshOnChanges())
        .sheet(item: Binding(get: { workspace.importModel }, set: { workspace.importModel = $0 })) { model in
            ImportView(model: model).environment(workspace)
        }
        .startSheets(workspace)
        .overlay(alignment: .bottom) { UndoToastView().animation(.snappy, value: workspace.undoToast?.id) }
        .overlay(alignment: .bottom) { SamplesMigrationBanner() }
        .overlay(alignment: .top) { SessionExpiredBanner().animation(.snappy, value: workspace.expiredSession) }
        .onAppear { workspace.undoManager = undoManager }
        .onChange(of: undoManager) { _, u in workspace.undoManager = u }
        .task {
            // Screenshot / demo hooks: `-TeapotInspectJWT <token>`, `-TeapotOpenWindow variables|auth|jwt`.
            let d = UserDefaults.standard
            if let token = d.string(forKey: "TeapotInspectJWT") { workspace.jwtInput = token }
            #if DEBUG
            DebugSnapshot.scheduleIfRequested()
            await DebugDemoRepo.openIfRequested(workspace)
            // `-TeapotImportBase64 <base64 Postman JSON or HAR>` opens the import sheet with it (screenshots).
            if let encoded = d.string(forKey: "TeapotImportBase64"), let data = Data(base64Encoded: encoded) {
                try? await Task.sleep(for: .milliseconds(400))
                workspace.showImport(data: data, fileName: HARParser.looksLikeHAR(data) ? "kettle-and-leaf.har" : "tea-shop.postman_collection.json")
            }
            await DebugHooks.demoSchedulesIfRequested(workspace)
            await DebugHooks.sidebarDemoIfRequested(workspace)
            await DebugHooks.regressionIfRequested(workspace) { openWindow(id: $0) }
            // `-TeapotShowSettings YES` opens Settings (appearance screenshots).
            if d.bool(forKey: "TeapotShowSettings") { openSettings() }
            #endif
            if let id = d.string(forKey: "TeapotOpenWindow") {
                try? await Task.sleep(for: .milliseconds(600))
                if id == "schema" { workspace.prepareSchemaExplorer() }
                openWindow(id: id)
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if workspace.folderURL == nil {
            WelcomeView()
        } else if let session = workspace.activeSession {
            HSplitView {
                OperationView(session: session)
                    .frame(minWidth: 520, idealWidth: 720, maxWidth: .infinity, maxHeight: .infinity)
                ResponseView()
                    .frame(idealWidth: 460, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .id(session.key)
        } else if let file = workspace.selectedFile {
            // Both panes and the split view fill the detail column; without a flexible height the
            // split view took the panes' ideal height and centred a short band (1.0 (2) bug).
            HSplitView {
                EditorPane(file: file)
                    .frame(minWidth: 380, idealWidth: 620, maxWidth: .infinity, maxHeight: .infinity)
                ResponseView()
                    .frame(idealWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView(
                "No .http file selected",
                systemImage: "doc.text",
                description: Text(workspace.folderError ?? "Add a .http file to the folder and press Reload.")
            )
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button("Open Folder…", systemImage: "folder") { workspace.chooseFolder() }
                .help("Open a folder with .http files (⇧⌘O)")
        }
        ToolbarItem(placement: .primaryAction) {
            EnvironmentPicker()
        }
        ToolbarItem(placement: .primaryAction) {
            Button("Variables", systemImage: "curlybraces.square") { openWindow(id: "variables") }
                .help("Environments & Variables (⌥⌘E)")
        }
        ToolbarItem(placement: .primaryAction) {
            MockToolbarButton()
        }
        ToolbarItem(placement: .primaryAction) {
            GitToolbarButton()
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItemGroup(placement: .primaryAction) {
            if workspace.isRunning {
                Button("Stop", systemImage: "stop.fill") { workspace.cancelRun() }
                    .help("Stop the running request, loop or Run All (⌘.)")
            } else {
                Button("Run", systemImage: "play.fill") { workspace.runAtCursor() }
                    .disabled(workspace.currentRequest == nil && workspace.activeSession == nil)
                    .help("Run request under cursor (⌘↩)")
                // Run All lives next to the file in the editor header and on the sidebar row.
            }
        }
    }
}

/// Branch and number of changes; opens the Source Control window.
struct GitToolbarButton: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let git = workspace.git
        Button {
            openWindow(id: "git")
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.triangle.branch")
                if git.state == .ready {
                    Text(git.status?.branch ?? "HEAD")
                    if git.badgeCount > 0 {
                        Text("\(git.badgeCount)")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 5)
                            .background(Color(nsColor: Theme.variable).opacity(0.18), in: .capsule)
                    }
                }
            }
        }
        .help(git.state == .ready ? "Source Control: \(git.badgeCount) changed file(s) — review, stage and commit (⌃⌘C)" : "Source Control (⌃⌘C)")
    }
}

/// Opens tools as windows on macOS (shared views call `openTool(id:)`).
struct MacToolOpener: ViewModifier {
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.environment(\.openTool, OpenToolAction { openWindow(id: $0) })
    }
}

extension View {
    func toolOpener() -> some View { modifier(MacToolOpener()) }
}

/// Saved files change git status and mock routes; loaded collections change mock routes.
private struct RefreshOnChanges: ViewModifier {
    @Environment(Workspace.self) private var workspace

    func body(content: Content) -> some View {
        content
            .onChange(of: workspace.files.filter(\.isDirty).count) {
                workspace.git.refreshSoon(delay: 0.6)
                if workspace.mock.isRunning { workspace.mock.refreshRoutes(workspace) }
            }
            .onChange(of: workspace.collections.filter { $0.document != nil }.count) {
                if workspace.mock.isRunning { workspace.mock.refreshRoutes(workspace) }
            }
    }
}
