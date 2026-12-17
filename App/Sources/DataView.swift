import SwiftUI
import TeapotCore

/// The Data tab of a request: its iteration table (inline arrays from `request.variables.set`
/// and the columns of a bound CSV file), the latest result of every row, and row runs.
struct DataView: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument
    let request: HTTPRequestDefinition

    @State private var preview: IterationPreview?
    @State private var isLoading = false
    @State private var failedOnly = UserDefaults.standard.bool(forKey: "TeapotDataFailedOnly")
    @State private var refresh = 0

    private static let maxRows = 1000

    private struct PreviewKey: Hashable {
        var request: HTTPRequestDefinition
        var variables: [String: String]
        var environment: String?
        var revision: Int
        var refresh: Int
    }

    var body: some View {
        let key = PreviewKey(request: request, variables: file.parsed.variables, environment: workspace.selectedEnvironment,
                             revision: workspace.dataRevision, refresh: refresh)
        VStack(spacing: 0) {
            sourceBar
            Divider()
            content
        }
        .task(id: key) {
            isLoading = true
            try? await Task.sleep(for: .milliseconds(preview == nil ? 0 : 250))
            guard !Task.isCancelled else { return }
            let result = await workspace.previewIterations(request, in: file)
            guard !Task.isCancelled else { return }
            preview = result
            isLoading = false
        }
    }

    // MARK: Source

    private var sourceBar: some View {
        let binding = DataBinding(request)
        return HStack(spacing: 10) {
            if let binding {
                Image(systemName: "tablecells")
                    .foregroundStyle(Color(nsColor: Theme.filePath))
                Text(binding.path)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Color(nsColor: Theme.filePath))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help("# @data \(binding.path) — a Teapot comment directive; the JetBrains client ignores it")
                if let plan = preview?.plan {
                    Text("\(plan.axes.filter { $0.source == .data }.count) columns · \(plan.axes.first { $0.source == .data }?.values.count ?? 0) rows")
                        .foregroundStyle(.secondary)
                }
                Menu {
                    if Platform.canReveal {
                        Button("Open in Default App") { workspace.openDataFile(request, in: file) }
                        Button("Reveal in Finder") { workspace.revealDataFile(request, in: file) }
                        Divider()
                    }
                    Button("Bind Another File…") { workspace.chooseDataFile(for: request, in: file) }
                    Button("Remove Binding", role: .destructive) { workspace.setDataBinding(nil, for: request, in: file) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            } else {
                Image(systemName: "curlybraces")
                    .foregroundStyle(.secondary)
                Text(scriptSourceText)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Button("Bind CSV…", systemImage: "tablecells.badge.ellipsis") { workspace.chooseDataFile(for: request, in: file) }
                    .help("Every column becomes a variable and every row an iteration (adds # @data ./file.csv)")
            }
            Spacer()
            if isLoading {
                ProgressView().controlSize(.small)
            }
            Button("Reload", systemImage: "arrow.clockwise") { refresh += 1 }
                .labelStyle(.iconOnly)
                .help("Run the pre-request script and read the data file again")
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .frame(height: 38)
    }

    private var scriptSourceText: String {
        guard let plan = preview?.plan, plan.isLoop else {
            return request.preRequestScripts.isEmpty ? "Runs once. Loop with request.variables.set([…]) or a CSV file"
                : "The pre-request script sets no arrays used by this request"
        }
        return "Arrays from request.variables.set(…) — zipped by index"
    }

    // MARK: Table

    /// Top-aligned: the loop rows (when the request loops), then the variables it uses.
    @ViewBuilder
    private var content: some View {
        if let binding = DataBinding(request), DataBinding.isNumbersDocument(URL(fileURLWithPath: binding.path)) {
            numbersFallback(binding)
        } else {
            VStack(spacing: 0) {
                if let error = preview?.error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    Divider()
                } else if let plan = preview?.plan, plan.isLoop {
                    table(plan)
                        .frame(maxHeight: 320)
                    Divider()
                }
                RequestVariablesTable(file: file, request: request)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    /// Apple Numbers documents cannot be read (private IWA format): explain the CSV export.
    private func numbersFallback(_ binding: DataBinding) -> some View {
        let name = (binding.path as NSString).lastPathComponent
        let csvName = DataBinding.csvExportName(for: URL(fileURLWithPath: binding.path))
        let exported = workspace.exportedCSV(for: request, in: file)
        return ContentUnavailableView {
            Label("Export \(name) as CSV", systemImage: "tablecells.badge.ellipsis")
        } description: {
            Text("Numbers documents use a private binary format that Teapot cannot read. In Numbers choose **File ▸ Export To ▸ CSV…**, save **\(csvName)** next to this .http file, then bind it. Only the first table of the sheet is exported per file.")
        } actions: {
            if let exported {
                Button("Bind \(exported.lastPathComponent)", systemImage: "link") {
                    let directory = file.url.deletingLastPathComponent()
                    workspace.setDataBinding(DataBinding.relativePath(of: exported, from: directory), for: request, in: file)
                }
                .buttonStyle(.glassProminent)
            }
            HStack {
                if Platform.canReveal {
                    Button("Open in Numbers") { workspace.openDataFile(request, in: file) }
                }
                Button("Bind CSV…") { workspace.chooseDataFile(for: request, in: file) }
                Button("Remove Binding", role: .destructive) { workspace.setDataBinding(nil, for: request, in: file) }
            }
        }
    }

    private func table(_ plan: LoopPlan) -> some View {
        let rows = workspace.rowResults(for: request, in: file)
        let failed = (0..<plan.count).filter { rows[$0].map { !$0.isSuccess } ?? false }
        let visible = (0..<plan.count).filter { !failedOnly || failed.contains($0) }
        let shown = Array(visible.prefix(Self.maxRows))
        let columns = [ZebraColumn(title: "", width: 30, alignment: .center), ZebraColumn(title: "#", width: Self.numberWidth(plan.count), alignment: .trailing)]
            + plan.axes.indices.map { ZebraColumn(title: plan.axes[$0].expression, width: Self.columnWidth(plan, column: $0, rows: shown)) }
            + [ZebraColumn(title: "Result", width: 190)]
        let passed = rows.values.filter(\.isSuccess).count
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("\(plan.count) iteration\(plan.count == 1 ? "" : "s")")
                    .font(.headline)
                if !rows.isEmpty {
                    Text("\(passed) passed").foregroundStyle(Theme.statusColor(200))
                    Text("·").foregroundStyle(.tertiary)
                    Text("\(rows.count - passed) failed").foregroundStyle(rows.count - passed > 0 ? Theme.statusColor(500) : .secondary)
                    if rows.count < plan.count {
                        Text("· \(plan.count - rows.count) not run").foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if !request.preRequestScripts.isEmpty {
                    Toggle("Pre-request per row", isOn: Binding(
                        get: { request.tags[DataDirective.perRowTag] != nil },
                        set: { workspace.setPreRequestPerRow($0, for: request, in: file) }))
                        .checkboxToggleStyle()
                        .help("Run the pre-request script before every row (adds # @pre-request-per-row, a Teapot directive). "
                              + "Without it the script runs once before the loop, as in the JetBrains client.")
                }
                Toggle("Failed only", isOn: $failedOnly)
                    .checkboxToggleStyle()
                    .disabled(failed.isEmpty && !failedOnly)
                    .onChange(of: failedOnly) { UserDefaults.standard.set(failedOnly, forKey: "TeapotDataFailedOnly") }
                Button("Run Failed", systemImage: "arrow.counterclockwise") {
                    workspace.run(request, in: file, rows: Set(failed))
                }
                .disabled(failed.isEmpty || workspace.isRunning)
                .help("Send only the rows whose last run failed")
                Button("Run All Rows", systemImage: "play.fill") {
                    workspace.run(request, in: file)
                }
                .buttonStyle(.glassProminent)
                .disabled(workspace.isRunning)
                .help("Send every iteration (⌘↩)")
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            ScrollView([.horizontal, .vertical]) {
                ZebraTable(columns: columns) {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(shown.enumerated()), id: \.element) { position, row in
                            rowView(row, position: position, plan: plan, columns: columns, result: rows[row], allRows: rows)
                        }
                    }
                }
                .font(.system(size: 12, design: .monospaced))
                .padding(12)
            }
            if visible.count > shown.count {
                Text("Showing the first \(shown.count) of \(visible.count) rows.")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 14).padding(.bottom, 6)
            }
            if failedOnly && visible.isEmpty {
                Text("No failed rows.").foregroundStyle(.secondary).padding(14)
            }
            warnings(plan)
        }
    }

    /// Width of a value column: its longest cell among the shown rows (monospaced 12 pt) or its
    /// header, between 64 and 420 points.
    static func columnWidth(_ plan: LoopPlan, column: Int, rows: [Int]) -> CGFloat {
        let header = plan.axes[column].expression.count
        let longest = rows.prefix(500).reduce(header) { max($0, plan.cell(row: $1, column: column).count) }
        return min(420, max(64, CGFloat(longest) * 7.3 + 24))
    }

    static func numberWidth(_ count: Int) -> CGFloat { max(40, CGFloat(String(count).count) * 7.3 + 24) }

    private func rowView(_ row: Int, position: Int, plan: LoopPlan, columns: [ZebraColumn],
                         result: ExchangeResult?, allRows: [Int: ExchangeResult]) -> some View {
        ZebraRow(index: position, columns: columns) { column in
            switch column.title {
            case "":
                if workspace.isRunning && result == nil && workspace.runTitle?.contains(request.displayName) == true {
                    Image(systemName: "circle.dotted").foregroundStyle(.tertiary)
                } else if let result {
                    Image(systemName: result.isSuccess ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(result.isSuccess ? Theme.statusColor(200) : Theme.statusColor(500))
                } else {
                    Image(systemName: "circle").foregroundStyle(.quaternary)
                }
            case "#":
                Text("\(row + 1)").foregroundStyle(.secondary).monospacedDigit()
            case "Result":
                resultCell(result, row: row)
            default:
                if let i = plan.axes.firstIndex(where: { $0.expression == column.title }) {
                    let axis = plan.axes[i]
                    Text(plan.cell(row: row, column: i))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(axis.isShadowed ? .tertiary : axis.isReferenced ? .primary : .secondary)
                        .help(plan.cell(row: row, column: i))
                }
            }
        }
        .contentShape(.rect)
        .onTapGesture {
            if let result { workspace.showRowResult(result, rows: allRows) }
        }
        .contextMenu {
            Button("Run Row \(row + 1)") { workspace.run(request, in: file, rows: [row]) }
                .disabled(workspace.isRunning)
            if let result {
                Button("Show Response") { workspace.showRowResult(result, rows: allRows) }
            }
        }
    }

    @ViewBuilder
    private func resultCell(_ result: ExchangeResult?, row: Int) -> some View {
        HStack(spacing: 6) {
            if let result {
                if let r = result.response {
                    Text("\(r.statusCode)")
                        .foregroundStyle(Theme.statusColor(r.statusCode))
                        .fontWeight(.semibold)
                } else {
                    Text("Error").foregroundStyle(Theme.statusColor(500))
                        .help(result.error ?? "")
                }
                if !result.tests.isEmpty {
                    Text("\(result.passedTests)/\(result.tests.count)")
                        .foregroundStyle(result.failedTests > 0 ? Theme.statusColor(500) : .secondary)
                        .help(result.tests.filter { !$0.passed }.map(\.name).joined(separator: "\n"))
                }
                if let r = result.response {
                    Text(Format.duration(r.duration)).foregroundStyle(.secondary)
                }
            } else {
                Text("—").foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            Button {
                workspace.run(request, in: file, rows: [row])
            } label: {
                Image(systemName: "play.circle")
            }
            .buttonStyle(.borderless)
            .disabled(workspace.isRunning)
            .help("Run only row \(row + 1)")
        }
        .monospacedDigit()
    }

    @ViewBuilder
    private func warnings(_ plan: LoopPlan) -> some View {
        let all = plan.warnings + (preview?.console.filter { $0.kind != .log }.map(\.text) ?? [])
        if !all.isEmpty {
            Divider()
            VStack(alignment: .leading, spacing: 3) {
                ForEach(all, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                        .textSelection(.enabled)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// "Variables used by this request": every `{{name}}` of its block with the value it gets in the
/// selected environment (secrets masked, click to reveal) and where it comes from. Values of env
/// files are edited in place (minimal-diff writers); unresolved names have Add….
struct RequestVariablesTable: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument
    let request: HTTPRequestDefinition
    @State private var revealed: Set<String> = []
    @State private var editing: String?
    @State private var draft = ""
    @FocusState private var editFocused: Bool
    @State private var inspecting: String?

    var body: some View {
        let usage = workspace.variableUsage(of: request, in: file)
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(usage.isEmpty ? "This request uses no variables" : "Variables used by this request")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(usage.isEmpty ? .secondary : .primary)
                if !usage.isEmpty {
                    let columns = [ZebraColumn(title: "Name", width: 120), ZebraColumn(title: "Value"), ZebraColumn(title: "Source", width: 170)]
                    ZebraTable(columns: columns) {
                        ForEach(Array(usage.enumerated()), id: \.element.id) { i, item in
                            ZebraRow(index: i, columns: columns) { column in
                                switch column.title {
                                case "Name":
                                    Button {
                                        inspecting = item.name
                                    } label: {
                                        Text(item.name)
                                            .font(.system(size: 12, design: .monospaced))
                                            .foregroundStyle(Color(nsColor: Theme.variable))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Value, source and the other environments")
                                    .popover(isPresented: Binding(get: { inspecting == item.name }, set: { if !$0 { inspecting = nil } })) {
                                        VariablePopover(names: [item.name], name: item.name) { inspecting = nil }
                                            .adaptivePopoverPresentation(large: true)
                                    }
                                case "Value": valueCell(item)
                                default: sourceCell(item)
                                }
                            }
                        }
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func valueCell(_ item: RequestVariableUsage) -> some View {
        if case .defined(let c) = item.origin, editing == item.name {
            TextField("Value", text: $draft)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .focused($editFocused)
                .onAppear { editFocused = true }
                .onSubmit {
                    save(item, candidate: c)
                }
                .onKeyPress(.escape) { editing = nil; return .handled }
        } else if let value = item.value {
            let masked = item.isSecret && !revealed.contains(item.name)
            Text(masked ? String(repeating: "•", count: 10) : value)
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .onTapGesture {
                    if masked { revealed.insert(item.name) }
                }
                .help(masked ? "Click to reveal" : "")
                .contextMenu {
                    if case .defined(let c) = item.origin, editable(c) {
                        Button("Edit Value") { draft = value; editing = item.name }
                    }
                }
                .onTapGesture(count: 2) {
                    if case .defined(let c) = item.origin, editable(c) { draft = value; editing = item.name }
                }
        } else if item.origin == .unresolved {
            Button("Add…") { workspace.inlineVariable = item.name }
                .controlSize(.small)
                .help("Add a value for \(item.name) (it goes into the env files of this file's folder)")
                .popover(isPresented: Binding(get: { workspace.inlineVariable == item.name },
                                              set: { if !$0, workspace.inlineVariable == item.name { workspace.inlineVariable = nil } })) {
                    AddMissingVariableForm(draft: MissingVariableDraft(name: item.name, hasEnvironment: workspace.selectedEnvironment != nil),
                                           remaining: 0, canSend: false) { draft, _ in
                        workspace.addMissingVariable(draft)
                        workspace.inlineVariable = nil
                    }
                    .adaptivePopoverPresentation()
                }
        } else {
            Text(placeholder(item)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
    }

    private func editable(_ c: VariableCatalog.Candidate) -> Bool {
        [.publicEnv, .privateEnv, .keychain].contains(c.source)
    }

    private func save(_ item: RequestVariableUsage, candidate: VariableCatalog.Candidate) {
        workspace.updateVariable(item.name, env: candidate.scope, value: draft)
        editing = nil
    }

    private func placeholder(_ item: RequestVariableUsage) -> String {
        switch item.origin {
        case .dynamic: "generated on send"
        case .authProfile: "token from the auth profile"
        case .setByHandler: "set when that request runs"
        case .preRequestScript: "set by the pre-request script"
        case .path: "resolved on send"
        default: "—"
        }
    }

    @ViewBuilder
    private func sourceCell(_ item: RequestVariableUsage) -> some View {
        Group {
            switch item.origin {
            case .defined(let c):
                Text(sourceText(c))
            case .setByHandler(let name):
                Text("client.global · set by “\(name)”")
            case .preRequestScript:
                Text("request.variables (script)")
            case .dynamic:
                Text("dynamic")
            case .authProfile(let profile):
                Text("auth profile “\(profile)”")
            case .path:
                Text("path into a value")
            case .unresolved:
                Text("unresolved").foregroundStyle(.red)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(2)
        .truncationMode(.middle)
    }

    private func sourceText(_ c: VariableCatalog.Candidate) -> String {
        switch c.source {
        case .publicEnv, .privateEnv, .keychain:
            let store = workspace.envStore(for: c.scope == EnvironmentSet.sharedKey ? workspace.selectedEnvironment : c.scope)
            let dir = workspace.envScopes.relativeDirectory(of: store)
            let fileName = c.source == .publicEnv ? EnvironmentSet.publicFileName : EnvironmentSet.privateFileName
            let path = dir.isEmpty ? fileName : "\(dir)/\(fileName)"
            return c.source == .keychain ? "Keychain · \(c.scope)" : "\(path) · \(c.scope)"
        case .fileVariable: return "@var in \(c.scope)"
        case .global: return "client.global"
        case .script: return "request.variables"
        }
    }
}
