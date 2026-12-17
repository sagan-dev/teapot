import SwiftUI
import TeapotCore

extension Workspace {
    /// The popover model of `{{name}}` for the current request and environment.
    func inspectVariable(_ name: String) -> VariableInspection {
        let file = selectedFile
        let request = currentRequest
        func catalog(_ env: String?) -> VariableCatalog {
            VariableCatalog.build(environment: env, store: envStore(for: env), secrets: secrets,
                                  fileVariables: file?.parsed.variables ?? [:], fileName: file?.name, globals: globals.variables)
        }
        return VariableInspection.inspect(name: name, request: request, file: file?.parsed, catalog: catalog(selectedEnvironment),
                                          selected: selectedEnvironment,
                                          environments: environmentNames.map { ($0, catalog($0)) })
    }

    /// Hover text of a `{{token}}`: its value, masked when secret.
    func variableTooltip(_ name: String) -> String {
        let i = inspectVariable(name)
        guard let value = i.value else {
            return i.origin == .unresolved ? "{{\(name)}} is not defined — click to add" : "{{\(name)}} — click for details"
        }
        return "\(name) = " + (i.isSecret ? "••••••" : String(value.prefix(80)))
    }

    /// Writes a new value to where the variable comes from (env file, private file, Keychain or
    /// `client.global` for this session).
    func setVariableValue(_ inspection: VariableInspection, to value: String) {
        guard case .defined(let c) = inspection.origin else { return }
        if c.source == .global {
            globals.set(inspection.name, .string(value))
            obtainedTokens = obtainedTokens
            return
        }
        updateVariable(inspection.name, env: c.scope, value: value)
    }
}

/// Click / tap on a `{{variable}}`: value, source, the other environments, editing in place, or
/// Add… when nothing defines it. Several names (the URL bar) get a switcher on top.
struct VariablePopover: View {
    @Environment(Workspace.self) private var workspace
    let names: [String]
    @State var name: String
    var close: () -> Void = {}

    @State private var draft = ""
    @State private var revealed = false
    @State private var showAll = false
    @State private var editing = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        let i = workspace.inspectVariable(name)
        VStack(alignment: .leading, spacing: 10) {
            if names.count > 1 {
                Picker("Variable", selection: $name) {
                    ForEach(names, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            HStack(spacing: 6) {
                Text("{{\(name)}}")
                    .font(.system(.body, design: .monospaced).weight(.semibold))
                    .foregroundStyle(i.origin == .unresolved ? .red : Color(nsColor: Theme.variable))
                    .textSelection(.enabled)
                Spacer()
                if let env = workspace.selectedEnvironment { Text(env).font(.caption).foregroundStyle(.secondary) }
            }
            source(i)
            if i.origin == .unresolved {
                AddMissingVariableForm(draft: MissingVariableDraft(name: name, hasEnvironment: workspace.selectedEnvironment != nil),
                                       remaining: 0, canSend: false) { draft, _ in
                    _ = workspace.addMissingVariable(draft)
                    close()
                }
                .padding(-16)
            } else {
                valueSection(i)
            }
            if !i.otherEnvironments.isEmpty, i.otherEnvironments.count > 1 || i.origin == .unresolved {
                Divider()
                Text(i.origin == .unresolved ? "Defined in" : "In every environment").font(.caption).foregroundStyle(.secondary)
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                    ForEach(i.otherEnvironments.filter { $0.value != nil || $0.isSelected }) { e in
                        GridRow {
                            Text(e.environment).fontWeight(e.isSelected ? .semibold : .regular)
                            Text(e.value.map { e.isSecret && !revealed ? "••••••" : String($0.prefix(60)) } ?? "—")
                                .font(.system(.callout, design: .monospaced))
                                .foregroundStyle(e.value == nil ? .tertiary : .primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                .font(.callout)
            }
        }
        .padding(14)
        .frame(width: 360, alignment: .leading)
        .onChange(of: name, initial: true) { _, _ in
            draft = workspace.inspectVariable(name).value ?? ""
            editing = false
            revealed = false
        }
    }

    @ViewBuilder
    private func valueSection(_ i: VariableInspection) -> some View {
        if editing {
            HStack {
                Group {
                    if i.isSecret && !revealed { SecureField("Value", text: $draft) } else { TextField("Value", text: $draft) }
                }
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .codeInput()
                .focused($fieldFocused)
                .onSubmit(save)
                .onKeyPress(.escape) { editing = false; return .handled }
                .initialFocus($fieldFocused, true)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
            }
        } else if let value = i.value {
            let masked = i.isSecret && !revealed
            let long = value.count > 300 && !showAll
            Text(masked ? String(repeating: "•", count: min(value.count, 16)) : long ? String(value.prefix(300)) + "…" : value)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(showAll ? nil : 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 12) {
                if i.isSecret {
                    Button(revealed ? "Hide" : "Show", systemImage: revealed ? "eye.slash" : "eye") { revealed.toggle() }
                }
                Button("Copy", systemImage: "doc.on.doc") { Platform.copy(value) }
                if value.count > 300 && !showAll { Button("Show All") { showAll = true } }
                Spacer()
                if i.isEditable {
                    Button("Edit", systemImage: "pencil") { draft = value; editing = true }
                }
            }
            .buttonStyle(.borderless)
            .font(.callout)
            if let exp = i.jwtExpiry {
                Label(exp < Date() ? "JWT expired \(exp, style: .relative) ago" : "JWT expires in \(exp, style: .relative)",
                      systemImage: "key.viewfinder")
                    .font(.caption)
                    .foregroundStyle(exp < Date() ? .red : .secondary)
            }
        } else {
            if let example = workspace.resolver.lookup(name), i.origin == .dynamic {
                Text("e.g. \(example)").font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func source(_ i: VariableInspection) -> some View {
        Group {
            switch i.origin {
            case .defined(let c):
                Label(sourceText(c), systemImage: c.source == .keychain ? "key" : c.source == .global ? "globe" : "doc.text")
            case .setByHandler(let request):
                HStack {
                    Label("client.global, set by “\(request)”", systemImage: "arrow.turn.down.right")
                    Spacer()
                    if let (file, r) = handlerRequest(named: request) {
                        Button("Go to") { workspace.select(.request(file.url, r.index)); close() }
                        Button("Re-run") { workspace.run(r, in: file); close() }.disabled(workspace.isRunning)
                    }
                }
                .buttonStyle(.borderless)
            case .preRequestScript: Label("request.variables in the pre-request script", systemImage: "curlybraces")
            case .dynamic: Label("Dynamic: a new value on every send", systemImage: "dice")
            case .authProfile(let p):
                Label("Auth profile “\(p)”" + (workspace.resolver.lookup(name) == nil ? " · signs in on send" : " · token ready"),
                      systemImage: "person.badge.key")
            case .path: Label("A path into a structured value, resolved on send", systemImage: "point.3.connected.trianglepath.dotted")
            case .unresolved: Label("Not defined in this environment", systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func sourceText(_ c: VariableCatalog.Candidate) -> String {
        switch c.source {
        case .publicEnv, .privateEnv:
            let store = workspace.envStore(for: c.scope == EnvironmentSet.sharedKey ? workspace.selectedEnvironment : c.scope)
            let dir = workspace.envScopes.relativeDirectory(of: store)
            let file = c.source == .publicEnv ? EnvironmentSet.publicFileName : EnvironmentSet.privateFileName
            return (dir.isEmpty ? file : "\(dir)/\(file)") + " · \(c.scope)"
        case .keychain: return "Keychain · \(c.scope)"
        case .global: return "client.global (this session)"
        case .fileVariable: return "@\(name) in \(c.scope)"
        case .script: return "request.variables"
        }
    }

    private func handlerRequest(named: String) -> (HTTPFileDocument, HTTPRequestDefinition)? {
        guard let file = workspace.selectedFile,
              let r = file.parsed.requests.first(where: { ($0.name ?? "\($0.method) \($0.url)") == named }) else { return nil }
        return (file, r)
    }

    private func save() {
        let i = workspace.inspectVariable(name)
        workspace.setVariableValue(i, to: draft)
        editing = false
    }
}
