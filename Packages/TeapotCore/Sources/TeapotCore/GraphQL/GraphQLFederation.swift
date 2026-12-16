import Foundation

/// Apollo Federation (v1 and v2.x) support for subgraph schemas: `@link` imports and renames,
/// federation directives, entities with their `@key`s, the subgraph `_service` / `_entities`
/// fields, and a builder for `_entities(representations:)` queries.
public enum GQLFederation {
    /// Federation directives (canonical names, as in the v2 spec).
    public static let directiveNames: [String] = [
        "key", "external", "requires", "provides", "shareable", "override", "inaccessible", "tag",
        "interfaceObject", "extends", "composeDirective", "authenticated", "requiresScopes", "policy", "context", "fromContext", "cost", "listSize",
    ]

    public static let sdlQuery = "query SubgraphSDL { _service { sdl } }"

    /// `true` when the SDL uses federation (a federation `@link`, `@key`, or `_service`).
    public static func looksLikeSubgraph(_ doc: GQLDocument) -> Bool {
        for def in doc.definitions {
            switch def {
            case .schema(let s):
                if s.directives.contains(where: { d in
                    d.name.value == "link" && GQLAppliedDirective(d).string("url")?.contains("specs.apollo.dev/federation") == true
                }) { return true }
            case .type(let t):
                if t.directives.contains(where: { ["key", "extends", "interfaceObject"].contains($0.name.value) || $0.name.value.hasPrefix("federation__") }) { return true }
                if t.name.value == "_Service" { return true }
            default: break
            }
        }
        return false
    }

    // MARK: @link

    public struct Link: Hashable, Sendable {
        public var url: String
        /// e.g. `federation`, `link`, or the `as:` rename.
        public var namespace: String
        public var version: String?
        /// Canonical element name (`@key`, `FieldSet`) → local name (`@key`, `@primaryKey`).
        public var imports: [String: String]

        /// Local name of a directive from this spec (imported, renamed, or namespaced).
        public func localDirective(_ canonical: String) -> String {
            if let local = imports["@" + canonical] { return String(local.dropFirst()) }
            return "\(namespace)__\(canonical)"
        }
    }

    public static func links(in schema: GQLSchema) -> [Link] {
        schema.schemaDirectives.filter { $0.name == "link" }.compactMap(link)
    }

    static func link(_ d: GQLAppliedDirective) -> Link? {
        guard let url = d.string("url") else { return nil }
        let parts = url.split(separator: "/")
        var version: String?
        var name = "link"
        if let last = parts.last, last.hasPrefix("v") {
            version = String(last.dropFirst())
            name = parts.count >= 2 ? String(parts[parts.count - 2]) : name
        } else if let last = parts.last {
            name = String(last)
        }
        let namespace = d.string("as") ?? name
        var imports: [String: String] = [:]
        if case .list(let items)? = d.arguments["import"]?.kind {
            for item in items {
                switch item.kind {
                case .string(let s, _): imports[s] = s
                case .object(let fields):
                    var n: String?, a: String?
                    for f in fields {
                        if case .string(let s, _) = f.value.kind { if f.name.value == "name" { n = s } else if f.name.value == "as" { a = s } }
                    }
                    if let n { imports[n] = a ?? n }
                default: break
                }
            }
        }
        return Link(url: url, namespace: namespace, version: version, imports: imports)
    }

    /// Canonical federation directive name → name used in this schema.
    public static func directiveMap(for schema: GQLSchema) -> [String: String] {
        if let fed = links(in: schema).first(where: { $0.url.contains("specs.apollo.dev/federation") }) {
            return Dictionary(uniqueKeysWithValues: directiveNames.map { ($0, fed.localDirective($0)) })
        }
        // Federation 1: plain names.
        return Dictionary(uniqueKeysWithValues: directiveNames.map { ($0, $0) })
    }

    public static func version(of schema: GQLSchema) -> String {
        if let fed = links(in: schema).first(where: { $0.url.contains("specs.apollo.dev/federation") }) {
            return fed.version.map { "Federation \($0)" } ?? "Federation 2"
        }
        return "Federation 1"
    }

    // MARK: Building

    /// Adds the federation definitions a subgraph SDL uses but does not declare (directives,
    /// `_Any`, `FieldSet`, `link__Import`, `_Service`, `_Entity`, `Query._service` / `_entities`).
    static func complete(_ schema: inout GQLSchema) {
        let map = directiveMap(for: schema)
        let fieldSet = schema.types["FieldSet"] != nil ? "FieldSet" : links(in: schema).isEmpty ? "_FieldSet" : "FieldSet"
        var scalars = ["_Any", fieldSet, "link__Import", "federation__FieldSet", "federation__Scope", "federation__Policy", "federation__ContextFieldValue"]
        if links(in: schema).isEmpty { scalars.removeAll { $0.hasPrefix("link__") || $0.hasPrefix("federation__") } }
        for s in scalars where schema.types[s] == nil { schema.setType(GQLSchemaType(name: s, kind: .scalar)) }
        if !links(in: schema).isEmpty, schema.types["link__Purpose"] == nil {
            var purpose = GQLSchemaType(name: "link__Purpose", kind: .enumType)
            purpose.enumValues = [
                GQLSchemaEnumValue(name: "SECURITY", description: "`SECURITY` features provide metadata necessary to securely resolve fields."),
                GQLSchemaEnumValue(name: "EXECUTION", description: "`EXECUTION` features provide metadata necessary for operation execution."),
            ]
            schema.setType(purpose)
        }
        func def(_ canonical: String, _ args: [GQLSchemaInputValue], _ locations: [String], repeatable: Bool = false, _ description: String) {
            let name = map[canonical] ?? canonical
            guard schema.directives[name] == nil else { return }
            schema.setDirective(GQLSchemaDirective(name: name, description: description, arguments: args, locations: locations, isRepeatable: repeatable))
        }
        let fs = GQLTypeRef.nonNull(.named(fieldSet))
        def("key", [GQLSchemaInputValue(name: "fields", type: fs), GQLSchemaInputValue(name: "resolvable", type: .named("Boolean"), defaultValue: "true")],
            ["OBJECT", "INTERFACE"], repeatable: true, "Designates an entity and its primary key fields.")
        def("external", [], ["OBJECT", "FIELD_DEFINITION"], "A field resolved by another subgraph.")
        def("requires", [GQLSchemaInputValue(name: "fields", type: fs)], ["FIELD_DEFINITION"], "External fields this field needs from other subgraphs.")
        def("provides", [GQLSchemaInputValue(name: "fields", type: fs)], ["FIELD_DEFINITION"], "External fields this subgraph can resolve at this path.")
        def("extends", [], ["OBJECT", "INTERFACE"], "Federation 1: the type is defined in another subgraph.")
        do {
            def("shareable", [], ["OBJECT", "FIELD_DEFINITION"], repeatable: true, "The field can be resolved by more than one subgraph.")
            def("override", [GQLSchemaInputValue(name: "from", type: .nonNull(.named("String"))), GQLSchemaInputValue(name: "label", type: .named("String"))],
                ["FIELD_DEFINITION"], "Migrates the field from another subgraph.")
            def("inaccessible", [], ["FIELD_DEFINITION", "OBJECT", "INTERFACE", "UNION", "ARGUMENT_DEFINITION", "SCALAR", "ENUM", "ENUM_VALUE", "INPUT_OBJECT", "INPUT_FIELD_DEFINITION"],
                "Hidden from the supergraph API.")
            def("tag", [GQLSchemaInputValue(name: "name", type: .nonNull(.named("String")))],
                ["FIELD_DEFINITION", "OBJECT", "INTERFACE", "UNION", "ARGUMENT_DEFINITION", "SCALAR", "ENUM", "ENUM_VALUE", "INPUT_OBJECT", "INPUT_FIELD_DEFINITION", "SCHEMA"],
                repeatable: true, "Arbitrary metadata for contracts and tooling.")
            def("interfaceObject", [], ["OBJECT"], "The object is an interface in the supergraph.")
            def("composeDirective", [GQLSchemaInputValue(name: "name", type: .nonNull(.named("String")))], ["SCHEMA"], repeatable: true,
                "Preserves a custom directive in the supergraph.")
            def("authenticated", [], ["FIELD_DEFINITION", "OBJECT", "INTERFACE", "SCALAR", "ENUM"], "Requires an authenticated request.")
        }
        if !links(in: schema).isEmpty, schema.directives["link"] == nil {
            schema.setDirective(GQLSchemaDirective(
                name: "link", description: "Links definitions from an external specification.",
                arguments: [GQLSchemaInputValue(name: "url", type: .nonNull(.named("String"))), GQLSchemaInputValue(name: "as", type: .named("String")),
                            GQLSchemaInputValue(name: "for", type: .named("link__Purpose")), GQLSchemaInputValue(name: "import", type: .list(.named("link__Import")))],
                locations: ["SCHEMA"], isRepeatable: true))
        }

        // _Service, _Entity and the root fields of a subgraph.
        if schema.types["_Service"] == nil {
            var service = GQLSchemaType(name: "_Service", kind: .object)
            service.fields = [GQLSchemaField(name: "sdl", description: "The subgraph schema as SDL (with federation directives).", type: .named("String"))]
            schema.setType(service)
        }
        let entities = entityInfo(schema).filter { $0.keys.contains(where: \.resolvable) }.map(\.typeName)
        if !entities.isEmpty, schema.types["_Entity"] == nil {
            var union = GQLSchemaType(name: "_Entity", kind: .union)
            union.unionMembers = entities.filter { schema.types[$0]?.kind == .object }
            schema.setType(union)
        }
        let queryName = schema.queryType ?? "Query"
        var query = schema.types[queryName] ?? GQLSchemaType(name: queryName, kind: .object)
        if query.field("_service") == nil {
            query.fields.append(GQLSchemaField(name: "_service", description: "Federation: the subgraph SDL.", type: .nonNull(.named("_Service"))))
        }
        if schema.types["_Entity"] != nil, query.field("_entities") == nil {
            query.fields.append(GQLSchemaField(
                name: "_entities", description: "Federation: resolves entities from their representations (`__typename` + key fields).",
                arguments: [GQLSchemaInputValue(name: "representations", type: .nonNull(.list(.nonNull(.named("_Any")))))],
                type: .nonNull(.list(.named("_Entity")))))
        }
        schema.setType(query)
        if schema.queryType == nil { schema.queryType = queryName }
    }

    // MARK: Entities

    public struct Key: Hashable, Sendable, Identifiable {
        public var fields: String
        public var resolvable: Bool
        public var id: String { fields }
        /// Parsed selection (`id sku`, `id organization { id }`).
        public var selection: [KeyField] { KeyField.parse(fields) }
    }

    public struct KeyField: Hashable, Sendable {
        public var name: String
        public var children: [KeyField]

        public static func parse(_ fieldSet: String) -> [KeyField] {
            let parsed = GQLParser.parse("{ \(fieldSet) }")
            guard let op = parsed.document.operations.first else { return [] }
            func convert(_ set: GQLSelectionSet) -> [KeyField] {
                set.selections.compactMap { sel in
                    guard case .field(let f) = sel else { return nil }
                    return KeyField(name: f.name.value, children: f.selectionSet.map(convert) ?? [])
                }
            }
            return convert(op.selectionSet)
        }
    }

    public struct FieldAnnotation: Hashable, Sendable, Identifiable {
        public var field: String
        public var directives: [String]
        public var id: String { field }
    }

    public struct Entity: Hashable, Sendable, Identifiable {
        public var typeName: String
        public var kind: GQLTypeKind
        public var keys: [Key]
        public var isInterfaceObject: Bool
        /// `extend type` / `@extends` (Federation 1 style).
        public var isExtension: Bool
        public var annotations: [FieldAnnotation]
        public var id: String { typeName }
    }

    /// Entities (types with `@key`, using the local directive names of the schema).
    public static func entityInfo(_ schema: GQLSchema) -> [Entity] {
        let map = directiveMap(for: schema)
        let keyName = map["key"] ?? "key"
        let interesting = Set(["external", "requires", "provides", "shareable", "override", "inaccessible", "tag", "authenticated", "requiresScopes", "policy"]
            .compactMap { map[$0] })
        return schema.userTypes.compactMap { t in
            let keys = t.directives(named: keyName).compactMap { d -> Key? in
                guard let fields = d.string("fields") else { return nil }
                return Key(fields: fields, resolvable: d.bool("resolvable") ?? true)
            }
            guard !keys.isEmpty else { return nil }
            let annotations = t.fields.compactMap { f -> FieldAnnotation? in
                let ds = f.directives.filter { interesting.contains($0.name) }.map(\.printed)
                return ds.isEmpty ? nil : FieldAnnotation(field: f.name, directives: ds)
            }
            return Entity(typeName: t.name, kind: t.kind, keys: keys,
                          isInterfaceObject: !t.directives(named: map["interfaceObject"] ?? "interfaceObject").isEmpty,
                          isExtension: !t.directives(named: map["extends"] ?? "extends").isEmpty,
                          annotations: annotations)
        }
    }

    /// Federation directives applied to a field, for display (`@external`, `@requires(fields: "…")`).
    public static func annotations(of field: GQLSchemaField, in schema: GQLSchema) -> [String] {
        let names = Set(directiveMap(for: schema).values)
        return field.directives.filter { names.contains($0.name) }.map(\.printed)
    }

    // MARK: _entities query builder

    /// An `_entities` operation for `entity` addressed by `key`, selecting `fields`
    /// (default: the entity's own non-`@external` leaf fields) plus a representations
    /// variables block with placeholder values for every key field.
    public static func entitiesQuery(for entity: Entity, key: Key, schema: GQLSchema, fields: [String]? = nil,
                                     count: Int = 1) -> (query: String, variables: String) {
        let externalName = directiveMap(for: schema)["external"] ?? "external"
        let type = schema.types[entity.typeName]
        let selected = fields ?? (type?.fields ?? []).filter { f in
            guard let k = schema.types[f.type.namedType]?.kind, k.isLeaf else { return false }
            return f.directives.allSatisfy { $0.name != externalName } && f.arguments.allSatisfy { !$0.isRequired }
        }.map(\.name)
        var lines = ["query \(entity.typeName)Entities($representations: [_Any!]!) {",
                     "  _entities(representations: $representations) {",
                     "    __typename",
                     "    ... on \(entity.typeName) {"]
        func keyLines(_ fs: [KeyField], indent: String) -> [String] {
            fs.flatMap { f in f.children.isEmpty ? [indent + f.name] : [indent + f.name + " {"] + keyLines(f.children, indent: indent + "  ") + [indent + "}"] }
        }
        let keyFields = key.selection
        lines += keyLines(keyFields, indent: "      ")
        for f in selected where !keyFields.contains(where: { $0.name == f }) { lines.append("      \(f)") }
        lines += ["    }", "  }", "}"]

        func placeholder(_ ref: GQLTypeRef) -> SpecValue {
            if let item = ref.itemType { return .array([placeholder(item)]) }
            switch ref.namedType {
            case "Int": return .int(1)
            case "Float": return .double(1.5)
            case "Boolean": return .bool(true)
            case "ID": return .string("1")
            default:
                if let t = schema.types[ref.namedType], t.kind == .enumType, let v = t.enumValues.first { return .string(v.name) }
                return .string(ref.namedType.lowercased())
            }
        }
        func representation(_ fs: [KeyField], typeName: String) -> [SpecMember] {
            fs.map { f in
                let fieldType = schema.field(f.name, on: typeName)?.type ?? .named("String")
                if f.children.isEmpty { return SpecMember(f.name, placeholder(fieldType)) }
                let inner = SpecValue.object(representation(f.children, typeName: fieldType.namedType))
                return SpecMember(f.name, fieldType.isList ? .array([inner]) : inner)
            }
        }
        let rep = SpecValue.object([SpecMember("__typename", .string(entity.typeName))] + representation(keyFields, typeName: entity.typeName))
        let vars = SpecValue.object([SpecMember("representations", .array(Array(repeating: rep, count: max(1, count))))])
        return (lines.joined(separator: "\n"), vars.json(pretty: true))
    }
}
