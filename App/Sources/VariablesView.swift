import SwiftUI
import TeapotCore

/// "Environments & Variables": every variable a request sees in an environment, where each
/// value comes from, which definition wins, and where secrets are stored.
struct VariablesView: View {
    @Environment(Workspace.self) private var workspace
    @State private var environment: String?
    @State private var selection: String?
    @State private var revealed: Set<String> = []
    @State private var adding: NewVariable?
    @State private var newEnvironment = ""
    @State private var showNewEnvironment = false

    var body: some View {
        let env = environment ?? workspace.selectedEnvironment
        let catalog = workspace.variableCatalog(environment: env)
        VStack(spacing: 0) {
            header(env: env)
            Divider()
            HStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        table(catalog, env: env)
                        UnresolvedSection(env: env) { name in
                            adding = newVariable(name, env: env)
                        }
                        GlobalsSection()
                        BuiltInsSection()
                        Text("Resolution order: request.variables (scripts) → @variables of the .http file → this collection's environment → this collection's $shared → parent collections (their environment, then $shared) → client.global. In each folder the private file (incl. Keychain) wins over env.json.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(16)
                }
                .frame(minWidth: Platform.macMin(560), maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                VariableInspector(row: selection.flatMap { catalog.row($0) }, env: env, revealed: $revealed)
                    .frame(width: 300)
            }
            Divider()
            footer
        }
        .toolWindowFrame(minWidth: 900, minHeight: 520)
        .dialog(item: $adding) { item in
            AddVariableSheet(item: item, targets: targets) { v in
                workspace.addVariable(v.name, env: v.scope, folder: v.folder, value: v.value, location: v.location)
                selection = v.name
            }
        }
        .dialog(isPresented: $showNewEnvironment) {
            AddEnvironmentPage(existing: workspace.environmentNames) { name in
                workspace.addEnvironment(name)
                environment = name
            }
        }
        .onAppear {
            if let name = UserDefaults.standard.string(forKey: "TeapotSelectVariable") { selection = name }
            #if DEBUG
            // `-TeapotAddVariable password`: the Add Variable page (screenshots).
            if let name = UserDefaults.standard.string(forKey: "TeapotAddVariable") {
                adding = newVariable(name, env: env)
            }
            #endif
        }
    }

    /// A new variable of `env`, or of the current collection without an environment.
    private func newVariable(_ name: String = "", env: String?) -> NewVariable {
        var v = NewVariable(name: name, scope: env ?? EnvironmentSet.sharedKey)
        if env == nil { v.folder = workspace.envScopeFolder }
        return v
    }

    /// The environments of the collection, then the collection and each parent folder.
    private var targets: [(target: VariableTarget, title: String)] {
        workspace.environmentNames.map { (VariableTarget(env: $0, folder: nil), "Environment “\($0)”") }
            + workspace.collectionFolders.map {
                (VariableTarget(env: EnvironmentSet.sharedKey, folder: $0),
                 workspace.collectionTitle($0) + ($0.isEmpty ? "" : " · \($0)/"))
            }
    }

    private func header(env: String?) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Variables").font(.title3.weight(.semibold)).foregroundStyle(.primary)
                Text("Shared values are committed. Secrets live in the private file or the Keychain and never reach git.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                // Env files apply per directory: say which collection and files apply.
                Text(workspace.envScopeFolder.isEmpty ? "Opened folder" : "\(workspace.collectionTitle(workspace.envScopeFolder)) · \(workspace.envScopeFolder)/")
                    .fontWeight(.semibold)
                    + Text(" · " + workspace.environmentSourceDescription)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .layoutPriority(1)
            Spacer()
            let picker = Picker("Environment", selection: Binding(get: { env }, set: { environment = $0 })) {
                Text("$shared only").tag(String?.none)
                ForEach(workspace.environmentNames, id: \.self) { Text($0).tag(String?.some($0)) }
            }
            // Many environments (a subfolder's plus the root's) do not fit a segmented control.
            if workspace.environmentNames.count > 4 {
                picker.pickerStyle(.menu).fixedSize()
            } else {
                picker.pickerStyle(.segmented).fixedSize()
            }
            Button("Environment", systemImage: "plus") { showNewEnvironment = true }
                .help("Add an environment to http-client.env.json")
            Button("Variable", systemImage: "plus") {
                adding = newVariable(env: env)
            }
            .buttonStyle(.glassProminent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private static let columns = [
        ZebraColumn(title: "Name", width: 150),
        ZebraColumn(title: "Value"),
        ZebraColumn(title: "Source", width: 125),
        ZebraColumn(title: "Scope", width: 110),
    ]

    @ViewBuilder
    private func table(_ catalog: VariableCatalog, env: String?) -> some View {
        if catalog.rows.isEmpty {
            ContentUnavailableView("No variables", systemImage: "curlybraces",
                                   description: Text("Add one, or create http-client.env.json in the folder."))
        } else {
            ZebraTable(columns: Self.columns) {
                ForEach(Array(catalog.rows.enumerated()), id: \.element.id) { i, row in
                    ZebraRow(index: i, columns: Self.columns) { column in
                        cell(column, row: row)
                    }
                    .background(selection == row.name ? Color.accentColor.opacity(0.14) : .clear)
                    .contentShape(Rectangle())
                    .onTapGesture { selection = row.name }
                    .contextMenu { contextMenu(row, env: env) }
                }
            }
        }
    }

    @ViewBuilder
    private func cell(_ column: ZebraColumn, row: VariableCatalog.Row) -> some View {
        let w = row.winner
        switch column.title {
        case "Name":
            HStack(spacing: 5) {
                Text(row.name)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color(nsColor: Theme.headerName))
                    .lineLimit(1)
                if row.isSecret {
                    Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary)
                }
            }
        case "Value":
            VariableValueCell(candidate: w, revealed: revealed.contains(row.name)) { value in
                workspace.updateVariable(row.name, env: w.scope, folder: w.folder, value: value)
            }
        case "Source":
            HStack(spacing: 4) {
                SourceLabel(candidate: w)
                if row.candidates.count > 1 {
                    Text("+\(row.candidates.count - 1)")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 4)
                        .background(.quaternary, in: .capsule)
                        .help("Overrides " + row.candidates.dropFirst().map { "\($0.source.rawValue) (\(workspace.scopeTitle($0)))" }.joined(separator: ", "))
                }
            }
        default:
            Text(workspace.scopeTitle(w)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                .help(w.folder.map { $0.isEmpty ? "Opened folder" : "\($0)/" } ?? w.scope)
        }
    }

    @ViewBuilder
    private func contextMenu(_ row: VariableCatalog.Row, env: String?) -> some View {
        let w = row.winner
        Button(revealed.contains(row.name) ? "Hide Value" : "Reveal Value") { toggleReveal(row.name) }
        if w.source == .privateEnv || w.source == .publicEnv {
            Button("Move to Keychain") { workspace.moveToKeychain(row.name, env: w.scope, folder: w.folder, synchronizable: false) }
        }
        if w.source == .keychain {
            Button("Move to Private File") { workspace.moveToPrivateFile(row.name, env: w.scope, folder: w.folder) }
        }
        if [.privateEnv, .publicEnv, .keychain].contains(w.source) {
            Divider()
            Button("Delete \(row.name) from \(workspace.scopeTitle(w))", role: .destructive) {
                workspace.removeVariable(row.name, env: w.scope, folder: w.folder)
            }
        }
        if w.source == .global {
            Button("Clear Global", role: .destructive) { workspace.clearGlobal(row.name) }
        }
    }

    private func toggleReveal(_ name: String) {
        if revealed.contains(name) { revealed.remove(name) } else { revealed.insert(name) }
    }

    private var footer: some View {
        let plain = workspace.envStore.privatePlainValues
        return HStack(spacing: 10) {
            if let error = workspace.variablesError ?? workspace.environmentError {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).lineLimit(2)
            } else if plain.isEmpty {
                Label("No plain secrets in http-client.private.env.json", systemImage: "checkmark.shield.fill")
                    .foregroundStyle(Theme.statusColor(200))
            } else {
                Label("\(plain.count) plain value\(plain.count == 1 ? "" : "s") in http-client.private.env.json", systemImage: "doc.badge.ellipsis")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !plain.isEmpty {
                Button("Move All to Keychain", systemImage: "key.fill") { workspace.moveAllPrivateValuesToKeychain() }
                    .help("Values go to the Keychain; the file keeps {\"keychain\": true} references")
            }
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .frame(height: 40)
    }
}

/// Source with an icon (env.json / private / Keychain / …).
struct SourceLabel: View {
    let candidate: VariableCatalog.Candidate

    var body: some View {
        let (icon, text): (String, String) = switch candidate.source {
        case .publicEnv: ("doc.text", "env.json")
        case .privateEnv: ("eye.slash", "private.env.json")
        case .keychain: ("key.fill", candidate.synchronizable ? "iCloud Keychain" : "Keychain")
        case .global: ("globe", "client.global")
        case .fileVariable: ("at", "file @var")
        case .script: ("curlybraces", "script")
        }
        Label(text, systemImage: icon)
            .font(.caption)
            .foregroundStyle(candidate.error != nil ? .orange : .secondary)
            .lineLimit(1)
            .help(candidate.error ?? text)
    }
}

/// Value cell: editable for env-file and Keychain values, masked for secrets.
private struct VariableValueCell: View {
    let candidate: VariableCatalog.Candidate
    let revealed: Bool
    let commit: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    private var editable: Bool { [.publicEnv, .privateEnv, .keychain].contains(candidate.source) }
    private var masked: Bool { (candidate.source == .keychain || candidate.source == .privateEnv) && !revealed }

    var body: some View {
        Group {
            if let error = candidate.error, candidate.value == nil {
                Text(error).font(.caption).foregroundStyle(.orange)
            } else if !editable {
                Text(candidate.value ?? "").font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
            } else if masked {
                SecureField("value", text: $text)
                    .codeInput()
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .focused($focused)
                    .onSubmit { commit(text) }
            } else {
                TextField("value", text: $text)
                    .codeInput()
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Color(nsColor: Theme.jsonString))
                    .focused($focused)
                    .onSubmit { commit(text) }
            }
        }
        .onAppear { text = candidate.value ?? "" }
        .onChange(of: candidate.value) { _, v in if !focused { text = v ?? "" } }
        .onChange(of: focused) { _, f in
            if !f, text != (candidate.value ?? "") { commit(text) }
        }
    }
}

/// Full-width, multi-line editor for the winning value in the inspector – the table cell is too narrow
/// for long values (URLs, tokens, JSON).
private struct VariableValueEditor: View {
    let candidate: VariableCatalog.Candidate
    let revealed: Bool
    let commit: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    private var masked: Bool { (candidate.source == .keychain || candidate.source == .privateEnv) && !revealed }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("VALUE").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Group {
                if masked {
                    SecureField("value", text: $text)
                        .onSubmit { commit(text) }
                } else {
                    TextField("value", text: $text, axis: .vertical)
                        .lineLimit(1...10)
                        .foregroundStyle(Color(nsColor: Theme.jsonString))
                }
            }
            .codeInput()
            .textFieldStyle(.plain)
            .font(.system(size: 12.5, design: .monospaced))
            .focused($focused)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: .rect(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(focused ? Color.accentColor : .clear, lineWidth: 1))
        }
        .onAppear { text = candidate.value ?? "" }
        .onChange(of: candidate.value) { _, v in if !focused { text = v ?? "" } }
        .onChange(of: focused) { _, f in
            if !f, text != (candidate.value ?? "") { commit(text) }
        }
        .onDisappear { if text != (candidate.value ?? "") { commit(text) } }
    }
}

/// Right column: the resolution chain of the selected variable and storage actions.
private struct VariableInspector: View {
    @Environment(Workspace.self) private var workspace
    let row: VariableCatalog.Row?
    let env: String?
    @Binding var revealed: Set<String>
    @State private var iCloud = false

    var body: some View {
        if let row {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text(row.name).font(.system(size: 15, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Color(nsColor: Theme.headerName))
                        if row.isSecret {
                            Text("SECRET").font(.caption2.weight(.bold)).foregroundStyle(.red)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(.red.opacity(0.12), in: .rect(cornerRadius: 4))
                        }
                        Spacer()
                        Button(revealed.contains(row.name) ? "Hide" : "Reveal", systemImage: revealed.contains(row.name) ? "eye.slash" : "eye") {
                            if revealed.contains(row.name) { revealed.remove(row.name) } else { revealed.insert(row.name) }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Reveal or hide secret values")
                    }

                    if [.publicEnv, .privateEnv, .keychain].contains(row.winner.source), row.winner.value != nil {
                        VariableValueEditor(candidate: row.winner, revealed: revealed.contains(row.name)) { value in
                            workspace.updateVariable(row.name, env: row.winner.scope, folder: row.winner.folder, value: value)
                        }
                        .id(row.id)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("RESOLUTION").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(Array(row.candidates.enumerated()), id: \.element.id) { i, c in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: i == 0 ? "checkmark.circle.fill" : "circle.dashed")
                                    .foregroundStyle(i == 0 ? Theme.statusColor(200) : .secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        SourceLabel(candidate: c)
                                        Text(workspace.scopeTitle(c)).font(.caption).foregroundStyle(.tertiary)
                                        Spacer()
                                        Text(i == 0 ? "wins" : "overridden").font(.caption2).foregroundStyle(i == 0 ? Theme.statusColor(200) : .secondary)
                                    }
                                    Text(display(c, revealed: revealed.contains(row.name)))
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(i == 0 ? .primary : .secondary)
                                        .strikethrough(i > 0)
                                        .lineLimit(2)
                                        .textSelection(.enabled)
                                }
                            }
                            .padding(8)
                            .background(.background.secondary, in: .rect(cornerRadius: 6))
                        }
                    }

                    storage(row)

                    Label("Masked in History, Console and “Copy as cURL”. Never written to .http files.", systemImage: "checkmark.shield.fill")
                        .font(.caption)
                        .foregroundStyle(Theme.statusColor(200))
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.statusColor(200).opacity(0.1), in: .rect(cornerRadius: 6))
                        .opacity(row.isSecret || row.winner.source == .privateEnv ? 1 : 0)
                }
                .padding(14)
            }
        } else {
            ContentUnavailableView("Select a variable", systemImage: "sidebar.right",
                                   description: Text("See where its value comes from and where it is stored."))
        }
    }

    @ViewBuilder
    private func storage(_ row: VariableCatalog.Row) -> some View {
        let w = row.winner
        VStack(alignment: .leading, spacing: 8) {
            Text("STORAGE").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            switch w.source {
            case .privateEnv, .publicEnv:
                Toggle("Sync with iCloud Keychain", isOn: $iCloud).controlSize(.small)
                Button("Move to Keychain", systemImage: "key.fill") {
                    workspace.moveToKeychain(row.name, env: w.scope, folder: w.folder, synchronizable: iCloud)
                }
                Text("The file keeps {\"keychain\": true}; the value goes to the Keychain (service dev.sagan.teapot).")
                    .font(.caption).foregroundStyle(.secondary)
            case .keychain:
                Text(w.synchronizable ? "iCloud Keychain · synced to your devices" : "Keychain · this Mac only")
                    .font(.callout)
                Button("Move Back to Private File", systemImage: "doc") { workspace.moveToPrivateFile(row.name, env: w.scope, folder: w.folder) }
            case .global:
                Button("Clear Global", systemImage: "xmark.circle") { workspace.clearGlobal(row.name) }
                Text("Set by a response handler with client.global.set(); kept per folder outside it.")
                    .font(.caption).foregroundStyle(.secondary)
            case .fileVariable:
                Text("Declared in \(w.scope) with @\(row.name) = …").font(.caption).foregroundStyle(.secondary)
            case .script:
                EmptyView()
            }
            if [.privateEnv, .publicEnv, .keychain].contains(w.source) {
                Button("Delete from \(workspace.scopeTitle(w))", systemImage: "trash", role: .destructive) {
                    workspace.removeVariable(row.name, env: w.scope, folder: w.folder)
                }
            }
        }
        .controlSize(.small)
    }

    private func display(_ c: VariableCatalog.Candidate, revealed: Bool) -> String {
        if let e = c.error, c.value == nil { return e }
        guard let v = c.value else { return "—" }
        if (c.source == .keychain || c.source == .privateEnv) && !revealed { return String(repeating: "•", count: min(max(v.count, 6), 16)) }
        return v
    }
}

private struct UnresolvedSection: View {
    @Environment(Workspace.self) private var workspace
    let env: String?
    let create: (String) -> Void

    var body: some View {
        let names = workspace.unresolvedInCurrentFile
        if let file = workspace.selectedFile, !names.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Unresolved in \(file.name)", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.headline)
                    Text("in \(workspace.selectedEnvironment ?? "no environment")").font(.caption).foregroundStyle(.secondary)
                }
                FlowChips(items: names) { name in
                    HStack(spacing: 6) {
                        Text("{{\(name)}}").font(.system(size: 12, design: .monospaced))
                        Button("Create") { create(name) }.linkButtonStyle().font(.caption)
                    }
                }
            }
        }
    }
}

private struct GlobalsSection: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        let _ = workspace.obtainedTokens.count // re-render after clearing
        let globals = workspace.globals.variables.sorted { $0.key < $1.key }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Runtime · client.global").font(.headline)
                Text("Set by response handler scripts, kept per folder outside it.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !globals.isEmpty {
                    Button("Clear All") {
                        workspace.clearGlobals()
                        workspace.obtainedTokens = workspace.obtainedTokens
                    }
                    .linkButtonStyle()
                }
            }
            if globals.isEmpty {
                Text("No global values.").font(.callout).foregroundStyle(.secondary)
            } else {
                FlowChips(items: globals.map(\.key)) { name in
                    HStack(spacing: 6) {
                        Text(name).foregroundStyle(Color(nsColor: Theme.headerName))
                        Text("= " + workspace.redactor.redact(String((globals.first { $0.key == name }?.value.stringValue ?? "").prefix(24))))
                            .foregroundStyle(.secondary)
                        Button { workspace.clearGlobal(name) } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.borderless)
                            .help("Clear \(name)")
                    }
                    .font(.system(size: 12, design: .monospaced))
                }
            }
        }
    }
}

private struct BuiltInsSection: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Built-in").font(.headline)
                Text("Generated on every send.").font(.caption).foregroundStyle(.secondary)
            }
            let auth = workspace.authProfileIDs.map { "$auth.token(\"\($0)\")" }
            FlowChips(items: ["$uuid", "$timestamp", "$isoTimestamp", "$random.integer(1, 20)", "$random.email", "$env.HOME"] + auth) { name in
                Text("{{\(name)}}")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Color(nsColor: Theme.variable))
            }
        }
    }
}

/// Wrapping row of chips.
struct FlowChips<Item: Hashable, Content: View>: View {
    let items: [Item]
    @ViewBuilder var content: (Item) -> Content

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(items, id: \.self) { item in
                content(item)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.background.secondary, in: .rect(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator, lineWidth: 0.5))
            }
        }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 600
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: width, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// Where a new variable goes: an environment (its folder), or `$shared` of a collection's folder.
struct VariableTarget: Hashable {
    var env: String
    var folder: String?
}

struct NewVariable: Identifiable {
    let id = UUID()
    var name = ""
    var value = ""
    var scope: String
    /// A collection variable's folder (`scope` = `$shared`); nil = where `scope` is defined.
    var folder: String?
    var location: EnvironmentStore.Location = .publicFile

    init(name: String = "", value: String = "", scope: String) {
        self.name = name
        self.value = value
        self.scope = scope
        location = VariableCatalog.suggestedLocation(for: name)
    }

    /// No spaces, braces or quotes, and not a `$dynamic` name.
    static func isValidName(_ name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespaces)
        return !n.isEmpty && !n.hasPrefix("$") && n.rangeOfCharacter(from: CharacterSet(charactersIn: "{}\" \t")) == nil
    }
}

private struct AddVariableSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var item: NewVariable
    let targets: [(target: VariableTarget, title: String)]
    let save: (NewVariable) -> Void
    /// The location follows the name (secret-looking names go to the Keychain) until it is picked.
    @State private var locationPicked = false
    private enum Field: Hashable { case name, value }
    @FocusState private var field: Field?

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $item.name)
                    .focused($field, equals: .name)
                    .onSubmit { field = .value }
                    .font(.system(.body, design: .monospaced))
                    .codeInput(ascii: true)
                    .onChange(of: item.name) { _, name in
                        if !locationPicked { item.location = VariableCatalog.suggestedLocation(for: name) }
                    }
                if item.location == .publicFile || item.location == .privateFile {
                    TextField("Value", text: $item.value)
                        .font(.system(.body, design: .monospaced))
                        .codeInput()
                        .focused($field, equals: .value)
                        .onSubmit(submit)
                } else {
                    SecureField("Value", text: $item.value)
                        .codeInput()
                        .focused($field, equals: .value)
                        .onSubmit(submit)
                }
            } footer: {
                if !item.name.isEmpty, !NewVariable.isValidName(item.name) {
                    Text("A name has no spaces or braces and does not start with $.").foregroundStyle(.red)
                }
            }
            Section {
                Picker("Scope", selection: Binding(get: { VariableTarget(env: item.scope, folder: item.folder) },
                                                   set: { item.scope = $0.env; item.folder = $0.folder })) {
                    ForEach(targets, id: \.target) { Text($0.title).tag($0.target) }
                }
                Picker("Store in", selection: Binding(get: { item.location }, set: { item.location = $0; locationPicked = true })) {
                    Text("http-client.env.json (shared, committed)").tag(EnvironmentStore.Location.publicFile)
                    Text("http-client.private.env.json (git-ignored)").tag(EnvironmentStore.Location.privateFile)
                    Text("Keychain (this device)").tag(EnvironmentStore.Location.keychain(synchronizable: false))
                    Text("iCloud Keychain").tag(EnvironmentStore.Location.keychain(synchronizable: true))
                }
            }
        }
        .formStyle(.grouped)
        .onMac { $0.frame(width: 460) }
        .navigationTitle("Add Variable")
        // A prefilled name (Add… for an unresolved variable) means the value is what is missing.
        .initialFocus($field, item.name.isEmpty ? .name : .value)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Add", action: submit).keyboardShortcut(.defaultAction).disabled(!NewVariable.isValidName(item.name))
            }
        }
    }

    private func submit() {
        guard NewVariable.isValidName(item.name) else { return }
        save(item)
        dismiss()
    }
}

/// Adds an empty environment to `http-client.env.json`.
private struct AddEnvironmentPage: View {
    @Environment(\.dismiss) private var dismiss
    let existing: [String]
    let add: (String) -> Void
    @State private var name = ""
    @FocusState private var nameFocused: Bool

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }
    private var isValid: Bool {
        !trimmed.isEmpty && trimmed != EnvironmentSet.sharedKey && !existing.contains(trimmed)
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $name, prompt: Text("staging"))
                    .font(.system(.body, design: .monospaced))
                    .codeInput(ascii: true)
                    .focused($nameFocused)
                    .onSubmit { if isValid { add(trimmed); dismiss() } }
            } footer: {
                Text(existing.contains(trimmed) ? "An environment with this name exists." : "Adds an empty environment to http-client.env.json.")
            }
        }
        .formStyle(.grouped)
        .onMac { $0.frame(width: 380) }
        .navigationTitle("Add Environment")
        .initialFocus($nameFocused, true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") { add(trimmed); dismiss() }.keyboardShortcut(.defaultAction).disabled(!isValid)
            }
        }
    }
}

/// The variables of a collection (a folder, or the folder of a spec): the environments and
/// `$shared` values of its env files and its parents', which one applies, and where it is kept.
struct CollectionVariablesSection: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.openTool) private var openTool
    let folder: String

    var body: some View {
        let catalog = workspace.variableCatalog(environment: workspace.selectedEnvironment)
        let rows = catalog.rows.filter { $0.winner.folder != nil }
        Section {
            LabeledContent("Environment") {
                Picker("Environment", selection: Binding(get: { workspace.selectedEnvironment }, set: { workspace.selectedEnvironment = $0 })) {
                    Text("No environment").tag(String?.none)
                    ForEach(workspace.environmentNames, id: \.self) { Text($0).tag(String?.some($0)) }
                }
                .labelsHidden()
                .fixedSize()
            }
            ForEach(rows) { row in
                let w = row.winner
                LabeledContent {
                    HStack(spacing: 6) {
                        Text(row.isSecret || w.source == .privateEnv ? Redactor.mask : (w.value ?? w.error ?? "—"))
                            .font(.system(size: 12, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Text(workspace.scopeTitle(w)).font(.caption).foregroundStyle(.secondary)
                        SourceLabel(candidate: w).labelStyle(.iconOnly)
                    }
                } label: {
                    Text(row.name).font(.system(size: 12, weight: .medium, design: .monospaced))
                }
                .help(workspace.envFileDescription(w))
            }
            if rows.isEmpty {
                Text("No variables yet. Values in http-client.env.json of this folder apply to every request in it and its subfolders.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button("Environments & Variables…", systemImage: "curlybraces.square") { openTool(id: "variables") }
        } header: {
            Text("Collection variables — \(folder.isEmpty ? "opened folder" : folder + "/")")
        } footer: {
            Text("http-client.env.json (committed) and http-client.private.env.json or the Keychain (never committed), as in the JetBrains HTTP Client. The environment is chosen per collection on this device.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
