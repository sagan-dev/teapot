import SwiftUI
import TeapotCore

struct SidebarView: View {
    @Environment(Workspace.self) private var workspace
    @State private var filter = UserDefaults.standard.string(forKey: "TeapotSearch") ?? ""
    @State private var addingURL = false
    @State private var specURL = ""
    @FocusState private var specURLFocused: Bool
    /// Move to Trash… waits for this confirmation.
    @State private var trashing: HTTPFileDocument?

    var body: some View {
        @Bindable var workspace = workspace
        List(selection: Binding(get: { workspace.sidebarSelection }, set: { workspace.select($0) })) {
            if workspace.folderURL != nil {
                if !filter.isEmpty, !workspace.collections.isEmpty {
                    OperationSearchSection(query: filter)
                } else {
                    collectionsSection
                }

                Section(isExpanded: workspace.isSectionExpanded("files")) {
                    ForEach(fileRows) { row in
                        fileRowView(row).compactSidebarRow()
                    }
                    if workspace.files.isEmpty {
                        Text("No .http files in this folder")
                            .foregroundStyle(.secondary)
                            .font(.callout)
                    }
                } header: {
                    HStack {
                        Text("HTTP Files")
                        Spacer()
                        Text("\(workspace.files.count)").monospacedDigit()
                        HTTPFilesAddMenu()
                    }
                    .scrollerSafeTrailing()
                }

                if !workspace.history.isEmpty {
                    Section("History", isExpanded: workspace.isSectionExpanded("history")) {
                        ForEach(workspace.history) { entry in
                            HStack(spacing: 6) {
                                MethodBadge(method: entry.method)
                                Text(entry.title).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 4)
                                Text(entry.status.map(String.init) ?? "ERR")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(entry.status.map { Theme.statusColor($0) } ?? .red)
                            }
                            .font(.callout)
                            .scrollerSafeTrailing()
                            // Its own selection value: the same request is also a row of HTTP Files.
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
            TemplatesSection()
        }
        .listStyle(.sidebar)
        .compactSidebarRows()
        // Dropping a Postman collection / environment JSON or a HAR recording opens the import sheet.
        // Dropping a file: detected like a paste (Postman, HAR, cURL text, OpenAPI, .http text);
        // an OpenAPI / Swagger file is added as a collection right away.
        .dropDestination(for: URL.self) { urls, _ in
            guard let folder = workspace.folderURL, let url = urls.first, url.isFileURL else { return false }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { return false }
            if case .openAPI = ImportDetector.detect(data: data).kind {
                workspace.addSpecFile(url, folderURL: folder)
            } else {
                workspace.showImport(data: data, fileName: url.lastPathComponent)
            }
            return true
        }
        .searchable(text: $filter, placement: .sidebar, prompt: workspace.collections.isEmpty ? "Filter requests" : "Search operations and requests")
        .sheet(isPresented: $addingURL) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Add OpenAPI from URL").font(.headline)
                Text("The spec is downloaded when the folder opens; the URL is stored in .teapot/collections.json.")
                    .font(.callout).foregroundStyle(.secondary)
                TextField("https://api.example.com/openapi.json", text: $specURL)
                    .textFieldStyle(.roundedBorder)
                    .codeInput(ascii: true)
                    .keyboardTypeURL()
                    .focused($specURLFocused)
                    .onSubmit {
                        guard !specURL.isEmpty else { return }
                        workspace.addSpecURL(specURL)
                        addingURL = false
                        specURL = ""
                    }
                    .onMac { $0.frame(width: 420) }
                HStack {
                    Spacer()
                    Button("Cancel") { addingURL = false }.keyboardShortcut(.cancelAction)
                    Button("Add") {
                        workspace.addSpecURL(specURL)
                        addingURL = false
                        specURL = ""
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(specURL.isEmpty)
                }
            }
            .padding(20)
            .initialFocus($specURLFocused, true)
        }
        .confirmationDialog("Move \(trashing?.name ?? "") to the Trash?",
                            isPresented: Binding(get: { trashing != nil }, set: { if !$0 { trashing = nil } }), presenting: trashing) { file in
            Button("Move to Trash", role: .destructive) { workspace.moveFileToTrash(file) }
            Button("Cancel", role: .cancel) {}
        } message: { file in
            Text("\(SidebarView.requestCount(file)) in \(file.relativePath). Undo is offered right after.")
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
                    HTTPFilesAddMenu().font(.body)
                    #endif
                    Button {
                        workspace.reload()
                    } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help("Reload files and environments")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.bar)
            }
        }
    }

    // MARK: Collections

    @ViewBuilder
    private var collectionsSection: some View {
        Section(isExpanded: workspace.isSectionExpanded("collections")) {
            ForEach(collectionRows) { row in
                CollectionOutlineRow(row: row).compactSidebarRow()
            }
            if workspace.collections.isEmpty {
                Text("No OpenAPI specs. Name a file *.openapi.yaml or add one with +.")
                    .foregroundStyle(.secondary)
                    .font(.callout)
            }
            let hidden = workspace.hiddenCollectionPaths
            if !hidden.isEmpty {
                Button {
                    workspace.showHiddenCollections()
                } label: {
                    Label(hidden.count == 1 ? "1 spec removed from the sidebar – Show" : "\(hidden.count) specs removed from the sidebar – Show",
                          systemImage: "eye.slash")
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
                Text("Collections")
                Spacer()
                Menu {
                    Button("New API…", systemImage: "sparkles") { workspace.presentNewAPI() }
                    Button("Find OpenAPI…", systemImage: "magnifyingglass") { workspace.presentFindOpenAPI() }
                    Divider()
                    Button("Add Spec File…") { workspace.addSpecFile() }
                    Button("Add from URL…") { addingURL = true }
                    Divider()
                    Button("Show Removed Specs (\(workspace.hiddenCollectionPaths.count))") { workspace.showHiddenCollections() }
                        .disabled(workspace.hiddenCollectionPaths.isEmpty)
                    Button("Refresh All Collections") { workspace.refreshAllCollections() }
                } label: {
                    Image(systemName: "plus")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Add an OpenAPI collection")
            }
            .scrollerSafeTrailing()
        }
    }

    private func matches(_ req: HTTPRequestDefinition) -> Bool {
        guard !filter.isEmpty else { return true }
        return req.displayName.localizedCaseInsensitiveContains(filter)
            || req.url.localizedCaseInsensitiveContains(filter)
            || req.method.localizedCaseInsensitiveContains(filter)
    }

    // MARK: Files outline

    /// Files → requests as flat rows with unique ids (see `Outline`).
    private var fileRows: [OutlineRow<FileOutlinePayload>] {
        let nodes: [OutlineNode<FileOutlinePayload>] = workspace.files.compactMap { file in
            let requests = file.parsed.requests.filter(matches)
            guard filter.isEmpty || !requests.isEmpty || file.name.localizedCaseInsensitiveContains(filter) else { return nil }
            let path = file.url.path
            return OutlineNode(id: .file(path), payload: .file(file), children: requests.map {
                OutlineNode(id: .request(path, index: $0.index), payload: .request(file, $0))
            })
        }
        return Outline.flatten(nodes) { id in
            guard !filter.isEmpty || id.raw.hasPrefix("file:") else { return true }
            return !filter.isEmpty || workspace.files.contains { SidebarRowID.file($0.url.path) == id && workspace.expandedFiles.contains($0.url) }
        }
    }

    @ViewBuilder
    private func fileRowView(_ row: OutlineRow<FileOutlinePayload>) -> some View {
        switch row.payload {
        case .file(let file):
            OutlineDisclosureRow(row: row, toggle: { toggleFile(file) }) {
                FileRowContent(file: file, isSelected: workspace.sidebarSelection == .file(file.url))
            }
            .tag(SidebarItem.file(file.url))
            .help("\(file.relativePath) · \(Self.requestCount(file))")
            .contextMenu {
                Button("Run All Requests", systemImage: "forward.fill") { workspace.runAll(in: file) }
                    .disabled(file.parsed.requests.isEmpty || workspace.isRunning)
                Button("New Request in This File…", systemImage: "plus.square") { workspace.presentNewRequest(target: .file(file.url)) }
                Divider()
                Button("New HTTP File…", systemImage: "doc.badge.plus") { workspace.presentNewFile() }
                if Platform.canReveal {
                    Button("Show in Finder") { Platform.reveal([file.url]) }
                }
                Divider()
                Button("Move to Trash…", systemImage: "trash", role: .destructive) { trashing = file }
            }
            .swipeActions(edge: .trailing) {
                Button("Move to Trash", systemImage: "trash", role: .destructive) { trashing = file }
                #if os(iOS)
                Button("Run All", systemImage: "forward.fill") { workspace.runAll(in: file) }
                    .tint(.green)
                #endif
            }
        case .request(let file, let req):
            OutlineDisclosureRow(row: row, toggle: {}) {
                HStack(spacing: 6) {
                    MethodBadge(method: req.method)
                    Text(req.displayName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.callout)
            }
            .tag(SidebarItem.request(file.url, req.index))
            .help("\(req.method) \(req.url)")
            .contextMenu {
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
                Divider()
                Button("Delete Request", systemImage: "trash", role: .destructive) { workspace.deleteRequest(req.index, in: file) }
            }
            .swipeActions(edge: .trailing) {
                Button("Delete", systemImage: "trash", role: .destructive) { workspace.deleteRequest(req.index, in: file) }
            }
        }
    }

    static func requestCount(_ file: HTTPFileDocument) -> String {
        file.parsed.requests.count == 1 ? "1 request" : "\(file.parsed.requests.count) requests"
    }

    private func toggleFile(_ file: HTTPFileDocument) {
        if workspace.expandedFiles.contains(file.url) { workspace.expandedFiles.remove(file.url) } else { workspace.expandedFiles.insert(file.url) }
    }

    // MARK: Collections outline

    private var collectionRows: [OutlineRow<CollectionOutlinePayload>] {
        let nodes: [OutlineNode<CollectionOutlinePayload>] = workspace.collections.map { c in
            var children: [OutlineNode<CollectionOutlinePayload>] = []
            if let error = c.error {
                children = [OutlineNode(id: .note(c.id, "error"), payload: .note(c, error, isError: true))]
            } else if let doc = c.document {
                children = doc.operationsByTag.map { group in
                    OutlineNode(id: .tag(c.id, group.tag), payload: .tag(c, group.tag, group.operations.count), children: group.operations.map {
                        OutlineNode(id: .operation(c.id, $0.id), payload: .operation(c, $0))
                    })
                }
            } else {
                children = [OutlineNode(id: .note(c.id, "loading"), payload: .note(c, "Loading…", isError: false))]
            }
            return OutlineNode(id: .collection(c.id), payload: .collection(c), children: children, isExpandable: true)
        }
        return Outline.flatten(nodes) { id in
            if id.raw.hasPrefix("collection:") { return workspace.expandedCollections.contains(String(id.raw.dropFirst("collection:".count))) }
            if id.raw.hasPrefix("tag:") {
                return workspace.collections.contains { c in
                    (c.document?.operationsByTag ?? []).contains { SidebarRowID.tag(c.id, $0.tag) == id && workspace.expandedTags.contains(Workspace.tagKey(c.id, $0.tag)) }
                }
            }
            return false
        }
    }
}

/// Rows of the HTTP Files outline.
enum FileOutlinePayload {
    case file(HTTPFileDocument)
    case request(HTTPFileDocument, HTTPRequestDefinition)
}

/// Rows of the Collections outline.
enum CollectionOutlinePayload {
    case collection(APICollection)
    case tag(APICollection, String, Int)
    case operation(APICollection, OpenAPIOperation)
    case note(APICollection, String, isError: Bool)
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

/// A row of the Collections outline: a collection, a tag, an operation or a note.
private struct CollectionOutlineRow: View {
    @Environment(Workspace.self) private var workspace
    let row: OutlineRow<CollectionOutlinePayload>
    @State private var confirmTrash = false

    /// URL / listed collection: Remove Collection; a discovered spec file: Hide from Sidebar and
    /// Move Spec File to Trash…. Only real deletions are red.
    @ViewBuilder
    private func removalButtons(_ collection: APICollection) -> some View {
        if collection.isExplicit {
            Button("Remove Collection", systemImage: "minus.circle", role: .destructive) { workspace.removeCollectionWithUndo(collection) }
        } else {
            Button("Hide from Sidebar", systemImage: "eye.slash") { workspace.removeCollectionWithUndo(collection) }
        }
        if case .file = collection.source {
            Button("Move Spec File to Trash…", systemImage: "trash", role: .destructive) { confirmTrash = true }
        }
    }

    private func helpText(_ collection: APICollection) -> String {
        var parts = [collection.document.map { "\($0.title) \($0.version) · OpenAPI \($0.openAPIVersion)" } ?? collection.error ?? collection.id]
        if let fetched = collection.fetchedAt {
            parts.append("Updated " + fetched.formatted(.relative(presentation: .named)))
        }
        if let change = collection.lastChange { parts.append(change) }
        if let error = collection.refreshError { parts.append(error) }
        return parts.joined(separator: "\n")
    }

    var body: some View {
        switch row.payload {
        case .collection(let collection):
            OutlineDisclosureRow(row: row, toggle: { toggle(collection) }) {
                collectionLabel(collection)
            }
            .tag(SidebarItem.collection(collection.id))
        case .tag(let collection, let tag, let count):
            OutlineDisclosureRow(row: row, toggle: { workspace.toggleTag(collection.id, tag) }) {
                HStack {
                    Text(tag).lineLimit(1)
                    Spacer()
                    Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
                .onTapGesture { workspace.toggleTag(collection.id, tag) }
            }
        case .operation(let collection, let op):
            OutlineDisclosureRow(row: row, toggle: {}) {
                OperationRow(operation: op)
            }
            .tag(SidebarItem.operation(collection.id, op.id))
        case .note(_, let text, let isError):
            OutlineDisclosureRow(row: row, toggle: {}) {
                if isError {
                    Label(text, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(3)
                } else {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(text).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func toggle(_ collection: APICollection) {
        if workspace.expandedCollections.contains(collection.id) {
            workspace.expandedCollections.remove(collection.id)
        } else {
            workspace.expandedCollections.insert(collection.id)
        }
    }

    private func collectionLabel(_ collection: APICollection) -> some View {
        HStack(spacing: 6) {
            Text(collection.initials)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .frame(minWidth: 24, minHeight: 16)
                .background(collection.error == nil ? Color.accentColor : .orange, in: .rect(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 0) {
                Text(collection.name).lineLimit(1)
                Text(collection.id)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let error = collection.refreshError {
                    Label("Refresh failed – showing the last copy", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .help(error)
                } else if let change = collection.lastChange {
                    Text(change).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                } else if case .remote = collection.source, let fetched = collection.fetchedAt {
                    Text("Updated \(fetched, style: .relative) ago").font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if collection.isLoading { ProgressView().controlSize(.mini) }
            Text(collection.error == nil ? "\(collection.operationCount)" : "!")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .contextMenu {
            if let doc = collection.document, !doc.warnings.isEmpty {
                Text("\(doc.warnings.count) warnings")
                ForEach(doc.warnings.prefix(8), id: \.self) { Text($0) }
                Divider()
            }
            Button("Refresh", systemImage: "arrow.clockwise") { workspace.refreshCollection(collection) }
            if case .file = collection.source, collection.document != nil {
                Button("Add Operation…", systemImage: "plus.square") { workspace.presentAddOperation(to: collection) }
            }
            if case .file(let url) = collection.source, Platform.canReveal {
                Button("Show in Finder") { Platform.reveal([url]) }
            }
            Divider()
            removalButtons(collection)
        }
        .swipeActions(edge: .trailing) {
            if collection.isExplicit {
                Button("Remove", systemImage: "minus.circle", role: .destructive) { workspace.removeCollectionWithUndo(collection) }
            } else {
                Button("Hide", systemImage: "eye.slash") { workspace.removeCollectionWithUndo(collection) }
            }
            Button("Refresh", systemImage: "arrow.clockwise") { workspace.refreshCollection(collection) }
                .tint(.blue)
        }
        .confirmationDialog("Move \(collection.fileName) to the Trash?", isPresented: $confirmTrash) {
            Button("Move to Trash", role: .destructive) { workspace.moveSpecToTrash(collection) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The spec file is deleted from the folder and its collection from the sidebar. Undo is offered right after.")
        }
        .help(helpText(collection))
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
                .foregroundStyle(emphasized ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
            Text(file.relativePath).lineLimit(1).truncationMode(.middle)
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

    var body: some View {
        Menu {
            HTTPFilesAddMenuItems()
        } label: {
            Image(systemName: "plus")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("New request, file or folder")
        .accessibilityLabel("Add to HTTP Files")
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
