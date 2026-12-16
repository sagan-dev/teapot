import SwiftUI
import TeapotCore

@main
struct TeapotApp: App {
    @State private var workspace = Workspace()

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
            CommandGroup(after: .newItem) {
                Button("Open Folder…") { workspace.chooseFolder() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                Button("Open Samples") { workspace.openSamples() }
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
                Button("Copy Request as cURL") {
                    guard let req = workspace.currentRequest, let file = workspace.selectedFile else { return }
                    let builder = RequestBuilder(resolver: workspace.resolver, baseDirectory: file.url.deletingLastPathComponent())
                    if let prepared = try? builder.build(req) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(prepared.curlCommand, forType: .string)
                    }
                }
                .keyboardShortcut("c", modifiers: [.command, .option])
                Divider()
                Button("Clear Global Variables") { workspace.clearGlobals() }
                    .help("Removes all client.global values and headers of this folder")
            }
        }

        Settings {
            SettingsView()
        }
    }
}

struct SettingsView: View {
    @AppStorage("followRedirects") private var followRedirects = true
    @AppStorage("requestTimeout") private var timeout = 30.0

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
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .padding()
    }
}
