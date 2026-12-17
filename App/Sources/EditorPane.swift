import SwiftUI
import TeapotCore

struct EditorPane: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument

    var body: some View {
        @Bindable var file = file
        let resolver = workspace.resolver
        let graphQL = workspace.graphQL
        let diagnostics = graphQL.diagnostics(for: file, resolver: resolver)
        let request = workspace.currentRequest
        let showData = workspace.editorTab == .data && request != nil
        VStack(spacing: 0) {
            RequestBar(file: file)
            if let request {
                UnresolvedVariablesBar(file: file, request: request) { workspace.runAtCursor() }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)
            }
            EditorTabBar(request: request)
            Divider()
            ZStack {
            CodeEditor(
                text: $file.text,
                mode: .http,
                requestLines: file.parsed.requests.map(\.requestLineRange.startLine),
                revealLine: workspace.revealRequest,
                onCursorLine: { line in
                    if workspace.cursorLine != line { workspace.cursorLine = line }
                },
                onRunLine: { line in
                    if let req = file.parsed.request(atLine: line) {
                        workspace.cursorLine = line
                        workspace.run(req, in: file)
                    }
                },
                revealColumn: workspace.revealColumn,
                diagnostics: diagnostics,
                command: workspace.editorCommand,
                completion: { text, offset, manual in
                    graphQL.completion(fileText: text, offset: offset, file: file, resolver: resolver, manual: manual)
                },
                onPasteText: { workspace.httpTextForPaste($0) },
                scrollKey: "editor-" + file.url.path
            )
            .id(file.url)
            .opacity(showData ? 0 : 1)
            .allowsHitTesting(!showData)
            if showData, let request {
                DataView(file: file, request: request)
                    .background(.background)
            }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            StatusBar(file: file, diagnostics: diagnostics)
        }
    }
}

/// Request text or the Data tab (iteration table, CSV binding, per-row results).
private struct EditorTabBar: View {
    @Environment(Workspace.self) private var workspace
    let request: HTTPRequestDefinition?

    var body: some View {
        @Bindable var workspace = workspace
        HStack(spacing: 10) {
            Picker("Editor", selection: $workspace.editorTab) {
                Text("Request").tag(EditorTab.request)
                Label(request.flatMap(DataBinding.init).map { _ in "Data · CSV" } ?? "Data", systemImage: "tablecells").tag(EditorTab.data)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Data: the iterations of the request under the cursor (loops and # @data files)")
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }
}

/// Figma: method + URL field with highlighted `{{variables}}` and a Send button.
private struct RequestBar: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument

    var body: some View {
        let request = workspace.currentRequest
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                if let request {
                    let unresolved = workspace.unresolved(in: request, file: file)
                    MethodBadge(method: request.method)
                    Text(Self.highlighted(request.url, unresolved: Set(unresolved)))
                        .font(.system(size: 12.5, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(resolvedPreview(request))
                        .onTapGesture {
                            // A red {{token}}: add its value inline.
                            let inURL = VariableResolver.variableNames(in: request.url).filter(unresolved.contains)
                            if let first = inURL.first { workspace.inlineVariable = first }
                        }
                } else {
                    Text("Place the cursor in a request — ⌘↩ runs it")
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if let request, request.method == "GRAPHQL" {
                    GraphQLRequestControls(file: file, request: request)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(.background.secondary, in: .rect(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator, lineWidth: 0.5))

            if workspace.isRunning {
                Button(workspace.isStreaming ? "Stop Subscription" : "Stop", systemImage: "stop.fill") { workspace.cancelRun() }
                    .buttonStyle(.glass)
                    .controlSize(.large)
            } else {
                Button {
                    workspace.runAtCursor()
                } label: {
                    Label("Send", systemImage: "paperplane.fill")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(request == nil)
                .help("Run request under cursor (⌘↩)")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func resolvedPreview(_ request: HTTPRequestDefinition) -> String {
        let r = workspace.resolver.resolve(request.url)
        return r.unresolved.isEmpty ? r.text : r.text + "\nUnresolved: " + r.unresolved.joined(separator: ", ")
    }

    /// `{{variables}}` in the variable colour; unresolved ones in red.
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

private struct StatusBar: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument
    var diagnostics: [EditorDiagnostic] = []

    var body: some View {
        HStack(spacing: 10) {
            Text(file.relativePath)
            Text("Ln \(workspace.cursorLine)").monospacedDigit()
            if let r = workspace.currentRequest {
                Text(r.displayName).lineLimit(1)
                if !r.preRequestScripts.isEmpty || !r.responseHandlers.isEmpty {
                    Label(Self.scriptSummary(r), systemImage: "curlybraces")
                        .help("Scripts run in JavaScriptCore: pre-request before sending, response handlers after every response.")
                }
            }
            if !diagnostics.isEmpty {
                GraphQLDiagnosticsSummary(diagnostics: diagnostics)
            }
            if let d = file.parsed.diagnostics.first {
                Label("Line \(d.line): \(d.message)", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }
            Spacer()
            if let r = workspace.currentRequest, r.method == "GRAPHQL" {
                GraphQLSchemaStatus(file: file, request: r)
            } else {
                Text("JetBrains .http compatible").foregroundStyle(.tertiary)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 24)
    }

    static func scriptSummary(_ r: HTTPRequestDefinition) -> String {
        var parts: [String] = []
        if !r.preRequestScripts.isEmpty { parts.append("pre-request") }
        if !r.responseHandlers.isEmpty { parts.append(r.responseHandlers.count == 1 ? "handler" : "\(r.responseHandlers.count) handlers") }
        return parts.joined(separator: " + ")
    }
}
