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
            return request.preRequestScripts.isEmpty ? "No loop: set arrays with request.variables.set(…) or bind a CSV file"
                : "The pre-request script sets no arrays used by this request"
        }
        return "Arrays from request.variables.set(…) — zipped by index"
    }

    // MARK: Table

    @ViewBuilder
    private var content: some View {
        if let binding = DataBinding(request), DataBinding.isNumbersDocument(URL(fileURLWithPath: binding.path)) {
            numbersFallback(binding)
        } else if let error = preview?.error {
            ContentUnavailableView {
                Label("No iterations", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error).textSelection(.enabled)
            }
        } else if let plan = preview?.plan, plan.isLoop {
            table(plan)
        } else if preview != nil {
            ContentUnavailableView {
                Label("Runs once", systemImage: "arrow.forward.circle")
            } description: {
                Text("Loops run a request once per element of an array set in a pre-request script (`request.variables.set(\"id\", [1, 2, 3])`), or once per row of a CSV file bound with `# @data ./file.csv`.")
            } actions: {
                Button("Bind CSV…") { workspace.chooseDataFile(for: request, in: file) }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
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
