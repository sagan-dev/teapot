import Foundation

/// Recursive-descent parser for executable documents and SDL (type system definitions and
/// extensions). It never throws: syntax errors become diagnostics and the parser recovers
/// (skips to the next definition, or the next selection), so a half-typed query still yields
/// an AST for validation, highlighting and completion.
public struct GQLParser {
    public struct Result: Sendable {
        public var document: GQLDocument
        public var diagnostics: [GQLDiagnostic]
        /// Comments (`# …`) with their spans — kept for highlighting.
        public var comments: [GQLToken]
        public var tokens: [GQLToken]
    }

    private var tokens: [GQLToken]
    private var i = 0
    private var diagnostics: [GQLDiagnostic]
    private let end: Int
    /// Offsets at the start of a line: an unindented `query` / `fragment` inside an unclosed
    /// selection set starts the next definition (error recovery).
    private var lineStarts: Set<Int> = []

    public static func parse(_ text: String) -> Result {
        let (all, lexDiagnostics) = GQLLexer.tokenize(text)
        var p = GQLParser(tokens: all.filter { $0.kind != .comment && $0.kind != .invalid }, diagnostics: lexDiagnostics)
        p.lineStarts = Set(GQLSource(text).lineStarts)
        let doc = p.parseDocument()
        return Result(document: doc, diagnostics: p.diagnostics, comments: all.filter { $0.kind == .comment }, tokens: all)
    }

    private init(tokens: [GQLToken], diagnostics: [GQLDiagnostic]) {
        self.tokens = tokens
        self.diagnostics = diagnostics
        end = tokens.last?.span.end ?? 0
    }

    // MARK: Token helpers

    private var tok: GQLToken { tokens[min(i, tokens.count - 1)] }
    private func peek(_ k: Int) -> GQLToken { tokens[min(i + k, tokens.count - 1)] }
    private var prevEnd: Int { i > 0 ? tokens[min(i - 1, tokens.count - 1)].span.end : 0 }

    private mutating func advance() -> GQLToken {
        let t = tok
        if i < tokens.count - 1 { i += 1 }
        return t
    }

    private func isKeyword(_ word: String) -> Bool { tok.kind == .name && tok.value == word }

    private static func describe(_ t: GQLToken) -> String {
        switch t.kind {
        case .eof: "<EOF>"
        case .name: "Name \"\(t.value)\""
        case .int: "Int \"\(t.value)\""
        case .float: "Float \"\(t.value)\""
        case .string, .blockString: "String"
        case .template: "\"{{\(t.value)}}\""
        default: "\"\(t.value)\""
        }
    }

    private mutating func error(_ message: String, at span: GQLSpan? = nil) {
        let s = span ?? tok.span
        // A zero-width error at EOF still needs a visible range.
        let fixed = s.length == 0 ? GQLSpan(max(0, s.start - 1), s.start) : s
        if diagnostics.contains(where: { $0.span == fixed && $0.rule == "Syntax" }) { return }
        diagnostics.append(GQLDiagnostic(.error, message, span: fixed))
    }

    private mutating func unexpected(_ expected: String) {
        error("Expected \(expected), found \(Self.describe(tok))")
    }

    @discardableResult
    private mutating func expect(_ kind: GQLToken.Kind, _ label: String) -> Bool {
        if tok.kind == kind { _ = advance(); return true }
        unexpected(label)
        return false
    }

    private mutating func skip(_ kind: GQLToken.Kind) -> Bool {
        if tok.kind == kind { _ = advance(); return true }
        return false
    }

    private mutating func expectKeyword(_ word: String) -> Bool {
        if isKeyword(word) { _ = advance(); return true }
        unexpected("\"\(word)\"")
        return false
    }

    private mutating func parseName(_ label: String = "Name") -> GQLName? {
        if tok.kind == .name {
            let t = advance()
            return GQLName(t.value, span: t.span)
        }
        if tok.kind == .template {
            // `{{var}}` used as a name — accept so the rest still parses.
            let t = advance()
            return GQLName("{{\(t.value)}}", span: t.span)
        }
        unexpected(label)
        return nil
    }

    // MARK: Document

    private static let definitionKeywords: Set<String> = [
        "query", "mutation", "subscription", "fragment", "schema", "scalar", "type", "interface",
        "union", "enum", "input", "directive", "extend",
    ]

    private func atDefinitionStart() -> Bool {
        switch tok.kind {
        case .braceL, .string, .blockString: true
        case .name: Self.definitionKeywords.contains(tok.value)
        default: false
        }
    }

    private mutating func parseDocument() -> GQLDocument {
        var defs: [GQLDefinition] = []
        while tok.kind != .eof {
            let before = i
            if let def = parseDefinition() { defs.append(def) }
            if i == before {
                // No progress: report and skip to the next plausible definition start.
                if !diagnostics.contains(where: { $0.span.start == tok.span.start }) { unexpected("a definition") }
                _ = advance()
                var depth = 0
                while tok.kind != .eof {
                    if tok.kind == .braceL { depth += 1 } else if tok.kind == .braceR { depth = max(0, depth - 1) }
                    if depth == 0, tok.kind == .name, Self.definitionKeywords.contains(tok.value) { break }
                    _ = advance()
                }
            }
        }
        return GQLDocument(definitions: defs)
    }

    private mutating func parseDefinition() -> GQLDefinition? {
        if tok.kind == .braceL {
            let start = tok.span.start
            let set = parseSelectionSet()
            return .operation(GQLOperation(operation: .query, name: nil, variableDefinitions: [], directives: [],
                                           selectionSet: set, span: GQLSpan(start, prevEnd), isShorthand: true))
        }
        let hasDescription = tok.kind == .string || tok.kind == .blockString
        let keyword = hasDescription ? peek(1) : tok
        guard keyword.kind == .name else {
            unexpected("a definition")
            return nil
        }
        switch keyword.value {
        case "query", "mutation", "subscription":
            if hasDescription { error("Unexpected description before an operation") ; _ = advance() }
            return parseOperation()
        case "fragment":
            if hasDescription { error("Unexpected description before a fragment") ; _ = advance() }
            return parseFragment()
        case "schema", "scalar", "type", "interface", "union", "enum", "input", "directive":
            return parseTypeSystemDefinition()
        case "extend":
            if hasDescription { error("Extensions cannot have descriptions"); _ = advance() }
            return parseExtension()
        default:
            unexpected("a definition")
            return nil
        }
    }

    // MARK: Executable definitions

    private mutating func parseOperation() -> GQLDefinition {
        let start = tok.span.start
        let opTok = advance()
        let type = GQLOperationType(rawValue: opTok.value) ?? .query
        var name: GQLName?
        if tok.kind == .name { name = parseName() }
        let vars = parseVariableDefinitions()
        let directives = parseDirectives(const: false)
        let set: GQLSelectionSet
        if tok.kind == .braceL {
            set = parseSelectionSet()
        } else {
            unexpected("\"{\"")
            set = GQLSelectionSet(selections: [], span: GQLSpan(prevEnd, prevEnd))
        }
        return .operation(GQLOperation(operation: type, name: name, variableDefinitions: vars, directives: directives,
                                       selectionSet: set, span: GQLSpan(start, prevEnd), isShorthand: false))
    }

    private mutating func parseVariableDefinitions() -> [GQLVariableDefinition] {
        guard skip(.parenL) else { return [] }
        var defs: [GQLVariableDefinition] = []
        while tok.kind != .parenR && tok.kind != .eof && tok.kind != .braceL {
            let start = tok.span.start
            guard expect(.dollar, "\"$\"") else {
                _ = advance()
                continue
            }
            guard let name = parseName() else { continue }
            var typeNode = GQLTypeNode(type: .named(""), span: GQLSpan(prevEnd, prevEnd), nameSpan: GQLSpan(prevEnd, prevEnd))
            if expect(.colon, "\":\""), let t = parseTypeRef() { typeNode = t }
            var defaultValue: GQLValue?
            if skip(.equals) { defaultValue = parseValue(const: true) }
            let directives = parseDirectives(const: true)
            defs.append(GQLVariableDefinition(variable: name, type: typeNode, defaultValue: defaultValue,
                                              directives: directives, span: GQLSpan(start, prevEnd)))
        }
        if defs.isEmpty, tok.kind == .parenR { error("Expected \"$\", found \")\"") }
        expect(.parenR, "\")\"")
        return defs
    }

    mutating func parseTypeRef() -> GQLTypeNode? {
        let start = tok.span.start
        var inner: GQLTypeRef
        var nameSpan: GQLSpan
        if skip(.bracketL) {
            guard let item = parseTypeRef() else { return nil }
            expect(.bracketR, "\"]\"")
            inner = .list(item.type)
            nameSpan = item.nameSpan
        } else {
            guard let name = parseName() else { return nil }
            inner = .named(name.value)
            nameSpan = name.span
        }
        if skip(.bang) { inner = .nonNull(inner) }
        return GQLTypeNode(type: inner, span: GQLSpan(start, prevEnd), nameSpan: nameSpan)
    }

    private mutating func parseSelectionSet() -> GQLSelectionSet {
        let start = tok.span.start
        _ = expect(.braceL, "\"{\"")
        var selections: [GQLSelection] = []
        while tok.kind != .braceR && tok.kind != .eof {
            if tok.kind == .name, ["query", "mutation", "subscription", "fragment"].contains(tok.value), lineStarts.contains(tok.span.start),
               [.name, .braceL, .parenL].contains(peek(1).kind) {
                break
            }
            let before = i
            if let s = parseSelection() { selections.append(s) }
            if i == before {
                unexpected("Name")
                // A definition keyword at the start of a line means the brace was never closed.
                if tok.kind == .name, ["query", "mutation", "subscription", "fragment"].contains(tok.value) { break }
                _ = advance()
            }
        }
        if selections.isEmpty, tok.kind == .braceR { error("Expected Name, found \"}\"") }
        if tok.kind == .braceR {
            _ = advance()
        } else {
            error("Expected \"}\", found \(Self.describe(tok))", at: GQLSpan(start, start + 1))
        }
        return GQLSelectionSet(selections: selections, span: GQLSpan(start, prevEnd))
    }

    private mutating func parseSelection() -> GQLSelection? {
        if tok.kind == .spread {
            let start = advance().span.start
            if tok.kind == .name, tok.value != "on" {
                let name = parseName()!
                let dirs = parseDirectives(const: false)
                return .fragmentSpread(GQLFragmentSpread(name: name, directives: dirs, span: GQLSpan(start, prevEnd)))
            }
            var cond: GQLName?
            if isKeyword("on") {
                _ = advance()
                cond = parseName("Name")
            }
            let dirs = parseDirectives(const: false)
            let set: GQLSelectionSet
            if tok.kind == .braceL {
                set = parseSelectionSet()
            } else {
                unexpected("\"{\"")
                set = GQLSelectionSet(selections: [], span: GQLSpan(prevEnd, prevEnd))
            }
            return .inlineFragment(GQLInlineFragment(typeCondition: cond, directives: dirs, selectionSet: set, span: GQLSpan(start, prevEnd)))
        }
        guard tok.kind == .name || tok.kind == .template else { return nil }
        let start = tok.span.start
        var name = parseName()!
        var alias: GQLName?
        if skip(.colon) {
            alias = name
            guard let n = parseName() else {
                return .field(GQLField(alias: alias, name: GQLName("", span: GQLSpan(prevEnd, prevEnd)), arguments: [],
                                       directives: [], selectionSet: nil, span: GQLSpan(start, prevEnd)))
            }
            name = n
        }
        var argsSpan: GQLSpan?
        let argsStart = tok.span.start
        let args = parseArguments(const: false)
        if tok.span.start != argsStart || !args.isEmpty { argsSpan = GQLSpan(argsStart, prevEnd) }
        let dirs = parseDirectives(const: false)
        var set: GQLSelectionSet?
        if tok.kind == .braceL { set = parseSelectionSet() }
        return .field(GQLField(alias: alias, name: name, arguments: args, directives: dirs, selectionSet: set,
                               span: GQLSpan(start, prevEnd), argumentsSpan: argsSpan))
    }

    private mutating func parseArguments(const: Bool) -> [GQLArgument] {
        guard skip(.parenL) else { return [] }
        var args: [GQLArgument] = []
        while tok.kind != .parenR && tok.kind != .eof {
            let start = tok.span.start
            guard let name = parseName() else {
                // Recover: skip to `)` or something that looks like the next argument.
                if tok.kind == .braceL || tok.kind == .braceR { break }
                _ = advance()
                continue
            }
            guard expect(.colon, "\":\"") else {
                args.append(GQLArgument(name: name, value: GQLValue(.null, span: GQLSpan(prevEnd, prevEnd)), span: GQLSpan(start, prevEnd)))
                if tok.kind == .braceL || tok.kind == .braceR { break }
                continue
            }
            let value = parseValue(const: const) ?? GQLValue(.null, span: GQLSpan(prevEnd, prevEnd))
            args.append(GQLArgument(name: name, value: value, span: GQLSpan(start, prevEnd)))
            if tok.kind == .braceL || tok.kind == .braceR { break }
        }
        if args.isEmpty, tok.kind == .parenR { error("Expected Name, found \")\"") }
        expect(.parenR, "\")\"")
        return args
    }

    private mutating func parseDirectives(const: Bool) -> [GQLDirective] {
        var out: [GQLDirective] = []
        while tok.kind == .at {
            let start = advance().span.start
            guard let name = parseName() else { break }
            let args = parseArguments(const: const)
            out.append(GQLDirective(name: name, arguments: args, span: GQLSpan(start, prevEnd)))
        }
        return out
    }

    private mutating func parseValue(const: Bool) -> GQLValue? {
        let t = tok
        switch t.kind {
        case .bracketL:
            _ = advance()
            var items: [GQLValue] = []
            while tok.kind != .bracketR && tok.kind != .eof {
                guard let v = parseValue(const: const) else { break }
                items.append(v)
            }
            expect(.bracketR, "\"]\"")
            return GQLValue(.list(items), span: GQLSpan(t.span.start, prevEnd))
        case .braceL:
            _ = advance()
            var fields: [GQLObjectField] = []
            while tok.kind != .braceR && tok.kind != .eof {
                guard let name = parseName() else { break }
                guard expect(.colon, "\":\"") else { break }
                guard let v = parseValue(const: const) else { break }
                fields.append(GQLObjectField(name: name, value: v))
            }
            expect(.braceR, "\"}\"")
            return GQLValue(.object(fields), span: GQLSpan(t.span.start, prevEnd))
        case .int:
            _ = advance()
            return GQLValue(.int(t.value), span: t.span)
        case .float:
            _ = advance()
            return GQLValue(.float(t.value), span: t.span)
        case .string, .blockString:
            _ = advance()
            return GQLValue(.string(t.value, block: t.kind == .blockString), span: t.span)
        case .template:
            _ = advance()
            return GQLValue(.template(t.value), span: t.span)
        case .name:
            _ = advance()
            switch t.value {
            case "true": return GQLValue(.boolean(true), span: t.span)
            case "false": return GQLValue(.boolean(false), span: t.span)
            case "null": return GQLValue(.null, span: t.span)
            default: return GQLValue(.enumValue(t.value), span: t.span)
            }
        case .dollar:
            let start = advance().span.start
            if const { error("Unexpected variable in a constant value", at: GQLSpan(start, tok.span.end)) }
            guard let name = parseName() else { return GQLValue(.variable(""), span: GQLSpan(start, prevEnd)) }
            return GQLValue(.variable(name.value), span: GQLSpan(start, prevEnd))
        default:
            unexpected("a value")
            return nil
        }
    }

    private mutating func parseFragment() -> GQLDefinition {
        let start = advance().span.start
        let name = parseName() ?? GQLName("", span: GQLSpan(prevEnd, prevEnd))
        if name.value == "on" { error("Unexpected Name \"on\"", at: name.span) }
        var cond = GQLName("", span: GQLSpan(prevEnd, prevEnd))
        if expectKeyword("on"), let c = parseName() { cond = c }
        let dirs = parseDirectives(const: false)
        let set: GQLSelectionSet
        if tok.kind == .braceL {
            set = parseSelectionSet()
        } else {
            unexpected("\"{\"")
            set = GQLSelectionSet(selections: [], span: GQLSpan(prevEnd, prevEnd))
        }
        return .fragment(GQLFragment(name: name, typeCondition: cond, directives: dirs, selectionSet: set, span: GQLSpan(start, prevEnd)))
    }

    // MARK: Type system

    private mutating func parseDescription() -> String? {
        if tok.kind == .string || tok.kind == .blockString { return advance().value }
        return nil
    }

    private mutating func parseTypeSystemDefinition() -> GQLDefinition? {
        let start = tok.span.start
        let description = parseDescription()
        guard tok.kind == .name else { unexpected("a definition"); return nil }
        switch tok.value {
        case "schema":
            _ = advance()
            return .schema(parseSchemaBody(start: start, description: description, isExtension: false))
        case "directive":
            return .directive(parseDirectiveDefinition(start: start, description: description))
        default:
            return parseTypeDefinition(start: start, description: description, isExtension: false)
        }
    }

    private mutating func parseExtension() -> GQLDefinition? {
        let start = advance().span.start // extend
        guard tok.kind == .name else { unexpected("a type system definition"); return nil }
        if tok.value == "schema" {
            _ = advance()
            return .schema(parseSchemaBody(start: start, description: nil, isExtension: true))
        }
        return parseTypeDefinition(start: start, description: nil, isExtension: true)
    }

    private mutating func parseSchemaBody(start: Int, description: String?, isExtension: Bool) -> GQLSchemaDefinition {
        let dirs = parseDirectives(const: true)
        var ops: [GQLOperationTypeDefinition] = []
        if skip(.braceL) {
            while tok.kind != .braceR && tok.kind != .eof {
                guard let opName = parseName(), let op = GQLOperationType(rawValue: opName.value) else {
                    error("Expected query, mutation or subscription")
                    _ = advance()
                    continue
                }
                expect(.colon, "\":\"")
                if let type = parseName() { ops.append(GQLOperationTypeDefinition(operation: op, type: type)) }
            }
            expect(.braceR, "\"}\"")
        }
        return GQLSchemaDefinition(isExtension: isExtension, description: description, directives: dirs,
                                   operationTypes: ops, span: GQLSpan(start, prevEnd))
    }

    private mutating func parseTypeDefinition(start: Int, description: String?, isExtension: Bool) -> GQLDefinition? {
        let keyword = advance().value
        let kind: GQLTypeKind
        switch keyword {
        case "scalar": kind = .scalar
        case "type": kind = .object
        case "interface": kind = .interface
        case "union": kind = .union
        case "enum": kind = .enumType
        case "input": kind = .inputObject
        default:
            error("Unexpected Name \"\(keyword)\"", at: tokens[i - 1].span)
            return nil
        }
        let name = parseName() ?? GQLName("", span: GQLSpan(prevEnd, prevEnd))
        var interfaces: [GQLName] = []
        if (kind == .object || kind == .interface), isKeyword("implements") {
            _ = advance()
            _ = skip(.amp)
            while let n = (tok.kind == .name ? parseName() : nil) {
                interfaces.append(n)
                if !skip(.amp) { break }
            }
        }
        let dirs = parseDirectives(const: true)
        var fields: [GQLFieldDefinition] = []
        var members: [GQLName] = []
        var values: [GQLEnumValueDefinition] = []
        var inputs: [GQLInputValueDefinition] = []
        switch kind {
        case .object, .interface:
            if skip(.braceL) {
                while tok.kind != .braceR && tok.kind != .eof {
                    let before = i
                    if let f = parseFieldDefinition() { fields.append(f) }
                    if i == before { unexpected("Name"); _ = advance() }
                }
                expect(.braceR, "\"}\"")
            }
        case .union:
            if skip(.equals) {
                _ = skip(.pipe)
                while let n = (tok.kind == .name ? parseName() : nil) {
                    members.append(n)
                    if !skip(.pipe) { break }
                }
            }
        case .enumType:
            if skip(.braceL) {
                while tok.kind != .braceR && tok.kind != .eof {
                    let vStart = tok.span.start
                    let desc = parseDescription()
                    guard let n = parseName() else { _ = advance(); continue }
                    if ["true", "false", "null"].contains(n.value) { error("Enum values cannot be named \"\(n.value)\"", at: n.span) }
                    let d = parseDirectives(const: true)
                    values.append(GQLEnumValueDefinition(description: desc, name: n, directives: d, span: GQLSpan(vStart, prevEnd)))
                }
                expect(.braceR, "\"}\"")
            }
        case .inputObject:
            if skip(.braceL) {
                while tok.kind != .braceR && tok.kind != .eof {
                    let before = i
                    if let v = parseInputValueDefinition() { inputs.append(v) }
                    if i == before { unexpected("Name"); _ = advance() }
                }
                expect(.braceR, "\"}\"")
            }
        case .scalar:
            break
        }
        return .type(GQLTypeDefinition(kind: kind, isExtension: isExtension, description: description, name: name,
                                       interfaces: interfaces, directives: dirs, fields: fields, unionMembers: members,
                                       enumValues: values, inputFields: inputs, span: GQLSpan(start, prevEnd)))
    }

    private mutating func parseFieldDefinition() -> GQLFieldDefinition? {
        let start = tok.span.start
        let desc = parseDescription()
        guard let name = parseName() else { return nil }
        var args: [GQLInputValueDefinition] = []
        if skip(.parenL) {
            while tok.kind != .parenR && tok.kind != .eof {
                let before = i
                if let a = parseInputValueDefinition() { args.append(a) }
                if i == before { _ = advance() }
            }
            expect(.parenR, "\")\"")
        }
        expect(.colon, "\":\"")
        let type = parseTypeRef() ?? GQLTypeNode(type: .named(""), span: GQLSpan(prevEnd, prevEnd), nameSpan: GQLSpan(prevEnd, prevEnd))
        let dirs = parseDirectives(const: true)
        return GQLFieldDefinition(description: desc, name: name, arguments: args, type: type, directives: dirs, span: GQLSpan(start, prevEnd))
    }

    private mutating func parseInputValueDefinition() -> GQLInputValueDefinition? {
        let start = tok.span.start
        let desc = parseDescription()
        guard let name = parseName() else { return nil }
        expect(.colon, "\":\"")
        let type = parseTypeRef() ?? GQLTypeNode(type: .named(""), span: GQLSpan(prevEnd, prevEnd), nameSpan: GQLSpan(prevEnd, prevEnd))
        var def: GQLValue?
        if skip(.equals) { def = parseValue(const: true) }
        let dirs = parseDirectives(const: true)
        return GQLInputValueDefinition(description: desc, name: name, type: type, defaultValue: def, directives: dirs, span: GQLSpan(start, prevEnd))
    }

    private mutating func parseDirectiveDefinition(start: Int, description: String?) -> GQLDirectiveDefinition {
        _ = advance() // directive
        expect(.at, "\"@\"")
        let name = parseName() ?? GQLName("", span: GQLSpan(prevEnd, prevEnd))
        var args: [GQLInputValueDefinition] = []
        if skip(.parenL) {
            while tok.kind != .parenR && tok.kind != .eof {
                let before = i
                if let a = parseInputValueDefinition() { args.append(a) }
                if i == before { _ = advance() }
            }
            expect(.parenR, "\")\"")
        }
        var repeatable = false
        if isKeyword("repeatable") { _ = advance(); repeatable = true }
        var locations: [GQLName] = []
        if expectKeyword("on") {
            _ = skip(.pipe)
            while let n = (tok.kind == .name ? parseName() : nil) {
                if !GQLDirectiveLocation.all.contains(n.value) { error("Unexpected Name \"\(n.value)\"", at: n.span) }
                locations.append(n)
                if !skip(.pipe) { break }
            }
        }
        return GQLDirectiveDefinition(description: description, name: name, arguments: args, isRepeatable: repeatable,
                                      locations: locations, span: GQLSpan(start, prevEnd))
    }
}

public enum GQLDirectiveLocation {
    public static let executable: [String] = [
        "QUERY", "MUTATION", "SUBSCRIPTION", "FIELD", "FRAGMENT_DEFINITION", "FRAGMENT_SPREAD",
        "INLINE_FRAGMENT", "VARIABLE_DEFINITION",
    ]
    public static let typeSystem: [String] = [
        "SCHEMA", "SCALAR", "OBJECT", "FIELD_DEFINITION", "ARGUMENT_DEFINITION", "INTERFACE", "UNION",
        "ENUM", "ENUM_VALUE", "INPUT_OBJECT", "INPUT_FIELD_DEFINITION",
    ]
    public static let all: Set<String> = Set(executable + typeSystem)
}
