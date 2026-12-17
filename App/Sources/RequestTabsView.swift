import SwiftUI
import TeapotCore

// M13: the Tabs view of the request pane (Params, Headers, Body, Auth, Cookies, JWT, Scripts,
// Data, Tests). Raw is the `.http` editor. Every edit is a minimal patch of the request's text
// (`RequestFormEditor`, `RequestAuth`, `RequestScriptEditor`); what a tab cannot edit safely is
// shown read-only with "Edit in .http".

extension Workspace {
    /// What the request has, for the request tab bar.
    func requestTabContent(_ request: HTTPRequestDefinition, in file: HTTPFileDocument) -> RequestTabs.Content {
        let form = RequestForm(text: file.text, requestIndex: request.index)
        var c = RequestTabs.Content()
        c.params = form?.query.count ?? 0
        c.headers = form?.headers.count ?? 0
        if let body = form?.body { if case .none = body {} else { c.hasBody = true } }
        let auth = RequestAuth(headers: form?.headers ?? [], tags: request.tags)
        c.hasAuth = auth != RequestAuth.none
        c.cookies = outgoingCookies(request).count
        c.jwtSignal = JWTSignal(tokens: outgoingJWTs(request, in: file).map(\.token))
        c.scripts = request.preRequestScripts.count + request.responseHandlers.count
        c.hasData = DataBinding(request) != nil
        let declared = declaredTests(of: request, in: file)
        let results = lastRuns[RowKey(url: file.url, index: request.index)]?.tests ?? []
        c.tests = results.isEmpty ? (declared.isEmpty ? .none : .defined) : (results.allSatisfy(\.passed) ? .passed : .failed)
        return c
    }

    /// Cookies the jar of the selected environment sends with the request's resolved URL.
    func outgoingCookies(_ request: HTTPRequestDefinition) -> [Cookie] {
        _ = cookieRevision
        guard let store = cookieStore, let url = URL(string: resolver.resolve(request.url).text), url.host() != nil else { return [] }
        return store.jar(for: selectedEnvironment).cookies(for: url)
    }

    /// JWTs in the resolved request: Bearer, other headers, cookies, query and JSON body fields.
    func outgoingJWTs(_ request: HTTPRequestDefinition, in file: HTTPFileDocument) -> [OutgoingJWT] {
        guard let form = RequestForm(text: file.text, requestIndex: request.index) else { return [] }
        let r = resolver
        let headers = form.headers.map { (name: r.resolve($0.name).text, value: r.resolve(knownAuthTokens(in: $0.value)).text) }
        let query = form.query.map { (name: r.resolve($0.name).text, value: r.resolve($0.value).text) }
        let body: String? = switch form.body {
        case .json(let fields): r.resolve("{" + fields.map { SpecValue.quote($0.name) + ":" + $0.rawValue }.joined(separator: ",") + "}").text
        case .text(let t): r.resolve(t).text
        case .none, .form, .readOnly: nil
        }
        return OutgoingJWT.find(headers: headers, query: query, body: body)
    }
}

extension Workspace {
    /// `{{$auth.token("id")}}` / `{{$auth.idToken("id")}}` replaced by the profile's current
    /// token (signed in, or a Mock profile's), without signing in; others are left as written.
    func knownAuthTokens(in value: String) -> String {
        guard value.contains("$auth."),
              let re = try? NSRegularExpression(pattern: #"\{\{\s*\$auth\.(token|idToken)\(\s*["']([^"']+)["']\s*\)\s*\}\}"#) else { return value }
        let ns = value as NSString
        var out = value
        for m in re.matches(in: value, range: NSRange(location: 0, length: ns.length)).reversed() {
            let isID = ns.substring(with: m.range(at: 1)) == "idToken"
            let id = ns.substring(with: m.range(at: 2))
            guard let status = authStatuses.first(where: { $0.id == id }) else { continue }
            let c = status.config
            let token = isID ? (status.token?.idToken ?? c.mockIDToken ?? c.mockToken) : (status.token?.accessToken ?? c.mockToken ?? c.mockIDToken)
            guard let token, let range = Range(m.range, in: out) else { continue }
            out.replaceSubrange(range, with: token)
        }
        return out
    }
}

/// The content of the selected request tab.
struct RequestTabContent: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument
    let request: HTTPRequestDefinition
    let tab: EditorTab

    var body: some View {
        let ref = RequestReference(fileURL: file.url, request: request)
        Group {
            switch tab {
            case .request: EmptyView()
            case .params, .headers, .body: FormTab(file: file, request: request, ref: ref, tab: tab)
            case .auth: AuthTab(file: file, request: request, ref: ref)
            case .cookies: CookiesTab(cookies: workspace.outgoingCookies(request))
            case .jwt:
                let tokens = workspace.outgoingJWTs(request, in: file)
                if tokens.isEmpty {
                    ContentUnavailableView("No JWT in this request", systemImage: "key.viewfinder")
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(tokens.map(\.locationText).joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.horizontal, 14).padding(.vertical, 6)
                        ResponseJWTView(tokens: tokens.map(\.token))
                    }
                }
            case .scripts: ScriptsTab(file: file, request: request)
            case .data: DataView(file: file, request: request)
            case .tests: TestsTabView(file: file, request: request)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// "Edit in .http": back to the Raw view, the caret on the request.
private struct EditInHTTPButton: View {
    @Environment(Workspace.self) private var workspace
    var line: Int?

    var body: some View {
        Button("Edit in .http", systemImage: "chevron.left.forwardslash.chevron.right") {
            workspace.editorTab = .request
            if let line { workspace.reveal(line: line) }
        }
        .buttonStyle(.borderless)
    }
}

// MARK: - Params, Headers, Body

private struct FormTab: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument
    let request: HTTPRequestDefinition
    let ref: RequestReference
    let tab: EditorTab
    @State private var error: String?

    static let commonHeaders = ["Accept", "Accept-Language", "Authorization", "Cache-Control", "Content-Type", "Cookie",
                                "If-Match", "If-None-Match", "Origin", "User-Agent", "X-Request-Id"]

    var body: some View {
        if let form = RequestForm(text: file.text, requestIndex: request.index) {
            Form {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                switch tab {
                case .params: params(form)
                case .headers: headers(form)
                default: bodySection(form.body)
                }
            }
            .formStyle(.grouped)
        } else {
            ContentUnavailableView("The request is no longer in the file", systemImage: "questionmark.square.dashed")
        }
    }

    private func params(_ form: RequestForm) -> some View {
        Section {
            ForEach(Array(form.query.enumerated()), id: \.offset) { i, q in
                PairRow(name: q.name, value: q.value, setName: { apply(.queryName(i, $0)) },
                        setValue: { apply(.queryValue(i, $0)) }, remove: { apply(.removeQuery(i)) })
            }
            AddPairRow(title: "Add Parameter") { apply(.addQuery(name: $0, value: $1)) }
        } header: {
            Text(form.query.isEmpty ? "Query parameters" : form.query.count == 1 ? "1 parameter" : "\(form.query.count) parameters")
        } footer: {
            Text("Kept in the URL as typed (no URL encoding), so {{variables}} stay as they are.")
        }
    }

    private func headers(_ form: RequestForm) -> some View {
        Section {
            ForEach(Array(form.headers.enumerated()), id: \.offset) { i, h in
                PairRow(name: h.name, value: h.value, setName: { apply(.headerName(i, $0)) },
                        setValue: { apply(.headerValue(i, $0)) }, remove: { apply(.removeHeader(i)) })
            }
            AddPairRow(title: "Add Header", names: Self.commonHeaders) { apply(.addHeader(name: $0, value: $1)) }
        } header: {
            Text(form.headers.isEmpty ? "Headers" : form.headers.count == 1 ? "1 header" : "\(form.headers.count) headers")
        } footer: {
            Text("Added when sent, unless set here: User-Agent, Content-Length, Host and cookies from the jar.")
        }
    }

    @ViewBuilder
    private func bodySection(_ body: RequestForm.Body) -> some View {
        switch body {
        case .none:
            Section("Body") {
                Text("No body.").foregroundStyle(.secondary)
                EditInHTTPButton(line: request.range.endLine)
            }
        case .json(let fields):
            Section {
                ForEach(Array(fields.enumerated()), id: \.offset) { i, f in
                    PairRow(name: f.name, value: f.stringValue ?? f.rawValue, valueIsJSON: f.stringValue == nil,
                            setName: { apply(.bodyFieldName(i, $0)) },
                            setValue: { apply(.bodyFieldValue(i, f.stringValue != nil ? .string($0) : .raw($0.isEmpty ? "null" : $0))) },
                            remove: { apply(.removeBodyField(i)) })
                }
                AddPairRow(title: "Add Field") { name, value in
                    let v = value.trimmingCharacters(in: .whitespaces)
                    let isJSON = ["true", "false", "null"].contains(v) || Double(v) != nil || v.hasPrefix("{") || v.hasPrefix("[")
                        || (v.hasPrefix("{{") && v.hasSuffix("}}"))
                    apply(.addBodyField(name: name, value: isJSON ? .raw(v) : .string(value)))
                }
            } header: {
                Text("JSON")
            } footer: {
                Text("{ } marks a value written as typed (numbers, true / false, null, {{variables}}, nested JSON); the others are strings.")
            }
        case .form(let fields):
            Section("Form (application/x-www-form-urlencoded)") {
                ForEach(Array(fields.enumerated()), id: \.offset) { i, f in
                    PairRow(name: f.name, value: f.value, setName: { apply(.bodyFieldName(i, $0)) },
                            setValue: { apply(.bodyFieldValue(i, .raw($0))) }, remove: { apply(.removeBodyField(i)) })
                }
                AddPairRow(title: "Add Field") { apply(.addBodyField(name: $0, value: .raw($1))) }
            }
        case .text(let text):
            Section("Text") {
                CommitTextArea(value: text) { apply(.bodyText($0)) }
            }
        case .readOnly(let text, let reason):
            Section {
                Text(text).font(.system(.caption, design: .monospaced)).textSelection(.enabled).lineLimit(20)
                EditInHTTPButton(line: request.requestLineRange.startLine)
            } header: {
                Text("Body")
            } footer: {
                Text(reason)
            }
        }
    }

    private func apply(_ edit: RequestFormEdit) {
        error = workspace.applyForm([edit], to: ref)
    }
}

/// Name and value, each written back when editing ends; a remove button.
private struct PairRow: View {
    let name: String
    let value: String
    var valueIsJSON = false
    let setName: (String) -> Void
    let setValue: (String) -> Void
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            CommitTextField(title: "Name", value: name, onCommit: setName)
                .frame(maxWidth: 200)
            CommitTextField(title: "Value", value: value, onCommit: setValue)
            if valueIsJSON {
                Text("{ }").font(.caption2.monospaced().weight(.bold)).foregroundStyle(.secondary)
                    .help("Written as typed (JSON)")
            }
            Button(action: remove) { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove \(name)")
        }
    }
}

/// A row that adds a pair (optionally with suggested names).
private struct AddPairRow: View {
    let title: String
    var names: [String] = []
    let add: (String, String) -> Void
    @State private var name = ""
    @State private var value = ""

    var body: some View {
        HStack(spacing: 8) {
            TextField("Name", text: $name, prompt: Text(title))
                .font(.system(.callout, design: .monospaced))
                .codeInput(ascii: true)
                .frame(maxWidth: 200)
            TextField("Value", text: $value)
                .font(.system(.callout, design: .monospaced))
                .codeInput(ascii: true)
                .onSubmit(commit)
            if !names.isEmpty {
                Menu {
                    ForEach(names, id: \.self) { n in Button(n) { name = n } }
                } label: {
                    Image(systemName: "text.badge.plus")
                }
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Common names")
            }
            Button(action: commit) { Image(systemName: "plus.circle") }
                .buttonStyle(.borderless)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityLabel(title)
        }
        .labelsHidden()
    }

    private func commit() {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        add(n, value)
        name = ""
        value = ""
    }
}

/// A text field that writes its value when editing ends (Return or focus moves away).
struct CommitTextField: View {
    let title: String
    let value: String
    let onCommit: (String) -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(title, text: $draft)
            .font(.system(.callout, design: .monospaced))
            .codeInput(ascii: true)
            .labelsHidden()
            .focused($focused)
            .onAppear { draft = value }
            .onChange(of: value) { _, v in if !focused { draft = v } }
            .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
            .onSubmit(commit)
            .onDisappear { commit() }
    }

    private func commit() {
        if draft != value { onCommit(draft) }
    }
}

/// A multi-line editor that writes its text when editing ends.
struct CommitTextArea: View {
    let value: String
    var minHeight: CGFloat = 140
    let onCommit: (String) -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextEditor(text: $draft)
            .font(.system(.callout, design: .monospaced))
            .codeInput(ascii: true)
            .frame(minHeight: minHeight)
            .focused($focused)
            .onAppear { draft = value }
            .onChange(of: value) { _, v in if !focused { draft = v } }
            .onChange(of: focused) { _, isFocused in if !isFocused, draft != value { onCommit(draft) } }
            .onDisappear { if draft != value { onCommit(draft) } }
    }
}

// MARK: - Auth

private struct AuthTab: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument
    let request: HTTPRequestDefinition
    let ref: RequestReference
    @State private var error: String?

    var body: some View {
        let headers = RequestForm(text: file.text, requestIndex: request.index)?.headers ?? []
        let auth = RequestAuth(headers: headers, tags: request.tags)
        Form {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            Section {
                if case .readOnly(let what) = auth {
                    LabeledContent("Type", value: what)
                    EditInHTTPButton(line: request.requestLineRange.startLine)
                } else {
                    Picker("Type", selection: Binding(get: { auth.kind ?? RequestAuth.Kind.none }, set: { set(Self.switching(auth, to: $0), headers) })) {
                        ForEach(RequestAuth.Kind.allCases) { Text($0.rawValue).tag($0) }
                    }
                    fields(auth, headers)
                }
            } footer: {
                Text(footer(auth))
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func fields(_ auth: RequestAuth, _ headers: [RequestForm.Field]) -> some View {
        switch auth {
        case .none, .readOnly:
            EmptyView()
        case .bearer(let token):
            LabeledContent("Token") { CommitTextField(title: "Token", value: token) { set(.bearer(token: $0), headers) } }
        case .basic(let u, let p):
            LabeledContent("Username") { CommitTextField(title: "Username", value: u) { set(.basic(username: $0, password: p), headers) } }
            LabeledContent("Password") { CommitTextField(title: "Password", value: p) { set(.basic(username: u, password: $0), headers) } }
        case .digest(let u, let p):
            LabeledContent("Username") { CommitTextField(title: "Username", value: u) { set(.digest(username: $0, password: p), headers) } }
            LabeledContent("Password") { CommitTextField(title: "Password", value: p) { set(.digest(username: u, password: $0), headers) } }
        case .apiKey(let h, let v):
            LabeledContent("Header") { CommitTextField(title: "Header", value: h) { set(.apiKey(header: $0, value: v), headers) } }
            LabeledContent("Value") { CommitTextField(title: "Value", value: v) { set(.apiKey(header: h, value: $0), headers) } }
        case .profile(let id):
            Picker("Profile", selection: Binding(get: { id }, set: { set(.profile(id: $0), headers) })) {
                ForEach(Array(Set(workspace.authStatuses.map(\.id) + [id])).sorted(), id: \.self) { Text($0).tag($0) }
            }
        }
    }

    private func footer(_ auth: RequestAuth) -> String {
        switch auth {
        case .none: "No Authorization header. Pick a type to add one."
        case .bearer, .profile: "Written as an Authorization: Bearer header. Use {{variables}} for secrets (Variables keeps them in the private env file or the Keychain)."
        case .basic: "Written as Authorization: Basic user password; encoded when sent."
        case .digest: "Written as Authorization: Digest user password; the first 401 challenge is answered when sent."
        case .apiKey: "Written as a header."
        case .readOnly: "Set up with lines this tab does not rewrite."
        }
    }

    /// The new auth of another type, keeping what carries over (a token stays a token).
    static func switching(_ current: RequestAuth, to kind: RequestAuth.Kind) -> RequestAuth {
        switch kind {
        case .none: return .none
        case .bearer:
            if case .bearer = current { return current }
            return .bearer(token: "{{token}}")
        case .basic: return .basic(username: "{{username}}", password: "{{password}}")
        case .digest: return .digest(username: "{{username}}", password: "{{password}}")
        case .apiKey: return .apiKey(header: "X-API-Key", value: "{{apiKey}}")
        case .profile: return .profile(id: "default")
        }
    }

    private func set(_ auth: RequestAuth, _ headers: [RequestForm.Field]) {
        let edits = auth.edits(from: headers, tags: request.tags)
        guard !edits.isEmpty else { return }
        error = workspace.applyForm(edits, to: ref)
    }
}

// MARK: - Cookies

private struct CookiesTab: View {
    let cookies: [Cookie]

    var body: some View {
        if cookies.isEmpty {
            ContentUnavailableView("No cookies", systemImage: "birthday.cake",
                                   description: Text("The cookie jar of this environment has nothing for this URL."))
        } else {
            Form {
                Section {
                    ForEach(cookies) { c in
                        LabeledContent {
                            Text(c.value).font(.system(.callout, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                                .textSelection(.enabled)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(c.name).font(.system(.callout, design: .monospaced).weight(.semibold))
                                Text(c.domain + c.path).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text(cookies.count == 1 ? "1 cookie sent" : "\(cookies.count) cookies sent")
                } footer: {
                    Text("From the cookie jar (Tools ▸ Cookie Jar). # @no-cookie-jar on the request sends none.")
                }
            }
            .formStyle(.grouped)
        }
    }
}

// MARK: - Scripts

private struct ScriptsTab: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument
    let request: HTTPRequestDefinition
    @State private var error: String?

    var body: some View {
        Form {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            section(.preRequest, title: "Pre-request script  < {% %}",
                    footer: "Runs before the request is sent: request.variables.set(…), client.global.set(…).")
            section(.responseHandler, title: "Response handler  > {% %}",
                    footer: "Runs on the response: client.test(…), client.global.set(\"token\", response.body.token).")
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func section(_ kind: RequestScript.Kind, title: String, footer: String) -> some View {
        Section {
            switch RequestScriptEditor.state(kind, request: request, text: file.text) {
            case .empty:
                CommitTextArea(value: "", minHeight: 90) { set(kind, $0) }
            case .editable(let code):
                CommitTextArea(value: code, minHeight: 120) { set(kind, $0) }
            case .readOnly(let code, let reason):
                Text(code).font(.system(.caption, design: .monospaced)).textSelection(.enabled).lineLimit(20)
                Text(reason).font(.caption).foregroundStyle(.secondary)
                EditInHTTPButton(line: request.requestLineRange.startLine)
            }
        } header: {
            Text(title)
        } footer: {
            Text(footer)
        }
    }

    private func set(_ kind: RequestScript.Kind, _ code: String) {
        guard !workspace.isTemplates else {
            error = "Templates are read-only. Use in This Folder or Copy to Folder to change them."
            return
        }
        do {
            let text = try RequestScriptEditor.set(kind, to: code, requestIndex: request.index, in: file.text)
            guard text != file.text else { return }
            file.text = text
            file.saveNow()
            error = nil
        } catch {
            self.error = String(describing: error)
        }
    }
}
