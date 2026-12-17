import SwiftUI
import TeapotCore

// MARK: - Editor: request bar and status bar

/// Operation picker of a GRAPHQL request (documents with several operations) and the
/// subscription / APQ hints.
struct GraphQLRequestControls: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument
    let request: HTTPRequestDefinition

    var body: some View {
        let graphQL = workspace.graphQL
        let analysis = graphQL.analyses(for: file, resolver: workspace.resolver)[request.index]
        let operations = analysis?.operations ?? []
        let key = GraphQLModel.pickKey(file, request)
        let picked = graphQL.pickedOperations[key]
        let underCaret = graphQL.operationToRun(file: file, request: request, cursorLine: workspace.cursorLine, resolver: workspace.resolver)
        HStack(spacing: 6) {
            if request.tags["apq"] != nil { tag("APQ", help: "Automatic persisted query: the hash is sent first, the query only when the server asks for it") }
            if request.tags["batch"] != nil { tag("BATCH", help: "All operations are sent as one batched request") }
            if operations.count > 1, request.tags["batch"] == nil {
                Menu {
                    Button {
                        graphQL.pickedOperations[key] = nil
                    } label: {
                        if picked == nil { Image(systemName: "checkmark") }
                        Text("Operation under the Caret")
                    }
                    Divider()
                    ForEach(Array(operations.enumerated()), id: \.offset) { _, op in
                        let name = op.name?.value ?? "(anonymous)"
                        Button {
                            graphQL.pickedOperations[key] = op.name?.value
                        } label: {
                            if picked == name { Image(systemName: "checkmark") }
                            Text("\(op.operation.rawValue) \(name)")
                        }
                        .disabled(op.name == nil)
                    }
                } label: {
                    Label(picked ?? underCaret ?? operations.first?.name?.value ?? "Operation", systemImage: "chevron.up.chevron.down")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(picked == nil ? "Sends the operation under the caret — pick one to always send it" : "Always sends \(picked!)")
            }
        }
    }

    private func tag(_ text: String, help: String) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
            .foregroundStyle(Color(nsColor: Theme.graphQLPink))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Color.tint(Color(nsColor: Theme.graphQLPink)), in: .capsule)
            .help(help)
    }
}

/// "2 errors · 1 warning" with the first message; click jumps to it.
struct GraphQLDiagnosticsSummary: View {
    @Environment(Workspace.self) private var workspace
    let diagnostics: [EditorDiagnostic]

    var body: some View {
        let errors = diagnostics.filter(\.isError)
        let warnings = diagnostics.count - errors.count
        let first = errors.first ?? diagnostics[0]
        Button {
            workspace.send(.select(first.range))
        } label: {
            HStack(spacing: 6) {
                if !errors.isEmpty {
                    Label("\(errors.count)", systemImage: "xmark.octagon.fill").foregroundStyle(Color(nsColor: Theme.diagnosticError))
                }
                if warnings > 0 {
                    Label("\(warnings)", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color(nsColor: Theme.diagnosticWarning))
                }
                Text("Ln \(first.line): \(first.message)").lineLimit(1).truncationMode(.tail)
            }
        }
        .buttonStyle(.plain)
        .help(diagnostics.prefix(12).map { "Line \($0.line): \($0.message)" }.joined(separator: "\n"))
    }
}

/// Schema source of the current GRAPHQL request with Refresh.
struct GraphQLSchemaStatus: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.openTool) private var openWindow
    let file: HTTPFileDocument
    let request: HTTPRequestDefinition

    var body: some View {
        let graphQL = workspace.graphQL
        let _ = graphQL.schemaVersion
        let key = workspace.graphQLSchemaKey(for: request, in: file)
        let entry = graphQL.entry(key)
        HStack(spacing: 6) {
            if let key, graphQL.loading.contains(key) {
                ProgressView().controlSize(.mini)
                Text("Fetching schema…")
            } else if let key, let error = graphQL.errors[key] {
                Label("Schema: \(error)", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .help(error)
            } else if let entry {
                Button {
                    graphQL.explorerKey = key
                    openWindow(id: "schema")
                } label: {
                    Label("\(entry.isSubgraph ? "Subgraph" : "Schema") · \(entry.schema.userTypes.count) types", systemImage: "point.3.connected.trianglepath.dotted")
                }
                .buttonStyle(.plain)
                .help("\(entry.source) (\(entry.note)) — open the Schema Explorer (⌥⌘G)")
            } else {
                Text(key == nil ? "No schema (unresolved URL)" : "No schema").foregroundStyle(.tertiary)
            }
            Button("Refresh Schema", systemImage: "arrow.clockwise") { workspace.refreshSchema() }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .disabled(key == nil)
                .help("Introspect the endpoint (or read `_service { sdl }` of a subgraph) and cache it in .teapot/graphql (⌥⌘R)")
        }
    }
}

// MARK: - Response

/// Badges next to the status: GraphQL errors and partial data.
struct GraphQLResponseBadges: View {
    let responses: [GQLResponse]

    var body: some View {
        let errors = responses.reduce(0) { $0 + $1.errors.count }
        if responses.contains(where: \.isPartial) {
            badge("Partial data", "circle.lefthalf.filled", .orange,
                  help: "data is present but some fields failed — see the Errors tab")
        } else if responses.contains(where: \.isRequestError) {
            badge("Request error", "xmark.octagon.fill", Theme.statusColor(500),
                  help: "The operation was not executed (syntax, validation or variables) — no data")
        } else if errors == 0 {
            badge(responses.count > 1 ? "\(responses.count) results" : "data", "checkmark.circle.fill", Theme.statusColor(200),
                  help: "GraphQL response without errors")
        }
        if errors > 0 {
            badge("\(errors) error\(errors == 1 ? "" : "s")", "exclamationmark.bubble.fill", Theme.statusColor(500), help: "GraphQL errors")
        }
    }

    private func badge(_ text: String, _ icon: String, _ color: Color, help: String) -> some View {
        Label(text, systemImage: icon)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Color.tint(color), in: .capsule)
            .fixedSize()
            .help(help)
    }
}

/// GraphQL errors with message, path, code and clickable locations.
struct GraphQLErrorsView: View {
    @Environment(Workspace.self) private var workspace
    let result: ExchangeResult
    let responses: [GQLResponse]

    var body: some View {
        let rows = responses.enumerated().flatMap { i, r in r.errors.map { (i, $0) } }
        if rows.isEmpty {
            ContentUnavailableView("No GraphQL errors", systemImage: "checkmark.circle", description: Text("The response has no errors array."))
        } else {
            ScrollView {
                let columns = [ZebraColumn(title: "Message"), ZebraColumn(title: "Path", width: 170), ZebraColumn(title: "Location", width: 120)]
                ZebraTable(columns: columns) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        let (responseIndex, error) = row
                        ZebraRow(index: index, columns: columns) { column in
                            switch column.title {
                            case "Message":
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(error.message).textSelection(.enabled)
                                    HStack(spacing: 6) {
                                        if let code = error.code {
                                            Text(code)
                                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                                .foregroundStyle(Theme.statusColor(500))
                                                .padding(.horizontal, 5).padding(.vertical, 1)
                                                .background(Color.tint(Theme.statusColor(500)), in: .capsule)
                                        }
                                        if responses.count > 1 {
                                            Text("result #\(responseIndex + 1)").font(.caption).foregroundStyle(.secondary)
                                        }
                                        if let ext = error.extensions, ext.members?.contains(where: { $0.key != "code" }) == true {
                                            Text(ext.json(pretty: false)).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                                                .help(ext.json(pretty: true))
                                        }
                                    }
                                }
                            case "Path":
                                Text(error.pathText.isEmpty ? "—" : error.pathText)
                                    .foregroundStyle(Color(nsColor: Theme.jsonKey))
                                    .textSelection(.enabled)
                            default:
                                VStack(alignment: .leading, spacing: 2) {
                                    if error.locations.isEmpty { Text("—").foregroundStyle(.tertiary) }
                                    ForEach(Array(error.locations.enumerated()), id: \.offset) { _, loc in
                                        locationButton(loc)
                                    }
                                }
                            }
                        }
                    }
                }
                .font(.system(size: 12, design: .monospaced))
                .padding(12)
            }
        }
    }

    private func locationButton(_ loc: GQLLocation) -> some View {
        let target = result.prepared?.graphQL?.locationMapper.map(loc)
        let text: String = switch target {
        case .httpFile(let line, let column): "Ln \(line):\(column)"
        case .queryFile(let path, let line, let column): "\((path as NSString).lastPathComponent):\(line):\(column)"
        case nil: "\(loc.line):\(loc.column)"
        }
        return Button {
            workspace.reveal(loc, of: result)
        } label: {
            Label(text, systemImage: "arrow.up.left.circle")
                .foregroundStyle(Color(nsColor: Theme.variable))
        }
        .buttonStyle(.plain)
        .help("Document location \(loc.line):\(loc.column) — show it in the editor")
    }
}

/// Messages of a subscription (live while it runs, then from the result).
struct GraphQLStreamView: View {
    let messages: [GQLStreamMessage]
    var log: GQLStreamLog?
    var isLive = false
    var onStop: (() -> Void)?
    @State private var selection: Int?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if messages.isEmpty {
                ProgressView("Connecting…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SplitVStack {
                    ScrollViewReader { proxy in
                        List(selection: $selection) {
                            ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
                                row(message)
                                    .tag(message.id)
                                    .listRowBackground(index % 2 == 1 ? Color.primary.opacity(0.045) : Color.clear)
                                    .id(message.id)
                            }
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        .onChange(of: messages.count) { _, _ in
                            if isLive, let last = messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                    .frame(minHeight: 120)
                    detail.frame(minHeight: 90)
                }
            }
        }
    }

    private var header: some View {
        let results = messages.filter { $0.response != nil }.count
        return HStack(spacing: 12) {
            if isLive {
                Label("Streaming", systemImage: "dot.radiowaves.left.and.right")
                    .foregroundStyle(Theme.statusColor(200))
                    .symbolEffect(.variableColor.iterative, options: .repeating)
            } else if let log {
                if let error = log.error {
                    Label(error, systemImage: "xmark.octagon.fill").foregroundStyle(Theme.statusColor(500)).lineLimit(2)
                } else if log.stoppedByUser {
                    Label("Stopped", systemImage: "stop.circle.fill")
                } else {
                    Label("Completed", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.statusColor(200))
                }
            }
            Label("\(results) result\(results == 1 ? "" : "s")", systemImage: "tray.and.arrow.down")
            if let log {
                Label(Format.duration(log.duration), systemImage: "clock")
                if let p = log.wsProtocol { Text(p.rawValue).font(.caption.monospaced()).foregroundStyle(.tertiary) }
            }
            Spacer()
            if isLive, let onStop {
                Button("Stop", systemImage: "stop.fill", action: onStop)
                    .buttonStyle(.glass)
                    .help("Sends complete and closes the connection (⌘.)")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func row(_ m: GQLStreamMessage) -> some View {
        HStack(spacing: 8) {
            Image(systemName: m.direction == .sent ? "arrow.up" : m.direction == .received ? "arrow.down" : "info.circle")
                .foregroundStyle(m.direction == .sent ? Color(nsColor: Theme.methodColor("POST"))
                                 : m.direction == .received ? Theme.statusColor(200) : .secondary)
                .frame(width: 14)
            Text(m.type)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(m.type == "error" ? Theme.statusColor(500) : .primary)
                .frame(width: 118, alignment: .leading)
            Text(m.text)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if let start = messages.first?.date {
                Text(String(format: "+%.2f s", m.date.timeIntervalSince(start)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        let message = messages.first { $0.id == selection } ?? messages.last { $0.response != nil } ?? messages.last
        let text = message.map { (try? SpecValue.parseJSON($0.text))?.json(pretty: true) ?? $0.text } ?? ""
        CodeEditor(text: .constant(text), mode: .json, isEditable: false)
    }
}

extension Color {
    /// A translucent tint carried by the colour itself (not layer opacity).
    @MainActor static func tint(_ color: Color, alpha: CGFloat = 0.14) -> Color {
        // Resolved to plain sRGB first: alpha on a dynamic (appearance-based) colour is not
        // honoured everywhere.
        #if os(macOS)
        var resolved = NSColor(color)
        NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = NSColor(color).usingColorSpace(.sRGB) ?? resolved
        }
        return Color(nsColor: resolved.withAlphaComponent(alpha))
        #else
        // UIKit resolves dynamic colours per trait collection; opacity is honoured.
        return color.opacity(alpha)
        #endif
    }
}
