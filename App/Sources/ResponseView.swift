import SwiftUI
import TeapotCore

struct ResponseView: View {
    @Environment(Workspace.self) private var workspace

    enum Tab: String, CaseIterable, Identifiable {
        case body = "Body", errors = "Errors", stream = "Stream", events = "Events", messages = "Messages", headers = "Headers",
             cookies = "Cookies", timeline = "Timeline", raw = "Raw", tests = "Tests", console = "Console", jwt = "JWT"
        var id: String { rawValue }
    }

    @Environment(\.openTool) private var openWindow

    @Environment(\.compactLayout) private var compact

    /// Kept in the workspace so it survives layout changes (iPhone Duo fold / unfold).
    /// `-TeapotResponseTab Tests` preselects a tab (used for screenshots).
    private var tab: Tab {
        get { Tab(rawValue: workspace.responseTab) ?? .body }
        nonmutating set { workspace.responseTab = newValue.rawValue }
    }
    @State private var pretty = true
    /// Right-click "Save to Variable…" on a JSON value: the path and the name being typed.
    @State private var savePath: [TestAuthoring.PathSegment]?
    @State private var saveName = ""

    var body: some View {
        VStack(spacing: 0) {
            if workspace.results.count > 1 {
                IterationsList()
                Divider()
            }
            if workspace.isStreaming {
                GraphQLStreamView(messages: workspace.liveStream, isLive: true, onStop: { workspace.cancelRun() })
            } else if workspace.isRunning && workspace.isWebSocketRunning {
                WebSocketView(messages: workspace.liveWebSocket, isLive: true,
                              onSend: { workspace.streamControl?.send($0) },
                              onSendData: { workspace.streamControl?.send($0) },
                              onSendFile: { workspace.sendWebSocketFile() },
                              onStop: { workspace.cancelRun() })
            } else if workspace.isRunning && !workspace.liveEvents.isEmpty {
                ServerEventsView(events: workspace.liveEvents, isLive: true, onStop: { workspace.cancelRun() })
            } else if let result = workspace.selectedResult {
                header(result)
                Divider()
                Group {
                    if showsRaw(result), let r = result.response {
                        rawView(r)
                    } else {
                        content(result)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else if let error = workspace.runError {
                ContentUnavailableView {
                    Label("Request failed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error).textSelection(.enabled)
                }
            } else if workspace.isRunning {
                ProgressView("Brewing…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "No response yet",
                    systemImage: "cup.and.saucer",
                    description: Text("Run a request with ⌘↩, the ▶ marker in the gutter, or all requests with ⇧⌘↩.")
                )
            }
        }
        // Top-aligned: the status row sits under the toolbar like the request's URL bar, the
        // content fills the rest (a short tab used to float in the middle of the column).
        .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .overlay(alignment: .top) {
            if workspace.isRunning && !workspace.results.isEmpty {
                ProgressView().progressViewStyle(.linear).frame(height: 2)
            }
        }
    }

    // MARK: Header

    private func header(_ result: ExchangeResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let r = result.response {
                summary(r, graphQL: result.graphQL)
            } else if result.stream != nil || result.webSocket != nil {
                EmptyView()
            } else if let error = result.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.callout)
                    .textSelection(.enabled)
                    .lineLimit(4)
            }
            if let scriptError = result.scriptError, result.response != nil {
                Label("Response handler: \(scriptError.description)", systemImage: "curlybraces")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .help(scriptError.description)
            }
            HStack(spacing: 8) {
                if showsRaw(result) {
                    Text("Raw response").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                } else if compact {
                    // iPhone: a menu, as before.
                    tabPicker(result).pickerStyle(.menu).fixedSize()
                } else {
                    // DevTools-style: as many tabs as fit, the rest under "»" (never a collapsed popup).
                    OverflowTabBar(tabs: TabBarModel.arrange(tabSpecs(result)),
                                   selection: Binding(get: { effectiveTab(result).rawValue },
                                                      set: { tab = Tab(rawValue: $0) ?? .body }),
                                   accessibilityDetail: { accessibilityDetail(Tab(rawValue: $0), result: result) })
                }
                Spacer(minLength: 0)
                if !showsRaw(result), effectiveTab(result) == .body, let response = result.response,
                   response.isJSON || FormURLEncoded.isFormURLEncoded(response.contentType)
                    || MarkupFormatter.dialect(contentType: response.contentType, body: String(decoding: response.body.prefix(512), as: UTF8.self)) != nil {
                    Toggle("Pretty", isOn: $pretty)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .fixedSize()
                }
                if result.response != nil, result.stream == nil, result.webSocket == nil {
                    rawToggle
                }
            }
            // Unresolved variables are shown next to the request (request bar / card), for the
            // current request only, not over the response.
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func tabPicker(_ result: ExchangeResult) -> some View {
        Picker("Response view", selection: Binding(get: { effectiveTab(result) }, set: { tab = $0 })) {
            ForEach(availableTabs(result)) { t in
                Text(title(for: t, result: result)).tag(t)
            }
        }
        .labelsHidden()
    }

    private func availableTabs(_ result: ExchangeResult) -> [Tab] {
        if result.stream != nil { return [.stream, .console] }
        if result.webSocket != nil { return [.messages, .tests, .console] }
        return Tab.allCases.filter { t in
            switch t {
            case .jwt: !(result.response?.jwtCandidates.isEmpty ?? true)
            case .errors: result.graphQL != nil
            case .stream, .messages, .raw: false
            case .events: result.response?.events != nil
            case .timeline: result.response?.timeline != nil
            default: true
            }
        }
    }

    private func effectiveTab(_ result: ExchangeResult) -> Tab {
        let tabs = availableTabs(result)
        return tabs.contains(tab) ? tab : tabs[0]
    }

    /// Status, time and size always stay on the first row; the badges (contract check, GraphQL,
    /// JWT, redirects) share it when the pane is wide and move to a second, truncating row when it
    /// is narrow. Nothing is squeezed: a squeezed status pill used to wrap into a tall glass capsule
    /// that floated over the request pane on iPad.
    private func summary(_ r: HTTPResponseRecord, graphQL: [GQLResponse]?) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                metrics(r)
                badges(r, graphQL: graphQL)
                Spacer(minLength: 8)
                copyMenu(r)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    metrics(r)
                    Spacer(minLength: 8)
                    copyMenu(r)
                }
                HStack(spacing: 8) { badges(r, graphQL: graphQL) }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipped()
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .labelStyle(.titleAndIcon)
    }

    private func metrics(_ r: HTTPResponseRecord) -> some View {
        HStack(spacing: 12) {
            StatusPill(code: r.statusCode, text: "\(r.statusCode) \(r.reasonPhrase)")
            Label(Format.duration(r.duration), systemImage: "clock")
                .help("Total time")
                .fixedSize()
            Label(Format.size(r.totalSize), systemImage: "arrow.down.circle")
                .help("Body \(Format.size(r.bodySize)) + headers \(Format.size(r.headersSize))")
                .fixedSize()
        }
        .lineLimit(1)
    }

    @ViewBuilder
    private func badges(_ r: HTTPResponseRecord, graphQL: [GQLResponse]?) -> some View {
        if let graphQL {
            GraphQLResponseBadges(responses: graphQL)
        }
        ContractBadge(response: r)
        if !r.jwtCandidates.isEmpty {
            Button {
                tab = .jwt
            } label: {
                Label("JWT", systemImage: "key.viewfinder")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color(nsColor: Theme.variable))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Color(nsColor: Theme.variable).opacity(0.12), in: .capsule)
                    .fixedSize()
            }
            .buttonStyle(.plain)
            .help("The response contains \(r.jwtCandidates.count) JWT-looking token(s) — inspect them")
        }
        if !r.redirects.isEmpty {
            Label("\(r.redirects.count)", systemImage: "arrow.triangle.turn.up.right.diamond")
                .fixedSize()
                .help("Redirects:\n" + r.redirects.map(\.absoluteString).joined(separator: "\n"))
        }
    }

    private func copyMenu(_ r: HTTPResponseRecord) -> some View {
        Menu {
            Button("Copy as cURL (Including Secrets)") {
                Platform.copy(r.request.curlCommand)
            }
            Divider()
            ForEach(CodeLanguage.allCases.filter { $0 != .curl }) { language in
                Button("Copy as \(language.rawValue)") {
                    workspace.copy(CodeExporter.generate(r.request, language: language, redactor: workspace.redactor, includeSecrets: false))
                }
            }
        } label: {
            Text(compact ? "cURL" : "Copy as cURL")
        } primaryAction: {
            Platform.copy(r.request.curlCommand(redactor: workspace.redactor))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Credentials and secret variables are masked; the menu copies them unmasked")
    }

    /// Plain names; counts go to VoiceOver and the tab's own subtitle, signals to a dot.
    private func title(for tab: Tab, result: ExchangeResult) -> String { tab.rawValue }

    private func accessibilityDetail(_ tab: Tab?, result: ExchangeResult) -> String? {
        switch tab {
        case .headers: result.response.map { "\($0.headers.count) headers" }
        case .cookies: result.response.map { "\($0.cookies.count) cookies" }
        case .tests:
            {
                let all = workspace.results.flatMap(\.tests)
                return all.isEmpty ? "no tests" : "\(all.filter(\.passed).count) of \(all.count) passed"
            }()
        case .console: "\(workspace.results.reduce(0) { $0 + $1.console.count }) lines"
        case .jwt: "\(result.response?.jwtCandidates.count ?? 0) tokens"
        default: nil
        }
    }

    /// The tabs with their content state (`TabBarModel`): Body, Headers, Cookies pinned; Timeline,
    /// Tests, Console, JWT after them, those with content first. Raw is a view, not a tab.
    private func tabSpecs(_ result: ExchangeResult) -> [TabBarModel.Tab] {
        typealias T = TabBarModel.Tab
        let tests = workspace.results.flatMap(\.tests)
        let console = workspace.results.flatMap(\.console)
        let consoleSignal: TabBarModel.Indicator? = console.contains { $0.kind != .log } ? .amber : nil
        let testsSignal: TabBarModel.Indicator? = tests.isEmpty ? nil : tests.allSatisfy(\.passed) ? .green : .red
        let testsTab = T(id: Tab.tests.rawValue, group: .dynamic, hasContent: !tests.isEmpty, enabledWhenEmpty: true, indicator: testsSignal)
        let consoleTab = T(id: Tab.console.rawValue, group: .dynamic, hasContent: !console.isEmpty, indicator: consoleSignal,
                           emptyHint: "No console output")
        if let log = result.stream {
            return [T(id: Tab.stream.rawValue, group: .core, hasContent: !log.results.isEmpty), consoleTab]
        }
        if result.webSocket != nil {
            return [T(id: Tab.messages.rawValue, group: .core, hasContent: true), testsTab, consoleTab]
        }
        let r = result.response
        let gqlErrors = result.graphQL?.reduce(0) { $0 + $1.errors.count } ?? 0
        return [
            T(id: Tab.body.rawValue, group: .core, hasContent: r != nil, emptyHint: "No response"),
            T(id: Tab.events.rawValue, group: .core, hasContent: r?.events != nil, hiddenWhenEmpty: true),
            T(id: Tab.errors.rawValue, group: .core, hasContent: gqlErrors > 0, hiddenWhenEmpty: result.graphQL == nil,
              indicator: gqlErrors > 0 ? .red : nil, emptyHint: "No GraphQL errors"),
            T(id: Tab.headers.rawValue, group: .core, hasContent: !(r?.headers.isEmpty ?? true), emptyHint: "No response headers"),
            T(id: Tab.cookies.rawValue, group: .core, hasContent: !(r?.cookies.isEmpty ?? true), emptyHint: "No cookies in this response"),
            T(id: Tab.timeline.rawValue, group: .dynamic, hasContent: r?.timeline != nil, emptyHint: "No timeline for this exchange"),
            testsTab,
            consoleTab,
            T(id: Tab.jwt.rawValue, group: .dynamic, hasContent: !(r?.jwtCandidates.isEmpty ?? true), hiddenWhenEmpty: true,
              indicator: jwtSignal(r?.jwtCandidates ?? [])),
        ]
    }

    /// Red when a token has expired, amber when one expires within 5 minutes.
    private func jwtSignal(_ tokens: [String]) -> TabBarModel.Indicator? {
        let jwts = tokens.compactMap { try? JWT($0) }
        if jwts.contains(where: { if case .expired = $0.timeValidity() { true } else { false } }) { return .red }
        if jwts.contains(where: { ($0.expiresAt?.timeIntervalSinceNow ?? .infinity) < 300 }) { return .amber }
        return nil
    }

    // MARK: Raw view

    private func showsRaw(_ result: ExchangeResult) -> Bool {
        workspace.responseRaw && result.response != nil && result.stream == nil && result.webSocket == nil
    }

    /// Tabs | Raw: the whole message (status line, headers, body as received) instead of tabs.
    private var rawToggle: some View {
        Picker("View", selection: Binding(get: { workspace.responseRaw }, set: { workspace.responseRaw = $0 })) {
            Image(systemName: "list.bullet.rectangle").help("Tabs").tag(false)
                .accessibilityLabel("Tabs")
            Image(systemName: "doc.plaintext").help("Raw response (⌥⌘R)").tag(true)
                .accessibilityLabel("Raw")
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("Tabs or the raw response (⌥⌘R)")
        .background {
            Button("Toggle Raw Response") { workspace.responseRaw.toggle() }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .hidden()
        }
    }

    @ViewBuilder
    private func rawView(_ r: HTTPResponseRecord) -> some View {
        VStack(spacing: 0) {
            CodeEditor(text: .constant(r.rawText), mode: .plain, isEditable: false, scrollKey: scrollKey("raw"))
            let tests = workspace.results.flatMap(\.tests)
            let console = workspace.results.reduce(0) { $0 + $1.console.count }
            if !tests.isEmpty || console > 0 {
                Divider()
                HStack(spacing: 12) {
                    if !tests.isEmpty {
                        let failed = tests.filter { !$0.passed }.count
                        Button(failed == 0 ? "\(tests.count) tests passed" : "\(failed) of \(tests.count) tests failed") {
                            workspace.responseRaw = false
                            tab = .tests
                        }
                        .foregroundStyle(failed == 0 ? .green : .red)
                    }
                    if console > 0 {
                        Button("\(console) console lines") {
                            workspace.responseRaw = false
                            tab = .console
                        }
                    }
                    Spacer()
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            }
        }
    }

    private func inspect(_ token: String) {
        workspace.jwtInput = token
        openWindow(id: "jwt")
    }

    // MARK: Content

    @ViewBuilder
    private func content(_ result: ExchangeResult) -> some View {
        switch effectiveTab(result) {
        case .stream:
            if let log = result.stream {
                GraphQLStreamView(messages: log.messages, log: log)
            }
        case .errors:
            GraphQLErrorsView(result: result, responses: result.graphQL ?? [])
        case .messages:
            if let log = result.webSocket {
                WebSocketView(messages: log.messages, log: log)
            }
        case .events:
            ServerEventsView(events: result.response?.events ?? [], stopped: result.response?.streamStopped ?? false)
        case .cookies:
            if let r = result.response {
                ResponseCookiesView(response: r, redactor: workspace.redactor)
            }
        case .timeline:
            if let timeline = result.response?.timeline {
                TimelineView(timeline: timeline)
            }
        case .body, .headers, .raw:
            if let r = result.response {
                responseContent(r)
            } else {
                ContentUnavailableView("No response", systemImage: "exclamationmark.triangle",
                                       description: Text(result.error ?? "The request was not sent."))
            }
        case .tests:
            TestsList()
        case .console:
            ConsoleList()
        case .jwt:
            if let tokens = result.response?.jwtCandidates, !tokens.isEmpty {
                ResponseJWTView(tokens: tokens)
            } else {
                ContentUnavailableView("No JWT in this response", systemImage: "key.viewfinder")
            }
        }
    }

    private func responseContent(_ r: HTTPResponseRecord) -> some View {
        responseContentBody(r)
            .alert(savePath.map { "Save \(TestAuthoring.displayPath($0)) to a variable" } ?? "",
                   isPresented: Binding(get: { savePath != nil }, set: { if !$0 { savePath = nil } })) {
                TextField("Variable name", text: $saveName)
                Button("Save") {
                    let name = saveName.trimmingCharacters(in: .whitespaces)
                    if let path = savePath, !name.isEmpty, let result = workspace.selectedResult, let src = workspace.source(of: result) {
                        workspace.addTest(TestAuthoring.snippet(.saveToGlobal(path, variable: name)), to: src.request, in: src.file)
                    }
                    savePath = nil
                }
                .keyboardShortcut(.defaultAction)
                .disabled(saveName.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Cancel", role: .cancel) { savePath = nil }
            } message: {
                Text("Adds client.global.set(…) to the response handler of the request.")
            }
    }

    /// "Add Test: … Equals This Value" / "Save … to Variable…" for the JSON value under the pointer.
    private func jsonActions(_ text: String) -> (Int) -> [EditorContextAction] {
        { offset in
            guard let result = workspace.selectedResult, let src = workspace.source(of: result),
                  let hit = TestAuthoring.value(at: offset, in: text), !hit.path.isEmpty else { return [] }
            let shown = TestAuthoring.displayPath(hit.path)
            var actions = [
                EditorContextAction(title: "Add Test: \(shown) Equals This Value", systemImage: "checkmark.circle") {
                    workspace.addTest(TestAuthoring.snippet(.jsonPathEquals(hit.path, hit.value)), to: src.request, in: src.file)
                },
                EditorContextAction(title: "Add Test: \(shown) Exists", systemImage: "checkmark.circle") {
                    workspace.addTest(TestAuthoring.snippet(.jsonPathExists(hit.path)), to: src.request, in: src.file)
                },
            ]
            actions.append(EditorContextAction(title: "Save \(shown) to Variable…", systemImage: "tray.and.arrow.down") {
                saveName = TestsTabView.lastKey(hit.path)
                savePath = hit.path
            })
            return actions
        }
    }

    @ViewBuilder
    private func responseContentBody(_ r: HTTPResponseRecord) -> some View {
        switch [.errors, .stream, .events, .messages, .cookies, .timeline].contains(tab) ? .body : tab {
        case .headers:
            ScrollView {
                Text(r.headers.count == 1 ? "1 header" : "\(r.headers.count) headers")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                let columns = [ZebraColumn(title: "Name", width: 190), ZebraColumn(title: "Value")]
                ZebraTable(columns: columns) {
                    ForEach(Array(r.headers.enumerated()), id: \.offset) { i, h in
                        ZebraRow(index: i, columns: columns) { column in
                            if column.title == "Name" {
                                Text(h.name).foregroundStyle(Color(nsColor: Theme.headerName))
                            } else {
                                Text(h.value).textSelection(.enabled)
                                    .contextMenu {
                                        if let token = JWT.candidates(in: h.value).first {
                                            Button("Inspect JWT") { inspect(token) }
                                        }
                                        if let result = workspace.selectedResult, let src = workspace.source(of: result) {
                                            Button("Add Test: Header Equals", systemImage: "checkmark.circle") {
                                                workspace.addTest(TestAuthoring.snippet(.headerEquals(h.name, h.value)), to: src.request, in: src.file)
                                            }
                                            Button("Add Test: Header Is Present", systemImage: "checkmark.circle") {
                                                workspace.addTest(TestAuthoring.snippet(.headerExists(h.name)), to: src.request, in: src.file)
                                            }
                                        }
                                    }
                            }
                        }
                    }
                }
                .font(.system(size: 12, design: .monospaced))
                .padding(12)
            }
        case .raw:
            CodeEditor(text: .constant(r.rawText), mode: .plain, isEditable: false, scrollKey: scrollKey("raw"))
        default:
            if !r.isJSON, !r.body.isEmpty, let dialect = MarkupFormatter.dialect(contentType: r.contentType, body: String(decoding: r.body.prefix(512), as: UTF8.self)) {
                MarkupBodyView(response: r, dialect: dialect, pretty: pretty, scrollKey: scrollKey("markup"))
            } else if !r.isJSON, pretty, FormURLEncoded.isFormURLEncoded(r.contentType) {
                FormBodyTable(body: r.bodyText)
            } else if r.isJSON, pretty, let formatted = JSONFormatter.prettyPrint(r.body) {
                CodeEditor(text: .constant(formatted), mode: .json, isEditable: false, onInspectJWT: inspect,
                           contextActions: jsonActions(formatted), scrollKey: scrollKey("pretty"))
            } else if r.body.isEmpty {
                ContentUnavailableView("Empty body", systemImage: "doc")
            } else {
                CodeEditor(text: .constant(r.bodyText), mode: r.isJSON ? .json : .plain, isEditable: false, onInspectJWT: inspect,
                           contextActions: r.isJSON ? jsonActions(r.bodyText) : nil, scrollKey: scrollKey("body"))
            }
        }
    }
}

extension ResponseView {
    /// The response body keeps its scroll position per exchange when the layout changes.
    fileprivate func scrollKey(_ view: String) -> String {
        "response-\(workspace.selectedResult.map { String(describing: $0.id) } ?? "-")-\(view)"
    }
}


private struct StatusPill: View {
    let code: Int
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold, design: .monospaced))
            .foregroundStyle(Theme.statusColor(code))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .lineLimit(1)
            .fixedSize()
            .glassEffect(.regular.tint(Theme.statusColor(code).opacity(0.25)), in: .capsule)
            .layoutPriority(2)
    }
}

extension ExchangeResult {
    /// "#3 · 409 Conflict" for loop iterations, "Login · 200 OK" (or "Login #2 · …") for Run All.
    func label(includeName: Bool) -> String {
        let status = response.map { "\($0.statusCode) \($0.reasonPhrase)" } ?? "Error"
        let number = iteration.map { "#\($0 + 1)" }
        let head = includeName ? [requestName, number].compactMap { $0 }.joined(separator: " ") : (number ?? requestName)
        return "\(head) · \(status)"
    }
}

/// Iterations of a loop (or requests of Run All); selecting one shows its response.
private struct IterationsList: View {
    @Environment(Workspace.self) private var workspace
    @State private var failedOnly = false

    var body: some View {
        @Bindable var workspace = workspace
        let distinctRequests = Set(workspace.results.map(\.requestIndex)).count
        let includeName = workspace.isRunAll || distinctRequests > 1
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(includeName ? "Requests" : "Iterations")
                    .font(.headline)
                Text("\(workspace.results.count)")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Text("\(workspace.okCount) ok")
                    .foregroundStyle(Theme.statusColor(200))
                Text("·").foregroundStyle(.tertiary)
                Text("\(workspace.failedCount) failed")
                    .foregroundStyle(workspace.failedCount > 0 ? Theme.statusColor(500) : .secondary)
                if workspace.isRunning {
                    ProgressView().controlSize(.mini)
                }
                Toggle("Failed only", isOn: $failedOnly)
                    .checkboxToggleStyle()
                    .controlSize(.small)
                    .disabled(workspace.failedCount == 0 && !failedOnly)
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.top, 10)

            List(selection: $workspace.selectedResultID) {
                ForEach(failedOnly ? workspace.results.filter { !$0.isSuccess } : workspace.results) { result in
                    HStack(spacing: 8) {
                        Image(systemName: result.isSuccess ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(result.isSuccess ? Theme.statusColor(200) : Theme.statusColor(500))
                        Text(result.label(includeName: includeName))
                            .font(.system(size: 12, design: .monospaced))
                            .lineLimit(1)
                        if !result.loopValues.isEmpty {
                            Text(result.loopValues.joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 4)
                        if !result.tests.isEmpty {
                            Text("\(result.passedTests)/\(result.tests.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(result.failedTests > 0 ? Theme.statusColor(500) : .secondary)
                                .help("Tests passed")
                        }
                        if let r = result.response {
                            Text(Format.duration(r.duration))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tag(result.id)
                    .help(result.iteration.map { "request.iteration() = \($0)" } ?? result.requestName)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .frame(height: min(CGFloat(failedOnly ? max(workspace.failedCount, 1) : workspace.results.count) * 26 + 8, 190))
        }
    }
}

/// `client.test` results of the whole run, grouped per exchange when there are several.
private struct TestsList: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        VStack(spacing: 0) { content }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder
    private var content: some View {
        let groups = workspace.results.filter { !$0.tests.isEmpty }
        if groups.isEmpty {
            ContentUnavailableView("No tests", systemImage: "checklist",
                                   description: Text("Add checks in the request's Tests tab (⌥⌘3), or right-click a JSON value or header here."))
        } else {
            let includeName = workspace.isRunAll || Set(workspace.results.map(\.requestIndex)).count > 1
            let all = groups.flatMap(\.tests)
            let failed = all.filter { !$0.passed }.count
            HStack(spacing: 8) {
                Image(systemName: failed == 0 ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .foregroundStyle(failed == 0 ? Theme.statusColor(200) : Theme.statusColor(500))
                Text(failed == 0 ? "All \(all.count) passed" : "\(failed) failed · \(all.count - failed) passed")
                    .fontWeight(.semibold)
                if groups.count > 1 {
                    Text("in \(groups.count) requests").foregroundStyle(.secondary)
                }
                Spacer()
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .accessibilityElement(children: .combine)
            Divider()
            List {
                ForEach(groups) { result in
                    Section {
                        ForEach(result.tests) { test in
                            TestRow(test: test)
                        }
                    } header: {
                        if groups.count > 1 || result.iteration != nil {
                            Text(result.label(includeName: includeName))
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
    }
}

private struct TestRow: View {
    let test: TestResult

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: test.passed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .foregroundStyle(test.passed ? Theme.statusColor(200) : Theme.statusColor(500))
            VStack(alignment: .leading, spacing: 2) {
                Text(test.name)
                if let message = test.message, !test.passed {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(Theme.statusColor(500))
                        .textSelection(.enabled)
                }
            }
            Spacer()
            Text(Format.duration(test.duration))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
        }
    }
}

/// `client.log` output, loop warnings and script errors of the whole run.
private struct ConsoleList: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        let groups = workspace.results.filter { !$0.console.isEmpty }
        if groups.isEmpty {
            ContentUnavailableView("Console is empty", systemImage: "terminal",
                                   description: Text("client.log(…) output and script errors appear here."))
        } else {
            let includeName = workspace.isRunAll || Set(workspace.results.map(\.requestIndex)).count > 1
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(groups) { result in
                        if groups.count > 1 || result.iteration != nil {
                            Text(result.label(includeName: includeName))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.top, 6)
                        }
                        ForEach(result.console) { line in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                switch line.kind {
                                case .log: Text("›").foregroundStyle(.tertiary)
                                case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                case .error: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                                }
                                Text(line.text)
                                    .foregroundStyle(line.kind == .error ? .red : .primary)
                                    .textSelection(.enabled)
                            }
                            .font(.system(size: 12, design: .monospaced))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
        }
    }
}

/// "Matches schema" / "3 issues" for responses of an OpenAPI operation, and (M14) for responses
/// of a `.http` request that sends an operation of its folder's spec ("Status 418 not described").
private struct ContractBadge: View {
    @Environment(Workspace.self) private var workspace
    let response: HTTPResponseRecord
    @State private var showIssues = false

    var body: some View {
        if let key = workspace.lastOperationKey, let session = workspace.sessions[key],
           let check = session.contractCheck(for: response) {
            badge(title: check.title, passed: check.passed,
                  help: "Contract check against the \(check.responseKey ?? "documented") response schema") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Contract check").font(.headline)
                    Text("\(session.operation.id) → \(check.responseKey ?? "?") \(check.contentType ?? "")")
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                    if check.passed {
                        Text("The body matches the response schema.")
                    }
                    if let note = check.note { Text(note) }
                    ForEach(check.issues, id: \.self) { issue in
                        Text("• \(issue.description)").font(.caption.monospaced())
                    }
                }
            }
        } else if let result = workspace.selectedResult, let check = workspace.specResponseCheck(for: result) {
            let issues = check.issues
            let title = issues.isEmpty ? "Matches spec" : issues.count == 1 ? (issues[0].field == "status" ? "Undocumented status" : "1 spec issue") : "\(issues.count) spec issues"
            badge(title: title, passed: issues.isEmpty,
                  help: "Checked against \(check.operation.operation.id) of \(check.operation.collection.name)") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(check.operation.operation.method.uppercased()) \(check.operation.operation.path) · \(check.operation.collection.name)")
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                    if issues.isEmpty {
                        Text("The status and the body match the spec.")
                    } else {
                        SpecIssueList(title: "Response check", issues: issues)
                    }
                }
            }
        }
    }

    private func badge<Popover: View>(title: String, passed: Bool, help: String, @ViewBuilder popover: @escaping () -> Popover) -> some View {
        Button {
            showIssues.toggle()
        } label: {
            Label(title, systemImage: passed ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(passed ? Theme.statusColor(200) : .orange)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background((passed ? Theme.statusColor(200) : Color.orange).opacity(0.14), in: .capsule)
        }
        .buttonStyle(.plain)
        .help(help)
        .popover(isPresented: $showIssues) {
            popover()
                .padding(12)
                .frame(maxWidth: 460, alignment: .leading)
        }
    }
}
