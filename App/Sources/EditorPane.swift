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
        let showData = workspace.editorTab != .request && request != nil
        VStack(spacing: 0) {
            TemplatesReadOnlyBar()
            RequestBar(file: file)
            if let request {
                UnresolvedVariablesBar(file: file, request: request) { workspace.runAtCursor() }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)
                ExpiredTokenChip(file: file, request: request)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)
                if workspace.link(request, in: file) != .none {
                    SpecLinkBar(file: file, request: request)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 6)
                }
            }
            EditorTabBar(request: request, file: file)
            Divider()
            HStack(spacing: 0) {
                ZStack {
                editor(file: file, diagnostics: diagnostics, graphQL: graphQL, resolver: resolver)
                .opacity(showData ? 0 : 1)
                .allowsHitTesting(!showData)
                if showData, let request {
                    RequestTabContent(file: file, request: request, tab: workspace.editorTab)
                        .background(.background)
                }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // M14: the documentation of the operation the request sends (its folder's spec).
                if workspace.showSpecDocs, !workspace.isCompactLayout, let request, let linked = workspace.linkedOperation(request, in: file) {
                    Divider()
                    SpecDocsPanel(file: file, request: request, linked: linked)
                        .frame(width: 270)
                        .transition(.move(edge: .trailing))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            StatusBar(file: file, diagnostics: diagnostics)
        }
        #if DEBUG
        // Screenshots: `-TeapotVariablePopover fleetUrl` draws the popover's content in place
        // (a window with an open popover cannot be captured).
        .overlay(alignment: .topLeading) {
            if let name = UserDefaults.standard.string(forKey: "TeapotVariablePopover") {
                VariablePopover(names: [name], name: name)
                    .background(.background, in: .rect(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator))
                    .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
                    .fixedSize()
                    .offset(x: 90, y: 50)
            }
        }
        #endif
    }

    /// The whole file, or only the selected request's block (focused view): its real line numbers,
    /// ▶ markers, diagnostics and completion map to the file, and edits are spliced into that
    /// block only, so the rest of the file stays byte for byte as it was.
    @ViewBuilder
    private func editor(file: HTTPFileDocument, diagnostics: [EditorDiagnostic], graphQL: GraphQLModel, resolver: VariableResolver) -> some View {
        @Bindable var file = file
        let focused = workspace.focusedRequest
        let block = focused.map { RequestFocus.block(of: $0, in: file.text) }
        let toFile: (Int) -> Int = { block?.fileLine($0) ?? $0 }
        let toLocal: (Int) -> Int? = { line in block.map { $0.local(line) } ?? line }
        let offset = block?.range.location ?? 0
        CodeEditor(
            text: block == nil ? $file.text : Binding(
                get: { workspace.focusedRequest.map { RequestFocus.text(of: RequestFocus.block(of: $0, in: file.text), in: file.text) } ?? file.text },
                set: { new in
                    guard let req = workspace.focusedRequest else { file.text = new; return }
                    file.text = RequestFocus.splice(file.text, block: RequestFocus.block(of: req, in: file.text), replacement: new)
                }
            ),
            mode: .http,
            isEditable: !workspace.isTemplates,
            requestLines: file.parsed.requests.compactMap { toLocal($0.requestLineRange.startLine) },
            firstLineNumber: block?.firstLine ?? 1,
            revealLine: workspace.revealRequest.flatMap { r in toLocal(r.line).map { (line: $0, token: r.token) } },
            onCursorLine: { line in
                let fileLine = toFile(line)
                if workspace.cursorLine != fileLine { workspace.cursorLine = fileLine }
            },
            onRunLine: { line in
                if let req = file.parsed.request(atLine: toFile(line)) {
                    workspace.cursorLine = toFile(line)
                    workspace.run(req, in: file)
                }
            },
            variablePopover: { [workspace] name, close in
                AnyView(VariablePopover(names: [name], name: name, close: close).environment(workspace))
            },
            variableTooltip: { [workspace] name in workspace.variableTooltip(name) },
            revealColumn: workspace.revealColumn,
            diagnostics: diagnostics.compactMap { d in
                guard let block else { return d }
                guard let line = block.local(d.line), d.range.location >= offset else { return nil }
                var local = d
                local.line = line
                local.range.location -= offset
                return local
            },
            command: workspace.editorCommand,
            completion: { text, caret, manual in
                // Completion works on the whole file; ranges come back into the block.
                let full = block == nil ? text : file.text
                var result = graphQL.completion(fileText: full, offset: caret + offset, file: file, resolver: resolver, manual: manual)
                // M14: paths, query parameters, headers and body fields from the folder's spec.
                if result == nil, let spec = SpecCompletion.complete(text: full, offset: caret + offset, operations: workspace.specOperations(for: file)) {
                    result = EditorCompletion(items: spec.items, replaceRange: spec.replaceRange)
                }
                guard var result else { return nil }
                result.replaceRange.location -= offset
                return result.replaceRange.location >= 0 ? result : nil
            },
            onPasteText: { workspace.httpTextForPaste($0) },
            scrollKey: "editor-" + file.url.path + (focused.map { "#\($0.index)" } ?? "")
        )
        .id(file.url.path + (focused.map { "#\($0.index)" } ?? ""))
        .onChange(of: file.parsed.requests.count) { _, count in
            // The focused block was deleted: back to the file.
            if case .request(let url, let index)? = workspace.sidebarSelection, url == file.url, index >= count {
                workspace.select(.file(file.url))
            }
        }
    }
}

/// Request text or the Data tab (iteration table, CSV binding, per-row results).
private struct EditorTabBar: View {
    @Environment(Workspace.self) private var workspace
    let request: HTTPRequestDefinition?
    let file: HTTPFileDocument

    var body: some View {
        HStack(spacing: 10) {
            rawToggle
            if !workspace.editorTab.isRaw, let request {
                let content = workspace.requestTabContent(request, in: file)
                OverflowTabBar(tabs: TabBarModel.arrange(RequestTabs.tabs(content)),
                               selection: Binding(get: { workspace.editorTab.rawValue },
                                                  set: { workspace.editorTab = EditorTab(rawValue: $0) ?? .params }),
                               accessibilityDetail: { id in RequestTabs.Tab(rawValue: id).flatMap { RequestTabs.countText($0, content) } })
            } else {
                Spacer()
            }
            focusControls
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }
}

extension EditorTabBar {
    /// Raw (the `.http` text, the default) | Tabs (Params, Headers, Body, Auth, …), like the
    /// response pane's Tabs | Raw.
    var rawToggle: some View {
        Picker("View", selection: Binding(get: { workspace.editorTab.isRaw },
                                          set: { workspace.editorTab = $0 ? .request : workspace.lastRequestTab })) {
            Image(systemName: "chevron.left.forwardslash.chevron.right").help("Raw: the .http text (⌥⌘1)").tag(true)
                .accessibilityLabel("Raw")
            Image(systemName: "list.bullet.rectangle").help("Tabs: Params, Headers, Body, Auth, …").tag(false)
                .accessibilityLabel("Tabs")
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .disabled(request == nil)
    }

    /// Focused request: "Whole File". Whole file: "Run All" (and "Focus Request" when a request
    /// row is selected).
    @ViewBuilder
    var focusControls: some View {
        if workspace.focusedRequest != nil {
            Button {
                withAnimation(.snappy) { workspace.showWholeFile = true }
            } label: {
                Label("Whole File", systemImage: "doc.text")
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .help("Show the whole file (the request stays selected)")
        } else {
            if case .request? = workspace.sidebarSelection, workspace.showWholeFile {
                Button {
                    withAnimation(.snappy) { workspace.showWholeFile = false }
                } label: {
                    Label("Focus Request", systemImage: "scope")
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .help("Show only the selected request")
            }
            Button {
                workspace.runAllInFile()
            } label: {
                Label("Run All", systemImage: "forward.fill")
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .disabled(file.parsed.requests.isEmpty || workspace.isRunning)
            .help("Run all requests in \(file.name), in order (⇧⌘↩)")
            .accessibilityLabel("Run all requests in \(file.name)")
        }
    }
}

/// Figma: method + URL field with highlighted `{{variables}}` and a Send button.
private struct RequestBar: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument
    @State private var urlVariables: [String] = []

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
                            // Any {{token}} of the URL: its popover (unresolved ones first).
                            var seen = Set<String>()
                            let names = VariableResolver.variableNames(in: request.url).filter { seen.insert($0).inserted }
                            urlVariables = names.filter(unresolved.contains) + names.filter { !unresolved.contains($0) }
                        }
                        .popover(isPresented: Binding(get: { !urlVariables.isEmpty }, set: { if !$0 { urlVariables = [] } })) {
                            VariablePopover(names: urlVariables, name: urlVariables.first ?? "") { urlVariables = [] }
                                .adaptivePopoverPresentation(large: true)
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
