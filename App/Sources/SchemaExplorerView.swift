import SwiftUI
import TeapotCore

/// Schema Explorer: types by kind (entities first for federation subgraphs), search over types
/// and fields, descriptions, arguments, deprecations, implementations / possible types, and
/// "Insert field path" into the editor.
struct SchemaExplorerView: View {
    @Environment(Workspace.self) private var workspace
    @State private var search = ""
    @State private var selected: String?
    /// Field names walked from `trailRoot` to `selected` (for Insert field path).
    @State private var trailRoot: String?
    @State private var trail: [String] = []

    var body: some View {
        let graphQL = workspace.graphQL
        let _ = graphQL.schemaVersion
        Group {
            if let entry = graphQL.explorerEntry {
                SplitHStack {
                    VStack(spacing: 0) {
                        TextField("Search types and fields", text: $search)
                            .textFieldStyle(.roundedBorder)
                            .padding(10)
                        Divider()
                        sidebar(entry)
                    }
                    .frame(minWidth: 230, idealWidth: 290, maxWidth: 420)
                    Group {
                    if let name = selected, let type = entry.schema[name] {
                        TypeDetail(entry: entry, type: type, trailRoot: trailRoot, trail: trail,
                                   open: { open($0, via: $1) }, insertPath: { insert($0, entry: entry) })
                            .id(name + trail.joined(separator: "."))
                    } else if let name = selected, let directive = entry.schema.directives[String(name.dropFirst())] {
                        DirectiveDetail(directive: directive)
                    } else {
                        ContentUnavailableView("Select a type", systemImage: "point.3.connected.trianglepath.dotted",
                                               description: Text("\(entry.schema.userTypes.count) types · \(entry.source)"))
                    }
                    }
                    .frame(minWidth: Platform.macMin(480), maxWidth: .infinity, maxHeight: .infinity)
                }
                .onAppear { if selected == nil { selected = entry.schema.queryType; trailRoot = selected } }
            } else {
                ContentUnavailableView {
                    Label("No schema", systemImage: "point.3.connected.trianglepath.dotted")
                } description: {
                    Text("Place the caret in a GRAPHQL request and use GraphQL ▸ Refresh Schema (⌥⌘R), or add `# @schema ./schema.graphqls` to the request.")
                } actions: {
                    Button("Refresh Schema") { workspace.refreshSchema() }
                        .disabled(workspace.currentGraphQLRequest == nil)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) { schemaPicker }
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise") { workspace.refreshSchema() }
                    .disabled(workspace.currentGraphQLRequest == nil)
                    .help("Re-fetch the schema of the request under the caret (⌥⌘R)")
            }
        }
        .navigationTitle("Schema Explorer")
        .navigationSubtitle(graphQL.explorerEntry.map { "\($0.source) · \($0.note)" } ?? "")
        .toolWindowFrame(minWidth: 760, minHeight: 460)
        .onChange(of: graphQL.explorerKey) { _, _ in
            selected = graphQL.explorerEntry?.schema.queryType
            trailRoot = selected
            trail = []
        }
        .task {
            // `-TeapotExplorerType Tea` preselects a type (screenshots).
            if let t = UserDefaults.standard.string(forKey: "TeapotExplorerType") {
                try? await Task.sleep(for: .milliseconds(300))
                selected = t
                trailRoot = t
            }
        }
    }

    private var schemaPicker: some View {
        let graphQL = workspace.graphQL
        return Menu {
            ForEach(graphQL.knownKeys, id: \.self) { key in
                Button(key.hasPrefix("files:") ? (key.split(separator: "/").last.map(String.init) ?? key) : key) { graphQL.explorerKey = key }
            }
        } label: {
            Label(graphQL.explorerEntry?.isSubgraph == true ? "Subgraph" : "Schema", systemImage: "point.3.connected.trianglepath.dotted")
        }
        .disabled(graphQL.knownKeys.count < 2)
    }

    // MARK: Sidebar

    private func sidebar(_ entry: GraphQLSchemaEntry) -> some View {
        let schema = entry.schema
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        let types = schema.userTypes.filter { q.isEmpty || $0.name.lowercased().contains(q) }
        let roots = [schema.queryType, schema.mutationType, schema.subscriptionType].compactMap { $0 }
        let entities = entry.isSubgraph || !GQLFederation.entityInfo(schema).isEmpty ? GQLFederation.entityInfo(schema) : []
        let fieldHits: [(type: String, field: GQLSchemaField)] = q.count < 2 ? [] : schema.userTypes.flatMap { t in
            t.fields.filter { $0.name.lowercased().contains(q) }.map { (t.name, $0) }
        }
        return ScrollView {
          VStack(alignment: .leading, spacing: 1) {
            Section(header: sectionHeader("Operations")) {
                ForEach(roots.filter { r in q.isEmpty || r.lowercased().contains(q) }, id: \.self) { r in
                    typeRow(schema[r]!, detail: r == schema.queryType ? "query" : r == schema.mutationType ? "mutation" : "subscription")
                }
            }
            if !entities.isEmpty {
                Section(header: sectionHeader("Entities · \(GQLFederation.version(of: schema))")) {
                    ForEach(entities.filter { q.isEmpty || $0.typeName.lowercased().contains(q) }) { e in
                        rowButton(e.typeName) {
                        HStack(spacing: 6) {
                            KindBadge(kind: e.kind)
                            Text(e.typeName).font(.system(size: 12.5, design: .monospaced))
                            Spacer()
                            Text(e.keys.map { $0.resolvable ? $0.fields : "\($0.fields) ✕" }.joined(separator: " | "))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        }
                        .help(e.isInterfaceObject ? "@interfaceObject — an interface in the supergraph" : "@key: " + e.keys.map(\.fields).joined(separator: ", "))
                    }
                }
            }
            if !fieldHits.isEmpty {
                Section(header: sectionHeader("Fields")) {
                    ForEach(Array(fieldHits.prefix(40).enumerated()), id: \.offset) { _, hit in
                        rowButton(hit.type) {
                        HStack {
                            Text("\(Text("\(hit.type).").foregroundStyle(.secondary))\(hit.field.name)")
                            Spacer()
                            Text(hit.field.type.description).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        .font(.system(size: 12, design: .monospaced))
                        }
                    }
                }
            }
            ForEach(Self.groups, id: \.title) { group in
                let members = types.filter { group.kinds.contains($0.kind) && !roots.contains($0.name) && !$0.name.hasPrefix("_") && !$0.name.contains("__") }
                if !members.isEmpty {
                    Section(header: sectionHeader("\(group.title) · \(members.count)")) {
                        ForEach(members, id: \.name) { typeRow($0) }
                    }
                }
            }
            let directives = schema.userDirectives.filter { q.isEmpty || $0.name.lowercased().contains(q) }
            if !directives.isEmpty {
                Section(header: sectionHeader("Directives · \(directives.count)")) {
                    ForEach(directives, id: \.name) { d in
                        rowButton("@" + d.name) { Text("@" + d.name).font(.system(size: 12, design: .monospaced)) }
                    }
                }
            }
          }
          .padding(8)
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.top, 10)
            .padding(.bottom, 3)
    }

    private func rowButton<Content: View>(_ name: String, @ViewBuilder _ content: () -> Content) -> some View {
        Button { select(name) } label: {
            content()
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                .contentShape(.rect)
                .background(selected == name ? Color.tint(.accentColor, alpha: 0.28) : .clear, in: .rect(cornerRadius: 5))
        }
        .buttonStyle(.plain)
    }

    static let groups: [(title: String, kinds: Set<GQLTypeKind>)] = [
        ("Objects", [.object]), ("Interfaces", [.interface]), ("Unions", [.union]),
        ("Enums", [.enumType]), ("Inputs", [.inputObject]), ("Scalars", [.scalar]),
    ]

    private func typeRow(_ t: GQLSchemaType, detail: String? = nil) -> some View {
        rowButton(t.name) {
        HStack(spacing: 6) {
            KindBadge(kind: t.kind)
            Text(t.name).font(.system(size: 12.5, design: .monospaced))
            Spacer()
            if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            else if !t.fields.isEmpty || !t.inputFields.isEmpty || !t.enumValues.isEmpty {
                Text("\(t.fields.count + t.inputFields.count + t.enumValues.count)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
            }
        }
        }
    }

    private func select(_ name: String) {
        selected = name
        trailRoot = name
        trail = []
    }

    private func open(_ type: String, via field: String?) {
        if let field { trail.append(field) } else { trailRoot = type; trail = [] }
        selected = type
    }

    /// `teas { origin { country } }` from the root of the trail, inserted at the editor caret.
    private func insert(_ field: GQLSchemaField, entry: GraphQLSchemaEntry) {
        var names = trail + [field.name]
        var lines: [String] = []
        let leafType = entry.schema[field.type.namedType]
        var last = names.removeLast()
        if let leafType, leafType.kind.isComposite { last += " {\n__typename\n}" }
        for (i, name) in names.enumerated() { lines.append(String(repeating: "  ", count: i) + name + " {") }
        let depth = names.count
        for part in last.split(separator: "\n", omittingEmptySubsequences: false) {
            let extra = part == "__typename" ? 1 : 0
            lines.append(String(repeating: "  ", count: depth + extra) + part)
        }
        for i in stride(from: names.count - 1, through: 0, by: -1) { lines.append(String(repeating: "  ", count: i) + "}") }
        workspace.send(.insertAtCaret(lines.joined(separator: "\n")))
    }
}

struct KindBadge: View {
    let kind: GQLTypeKind

    var body: some View {
        Text(Self.letter(kind))
            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
            .foregroundStyle(.white)
            .frame(width: 16, height: 15)
            .background(Self.color(kind), in: .rect(cornerRadius: 3.5))
    }

    static func letter(_ k: GQLTypeKind) -> String {
        switch k {
        case .object: "O"
        case .interface: "I"
        case .union: "U"
        case .enumType: "E"
        case .inputObject: "In"
        case .scalar: "S"
        }
    }

    static func color(_ k: GQLTypeKind) -> Color {
        switch k {
        case .object: Color(nsColor: Theme.graphQLPink)
        case .interface: .purple
        case .union: .indigo
        case .enumType: .orange
        case .inputObject: .teal
        default: .gray
        }
    }
}

private struct TypeDetail: View {
    @Environment(Workspace.self) private var workspace
    let entry: GraphQLSchemaEntry
    let type: GQLSchemaType
    let trailRoot: String?
    let trail: [String]
    let open: (String, String?) -> Void
    let insertPath: (GQLSchemaField) -> Void

    var schema: GQLSchema { entry.schema }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let root = trailRoot, !trail.isEmpty {
                    Text(([root] + trail).joined(separator: " › "))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    KindBadge(kind: type.kind)
                    Text(type.name).font(.title2.weight(.semibold).monospaced())
                    Text(type.kind.keyword).foregroundStyle(.secondary)
                    if type.isOneOf { chip("@oneOf") }
                    if let url = type.specifiedByURL { chip("@specifiedBy").help(url) }
                    ForEach(type.directives.filter { !["deprecated", "oneOf", "specifiedBy"].contains($0.name) }, id: \.printed) { d in
                        chip(d.printed)
                    }
                }
                if let d = type.description { Text(d).foregroundStyle(.secondary).textSelection(.enabled) }
                relations
                if let entity = GQLFederation.entityInfo(schema).first(where: { $0.typeName == type.name }) {
                    keys(entity)
                }
                if !type.fields.isEmpty { fields }
                if !type.inputFields.isEmpty { inputFields }
                if !type.enumValues.isEmpty { enumValues }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func chip(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(Color(nsColor: Theme.gqlDirectiveColor))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Color(nsColor: Theme.gqlDirectiveColor).opacity(0.12), in: .capsule)
            .lineLimit(1)
    }

    @ViewBuilder
    private var relations: some View {
        let possible = type.kind.isAbstract ? schema.possibleTypes(of: type.name) : []
        let implementedBy = type.kind == .interface ? schema.types.values.filter { $0.interfaces.contains(type.name) && $0.kind == .interface }.map(\.name).sorted() : []
        if !type.interfaces.isEmpty { typeLinks("Implements", type.interfaces) }
        if !possible.isEmpty { typeLinks(type.kind == .union ? "Members" : "Possible types", possible) }
        if !implementedBy.isEmpty { typeLinks("Extended by interfaces", implementedBy) }
        let usedBy = schema.userTypes.filter { t in t.fields.contains { $0.type.namedType == type.name } }.map(\.name)
        if !usedBy.isEmpty { typeLinks("Returned by fields of", Array(usedBy.prefix(12))) }
    }

    private func typeLinks(_ title: String, _ names: [String]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 140, alignment: .leading)
            ForEach(names, id: \.self) { n in
                Button(n) { open(n, nil) }
                    .linkButtonStyle()
                    .font(.system(size: 12, design: .monospaced))
            }
        }
    }

    private func keys(_ entity: GQLFederation.Entity) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Entity keys").font(.headline)
            ForEach(entity.keys) { key in
                HStack(spacing: 10) {
                    Text("@key(fields: \"\(key.fields)\"\(key.resolvable ? "" : ", resolvable: false"))")
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer()
                    if key.resolvable, entity.kind == .object || entity.isInterfaceObject {
                        Button("Insert _entities Request", systemImage: "text.badge.plus") {
                            workspace.insertEntitiesRequest(entity: entity, key: key, schema: schema)
                        }
                        .controlSize(.small)
                        .help("Adds a GRAPHQL request with an _entities query and a representations variables block below the current request")
                    } else if !key.resolvable {
                        Text("not resolvable here").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if entity.isInterfaceObject {
                Text("@interfaceObject: this subgraph sees the interface as an object type.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(Color(nsColor: Theme.graphQLPink).opacity(0.07), in: .rect(cornerRadius: 8))
    }

    private var fields: some View {
        let columns = [ZebraColumn(title: "Field", width: 250), ZebraColumn(title: "Type", width: 170), ZebraColumn(title: "Description"), ZebraColumn(title: "", width: 44)]
        return ZebraTable(columns: columns) {
            ForEach(Array(type.fields.enumerated()), id: \.element.name) { i, f in
                ZebraRow(index: i, columns: columns, dimmed: f.isDeprecated) { column in
                    switch column.title {
                    case "Field":
                        VStack(alignment: .leading, spacing: 2) {
                            Text(f.name).strikethrough(f.isDeprecated).fontWeight(.medium)
                            ForEach(f.arguments, id: \.name) { a in
                                Text("\(a.name): \(a.type.description)\(a.defaultValue.map { " = \($0)" } ?? "")")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(a.isRequired ? Color(nsColor: Theme.gqlArgumentColor) : .secondary)
                                    .strikethrough(a.isDeprecated)
                                    .help(a.description ?? "")
                            }
                            let ann = GQLFederation.annotations(of: f, in: schema)
                            if !ann.isEmpty {
                                Text(ann.joined(separator: " "))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(Color(nsColor: Theme.gqlDirectiveColor))
                            }
                        }
                    case "Type":
                        Button(f.type.description) { open(f.type.namedType, f.name) }
                            .linkButtonStyle()
                            .disabled(schema[f.type.namedType]?.isBuiltIn == true && schema[f.type.namedType]?.kind == .scalar)
                    case "Description":
                        VStack(alignment: .leading, spacing: 2) {
                            if f.isDeprecated {
                                Label("Deprecated" + (f.deprecationReason.map { ": \($0)" } ?? ""), systemImage: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                            }
                            Text(f.description ?? "").foregroundStyle(.secondary)
                        }
                        .font(.callout)
                    default:
                        Button("Insert", systemImage: "text.insert") { insertPath(f) }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("Insert field path at the editor caret: " + (trail + [f.name]).joined(separator: " › "))
                    }
                }
            }
        }
        .font(.system(size: 12, design: .monospaced))
    }

    private var inputFields: some View {
        let columns = [ZebraColumn(title: "Input field", width: 220), ZebraColumn(title: "Type", width: 190), ZebraColumn(title: "Description")]
        return ZebraTable(columns: columns) {
            ForEach(Array(type.inputFields.enumerated()), id: \.element.name) { i, f in
                ZebraRow(index: i, columns: columns, dimmed: f.isDeprecated) { column in
                    switch column.title {
                    case "Input field": Text(f.name).strikethrough(f.isDeprecated)
                    case "Type":
                        Button(f.type.description + (f.defaultValue.map { " = \($0)" } ?? "")) { open(f.type.namedType, nil) }.linkButtonStyle()
                    default:
                        VStack(alignment: .leading, spacing: 2) {
                            if f.isDeprecated {
                                Label("Deprecated" + (f.deprecationReason.map { ": \($0)" } ?? ""), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            }
                            Text(f.description ?? "").foregroundStyle(.secondary)
                        }.font(.callout)
                    }
                }
            }
        }
        .font(.system(size: 12, design: .monospaced))
    }

    private var enumValues: some View {
        let columns = [ZebraColumn(title: "Value", width: 220), ZebraColumn(title: "Description")]
        return ZebraTable(columns: columns) {
            ForEach(Array(type.enumValues.enumerated()), id: \.element.name) { i, v in
                ZebraRow(index: i, columns: columns, dimmed: v.isDeprecated) { column in
                    if column.title == "Value" {
                        Text(v.name).strikethrough(v.isDeprecated)
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            if v.isDeprecated {
                                Label("Deprecated" + (v.deprecationReason.map { ": \($0)" } ?? ""), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            }
                            Text(v.description ?? "").foregroundStyle(.secondary)
                        }.font(.callout)
                    }
                }
            }
        }
        .font(.system(size: 12, design: .monospaced))
    }
}

private struct DirectiveDetail: View {
    let directive: GQLSchemaDirective

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("@\(directive.name)").font(.title2.weight(.semibold).monospaced())
            if let d = directive.description { Text(d).foregroundStyle(.secondary) }
            ForEach(directive.arguments, id: \.name) { a in
                Text("\(a.name): \(a.type.description)\(a.defaultValue.map { " = \($0)" } ?? "")").font(.system(size: 12, design: .monospaced))
            }
            Text((directive.isRepeatable ? "repeatable on " : "on ") + directive.locations.joined(separator: " | "))
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension Theme {
    static let gqlDirectiveColor = color(for: .gqlDirective)
    static let gqlArgumentColor = color(for: .gqlArgument)
}
