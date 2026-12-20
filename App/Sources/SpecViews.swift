import SwiftUI
import TeapotCore

// M14: what the spec of a folder shows next to a `.http` request — the operation it links to (or
// drift), the spec check before sending, and the operation's documentation.

/// Above the editor: "GET /teas/{teaId} · Tea Shop API", "2 spec issues", Docs; or the drift.
struct SpecLinkBar: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument
    let request: HTTPRequestDefinition
    @State private var showIssues = false

    var body: some View {
        let link = workspace.link(request, in: file)
        switch link {
        case .linked:
            if let linked = workspace.linkedOperation(request, in: file) {
                let issues = workspace.specIssues(request, in: file, operation: linked.operation)
                HStack(spacing: 8) {
                    Label {
                        Text("\(linked.operation.method.uppercased()) \(linked.operation.path)").font(.system(size: 11, design: .monospaced))
                            + Text(" · \(linked.collection.name)").font(.caption)
                    } icon: {
                        Image(systemName: "doc.text")
                    }
                    .foregroundStyle(.tint)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help("This request sends \(linked.operation.displayName) of \(linked.collection.name) (matched by method and path)")
                    issuesButton(issues)
                    Spacer(minLength: 4)
                    Toggle(isOn: Binding(get: { workspace.showSpecDocs }, set: { workspace.showSpecDocs = $0 })) {
                        Label("Docs", systemImage: "sidebar.trailing")
                    }
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .help("The operation's documentation next to the editor")
                }
                .font(.caption)
            }
        case .removed(let sid, let op):
            HStack(spacing: 8) {
                Label("\(op) was removed from \(workspace.collection(id: sid)?.name ?? sid)", systemImage: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Stop Flagging") { workspace.forgetRemovedOperation(op, specID: sid) }
                    .controlSize(.small)
            }
            .font(.caption)
            .help("The spec had this operation before and does not any more. The request is sent as it is.")
        case .undocumented(let sid):
            HStack(spacing: 8) {
                Label("Undocumented: \(workspace.collection(id: sid)?.name ?? sid) has no \(request.method.uppercased()) for this path", systemImage: "questionmark.circle")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let spec = workspace.collection(id: sid), case .file = spec.source {
                    Button("Add to Spec…") { workspace.presentAddOperation(to: spec, from: request) }
                        .controlSize(.small)
                }
            }
            .font(.caption)
        case .none:
            EmptyView()
        }
    }

    @ViewBuilder
    private func issuesButton(_ issues: [SpecIssue]) -> some View {
        if issues.isEmpty {
            Label("Matches spec", systemImage: "checkmark.seal.fill")
                .foregroundStyle(Theme.statusColor(200))
                .help("Required parameters, headers and body fields are there")
        } else {
            Button {
                showIssues.toggle()
            } label: {
                Label(issues.count == 1 ? "1 spec issue" : "\(issues.count) spec issues", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            .buttonStyle(.plain)
            .help("Checked before sending; the request is sent anyway")
            .popover(isPresented: $showIssues) {
                SpecIssueList(title: "Before sending", issues: issues)
                    .padding(12)
                    .frame(width: 360, alignment: .leading)
            }
        }
    }
}

struct SpecIssueList: View {
    let title: String
    let issues: [SpecIssue]

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.headline)
            ForEach(issues) { issue in
                Label {
                    Text(Self.markdown(issue.message))
                } icon: {
                    Image(systemName: issue.severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(issue.severity == .error ? .red : .orange)
                }
                .font(.callout)
            }
        }
    }

    /// The messages put names in `backticks`.
    static func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s)) ?? AttributedString(s)
    }
}

/// Next to the editor: the linked operation's summary, description, parameters, body fields and
/// responses (Figma "Spec docs"), with the spec check of the request on top.
struct SpecDocsPanel: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument
    let request: HTTPRequestDefinition
    let linked: LinkedOperation

    var body: some View {
        let op = linked.operation
        let issues = workspace.specIssues(request, in: file, operation: op)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        MethodBadge(method: op.method)
                        Text(op.path).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    }
                    Text(op.summary ?? op.operationId ?? op.id).font(.headline).strikethrough(op.deprecated)
                    if op.deprecated {
                        Text("DEPRECATED").font(.system(size: 9.5, weight: .bold)).foregroundStyle(.orange)
                    }
                    Text([linked.collection.name, op.operationId, op.tags.first.map { "#" + $0 }].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                    if let d = op.description {
                        Text(SpecMarkdown.text(d)).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if !issues.isEmpty {
                    SpecIssueList(title: "Spec check", issues: issues)
                        .padding(10)
                        .background(.orange.opacity(0.08), in: .rect(cornerRadius: 8))
                }
                let params = op.parameters.filter { $0.location != .cookie }
                if !params.isEmpty {
                    section("Parameters") {
                        ForEach(params) { p in
                            fieldRow(name: p.name, location: p.location.rawValue, type: p.schema.map(typeText), required: p.required,
                                     deprecated: p.deprecated, description: p.description)
                        }
                    }
                }
                if let body = op.requestBody, let media = body.preferredMediaType {
                    section("Body · \(media.contentType)" + (body.required ? " · required" : "")) {
                        if let schema = media.schema {
                            ForEach(SpecCompletion.flattenedProperties(schema).filter { !$0.schema.readOnly }, id: \.name) { p in
                                fieldRow(name: p.name, location: nil, type: typeText(p.schema), required: schema.required.contains(p.name),
                                         deprecated: p.schema.deprecated, description: p.schema.description)
                            }
                        }
                    }
                }
                if !op.responses.isEmpty {
                    section("Responses") {
                        ForEach(op.responses) { r in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(r.status).font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Int(r.status).map { Theme.statusColor($0) } ?? .secondary)
                                    .frame(width: 34, alignment: .leading)
                                Text(r.description.map(SpecMarkdown.text) ?? AttributedString(r.content.map(\.contentType).joined(separator: ", ")))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(.background.secondary)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }

    private func fieldRow(name: String, location: String?, type: String?, required: Bool, deprecated: Bool, description: String?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Text(name).font(.system(size: 11.5, weight: .medium, design: .monospaced)).strikethrough(deprecated)
                if required { Text("*").foregroundStyle(.red).accessibilityLabel("required") }
                Text([location, type].compactMap { $0 }.joined(separator: " · ")).font(.caption2).foregroundStyle(.tertiary)
            }
            if let description {
                Text(SpecMarkdown.text(description)).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }
        }
    }

    private func typeText(_ s: Schema) -> String {
        if let e = s.enumValues, !e.isEmpty { return e.prefix(4).map { $0.json(pretty: false) }.joined(separator: " | ") + (e.count > 4 ? " | …" : "") }
        if s.primaryType == "array", let items = s.items { return "[\(items.refName ?? items.primaryType ?? "any")]" }
        return [s.refName ?? s.primaryType, s.format].compactMap { $0 }.joined(separator: " · ")
    }
}
