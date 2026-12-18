import SwiftUI
import TeapotCore

/// The request card of the compact layout: method + URL, environment, a big Send, then the
/// response (body, headers, tests, timeline…), the Form, the Data table and the read-only
/// `.http` text.
struct RequestCardView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    let ref: RequestReference
    @State private var editingFullScreen = false

    var body: some View {
        if let found = workspace.card(ref) {
            let (file, request) = found
            card(file, request)
        } else {
            ContentUnavailableView("Request not found", systemImage: "doc.questionmark",
                                   description: Text("It was removed from \(ref.fileURL.lastPathComponent)."))
        }
    }

    private func card(_ file: HTTPFileDocument, _ request: HTTPRequestDefinition) -> some View {
        @Bindable var workspace = workspace
        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                let unresolved = workspace.unresolved(in: request, file: file)
                HStack(alignment: .top, spacing: 8) {
                    MethodBadge(method: request.method)
                    Text(RequestCardView.highlighted(request.url, unresolved: Set(unresolved)))
                        .font(.system(.callout, design: .monospaced))
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                        .onTapGesture {
                            // A red {{token}}: add its value (a sheet with a detent here).
                            let inURL = VariableResolver.variableNames(in: request.url).filter(unresolved.contains)
                            if let first = inURL.first ?? unresolved.first { workspace.inlineVariable = first }
                        }
                }
                // Adding values is allowed on iPhone: running requests needs them.
                UnresolvedVariablesBar(file: file, request: request) {
                    workspace.send(ref)
                    workspace.cardTab = .response
                }
                ExpiredTokenChip(file: file, request: request)
                HStack(spacing: 10) {
                    EnvironmentPicker()
                        .buttonStyle(.bordered)
                    Spacer(minLength: 0)
                    SendButton(isRunning: workspace.isRunning) {
                        workspace.send(ref)
                        workspace.cardTab = .response
                    } stop: {
                        workspace.cancelRun()
                    }
                    .disabled(request.method == "GRPC")
                }
                Picker("Card", selection: $workspace.cardTab) {
                    ForEach(CardTab.allCases) { tab in
                        Text(tab == .data && DataBinding(request) != nil ? "Data · CSV" : tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            Divider()
            Group {
                switch workspace.cardTab {
                case .response: ResponseView()
                case .form: RequestFormView(ref: ref)
                case .data: CompactDataView(ref: ref)
                case .code: codeView(file, request)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(request.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("Copy", systemImage: "square.on.square") {
                    Button("Copy as cURL", systemImage: "terminal") { workspace.copyCurrentRequestAsCurl(includeSecrets: false) }
                    Menu("Copy Request As") {
                        ForEach(CodeLanguage.allCases) { language in
                            Button(language.rawValue) { workspace.copyCurrentRequest(as: language, includeSecrets: false) }
                        }
                    }
                    Button("Copy as cURL (Including Secrets)") { workspace.copyCurrentRequestAsCurl(includeSecrets: true) }
                }
            }
        }
        .onAppear { workspace.focus(ref) }
        .fullScreenCover(isPresented: $editingFullScreen) {
            FullScreenEditor(file: file, line: request.requestLineRange.startLine)
                .environment(workspace)
        }
    }

    /// The request's own lines, highlighted and read-only. *Edit Full Screen* is offered only in
    /// regular width (for example a large iPhone in landscape or a wide iPad window).
    private func codeView(_ file: HTTPFileDocument, _ request: HTTPRequestDefinition) -> some View {
        let lines = file.text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let start = max(0, request.range.startLine - 1)
        let end = min(lines.count, request.range.endLine)
        let block = start < end ? lines[start..<end].joined(separator: "\n") : ""
        return VStack(spacing: 0) {
            CodeEditor(text: .constant(block.trimmingCharacters(in: .newlines)), mode: .http, isEditable: false, showsGutter: false,
                       scrollKey: "card-code-\(file.url.path)-\(request.index)")
            if horizontalSizeClass == .regular {
                Divider()
                Button("Edit Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") { editingFullScreen = true }
                    .buttonStyle(.bordered)
                    .padding(10)
            } else {
                Text("Read-only here. Edit fields in Form, or the text in regular width (iPad, unfolded iPhone Duo).")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
        }
    }

    static func highlighted(_ url: String, unresolved: Set<String> = []) -> AttributedString {
        var out = AttributedString()
        var rest = url[...]
        while let open = rest.range(of: "{{"), let close = rest[open.upperBound...].range(of: "}}") {
            out += AttributedString(String(rest[..<open.lowerBound]))
            var v = AttributedString(String(rest[open.lowerBound..<close.upperBound]))
            let name = rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
            v.foregroundColor = unresolved.contains(name) ? .red : Color(nsColor: Theme.variable)
            out += v
            rest = rest[close.upperBound...]
        }
        out += AttributedString(String(rest))
        return out
    }
}

/// The whole file in the code editor, full screen (regular width only).
private struct FullScreenEditor: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    let file: HTTPFileDocument
    let line: Int

    var body: some View {
        @Bindable var file = file
        NavigationStack {
            CodeEditor(
                text: $file.text,
                mode: .http,
                requestLines: file.parsed.requests.map(\.requestLineRange.startLine),
                revealLine: workspace.revealRequest,
                onCursorLine: { if workspace.cursorLine != $0 { workspace.cursorLine = $0 } },
                onRunLine: { line in
                    if let req = file.parsed.request(atLine: line) {
                        workspace.cursorLine = line
                        workspace.run(req, in: file)
                    }
                },
                onPasteText: { workspace.httpTextForPaste($0) },
                scrollKey: "editor-" + file.url.path
            )
            .navigationTitle(file.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        file.saveNow()
                        dismiss()
                    }
                }
            }
        }
        .onAppear { workspace.reveal(line: line) }
    }
}
