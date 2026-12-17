import SwiftUI
import TeapotCore

struct ContentView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.openWindow) private var openWindow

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
        // Saved files change git status.
        .onChange(of: workspace.files.filter(\.isDirty).count) { workspace.git.refreshSoon(delay: 0.6) }
        .sheet(item: Binding(get: { workspace.importModel }, set: { workspace.importModel = $0 })) { model in
            ImportView(model: model).environment(workspace)
        }
        .task {
            // Screenshot / demo hooks: `-TeapotInspectJWT <token>`, `-TeapotOpenWindow variables|auth|jwt`.
            let d = UserDefaults.standard
            if let token = d.string(forKey: "TeapotInspectJWT") { workspace.jwtInput = token }
            #if DEBUG
            DebugSnapshot.scheduleIfRequested()
            await DebugDemoRepo.openIfRequested(workspace)
            // `-TeapotImportBase64 <base64 postman json>` opens the import sheet with it (screenshots).
            if let encoded = d.string(forKey: "TeapotImportBase64"), let data = Data(base64Encoded: encoded) {
                try? await Task.sleep(for: .milliseconds(400))
                workspace.showImport(data: data, fileName: "tea-shop.postman_collection.json")
            }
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
            HSplitView {
                EditorPane(file: file)
                    .frame(minWidth: 380, idealWidth: 620)
                ResponseView()
                    .frame(idealWidth: 480)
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
                Button("Run All", systemImage: "forward.fill") { workspace.runAllInFile() }
                    .disabled(workspace.activeSession != nil || (workspace.selectedFile?.parsed.requests.isEmpty ?? true))
                    .help("Run all requests in this file, in order (⇧⌘↩)")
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

struct EnvironmentPicker: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Menu {
            Picker("Environment", selection: Binding(
                get: { workspace.selectedEnvironment },
                set: { workspace.selectedEnvironment = $0 }
            )) {
                Text("No Environment").tag(String?.none)
                ForEach(workspace.environments.names, id: \.self) { name in
                    Text(name).tag(String?.some(name))
                }
            }
            .pickerStyle(.inline)
            Divider()
            Button("Reload Environments") { workspace.loadEnvironments() }
            Button("Environments & Variables…") { openWindow(id: "variables") }
            Button("Auth Profiles…") { openWindow(id: "auth") }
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
        .help(workspace.environmentError ?? "Environment from http-client.env.json (+ private overrides)")
    }
}

struct WelcomeView: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        VStack(spacing: 18) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
            Text("418 Teapot").font(.largeTitle.weight(.semibold))
            Text("Open a folder with JetBrains-style .http files.\nEnvironments are read from http-client.env.json and http-client.private.env.json.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    Button("Open Folder…", systemImage: "folder") { workspace.chooseFolder() }
                        .buttonStyle(.glassProminent)
                    Button("Open Samples", systemImage: "cup.and.saucer") { workspace.openSamples() }
                        .buttonStyle(.glass)
                }
                .controlSize(.large)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
