import SwiftUI
import TeapotCore

private let paramColumns = [
    ZebraColumn.enabled,
    ZebraColumn(title: "Name", width: 190),
    ZebraColumn(title: "Value"),
    ZebraColumn(title: "Description"),
]

/// Params tab: path / query / cookie parameters of the spec plus custom query rows.
struct ParamsTable: View {
    @Bindable var session: OperationSession

    var body: some View {
        let params = session.operation.parameters.filter { $0.location != .header }
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ZebraTable(columns: paramColumns) {
                    ForEach(Array(params.enumerated()), id: \.element.id) { i, p in
                        SpecParameterRow(session: session, parameter: p, index: i)
                    }
                    ForEach(Array($session.state.extraQuery.enumerated()), id: \.element.id) { i, $row in
                        CustomRow(row: $row, index: params.count + i) {
                            session.state.extraQuery.removeAll { $0.id == row.id }
                        }
                    }
                }
                Button {
                    session.state.extraQuery.append(KeyValueRow())
                } label: { Label("Add query parameter", systemImage: "plus") }
                    .linkButtonStyle()
                Text("Arrays and objects are serialised with the parameter's style (form, deepObject, …); edit them in Form.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(14)
        }
    }
}

/// Headers tab: header parameters, headers added by auth / body (read-only) and custom rows.
struct HeadersTable: View {
    @Environment(Workspace.self) private var workspace
    @Bindable var session: OperationSession

    var body: some View {
        let params = session.operation.parameters(in: .header)
        let generated = session.generated(in: workspace).headers
        let declared = Set(params.map { $0.name.lowercased() } + session.state.extraHeaders.map { $0.name.lowercased() })
        let derived = generated.filter { !declared.contains($0.name.lowercased()) }
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ZebraTable(columns: paramColumns) {
                    ForEach(Array(params.enumerated()), id: \.element.id) { i, p in
                        SpecParameterRow(session: session, parameter: p, index: i)
                    }
                    ForEach(Array(derived.enumerated()), id: \.offset) { i, h in
                        ZebraRow(index: params.count + i, columns: paramColumns, dimmed: true) { column in
                            switch column.title {
                            case "Name": Text(h.name).font(.system(size: 12, design: .monospaced))
                            case "Value": Text(h.value).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                            case "Description": Text(Self.origin(h.name)).font(.caption).foregroundStyle(.secondary)
                            default: Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                    }
                    ForEach(Array($session.state.extraHeaders.enumerated()), id: \.element.id) { i, $row in
                        CustomRow(row: $row, index: params.count + derived.count + i) {
                            session.state.extraHeaders.removeAll { $0.id == row.id }
                        }
                    }
                }
                Button {
                    session.state.extraHeaders.append(KeyValueRow())
                } label: { Label("Add header", systemImage: "plus") }
                    .linkButtonStyle()
            }
            .padding(14)
        }
    }

    static func origin(_ name: String) -> String {
        switch name.lowercased() {
        case "authorization", "x-api-key": "from Auth"
        case "content-type": "from Body"
        case "accept": "from the response content types"
        case "cookie": "cookie parameters / Auth"
        default: "from Auth"
        }
    }
}

/// A spec parameter: enabled toggle, fixed name, value (simple types inline), description.
private struct SpecParameterRow: View {
    @Bindable var session: OperationSession
    let parameter: OpenAPIParameter
    let index: Int

    var body: some View {
        let enabled = !session.state.disabledParameters.contains(parameter.id)
        let schema = parameter.schema ?? Schema()
        let kind = OperationRequestGenerator.fieldKind(schema)
        let ctx = FormContext(session: session, errors: [:])
        ZebraRow(index: index, columns: paramColumns, dimmed: !enabled) { column in
            switch column.title {
            case "Name":
                HStack(spacing: 4) {
                    Text(parameter.name)
                        .font(.system(size: 12, design: .monospaced))
                        .strikethrough(parameter.deprecated)
                    if parameter.required { Text("*").foregroundStyle(.red) }
                    Text(parameter.location.rawValue)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                }
            case "Value":
                switch kind {
                case .array, .object:
                    let value = session.generator.parameterValue(parameter, in: session.state)
                    Text(value.map { ParameterSerializer.serialize(parameter, value: $0).joined(separator: "&") } ?? "edit in Form")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(value == nil ? .tertiary : .primary)
                        .lineLimit(1)
                case .enumeration:
                    PrimitiveInput(ctx: ctx, schema: schema, path: parameter.id, required: parameter.required, placeholder: "")
                        .controlSize(.small)
                default:
                    CellTextField(placeholder: parameter.exampleValue?.plainText ?? schema.defaultValue?.plainText ?? "",
                                  text: ctx.binding(parameter.id))
                }
            case "Description":
                Text(parameter.description.map(SpecMarkdown.text) ?? AttributedString(schema.typeLabel))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(parameter.description ?? "")
            default:
                Toggle("", isOn: Binding(
                    get: { enabled },
                    set: { on in
                        if on { session.state.disabledParameters.remove(parameter.id) } else { session.state.disabledParameters.insert(parameter.id) }
                    }
                ))
                .labelsHidden()
                .checkboxToggleStyle()
                .disabled(parameter.location == .path)
            }
        }
    }
}

/// A user-added row (all cells editable).
private struct CustomRow: View {
    @Binding var row: KeyValueRow
    let index: Int
    let onDelete: () -> Void

    var body: some View {
        ZebraRow(index: index, columns: paramColumns, dimmed: !row.enabled) { column in
            switch column.title {
            case "Name": CellTextField(placeholder: "name", text: $row.name)
            case "Value": CellTextField(placeholder: "value", text: $row.value)
            case "Description":
                HStack {
                    CellTextField(placeholder: "description", text: $row.description, monospaced: false)
                    Button(action: onDelete) { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                }
            default:
                Toggle("", isOn: $row.enabled).labelsHidden().checkboxToggleStyle()
            }
        }
    }
}

/// Auth tab: the scheme of this request (override) and the collection's defaults.
struct AuthView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.openTool) private var openWindow
    @Bindable var session: OperationSession

    var body: some View {
        let settings = workspace.settings(for: session.collection)
        let vars = settings.authVariables ?? AuthVariables()
        let effective = session.auth(in: workspace)
        let env = workspace.environments.variables(for: workspace.selectedEnvironment)
        Form {
            Section("This request") {
                SecuritySchemePicker(title: "Auth", selection: $session.state.auth, schemes: session.document.securitySchemes,
                                     inheritTitle: "Inherit from folder spec", collection: session.collection.id)
                let alternatives = AuthProfileDerivation.alternatives(for: session.operation, in: session.document)
                if alternatives.count > 1 || alternatives.contains(where: { $0.count > 1 }) {
                    LabeledContent("The spec accepts") {
                        Text(alternatives.map { $0.joined(separator: " + ") }.joined(separator: "  or  "))
                            .font(.callout.monospaced())
                    }
                }
                if let effective {
                    LabeledContent("Uses", value: "\(effective.name) (\(effective.summary))")
                    if Self.isOAuth(effective), let profile = settings.authProfile {
                        LabeledContent("Token") {
                            let status = workspace.authStatuses.first { $0.id == profile }
                            if let status {
                                Label("{{$auth.token(\"\(profile)\")}} · \(status.token == nil ? "signs in on first send" : "signed in")",
                                      systemImage: "person.badge.key.fill")
                                    .foregroundStyle(Theme.statusColor(200))
                            } else {
                                Label("profile \"\(profile)\" is not defined in \(workspace.selectedEnvironment ?? "this environment")", systemImage: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                            }
                        }
                    } else {
                        ForEach(Self.variables(for: effective, vars), id: \.self) { name in
                            LabeledContent("{{\(name)}}") {
                                if workspace.resolver.lookup(name) != nil || env[name] != nil {
                                    Label("defined in \(workspace.selectedEnvironment ?? "environment")", systemImage: "checkmark.circle.fill")
                                        .foregroundStyle(Theme.statusColor(200))
                                } else {
                                    Label("missing — add it in Variables (⌥⌘E)", systemImage: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    if Self.isOAuth(effective) {
                        Picker("Auth profile", selection: Binding(
                            get: { settings.authProfile },
                            set: { p in workspace.updateSettings(for: session.collection) { $0.authProfile = p } }
                        )) {
                            Text("None — use {{\(vars.token)}}").tag(String?.none)
                            ForEach(workspace.authProfileIDs, id: \.self) { Text($0).tag(String?.some($0)) }
                        }
                        HStack {
                            Button("Create Profile from Spec") {
                                workspace.createAuthProfile(from: effective, collection: session.collection)
                            }
                            .disabled(workspace.selectedEnvironment == nil)
                            Button("Auth Profiles…") { openWindow(id: "auth") }
                        }
                        Text("A profile is a JetBrains Security.Auth entry of the selected environment; Teapot signs in, caches the token in the Keychain and refreshes it.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text(session.operation.security == [] ? "The spec marks this operation as public." : "No Authorization is sent.")
                        .foregroundStyle(.secondary)
                }
            }

            Section("Folder spec — \(session.collection.name) (\(FolderLabel.text(workspace.specFolder(session.collection))))") {
                SecuritySchemePicker(title: "Default", selection: Binding(
                    get: { settings.authSelection },
                    set: { sel in
                        workspace.updateSettings(for: session.collection) { s in
                            switch sel {
                            case .inherit: s.authScheme = nil
                            case .none: s.authScheme = "none"
                            case .scheme(let n): s.authScheme = n
                            }
                        }
                    }
                ), schemes: session.document.securitySchemes,
                   inheritTitle: "From the spec (\(session.document.security.first?.entries.first?.name ?? "none"))",
                   collection: session.collection.id)
                variableField("Token variable", \.token, vars)
                variableField("Username variable", \.username, vars)
                variableField("Password variable", \.password, vars)
                variableField("API key variable", \.apiKey, vars)
                Text("Values come from the selected environment (keep secrets in the Keychain via Variables). These settings are saved in .teapot/collections.json.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            CollectionVariablesSection(folder: workspace.specFolder(session.collection))

            Section("Security schemes in the spec") {
                ForEach(session.document.securitySchemes) { s in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.name).font(.system(size: 12, weight: .semibold, design: .monospaced))
                        Text(Self.details(s)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if session.document.securitySchemes.isEmpty {
                    Text("None").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func variableField(_ title: String, _ key: WritableKeyPath<AuthVariables, String>, _ vars: AuthVariables) -> some View {
        TextField(title, text: Binding(
            get: { vars[keyPath: key] },
            set: { v in
                workspace.updateSettings(for: session.collection) { s in
                    var a = s.authVariables ?? AuthVariables()
                    a[keyPath: key] = v.isEmpty ? AuthVariables()[keyPath: key] : v
                    s.authVariables = a
                }
            }
        ))
        .font(.system(size: 12, design: .monospaced))
    }

    static func isOAuth(_ scheme: OpenAPISecurityScheme) -> Bool {
        switch scheme.kind {
        case .oauth2, .openIdConnect: true
        default: false
        }
    }

    static func variables(for scheme: OpenAPISecurityScheme, _ v: AuthVariables) -> [String] {
        switch scheme.kind {
        case .http(let s, _): s.lowercased() == "basic" ? [v.username, v.password] : [v.token]
        case .apiKey: [v.apiKey]
        case .oauth2, .openIdConnect: [v.token]
        default: []
        }
    }

    static func details(_ s: OpenAPISecurityScheme) -> String {
        var parts = [s.summary]
        switch s.kind {
        case .oauth2(let flows):
            for f in flows {
                var d = f.kind
                if let t = f.tokenURL { d += " · token \(t)" }
                if let a = f.authorizationURL { d += " · authorize \(a)" }
                if !f.scopes.isEmpty { d += " · scopes " + f.scopes.map(\.key).joined(separator: ", ") }
                parts.append(d)
            }
        case .openIdConnect(let url): parts.append(url)
        default: break
        }
        if let d = s.description { parts.append(d) }
        return parts.joined(separator: "\n")
    }
}

/// Body tab: content type and the generated body (raw types are edited here).
struct BodyView: View {
    @Environment(Workspace.self) private var workspace
    @Bindable var session: OperationSession

    var body: some View {
        if let requestBody = session.operation.requestBody {
            let media = session.generator.mediaType(session.state)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Picker("Content type", selection: Binding(
                        get: { media?.contentType ?? "" },
                        set: { session.state.bodyContentType = $0 }
                    )) {
                        ForEach(requestBody.content, id: \.contentType) { Text($0.contentType).tag($0.contentType) }
                    }
                    .fixedSize()
                    if let media, !media.allExamples.isEmpty {
                        Menu("Fill from example") {
                            ForEach(media.allExamples, id: \.name) { ex in
                                Button(ex.summary ?? ex.name) {
                                    if let v = ex.value { session.generator.applyBodyExample(v, to: &session.state) }
                                }
                            }
                        }
                        .fixedSize()
                    }
                    Spacer()
                    if let schema = media?.schema {
                        Text(schema.refName ?? schema.typeLabel).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                Divider()
                if let media, media.schema == nil || OperationRequestGenerator.bodyKind(media.contentType) == .raw {
                    TextEditor(text: FormContext(session: session, errors: [:]).binding("body"))
                        .font(.system(size: 12, design: .monospaced))
                        .padding(8)
                } else {
                    let text = session.generated(in: workspace).body ?? ""
                    if text.isEmpty {
                        ContentUnavailableView("Empty body", systemImage: "doc", description: Text("Fill the fields in Form."))
                    } else {
                        CodeEditor(text: .constant(text), mode: media.map { MediaTypes.isJSON($0.contentType) } == true ? .json : .plain, isEditable: false)
                    }
                    Text("Generated from the Form tab. To edit the text freely use the .http tab.")
                        .font(.caption).foregroundStyle(.secondary).padding(8)
                }
            }
        } else {
            ContentUnavailableView("No request body", systemImage: "doc", description: Text("\(session.operation.method) \(session.operation.path) takes no body."))
        }
    }
}

/// Examples tab: response examples per status and content type, and a comparison with the
/// last actual response of this operation.
struct ExamplesView: View {
    @Environment(Workspace.self) private var workspace
    let session: OperationSession
    @State private var status: String?
    @State private var contentType: String?
    @State private var exampleName: String?
    @State private var compare = false

    var body: some View {
        let responses = session.operation.responses
        if responses.isEmpty {
            ContentUnavailableView("No responses documented", systemImage: "doc.text.magnifyingglass")
        } else {
            let response = responses.first { $0.status == status } ?? responses[0]
            let media = response.content.first { $0.contentType == contentType } ?? response.content.first
            VStack(alignment: .leading, spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(responses) { r in
                            Button {
                                status = r.status
                                contentType = nil
                                exampleName = nil
                            } label: {
                                Text(r.status)
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Self.color(r.status))
                                    .padding(.horizontal, 9).padding(.vertical, 3)
                                    .background(Self.color(r.status).opacity(r.status == response.status ? 0.22 : 0.08), in: .capsule)
                            }
                            .buttonStyle(.plain)
                            .help(r.description ?? "")
                        }
                    }
                    .padding(12)
                }
                Divider()
                HStack(spacing: 10) {
                    Text(SpecMarkdown.text(response.description ?? "")).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    if response.content.count > 1 {
                        Picker("Content type", selection: Binding(get: { media?.contentType ?? "" }, set: { contentType = $0; exampleName = nil })) {
                            ForEach(response.content, id: \.contentType) { Text($0.contentType).tag($0.contentType) }
                        }
                        .labelsHidden().fixedSize()
                    } else if let media {
                        Text(media.contentType).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    if let media, media.allExamples.count > 1 {
                        Picker("Example", selection: Binding(get: { exampleName ?? media.allExamples[0].name }, set: { exampleName = $0 })) {
                            ForEach(media.allExamples, id: \.name) { Text($0.summary ?? $0.name).tag($0.name) }
                        }
                        .labelsHidden().fixedSize()
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                Divider()
                if let media {
                    let (example, generated) = Self.example(media, name: exampleName)
                    if generated {
                        Label("No example in the spec — generated from the schema", systemImage: "wand.and.stars")
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.horizontal, 12).padding(.top, 6)
                    }
                    CodeEditor(text: .constant(example.map { $0.string ?? $0.json(pretty: true) } ?? ""), mode: media.isJSON ? .json : .plain, isEditable: false)
                        .frame(minHeight: 120)
                    compareSection(expected: example, media: media)
                } else {
                    ContentUnavailableView("No body", systemImage: "doc", description: Text(response.description ?? ""))
                }
            }
        }
    }

    static func example(_ media: OpenAPIMediaType, name: String?) -> (SpecValue?, Bool) {
        if let e = media.allExamples.first(where: { $0.name == name }) ?? media.allExamples.first, let v = e.value { return (v, false) }
        if let schema = media.schema { return (SchemaSampler.sample(schema), true) }
        return (nil, false)
    }

    static func color(_ status: String) -> Color {
        if let code = Int(status) { return Theme.statusColor(code) }
        if let first = status.first, let d = Int(String(first)) { return Theme.statusColor(d * 100) }
        return .secondary
    }

    @ViewBuilder
    private func compareSection(expected: SpecValue?, media: OpenAPIMediaType) -> some View {
        let actual = workspace.lastOperationKey == session.key ? workspace.response : nil
        Divider()
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle("Compare with actual", isOn: $compare)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(actual == nil)
                if let actual {
                    Text("\(actual.statusCode) \(actual.reasonPhrase)").font(.caption.monospaced()).foregroundStyle(Theme.statusColor(actual.statusCode))
                } else {
                    Text("Send the request to compare.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if compare, let actual {
                let value = try? SpecValue.parseJSON(actual.bodyText)
                if let value, let expected {
                    let diffs = StructuralDiff.compare(expected: expected, actual: value)
                    let check = session.contractCheck(for: actual)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            if let check {
                                Label(check.title, systemImage: check.passed ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(check.passed ? Theme.statusColor(200) : .orange)
                                ForEach(check.issues, id: \.self) { Text("• " + $0.description).font(.caption.monospaced()) }
                            }
                            Text(diffs.isEmpty ? "Same structure as the example" : "\(diffs.count) structural differences from the example")
                                .font(.caption.weight(.semibold)).padding(.top, 4)
                            ForEach(diffs, id: \.self) { d in
                                Text("• " + d.description).font(.caption.monospaced())
                                    .foregroundStyle(d.kind == .missing ? .orange : .secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 180)
                } else {
                    Text("The actual body is not JSON.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
    }
}

/// Security schemes of a spec grouped by kind (OAuth 2 / OpenID Connect, Bearer, API key, other),
/// each with its icon and a short name; the flows are a secondary line. The button shows only the
/// icon and name of the choice; the scheme chosen last for this spec comes first.
struct SecuritySchemePicker: View {
    let title: String
    @Binding var selection: AuthSelection
    let schemes: [OpenAPISecurityScheme]
    let inheritTitle: String
    /// Collection id: the recently used scheme is remembered per spec.
    let collection: String

    private var recentKey: String { "TeapotRecentAuthScheme." + collection }

    var body: some View {
        let groups = SecuritySchemeMenu.groups(schemes, recent: UserDefaults.standard.string(forKey: recentKey))
        LabeledContent(title) {
            Menu {
                Picker(title, selection: Binding(get: { selection }, set: { sel in
                    selection = sel
                    if case .scheme(let n) = sel { UserDefaults.standard.set(n, forKey: recentKey) }
                })) {
                    Label(inheritTitle, systemImage: "arrow.turn.left.up").tag(AuthSelection.inherit)
                    Label("No auth", systemImage: "lock.open").tag(AuthSelection.none)
                    ForEach(groups) { group in
                        Section(group.category.title) {
                            ForEach(group.items) { item in
                                Label {
                                    Text(item.label)
                                    if let d = item.detail { Text(d) }
                                } icon: {
                                    Image(systemName: group.category.symbol)
                                }
                                .tag(AuthSelection.scheme(item.name))
                            }
                        }
                    }
                }
                .pickerStyle(.inline)
            } label: {
                current
            }
            .fixedSize()
        }
    }

    @ViewBuilder
    private var current: some View {
        switch selection {
        case .inherit: Label(inheritTitle, systemImage: "arrow.turn.left.up")
        case .none: Label("No auth", systemImage: "lock.open")
        case .scheme(let name):
            if let item = SecuritySchemeMenu.item(named: name, in: schemes) {
                Label(item.label, systemImage: item.category.symbol).help(name)
            } else {
                Label(name, systemImage: "questionmark.circle")
            }
        }
    }
}
