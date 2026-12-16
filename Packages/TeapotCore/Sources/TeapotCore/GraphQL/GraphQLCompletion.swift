import Foundation

public struct GQLCompletionItem: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable {
        case field, argument, enumValue, inputField, variable, fragment, directive, type, keyword, value
    }

    public var label: String
    public var kind: Kind
    /// Type or signature shown next to the label (`[Tea!]!`, `(by: TeaLookup!)`).
    public var detail: String?
    public var documentation: String?
    public var isDeprecated = false
    public var deprecationReason: String?
    /// Text inserted (defaults to the label).
    public var insertText: String

    public var id: String { "\(kind.rawValue):\(label)" }

    public init(_ label: String, kind: Kind, detail: String? = nil, documentation: String? = nil, isDeprecated: Bool = false,
                deprecationReason: String? = nil, insertText: String? = nil) {
        self.label = label
        self.kind = kind
        self.detail = detail
        self.documentation = documentation
        self.isDeprecated = isDeprecated
        self.deprecationReason = deprecationReason
        self.insertText = insertText ?? label
    }
}

public struct GQLCompletionResult: Hashable, Sendable {
    public var items: [GQLCompletionItem]
    /// Range (UTF-16, in the document) replaced by the chosen item: the partially typed word.
    public var replaceRange: GQLSpan
    /// What is being completed (for tests / UI hints).
    public var context: String
}

/// Schema-aware completion for GraphQL documents. It scans the tokens before the caret with a
/// small state machine (selection sets, arguments, input objects, lists, variable definitions,
/// directives, fragments), so it works on incomplete documents while typing.
public enum GQLCompletion {
    private enum Expect: Equatable {
        // document
        case definition, operationName, fragmentName, fragmentOn, fragmentType, afterHeader
        // variable definitions
        case varDollar, varName, varColon, varType, varAfterType, varDefault
        // selection set
        case field, afterField, aliasTarget, afterSpread, spreadType, afterInline
        // arguments / input objects
        case argName, argColon, value, afterValue
        // directive name after `@`
        case directiveName
    }

    private enum FrameKind {
        case document
        case varDefs
        case selection(type: String?)
        case arguments(defs: [GQLSchemaInputValue])
        case object(type: String?)
        case list(item: GQLTypeRef?)
    }

    private struct Frame {
        var kind: FrameKind
        var expect: Expect
        var used: [String] = []
        var currentField: GQLSchemaField?
        var currentArg: GQLSchemaInputValue?
        /// Value type expected at `.value`.
        var valueType: GQLTypeRef?
        var directiveLocation = "FIELD"
    }

    /// Suggestions at `offset` (UTF-16) of `text`.
    public static func complete(_ text: String, offset: Int, schema: GQLSchema) -> GQLCompletionResult {
        let units = Array(text.utf16)
        let caret = min(max(0, offset), units.count)
        let (allTokens, _) = GQLLexer.tokenize(String(decoding: units[0..<caret], as: UTF16.self))
        var tokens = allTokens.filter { $0.kind != .comment && $0.kind != .eof }
        if let last = allTokens.last(where: { $0.kind == .comment }), last.span.end >= caret, last.span.start < caret {
            return GQLCompletionResult(items: [], replaceRange: GQLSpan(caret, caret), context: "comment")
        }
        // The partially typed word (or `$` / `@` prefix) is replaced.
        var replace = GQLSpan(caret, caret)
        var prefix = ""
        if let last = tokens.last, last.span.end == caret, last.kind == .name {
            replace = last.span
            prefix = last.value
            tokens.removeLast()
        }
        var dollarPrefix = false
        if let last = tokens.last, last.kind == .dollar, last.span.end == replace.start {
            dollarPrefix = true
            tokens.removeLast()
        }
        var atPrefix = false
        if let last = tokens.last, last.kind == .at, last.span.end == replace.start { atPrefix = true }

        let stack = scan(tokens, schema: schema)
        let variables = variableDefinitions(in: tokens)
        var items: [GQLCompletionItem] = []
        var context = ""
        let frame = stack.last!

        func addFields(_ typeName: String?) {
            guard let typeName, let t = schema[typeName] else { return }
            for f in t.fields {
                let args = f.arguments.isEmpty ? "" : "(" + f.arguments.map { "\($0.name): \($0.type)" }.joined(separator: ", ") + ")"
                items.append(GQLCompletionItem(f.name, kind: .field, detail: args + ": \(f.type)", documentation: f.description,
                                               isDeprecated: f.isDeprecated, deprecationReason: f.deprecationReason))
            }
            items.append(GQLCompletionItem("__typename", kind: .field, detail: ": String!", documentation: "The name of the object type at runtime."))
            if typeName == schema.queryType {
                items.append(GQLCompletionItem("__schema", kind: .field, detail: ": __Schema!", documentation: "Introspection: the whole schema."))
                items.append(GQLCompletionItem("__type", kind: .field, detail: "(name: String!): __Type", documentation: "Introspection: one type."))
            }
        }

        func addValues(_ type: GQLTypeRef?) {
            guard let type else { return }
            let nullable = type.nullable
            if let item = nullable.itemType {
                addValues(item)
                return
            }
            if let t = schema[nullable.namedType] {
                switch t.kind {
                case .enumType:
                    for v in t.enumValues {
                        items.append(GQLCompletionItem(v.name, kind: .enumValue, detail: t.name, documentation: v.description,
                                                       isDeprecated: v.isDeprecated, deprecationReason: v.deprecationReason))
                    }
                case .inputObject:
                    items.append(GQLCompletionItem("{ }", kind: .value, detail: t.name, documentation: t.description, insertText: "{ }"))
                case .scalar where t.name == "Boolean":
                    items.append(GQLCompletionItem("true", kind: .value, detail: "Boolean"))
                    items.append(GQLCompletionItem("false", kind: .value, detail: "Boolean"))
                default: break
                }
            }
            if !type.isNonNull { items.append(GQLCompletionItem("null", kind: .value, detail: type.description)) }
            // Variables whose type fits this position.
            for (name, vt) in variables where vt.namedType == type.namedType {
                items.append(GQLCompletionItem("$" + name, kind: .variable, detail: vt.description, insertText: dollarPrefix ? name : "$" + name))
            }
        }

        if dollarPrefix {
            context = "variable"
            let expected = frame.expect == .value ? frame.valueType : nil
            for (name, vt) in variables where expected == nil || vt.namedType == expected?.namedType {
                items.append(GQLCompletionItem(name, kind: .variable, detail: vt.description))
            }
            return finish(items, prefix: prefix, replace: replace, context: context)
        }
        if atPrefix {
            context = "directive"
            for name in schema.directiveOrder {
                guard let d = schema.directives[name], d.locations.contains(frame.directiveLocation) else { continue }
                let args = d.arguments.isEmpty ? "" : "(" + d.arguments.map { "\($0.name): \($0.type)" }.joined(separator: ", ") + ")"
                items.append(GQLCompletionItem(d.name, kind: .directive, detail: args, documentation: d.description))
            }
            return finish(items, prefix: prefix, replace: replace, context: context)
        }

        switch (frame.kind, frame.expect) {
        case (.document, .definition):
            context = "definition"
            for k in ["query", "mutation", "subscription", "fragment"] { items.append(GQLCompletionItem(k, kind: .keyword)) }
        case (.document, .fragmentOn):
            context = "keyword"
            items.append(GQLCompletionItem("on", kind: .keyword))
        case (.document, .fragmentType):
            context = "type"
            for t in schema.userTypes where t.kind.isComposite {
                items.append(GQLCompletionItem(t.name, kind: .type, detail: t.kind.keyword, documentation: t.description))
            }
        case (.varDefs, .varType):
            context = "input type"
            for name in schema.typeOrder {
                guard let t = schema[name], t.kind.isInput, !name.hasPrefix("__") else { continue }
                items.append(GQLCompletionItem(t.name, kind: .type, detail: t.kind.keyword, documentation: t.description))
            }
        case (.selection(let type), .field), (.selection(let type), .afterField):
            context = "field"
            addFields(type)
            if frame.expect == .field || frame.expect == .afterField {
                items.append(GQLCompletionItem("...", kind: .keyword, detail: "fragment spread / inline fragment"))
            }
        case (.selection(let type), .aliasTarget):
            context = "field"
            addFields(type)
        case (.selection(let type), .afterSpread):
            context = "fragment"
            items.append(GQLCompletionItem("on", kind: .keyword, detail: "inline fragment"))
            for f in fragmentDefinitions(text) where type == nil || schema.typesOverlap(type!, f.type) {
                items.append(GQLCompletionItem(f.name, kind: .fragment, detail: "on \(f.type)"))
            }
        case (.selection(let type), .spreadType):
            context = "type"
            let candidates: [String] = type.map { t in [t] + schema.possibleTypes(of: t) + (schema.implementations[t] ?? []) }
                ?? schema.userTypes.filter { $0.kind.isComposite }.map(\.name)
            var seen = Set<String>()
            for n in candidates where seen.insert(n).inserted {
                items.append(GQLCompletionItem(n, kind: .type, detail: schema[n]?.kind.keyword, documentation: schema[n]?.description))
            }
        case (.arguments(let defs), .argName):
            context = "argument"
            for a in defs where !frame.used.contains(a.name) {
                items.append(GQLCompletionItem(a.name, kind: .argument, detail: a.type.description + (a.defaultValue.map { " = \($0)" } ?? ""),
                                               documentation: a.description, isDeprecated: a.isDeprecated, deprecationReason: a.deprecationReason,
                                               insertText: a.name + ": "))
            }
        case (.object(let type), .argName):
            context = "input field"
            if let type, let t = schema[type] {
                for f in t.inputFields where !frame.used.contains(f.name) {
                    items.append(GQLCompletionItem(f.name, kind: .inputField, detail: f.type.description + (f.defaultValue.map { " = \($0)" } ?? ""),
                                                   documentation: f.description, isDeprecated: f.isDeprecated, deprecationReason: f.deprecationReason,
                                                   insertText: f.name + ": "))
                }
            }
        case (_, .value):
            context = "value"
            addValues(frame.valueType)
        case (.list(let item), _):
            context = "value"
            addValues(item)
        default:
            context = "none"
        }
        return finish(items, prefix: prefix, replace: replace, context: context)
    }

    private static func finish(_ items: [GQLCompletionItem], prefix: String, replace: GQLSpan, context: String) -> GQLCompletionResult {
        var seen = Set<String>()
        let unique = items.filter { seen.insert($0.id).inserted }
        // Deprecated items go last (stable).
        let ordered = unique.filter { !$0.isDeprecated } + unique.filter(\.isDeprecated)
        let filtered = prefix.isEmpty ? ordered : rank(ordered, prefix: prefix)
        return GQLCompletionResult(items: filtered, replaceRange: replace, context: context)
    }

    /// Prefix matches first, then case-insensitive substring and subsequence matches; deprecated last.
    static func rank(_ items: [GQLCompletionItem], prefix: String) -> [GQLCompletionItem] {
        let p = prefix.lowercased()
        func score(_ label: String) -> Int? {
            let l = label.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "$"))
            if l.hasPrefix(p) { return 0 }
            if l.contains(p) { return 1 }
            var it = l.makeIterator()
            for c in p { var found = false; while let x = it.next() { if x == c { found = true; break } }; if !found { return nil } }
            return 2
        }
        return items.compactMap { i in score(i.label).map { (i, $0) } }
            .sorted { a, b in
                if a.0.isDeprecated != b.0.isDeprecated { return !a.0.isDeprecated }
                return a.1 < b.1
            }
            .map(\.0)
    }

    // MARK: Scanner

    private static func scan(_ tokens: [GQLToken], schema: GQLSchema) -> [Frame] {
        var stack = [Frame(kind: .document, expect: .definition)]
        var opType: GQLOperationType = .query
        var pendingSelectionType: String?
        var pendingLocation = "QUERY"
        var i = 0

        func top() -> Frame { stack[stack.count - 1] }
        func setExpect(_ e: Expect) { stack[stack.count - 1].expect = e }

        /// A value finished: the enclosing argument/object/list frame continues.
        func valueDone() {
            switch top().kind {
            case .arguments, .object: setExpect(.argName)
            case .varDefs: setExpect(.varAfterType)
            default: break
            }
        }

        func fieldType(_ f: GQLSchemaField?) -> String? {
            guard let n = f?.type.namedType, schema[n]?.kind.isComposite == true else { return nil }
            return n
        }

        while i < tokens.count {
            let t = tokens[i]
            i += 1
            let frame = top()
            // Directives: `@name(args)` anywhere; the name is consumed here.
            if t.kind == .at {
                if i < tokens.count, tokens[i].kind == .name {
                    let name = tokens[i].value
                    i += 1
                    if i < tokens.count, tokens[i].kind == .parenL {
                        i += 1
                        stack.append(Frame(kind: .arguments(defs: schema.directives[name]?.arguments ?? []), expect: .argName))
                    }
                } else {
                    // `@` at the end: remember the location for directive suggestions.
                    var f = top()
                    switch (f.kind, f.expect) {
                    case (.document, _): f.directiveLocation = pendingLocation
                    case (.varDefs, _): f.directiveLocation = "VARIABLE_DEFINITION"
                    case (.selection, .afterInline): f.directiveLocation = "INLINE_FRAGMENT"
                    case (.selection, .afterSpread): f.directiveLocation = "FRAGMENT_SPREAD"
                    default: f.directiveLocation = "FIELD"
                    }
                    stack[stack.count - 1] = f
                }
                continue
            }
            switch frame.kind {
            case .document:
                switch (frame.expect, t.kind) {
                case (.definition, .braceL):
                    opType = .query
                    stack.append(Frame(kind: .selection(type: schema.queryType), expect: .field))
                case (.definition, .name) where ["query", "mutation", "subscription"].contains(t.value):
                    opType = GQLOperationType(rawValue: t.value) ?? .query
                    pendingSelectionType = schema.rootType(opType)?.name
                    pendingLocation = t.value.uppercased()
                    setExpect(.operationName)
                case (.definition, .name) where t.value == "fragment":
                    pendingLocation = "FRAGMENT_DEFINITION"
                    setExpect(.fragmentName)
                case (.operationName, .name), (.afterHeader, .name):
                    setExpect(.afterHeader)
                case (.operationName, .parenL), (.afterHeader, .parenL):
                    stack.append(Frame(kind: .varDefs, expect: .varDollar))
                case (.operationName, .braceL), (.afterHeader, .braceL):
                    stack.append(Frame(kind: .selection(type: pendingSelectionType), expect: .field))
                case (.fragmentName, .name):
                    setExpect(.fragmentOn)
                case (.fragmentOn, .name) where t.value == "on":
                    setExpect(.fragmentType)
                case (.fragmentType, .name):
                    pendingSelectionType = schema[t.value]?.kind.isComposite == true ? t.value : nil
                    setExpect(.afterHeader)
                case (_, .braceR):
                    setExpect(.definition)
                default:
                    break
                }
            case .varDefs:
                switch (frame.expect, t.kind) {
                case (_, .parenR):
                    stack.removeLast()
                    setExpect(.afterHeader)
                case (.varDollar, .dollar), (.varAfterType, .dollar):
                    setExpect(.varName)
                case (.varName, .name):
                    setExpect(.varColon)
                case (.varColon, .colon):
                    setExpect(.varType)
                case (.varType, .bracketL), (.varType, .bang), (.varType, .bracketR):
                    break
                case (.varType, .name), (.varAfterType, .bang), (.varAfterType, .bracketR):
                    setExpect(.varAfterType)
                case (.varAfterType, .equals):
                    var f = top()
                    f.expect = .value
                    f.valueType = nil
                    stack[stack.count - 1] = f
                case (.value, _):
                    if t.kind == .braceL {
                        stack.append(Frame(kind: .object(type: nil), expect: .argName))
                    } else if t.kind == .bracketL {
                        stack.append(Frame(kind: .list(item: nil), expect: .value))
                    } else {
                        setExpect(.varAfterType)
                    }
                default: break
                }
            case .selection(let type):
                switch (frame.expect, t.kind) {
                case (_, .braceR):
                    stack.removeLast()
                    if case .selection = top().kind { setExpect(.field) } else { setExpect(.definition) }
                case (.field, .name), (.afterField, .name):
                    var f = top()
                    f.currentField = type.flatMap { schema.field(t.value, on: $0) }
                    f.expect = .afterField
                    stack[stack.count - 1] = f
                case (.afterField, .colon):
                    setExpect(.aliasTarget)
                case (.aliasTarget, .name):
                    var f = top()
                    f.currentField = type.flatMap { schema.field(t.value, on: $0) }
                    f.expect = .afterField
                    stack[stack.count - 1] = f
                case (.afterField, .parenL):
                    stack.append(Frame(kind: .arguments(defs: frame.currentField?.arguments ?? []), expect: .argName))
                case (.afterField, .braceL):
                    stack.append(Frame(kind: .selection(type: fieldType(frame.currentField)), expect: .field))
                case (_, .spread):
                    setExpect(.afterSpread)
                case (.afterSpread, .name) where t.value == "on":
                    setExpect(.spreadType)
                case (.afterSpread, .name):
                    setExpect(.field) // fragment spread done
                case (.spreadType, .name):
                    var f = top()
                    f.expect = .afterInline
                    f.currentField = nil
                    f.valueType = .named(t.value)
                    stack[stack.count - 1] = f
                case (.afterSpread, .braceL):
                    stack.append(Frame(kind: .selection(type: type), expect: .field))
                case (.afterInline, .braceL):
                    let cond = frame.valueType?.namedType
                    stack.append(Frame(kind: .selection(type: cond.flatMap { schema[$0]?.kind.isComposite == true ? $0 : nil }), expect: .field))
                default:
                    break
                }
            case .arguments, .object:
                switch (frame.expect, t.kind) {
                case (_, .parenR) where { if case .arguments = frame.kind { true } else { false } }():
                    stack.removeLast()
                    if case .selection = top().kind { setExpect(.afterField) }
                case (_, .braceR) where { if case .object = frame.kind { true } else { false } }():
                    stack.removeLast()
                    valueDone()
                case (.argName, .name):
                    var f = top()
                    let def: GQLSchemaInputValue? = switch f.kind {
                    case .arguments(let defs): defs.first { $0.name == t.value }
                    case .object(let type): type.flatMap { schema[$0]?.inputField(t.value) }
                    default: nil
                    }
                    f.currentArg = def
                    f.used.append(t.value)
                    f.expect = .argColon
                    stack[stack.count - 1] = f
                case (.argColon, .colon):
                    var f = top()
                    f.expect = .value
                    f.valueType = f.currentArg?.type
                    stack[stack.count - 1] = f
                case (.value, .braceL):
                    let named = frame.valueType?.nullable.itemType == nil ? frame.valueType?.namedType : nil
                    stack.append(Frame(kind: .object(type: named.flatMap { schema[$0]?.kind == .inputObject ? $0 : nil }), expect: .argName))
                case (.value, .bracketL):
                    stack.append(Frame(kind: .list(item: frame.valueType?.nullable.itemType), expect: .value, valueType: frame.valueType?.nullable.itemType))
                case (.value, .dollar):
                    if i < tokens.count, tokens[i].kind == .name { i += 1 }
                    valueDone()
                case (.value, _):
                    valueDone()
                default:
                    break
                }
            case .list(let item):
                switch t.kind {
                case .bracketR:
                    stack.removeLast()
                    valueDone()
                case .braceL:
                    stack.append(Frame(kind: .object(type: item.flatMap { schema[$0.namedType]?.kind == .inputObject ? $0.namedType : nil }), expect: .argName))
                case .bracketL:
                    stack.append(Frame(kind: .list(item: item?.nullable.itemType), expect: .value, valueType: item?.nullable.itemType))
                case .dollar:
                    if i < tokens.count, tokens[i].kind == .name { i += 1 }
                default:
                    break
                }
            }
        }
        // Inside a list the expected value type is the item type.
        if case .list(let item) = stack[stack.count - 1].kind {
            stack[stack.count - 1].expect = .value
            stack[stack.count - 1].valueType = item
        }
        return stack
    }

    /// Variables defined by the operation the caret is in (`$id: ID!`).
    static func variableDefinitions(in tokens: [GQLToken]) -> [(String, GQLTypeRef)] {
        // Find the start of the current definition (last top-level keyword).
        var depth = 0
        var start = 0
        for (i, t) in tokens.enumerated() {
            if t.kind == .braceL { depth += 1 } else if t.kind == .braceR { depth -= 1 }
            if depth == 0, t.kind == .name, ["query", "mutation", "subscription", "fragment"].contains(t.value) { start = i }
        }
        var out: [(String, GQLTypeRef)] = []
        var i = start
        guard let open = tokens[start...].firstIndex(where: { $0.kind == .parenL || $0.kind == .braceL }), tokens[open].kind == .parenL else { return [] }
        i = open + 1
        let typeText = tokens.map { $0 }
        while i < typeText.count, typeText[i].kind != .parenR {
            if typeText[i].kind == .dollar, i + 2 < typeText.count, typeText[i + 1].kind == .name, typeText[i + 2].kind == .colon {
                let name = typeText[i + 1].value
                var j = i + 3
                var text = ""
                while j < typeText.count, [.name, .bracketL, .bracketR, .bang].contains(typeText[j].kind) {
                    text += typeText[j].value
                    j += 1
                }
                if let ref = parseTypeRef(text) { out.append((name, ref)) }
                i = j
            } else {
                i += 1
            }
        }
        return out
    }

    static func parseTypeRef(_ text: String) -> GQLTypeRef? {
        let parsed = GQLParser.parse("query($v: \(text)) { a }")
        return parsed.document.operations.first?.variableDefinitions.first?.type.type
    }

    /// `fragment Name on Type` definitions anywhere in the document.
    static func fragmentDefinitions(_ text: String) -> [(name: String, type: String)] {
        let (tokens, _) = GQLLexer.tokenize(text)
        var out: [(String, String)] = []
        let t = tokens.filter { $0.kind != .comment }
        for i in t.indices where t[i].kind == .name && t[i].value == "fragment" && i + 3 < t.count {
            if t[i + 1].kind == .name, t[i + 2].value == "on", t[i + 3].kind == .name { out.append((t[i + 1].value, t[i + 3].value)) }
        }
        return out
    }

    // MARK: Variables JSON block

    /// Keys for the JSON variables block: the variables of the selected operation not yet present.
    public static func variableKeys(for operation: GQLOperation?, existing variablesText: String) -> [GQLCompletionItem] {
        guard let op = operation else { return [] }
        let present = Set((try? SpecValue.parseJSON(variablesText))?.members?.map(\.key) ?? [])
        return op.variableDefinitions.filter { !present.contains($0.variable.value) }.map {
            GQLCompletionItem($0.variable.value, kind: .variable, detail: $0.type.type.description,
                              insertText: "\"\($0.variable.value)\": ")
        }
    }
}
