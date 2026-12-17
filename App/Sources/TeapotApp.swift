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
                .task {
                    workspace.restore()
                    workspace.autoRunIfRequested()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    for f in workspace.files { f.saveNow() }
                }
        }
        .defaultSize(width: 1440, height: 900)
        .commands {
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
                Divider()
                Button("Move Private Values to Keychain") { workspace.moveAllPrivateValuesToKeychain() }
                    .disabled(workspace.envStore.privatePlainValues.isEmpty)
            }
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
            VariablesView().environment(workspace)
        }
        .defaultSize(width: 1180, height: 720)

        Window("Auth Profiles", id: "auth") {
            AuthProfilesView().environment(workspace)
        }
        .defaultSize(width: 760, height: 520)

        Window("Schema Explorer", id: "schema") {
            SchemaExplorerView().environment(workspace)
        }
        .defaultSize(width: 1180, height: 760)

        Window("JWT Inspector", id: "jwt") {
            JWTToolView().environment(workspace)
        }
        .defaultSize(width: 900, height: 760)

        Window("Cookie Jar", id: "cookies") {
            CookieJarView().environment(workspace)
        }
        .defaultSize(width: 1080, height: 520)

        Window("Source Control", id: "git") {
            GitView().environment(workspace)
        }
        .defaultSize(width: 1180, height: 720)

        Window("Network Settings", id: "network") {
            NetworkSettingsView().environment(workspace)
        }
        .defaultSize(width: 680, height: 720)

        Settings {
            SettingsView()
        }
    }
}

struct SettingsView: View {
    @AppStorage("followRedirects") private var followRedirects = true
    @AppStorage("requestTimeout") private var timeout = 30.0
    @AppStorage("maskCookieValues") private var maskCookieValues = true

    var body: some View {
        Form {
            Toggle("Follow redirects", isOn: $followRedirects)
            Text("A request's `# @no-redirect` tag always disables redirects.")
                .font(.caption).foregroundStyle(.secondary)
            Stepper(value: $timeout, in: 1...600, step: 5) {
                Text("Timeout: \(Int(timeout)) s")
            }
            Text("A request's `# @timeout N` tag overrides this.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Mask cookie values", isOn: $maskCookieValues)
            Text("Cookie values of the jar are masked in copied code, cURL and the console. Copy … (Including Secrets) includes them.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .padding()
    }
}
