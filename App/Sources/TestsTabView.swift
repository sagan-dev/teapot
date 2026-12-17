import SwiftUI
import TeapotCore

/// The Tests tab of a request: the `client.test(…)` calls its handler declares (before it runs),
/// the latest result of each in this session, and "Add Test" templates that write JetBrains-style
/// JavaScript into the handler as a minimal patch.
struct TestsTabView: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument
    let request: HTTPRequestDefinition

    @State private var prompt: Prompt?
    @State private var promptText = ""

    /// Templates that need a typed value.
    enum Prompt: Identifiable {
        case bodyContains
        case saveToVariable([TestAuthoring.PathSegment])
        var id: String {
            switch self {
            case .bodyContains: "body"
            case .saveToVariable(let p): "save" + TestAuthoring.displayPath(p)
            }
        }
    }

    struct Row: Identifiable {
        var name: String
        var line: Int?
        var result: TestResult?
        var id: String
    }

    private var lastRun: ExchangeResult? { workspace.lastRuns[RowKey(url: file.url, index: request.index)] }

    var body: some View {
        let rows = Self.rows(declared: workspace.declaredTests(of: request, in: file), results: lastRun?.tests ?? [])
        VStack(spacing: 0) {
            addBar
            Divider()
            if let run = lastRun, !run.tests.isEmpty { summary(run); Divider() }
            if rows.isEmpty {
                ContentUnavailableView {
                    Label("No tests yet", systemImage: "checklist")
                } description: {
                    Text("Add a check from the templates above, or write `client.test(\"name\", () => { … })` in a `> {% %}` response handler. Tests run every time the request does, here and in the JetBrains client.")
                }
                .frame(maxHeight: 260)
                Spacer(minLength: 0)
            } else {
                List {
                    ForEach(rows) { row in TestRowView(row: row) { reveal(row) } }
                    if let run = lastRun, run.tests.contains(where: { !$0.passed }), !run.console.isEmpty {
                        Section("Console") {
                            ForEach(Array(run.console.enumerated()), id: \.offset) { _, line in
                                Text(line.text)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .alert(promptTitle, isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } })) {
            TextField(prompt.map { if case .bodyContains = $0 { "Text" } else { "Variable name" } } ?? "", text: $promptText)
            Button("Add") { submitPrompt() }
                .keyboardShortcut(.defaultAction)
                .disabled(promptText.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Cancel", role: .cancel) { prompt = nil }
        }
    }

    /// Declared tests in file order with their latest results; results without a declaration
    /// (a handler file that changed, generated names) follow.
    static func rows(declared: [TestAuthoring.DeclaredTest], results: [TestResult]) -> [Row] {
        var remaining = results
        var rows: [Row] = declared.enumerated().map { i, test in
            let match = remaining.firstIndex { test.matches($0.name) }.map { remaining.remove(at: $0) }
            return Row(name: match?.name ?? (test.isPrefix ? test.name + "…" : test.name), line: test.line, result: match, id: "d\(i)")
        }
        rows += remaining.enumerated().map { i, r in Row(name: r.name, line: nil, result: r, id: "r\(i)") }
        return rows
    }

    private func reveal(_ row: Row) {
        guard let line = row.line else { return }
        workspace.editorTab = .request
        workspace.reveal(line: line)
    }

    // MARK: Summary

    private func summary(_ run: ExchangeResult) -> some View {
        let passed = run.tests.filter(\.passed).count
        let failed = run.tests.count - passed
        return HStack(spacing: 10) {
            Image(systemName: failed == 0 ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .foregroundStyle(failed == 0 ? Theme.statusColor(200) : Theme.statusColor(500))
            Text(failed == 0 ? "All \(passed) passed" : "\(failed) failed · \(passed) passed")
                .fontWeight(.semibold)
            if let status = run.response?.statusCode {
                Text("HTTP \(status)").foregroundStyle(.secondary)
            }
            Text(run.response.map { "\(Int(($0.duration * 1000).rounded())) ms" } ?? "")
                .foregroundStyle(.secondary)
            Spacer()
            Text("last run \(run.response?.startedAt ?? Date(), style: .relative) ago")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .frame(height: 34)
        .accessibilityElement(children: .combine)
    }

    // MARK: Add test

    private var addBar: some View {
        let response = lastRun?.response
        let json = response.flatMap { $0.isJSON ? JSONValue(jsonText: $0.bodyText) : nil }
        let paths = json.map { TestAuthoring.paths(in: $0, limit: 40) } ?? []
        return HStack(spacing: 10) {
            Menu {
                Button("Status is \(response?.statusCode ?? 200)") { add(.status(response?.statusCode ?? 200)) }
                Button("Responds in under \(Self.timeBudget(response)) ms") { add(.responseTimeBelow(Self.timeBudget(response))) }
                Menu("Header") {
                    if let headers = response?.headers, !headers.isEmpty {
                        Section("Exists") {
                            ForEach(Array(headers.prefix(25).enumerated()), id: \.offset) { _, h in
                                Button(h.name) { add(.headerExists(h.name)) }
                            }
                        }
                        Section("Equals the last value") {
                            ForEach(Array(headers.prefix(25).enumerated()), id: \.offset) { _, h in
                                Button("\(h.name): \(h.value.prefix(40))") { add(.headerEquals(h.name, h.value)) }
                            }
                        }
                    } else {
                        Button("Content-Type is present") { add(.headerExists("Content-Type")) }
                        Text("Run the request to pick from its headers")
                    }
                }
                Menu("JSON Path") {
                    if paths.isEmpty {
                        Text(response == nil ? "Run the request to pick from its body" : "The last body is not JSON")
                    }
                    ForEach(Array(paths.enumerated()), id: \.offset) { _, item in
                        Menu(TestAuthoring.displayPath(item.path)) {
                            Button("Exists") { add(.jsonPathExists(item.path)) }
                            Button("Equals \(item.value.jsonText.prefix(40))") { add(.jsonPathEquals(item.path, item.value)) }
                            if let type = Self.type(of: item.value) {
                                Button("Is \(type == .array || type == .object ? "an" : "a") \(type.rawValue)") { add(.jsonPathType(item.path, type)) }
                            }
                            Divider()
                            Button("Save to Variable…") { ask(.saveToVariable(item.path), default: Self.lastKey(item.path)) }
                        }
                    }
                }
                Button("Body Contains…") { ask(.bodyContains, default: "") }
            } label: {
                Label("Add Test", systemImage: "plus")
            }
            .fixedSize()
            .help("Adds a check to the response handler of this request (JetBrains-compatible JavaScript)")
            if response == nil {
                Text("Run once to pick headers and JSON paths from the response")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button("Run", systemImage: "play.fill") { workspace.run(request, in: file) }
                .disabled(workspace.isRunning)
                .help("Send the request and run its tests")
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .frame(height: 38)
    }

    private func add(_ template: TestAuthoring.Template) {
        workspace.addTest(TestAuthoring.snippet(template), to: request, in: file)
    }

    private func ask(_ p: Prompt, default text: String) {
        promptText = text
        prompt = p
    }

    private var promptTitle: String {
        switch prompt {
        case .bodyContains?: "Body contains"
        case .saveToVariable(let path)?: "Save \(TestAuthoring.displayPath(path)) to a variable"
        case nil: ""
        }
    }

    private func submitPrompt() {
        let text = promptText.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let p = prompt else { return }
        switch p {
        case .bodyContains: add(.bodyContains(text))
        case .saveToVariable(let path): add(.saveToGlobal(path, variable: text))
        }
        prompt = nil
    }

    static func timeBudget(_ response: HTTPResponseRecord?) -> Int {
        guard let ms = response.map({ $0.duration * 1000 }) else { return 1000 }
        return max(200, Int((ms * 3 / 100).rounded(.up)) * 100)
    }

    static func lastKey(_ path: [TestAuthoring.PathSegment]) -> String {
        for segment in path.reversed() { if case .key(let k) = segment { return k } }
        return "value"
    }

    static func type(of value: JSONValue) -> TestAuthoring.JSONType? {
        switch value {
        case .string: .string
        case .number: .number
        case .bool: .boolean
        case .object: .object
        case .array: .array
        case .null: .null
        default: nil
        }
    }
}

private struct TestRowView: View {
    let row: TestsTabView.Row
    let reveal: () -> Void
    @State private var expanded: Bool?

    var body: some View {
        let failed = row.result.map { !$0.passed } ?? false
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                icon
                Text(row.name).lineLimit(1)
                Spacer()
                if let r = row.result {
                    Text(r.duration < 0.001 ? "<1 ms" : "\(Int((r.duration * 1000).rounded())) ms")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let line = row.line {
                    Button {
                        reveal()
                    } label: {
                        Text("Ln \(line)").font(.caption.monospacedDigit())
                    }
                    .buttonStyle(.borderless)
                    .help("Show this test in the request")
                    .accessibilityLabel("Go to line \(line)")
                }
            }
            if failed, expanded ?? true, let message = row.result?.message {
                Text(message)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Theme.statusColor(500))
                    .textSelection(.enabled)
                    .padding(.leading, 24)
            }
        }
        .contentShape(.rect)
        .onTapGesture { if failed { expanded = !(expanded ?? true) } }
        .accessibilityElement(children: .combine)
        .accessibilityValue(row.result == nil ? "not run" : failed ? "failed" : "passed")
    }

    @ViewBuilder
    private var icon: some View {
        if let r = row.result {
            Image(systemName: r.passed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .foregroundStyle(r.passed ? Theme.statusColor(200) : Theme.statusColor(500))
        } else {
            Image(systemName: "circle.dashed").foregroundStyle(.secondary)
        }
    }
}
