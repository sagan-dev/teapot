import SwiftUI
import TeapotCore

/// Descriptions from specs are CommonMark: shown formatted (bold, code, links), not as source.
enum SpecMarkdown {
    static func text(_ source: String) -> AttributedString {
        (try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                                 failurePolicy: .returnPartiallyParsedIfPossible)))
            ?? AttributedString(source)
    }
}

struct EnvironmentPicker: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.openTool) private var openWindow

    var body: some View {
        Menu {
            Picker("Environment", selection: Binding(
                get: { workspace.selectedEnvironment },
                set: { workspace.selectedEnvironment = $0 }
            )) {
                Text("No Environment").tag(String?.none)
                ForEach(workspace.environmentNames, id: \.self) { name in
                    Text(name).tag(String?.some(name))
                }
            }
            .pickerStyle(.inline)
            Divider()
            if let note = workspace.environmentScopeNote { Text(note) }
            Text(workspace.environmentSourceDescription)
            Button("Reload Environments") { workspace.loadEnvironments() }
            Button("Environments & Variables…") { openWindow(id: "variables") }
            Button("Auth Profiles…") { openWindow(id: "auth") }
            AccountMenuItems()
            if let err = workspace.environmentError {
                Text(err)
            }
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(workspace.environmentError != nil ? .orange : workspace.selectedEnvironment == nil ? .secondary : .green)
                    .frame(width: 7, height: 7)
                Text(workspace.selectedEnvironment ?? "No env")
            }
        }
        .help(workspace.environmentError ?? workspace.environmentScopeNote ?? workspace.environmentSourceDescription)
    }
}

struct WelcomeView: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        VStack(spacing: 18) {
            #if os(macOS)
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
            #else
            Image(systemName: "cup.and.saucer.fill")
                .font(.system(size: 64))
                .foregroundStyle(.tint)
                .frame(width: 96, height: 96)
            #endif
            Text("418 Teapot").font(.largeTitle.weight(.semibold))
            Text(Platform.isPad
                 ? "Open a folder with JetBrains-style .http files — from iCloud Drive, \(Platform.isPhone ? "On My iPhone" : "On My iPad") or a git client's repositories in Files.\nEnvironments are read from http-client.env.json and http-client.private.env.json."
                 : "Open a folder with JetBrains-style .http files.\nEnvironments are read from http-client.env.json and http-client.private.env.json.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    Button("Open Folder…", systemImage: "folder") { workspace.chooseFolder() }
                        .buttonStyle(.glassProminent)
                    Button("Browse Templates", systemImage: "square.grid.2x2") { workspace.openTemplates() }
                        .buttonStyle(.glass)
                }
                .controlSize(.large)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Mock server state in the toolbar; opens the Mock Server window / sheet.
struct MockToolbarButton: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.openTool) private var openTool

    var body: some View {
        let mock = workspace.mock
        Button {
            openTool(id: "mock")
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "theatermasks")
                if let port = mock.boundPort {
                    Circle().fill(.green).frame(width: 6, height: 6)
                    Text(verbatim: ":\(port)").monospacedDigit()
                }
            }
        }
        .help(mock.baseURL.map { "Mock server running on \($0) (⌥⌘M)" } ?? "Mock Server (⌥⌘M)")
    }
}

struct SettingsView: View {
    @AppStorage("followRedirects") private var followRedirects = true
    @AppStorage("requestTimeout") private var timeout = 30.0
    @AppStorage("maskCookieValues") private var maskCookieValues = true
    @AppStorage(APICollection.refreshOnOpenKey) private var refreshCollectionsOnOpen = true
    @AppStorage(Workspace.showTemplatesKey) private var showTemplates = true

    var body: some View {
        #if os(macOS)
        TabView {
            Tab("General", systemImage: "gearshape") {
                Form { appearance }
                    .formStyle(.grouped)
            }
            Tab("Requests", systemImage: "paperplane") {
                Form { requests }
                    .formStyle(.grouped)
            }
        }
        .frame(width: 460, height: 340)
        #else
        Form {
            Section("Appearance") { appearance }
            Section("Requests") { requests }
        }
        .formStyle(.grouped)
        #endif
    }

    @ViewBuilder
    private var appearance: some View {
        AppearancePicker()
        Text("System follows the device. Light and Dark apply to every window of 418 Teapot on this device only.")
            .font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var requests: some View {
        Toggle("Show Templates in the sidebar", isOn: $showTemplates)
        Toggle("Refresh specs attached by URL when a folder opens", isOn: $refreshCollectionsOnOpen)
        Text("Off: the cached copy in .teapot/cache/ is used until you choose Refresh.")
            .font(.caption).foregroundStyle(.secondary)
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
}

/// Under an OpenAPI operation: the environment's `baseUrl` points at the built-in mock server
/// (127.0.0.1 / localhost on its port), which is stopped — start it here instead of getting a
/// connection error or another server's 404 page.
struct MockServerHint: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        let mock = workspace.mock
        if !mock.isRunning, let base = workspace.environments.variables(for: workspace.selectedEnvironment)["baseUrl"],
           let url = URL(string: base), ["127.0.0.1", "localhost"].contains(url.host ?? ""), url.port == mock.port {
            HStack(spacing: 8) {
                Label("\(base) is the built-in mock server, which is stopped.", systemImage: "theatermasks")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Button("Start") { mock.start(workspace) }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
            }
        }
    }
}
