import SwiftUI
import TeapotCore

/// The iPad and iPhone app (M8, M11): the macOS app's views on TeapotCore, with tools in sheets
/// instead of windows. Every window (scene) has its own workspace: iPad windows and the iPhone
/// Duo's Split View / multiple windows each open a folder and run requests independently.
/// Commands below appear in the iPadOS menu bar and in the ⌘-hold shortcut list and act on the
/// focused window.
@main
struct TeapotPadApp: App {
    var body: some Scene {
        WindowGroup {
            SceneRoot()
        }
        .commands {
            TeapotCommands()
            TemplatesCommands()
        }
    }
}

/// One window: its workspace, launch hooks and foreground / background handling.
private struct SceneRoot: View {
    @State private var workspace = Workspace()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        AdaptiveRootView()
            // Everything typed in Teapot is code: no autocapitalization or QuickType suggestions
            // (sheets inherit it).
            .codeInput()
            .environment(workspace)
            .focusedSceneValue(\.workspace, workspace)
            .task {
                // Schedules are Mac-only on iPhone (it shows their run history and Run Now).
                if Platform.isPhone { workspace.schedules.pause() }
                workspace.restore()
                #if DEBUG
                await DebugHooks.startMockIfRequested(workspace)
                #endif
                workspace.autoRunIfRequested()
                #if DEBUG
                DebugHooks.runAllIfRequested(workspace)
                #endif
            }
            .onChange(of: scenePhase) { _, phase in
                // Files are saved when the window leaves the foreground; the mock server cannot run
                // in the background on iOS, so it stops too.
                if phase == .background {
                    for f in workspace.files { f.saveNow() }
                    workspace.mock.stop()
                }
                // Schedules run only in the foreground (no background execution).
                if phase == .active, !Platform.isPhone { workspace.schedules.resume() } else { workspace.schedules.pause() }
            }
    }
}

extension FocusedValues {
    /// The workspace of the focused window (menu bar commands act on it).
    @Entry var workspace: Workspace?
}

/// Menu bar commands for the focused window's workspace.
private struct TeapotCommands: Commands {
    @FocusedValue(\.workspace) private var focused: Workspace?

    var body: some Commands {
        let workspace = focused
        // Import, the mock server and schedules are hidden in the compact layout (see README, M11).
        let compact = workspace?.isCompactLayout ?? false
        CommandGroup(replacing: .newItem) {
            Button("New Request…") { workspace?.presentNewRequest() }
                .keyboardShortcut("t", modifiers: .command)
                .disabled(workspace?.folderURL == nil)
            Button("New HTTP File…") { workspace?.presentNewFile() }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(workspace?.folderURL == nil)
            Button("New Folder…") { if let workspace { workspace.startSheet = .newFolder(NewFolderModel(workspace: workspace)) } }
                .disabled(workspace?.folderURL == nil)
            Button("New API…") { workspace?.presentNewAPI() }
                .disabled(workspace?.folderURL == nil)
            Button("Find OpenAPI…") { workspace?.presentFindOpenAPI() }
                .disabled(workspace?.folderURL == nil)
            Button("Refresh Collection") { if let c = workspace?.selectedCollection { workspace?.refreshCollection(c) } }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(workspace?.selectedCollection == nil)
            Divider()
            Button("Open Folder…") { workspace?.chooseFolder() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            Button("Browse Templates") { workspace?.openTemplates() }
            Button("Import…") { workspace?.showImport() }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                .disabled(workspace?.folderURL == nil || compact)
            Divider()
            Button("Save") { workspace?.selectedFile?.saveNow() }
                .keyboardShortcut("s")
            Button("Reload Folder") { workspace?.reload() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
        }
        CommandMenu("Request") {
            Button("Run Request at Cursor") { workspace?.runAtCursor() }
                .keyboardShortcut(.return, modifiers: .command)
            Button("Run All Requests in File") { workspace?.runAllInFile() }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled(workspace?.selectedFile == nil || workspace?.isRunning == true)
            Button("Run File as Scenario") { workspace?.runAllInFile(asScenario: true) }
                .keyboardShortcut(.return, modifiers: [.command, .shift, .option])
                .disabled(workspace?.selectedFile == nil || workspace?.isRunning == true)
            Button("Next Request") { workspace?.selectNeighbourRequest(step: 1) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .control])
            Button("Previous Request") { workspace?.selectNeighbourRequest(step: -1) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .control])
            Button("Show Whole File / Focus Request") { workspace?.showWholeFile.toggle() }
                .keyboardShortcut("l", modifiers: [.command, .control])
            Button("Stop") { workspace?.cancelRun() }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(workspace?.isRunning != true)
            Divider()
            Button("Request Text") { workspace?.editorTab = .request }
                .keyboardShortcut("1", modifiers: [.command, .option])
            Button("Data Tab") { workspace?.editorTab = .data }
                .keyboardShortcut("2", modifiers: [.command, .option])
            Button("Tests Tab") { workspace?.editorTab = .tests }
                .keyboardShortcut("3", modifiers: [.command, .option])
            Divider()
            Button("Copy Request as cURL") { workspace?.copyCurrentRequestAsCurl(includeSecrets: false) }
                .keyboardShortcut("c", modifiers: [.command, .option])
            Menu("Copy Request As") {
                ForEach(CodeLanguage.allCases) { language in
                    Button(language.rawValue) { workspace?.copyCurrentRequest(as: language, includeSecrets: false) }
                }
            }
            Divider()
            Button("Clear Global Variables") { workspace?.clearGlobals() }
        }
        CommandMenu("Tools") {
            Button("Environments & Variables") { workspace?.presentedTool = PadTool(id: "variables") }
                .keyboardShortcut("e", modifiers: [.command, .option])
            Button("Auth Profiles") { workspace?.presentedTool = PadTool(id: "auth") }
                .keyboardShortcut("a", modifiers: [.command, .option, .shift])
            Button("JWT Inspector") { workspace?.presentedTool = PadTool(id: "jwt") }
                .keyboardShortcut("j", modifiers: [.command, .option])
            Button("Cookie Jar") { workspace?.presentedTool = PadTool(id: "cookies") }
                .keyboardShortcut("k", modifiers: [.command, .option])
            Button("Network Settings") { workspace?.presentedTool = PadTool(id: "network") }
                .keyboardShortcut("n", modifiers: [.command, .option])
            Button("Mock Server") { workspace?.presentedTool = PadTool(id: "mock") }
                .keyboardShortcut("m", modifiers: [.command, .option])
                .disabled(workspace == nil || compact)
            Button("Schedules") { workspace?.presentedTool = PadTool(id: "schedules") }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .disabled(workspace?.folderURL == nil || compact)
            Button("Schema Explorer") {
                workspace?.prepareSchemaExplorer()
                workspace?.presentedTool = PadTool(id: "schema")
            }
            .keyboardShortcut("g", modifiers: [.command, .option])
            Divider()
            Button("Settings") { workspace?.presentedTool = PadTool(id: "settings") }
                .keyboardShortcut(",", modifiers: .command)
        }
        CommandMenu("GraphQL") {
            Button("Refresh Schema") { workspace?.refreshSchema() }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(workspace?.currentGraphQLRequest == nil)
            Button("Prettify Query and Variables") { workspace?.prettifyGraphQL() }
                .keyboardShortcut("f", modifiers: [.command, .option, .shift])
                .disabled(workspace?.currentGraphQLRequest == nil)
        }
    }
}

/// A tool presented as a sheet (a window on macOS).
struct PadTool: Identifiable, Hashable {
    let id: String

    var title: String {
        switch id {
        case "variables": "Environments & Variables"
        case "auth": "Auth Profiles"
        case "jwt": "JWT Inspector"
        case "cookies": "Cookie Jar"
        case "network": "Network Settings"
        case "mock": "Mock Server"
        case "schedules": "Schedules"
        case "schema": "Schema Explorer"
        case "settings": "Settings"
        default: id
        }
    }
}
