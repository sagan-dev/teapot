import SwiftUI
import TeapotCore

/// Main iPad screen: files and collections in the sidebar, editor (or operation) and the
/// response side by side. Tools open as sheets; files and folders come from the document
/// picker. Source Control is not offered: iPadOS has no git executable (see README).
struct PadContentView: View {
    @Environment(Workspace.self) private var workspace
    @State private var columns: NavigationSplitViewVisibility = .all

    var body: some View {
        @Bindable var workspace = workspace
        NavigationSplitView(columnVisibility: $columns) {
            SidebarView()
                .navigationTitle(workspace.folderURL?.lastPathComponent ?? "418 Teapot")
                .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 400)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Open Folder…", systemImage: "folder") { workspace.chooseFolder() }
                    }
                }
        } detail: {
            detail
                .navigationTitle(detailTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
        }
        .navigationSplitViewStyle(.balanced)
    }

    private var detailTitle: String {
        workspace.activeSession.map { "\($0.collection.name) · \($0.operation.id)" } ?? workspace.selectedFile?.relativePath ?? ""
    }

    @ViewBuilder
    private var detail: some View {
        if workspace.folderURL == nil {
            WelcomeView()
        } else if let session = workspace.activeSession {
            PaneStack {
                OperationView(session: session)
            } response: {
                ResponseView()
            }
            .id(session.key)
        } else if let file = workspace.selectedFile {
            PaneStack {
                EditorPane(file: file)
            } response: {
                ResponseView()
            }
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
        ToolbarItem(placement: .primaryAction) {
            EnvironmentPicker()
        }
        ToolbarItem(placement: .primaryAction) {
            MockToolbarButton()
        }
        ToolbarItem(placement: .primaryAction) {
            Menu("Tools", systemImage: "wrench.and.screwdriver") {
                Button("Environments & Variables", systemImage: "curlybraces.square") { workspace.presentedTool = PadTool(id: "variables") }
                Button("Auth Profiles", systemImage: "person.badge.key") { workspace.presentedTool = PadTool(id: "auth") }
                Button("JWT Inspector", systemImage: "key.viewfinder") { workspace.presentedTool = PadTool(id: "jwt") }
                Button("Cookie Jar", systemImage: "birthday.cake") { workspace.presentedTool = PadTool(id: "cookies") }
                Button("Network Settings", systemImage: "network") { workspace.presentedTool = PadTool(id: "network") }
                Button("Schema Explorer", systemImage: "point.3.connected.trianglepath.dotted") {
                    workspace.prepareSchemaExplorer()
                    workspace.presentedTool = PadTool(id: "schema")
                }
                Divider()
                Button("Import…", systemImage: "square.and.arrow.down") { workspace.showImport() }
                    .disabled(workspace.folderURL == nil)
                Button("Open Samples", systemImage: "cup.and.saucer") { workspace.openSamples() }
                Button("Reload Folder", systemImage: "arrow.clockwise") { workspace.reload() }
                Button("Settings", systemImage: "gearshape") { workspace.presentedTool = PadTool(id: "settings") }
            }
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItemGroup(placement: .primaryAction) {
            if workspace.isRunning {
                Button("Stop", systemImage: "stop.fill") { workspace.cancelRun() }
            } else {
                Button("Run", systemImage: "play.fill") { workspace.runAtCursor() }
                    .disabled(workspace.currentRequest == nil && workspace.activeSession == nil)
                Button("Run All", systemImage: "forward.fill") { workspace.runAllInFile() }
                    .disabled(workspace.activeSession != nil || (workspace.selectedFile?.parsed.requests.isEmpty ?? true))
            }
        }
    }
}

/// A tool in a sheet with a Done button. The compact layout gets read-only variants (variables,
/// network settings) and a cookie list with Clear only; Mock Server and Schedules are not offered there.
struct ToolSheet: View {
    @Environment(\.compactLayout) private var compact
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    let tool: PadTool

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(tool.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .keyboardShortcut(.cancelAction)
                    }
                }
        }
        .presentationSizing(.page)
        .environment(\.openTool, OpenToolAction { id in
            // A tool opened from a tool replaces it (one sheet at a time).
            if id == "schema" { workspace.prepareSchemaExplorer() }
            workspace.presentedTool = PadTool(id: id)
        })
    }

    @ViewBuilder
    private var content: some View {
        switch tool.id {
        case "variables": if compact { CompactVariablesView() } else { VariablesView() }
        case "auth": AuthProfilesView()
        case "jwt": JWTToolView()
        case "cookies": if compact { CompactCookiesView() } else { CookieJarView() }
        case "network": if compact { CompactNetworkView() } else { NetworkSettingsView() }
        case "mock", "schedules" where compact:
            ContentUnavailableView(tool.title, systemImage: "rectangle.expand.vertical",
                                   description: Text(tool.id == "mock"
                                       ? "The mock server is offered in regular width (iPad, unfolded iPhone Duo) and on the Mac."
                                       : "Schedules run on the Mac. The iPhone shows their run history and can run a file now."))
        case "mock": MockServerView()
        case "schedules": SchedulesView()
        case "schema": if compact { CompactSchemaExplorerView() } else { SchemaExplorerView() }
        case "settings": SettingsView()
        default: ContentUnavailableView(tool.title, systemImage: "questionmark")
        }
    }
}

/// Editor and response side by side when there is room (landscape, wide windows), stacked
/// otherwise (portrait, Split View, Slide Over).
private struct PaneStack<Editor: View, Response: View>: View {
    @ViewBuilder var editor: Editor
    @ViewBuilder var response: Response

    var body: some View {
        GeometryReader { geo in
            if geo.size.width >= 1000 {
                HStack(spacing: 0) {
                    editor.frame(maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                    response.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                VStack(spacing: 0) {
                    editor.frame(maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                    response.frame(maxWidth: .infinity)
                        .frame(height: geo.size.height * 0.48)
                }
            }
        }
    }
}
