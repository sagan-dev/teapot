import Foundation

// AST for GraphQL executable documents and SDL. Every node keeps its source span
// (UTF-16 offsets) so diagnostics and editor features point at exact ranges.

public struct GQLName: Hashable, Sendable {
    public var value: String
    public var span: GQLSpan
    public init(_ value: String, span: GQLSpan = .zero) {
        self.value = value
        self.span = span
    }
}

/// A type reference (`[Tea!]!`).
public indirect enum GQLTypeRef: Hashable, Sendable, CustomStringConvertible {
    case named(String)
    case list(GQLTypeRef)
    case nonNull(GQLTypeRef)

    public var description: String {
        switch self {
        case .named(let n): n
        case .list(let t): "[\(t)]"
        case .nonNull(let t): "\(t)!"
        }
    }

    public var namedType: String {
        switch self {
        case .named(let n): n
        case .list(let t), .nonNull(let t): t.namedType
        }
    }

    public var isNonNull: Bool { if case .nonNull = self { true } else { false } }
    public var nullable: GQLTypeRef { if case .nonNull(let t) = self { t } else { self } }
    public var isList: Bool { if case .list = nullable { true } else { false } }
    /// The item type of a (nullable or non-null) list.
    public var itemType: GQLTypeRef? { if case .list(let t) = nullable { t } else { nil } }
}

public struct GQLTypeNode: Hashable, Sendable {
    public var type: GQLTypeRef
    public var span: GQLSpan
    /// Span of the named type inside (for "unknown type" diagnostics).
    public var nameSpan: GQLSpan
}

public struct GQLObjectField: Hashable, Sendable {
    public var name: GQLName
    public var value: GQLValue
}

public struct GQLValue: Hashable, Sendable {
    public indirect enum Kind: Hashable, Sendable {
        case variable(String)
        case int(String)
        case float(String)
        case string(String, block: Bool)
        case boolean(Bool)
        case null
        case enumValue(String)
        case list([GQLValue])
        case object([GQLObjectField])
        /// `{{name}}` from the `.http` file (any type; substituted before sending).
        case template(String)
    }

    public var kind: Kind
    public var span: GQLSpan

    public init(_ kind: Kind, span: GQLSpan = .zero) {
        self.kind = kind
        self.span = span
    }

    /// GraphQL source text of the value.
    public var printed: String {
        switch kind {
        case .variable(let n): "$" + n
        case .int(let s), .float(let s): s
        case .string(let s, let block): block ? GQLLexer.printBlockString(s) : SpecValue.quote(s)
        case .boolean(let b): b ? "true" : "false"
        case .null: "null"
        case .enumValue(let e): e
        case .list(let items): "[" + items.map(\.printed).joined(separator: ", ") + "]"
        case .object(let fields): "{" + fields.map { "\($0.name.value): \($0.value.printed)" }.joined(separator: ", ") + "}"
        case .template(let n): "{{\(n)}}"
        }
    }

    public var containsVariables: Bool {
        switch kind {
        case .variable: true
        case .list(let items): items.contains(where: \.containsVariables)
        case .object(let fields): fields.contains { $0.value.containsVariables }
        default: false
        }
    }
}

public struct GQLArgument: Hashable, Sendable {
    public var name: GQLName
    public var value: GQLValue
    public var span: GQLSpan
}

public struct GQLDirective: Hashable, Sendable {
    public var name: GQLName
    public var arguments: [GQLArgument]
    public var span: GQLSpan

    public func argument(_ name: String) -> GQLValue? { arguments.first { $0.name.value == name }?.value }
}

public struct GQLField: Hashable, Sendable {
    public var alias: GQLName?
    public var name: GQLName
    public var arguments: [GQLArgument]
    public var directives: [GQLDirective]
    public var selectionSet: GQLSelectionSet?
    public var span: GQLSpan
    /// Span of the arguments in parentheses (including them), if present.
    public var argumentsSpan: GQLSpan?

    public var responseName: String { alias?.value ?? name.value }
}

public struct GQLFragmentSpread: Hashable, Sendable {
    public var name: GQLName
    public var directives: [GQLDirective]
    public var span: GQLSpan
}

public struct GQLInlineFragment: Hashable, Sendable {
    public var typeCondition: GQLName?
    public var directives: [GQLDirective]
    public var selectionSet: GQLSelectionSet
    public var span: GQLSpan
}

public enum GQLSelection: Hashable, Sendable {
    case field(GQLField)
    case fragmentSpread(GQLFragmentSpread)
    case inlineFragment(GQLInlineFragment)

    public var span: GQLSpan {
        switch self {
        case .field(let f): f.span
        case .fragmentSpread(let s): s.span
        case .inlineFragment(let i): i.span
        }
    }
}

public struct GQLSelectionSet: Hashable, Sendable {
    public var selections: [GQLSelection]
    public var span: GQLSpan
}

public enum GQLOperationType: String, Hashable, Sendable, CaseIterable {
    case query, mutation, subscription
}

public struct GQLVariableDefinition: Hashable, Sendable {
    public var variable: GQLName
    public var type: GQLTypeNode
    public var defaultValue: GQLValue?
    public var directives: [GQLDirective]
    public var span: GQLSpan
}

public struct GQLOperation: Hashable, Sendable {
    public var operation: GQLOperationType
    public var name: GQLName?
    public var variableDefinitions: [GQLVariableDefinition]
    public var directives: [GQLDirective]
    public var selectionSet: GQLSelectionSet
    public var span: GQLSpan
    /// `true` for the `{ … }` shorthand.
    public var isShorthand: Bool
}

public struct GQLFragment: Hashable, Sendable {
    public var name: GQLName
    public var typeCondition: GQLName
    public var directives: [GQLDirective]
    public var selectionSet: GQLSelectionSet
    public var span: GQLSpan
}

// MARK: - Type system

public struct GQLInputValueDefinition: Hashable, Sendable {
    public var description: String?
    public var name: GQLName
    public var type: GQLTypeNode
    public var defaultValue: GQLValue?
    public var directives: [GQLDirective]
    public var span: GQLSpan
}

public struct GQLFieldDefinition: Hashable, Sendable {
    public var description: String?
    public var name: GQLName
    public var arguments: [GQLInputValueDefinition]
    public var type: GQLTypeNode
    public var directives: [GQLDirective]
    public var span: GQLSpan
}

public struct GQLEnumValueDefinition: Hashable, Sendable {
    public var description: String?
    public var name: GQLName
    public var directives: [GQLDirective]
    public var span: GQLSpan
}

public enum GQLTypeKind: String, Hashable, Sendable, CaseIterable {
    case scalar = "SCALAR", object = "OBJECT", interface = "INTERFACE", union = "UNION"
    case enumType = "ENUM", inputObject = "INPUT_OBJECT"

    public var keyword: String {
        switch self {
        case .scalar: "scalar"
        case .object: "type"
        case .interface: "interface"
        case .union: "union"
        case .enumType: "enum"
        case .inputObject: "input"
        }
    }

    public var isComposite: Bool { self == .object || self == .interface || self == .union }
    public var isAbstract: Bool { self == .interface || self == .union }
    public var isInput: Bool { self == .scalar || self == .enumType || self == .inputObject }
    public var isLeaf: Bool { self == .scalar || self == .enumType }
}

public struct GQLTypeDefinition: Hashable, Sendable {
    public var kind: GQLTypeKind
    public var isExtension: Bool
    public var description: String?
    public var name: GQLName
    public var interfaces: [GQLName]
    public var directives: [GQLDirective]
    public var fields: [GQLFieldDefinition]
    public var unionMembers: [GQLName]
    public var enumValues: [GQLEnumValueDefinition]
    public var inputFields: [GQLInputValueDefinition]
    public var span: GQLSpan
}

public struct GQLOperationTypeDefinition: Hashable, Sendable {
    public var operation: GQLOperationType
    public var type: GQLName
}

public struct GQLSchemaDefinition: Hashable, Sendable {
    public var isExtension: Bool
    public var description: String?
    public var directives: [GQLDirective]
    public var operationTypes: [GQLOperationTypeDefinition]
    public var span: GQLSpan
}

public struct GQLDirectiveDefinition: Hashable, Sendable {
    public var description: String?
    public var name: GQLName
    public var arguments: [GQLInputValueDefinition]
    public var isRepeatable: Bool
    public var locations: [GQLName]
    public var span: GQLSpan
}

public enum GQLDefinition: Hashable, Sendable {
    case operation(GQLOperation)
    case fragment(GQLFragment)
    case schema(GQLSchemaDefinition)
    case type(GQLTypeDefinition)
    case directive(GQLDirectiveDefinition)

    public var span: GQLSpan {
        switch self {
        case .operation(let o): o.span
        case .fragment(let f): f.span
        case .schema(let s): s.span
        case .type(let t): t.span
        case .directive(let d): d.span
        }
    }

    public var isExecutable: Bool {
        switch self {
        case .operation, .fragment: true
        default: false
        }
    }
}

public struct GQLDocument: Hashable, Sendable {
    public var definitions: [GQLDefinition]

    public init(definitions: [GQLDefinition]) { self.definitions = definitions }

    public var operations: [GQLOperation] {
        definitions.compactMap { if case .operation(let o) = $0 { o } else { nil } }
    }

    public var fragments: [GQLFragment] {
        definitions.compactMap { if case .fragment(let f) = $0 { f } else { nil } }
    }

    public func fragment(named name: String) -> GQLFragment? { fragments.first { $0.name.value == name } }

    /// The operation to execute for `operationName` (spec `GetOperation()`): the named one, or
    /// the only operation when no name is given.
    public func operation(named name: String?) -> GQLOperation? {
        if let name, !name.isEmpty { return operations.first { $0.name?.value == name } }
        return operations.count == 1 ? operations[0] : nil
    }

    /// The operation whose span contains `offset` (the one under the caret).
    public func operation(at offset: Int) -> GQLOperation? {
        operations.first { $0.span.contains(offset) }
    }
}
