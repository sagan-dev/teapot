import Foundation

/// A directive applied in SDL (`@key(fields: "id")`), kept for federation and printing.
public struct GQLAppliedDirective: Hashable, Sendable {
    public var name: String
    public var arguments: [String: GQLValue]
    /// Argument order as written.
    public var argumentOrder: [String]

    public init(_ node: GQLDirective) {
        name = node.name.value
        arguments = Dictionary(node.arguments.map { ($0.name.value, $0.value) }, uniquingKeysWith: { a, _ in a })
        argumentOrder = node.arguments.map(\.name.value)
    }

    public var printed: String {
        guard !argumentOrder.isEmpty else { return "@\(name)" }
        return "@\(name)(" + argumentOrder.compactMap { k in arguments[k].map { "\(k): \($0.printed)" } }.joined(separator: ", ") + ")"
    }

    /// The string value of an argument (`fields: "id sku"` → `id sku`).
    public func string(_ arg: String) -> String? {
        if case .string(let s, _)? = arguments[arg]?.kind { return s }
        return nil
    }

    public func bool(_ arg: String) -> Bool? {
        if case .boolean(let b)? = arguments[arg]?.kind { return b }
        return nil
    }
}

public struct GQLSchemaInputValue: Hashable, Sendable, Identifiable {
    public var name: String
    public var description: String?
    public var type: GQLTypeRef
    /// GraphQL source text of the default value (as in introspection `defaultValue`).
    public var defaultValue: String?
    public var isDeprecated = false
    public var deprecationReason: String?
    public var directives: [GQLAppliedDirective] = []

    public var id: String { name }
    /// Required: non-null and no default value.
    public var isRequired: Bool { type.isNonNull && defaultValue == nil }

    public init(name: String, description: String? = nil, type: GQLTypeRef, defaultValue: String? = nil,
                isDeprecated: Bool = false, deprecationReason: String? = nil) {
        self.name = name
        self.description = description
        self.type = type
        self.defaultValue = defaultValue
        self.isDeprecated = isDeprecated
        self.deprecationReason = deprecationReason
    }
}

public struct GQLSchemaField: Hashable, Sendable, Identifiable {
    public var name: String
    public var description: String?
    public var arguments: [GQLSchemaInputValue]
    public var type: GQLTypeRef
    public var isDeprecated = false
    public var deprecationReason: String?
    public var directives: [GQLAppliedDirective] = []

    public var id: String { name }

    public init(name: String, description: String? = nil, arguments: [GQLSchemaInputValue] = [], type: GQLTypeRef,
                isDeprecated: Bool = false, deprecationReason: String? = nil) {
        self.name = name
        self.description = description
        self.arguments = arguments
        self.type = type
        self.isDeprecated = isDeprecated
        self.deprecationReason = deprecationReason
    }

    public func argument(_ name: String) -> GQLSchemaInputValue? { arguments.first { $0.name == name } }
}

public struct GQLSchemaEnumValue: Hashable, Sendable, Identifiable {
    public var name: String
    public var description: String?
    public var isDeprecated = false
    public var deprecationReason: String?
    public var directives: [GQLAppliedDirective] = []
    public var id: String { name }

    public init(name: String, description: String? = nil, isDeprecated: Bool = false, deprecationReason: String? = nil) {
        self.name = name
        self.description = description
        self.isDeprecated = isDeprecated
        self.deprecationReason = deprecationReason
    }
}

public struct GQLSchemaType: Hashable, Sendable, Identifiable {
    public var name: String
    public var kind: GQLTypeKind
    public var description: String?
    public var fields: [GQLSchemaField] = []
    public var interfaces: [String] = []
    /// Union members (for interfaces the implementations are computed by the schema).
    public var unionMembers: [String] = []
    public var enumValues: [GQLSchemaEnumValue] = []
    public var inputFields: [GQLSchemaInputValue] = []
    public var specifiedByURL: String?
    public var isOneOf = false
    public var directives: [GQLAppliedDirective] = []

    public var id: String { name }

    public init(name: String, kind: GQLTypeKind, description: String? = nil) {
        self.name = name
        self.kind = kind
        self.description = description
    }

    public func field(_ name: String) -> GQLSchemaField? { fields.first { $0.name == name } }
    public func inputField(_ name: String) -> GQLSchemaInputValue? { inputFields.first { $0.name == name } }
    public func enumValue(_ name: String) -> GQLSchemaEnumValue? { enumValues.first { $0.name == name } }
    public func directives(named name: String) -> [GQLAppliedDirective] { directives.filter { $0.name == name } }

    public var isBuiltIn: Bool { name.hasPrefix("__") || GQLSchema.builtInScalars.contains(name) }
}

public struct GQLSchemaDirective: Hashable, Sendable, Identifiable {
    public var name: String
    public var description: String?
    public var arguments: [GQLSchemaInputValue]
    public var locations: [String]
    public var isRepeatable: Bool
    public var id: String { name }

    public init(name: String, description: String? = nil, arguments: [GQLSchemaInputValue] = [], locations: [String], isRepeatable: Bool = false) {
        self.name = name
        self.description = description
        self.arguments = arguments
        self.locations = locations
        self.isRepeatable = isRepeatable
    }
}

/// A GraphQL schema built from SDL or an introspection result.
public struct GQLSchema: Hashable, Sendable {
    public var description: String?
    public private(set) var types: [String: GQLSchemaType] = [:]
    /// Type names in definition order (built-ins last).
    public private(set) var typeOrder: [String] = []
    public var directives: [String: GQLSchemaDirective] = [:]
    public var directiveOrder: [String] = []
    public var queryType: String?
    public var mutationType: String?
    public var subscriptionType: String?
    public var schemaDirectives: [GQLAppliedDirective] = []
    /// Implementations of each interface (objects and interfaces), computed on insert.
    public private(set) var implementations: [String: [String]] = [:]

    public static let builtInScalars: Set<String> = ["Int", "Float", "String", "Boolean", "ID"]
    public static let specifiedDirectives: Set<String> = ["skip", "include", "deprecated", "specifiedBy", "oneOf"]

    public init() {}

    public mutating func setType(_ type: GQLSchemaType) {
        if types[type.name] == nil { typeOrder.append(type.name) }
        types[type.name] = type
        recomputeImplementations()
    }

    public mutating func setTypes(_ list: [GQLSchemaType]) {
        for t in list {
            if types[t.name] == nil { typeOrder.append(t.name) }
            types[t.name] = t
        }
        recomputeImplementations()
    }

    public mutating func removeType(_ name: String) {
        types[name] = nil
        typeOrder.removeAll { $0 == name }
        recomputeImplementations()
    }

    public mutating func setDirective(_ d: GQLSchemaDirective) {
        if directives[d.name] == nil { directiveOrder.append(d.name) }
        directives[d.name] = d
    }

    private mutating func recomputeImplementations() {
        var map: [String: [String]] = [:]
        for name in typeOrder {
            guard let t = types[name], t.kind == .object || t.kind == .interface else { continue }
            for i in t.interfaces { map[i, default: []].append(name) }
        }
        implementations = map
    }

    // MARK: Lookup

    public subscript(name: String) -> GQLSchemaType? { types[name] }

    public func rootType(_ op: GQLOperationType) -> GQLSchemaType? {
        switch op {
        case .query: queryType.flatMap { types[$0] }
        case .mutation: mutationType.flatMap { types[$0] }
        case .subscription: subscriptionType.flatMap { types[$0] }
        }
    }

    /// User-defined types (no `__` introspection types, no built-in scalars) in definition order.
    public var userTypes: [GQLSchemaType] {
        typeOrder.compactMap { types[$0] }.filter { !$0.isBuiltIn }
    }

    public var userDirectives: [GQLSchemaDirective] {
        directiveOrder.compactMap { directives[$0] }.filter { !Self.specifiedDirectives.contains($0.name) }
    }

    /// Field lookup including the meta fields `__typename` (every composite type) and
    /// `__schema` / `__type` (query root).
    public func field(_ name: String, on typeName: String) -> GQLSchemaField? {
        if name == "__typename", let t = types[typeName], t.kind.isComposite {
            return GQLSchemaField(name: "__typename", description: "The name of the current Object type at runtime.", type: .nonNull(.named("String")))
        }
        if typeName == queryType {
            if name == "__schema" {
                return GQLSchemaField(name: "__schema", description: "Access the current type schema of this server.", type: .nonNull(.named("__Schema")))
            }
            if name == "__type" {
                return GQLSchemaField(name: "__type", description: "Request the type information of a single type.",
                                      arguments: [GQLSchemaInputValue(name: "name", type: .nonNull(.named("String")))], type: .named("__Type"))
            }
        }
        return types[typeName]?.field(name)
    }

    /// Concrete object types a value of `typeName` can be (itself for objects).
    public func possibleTypes(of typeName: String) -> [String] {
        guard let t = types[typeName] else { return [] }
        switch t.kind {
        case .object: return [t.name]
        case .union: return t.unionMembers
        case .interface:
            var out: [String] = []
            var seen = Set<String>()
            func visit(_ name: String) {
                for impl in implementations[name] ?? [] where seen.insert(impl).inserted {
                    if types[impl]?.kind == .object { out.append(impl) } else { visit(impl) }
                }
            }
            visit(typeName)
            return out
        default: return []
        }
    }

    public func isPossibleType(_ abstract: String, _ object: String) -> Bool {
        possibleTypes(of: abstract).contains(object)
    }

    /// `true` when `type` and `other` could share a runtime object type (fragment spreads).
    public func typesOverlap(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let pa = Set(possibleTypes(of: a)), pb = Set(possibleTypes(of: b))
        return !pa.isDisjoint(with: pb)
    }

    public func isInputType(_ ref: GQLTypeRef) -> Bool { types[ref.namedType]?.kind.isInput ?? false }
    public func isOutputType(_ ref: GQLTypeRef) -> Bool {
        guard let k = types[ref.namedType]?.kind else { return false }
        return k != .inputObject
    }

    /// `maybeSub` can be used where `superType` is expected (spec `IsTypeSubTypeOf`, output types).
    public func isSubType(_ maybeSub: GQLTypeRef, of superType: GQLTypeRef) -> Bool {
        if maybeSub == superType { return true }
        if case .nonNull(let s) = superType {
            if case .nonNull(let m) = maybeSub { return isSubType(m, of: s) }
            return false
        }
        if case .nonNull(let m) = maybeSub { return isSubType(m, of: superType) }
        if case .list(let s) = superType {
            if case .list(let m) = maybeSub { return isSubType(m, of: s) }
            return false
        }
        if case .list = maybeSub { return false }
        if let sup = types[superType.namedType], sup.kind.isAbstract {
            return isPossibleType(sup.name, maybeSub.namedType)
                || (implementations[sup.name]?.contains(maybeSub.namedType) ?? false)
        }
        return false
    }

    /// Entities of a federated subgraph (`@key`).
    public var entityTypes: [GQLSchemaType] {
        userTypes.filter { !$0.directives(named: "key").isEmpty }
    }
}
