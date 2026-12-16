import Foundation

/// An error raised by a resolver (becomes an entry of `errors` with `path` and `locations`).
public struct GQLFieldError: Error, Sendable {
    public var message: String
    public var extensions: SpecValue?
    public init(_ message: String, extensions: SpecValue? = nil) {
        self.message = message
        self.extensions = extensions
    }
}

public struct GQLResolveInfo: Sendable {
    public var parentType: String
    public var fieldName: String
    public var arguments: [String: SpecValue]
    public var parent: SpecValue
    public var path: [SpecValue]
    public var returnType: GQLTypeRef

    public func argument(_ name: String) -> SpecValue? { arguments[name] }
}

/// A small, spec-shaped GraphQL executor over `SpecValue` data — used by the local demo server
/// and the in-process test server (it is not a production server). It validates the document,
/// applies `@skip` / `@include`, fragments and type conditions, coerces arguments (defaults,
/// variables), completes values by type, propagates `null` from non-null fields to the nearest
/// nullable parent, and answers introspection (`__schema`, `__type`, `__typename`).
public struct GQLExecutor: Sendable {
    /// Returns the field value, or `nil` to fall back to `parent[fieldName]`.
    public typealias Resolver = @Sendable (GQLResolveInfo) throws -> SpecValue?

    public let schema: GQLSchema
    public var rootValue: SpecValue
    public var resolver: Resolver?

    public init(schema: GQLSchema, rootValue: SpecValue = .object([]), resolver: Resolver? = nil) {
        self.schema = schema
        self.rootValue = rootValue
        self.resolver = resolver
    }

    /// Parses, validates and executes (subscriptions run as a single query-like execution of the
    /// root field — the caller decides how many events to emit).
    public func execute(query: String, operationName: String? = nil, variables: SpecValue? = nil,
                        rootValue override: SpecValue? = nil) -> SpecValue {
        let source = GQLSource(query)
        let parsed = GQLParser.parse(query)
        if let first = parsed.diagnostics.first(where: { $0.severity == .error }) {
            return Self.errorResponse([error("Syntax Error: \(first.message)", span: first.span, source: source)])
        }
        let validation = GQLValidator.validate(parsed.document, schema: schema).filter { $0.severity == .error }
        if !validation.isEmpty {
            return Self.errorResponse(validation.map { error($0.message, span: $0.span, source: source, code: "GRAPHQL_VALIDATION_FAILED") })
        }
        guard let op = parsed.document.operation(named: operationName) else {
            let message = operationName.map { "Unknown operation named \"\($0)\"." } ?? "Must provide operation name if query contains multiple operations."
            return Self.errorResponse([.object([SpecMember("message", .string(message))])])
        }
        var ctx = Context(executor: self, source: source, document: parsed.document,
                          introspection: query.contains("__schema") || query.contains("__type") ? GQLSchemaBuilder.introspectionJSON(schema) : .null)
        do {
            ctx.variables = try coerceVariables(op, variables)
        } catch let e as GQLFieldError {
            return Self.errorResponse([.object([SpecMember("message", .string(e.message)), SpecMember("extensions", .object([SpecMember("code", .string("BAD_USER_INPUT"))]))])])
        } catch {
            return Self.errorResponse([.object([SpecMember("message", .string("\(error)"))])])
        }
        guard let root = schema.rootType(op.operation) else {
            return Self.errorResponse([.object([SpecMember("message", .string("Schema does not support \(op.operation.rawValue)"))])])
        }
        let data: SpecValue
        do {
            data = try ctx.executeSelectionSet(op.selectionSet, objectType: root.name, value: override ?? rootValue, path: [])
        } catch {
            data = .null
        }
        // Spec §7.1: "errors" may appear first to make them easier to spot.
        return .object((ctx.errors.isEmpty ? [] : [SpecMember("errors", .array(ctx.errors))]) + [SpecMember("data", data)])
    }

    static func errorResponse(_ errors: [SpecValue]) -> SpecValue {
        .object([SpecMember("errors", .array(errors))])
    }

    func error(_ message: String, span: GQLSpan?, source: GQLSource, path: [SpecValue]? = nil, code: String? = nil,
               extensions: SpecValue? = nil) -> SpecValue {
        var m = [SpecMember("message", .string(message))]
        if let span {
            let l = source.location(of: span.start)
            m.append(SpecMember("locations", .array([.object([SpecMember("line", .int(l.line)), SpecMember("column", .int(l.column))])])))
        }
        if let path { m.append(SpecMember("path", .array(path))) }
        if let extensions {
            m.append(SpecMember("extensions", extensions))
        } else if let code {
            m.append(SpecMember("extensions", .object([SpecMember("code", .string(code))])))
        }
        return .object(m)
    }

    // MARK: Variables & arguments

    func coerceVariables(_ op: GQLOperation, _ provided: SpecValue?) throws -> [String: SpecValue] {
        var out: [String: SpecValue] = [:]
        for def in op.variableDefinitions {
            let name = def.variable.value
            if let v = provided?[name] {
                if v == .null, def.type.type.isNonNull {
                    throw GQLFieldError("Variable \"$\(name)\" of non-null type \"\(def.type.type)\" must not be null.")
                }
                try checkInput(v, type: def.type.type, label: "Variable \"$\(name)\"")
                out[name] = v
            } else if let d = def.defaultValue {
                out[name] = literal(d, variables: [:])
            } else if def.type.type.isNonNull {
                throw GQLFieldError("Variable \"$\(name)\" of required type \"\(def.type.type)\" was not provided.")
            }
        }
        return out
    }

    /// Light input coercion check for variable values (types of scalars, enum values, input fields).
    func checkInput(_ v: SpecValue, type: GQLTypeRef, label: String) throws {
        if v == .null {
            if type.isNonNull { throw GQLFieldError("\(label) got invalid value null; Expected non-nullable type \"\(type)\" not to be null.") }
            return
        }
        if let item = type.itemType {
            for x in v.array ?? [v] { try checkInput(x, type: item, label: label) }
            return
        }
        guard let t = schema[type.namedType] else { return }
        let bad = GQLFieldError("\(label) got invalid value \(v.json(pretty: false)); \(t.name) cannot represent this value.")
        switch t.kind {
        case .scalar:
            switch (t.name, v) {
            case ("Int", .int), ("Float", .int), ("Float", .double), ("String", .string), ("Boolean", .bool), ("ID", .string), ("ID", .int): break
            case ("Int", _), ("Float", _), ("String", _), ("Boolean", _), ("ID", _): throw bad
            default: break
            }
        case .enumType:
            guard case .string(let s) = v, t.enumValue(s) != nil else { throw bad }
        case .inputObject:
            guard case .object(let members) = v else { throw bad }
            for m in members {
                guard let f = t.inputField(m.key) else {
                    throw GQLFieldError("\(label) got invalid value; Field \"\(m.key)\" is not defined by type \"\(t.name)\".")
                }
                try checkInput(m.value, type: f.type, label: label)
            }
            if t.isOneOf, members.count != 1 { throw GQLFieldError("\(label): OneOf Input Object \"\(t.name)\" must specify exactly one key.") }
            for f in t.inputFields where f.isRequired && v[f.name] == nil {
                throw GQLFieldError("\(label) got invalid value; Field \"\(f.name)\" of required type \"\(f.type)\" was not provided.")
            }
        default: break
        }
    }

    public func literal(_ v: GQLValue, variables: [String: SpecValue]) -> SpecValue {
        switch v.kind {
        case .variable(let n): variables[n] ?? .null
        case .int(let s): Int(s).map(SpecValue.int) ?? .double(Double(s) ?? 0)
        case .float(let s): .double(Double(s) ?? 0)
        case .string(let s, _): .string(s)
        case .boolean(let b): .bool(b)
        case .null: .null
        case .enumValue(let e): .string(e)
        case .list(let items): .array(items.map { literal($0, variables: variables) })
        case .object(let fields): .object(fields.map { SpecMember($0.name.value, literal($0.value, variables: variables)) })
        case .template(let n): .string("{{\(n)}}")
        }
    }

    func arguments(_ nodes: [GQLArgument], defs: [GQLSchemaInputValue], variables: [String: SpecValue]) -> [String: SpecValue] {
        var out: [String: SpecValue] = [:]
        for d in defs {
            if let node = nodes.first(where: { $0.name.value == d.name }) {
                if case .variable(let n) = node.value.kind, variables[n] == nil {
                    if let dv = d.defaultValue, let parsed = Self.parseValueLiteral(dv) { out[d.name] = literal(parsed, variables: [:]) }
                    continue
                }
                out[d.name] = literal(node.value, variables: variables)
            } else if let dv = d.defaultValue, let parsed = Self.parseValueLiteral(dv) {
                out[d.name] = literal(parsed, variables: [:])
            }
        }
        return out
    }

    static func parseValueLiteral(_ text: String) -> GQLValue? {
        let parsed = GQLParser.parse("{ f(a: \(text)) }")
        guard case .field(let f)? = parsed.document.operations.first?.selectionSet.selections.first else { return nil }
        return f.arguments.first?.value
    }

    // MARK: Execution context

    struct NullBubble: Error {}

    struct Context {
        let executor: GQLExecutor
        let source: GQLSource
        let document: GQLDocument
        let introspection: SpecValue
        var variables: [String: SpecValue] = [:]
        var errors: [SpecValue] = []
        var schema: GQLSchema { executor.schema }

        func shouldInclude(_ directives: [GQLDirective]) -> Bool {
            for d in directives {
                let value: SpecValue? = d.argument("if").map { executor.literal($0, variables: variables) }
                if d.name.value == "skip", value == .bool(true) { return false }
                if d.name.value == "include", value == .bool(false) { return false }
            }
            return true
        }

        func collectFields(_ objectType: String, _ set: GQLSelectionSet, into map: inout [(String, [GQLField])], visited: inout Set<String>) {
            for sel in set.selections {
                switch sel {
                case .field(let f):
                    guard shouldInclude(f.directives) else { continue }
                    if let i = map.firstIndex(where: { $0.0 == f.responseName }) { map[i].1.append(f) } else { map.append((f.responseName, [f])) }
                case .inlineFragment(let frag):
                    guard shouldInclude(frag.directives) else { continue }
                    if let cond = frag.typeCondition?.value, !applies(cond, to: objectType) { continue }
                    collectFields(objectType, frag.selectionSet, into: &map, visited: &visited)
                case .fragmentSpread(let s):
                    guard shouldInclude(s.directives), visited.insert(s.name.value).inserted,
                          let frag = document.fragment(named: s.name.value), applies(frag.typeCondition.value, to: objectType) else { continue }
                    collectFields(objectType, frag.selectionSet, into: &map, visited: &visited)
                }
            }
        }

        func applies(_ condition: String, to objectType: String) -> Bool {
            condition == objectType || schema.isPossibleType(condition, objectType)
        }

        mutating func executeSelectionSet(_ set: GQLSelectionSet, objectType: String, value: SpecValue, path: [SpecValue]) throws -> SpecValue {
            var grouped: [(String, [GQLField])] = []
            var visited = Set<String>()
            collectFields(objectType, set, into: &grouped, visited: &visited)
            var out: [SpecMember] = []
            for (responseName, fields) in grouped {
                let field = fields[0]
                let fieldPath = path + [.string(responseName)]
                if field.name.value == "__typename" {
                    out.append(SpecMember(responseName, .string(objectType)))
                    continue
                }
                guard let def = schema.field(field.name.value, on: objectType) else { continue }
                var raw: SpecValue?
                do {
                    raw = try resolve(field, def: def, objectType: objectType, parent: value, path: fieldPath)
                } catch let e as GQLFieldError {
                    errors.append(executor.error(e.message, span: field.name.span, source: source, path: fieldPath, extensions: e.extensions))
                    if def.type.isNonNull { throw NullBubble() }
                    out.append(SpecMember(responseName, .null))
                    continue
                }
                do {
                    let completed = try completeValue(def.type, fields: fields, value: raw ?? .null, path: fieldPath, owner: "\(objectType).\(def.name)")
                    out.append(SpecMember(responseName, completed))
                } catch is NullBubble {
                    if def.type.isNonNull { throw NullBubble() }
                    out.append(SpecMember(responseName, .null))
                }
            }
            return .object(out)
        }

        func resolve(_ field: GQLField, def: GQLSchemaField, objectType: String, parent: SpecValue, path: [SpecValue]) throws -> SpecValue? {
            let args = executor.arguments(field.arguments, defs: def.arguments, variables: variables)
            if objectType == schema.queryType {
                if def.name == "__schema" { return introspection }
                if def.name == "__type" {
                    let name = args["name"]?.string ?? ""
                    return introspection["types"]?.array?.first { $0["name"]?.string == name } ?? .null
                }
            }
            // Introspection objects are plain keys; `includeDeprecated: false` filters, and named
            // type references expand to the full `__Type` object.
            if objectType.hasPrefix("__") {
                var value = parent[def.name] ?? .null
                if args["includeDeprecated"] != .bool(true), case .array(let items) = value {
                    value = .array(items.filter { $0["isDeprecated"] != .bool(true) })
                }
                guard def.type.namedType == "__Type" else { return value }
                func expand(_ v: SpecValue) -> SpecValue {
                    if case .array(let items) = v { return .array(items.map(expand)) }
                    guard let n = v["name"]?.string, v["fields"] == nil, v["kind"]?.string != "LIST", v["kind"]?.string != "NON_NULL" else { return v }
                    return introspection["types"]?.array?.first { $0["name"]?.string == n } ?? v
                }
                return expand(value)
            }
            if let resolver = executor.resolver {
                let info = GQLResolveInfo(parentType: objectType, fieldName: def.name, arguments: args, parent: parent, path: path, returnType: def.type)
                if let v = try resolver(info) { return v }
            }
            return parent[def.name]
        }

        mutating func completeValue(_ type: GQLTypeRef, fields: [GQLField], value: SpecValue, path: [SpecValue], owner: String) throws -> SpecValue {
            if case .nonNull(let inner) = type {
                let v = try completeValue(inner, fields: fields, value: value, path: path, owner: owner)
                if v == .null {
                    errors.append(executor.error("Cannot return null for non-nullable field \(owner).", span: fields[0].name.span, source: source, path: path))
                    throw NullBubble()
                }
                return v
            }
            if value == .null { return .null }
            if case .list(let item) = type {
                guard case .array(let items) = value else {
                    errors.append(executor.error("Expected Iterable, but did not find one for field \(owner).", span: fields[0].name.span, source: source, path: path))
                    return .null
                }
                var out: [SpecValue] = []
                for (i, x) in items.enumerated() {
                    do {
                        out.append(try completeValue(item, fields: fields, value: x, path: path + [.int(i)], owner: owner))
                    } catch is NullBubble {
                        if item.isNonNull { throw NullBubble() }
                        out.append(.null)
                    }
                }
                return .array(out)
            }
            guard let t = schema[type.namedType] else { return value }
            switch t.kind {
            case .scalar, .enumType:
                return value
            case .object, .interface, .union:
                var runtime = t.name
                if t.kind.isAbstract {
                    guard let n = value["__typename"]?.string, schema.isPossibleType(t.name, n) else {
                        errors.append(executor.error("Abstract type \"\(t.name)\" must resolve to an Object type at runtime for field \(owner).",
                                                     span: fields[0].name.span, source: source, path: path))
                        return .null
                    }
                    runtime = n
                }
                var merged = GQLSelectionSet(selections: [], span: .zero)
                for f in fields { merged.selections += f.selectionSet?.selections ?? [] }
                return try executeSelectionSet(merged, objectType: runtime, value: value, path: path)
            case .inputObject:
                return .null
            }
        }
    }
}

// MARK: - A tiny GraphQL-over-HTTP handler (demo / test servers)

/// Handles GraphQL-over-HTTP POST bodies: single requests, batches (arrays) and Apollo
/// Automatic Persisted Queries (hash → query cache).
public final class GQLHTTPHandler: @unchecked Sendable {
    public let executor: GQLExecutor
    private let lock = NSLock()
    private var persisted: [String: String] = [:]
    /// Number of requests received (tests check the APQ round trips).
    public private(set) var requestCount = 0

    public init(executor: GQLExecutor) { self.executor = executor }

    public func handle(_ body: Data) -> (status: Int, body: Data) {
        lock.withLock { requestCount += 1 }
        guard let text = String(data: body, encoding: .utf8), let value = try? SpecValue.parseJSON(text) else {
            return (400, Data(#"{"errors":[{"message":"Body must be JSON"}]}"#.utf8))
        }
        if case .array(let items) = value {
            let results = items.map(handleOne)
            return (200, Data(SpecValue.array(results).json(pretty: false).utf8))
        }
        return (200, Data(handleOne(value).json(pretty: false).utf8))
    }

    public func handleOne(_ request: SpecValue) -> SpecValue {
        var query = request["query"]?.string
        if let hash = request["extensions"]?["persistedQuery"]?["sha256Hash"]?.string {
            if let q = query {
                guard GQLHTTP.sha256Hex(q) == hash else {
                    return GQLExecutor.errorResponse([.object([SpecMember("message", .string("provided sha does not match query")),
                                                               SpecMember("extensions", .object([SpecMember("code", .string("INTERNAL_SERVER_ERROR"))]))])])
                }
                lock.withLock { persisted[hash] = q }
            } else if let known = lock.withLock({ persisted[hash] }) {
                query = known
            } else {
                return GQLExecutor.errorResponse([.object([SpecMember("message", .string("PersistedQueryNotFound")),
                                                           SpecMember("extensions", .object([SpecMember("code", .string("PERSISTED_QUERY_NOT_FOUND"))]))])])
            }
        }
        guard let query else {
            return GQLExecutor.errorResponse([.object([SpecMember("message", .string("GraphQL operations must contain a non-empty `query` or a `persistedQuery` extension."))])])
        }
        return executor.execute(query: query, operationName: request["operationName"]?.string, variables: request["variables"])
    }
}
