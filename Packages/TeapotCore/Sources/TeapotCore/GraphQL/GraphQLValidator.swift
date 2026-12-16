import Foundation

/// Validates executable documents against a schema (the rules of the GraphQL spec, §5),
/// with messages modelled on graphql-js and precise ranges. Deprecated usage is reported as
/// warnings. `{{templates}}` from `.http` files are accepted wherever a value is expected.
public struct GQLValidator {
    public let schema: GQLSchema
    private var out: [GQLDiagnostic] = []
    private var fragments: [String: GQLFragment] = [:]
    /// Variable usages and spread fragment names per fragment (filled while visiting).
    private var fragmentUsages: [String: [VariableUsage]] = [:]
    private var fragmentSpreads: [String: [String]] = [:]
    private var currentUsages: [VariableUsage] = []
    private var currentSpreads: [String] = []

    struct VariableUsage {
        var name: String
        var span: GQLSpan
        var expected: GQLTypeRef?
        var hasLocationDefault: Bool
    }

    public static func validate(_ document: GQLDocument, schema: GQLSchema) -> [GQLDiagnostic] {
        var v = GQLValidator(schema: schema)
        v.run(document)
        // Stable order: by position, errors before warnings at the same place.
        return v.out.sorted { a, b in
            a.span.start != b.span.start ? a.span.start < b.span.start : (a.severity == .error && b.severity != .error)
        }
    }

    init(schema: GQLSchema) { self.schema = schema }

    private mutating func error(_ message: String, _ span: GQLSpan, _ rule: String) {
        let d = GQLDiagnostic(.error, message, span: span, rule: rule)
        if !out.contains(d) { out.append(d) }
    }

    private mutating func warning(_ message: String, _ span: GQLSpan, _ rule: String) {
        let d = GQLDiagnostic(.warning, message, span: span, rule: rule)
        if !out.contains(d) { out.append(d) }
    }

    // MARK: Document

    private mutating func run(_ doc: GQLDocument) {
        let ops = doc.operations
        // ExecutableDefinitions
        for def in doc.definitions where !def.isExecutable {
            let name: String = switch def {
            case .type(let t): t.name.value
            case .directive(let d): "@" + d.name.value
            default: "schema"
            }
            error("The \"\(name)\" definition is not executable.", def.span, "ExecutableDefinitions")
        }
        // UniqueOperationNames, LoneAnonymousOperation
        var seenOps: [String: GQLSpan] = [:]
        for op in ops {
            if let n = op.name {
                if seenOps[n.value] != nil {
                    error("There can be only one operation named \"\(n.value)\".", n.span, "UniqueOperationNames")
                }
                seenOps[n.value] = n.span
            } else if ops.count > 1 {
                error("This anonymous operation must be the only defined operation.", GQLSpan(op.span.start, op.isShorthand ? op.span.start + 1 : op.span.start + op.operation.rawValue.utf16.count), "LoneAnonymousOperation")
            }
        }
        // UniqueFragmentNames
        for f in doc.fragments {
            if fragments[f.name.value] != nil {
                error("There can be only one fragment named \"\(f.name.value)\".", f.name.span, "UniqueFragmentNames")
            } else {
                fragments[f.name.value] = f
            }
        }

        // Fragments first: errors once per definition, usages remembered per fragment.
        for f in doc.fragments where fragments[f.name.value] == f {
            currentUsages = []
            currentSpreads = []
            var cond: String?
            if !f.typeCondition.value.isEmpty {
                if let t = schema[f.typeCondition.value] {
                    if t.kind.isComposite {
                        cond = t.name
                    } else {
                        error("Fragment \"\(f.name.value)\" cannot condition on non composite type \"\(t.name)\".", f.typeCondition.span, "FragmentsOnCompositeTypes")
                    }
                } else {
                    error("Unknown type \"\(f.typeCondition.value)\".\(Self.didYouMean(f.typeCondition.value, schema.userTypes.filter { $0.kind.isComposite }.map(\.name)))",
                          f.typeCondition.span, "KnownTypeNames")
                }
            }
            visitDirectives(f.directives, location: "FRAGMENT_DEFINITION")
            visit(f.selectionSet, parent: cond)
            fragmentUsages[f.name.value] = currentUsages
            fragmentSpreads[f.name.value] = currentSpreads
        }
        checkFragmentCycles()

        var usedFragments = Set<String>()
        for op in ops {
            currentUsages = []
            currentSpreads = []
            let root = schema.rootType(op.operation)
            if root == nil {
                error("Schema is not configured to execute \(op.operation.rawValue) operation.",
                      GQLSpan(op.span.start, op.span.start + (op.isShorthand ? 1 : op.operation.rawValue.utf16.count)), "KnownOperationTypes")
            }
            let location = op.operation.rawValue.uppercased()
            visitDirectives(op.directives, location: location)
            visitVariableDefinitions(op)
            visit(op.selectionSet, parent: root?.name)
            if op.operation == .subscription { checkSingleRootField(op) }

            // Transitive fragments of this operation.
            var stack = currentSpreads
            var reached = Set<String>()
            var usages = currentUsages
            while let name = stack.popLast() {
                guard reached.insert(name).inserted else { continue }
                usages += fragmentUsages[name] ?? []
                stack += fragmentSpreads[name] ?? []
            }
            usedFragments.formUnion(reached)
            checkVariables(op, usages: usages)
        }
        // NoUnusedFragments
        for f in doc.fragments where !usedFragments.contains(f.name.value) && !ops.isEmpty {
            error("Fragment \"\(f.name.value)\" is never used.", f.name.span, "NoUnusedFragments")
        }
        checkOverlappingFields(doc)
    }

    // MARK: Variables

    private mutating func visitVariableDefinitions(_ op: GQLOperation) {
        var seen = Set<String>()
        for v in op.variableDefinitions {
            if !seen.insert(v.variable.value).inserted {
                error("There can be only one variable named \"$\(v.variable.value)\".", v.span, "UniqueVariableNames")
            }
            let typeName = v.type.type.namedType
            guard !typeName.isEmpty else { continue }
            guard let t = schema[typeName] else {
                error("Unknown type \"\(typeName)\".\(Self.didYouMean(typeName, schema.types.values.filter { $0.kind.isInput && !$0.name.hasPrefix("__") }.map(\.name)))",
                      v.type.nameSpan, "KnownTypeNames")
                continue
            }
            if !t.kind.isInput {
                error("Variable \"$\(v.variable.value)\" cannot be non-input type \"\(v.type.type)\".", v.type.span, "VariablesAreInputTypes")
                continue
            }
            if let dv = v.defaultValue { checkValue(dv, type: v.type.type, collectUsages: false) }
            visitDirectives(v.directives, location: "VARIABLE_DEFINITION")
        }
    }

    private mutating func checkVariables(_ op: GQLOperation, usages: [VariableUsage]) {
        let opLabel = op.name.map { " by operation \"\($0.value)\"" } ?? ""
        var defined: [String: GQLVariableDefinition] = [:]
        for v in op.variableDefinitions where defined[v.variable.value] == nil { defined[v.variable.value] = v }
        var used = Set<String>()
        for u in usages {
            used.insert(u.name)
            guard let def = defined[u.name] else {
                error("Variable \"$\(u.name)\" is not defined\(opLabel).", u.span, "NoUndefinedVariables")
                continue
            }
            // VariablesInAllowedPosition
            guard let expected = u.expected, schema[def.type.type.namedType] != nil else { continue }
            var varType = def.type.type
            if case .nonNull(let inner) = expected, !varType.isNonNull {
                let hasDefault = def.defaultValue != nil && def.defaultValue?.kind != .null
                guard hasDefault || u.hasLocationDefault else {
                    error("Variable \"$\(u.name)\" of type \"\(def.type.type)\" used in position expecting type \"\(expected)\".", u.span, "VariablesInAllowedPosition")
                    continue
                }
                if !isInputSubType(varType, of: inner) {
                    error("Variable \"$\(u.name)\" of type \"\(def.type.type)\" used in position expecting type \"\(expected)\".", u.span, "VariablesInAllowedPosition")
                }
                continue
            }
            varType = def.type.type
            if !isInputSubType(varType, of: expected) {
                error("Variable \"$\(u.name)\" of type \"\(def.type.type)\" used in position expecting type \"\(expected)\".", u.span, "VariablesInAllowedPosition")
            }
        }
        for v in op.variableDefinitions where !used.contains(v.variable.value) {
            error("Variable \"$\(v.variable.value)\" is never used\(opLabel.replacingOccurrences(of: " by ", with: " in ")).", v.span, "NoUnusedVariables")
        }
    }

    /// Input positions: `String!` fits `String`, `[Int!]` fits `[Int]`, a single item does not fit a list variable.
    private func isInputSubType(_ sub: GQLTypeRef, of sup: GQLTypeRef) -> Bool {
        switch (sub, sup) {
        case (.nonNull(let a), .nonNull(let b)): return isInputSubType(a, of: b)
        case (.nonNull(let a), _): return isInputSubType(a, of: sup)
        case (_, .nonNull): return false
        case (.list(let a), .list(let b)): return isInputSubType(a, of: b)
        case (.list, _), (_, .list): return false
        case (.named(let a), .named(let b)): return a == b
        }
    }

    // MARK: Selections

    private mutating func visit(_ set: GQLSelectionSet, parent: String?) {
        for sel in set.selections {
            switch sel {
            case .field(let f): visitField(f, parent: parent)
            case .fragmentSpread(let s):
                visitDirectives(s.directives, location: "FRAGMENT_SPREAD")
                currentSpreads.append(s.name.value)
                guard let frag = fragments[s.name.value] else {
                    error("Unknown fragment \"\(s.name.value)\".\(Self.didYouMean(s.name.value, Array(fragments.keys)))", s.name.span, "KnownFragmentNames")
                    continue
                }
                if let parent, let cond = schema[frag.typeCondition.value], cond.kind.isComposite, !schema.typesOverlap(parent, cond.name) {
                    error("Fragment \"\(s.name.value)\" cannot be spread here as objects of type \"\(parent)\" can never be of type \"\(cond.name)\".", s.span, "PossibleFragmentSpreads")
                }
            case .inlineFragment(let i):
                visitDirectives(i.directives, location: "INLINE_FRAGMENT")
                var inner = parent
                if let cond = i.typeCondition, !cond.value.isEmpty {
                    if let t = schema[cond.value] {
                        if !t.kind.isComposite {
                            error("Fragment cannot condition on non composite type \"\(t.name)\".", cond.span, "FragmentsOnCompositeTypes")
                            inner = nil
                        } else {
                            if let parent, !schema.typesOverlap(parent, t.name) {
                                error("Fragment cannot be spread here as objects of type \"\(parent)\" can never be of type \"\(t.name)\".", i.span, "PossibleFragmentSpreads")
                            }
                            inner = t.name
                        }
                    } else {
                        let candidates = parent.map { [$0] + schema.possibleTypes(of: $0) } ?? schema.userTypes.filter { $0.kind.isComposite }.map(\.name)
                        error("Unknown type \"\(cond.value)\".\(Self.didYouMean(cond.value, candidates))", cond.span, "KnownTypeNames")
                        inner = nil
                    }
                }
                visit(i.selectionSet, parent: inner)
            }
        }
    }

    private mutating func visitField(_ f: GQLField, parent: String?) {
        visitDirectives(f.directives, location: "FIELD")
        guard let parent, !f.name.value.isEmpty, !f.name.value.hasPrefix("{{") else {
            visitUntyped(f)
            return
        }
        guard let def = schema.field(f.name.value, on: parent) else {
            let candidates = (schema[parent]?.fields.map(\.name) ?? []) + ["__typename"]
            var message = "Cannot query field \"\(f.name.value)\" on type \"\(parent)\"."
            if let t = schema[parent], t.kind.isAbstract {
                // Suggest the concrete types that have the field.
                let having = schema.possibleTypes(of: parent).filter { schema[$0]?.field(f.name.value) != nil }
                if !having.isEmpty {
                    message += " Did you mean to use an inline fragment on " + having.prefix(5).map { "\"\($0)\"" }.joined(separator: ", ") + "?"
                    error(message, f.name.span, "FieldsOnCorrectType")
                    visitUntyped(f)
                    return
                }
            }
            error(message + Self.didYouMean(f.name.value, candidates), f.name.span, "FieldsOnCorrectType")
            visitUntyped(f)
            return
        }
        if def.isDeprecated {
            warning("The field \(parent).\(def.name) is deprecated. \(def.deprecationReason ?? "")".trimmingCharacters(in: .whitespaces), f.name.span, "NoDeprecated")
        }
        checkArguments(f.arguments, defs: def.arguments, owner: "field \"\(parent).\(def.name)\"", ownerSpan: f.name.span, kind: "Field \"\(parent).\(def.name)\"")

        // ScalarLeafs
        let named = def.type.namedType
        if let t = schema[named] {
            if t.kind.isLeaf, let set = f.selectionSet {
                error("Field \"\(f.name.value)\" must not have a selection since type \"\(def.type)\" has no subfields.", set.span, "ScalarLeafs")
            } else if t.kind.isComposite, f.selectionSet == nil {
                error("Field \"\(f.name.value)\" of type \"\(def.type)\" must have a selection of subfields. Did you mean \"\(f.name.value) { ... }\"?", f.name.span, "ScalarLeafs")
            } else if t.kind.isComposite, let set = f.selectionSet, set.selections.isEmpty {
                // Parser already reports the empty set.
            }
        }
        if let set = f.selectionSet { visit(set, parent: schema[named]?.kind.isComposite == true ? named : nil) }
    }

    /// Without a known parent type: still walk arguments and children for variable usages.
    private mutating func visitUntyped(_ f: GQLField) {
        for a in f.arguments { collectUsages(a.value, expected: nil) }
        if let set = f.selectionSet { visit(set, parent: nil) }
    }

    private mutating func collectUsages(_ value: GQLValue, expected: GQLTypeRef?, hasDefault: Bool = false) {
        switch value.kind {
        case .variable(let n): currentUsages.append(VariableUsage(name: n, span: value.span, expected: expected, hasLocationDefault: hasDefault))
        case .list(let items): items.forEach { collectUsages($0, expected: nil) }
        case .object(let fields): fields.forEach { collectUsages($0.value, expected: nil) }
        default: break
        }
    }

    private mutating func checkArguments(_ args: [GQLArgument], defs: [GQLSchemaInputValue], owner: String, ownerSpan: GQLSpan, kind: String) {
        var seen = Set<String>()
        for a in args {
            if !seen.insert(a.name.value).inserted {
                error("There can be only one argument named \"\(a.name.value)\".", a.name.span, "UniqueArgumentNames")
            }
            guard let d = defs.first(where: { $0.name == a.name.value }) else {
                error("Unknown argument \"\(a.name.value)\" on \(owner).\(Self.didYouMean(a.name.value, defs.map(\.name)))", a.name.span, "KnownArgumentNames")
                collectUsages(a.value, expected: nil)
                continue
            }
            if d.isDeprecated {
                warning("The argument \"\(d.name)\" of \(owner) is deprecated. \(d.deprecationReason ?? "")".trimmingCharacters(in: .whitespaces), a.name.span, "NoDeprecated")
            }
            checkValue(a.value, type: d.type, hasLocationDefault: d.defaultValue != nil)
        }
        for d in defs where d.isRequired && !args.contains(where: { $0.name.value == d.name }) {
            error("\(kind) argument \"\(d.name)\" of type \"\(d.type)\" is required, but it was not provided.", ownerSpan, "ProvidedRequiredArguments")
        }
    }

    // MARK: Directives

    private mutating func visitDirectives(_ directives: [GQLDirective], location: String) {
        var seen = Set<String>()
        for d in directives {
            guard let def = schema.directives[d.name.value] else {
                error("Unknown directive \"@\(d.name.value)\".\(Self.didYouMean("@" + d.name.value, schema.directives.keys.map { "@" + $0 }))",
                      d.span, "KnownDirectives")
                for a in d.arguments { collectUsages(a.value, expected: nil) }
                continue
            }
            if !def.locations.contains(location) {
                error("Directive \"@\(d.name.value)\" may not be used on \(location).", d.span, "KnownDirectives")
            }
            if !def.isRepeatable, !seen.insert(d.name.value).inserted {
                error("The directive \"@\(d.name.value)\" can only be used once at this location.", d.span, "UniqueDirectivesPerLocation")
            }
            checkArguments(d.arguments, defs: def.arguments, owner: "directive \"@\(d.name.value)\"", ownerSpan: d.name.span, kind: "Directive \"@\(d.name.value)\"")
        }
    }

    // MARK: Values

    /// ValuesOfCorrectType: literal coercion against `type`; variables are recorded as usages.
    private mutating func checkValue(_ value: GQLValue, type: GQLTypeRef, hasLocationDefault: Bool = false, collectUsages: Bool = true) {
        switch value.kind {
        case .variable(let n):
            if collectUsages { currentUsages.append(VariableUsage(name: n, span: value.span, expected: type, hasLocationDefault: hasLocationDefault)) }
            return
        case .template:
            return
        case .null:
            if type.isNonNull { error("Expected value of type \"\(type)\", found null.", value.span, "ValuesOfCorrectType") }
            return
        default: break
        }
        let nullable = type.nullable
        if case .list(let item) = nullable {
            if case .list(let items) = value.kind {
                for v in items { checkValue(v, type: item, collectUsages: collectUsages) }
            } else {
                checkValue(value, type: item, collectUsages: collectUsages)
            }
            return
        }
        guard let t = schema[nullable.namedType] else { return }
        func bad(_ detail: String? = nil) {
            error(detail ?? "\(t.name) cannot represent value: \(value.printed)", value.span, "ValuesOfCorrectType")
        }
        switch t.kind {
        case .inputObject:
            guard case .object(let fields) = value.kind else {
                error("Expected value of type \"\(type)\", found \(value.printed).", value.span, "ValuesOfCorrectType")
                return
            }
            var seen = Set<String>()
            for f in fields {
                if !seen.insert(f.name.value).inserted {
                    error("There can be only one input field named \"\(f.name.value)\".", f.name.span, "UniqueInputFieldNames")
                }
                guard let def = t.inputField(f.name.value) else {
                    error("Field \"\(f.name.value)\" is not defined by type \"\(t.name)\".\(Self.didYouMean(f.name.value, t.inputFields.map(\.name)))", f.name.span, "ValuesOfCorrectType")
                    continue
                }
                if def.isDeprecated {
                    warning("The input field \(t.name).\(def.name) is deprecated. \(def.deprecationReason ?? "")".trimmingCharacters(in: .whitespaces), f.name.span, "NoDeprecated")
                }
                checkValue(f.value, type: def.type, hasLocationDefault: def.defaultValue != nil, collectUsages: collectUsages)
            }
            if t.isOneOf {
                if fields.count != 1 {
                    error("OneOf Input Object \"\(t.name)\" must specify exactly one key.", value.span, "ValuesOfCorrectType")
                } else if fields[0].value.kind == .null {
                    error("Field \"\(t.name).\(fields[0].name.value)\" must be non-null.", fields[0].value.span, "ValuesOfCorrectType")
                } else if case .variable(let v) = fields[0].value.kind, collectUsages {
                    // A oneOf field variable must be non-nullable: tighten the recorded usage.
                    if let idx = currentUsages.lastIndex(where: { $0.name == v && $0.span == fields[0].value.span }) {
                        if let e = currentUsages[idx].expected, !e.isNonNull { currentUsages[idx].expected = .nonNull(e) }
                    }
                }
            } else {
                for def in t.inputFields where def.isRequired && !fields.contains(where: { $0.name.value == def.name }) {
                    error("Field \"\(t.name).\(def.name)\" of required type \"\(def.type)\" was not provided.", value.span, "ValuesOfCorrectType")
                }
            }
        case .enumType:
            switch value.kind {
            case .enumValue(let e):
                if let ev = t.enumValue(e) {
                    if ev.isDeprecated {
                        warning("The enum value \"\(t.name).\(e)\" is deprecated. \(ev.deprecationReason ?? "")".trimmingCharacters(in: .whitespaces), value.span, "NoDeprecated")
                    }
                } else {
                    bad("Value \"\(e)\" does not exist in \"\(t.name)\" enum.\(Self.didYouMean(e, t.enumValues.map(\.name)))")
                }
            case .string(let s, _):
                let hint = t.enumValue(s) != nil ? " Did you mean the enum value \"\(s)\"?" : ""
                bad("Enum \"\(t.name)\" cannot represent non-enum value: \(value.printed).\(hint)")
            default:
                bad("Enum \"\(t.name)\" cannot represent non-enum value: \(value.printed).")
            }
        case .scalar:
            switch (t.name, value.kind) {
            case ("Int", .int(let s)):
                if Int32(s) == nil { bad("Int cannot represent non 32-bit signed integer value: \(s)") }
            case ("Int", _): bad("Int cannot represent non-integer value: \(value.printed)")
            case ("Float", .int), ("Float", .float): break
            case ("Float", _): bad("Float cannot represent non numeric value: \(value.printed)")
            case ("String", .string): break
            case ("String", _): bad("String cannot represent a non string value: \(value.printed)")
            case ("Boolean", .boolean): break
            case ("Boolean", _): bad("Boolean cannot represent a non boolean value: \(value.printed)")
            case ("ID", .string), ("ID", .int): break
            case ("ID", _): bad("ID cannot represent a non-string and non-integer value: \(value.printed)")
            default:
                // Custom scalars accept any literal; still collect nested variables.
                if collectUsages { self.collectUsages(value, expected: nil) }
            }
        default:
            break
        }
    }

    // MARK: Subscriptions & fragments

    private mutating func checkSingleRootField(_ op: GQLOperation) {
        var names: [(String, GQLSpan)] = []
        var visited = Set<String>()
        func collect(_ set: GQLSelectionSet) {
            for sel in set.selections {
                switch sel {
                case .field(let f): names.append((f.responseName, f.span))
                case .inlineFragment(let i): collect(i.selectionSet)
                case .fragmentSpread(let s):
                    if visited.insert(s.name.value).inserted, let frag = fragments[s.name.value] { collect(frag.selectionSet) }
                }
            }
        }
        collect(op.selectionSet)
        let label = op.name.map { "Subscription \"\($0.value)\"" } ?? "Anonymous Subscription"
        let distinct = Set(names.map(\.0))
        if distinct.count > 1, let extra = names.first(where: { $0.0 != names[0].0 }) {
            error("\(label) must select only one top level field.", extra.1, "SingleFieldSubscriptions")
        }
        for (n, span) in names where n.hasPrefix("__") {
            error("\(label) must not select an introspection top level field.", span, "SingleFieldSubscriptions")
        }
    }

    private mutating func checkFragmentCycles() {
        var inCycle = Set<String>()
        for start in fragments.keys.sorted() where !inCycle.contains(start) {
            // Depth-first search for a path of spreads leading back to `start`.
            var stack: [(name: String, path: [String])] = [(start, [])]
            var seen = Set<String>()
            var cyclePath: [String]?
            while let (name, path) = stack.popLast(), cyclePath == nil {
                for next in fragmentSpreads[name] ?? [] {
                    if next == start { cyclePath = path; break }
                    if fragments[next] != nil, seen.insert(next).inserted { stack.append((next, path + [next])) }
                }
            }
            guard let cyclePath, let f = fragments[start] else { continue }
            inCycle.insert(start)
            inCycle.formUnion(cyclePath)
            let via = cyclePath.isEmpty ? "" : " via " + cyclePath.map { "\"\($0)\"" }.joined(separator: ", ")
            error("Cannot spread fragment \"\(start)\" within itself\(via).", f.name.span, "NoFragmentCycles")
        }
    }

    // MARK: OverlappingFieldsCanBeMerged

    private struct FieldEntry {
        var parent: String?
        var node: GQLField
        var def: GQLSchemaField?
    }

    private func collectFields(_ set: GQLSelectionSet, parent: String?, into map: inout [String: [FieldEntry]], order: inout [String], visited: inout Set<String>) {
        for sel in set.selections {
            switch sel {
            case .field(let f):
                let def = parent.flatMap { schema.field(f.name.value, on: $0) }
                if map[f.responseName] == nil { order.append(f.responseName) }
                map[f.responseName, default: []].append(FieldEntry(parent: parent, node: f, def: def))
            case .inlineFragment(let i):
                let cond = i.typeCondition.map(\.value).flatMap { schema[$0]?.kind.isComposite == true ? $0 : nil } ?? parent
                collectFields(i.selectionSet, parent: cond, into: &map, order: &order, visited: &visited)
            case .fragmentSpread(let s):
                guard visited.insert(s.name.value).inserted, let frag = fragments[s.name.value] else { continue }
                let cond = schema[frag.typeCondition.value]?.kind.isComposite == true ? frag.typeCondition.value : nil
                collectFields(frag.selectionSet, parent: cond, into: &map, order: &order, visited: &visited)
            }
        }
    }

    private mutating func checkOverlappingFields(_ doc: GQLDocument) {
        var sets: [(GQLSelectionSet, String?)] = []
        func gather(_ set: GQLSelectionSet, _ parent: String?) {
            sets.append((set, parent))
            for sel in set.selections {
                switch sel {
                case .field(let f):
                    if let s = f.selectionSet {
                        let t = parent.flatMap { schema.field(f.name.value, on: $0) }?.type.namedType
                        gather(s, t.flatMap { schema[$0]?.kind.isComposite == true ? $0 : nil })
                    }
                case .inlineFragment(let i):
                    gather(i.selectionSet, i.typeCondition.map(\.value).flatMap { schema[$0]?.kind.isComposite == true ? $0 : nil } ?? parent)
                case .fragmentSpread: break
                }
            }
        }
        for op in doc.operations { gather(op.selectionSet, schema.rootType(op.operation)?.name) }
        for f in doc.fragments { gather(f.selectionSet, schema[f.typeCondition.value]?.kind.isComposite == true ? f.typeCondition.value : nil) }

        var reportedPairs = Set<String>()
        for (set, parent) in sets {
            var map: [String: [FieldEntry]] = [:]
            var order: [String] = []
            var visited = Set<String>()
            collectFields(set, parent: parent, into: &map, order: &order, visited: &visited)
            for name in order {
                guard let entries = map[name], entries.count > 1 else { continue }
                for a in 0..<entries.count {
                    for b in (a + 1)..<entries.count {
                        if let reason = conflict(entries[a], entries[b], mutuallyExclusive: false) {
                            let key = "\(min(entries[a].node.span.start, entries[b].node.span.start))-\(max(entries[a].node.span.start, entries[b].node.span.start))"
                            guard reportedPairs.insert(key).inserted else { continue }
                            let later = entries[a].node.span.start > entries[b].node.span.start ? entries[a] : entries[b]
                            error("Fields \"\(name)\" conflict because \(reason). Use different aliases on the fields to fetch both if this was intentional.",
                                  later.node.alias.map { GQLSpan($0.span.start, later.node.name.span.end) } ?? later.node.name.span,
                                  "OverlappingFieldsCanBeMerged")
                        }
                    }
                }
            }
        }
    }

    /// Returns why two fields with the same response name cannot be merged, or nil.
    private func conflict(_ a: FieldEntry, _ b: FieldEntry, mutuallyExclusive parentExclusive: Bool) -> String? {
        let bothObjects = a.parent != nil && b.parent != nil && schema[a.parent!]?.kind == .object && schema[b.parent!]?.kind == .object
        let exclusive = parentExclusive || (a.parent != b.parent && bothObjects)
        if !exclusive {
            if a.node.name.value != b.node.name.value {
                return "\"\(a.node.name.value)\" and \"\(b.node.name.value)\" are different fields"
            }
            if Self.argumentsKey(a.node.arguments) != Self.argumentsKey(b.node.arguments) {
                return "they have differing arguments"
            }
        }
        if let ta = a.def?.type, let tb = b.def?.type, typesConflict(ta, tb) {
            return "they return conflicting types \"\(ta)\" and \"\(tb)\""
        }
        if let sa = a.node.selectionSet, let sb = b.node.selectionSet {
            let pa = a.def?.type.namedType, pb = b.def?.type.namedType
            var ma: [String: [FieldEntry]] = [:], mb: [String: [FieldEntry]] = [:]
            var oa: [String] = [], ob: [String] = []
            var va = Set<String>(), vb = Set<String>()
            collectFields(sa, parent: pa, into: &ma, order: &oa, visited: &va)
            collectFields(sb, parent: pb, into: &mb, order: &ob, visited: &vb)
            for name in oa {
                guard let la = ma[name], let lb = mb[name] else { continue }
                for x in la {
                    for y in lb {
                        if let reason = conflict(x, y, mutuallyExclusive: exclusive) {
                            return "subfields \"\(name)\" conflict because \(reason)"
                        }
                    }
                }
            }
        }
        return nil
    }

    private func typesConflict(_ a: GQLTypeRef, _ b: GQLTypeRef) -> Bool {
        switch (a, b) {
        case (.list(let x), .list(let y)): return typesConflict(x, y)
        case (.list, _), (_, .list): return true
        case (.nonNull(let x), .nonNull(let y)): return typesConflict(x, y)
        case (.nonNull, _), (_, .nonNull): return true
        case (.named(let x), .named(let y)):
            let lx = schema[x]?.kind.isLeaf ?? false, ly = schema[y]?.kind.isLeaf ?? false
            if lx || ly { return x != y }
            return false
        }
    }

    private static func argumentsKey(_ args: [GQLArgument]) -> String {
        args.map { "\($0.name.value):\($0.value.printed)" }.sorted().joined(separator: ",")
    }

    // MARK: Suggestions

    /// ` Did you mean "a", "b" or "c"?` (graphql-js style), or "".
    public static func didYouMean(_ input: String, _ options: [String]) -> String {
        let list = suggestions(input, options)
        guard !list.isEmpty else { return "" }
        let quoted = list.prefix(5).map { "\"\($0)\"" }
        if quoted.count == 1 { return " Did you mean \(quoted[0])?" }
        return " Did you mean " + quoted.dropLast().joined(separator: ", ") + " or " + quoted.last! + "?"
    }

    public static func suggestions(_ input: String, _ options: [String]) -> [String] {
        let threshold = Int(Double(input.count) * 0.4) + 1
        let lower = input.lowercased()
        var scored: [(String, Int)] = []
        for o in Set(options) where o != input {
            let d = o.lowercased() == lower ? 1 : levenshtein(lower, o.lowercased())
            if d <= threshold {
                scored.append((o, d))
            }
        }
        return scored.sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0 < $1.0 }.map(\.0)
    }

    static func levenshtein(_ a: String, _ b: String) -> Int {
        let x = Array(a.utf16), y = Array(b.utf16)
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var prev = Array(0...y.count)
        var cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            for j in 1...y.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[y.count]
    }
}
