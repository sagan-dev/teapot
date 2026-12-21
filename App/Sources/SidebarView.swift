import SwiftUI
import TeapotCore

/// M14 "One tree": one Requests section (folders → .http files → requests, with the optional
/// OpenAPI spec of a folder as a badge and its unused operations greyed), then History and
/// Templates.
struct SidebarView: View {
    @Environment(Workspace.self) private var workspace
    @State private var filter = UserDefaults.standard.string(forKey: "TeapotSearch") ?? ""
    @State private var addingURL = false
    /// The folder the spec added by URL is attached to.
    @State private var urlFolder = ""
    /// The spec added by URL goes into a new folder named after the API, inside `urlFolder`.
    @State private var urlNewFolder = true
    @State private var specURL = ""
    @FocusState private var specURLFocused: Bool
    /// Move to Trash… waits for this confirmation.
    @State private var trashing: HTTPFileDocument?
    @State private var trashingSpec: APICollection?
    @State private var trashingFolder: String?

    var body: some View {
        @Bindable var workspace = workspace
        List(selection: Binding(get: { workspace.sidebarSelection }, set: { workspace.select($0) })) {
            if workspace.folderURL != nil {
                if !filter.isEmpty, !workspace.collections.isEmpty {
                    OperationSearchSection(query: filter)
                }
                requestsSection

                historySection
            }
            TemplatesSection()
        }
        .listStyle(.sidebar)
        .compactSidebarRows()
        // Dropping a Postman collection / environment JSON or a HAR recording opens the import sheet.
        // Dropping a file: detected like a paste (Postman, HAR, cURL text, OpenAPI, .http text);
        // an OpenAPI / Swagger file is attached to the selected folder right away.
        .dropDestination(for: URL.self) { urls, _ in
            guard let folder = workspace.folderURL, let url = urls.first, url.isFileURL else { return false }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { return false }
            if case .openAPI = ImportDetector.detect(data: data).kind {
                workspace.addSpecFile(url, folderURL: folder, attachTo: workspace.targetFolder)
            } else {
                workspace.showImport(data: data, fileName: url.lastPathComponent)
            }
            return true
        }
        .searchable(text: $filter, placement: .sidebar, prompt: workspace.collections.isEmpty ? "Filter requests" : "Search requests and operations")
        .sheet(isPresented: $addingURL) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Attach OpenAPI from URL").font(.headline)
                Text("The spec describes the requests of \(urlNewFolder ? "a new folder named after the API" : FolderLabel.text(urlFolder)). It is downloaded when the folder opens (Refresh updates it); the URL is stored in .teapot/collections.json.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                TextField("https://api.example.com/openapi.json", text: $specURL)
                    .textFieldStyle(.roundedBorder)
                    .codeInput(ascii: true)
                    .keyboardTypeURL()
                    .focused($specURLFocused)
                    .onSubmit(addURL)
                    .onMac { $0.frame(width: 420) }
                Toggle("New folder named after the API", isOn: $urlNewFolder)
                FolderPicker(selection: $urlFolder, label: urlNewFolder ? "Inside" : "Folder")
                HStack {
                    Spacer()
                    Button("Cancel") { addingURL = false }.keyboardShortcut(.cancelAction)
                    Button("Attach", action: addURL)
                        .keyboardShortcut(.defaultAction)
                        .disabled(specURL.isEmpty)
                }
            }
            .padding(20)
            .onMac { $0.frame(width: 460) }
            .initialFocus($specURLFocused, true)
        }
        .confirmationDialog("Move \(trashing?.name ?? "") to the Trash?",
                            isPresented: Binding(get: { trashing != nil }, set: { if !$0 { trashing = nil } }), presenting: trashing) { file in
            Button("Move to Trash", role: .destructive) { workspace.moveFileToTrash(file) }
            Button("Cancel", role: .cancel) {}
        } message: { file in
            Text("\(SidebarView.requestCount(file)) in \(file.relativePath). Undo is offered right after.")
        }
        .modifier(TrashFolderDialog(path: $trashingFolder))
        .confirmationDialog("Move \(trashingSpec?.fileName ?? "") to the Trash?",
                            isPresented: Binding(get: { trashingSpec != nil }, set: { if !$0 { trashingSpec = nil } }), presenting: trashingSpec) { spec in
            Button("Move to Trash", role: .destructive) { workspace.moveSpecToTrash(spec) }
            Button("Cancel", role: .cancel) {}
        } message: { spec in
            if let original = workspace.duplicateOriginal(of: spec) {
                Text("\(original.fileName) has the same content and stays attached. Undo is offered right after.")
            } else {
                Text("The spec file is deleted and its folder has no spec any more. The .http files are not touched. Undo is offered right after.")
            }
        }
        #if os(macOS)
        .onDeleteCommand {
            // Delete key on a selected row (Mac).
            switch workspace.sidebarSelection {
            case .request(let url, let index)?:
                if let file = workspace.files.first(where: { $0.url == url }) { workspace.deleteRequest(index, in: file) }
            case .file(let url)?:
                trashing = workspace.files.first { $0.url == url }
            case .history(let id)?:
                workspace.deleteHistoryEntry(id)
            default: break
            }
        }
        #endif
        .safeAreaInset(edge: .bottom) {
            if let folder = workspace.folderURL {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                    Text(folder.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    #if os(iOS)
                    // The header's "+" scrolls away with the list; this one stays.
                    TreeFilterMenu().font(.body)
                    HTTPFilesAddMenu(addingURL: $addingURL, urlFolder: $urlFolder).font(.body)
                    #endif
                    Button {
                        workspace.reload()
                    } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help("Reload files, specs and environments")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.bar)
            }
        }
    }

    @ViewBuilder
    private var historySection: some View {
        if !workspace.history.isEmpty {
            Section("History", isExpanded: workspace.isSectionExpanded("history")) {
                ForEach(workspace.history) { entry in
                    HStack(spacing: 6) {
                        MethodBadge(method: entry.method)
                        Text(entry.title).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(entry.status.map(String.init) ?? "ERR")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(RowTint(color: entry.status.map { Theme.statusColor($0) } ?? .red))
                    }
                    .font(.callout)
                    .scrollerSafeTrailing()
                    // Its own selection value: the same request is also a row of the tree.
                    .tag(SidebarItem.history(entry.id))
                    .compactSidebarRow()
                    .swipeActions(edge: .trailing) {
                        Button("Delete", systemImage: "trash", role: .destructive) { workspace.deleteHistoryEntry(entry.id) }
                    }
                    .contextMenu {
                        Button("Remove from History", systemImage: "trash", role: .destructive) { workspace.deleteHistoryEntry(entry.id) }
                    }
                }
            }
        }
    }

    private func addURL() {
        guard !specURL.isEmpty else { return }
        if urlNewFolder { workspace.addSpecURLInNewFolder(specURL, parent: urlFolder) } else { workspace.addSpecURL(specURL, attachTo: urlFolder) }
        addingURL = false
        specURL = ""
    }

    // MARK: Requests (the one tree)

    @ViewBuilder
    private var requestsSection: some View {
        let state = workspace.treeState
        let options = RequestTreeOptions(showUnused: workspace.showUnusedOperations, onlyDrift: workspace.showOnlyDrift, filter: filter)
        let nodes = RequestTree.build(files: state.files, linker: state.linker, links: state.links, options: options)
        let titles = RequestTree.titles(nodes)
        let rows = RequestTree.rows(nodes, options: options) { item in
            switch item {
            case .folder(let path): workspace.expandedFolders.contains(path)
            case .file(let path): workspace.file(atTreePath: path).map { workspace.expandedFiles.contains($0.url) } ?? false
            case .tag(let sid, let tag): workspace.expandedTags.contains(Workspace.tagKey(sid, tag))
            case .spec(let id): workspace.expandedCollections.contains(id)
            default: false
            }
        }
        Section(isExpanded: workspace.isSectionExpanded("files")) {
            ForEach(rows) { row in
                TreeRowView(row: row, title: titles[row.id], state: state, trashing: $trashing, trashingSpec: $trashingSpec, trashingFolder: $trashingFolder,
                            addingURL: $addingURL, urlFolder: $urlFolder)
                    .compactSidebarRow()
            }
            if workspace.files.isEmpty, workspace.collections.isEmpty {
                Text("No .http files in this folder")
                    .foregroundStyle(.secondary)
                    .font(.callout)
            } else if rows.isEmpty, workspace.showOnlyDrift {
                Label("No drift: every request matches its spec", systemImage: "checkmark.seal")
                    .foregroundStyle(.secondary)
                    .font(.callout)
            }
            // Spec files the user hid (Hide Spec). Only in an empty tree: next to other specs the
            // line read as if it were about them; otherwise it is in the "+" menu.
            let hidden = workspace.hiddenCollectionPaths
            if !hidden.isEmpty, workspace.collections.isEmpty {
                Button {
                    workspace.showHiddenCollections()
                } label: {
                    Label(hidden.count == 1 ? "Show 1 hidden spec file" : "Show \(hidden.count) hidden spec files", systemImage: "eye.slash")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help(hidden.joined(separator: ", "))
            }
            if let error = workspace.collectionsError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } header: {
            HStack {
                Text("Requests")
                Spacer()
                Text("\(state.files.reduce(0) { $0 + $1.requests.count })").monospacedDigit()
                TreeFilterMenu()
                HTTPFilesAddMenu(addingURL: $addingURL, urlFolder: $urlFolder)
            }
            .scrollerSafeTrailing()
        }
    }

    static func requestCount(_ file: HTTPFileDocument) -> String {
        file.parsed.requests.count == 1 ? "1 request" : "\(file.parsed.requests.count) requests"
    }
}

/// "the opened folder" / "Kettle Fleet".
enum FolderLabel {
    static func text(_ folder: String) -> String {
        if folder.isEmpty { return "the opened folder" }
        if folder == CollectionsConfig.directoryName { return "Scratch" }
        return folder
    }
}

/// A folder of the tree (for attaching a spec, or a new file).
struct FolderPicker: View {
    @Environment(Workspace.self) private var workspace
    @Binding var selection: String
    var label = "Folder"

    var body: some View {
        Picker(label, selection: $selection) {
            ForEach(Array(Set(workspace.treeFolders + [selection])).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                .filter { $0 != CollectionsConfig.directoryName }, id: \.self) { f in
                Text(f.isEmpty ? "\(workspace.folderURL?.lastPathComponent ?? "Folder") (the opened folder)" : f).tag(f)
            }
        }
    }
}

/// The tree's filter menu: Show unused operations, Show only drift.
struct TreeFilterMenu: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        @Bindable var workspace = workspace
        let active = workspace.showUnusedOperations || workspace.showOnlyDrift
        Menu {
            Toggle("Show Unused Operations", systemImage: "circle.dashed", isOn: $workspace.showUnusedOperations)
            Toggle("Show Only Drift", systemImage: "exclamationmark.triangle", isOn: $workspace.showOnlyDrift)
            Divider()
            Button("Refresh All Specs", systemImage: "arrow.clockwise") { workspace.refreshAllCollections() }
                .disabled(workspace.collections.isEmpty)
        } label: {
            Image(systemName: active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Filter the tree: unused operations of the specs, only drift")
        .accessibilityLabel("Tree filter")
        .disabled(workspace.folderURL == nil)
    }
}

/// One row of the tree.
struct TreeRowView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.openTool) private var openTool
    let row: OutlineRow<RequestTreeItem>
    /// Folders and path groups: the path below the parent row (`a/b` for compacted folders).
    let title: String?
    let state: TreeState
    @Binding var trashing: HTTPFileDocument?
    @Binding var trashingSpec: APICollection?
    @Binding var trashingFolder: String?
    @Binding var addingURL: Bool
    @Binding var urlFolder: String

    var body: some View {
        switch row.payload {
        case .folder(let path):
            OutlineDisclosureRow(row: row, toggle: { workspace.select(.folder(path)) }) {
                FolderRowContent(path: path, title: title, state: state, trashingSpec: $trashingSpec)
            }
            .tag(SidebarItem.folder(path))
            .contextMenu { folderMenu(path) }
            .swipeActions(edge: .trailing) {
                if !path.isEmpty {
                    Button("Move to Trash", systemImage: "trash", role: .destructive) { trashingFolder = path }
                }
            }
        case .spec(let id):
            if let spec = workspace.collection(id: id) {
                // A spec of the opened folder is the node of its API: its unused operations fold under it.
                OutlineDisclosureRow(row: row, toggle: { workspace.expandedCollections.formSymmetricDifference([id]) }) {
                    HStack(spacing: 6) {
                        SpecBadge(spec: spec)
                        Spacer(minLength: 4)
                        UnusedCountButton(count: workspace.showUnusedOperations ? 0 : state.linker.unusedOperations(of: id, links: state.links).count)
                    }
                }
                .tag(SidebarItem.collection(id))
                .contextMenu { SpecMenuItems(spec: spec, trashingSpec: $trashingSpec) }
                .swipeActions(edge: .trailing) {
                    if case .file = spec.source {
                        Button("Move to Trash", systemImage: "trash", role: .destructive) { trashingSpec = spec }
                    } else {
                        Button("Remove", systemImage: "minus.circle", role: .destructive) { workspace.removeCollectionWithUndo(spec) }
                    }
                }
                .help(SpecBadge.helpText(spec))
            }
        case .file(let path):
            if let file = workspace.file(atTreePath: path) {
                OutlineDisclosureRow(row: row, toggle: { toggleFile(file) }) {
                    FileRowContent(file: file, isSelected: workspace.sidebarSelection == .file(file.url))
                }
                .tag(SidebarItem.file(file.url))
                .help("\(file.relativePath) · \(SidebarView.requestCount(file))")
                .contextMenu { fileMenu(file) }
                .swipeActions(edge: .trailing) {
                    Button("Move to Trash", systemImage: "trash", role: .destructive) { trashing = file }
                    #if os(iOS)
                    Button("Run All", systemImage: "forward.fill") { workspace.runAll(in: file) }
                        .tint(.green)
                    #endif
                }
            }
        case .request(let path, let index):
            if let file = workspace.file(atTreePath: path), let req = file.parsed.requests[safeIndex: index] {
                let link = state.links[TreeRequestKey(file: path, index: index)] ?? .none
                OutlineDisclosureRow(row: row, toggle: {}) {
                    HStack(spacing: 6) {
                        MethodBadge(method: req.method)
                        Text(req.displayName)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        DriftMark(link: link)
                    }
                    .font(.callout)
                }
                .tag(SidebarItem.request(file.url, req.index))
                .help("\(req.method) \(req.url)" + (DriftMark.help(link, workspace: workspace).map { "\n" + $0 } ?? ""))
                .contextMenu { requestMenu(req, in: file, link: link) }
                .swipeActions(edge: .trailing) {
                    Button("Delete", systemImage: "trash", role: .destructive) { workspace.deleteRequest(req.index, in: file) }
                }
            }
        case .tag(let sid, let tag):
            // A path group: a folder of path segments, or the request file of one path.
            let isFile = tag.hasSuffix(".http")
            let count = state.linker.unusedOperations(of: sid, links: state.links).filter {
                let key = OperationGroup.key(of: $0.path)
                return isFile ? key == tag : key.hasPrefix(tag + "/")
            }.count
            OutlineDisclosureRow(row: row, toggle: { workspace.toggleTag(sid, tag) }) {
                HStack(spacing: 6) {
                    Image(systemName: isFile ? "doc.text" : "folder").font(.caption).foregroundStyle(.tertiary)
                    TreePathTitle(title: title ?? tag).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(count) unused").font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                }
                .contentShape(Rectangle())
                .onTapGesture { workspace.toggleTag(sid, tag) }
            }
            .help("Operations of \(workspace.collection(id: sid)?.name ?? sid) under \(isFile ? tag : tag + "/") that no request sends yet (Add to File writes them to \(isFile ? tag : "a file there"))")
        case .operation(let sid, let oid):
            if let spec = workspace.collection(id: sid), let op = spec.document?.operation(id: oid) {
                OutlineDisclosureRow(row: row, toggle: {}) {
                    GhostOperationRow(spec: spec, operation: op)
                }
                .tag(SidebarItem.operation(sid, oid))
                .contextMenu {
                    Button("Add to File…", systemImage: "plus.square") { workspace.presentAddToFile(spec, operation: op) }
                    Button("Show Operation", systemImage: "doc.text.magnifyingglass") { workspace.select(.operation(sid, oid)) }
                }
            }
        }
    }

    private func toggleFile(_ file: HTTPFileDocument) {
        if workspace.expandedFiles.contains(file.url) { workspace.expandedFiles.remove(file.url) } else { workspace.expandedFiles.insert(file.url) }
    }

    @ViewBuilder
    private func folderMenu(_ path: String) -> some View {
        Button("New HTTP File in Folder…", systemImage: "doc.badge.plus") { workspace.presentNewFile(in: path) }
        // The folder is a collection: its environments and variables (`http-client.env.json`).
        Button("Environments & Variables…", systemImage: "curlybraces.square") {
            workspace.sidebarSelection = .folder(path)
            openTool(id: "variables")
        }
        let specs = workspace.specs(attachedTo: path)
        Divider()
        AttachSpecMenu(folder: path, addingURL: $addingURL, urlFolder: $urlFolder)
        ForEach(specs) { spec in
            Menu(spec.name) { SpecMenuItems(spec: spec, trashingSpec: $trashingSpec) }
        }
        if Platform.canReveal, let url = workspace.url(ofTreeFolder: path) {
            Divider()
            Button("Show in Finder") { Platform.reveal([url]) }
        }
        if !path.isEmpty {
            Divider()
            Button("Move Folder to Trash…", systemImage: "trash", role: .destructive) { trashingFolder = path }
        }
    }

    @ViewBuilder
    private func fileMenu(_ file: HTTPFileDocument) -> some View {
        Button("Run All Requests", systemImage: "forward.fill") { workspace.runAll(in: file) }
            .disabled(file.parsed.requests.isEmpty || workspace.isRunning)
        Button("New Request in This File…", systemImage: "plus.square") { workspace.presentNewRequest(target: .file(file.url)) }
        Divider()
        Button("New HTTP File…", systemImage: "doc.badge.plus") { workspace.presentNewFile(in: workspace.treeFolder(of: file)) }
        if Platform.canReveal {
            Button("Show in Finder") { Platform.reveal([file.url]) }
        }
        Divider()
        Button("Move to Trash…", systemImage: "trash", role: .destructive) { trashing = file }
    }

    @ViewBuilder
    private func requestMenu(_ req: HTTPRequestDefinition, in file: HTTPFileDocument, link: SpecLink) -> some View {
        Button("Run", systemImage: "play.fill") { workspace.run(req, in: file) }.disabled(workspace.isRunning)
        Button("Add Request Below…", systemImage: "plus.square") {
            workspace.presentNewRequest(target: .file(file.url), insertAfter: req.index)
        }
        Button("Duplicate", systemImage: "plus.square.on.square") { workspace.duplicateRequest(req.index, in: file) }
        let others = workspace.files.filter { $0.url != file.url && !workspace.isScratch($0) }
        if !others.isEmpty {
            Menu("Move to") {
                ForEach(others, id: \.url) { target in
                    Button(target.relativePath) { workspace.moveRequest(req.index, from: file, to: target) }
                }
            }
        }
        switch link {
        case .undocumented(let sid):
            if let spec = workspace.collection(id: sid), case .file = spec.source {
                Divider()
                Button("Add Operation to \(spec.name)…", systemImage: "text.badge.plus") { workspace.presentAddOperation(to: spec, from: req) }
            }
        case .removed(let sid, let op):
            Divider()
            Button("Stop Flagging \(op)", systemImage: "checkmark") { workspace.forgetRemovedOperation(op, specID: sid) }
        default:
            EmptyView()
        }
        Divider()
        Button("Delete Request", systemImage: "trash", role: .destructive) { workspace.deleteRequest(req.index, in: file) }
    }
}

/// The title of a folder or path-group row, `graph/device-categories` for a compacted chain. Short
/// of room, the leading segments give way first (`gr…/device-categories`) and the last segment,
/// the node the row opens, is cut at its start, never at its end.
struct TreePathTitle: View {
    let title: String

    var body: some View {
        content.layoutPriority(1)
    }

    @ViewBuilder private var content: some View {
        let slash = title.lastIndex(of: "/")
        let head = slash.map { String(title[...$0]) } ?? ""
        let last = slash.map { String(title[title.index(after: $0)...]) } ?? title
        if head.isEmpty {
            Text(last).lineLimit(1).truncationMode(.head)
        } else {
            PathTitleLayout {
                Text(head).lineLimit(1).truncationMode(.middle).clipped()
                Text(last).lineLimit(1).truncationMode(.head)
            }
        }
    }
}

/// The leading segments and the last one side by side: the last gets its whole width first (cut at
/// its start only when it alone is too wide); the leading ones get what is left, and are left out
/// when that is too little for more than an ellipsis.
private struct PathTitleLayout: Layout {
    static let minHead: CGFloat = 28

    private func widths(_ subviews: Subviews, _ width: CGFloat?) -> (head: CGFloat, last: CGFloat) {
        let head = subviews[0].sizeThatFits(.unspecified).width
        let last = subviews[1].sizeThatFits(.unspecified).width
        guard let width, width < head + last else { return (head, last) }
        let lastWidth = min(last, width)
        let rest = width - lastWidth
        return (rest >= Self.minHead ? rest : 0, rest >= Self.minHead ? lastWidth : width)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = widths(subviews, proposal.width)
        let height = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        return CGSize(width: w.head + w.last, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let w = widths(subviews, bounds.width)
        let head = ProposedViewSize(width: w.head, height: bounds.height)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: head)
        // A cut title is narrower than the width it was given: the last segment follows it directly.
        let used = w.head > 0 ? min(w.head, subviews[0].sizeThatFits(head).width) : 0
        subviews[1].place(at: CGPoint(x: bounds.minX + used, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: w.last, height: bounds.height))
    }
}

/// Folder row: icon, name, request count; under it the badge of each spec attached to it.
private struct FolderRowContent: View {
    @Environment(Workspace.self) private var workspace
    let path: String
    var title: String?
    let state: TreeState
    @Binding var trashingSpec: APICollection?

    var body: some View {
        let specs = workspace.specs(attachedTo: path)
        let counts = RequestTree.counts(folder: path, files: state.files, linker: state.linker, links: state.links)
        let isScratch = path == CollectionsConfig.directoryName
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: isScratch ? "tray" : "folder")
                    .foregroundStyle(RowTint())
                TreePathTitle(title: isScratch ? "Scratch" : title ?? TreeFolder.name(path)).fontWeight(.medium)
                Spacer(minLength: 4)
                Text("\(counts.requests)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary).fixedSize()
            }
            ForEach(specs) { spec in
                HStack(spacing: 6) {
                    SpecBadge(spec: spec)
                        .contextMenu { SpecMenuItems(spec: spec, trashingSpec: $trashingSpec) }
                        .help(SpecBadge.helpText(spec))
                    Spacer(minLength: 4)
                    UnusedCountButton(count: workspace.showUnusedOperations ? 0 : state.linker.unusedOperations(of: spec.id, links: state.links).count)
                }
                .padding(.leading, 20)
            }
        }
        .padding(.vertical, specs.isEmpty ? 0 : 2)
    }
}

/// "12 unused": the operations of the spec no request sends; a click shows them in the tree.
private struct UnusedCountButton: View {
    @Environment(Workspace.self) private var workspace
    let count: Int

    var body: some View {
        if count > 0 {
            Button("\(count) unused") { workspace.showUnusedOperations = true }
                .buttonStyle(.plain)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .help("\(count) operations of the spec have no request yet. Click to show them (tree filter ▸ Show Unused Operations).")
        }
    }
}

/// "Kettle Fleet API 3.1 2m ↻" (Figma "Spec badge": fresh, refreshing, failed).
struct SpecBadge: View {
    @Environment(Workspace.self) private var workspace
    let spec: APICollection

    var body: some View {
        let failed = spec.error != nil || spec.refreshError != nil
        let color: Color = failed ? .red : .accentColor
        HStack(spacing: 4) {
            Image(systemName: failed ? "exclamationmark.triangle" : "doc.text")
                .font(.system(size: 10))
            Text(title)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            if let v = spec.document?.openAPIVersion {
                // The version is the first thing to go in a narrow sidebar; it is in the help too.
                ViewThatFits { Text(v.split(separator: ".").prefix(2).joined(separator: ".")).foregroundStyle(RowTint(color: color, opacity: 0.65)); EmptyView() }
            }
            if let date = spec.loadedAt {
                Text(Self.age(date)).foregroundStyle(RowTint(color: color, opacity: 0.65)).monospacedDigit()
            }
            if spec.isLoading {
                ProgressView().controlSize(.mini).frame(width: 12, height: 12)
            } else {
                Button {
                    workspace.refreshCollection(spec)
                } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 9, weight: .semibold))
                }
                .buttonStyle(.plain)
                .help(spec.source.isRemote ? "Refresh: download the spec again (conditional GET)" : "Refresh: read the spec file again")
                .accessibilityLabel("Refresh \(spec.name)")
            }
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(RowTint(color: color))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(RowTint(color: color, opacity: 0.13), in: .rect(cornerRadius: 5))
        .fixedSize(horizontal: false, vertical: true)
    }

    private var title: String {
        if spec.error != nil { return "\(spec.fileName) · failed to load" }
        guard spec.document != nil else { return "\(spec.fileName) · loading…" }
        return workspace.duplicateOriginal(of: spec) == nil ? spec.name : "\(spec.name) · duplicate"
    }

    static func age(_ date: Date, now: Date = Date()) -> String {
        let s = max(0, Int(now.timeIntervalSince(date)))
        if s < 60 { return "now" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86_400 { return "\(s / 3600)h" }
        return "\(s / 86_400)d"
    }

    static func helpText(_ spec: APICollection) -> String {
        var parts = [spec.document.map { "\($0.title) \($0.version) · OpenAPI \($0.openAPIVersion)" } ?? spec.error ?? spec.id, spec.id]
        if let fetched = spec.fetchedAt { parts.append("Updated " + fetched.formatted(.relative(presentation: .named))) }
        if let change = spec.lastChange { parts.append(change) }
        if let error = spec.refreshError { parts.append(error) }
        if let warnings = spec.document?.warnings, !warnings.isEmpty { parts.append("\(warnings.count) warnings") }
        return parts.joined(separator: "\n")
    }
}

extension APICollection.Source {
    var isRemote: Bool { if case .remote = self { true } else { false } }
}

/// The actions of a spec: Refresh, Add Operation, Attach to Folder, Show in Finder, remove.
private struct SpecMenuItems: View {
    @Environment(Workspace.self) private var workspace
    let spec: APICollection
    @Binding var trashingSpec: APICollection?

    var body: some View {
        if let original = workspace.duplicateOriginal(of: spec) {
            Text("Same content as \(original.fileName)")
            if case .file = spec.source {
                Button("Move Duplicate to Trash…", systemImage: "trash", role: .destructive) { trashingSpec = spec }
            } else {
                Button("Remove Duplicate", systemImage: "minus.circle", role: .destructive) { workspace.removeCollectionWithUndo(spec) }
            }
            Divider()
        }
        if let doc = spec.document, !doc.warnings.isEmpty {
            Text("\(doc.warnings.count) warnings")
            ForEach(doc.warnings.prefix(8), id: \.self) { Text($0) }
            Divider()
        }
        Button("Refresh", systemImage: "arrow.clockwise") { workspace.refreshCollection(spec) }
        if case .file = spec.source, spec.document != nil {
            Button("Add Operation to Spec…", systemImage: "text.badge.plus") { workspace.presentAddOperation(to: spec) }
        }
        Button("Auth & Server…", systemImage: "key") { workspace.showSpecSettings(spec) }
            .disabled(spec.document?.operations.isEmpty != false)
        Menu("Attach to Folder") {
            ForEach(workspace.treeFolders.filter { $0 != CollectionsConfig.directoryName }, id: \.self) { folder in
                Button {
                    workspace.attachSpec(spec, to: folder)
                } label: {
                    if workspace.specFolder(spec) == folder {
                        Label(FolderLabel.text(folder), systemImage: "checkmark")
                    } else {
                        Text(FolderLabel.text(folder))
                    }
                }
            }
        }
        if case .file(let url) = spec.source, Platform.canReveal {
            Button("Show in Finder") { Platform.reveal([url]) }
        }
        Divider()
        if spec.isExplicit {
            Button("Detach Spec", systemImage: "minus.circle", role: .destructive) { workspace.removeCollectionWithUndo(spec) }
        } else {
            Button("Hide Spec", systemImage: "eye.slash") { workspace.removeCollectionWithUndo(spec) }
        }
        if case .file = spec.source {
            Button("Move Spec File to Trash…", systemImage: "trash", role: .destructive) { trashingSpec = spec }
        }
    }
}

/// "Attach OpenAPI" for a folder: a spec file, a URL, Find OpenAPI…
struct AttachSpecMenu: View {
    @Environment(Workspace.self) private var workspace
    let folder: String
    @Binding var addingURL: Bool
    @Binding var urlFolder: String

    var body: some View {
        Menu("Attach OpenAPI", systemImage: "doc.badge.gearshape") {
            Button("Spec File…") { workspace.addSpecFile(attachTo: folder) }
            Button("From URL…") { urlFolder = folder; addingURL = true }
            Button("Find OpenAPI…", systemImage: "magnifyingglass") { workspace.presentFindOpenAPI(attachTo: folder) }
        }
    }
}

/// Drift on a request row: ⚠ its operation was removed from the spec; a question
/// mark (undocumented) when the spec has no such operation.
private struct DriftMark: View {
    let link: SpecLink

    var body: some View {
        switch link {
        case .removed:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(RowTint(color: .orange))
                .font(.caption)
                .accessibilityLabel("Operation removed from the spec")
        case .undocumented:
            // An icon, not a word: the name keeps the room (the row's tooltip says which spec).
            Image(systemName: "questionmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Undocumented")
        default:
            EmptyView()
        }
    }

    @MainActor
    static func help(_ link: SpecLink, workspace: Workspace) -> String? {
        switch link {
        case .removed(let sid, let op): "\(op) was removed from \(workspace.collection(id: sid)?.name ?? sid)"
        case .undocumented(let sid): "Not described in \(workspace.collection(id: sid)?.name ?? sid)"
        case .linked(let sid, let op): "\(op) in \(workspace.collection(id: sid)?.name ?? sid)"
        case .none: nil
        }
    }
}

/// An unused operation: greyed method and path; on hover "Add to file…".
private struct GhostOperationRow: View {
    @Environment(Workspace.self) private var workspace
    /// Selected (accent background): the row's selected foreground, not the greyed colours.
    @Environment(\.backgroundProminence) private var prominence
    let spec: APICollection
    let operation: OpenAPIOperation
    @State private var hovering = false

    var body: some View {
        let selected = prominence == .increased
        HStack(spacing: 6) {
            // Greyed but readable: the path in `.secondary` (≈ 5.9:1 dark, 3.3–3.9:1 light), not
            // `.tertiary` (≈ 1.7–2.5:1); the method keeps its colour (it faded to ≈ 1.9:1 in light).
            MethodBadge(method: operation.method)
            Text(operation.path)
                .font(.system(size: 12, design: .monospaced))
                .strikethrough(operation.deprecated)
                .foregroundStyle(selected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if hovering {
                Button {
                    workspace.presentAddToFile(spec, operation: operation)
                } label: {
                    Label("Add to file…", systemImage: "plus")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(RowTint(opacity: 0.15), in: .rect(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .foregroundStyle(RowTint())
                .help("Add this operation as a request to an .http file (with a preview first)")
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help([operation.summary, operation.deprecated ? "Deprecated" : nil, "No request sends it yet"].compactMap { $0 }.joined(separator: " · "))
    }
}

/// One outline row: indentation, its own disclosure chevron (a button) and the content.
struct OutlineDisclosureRow<Payload, Content: View>: View {
    let row: OutlineRow<Payload>
    let toggle: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 4) {
            if row.depth > 0 {
                Color.clear.frame(width: CGFloat(row.depth) * 14, height: 1)
            }
            if row.isExpandable {
                Button(action: toggle) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(row.isExpanded ? 90 : 0))
                        .frame(width: 14, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(row.isExpanded ? "Collapse" : "Expand")
            } else {
                // Leaves (requests, operations): only the indent, no hidden button per row.
                Color.clear.frame(width: 14, height: 18)
            }
            content
                .scrollerSafeTrailing()
        }
    }
}

/// Method badge + path; deprecated operations are struck through.
struct OperationRow: View {
    let operation: OpenAPIOperation
    var showSummary = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            MethodBadge(method: operation.method)
            VStack(alignment: .leading, spacing: 1) {
                Text(operation.path)
                    .font(.system(size: 12, design: .monospaced))
                    .strikethrough(operation.deprecated)
                    .foregroundStyle(operation.deprecated ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if showSummary, let summary = operation.summary {
                    Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .help([operation.summary, operation.deprecated ? "Deprecated" : nil].compactMap { $0 }.joined(separator: " · "))
    }
}

/// Search results across all collections (Figma "Search operations").
private struct OperationSearchSection: View {
    @Environment(Workspace.self) private var workspace
    let query: String

    var body: some View {
        let results = OperationSearch.search(query, in: workspace.searchItems)
        let collectionCount = Set(results.map(\.item.collectionID)).count
        Section {
            ForEach(results) { r in
                VStack(alignment: .leading, spacing: 2) {
                    OperationRow(operation: r.item.operation, showSummary: true)
                    Text(([r.item.collectionName] + r.matchedFields).joined(separator: " · "))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 42)
                        .lineLimit(1)
                }
                .padding(.vertical, 1)
                .tag(SidebarItem.operation(r.item.collectionID, r.item.operation.id))
            }
            if results.isEmpty {
                Text("No operations match. Try a path (/orders), a method (post orders), tag:name or method:get.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                Text("Operations")
                Spacer()
                Text(collectionCount > 1 ? "\(results.count) · \(collectionCount) APIs" : "\(results.count)")
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
    }
}

/// A file row: `{ }`, path, request count. On hover (pointer) or when selected, a real Run All
/// button takes the count's place (same width, nothing shifts); clicking it runs the file without
/// changing the selection or expanding the row.
struct FileRowContent: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.backgroundProminence) private var prominence
    let file: HTTPFileDocument
    let isSelected: Bool
    @State private var hovering = false

    var body: some View {
        let emphasized = prominence == .increased
        let showsRun = (hovering || isSelected) && !file.parsed.requests.isEmpty && !workspace.isRunning
        HStack(spacing: 6) {
            Text("{ }")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(RowTint())
            // The folder row above it says where it is (the help shows the whole path).
            Text(file.name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if file.isDirty { Circle().fill(emphasized ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)).frame(width: 6, height: 6) }
            ZStack(alignment: .trailing) {
                Text(SidebarView.requestCount(file))
                    .font(.caption)
                    .foregroundStyle(emphasized ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                    .opacity(showsRun ? 0 : 1)
                if showsRun {
                    Button {
                        workspace.runAll(in: file)
                    } label: {
                        Image(systemName: "forward.fill")
                            .font(.caption.weight(.semibold))
                            .frame(width: 26, height: 18)
                            .contentShape(.rect)
                    }
                    .buttonStyle(RowActionButtonStyle())
                    .help("Run all requests (⇧⌘↩)")
                    .accessibilityLabel("Run all requests in \(file.name)")
                    #if os(macOS)
                    .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
                    #endif
                }
            }
        }
        .onHover { hovering = $0 }
    }
}

/// The colour of a sidebar row's accent (spec badge, folder icon, method, status, drift mark):
/// the colour itself, or on a selected row (accent background, `backgroundProminence` increased:
/// Mac, iPad sidebar) the selection's white foreground, so nothing is blue on blue. Faint fills
/// (opacity below 0.5) become a light white wash; text stays at least 80 % white.
struct RowTint: ShapeStyle {
    var color: Color = .accentColor
    var opacity: Double = 1

    func resolve(in environment: EnvironmentValues) -> Color {
        guard environment.backgroundProminence == .increased else { return color.opacity(opacity) }
        return .white.opacity(opacity < 0.5 ? 0.22 : max(opacity, 0.8))
    }
}

/// A small borderless row button with a pressed state.
struct RowActionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .background(.primary.opacity(configuration.isPressed ? 0.22 : 0.1), in: .rect(cornerRadius: 5))
    }
}

/// The width of the Mac's vertical scroller for the current "Show scroll bars" setting (legacy
/// ~15 pt, overlay ~11 pt), kept up to date when the setting changes.
@Observable
@MainActor
final class ScrollerMetrics {
    static let shared = ScrollerMetrics()
    private(set) var width: CGFloat = 0
    @ObservationIgnored private var observer: NSObjectProtocol?

    private init() {
        #if os(macOS)
        update()
        observer = NotificationCenter.default.addObserver(forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ScrollerMetrics.shared.update() }
        }
        #endif
    }

    private func update() {
        #if os(macOS)
        width = NSScroller.scrollerWidth(for: .regular, scrollerStyle: NSScroller.preferredScrollerStyle)
        #endif
    }
}

extension View {
    /// Mac sidebar: trailing room for the vertical scroller, so header buttons ("+") and counts
    /// are never drawn under it (1.0 (3): "+" half hidden with "Show scroll bars: Always").
    func scrollerSafeTrailing() -> some View {
        #if os(macOS)
        padding(.trailing, ScrollerMetrics.shared.width)
        #else
        self
        #endif
    }
}

// Figma (iPad): sidebar rows are 36 pt tall with 1 pt between them. iPadOS sidebar lists default
// to 44 pt rows with extra vertical insets; the Mac sidebar is already compact.
extension View {
    func compactSidebarRows() -> some View {
        #if os(iOS)
        environment(\.defaultMinListRowHeight, 36)
        #else
        self
        #endif
    }

    func compactSidebarRow() -> some View {
        #if os(iOS)
        listRowInsets(.vertical, 0.5)
        #else
        self
        #endif
    }
}

/// The "+" of the HTTP Files header (and of the iPad sidebar's bottom bar): your own requests,
/// outside the collections.
struct HTTPFilesAddMenu: View {
    @Environment(Workspace.self) private var workspace
    @Binding var addingURL: Bool
    @Binding var urlFolder: String

    var body: some View {
        Menu {
            HTTPFilesAddMenuItems()
            Divider()
            // The spec of the selected folder (optional): completion, checks, docs, unused operations.
            AttachSpecMenu(folder: workspace.targetFolder == CollectionsConfig.directoryName ? "" : workspace.targetFolder,
                           addingURL: $addingURL, urlFolder: $urlFolder)
            Button("New API…", systemImage: "sparkles") { workspace.presentNewAPI() }
            if !workspace.hiddenCollectionPaths.isEmpty {
                Button("Show Hidden Specs (\(workspace.hiddenCollectionPaths.count))") { workspace.showHiddenCollections() }
            }
        } label: {
            Image(systemName: "plus")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("New request, file, folder or API; attach an OpenAPI spec to a folder")
        .accessibilityLabel("Add to Requests")
        .disabled(workspace.folderURL == nil)
    }
}

struct HTTPFilesAddMenuItems: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        Button("New Request…", systemImage: "plus.square") { workspace.presentNewRequest() }
        Button("New HTTP File…", systemImage: "doc.badge.plus") { workspace.presentNewFile() }
        Button("New Folder…", systemImage: "folder.badge.plus") { workspace.startSheet = .newFolder(NewFolderModel(workspace: workspace)) }
        Divider()
        Button("Paste cURL / Import…", systemImage: "doc.on.clipboard") { workspace.showImportFromClipboard() }
    }
}

#if DEBUG && os(macOS)
/// Debug builds: the tree's rows rendered on their own (the window snapshot does not draw the
/// sidebar's glass), light and dark side by side, for documentation screenshots.
@MainActor
enum TreeSnapshot {
    static func write(_ workspace: Workspace, to path: String) -> Bool {
        let state = workspace.treeState
        let options = RequestTreeOptions(showUnused: workspace.showUnusedOperations)
        let nodes = RequestTree.build(files: state.files, linker: state.linker, links: state.links, options: options)
        let titles = RequestTree.titles(nodes)
        let rows = RequestTree.rows(nodes, options: options) { item in
            switch item {
            case .folder(let path): workspace.expandedFolders.contains(path)
            case .file(let path): workspace.file(atTreePath: path).map { workspace.expandedFiles.contains($0.url) } ?? false
            case .tag(let sid, let tag): workspace.expandedTags.contains(Workspace.tagKey(sid, tag))
            case .spec(let id): workspace.expandedCollections.contains(id)
            default: false
            }
        }
        // `-TeapotRowShotFolder`: only that folder's rows.
        var shown = rows
        if let folder = UserDefaults.standard.string(forKey: "TeapotRowShotFolder"),
           let start = rows.firstIndex(where: { $0.payload == .folder(folder) }) {
            let end = rows[(start + 1)...].firstIndex { $0.depth <= rows[start].depth } ?? rows.endIndex
            shown = Array(rows[start..<end])
        }
        // `-TeapotRowShotWidth`: a narrower column (truncation of long titles).
        let width = UserDefaults.standard.double(forKey: "TeapotRowShotWidth") > 0 ? UserDefaults.standard.double(forKey: "TeapotRowShotWidth") : 380
        func column(_ scheme: ColorScheme) -> some View {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(shown) { row in
                    Group {
                        // Swipe actions do not render outside a list: folders, files and requests drawn here.
                        switch row.payload {
                        case .folder(let path):
                            OutlineDisclosureRow(row: row, toggle: {}) {
                                FolderRowContent(path: path, title: titles[row.id], state: state, trashingSpec: .constant(nil))
                            }
                        case .file(let path):
                            if let file = workspace.file(atTreePath: path) {
                                OutlineDisclosureRow(row: row, toggle: {}) { FileRowContent(file: file, isSelected: false) }
                            }
                        case .request(let path, let index):
                            if let req = workspace.file(atTreePath: path)?.parsed.requests[safeIndex: index] {
                                OutlineDisclosureRow(row: row, toggle: {}) {
                                    HStack(spacing: 6) { MethodBadge(method: req.method); Text(req.displayName).lineLimit(1); Spacer(minLength: 4) }
                                        .font(.callout)
                                }
                            }
                        default:
                            TreeRowView(row: row, title: titles[row.id], state: state, trashing: .constant(nil), trashingSpec: .constant(nil), trashingFolder: .constant(nil),
                                        addingURL: .constant(false), urlFolder: .constant(""))
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.vertical, 10).frame(width: width)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, scheme)
        }
        let renderer = ImageRenderer(content: HStack(spacing: 0) { column(.light); column(.dark) }.environment(workspace))
        renderer.scale = 2
        guard let cg = renderer.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: URL(fileURLWithPath: path))) != nil
    }
}
#endif

/// „Move Folder to Trash?” (kept out of the sidebar body so it type-checks quickly).
private struct TrashFolderDialog: ViewModifier {
    @Environment(Workspace.self) private var workspace
    @Binding var path: String?

    func body(content: Content) -> some View {
        content.confirmationDialog("Move \(path.map(TreeFolder.name) ?? "") to the Trash?",
                                   isPresented: Binding(get: { path != nil }, set: { if !$0 { path = nil } }), presenting: path) { p in
            Button("Move to Trash", role: .destructive) { workspace.moveFolderToTrash(p) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The folder with all its .http files and specs. Undo is offered right after.")
        }
    }
}
