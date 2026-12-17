import SwiftUI
import TeapotCore

/// The iPad app (M8): the macOS app's views on TeapotCore, with tools in sheets instead of
/// windows. Commands below appear in the iPadOS menu bar and in the ⌘-hold shortcut list.
@main
struct TeapotPadApp: App {
    @State private var workspace = Workspace()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            PadContentView()
                .environment(workspace)
                .task {
                    workspace.restore()
                    #if DEBUG
                    await DebugHooks.startMockIfRequested(workspace)
                    #endif
                    workspace.autoRunIfRequested()
                    #if DEBUG
                    DebugHooks.runAllIfRequested(workspace)
                    #endif
                }
        }
        .onChange(of: scenePhase) { _, phase in
            // Files are saved when the app leaves the foreground; the mock server cannot run in
            // the background on iPadOS, so it stops too.
            if phase == .background {
                for f in workspace.files { f.saveNow() }
                workspace.mock.stop()
            }
            // Schedules run only in the foreground on iPad (no background execution).
            if phase == .active { workspace.schedules.resume() } else { workspace.schedules.pause() }
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("Open Folder…") { workspace.chooseFolder() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                Button("Open Samples") { workspace.openSamples() }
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
                Button("Stop") { workspace.cancelRun() }
                    .keyboardShortcut(".", modifiers: .command)
                    .disabled(!workspace.isRunning)
                Divider()
                Button("Request Text") { workspace.editorTab = .request }
                    .keyboardShortcut("1", modifiers: [.command, .option])
                Button("Data Tab") { workspace.editorTab = .data }
                    .keyboardShortcut("2", modifiers: [.command, .option])
                Divider()
                Button("Copy Request as cURL") { workspace.copyCurrentRequestAsCurl(includeSecrets: false) }
                    .keyboardShortcut("c", modifiers: [.command, .option])
                Menu("Copy Request As") {
                    ForEach(CodeLanguage.allCases) { language in
                        Button(language.rawValue) { workspace.copyCurrentRequest(as: language, includeSecrets: false) }
                    }
                }
                Divider()
                Button("Clear Global Variables") { workspace.clearGlobals() }
            }
            CommandMenu("Tools") {
                Button("Environments & Variables") { workspace.presentedTool = PadTool(id: "variables") }
                    .keyboardShortcut("e", modifiers: [.command, .option])
                Button("Auth Profiles") { workspace.presentedTool = PadTool(id: "auth") }
                    .keyboardShortcut("a", modifiers: [.command, .option, .shift])
                Button("JWT Inspector") { workspace.presentedTool = PadTool(id: "jwt") }
                    .keyboardShortcut("j", modifiers: [.command, .option])
                Button("Cookie Jar") { workspace.presentedTool = PadTool(id: "cookies") }
                    .keyboardShortcut("k", modifiers: [.command, .option])
                Button("Network Settings") { workspace.presentedTool = PadTool(id: "network") }
                    .keyboardShortcut("n", modifiers: [.command, .option])
                Button("Mock Server") { workspace.presentedTool = PadTool(id: "mock") }
                    .keyboardShortcut("m", modifiers: [.command, .option])
                Button("Schedules") { workspace.presentedTool = PadTool(id: "schedules") }
                    .keyboardShortcut("s", modifiers: [.command, .option])
                    .disabled(workspace.folderURL == nil)
                Button("Schema Explorer") {
                    workspace.prepareSchemaExplorer()
                    workspace.presentedTool = PadTool(id: "schema")
                }
                .keyboardShortcut("g", modifiers: [.command, .option])
                Divider()
                Button("Settings") { workspace.presentedTool = PadTool(id: "settings") }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu("GraphQL") {
                Button("Refresh Schema") { workspace.refreshSchema() }
                    .keyboardShortcut("r", modifiers: [.command, .option])
                    .disabled(workspace.currentGraphQLRequest == nil)
                Button("Prettify Query and Variables") { workspace.prettifyGraphQL() }
                    .keyboardShortcut("f", modifiers: [.command, .option, .shift])
                    .disabled(workspace.currentGraphQLRequest == nil)
            }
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
