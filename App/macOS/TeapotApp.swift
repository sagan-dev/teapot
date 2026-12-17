import SwiftUI
import TeapotCore

@main
struct TeapotApp: App {
    @State private var workspace = Workspace()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("418 Teapot", id: "main") {
            ContentView()
                .environment(workspace)
                .toolOpener()
                .task {
                    Appearance.apply()
                    workspace.restore()
                    #if DEBUG
                    await DebugHooks.startMockIfRequested(workspace)
                    #endif
                    workspace.autoRunIfRequested()
                    #if DEBUG
                    DebugHooks.runAllIfRequested(workspace)
                    #endif
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    for f in workspace.files { f.saveNow() }
                    workspace.mock.stop()
                }
        }
        .defaultSize(width: 1440, height: 900)
        .commands {
            TemplatesCommands()
            CommandMenu("Tools") {
                Button("Environments & Variables") { openWindow(id: "variables") }
                    .keyboardShortcut("e", modifiers: [.command, .option])
                Button("Auth Profiles") { openWindow(id: "auth") }
                    .keyboardShortcut("a", modifiers: [.command, .option, .shift])
                Button("JWT Inspector") { openWindow(id: "jwt") }
                    .keyboardShortcut("j", modifiers: [.command, .option])
                Button("Cookie Jar") { openWindow(id: "cookies") }
                    .keyboardShortcut("k", modifiers: [.command, .option])
                Button("Network Settings") { openWindow(id: "network") }
                    .keyboardShortcut("n", modifiers: [.command, .option])
                Button("Source Control") { openWindow(id: "git") }
                    .keyboardShortcut("c", modifiers: [.command, .control])
                Button("Mock Server") { openWindow(id: "mock") }
                    .keyboardShortcut("m", modifiers: [.command, .option])
                Button("Schedules") { openWindow(id: "schedules") }
                    .keyboardShortcut("s", modifiers: [.command, .option])
                    .disabled(workspace.folderURL == nil)
                Divider()
                Button("Move Private Values to Keychain") { workspace.moveAllPrivateValuesToKeychain() }
                    .disabled(workspace.envStore.privatePlainValues.isEmpty)
            }
            CommandGroup(after: .newItem) {
                Button("New Request…") { workspace.presentNewRequest() }
                    .keyboardShortcut("t", modifiers: .command)
                    .disabled(workspace.folderURL == nil)
                Button("New HTTP File…") { workspace.presentNewFile() }
                    .keyboardShortcut("n", modifiers: .command)
                    .disabled(workspace.folderURL == nil)
                Button("New Folder…") { workspace.startSheet = .newFolder(NewFolderModel(workspace: workspace)) }
                    .disabled(workspace.folderURL == nil)
                Button("New API…") { workspace.presentNewAPI() }
                    .disabled(workspace.folderURL == nil)
                Button("Find OpenAPI…") { workspace.presentFindOpenAPI() }
                    .disabled(workspace.folderURL == nil)
                Button("Refresh Collection") { if let c = workspace.selectedCollection { workspace.refreshCollection(c) } }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(workspace.selectedCollection == nil)
                Divider()
                Button("Open Folder…") { workspace.chooseFolder() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                Button("Browse Templates") { workspace.openTemplates() }
                Button("Import…") { workspace.showImport() }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                    .disabled(workspace.folderURL == nil)
                Divider()
                Button("Save") { workspace.selectedFile?.saveNow() }
                    .keyboardShortcut("s")
                Button("Reload Folder") { workspace.reload() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
            CommandMenu("Request") {
                Button("Run Request at Cursor") { workspace.runAtCursor() }
                    .keyboardShortcut(.return, modifiers: .command)
                Button("Run All Requests in File") { workspace.runAllInFile() }
                    .keyboardShortcut(.return, modifiers: [.command, .shift])
                    .disabled(workspace.selectedFile == nil || workspace.isRunning)
                Button("Run File as Scenario") { workspace.runAllInFile(asScenario: true) }
                    .keyboardShortcut(.return, modifiers: [.command, .shift, .option])
                    .disabled(workspace.selectedFile == nil || workspace.isRunning)
                Divider()
                Button("Request Text") { workspace.editorTab = .request }
                    .keyboardShortcut("1", modifiers: [.command, .option])
                Button("Data Tab") { workspace.editorTab = .data }
                    .keyboardShortcut("2", modifiers: [.command, .option])
                Button("Tests Tab") { workspace.editorTab = .tests }
                    .keyboardShortcut("3", modifiers: [.command, .option])
                Divider()
                Button("Next Request") { workspace.selectNeighbourRequest(step: 1) }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .control])
                    .disabled(workspace.selectedFile == nil)
                Button("Previous Request") { workspace.selectNeighbourRequest(step: -1) }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .control])
                    .disabled(workspace.selectedFile == nil)
                Button(workspace.focusedRequest != nil ? "Show Whole File" : "Focus Request") { workspace.showWholeFile.toggle() }
                    .keyboardShortcut("l", modifiers: [.command, .control])
                    .disabled(!{ if case .request? = workspace.sidebarSelection { true } else { false } }())
                Divider()
                Button("Stop") { workspace.cancelRun() }
                    .keyboardShortcut(".", modifiers: .command)
                    .disabled(!workspace.isRunning)
                Divider()
                Button("Copy Request as cURL") { workspace.copyCurrentRequestAsCurl(includeSecrets: false) }
                    .keyboardShortcut("c", modifiers: [.command, .option])
                Button("Copy Request as cURL (Including Secrets)") { workspace.copyCurrentRequestAsCurl(includeSecrets: true) }
                    .help("Credentials and secret variables are masked in a normal copy")
                Menu("Copy Request As") {
                    ForEach(CodeLanguage.allCases) { language in
                        Button(language.rawValue) { workspace.copyCurrentRequest(as: language, includeSecrets: false) }
                    }
                    Divider()
                    Menu("Including Secrets") {
                        ForEach(CodeLanguage.allCases) { language in
                            Button(language.rawValue) { workspace.copyCurrentRequest(as: language, includeSecrets: true) }
                        }
                    }
                }
                Divider()
                Button("Clear Global Variables") { workspace.clearGlobals() }
                    .help("Removes all client.global values and headers of this folder")
            }
            CommandMenu("GraphQL") {
                Button("Schema Explorer") {
                    workspace.prepareSchemaExplorer()
                    openWindow(id: "schema")
                }
                .keyboardShortcut("g", modifiers: [.command, .option])
                Button("Refresh Schema") { workspace.refreshSchema() }
                    .keyboardShortcut("r", modifiers: [.command, .option])
                    .disabled(workspace.currentGraphQLRequest == nil)
                Divider()
                Button("Prettify Query and Variables") { workspace.prettifyGraphQL() }
                    .keyboardShortcut("f", modifiers: [.command, .option, .shift])
                    .disabled(workspace.currentGraphQLRequest == nil)
                Text("Complete: ⌃Space or Esc")
            }
        }

        Window("Environments & Variables", id: "variables") {
            VariablesView().environment(workspace).toolOpener()
        }
        .defaultSize(width: 1180, height: 720)

        Window("Auth Profiles", id: "auth") {
            AuthProfilesView().environment(workspace).toolOpener()
        }
        .defaultSize(width: 760, height: 520)

        Window("Schema Explorer", id: "schema") {
            SchemaExplorerView().environment(workspace).toolOpener()
        }
        .defaultSize(width: 1180, height: 760)

        Window("JWT Inspector", id: "jwt") {
            JWTToolView().environment(workspace).toolOpener()
        }
        .defaultSize(width: 900, height: 760)

        Window("Cookie Jar", id: "cookies") {
            CookieJarView().environment(workspace).toolOpener()
        }
        .defaultSize(width: 1080, height: 520)

        Window("Source Control", id: "git") {
            GitView().environment(workspace).toolOpener()
        }
        .defaultSize(width: 1180, height: 720)

        Window("Mock Server", id: "mock") {
            MockServerView().environment(workspace).toolOpener()
        }
        .defaultSize(width: 1180, height: 640)

        Window("Schedules", id: "schedules") {
            SchedulesView().environment(workspace).toolOpener()
        }
        .defaultSize(width: 1080, height: 760)

        Window("Network Settings", id: "network") {
            NetworkSettingsView().environment(workspace).toolOpener()
        }
        .defaultSize(width: 680, height: 720)

        Settings {
            SettingsView()
        }
    }
}
