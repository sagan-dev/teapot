import SwiftUI
import TeapotCore

/// The compact layout (M11): a navigation stack made for **running** requests on an iPhone, a
/// folded iPhone Duo or a narrow Split View — collections and files → request card.
///
/// Hidden here (they need room or a Mac): HAR / Postman / multi-cURL import and the correlation
/// review, the mock server, git (never on iOS) and the scheduler (iPhone shows the run history and
/// Run Now). Editing is limited to the Form view and the Data table; the `.http` text is read-only
/// with *Edit Full Screen* in regular width.
struct CompactRootView: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        @Bindable var workspace = workspace
        NavigationStack(path: $workspace.compactPath) {
            CompactHomeView()
                .navigationDestination(for: CompactRoute.self) { route in
                    destination(route)
                }
        }
    }

    @ViewBuilder
    private func destination(_ route: CompactRoute) -> some View {
        switch route {
        case .file(let url): CompactFileView(url: url)
        case .request(let ref): RequestCardView(ref: ref)
        case .operation(let cid, let oid): CompactOperationView(collectionID: cid, operationID: oid)
        case .history(let file): RunHistoryView(file: file)
        case .runRecord(let file, let id): RunRecordView(file: file, id: id)
        case .results: CompactResultsView()
        case .quick: QuickRequestView()
        }
    }
}

// MARK: - Home: history, files, collections

struct CompactHomeView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.openTool) private var openTool
    @State private var pasteError: String?

    var body: some View {
        Group {
            if workspace.folderURL == nil {
                WelcomeView()
            } else {
                list
            }
        }
        .navigationTitle(workspace.folderURL?.lastPathComponent ?? "418 Teapot")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu("Folder", systemImage: "folder") {
                    Button("Open Folder…", systemImage: "folder") { workspace.chooseFolder() }
                    Button("Browse Templates", systemImage: "square.grid.2x2") { workspace.openTemplates() }
                    Button("Reload Folder", systemImage: "arrow.clockwise") { workspace.reload() }
                        .disabled(workspace.folderURL == nil)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                EnvironmentPicker()
            }
            ToolbarItem(placement: .topBarTrailing) {
                CompactToolsMenu(pasteError: $pasteError)
            }
        }
        .alert("Paste cURL", isPresented: Binding(get: { pasteError != nil }, set: { if !$0 { pasteError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(pasteError ?? "")
        }
    }

    private var list: some View {
        List {
            Section {
                NavigationLink(value: CompactRoute.history(nil)) {
                    Label("Run History", systemImage: "clock.arrow.circlepath")
                }
            } footer: {
                Text("Runs of scenarios and schedules from .teapot/runs/ (written by the Mac's scheduler, synced with the folder).")
            }

            Section {
                ForEach(workspace.files) { file in
                    NavigationLink(value: CompactRoute.file(file.url)) {
                        FileRow(file: file)
                    }
                }
                if workspace.files.isEmpty {
                    Text(workspace.folderError ?? "No .http files in this folder").foregroundStyle(.secondary)
                }
            } header: {
                Text("Requests")
            }

            // M14: the specs of the folders; their operations that no request sends yet.
            let loaded = workspace.collections.filter { $0.document != nil }
            if !loaded.isEmpty {
                Section {
                    ForEach(loaded) { collection in
                        let unused = workspace.unusedOperations(of: collection)
                        DisclosureGroup {
                            ForEach(unused, id: \.id) { op in
                                NavigationLink(value: CompactRoute.operation(collection.id, op.id)) {
                                    HStack(spacing: 8) {
                                        MethodBadge(method: op.method).opacity(0.6)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(op.displayName).lineLimit(1).foregroundStyle(.secondary)
                                            Text(op.path).font(.caption.monospaced()).foregroundStyle(.tertiary).lineLimit(1)
                                        }
                                    }
                                }
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Label(collection.name, systemImage: "doc.text")
                                Text("\(FolderLabel.text(workspace.specFolder(collection))) · \(unused.count) unused")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Unused Operations")
                } footer: {
                    Text("Operations of the folder specs that no request sends yet. Open one to send it or add it to a file.")
                }
            }
        }
        .compactListDensity()
        .restoresScroll(key: "home")
        .refreshable {
            workspace.reload()
            workspace.schedules.reloadRuns()
        }
    }
}

private struct FileRow: View {
    let file: HTTPFileDocument

    var body: some View {
        let count = file.parsed.requests.count
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 0) {
                Text(file.name).lineLimit(1)
                if file.relativePath != file.name {
                    Text(file.relativePath).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            if ScenarioDirective.parse(file.text) != nil {
                Text("SCENARIO").font(.system(size: 9.5, weight: .bold)).foregroundStyle(.purple)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(.purple.opacity(0.12), in: .capsule)
            }
            Spacer(minLength: 4)
            Text("\(count)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                .accessibilityLabel("\(count) request\(count == 1 ? "" : "s")")
        }
    }
}

extension View {
    /// List density comparable to the iPad sidebar (36 pt rows, see SidebarView).
    func compactListDensity() -> some View {
        environment(\.defaultMinListRowHeight, 36)
            .listSectionSpacing(.compact)
    }
}

/// Tools kept on the iPhone. Import (HAR / Postman / several cURL commands), the mock server,
/// git and schedules are not offered here.
struct CompactToolsMenu: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.openTool) private var openTool
    @Binding var pasteError: String?

    var body: some View {
        Menu("Tools", systemImage: "ellipsis.circle") {
            Button("Paste cURL as Quick Request", systemImage: "doc.on.clipboard") { pasteCurl() }
                .disabled(workspace.folderURL == nil)
            Divider()
            Button("Variables", systemImage: "curlybraces.square") { openTool(id: "variables") }
            Button("Auth Profiles", systemImage: "person.badge.key") { openTool(id: "auth") }
            Button("JWT Inspector", systemImage: "key.viewfinder") { openTool(id: "jwt") }
            Button("Cookies", systemImage: "birthday.cake") { openTool(id: "cookies") }
            Button("Network Settings", systemImage: "network") { openTool(id: "network") }
            Button("Schema Explorer", systemImage: "point.3.connected.trianglepath.dotted") { openTool(id: "schema") }
            Divider()
            Button("Settings", systemImage: "gearshape") { openTool(id: "settings") }
        }
    }

    private func pasteCurl() {
        switch workspace.quickRequest(fromCurl: UIPasteboard.general.string ?? "") {
        case .success(let quick):
            workspace.quickRequest = quick
            workspace.compactPath.append(.quick)
        case .failure(let error):
            pasteError = error.description
        }
    }
}

// MARK: - File: its requests, Run All, Run File as Scenario

struct CompactFileView: View {
    @Environment(Workspace.self) private var workspace
    let url: URL

    var body: some View {
        if let file = workspace.files.first(where: { $0.url == url }) {
            content(file)
        } else {
            ContentUnavailableView("File not found", systemImage: "doc.questionmark", description: Text(url.lastPathComponent))
        }
    }

    private func content(_ file: HTTPFileDocument) -> some View {
        let directive = ScenarioDirective.parse(file.text)
        return List {
            if let directive {
                Section {
                    Label("Scenario · " + [directive.stopOnFailure ? "stops at the first failure" : "continues on failure",
                                           directive.freshCookies ? "fresh cookies" : "keeps cookies"].joined(separator: " · "),
                          systemImage: "list.number")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Section("Requests") {
                ForEach(file.parsed.requests) { request in
                    NavigationLink(value: CompactRoute.request(RequestReference(fileURL: file.url, request: request))) {
                        HStack(spacing: 10) {
                            MethodBadge(method: request.method)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(request.displayName).lineLimit(2)
                                Text(request.url).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer(minLength: 0)
                            if DataBinding(request) != nil {
                                Image(systemName: "tablecells").foregroundStyle(.secondary).accessibilityLabel("Data file")
                            }
                        }
                    }
                }
            }
            Section {
                NavigationLink(value: CompactRoute.history(file.relativePath)) {
                    Label("Run History", systemImage: "clock.arrow.circlepath")
                }
            }
        }
        .compactListDensity()
        .restoresScroll(key: "file-" + file.url.path)
        .navigationTitle(file.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Run All", systemImage: "forward.fill") { run(file, scenario: false) }
                    Button("Run File as Scenario", systemImage: "list.number") { run(file, scenario: true) }
                } label: {
                    Label("Run All", systemImage: "forward.fill")
                } primaryAction: {
                    run(file, scenario: directive != nil)
                }
                .disabled(workspace.isRunning || file.parsed.requests.isEmpty)
            }
        }
    }

    private func run(_ file: HTTPFileDocument, scenario: Bool) {
        workspace.selectedFileURL = file.url
        workspace.sidebarSelection = .file(file.url)
        workspace.runAllInFile(asScenario: scenario)
        workspace.compactPath.append(.results)
    }
}

// MARK: - Results of Run All / a scenario

struct CompactResultsView: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        ResponseView()
            .navigationTitle(workspace.isRunning ? "Running…" : "Results")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .top, spacing: 0) {
                if workspace.results.count > 0 || workspace.isRunning {
                    HStack {
                        Text("\(workspace.okCount) passed").foregroundStyle(.green)
                        if workspace.failedCount > 0 { Text("\(workspace.failedCount) failed").foregroundStyle(.red) }
                        Spacer()
                    }
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(.bar)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if workspace.isRunning {
                        Button("Stop", systemImage: "stop.fill") { workspace.cancelRun() }
                    }
                }
            }
    }
}

// MARK: - Quick request (one pasted cURL command)

struct QuickRequestView: View {
    @Environment(Workspace.self) private var workspace
    @State private var showResponse = false

    var body: some View {
        if let quick = workspace.quickRequest, let request = quick.request {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 8) {
                        MethodBadge(method: request.method)
                        Text(request.url).font(.system(.callout, design: .monospaced)).lineLimit(3).textSelection(.enabled)
                    }
                    ForEach(quick.warnings, id: \.self) { w in
                        Label(w, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    }
                    HStack {
                        EnvironmentPicker().buttonStyle(.bordered)
                        Spacer()
                        SendButton(isRunning: workspace.isRunning) {
                            workspace.runQuickRequest()
                            showResponse = true
                        } stop: { workspace.cancelRun() }
                    }
                    Picker("View", selection: $showResponse) {
                        Text("Request").tag(false)
                        Text("Response").tag(true)
                    }
                    .pickerStyle(.segmented)
                }
                .padding(14)
                Divider()
                if showResponse {
                    ResponseView()
                } else {
                    CodeEditor(text: .constant(quick.text), mode: .http, isEditable: false, showsGutter: false)
                }
            }
            .navigationTitle("Quick Request")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("Add to File", systemImage: "text.badge.plus") {
                        ForEach(workspace.files) { file in
                            Button(file.relativePath) {
                                if let ref = workspace.addQuickRequest(to: file) {
                                    workspace.compactPath = [.file(file.url), .request(ref)]
                                }
                            }
                        }
                    }
                }
            }
        } else {
            ContentUnavailableView("No quick request", systemImage: "doc.on.clipboard",
                                   description: Text("Copy one cURL command and choose Tools ▸ Paste cURL as Quick Request."))
        }
    }
}

/// The big Send / Stop button of request cards.
struct SendButton: View {
    let isRunning: Bool
    var title = "Send"
    let send: () -> Void
    let stop: () -> Void

    var body: some View {
        if isRunning {
            Button(action: stop) {
                Label("Stop", systemImage: "stop.fill").frame(minWidth: 110)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
        } else {
            Button(action: send) {
                Label(title, systemImage: "paperplane.fill").frame(minWidth: 110)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
        }
    }
}

// MARK: - Scroll positions across layout changes

extension View {
    /// Remembers the scroll offset in the workspace and restores it when the screen comes back
    /// (an iPhone Duo fold / unfold rebuilds the screens of the other layout).
    func restoresScroll(key: String) -> some View {
        modifier(RestoredScroll(key: key))
    }
}

private struct RestoredScroll: ViewModifier {
    @Environment(Workspace.self) private var workspace
    let key: String
    @State private var position = ScrollPosition(edge: .top)
    @State private var restoring: CGFloat?

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y + $0.contentInsets.top }) { _, y in
                if restoring == nil { workspace.scrollOffsets[key] = y }
            }
            .onAppear {
                guard let y = workspace.scrollOffsets[key], y > 1 else { return }
                restoring = y
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(50))
                    position.scrollTo(y: y)
                    try? await Task.sleep(for: .milliseconds(50))
                    restoring = nil
                }
            }
    }
}
