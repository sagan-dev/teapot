import Foundation

public struct GQLSchemaError: Error, Hashable, Sendable, CustomStringConvertible {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// Builds `GQLSchema` from SDL (`.graphql` / `.graphqls`, incl. extensions) or from an
/// introspection result, and prints schemas back as SDL.
public enum GQLSchemaBuilder {
    // MARK: Built-ins

    /// Built-in scalars, specified directives and the introspection types (current spec draft:
    /// `isRepeatable`, `specifiedByURL`, input value deprecation, `isOneOf`).
    public static let builtInSDL = #"""
    "The `Int` scalar type represents non-fractional signed whole numeric values. Int can represent values between -(2^31) and 2^31 - 1."
    scalar Int
    "The `Float` scalar type represents signed double-precision fractional values as specified by IEEE 754."
    scalar Float
    "The `String` scalar type represents textual data, represented as UTF-8 character sequences."
    scalar String
    "The `Boolean` scalar type represents `true` or `false`."
    scalar Boolean
    "The `ID` scalar type represents a unique identifier. It is serialized as a String; Int input is accepted."
    scalar ID

    "Directs the executor to include this field or fragment only when the `if` argument is true."
    directive @include("Included when true." if: Boolean!) on FIELD | FRAGMENT_SPREAD | INLINE_FRAGMENT
    "Directs the executor to skip this field or fragment when the `if` argument is true."
    directive @skip("Skipped when true." if: Boolean!) on FIELD | FRAGMENT_SPREAD | INLINE_FRAGMENT
    "Marks an element of a GraphQL schema as no longer supported."
    directive @deprecated(reason: String = "No longer supported") on FIELD_DEFINITION | ARGUMENT_DEFINITION | INPUT_FIELD_DEFINITION | ENUM_VALUE
    "Exposes a URL that specifies the behavior of this scalar."
    directive @specifiedBy(url: String!) on SCALAR
    "Indicates exactly one field must be supplied and this field must not be `null`."
    directive @oneOf on INPUT_OBJECT

    type __Schema {
      description: String
      types: [__Type!]!
      queryType: __Type!
      mutationType: __Type
      subscriptionType: __Type
      directives: [__Directive!]!
    }
    type __Type {
      kind: __TypeKind!
      name: String
      description: String
      fields(includeDeprecated: Boolean = false): [__Field!]
      interfaces: [__Type!]
      possibleTypes: [__Type!]
      enumValues(includeDeprecated: Boolean = false): [__EnumValue!]
      inputFields(includeDeprecated: Boolean = false): [__InputValue!]
      ofType: __Type
      specifiedByURL: String
      isOneOf: Boolean
    }
    enum __TypeKind { SCALAR OBJECT INTERFACE UNION ENUM INPUT_OBJECT LIST NON_NULL }
    type __Field {
      name: String!
      description: String
      args(includeDeprecated: Boolean = false): [__InputValue!]!
      type: __Type!
      isDeprecated: Boolean!
      deprecationReason: String
    }
    type __InputValue {
      name: String!
      description: String
      type: __Type!
      defaultValue: String
      isDeprecated: Boolean!
      deprecationReason: String
    }
    type __EnumValue {
      name: String!
      description: String
      isDeprecated: Boolean!
      deprecationReason: String
    }
    type __Directive {
      name: String!
      description: String
      isRepeatable: Boolean!
      locations: [__DirectiveLocation!]!
      args(includeDeprecated: Boolean = false): [__InputValue!]!
    }
    enum __DirectiveLocation {
      QUERY MUTATION SUBSCRIPTION FIELD FRAGMENT_DEFINITION FRAGMENT_SPREAD INLINE_FRAGMENT VARIABLE_DEFINITION
      SCHEMA SCALAR OBJECT FIELD_DEFINITION ARGUMENT_DEFINITION INTERFACE UNION ENUM ENUM_VALUE INPUT_OBJECT INPUT_FIELD_DEFINITION
    }
    """#

    nonisolated(unsafe) private static var cachedBase: GQLSchema?
    private static let baseLock = NSLock()

    /// A schema containing only the built-ins.
    static var base: GQLSchema {
        baseLock.withLock {
            if let cachedBase { return cachedBase }
            var s = GQLSchema()
            var ignored: [GQLDiagnostic] = []
            apply(GQLParser.parse(builtInSDL).document, to: &s, diagnostics: &ignored)
            cachedBase = s
            return s
        }
    }

    // MARK: SDL

    public struct SDLResult: Sendable {
        public var schema: GQLSchema
        public var diagnostics: [GQLDiagnostic]
    }

    /// Builds a schema from one or more SDL sources. Unknown applied directives are kept
    /// (federation, custom directives); missing referenced types are reported.
    public static func build(sdl: String) -> SDLResult {
        build(sdl: [sdl])
    }

    public static func build(sdl sources: [String], federation: Bool? = nil) -> SDLResult {
        var schema = base
        var diagnostics: [GQLDiagnostic] = []
        var documents: [GQLDocument] = []
        for text in sources {
            let parsed = GQLParser.parse(text)
            diagnostics += parsed.diagnostics
            documents.append(parsed.document)
        }
        let isFederated = federation ?? documents.contains(where: GQLFederation.looksLikeSubgraph)
        for doc in documents { apply(doc, to: &schema, diagnostics: &diagnostics) }
        if isFederated { GQLFederation.complete(&schema) }
        // Default root types by name.
        if schema.queryType == nil, schema.types["Query"]?.kind == .object { schema.queryType = "Query" }
        if schema.mutationType == nil, schema.types["Mutation"]?.kind == .object { schema.mutationType = "Mutation" }
        if schema.subscriptionType == nil, schema.types["Subscription"]?.kind == .object { schema.subscriptionType = "Subscription" }
        diagnostics += checkReferences(schema)
        return SDLResult(schema: schema, diagnostics: diagnostics)
    }

    private static func apply(_ doc: GQLDocument, to schema: inout GQLSchema, diagnostics: inout [GQLDiagnostic]) {
        var extensions: [GQLTypeDefinition] = []
        var newTypes: [GQLSchemaType] = []
        for def in doc.definitions {
            switch def {
            case .type(let t) where t.isExtension:
                extensions.append(t)
            case .type(let t):
                if let existing = schema.types[t.name.value], existing.isBuiltIn { continue }
                if schema.types[t.name.value] != nil || newTypes.contains(where: { $0.name == t.name.value }) {
                    diagnostics.append(GQLDiagnostic(.error, "There can be only one type named \"\(t.name.value)\".", span: t.name.span, rule: "UniqueTypeNames"))
                    continue
                }
                newTypes.append(makeType(t))
            case .directive(let d):
                schema.setDirective(GQLSchemaDirective(
                    name: d.name.value, description: d.description, arguments: d.arguments.map(makeInputValue),
                    locations: d.locations.map(\.value), isRepeatable: d.isRepeatable))
            case .schema(let s):
                if !s.isExtension, s.description != nil { schema.description = s.description }
                schema.schemaDirectives += s.directives.map(GQLAppliedDirective.init)
                for op in s.operationTypes {
                    switch op.operation {
                    case .query: schema.queryType = op.type.value
                    case .mutation: schema.mutationType = op.type.value
                    case .subscription: schema.subscriptionType = op.type.value
                    }
                }
            case .operation(let o):
                diagnostics.append(GQLDiagnostic(.warning, "Operations are ignored in a schema document.", span: o.span, rule: "ExecutableInSchema"))
            case .fragment(let f):
                diagnostics.append(GQLDiagnostic(.warning, "Fragments are ignored in a schema document.", span: f.span, rule: "ExecutableInSchema"))
            }
        }
        schema.setTypes(newTypes)
        for ext in extensions {
            guard var t = schema.types[ext.name.value] else {
                // Federation 1 subgraphs extend types defined elsewhere: treat as a definition.
                var asDef = ext
                asDef.isExtension = false
                schema.setType(makeType(asDef))
                continue
            }
            if t.kind != ext.kind {
                diagnostics.append(GQLDiagnostic(.error, "Cannot extend \(t.kind.keyword) \"\(t.name)\" with \(ext.kind.keyword).", span: ext.name.span, rule: "PossibleTypeExtensions"))
                continue
            }
            let add = makeType(ext)
            t.fields += add.fields.filter { f in !t.fields.contains { $0.name == f.name } }
            t.interfaces += add.interfaces.filter { !t.interfaces.contains($0) }
            t.unionMembers += add.unionMembers.filter { !t.unionMembers.contains($0) }
            t.enumValues += add.enumValues.filter { v in !t.enumValues.contains { $0.name == v.name } }
            t.inputFields += add.inputFields.filter { v in !t.inputFields.contains { $0.name == v.name } }
            t.directives += add.directives
            if add.specifiedByURL != nil { t.specifiedByURL = add.specifiedByURL }
            if add.isOneOf { t.isOneOf = true }
            schema.setType(t)
        }
    }

    static func deprecation(_ directives: [GQLDirective]) -> (Bool, String?) {
        guard let d = directives.first(where: { $0.name.value == "deprecated" }) else { return (false, nil) }
        if case .string(let s, _)? = d.argument("reason")?.kind { return (true, s) }
        return (true, "No longer supported")
    }

    static func makeInputValue(_ v: GQLInputValueDefinition) -> GQLSchemaInputValue {
        let (dep, reason) = deprecation(v.directives)
        var out = GQLSchemaInputValue(name: v.name.value, description: v.description, type: v.type.type,
                                      defaultValue: v.defaultValue?.printed, isDeprecated: dep, deprecationReason: reason)
        out.directives = v.directives.map(GQLAppliedDirective.init)
        return out
    }

    static func makeType(_ t: GQLTypeDefinition) -> GQLSchemaType {
        var out = GQLSchemaType(name: t.name.value, kind: t.kind, description: t.description)
        out.interfaces = t.interfaces.map(\.value)
        out.unionMembers = t.unionMembers.map(\.value)
        out.directives = t.directives.map(GQLAppliedDirective.init)
        out.fields = t.fields.map { f in
            let (dep, reason) = deprecation(f.directives)
            var field = GQLSchemaField(name: f.name.value, description: f.description, arguments: f.arguments.map(makeInputValue),
                                       type: f.type.type, isDeprecated: dep, deprecationReason: reason)
            field.directives = f.directives.map(GQLAppliedDirective.init)
            return field
        }
        out.enumValues = t.enumValues.map { v in
            let (dep, reason) = deprecation(v.directives)
            var value = GQLSchemaEnumValue(name: v.name.value, description: v.description, isDeprecated: dep, deprecationReason: reason)
            value.directives = v.directives.map(GQLAppliedDirective.init)
            return value
        }
        out.inputFields = t.inputFields.map(makeInputValue)
        if let s = t.directives.first(where: { $0.name.value == "specifiedBy" }), case .string(let url, _)? = s.argument("url")?.kind {
            out.specifiedByURL = url
        }
        out.isOneOf = t.directives.contains { $0.name.value == "oneOf" }
        return out
    }

    /// Types referenced by fields, arguments, interfaces and union members must exist.
    static func checkReferences(_ s: GQLSchema) -> [GQLDiagnostic] {
        var missing = Set<String>()
        func check(_ ref: GQLTypeRef) { if s.types[ref.namedType] == nil { missing.insert(ref.namedType) } }
        for t in s.types.values {
            for f in t.fields { check(f.type); f.arguments.forEach { check($0.type) } }
            t.inputFields.forEach { check($0.type) }
            for n in t.interfaces + t.unionMembers where s.types[n] == nil { missing.insert(n) }
        }
        for d in s.directives.values { d.arguments.forEach { check($0.type) } }
        // Applied directives must be defined (or provided by federation / @link imports).
        var unknownDirectives = Set<String>()
        func checkApplied(_ ds: [GQLAppliedDirective]) { for d in ds where s.directives[d.name] == nil { unknownDirectives.insert(d.name) } }
        checkApplied(s.schemaDirectives)
        for t in s.types.values where !t.isBuiltIn {
            checkApplied(t.directives)
            for f in t.fields { checkApplied(f.directives); f.arguments.forEach { checkApplied($0.directives) } }
            t.inputFields.forEach { checkApplied($0.directives) }
            t.enumValues.forEach { checkApplied($0.directives) }
        }
        return missing.sorted().map { GQLDiagnostic(.error, "Unknown type \"\($0)\".", span: .zero, rule: "KnownTypeNames") }
            + unknownDirectives.sorted().map { GQLDiagnostic(.error, "Unknown directive \"@\($0)\".", span: .zero, rule: "KnownDirectives") }
    }

    // MARK: Introspection

    /// Builds a schema from an introspection result (`{"data": {"__schema": …}}`, `{"__schema": …}`
    /// or the `__schema` object itself).
    public static func build(introspection json: SpecValue) throws -> GQLSchema {
        let root = json["data"]?["__schema"] ?? json["__schema"] ?? json
        guard let typesValue = root["types"]?.array else {
            if let errors = json["errors"]?.array, let first = errors.first?["message"]?.string {
                throw GQLSchemaError("Introspection failed: \(first)")
            }
            throw GQLSchemaError("Not an introspection result (no __schema.types)")
        }
        var schema = base
        schema.description = root["description"]?.string
        var list: [GQLSchemaType] = []
        for tv in typesValue {
            guard let name = tv["name"]?.string, let kindName = tv["kind"]?.string, let kind = GQLTypeKind(rawValue: kindName) else { continue }
            if let existing = schema.types[name], existing.isBuiltIn {
                // Built-ins are already present (keep their descriptions from the server when given).
                if let d = tv["description"]?.string {
                    var copy = existing
                    copy.description = d
                    list.append(copy)
                }
                continue
            }
            var t = GQLSchemaType(name: name, kind: kind, description: tv["description"]?.string)
            t.fields = (tv["fields"]?.array ?? []).compactMap { f in
                guard let n = f["name"]?.string, let type = try? typeRef(f["type"]) else { return nil }
                return GQLSchemaField(name: n, description: f["description"]?.string,
                                      arguments: (f["args"]?.array ?? []).compactMap(inputValue), type: type,
                                      isDeprecated: f["isDeprecated"]?.bool ?? false, deprecationReason: f["deprecationReason"]?.string)
            }
            t.inputFields = (tv["inputFields"]?.array ?? []).compactMap(inputValue)
            t.interfaces = (tv["interfaces"]?.array ?? []).compactMap { $0["name"]?.string }
            if kind == .union { t.unionMembers = (tv["possibleTypes"]?.array ?? []).compactMap { $0["name"]?.string } }
            t.enumValues = (tv["enumValues"]?.array ?? []).compactMap { v in
                guard let n = v["name"]?.string else { return nil }
                return GQLSchemaEnumValue(name: n, description: v["description"]?.string,
                                          isDeprecated: v["isDeprecated"]?.bool ?? false, deprecationReason: v["deprecationReason"]?.string)
            }
            t.specifiedByURL = tv["specifiedByURL"]?.string ?? tv["specifiedByUrl"]?.string
            t.isOneOf = tv["isOneOf"]?.bool ?? false
            list.append(t)
        }
        schema.setTypes(list)
        schema.queryType = root["queryType"]?["name"]?.string
        schema.mutationType = root["mutationType"]?["name"]?.string
        schema.subscriptionType = root["subscriptionType"]?["name"]?.string
        for dv in root["directives"]?.array ?? [] {
            guard let name = dv["name"]?.string else { continue }
            schema.setDirective(GQLSchemaDirective(
                name: name, description: dv["description"]?.string,
                arguments: (dv["args"]?.array ?? []).compactMap(inputValue),
                locations: (dv["locations"]?.array ?? []).compactMap(\.string),
                isRepeatable: dv["isRepeatable"]?.bool ?? false))
        }
        return schema
    }

    private static func inputValue(_ v: SpecValue) -> GQLSchemaInputValue? {
        guard let n = v["name"]?.string, let type = try? typeRef(v["type"]) else { return nil }
        let def: String? = if case .string(let s)? = v["defaultValue"] { s } else { nil }
        return GQLSchemaInputValue(name: n, description: v["description"]?.string, type: type, defaultValue: def,
                                   isDeprecated: v["isDeprecated"]?.bool ?? false, deprecationReason: v["deprecationReason"]?.string)
    }

    private static func typeRef(_ v: SpecValue?) throws -> GQLTypeRef {
        guard let v, let kind = v["kind"]?.string else { throw GQLSchemaError("Invalid type reference") }
        switch kind {
        case "NON_NULL": return .nonNull(try typeRef(v["ofType"]))
        case "LIST": return .list(try typeRef(v["ofType"]))
        default:
            guard let n = v["name"]?.string else { throw GQLSchemaError("Invalid type reference") }
            return .named(n)
        }
    }

    /// The introspection query: current spec fields, with a type-reference depth of 9.
    /// - Parameters:
    ///   - inputValueDeprecation: `args(includeDeprecated: true)` + `isDeprecated` on input values.
    ///   - oneOf: asks for `__Type.isOneOf` (only servers implementing the RFC support it).
    public static func introspectionQuery(descriptions: Bool = true, specifiedByURL: Bool = true, directiveIsRepeatable: Bool = true,
                                          schemaDescription: Bool = true, inputValueDeprecation: Bool = true, oneOf: Bool = false) -> String {
        let desc = descriptions ? "description" : ""
        let inc = inputValueDeprecation ? "(includeDeprecated: true)" : ""
        let dep = inputValueDeprecation ? "isDeprecated\n  deprecationReason" : ""
        return """
        query IntrospectionQuery {
          __schema {
            \(schemaDescription ? "description" : "")
            queryType { name }
            mutationType { name }
            subscriptionType { name }
            types { ...FullType }
            directives {
              name
              \(desc)
              \(directiveIsRepeatable ? "isRepeatable" : "")
              locations
              args\(inc) { ...InputValue }
            }
          }
        }

        fragment FullType on __Type {
          kind
          name
          \(desc)
          \(specifiedByURL ? "specifiedByURL" : "")
          \(oneOf ? "isOneOf" : "")
          fields(includeDeprecated: true) {
            name
            \(desc)
            args\(inc) { ...InputValue }
            type { ...TypeRef }
            isDeprecated
            deprecationReason
          }
          inputFields\(inc) { ...InputValue }
          interfaces { ...TypeRef }
          enumValues(includeDeprecated: true) {
            name
            \(desc)
            isDeprecated
            deprecationReason
          }
          possibleTypes { ...TypeRef }
        }

        fragment InputValue on __InputValue {
          name
          \(desc)
          type { ...TypeRef }
          defaultValue
          \(dep)
        }

        fragment TypeRef on __Type {
          kind
          name
          ofType { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name } } } } } } } }
        }
        """
        .components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.joined(separator: "\n")
    }

    // MARK: SDL printing

    /// SDL of the user-defined part of the schema (stable order: schema, directives, types).
    /// Applied directives from SDL sources (e.g. federation `@key`) are printed too.
    public static func printSDL(_ s: GQLSchema) -> String {
        var blocks: [String] = []
        let defaultRoots = (s.queryType ?? "Query") == "Query" && (s.mutationType ?? "Mutation") == "Mutation"
            && (s.subscriptionType ?? "Subscription") == "Subscription"
        if !defaultRoots || s.description != nil || !s.schemaDirectives.isEmpty {
            var b = s.description.map { GQLLexer.printBlockString($0) + "\n" } ?? ""
            b += "schema" + s.schemaDirectives.map { " " + $0.printed }.joined() + " {\n"
            if let q = s.queryType { b += "  query: \(q)\n" }
            if let m = s.mutationType { b += "  mutation: \(m)\n" }
            if let sub = s.subscriptionType { b += "  subscription: \(sub)\n" }
            blocks.append(b + "}")
        }
        for d in s.userDirectives {
            var b = describe(d.description, indent: "")
            b += "directive @\(d.name)" + printArgs(d.arguments, indent: "")
            if d.isRepeatable { b += " repeatable" }
            b += " on " + d.locations.joined(separator: " | ")
            blocks.append(b)
        }
        for t in s.userTypes {
            var b = describe(t.description, indent: "")
            let dirs = t.directives.filter { !["specifiedBy", "oneOf"].contains($0.name) }.map { " " + $0.printed }.joined()
            switch t.kind {
            case .scalar:
                b += "scalar \(t.name)"
                if let url = t.specifiedByURL { b += " @specifiedBy(url: \(SpecValue.quote(url)))" }
                b += dirs
            case .object, .interface:
                b += "\(t.kind.keyword) \(t.name)"
                if !t.interfaces.isEmpty { b += " implements " + t.interfaces.joined(separator: " & ") }
                b += dirs
                if !t.fields.isEmpty {
                    b += " {\n" + t.fields.map { f in
                        describe(f.description, indent: "  ") + "  \(f.name)" + printArgs(f.arguments, indent: "  ") + ": \(f.type)"
                            + deprecated(f.isDeprecated, f.deprecationReason)
                            + f.directives.filter { $0.name != "deprecated" }.map { " " + $0.printed }.joined()
                    }.joined(separator: "\n") + "\n}"
                }
            case .union:
                b += "union \(t.name)" + dirs
                if !t.unionMembers.isEmpty { b += " = " + t.unionMembers.joined(separator: " | ") }
            case .enumType:
                b += "enum \(t.name)" + dirs + " {\n" + t.enumValues.map { v in
                    describe(v.description, indent: "  ") + "  \(v.name)" + deprecated(v.isDeprecated, v.deprecationReason)
                        + v.directives.filter { $0.name != "deprecated" }.map { " " + $0.printed }.joined()
                }.joined(separator: "\n") + "\n}"
            case .inputObject:
                b += "input \(t.name)" + (t.isOneOf ? " @oneOf" : "") + dirs + " {\n"
                    + t.inputFields.map { describe($0.description, indent: "  ") + "  " + printInputValue($0) }.joined(separator: "\n") + "\n}"
            }
            blocks.append(b)
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }

    private static func describe(_ d: String?, indent: String) -> String {
        guard let d, !d.isEmpty else { return "" }
        return indent + GQLLexer.printBlockString(d, indent: indent) + "\n"
    }

    private static func deprecated(_ isDeprecated: Bool, _ reason: String?) -> String {
        guard isDeprecated else { return "" }
        if let reason, reason != "No longer supported" { return " @deprecated(reason: \(SpecValue.quote(reason)))" }
        return " @deprecated"
    }

    private static func printInputValue(_ a: GQLSchemaInputValue) -> String {
        "\(a.name): \(a.type)" + (a.defaultValue.map { " = \($0)" } ?? "") + deprecated(a.isDeprecated, a.deprecationReason)
            + a.directives.filter { $0.name != "deprecated" }.map { " " + $0.printed }.joined()
    }

    private static func printArgs(_ args: [GQLSchemaInputValue], indent: String) -> String {
        guard !args.isEmpty else { return "" }
        if args.allSatisfy({ $0.description == nil }) {
            return "(" + args.map(printInputValue).joined(separator: ", ") + ")"
        }
        return "(\n" + args.map { describe($0.description, indent: indent + "  ") + indent + "  " + printInputValue($0) }.joined(separator: "\n")
            + "\n\(indent))"
    }

    // MARK: Schema → introspection JSON

    /// The `__schema` object for an introspection response (used by the local demo server and
    /// round-trip tests). Deprecated fields are included.
    public static func introspectionJSON(_ s: GQLSchema) -> SpecValue {
        func str(_ v: String?) -> SpecValue { v.map { .string($0) } ?? .null }
        func ref(_ t: GQLTypeRef) -> SpecValue {
            switch t {
            case .named(let n): .object([.init("kind", .string(s.types[n]?.kind.rawValue ?? "SCALAR")), .init("name", .string(n)), .init("ofType", .null)])
            case .list(let i): .object([.init("kind", .string("LIST")), .init("name", .null), .init("ofType", ref(i))])
            case .nonNull(let i): .object([.init("kind", .string("NON_NULL")), .init("name", .null), .init("ofType", ref(i))])
            }
        }
        func named(_ n: String?) -> SpecValue {
            guard let n, let t = s.types[n] else { return .null }
            return .object([.init("kind", .string(t.kind.rawValue)), .init("name", .string(n)), .init("ofType", .null)])
        }
        func input(_ v: GQLSchemaInputValue) -> SpecValue {
            .object([.init("name", .string(v.name)), .init("description", str(v.description)), .init("type", ref(v.type)),
                     .init("defaultValue", str(v.defaultValue)), .init("isDeprecated", .bool(v.isDeprecated)),
                     .init("deprecationReason", str(v.deprecationReason))])
        }
        let types: [SpecValue] = s.typeOrder.compactMap { s.types[$0] }.map { t in
            let composite = t.kind == .object || t.kind == .interface
            return .object([
                .init("kind", .string(t.kind.rawValue)),
                .init("name", .string(t.name)),
                .init("description", str(t.description)),
                .init("specifiedByURL", str(t.specifiedByURL)),
                .init("isOneOf", t.kind == .inputObject ? .bool(t.isOneOf) : .null),
                .init("fields", composite ? .array(t.fields.map { f in
                    .object([.init("name", .string(f.name)), .init("description", str(f.description)),
                             .init("args", .array(f.arguments.map(input))), .init("type", ref(f.type)),
                             .init("isDeprecated", .bool(f.isDeprecated)), .init("deprecationReason", str(f.deprecationReason))])
                }) : .null),
                .init("inputFields", t.kind == .inputObject ? .array(t.inputFields.map(input)) : .null),
                .init("interfaces", composite ? .array(t.interfaces.map { named($0) }) : .null),
                .init("enumValues", t.kind == .enumType ? .array(t.enumValues.map { v in
                    .object([.init("name", .string(v.name)), .init("description", str(v.description)),
                             .init("isDeprecated", .bool(v.isDeprecated)), .init("deprecationReason", str(v.deprecationReason))])
                }) : .null),
                .init("possibleTypes", t.kind.isAbstract ? .array(s.possibleTypes(of: t.name).map { named($0) }) : .null),
            ])
        }
        let directives: [SpecValue] = s.directiveOrder.compactMap { s.directives[$0] }.map { d in
            .object([.init("name", .string(d.name)), .init("description", str(d.description)),
                     .init("isRepeatable", .bool(d.isRepeatable)), .init("locations", .array(d.locations.map { .string($0) })),
                     .init("args", .array(d.arguments.map(input)))])
        }
        return .object([
            .init("description", str(s.description)),
            .init("queryType", named(s.queryType)),
            .init("mutationType", named(s.mutationType)),
            .init("subscriptionType", named(s.subscriptionType)),
            .init("types", .array(types)),
            .init("directives", .array(directives)),
        ])
    }
}
