import Foundation

/// A user-defined row of the Params / Headers tables (not declared by the spec).
public struct KeyValueRow: Hashable, Sendable, Codable, Identifiable {
    public var id = UUID()
    public var enabled = true
    public var name = ""
    public var value = ""
    public var description = ""

    public init(enabled: Bool = true, name: String = "", value: String = "", description: String = "") {
        self.enabled = enabled
        self.name = name
        self.value = value
        self.description = description
    }
}

/// Which security scheme a request uses.
public enum AuthSelection: Hashable, Sendable, Codable {
    /// Operation: use the collection's choice (or the operation's own `security`).
    /// Collection: the first scheme of the document's `security`.
    case inherit
    case none
    case scheme(String)
}

/// Environment variable names used for credentials in generated requests (`{{token}}`).
public struct AuthVariables: Hashable, Sendable, Codable {
    public var token = "token"
    public var username = "username"
    public var password = "password"
    public var apiKey = "apiKey"

    public init(token: String = "token", username: String = "username", password: String = "password", apiKey: String = "apiKey") {
        self.token = token
        self.username = username
        self.password = password
        self.apiKey = apiKey
    }
}

/// Everything the user entered for one operation. Field values are stored as text under
/// paths: `path.id`, `query.limit`, `header.X-Trace`, `cookie.session`, `body`,
/// `body.customer.name`, `body.items[0].sku`. Free-form map entries use
/// `body.meta{0}.key` / `body.meta{0}`.
public struct OperationFormState: Hashable, Sendable {
    public var values: [String: String] = [:]
    /// Number of rows of array fields (and `path{}` for map entries).
    public var arrayCounts: [String: Int] = [:]
    /// Selected `oneOf` / `anyOf` alternative per path.
    public var choices: [String: Int] = [:]
    /// Spec parameters switched off in the Params / Headers tables (`query.limit`).
    public var disabledParameters: Set<String> = []
    public var extraQuery: [KeyValueRow] = []
    public var extraHeaders: [KeyValueRow] = []
    /// `nil` = the operation's preferred media type.
    public var bodyContentType: String?
    public var auth: AuthSelection = .inherit

    public init() {}

    public func text(_ path: String) -> String { values[path] ?? "" }

    /// Adds a row to the array (or map, with `map: true`) at `path`.
    public mutating func appendItem(to path: String, map: Bool = false) {
        arrayCounts[map ? path + "{}" : path, default: 0] += 1
    }

    /// Removes row `index` of the array (or map) at `path`, shifting later rows up.
    public mutating func removeItem(at index: Int, of path: String, map: Bool = false) {
        let countKey = map ? path + "{}" : path
        let count = arrayCounts[countKey] ?? 0
        guard index >= 0, index < count else { return }
        func token(_ i: Int) -> String { map ? "\(path){\(i)}" : "\(path)[\(i)]" }
        func remap<V>(_ dict: [String: V]) -> [String: V] {
            var out: [String: V] = [:]
            for (key, value) in dict {
                var newKey: String? = key
                for i in index..<count {
                    let t = token(i)
                    guard key == t || key.hasPrefix(t + ".") || key.hasPrefix(t + "[") || key.hasPrefix(t + "{") else { continue }
                    newKey = i == index ? nil : token(i - 1) + key.dropFirst(t.count)
                    break
                }
                if let newKey { out[newKey] = value }
            }
            return out
        }
        values = remap(values)
        choices = remap(choices)
        var counts = remap(arrayCounts)
        counts[countKey] = count - 1
        arrayCounts = counts
    }
}

/// A request generated from an operation and its form — rendered as JetBrains `.http`.
public struct GeneratedRequest: Hashable, Sendable {
    public var method: String
    public var url: String
    public var headers: [HTTPHeader]
    public var body: String?

    /// `### title` + `# @name` + request line, headers and body.
    public func httpText(title: String? = nil, name: String? = nil) -> String {
        var lines: [String] = []
        if let title { lines.append("### \(title)") }
        if let name { lines.append("# @name \(name)") }
        lines.append("\(method) \(url)")
        for h in headers { lines.append("\(h.name): \(h.value)") }
        if let body, !body.isEmpty {
            lines.append("")
            lines.append(body)
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Turns an operation + `OperationFormState` into a request; prefills and validates forms.
public struct OperationRequestGenerator: Sendable {
    public var document: OpenAPIDocument
    public var operation: OpenAPIOperation
    /// How deep nested objects are walked (recursive schemas are cut there).
    public var maxDepth = 8
    public static let multipartBoundary = "TeapotFormBoundary"

    public init(document: OpenAPIDocument, operation: OpenAPIOperation) {
        self.document = document
        self.operation = operation
    }

    // MARK: Media type

    public func mediaType(_ state: OperationFormState) -> OpenAPIMediaType? {
        guard let body = operation.requestBody else { return nil }
        if let ct = state.bodyContentType, let m = body.content.first(where: { $0.contentType == ct }) { return m }
        return body.preferredMediaType
    }

    public enum BodyKind: Sendable { case json, formURLEncoded, multipart, raw }

    public static func bodyKind(_ contentType: String) -> BodyKind {
        let m = MediaTypes.essence(contentType)
        if MediaTypes.isJSON(m) { return .json }
        if m == "application/x-www-form-urlencoded" { return .formURLEncoded }
        if m == "multipart/form-data" { return .multipart }
        return .raw
    }

    // MARK: Values

    /// The value of a field subtree, or `nil` when nothing was entered.
    public func value(for schema: Schema, at path: String, in state: OperationFormState, depth: Int = 0) -> SpecValue? {
        guard depth <= maxDepth else { return nil }
        if schema.hasAlternatives, !schema.alternatives.isEmpty {
            let index = min(state.choices[path] ?? 0, schema.alternatives.count - 1)
            return value(for: schema.merged(withAlternative: index), at: path, in: state, depth: depth + 1)
        }
        switch Self.fieldKind(schema) {
        case .object:
            var members: [SpecMember] = []
            for p in schema.properties where !p.schema.readOnly {
                let childPath = path + "." + p.name
                if let v = value(for: p.schema, at: childPath, in: state, depth: depth + 1) {
                    members.append(SpecMember(p.name, v))
                } else if schema.isRequired(p.name), Self.fieldKind(p.schema) == .object, depth < maxDepth {
                    members.append(SpecMember(p.name, .object([])))
                }
            }
            for i in 0..<(state.arrayCounts[path + "{}"] ?? 0) {
                let key = state.text("\(path){\(i)}.key")
                guard !key.isEmpty else { continue }
                let extraSchema: Schema? = if case .schema(let s) = schema.additionalProperties { s } else { nil }
                let v = extraSchema.flatMap { value(for: $0, at: "\(path){\(i)}", in: state, depth: depth + 1) }
                    ?? .string(state.text("\(path){\(i)}"))
                members.append(SpecMember(key, v))
            }
            return members.isEmpty ? nil : .object(members)
        case .array:
            let count = state.arrayCounts[path] ?? 0
            guard count > 0 else { return nil }
            let itemSchema = schema.items ?? Schema()
            let items = (0..<count).compactMap { value(for: itemSchema, at: "\(path)[\($0)]", in: state, depth: depth + 1) }
            return .array(items)
        default:
            guard let text = state.values[path], !text.isEmpty else { return nil }
            return Self.typedValue(text, schema: schema)
        }
    }

    /// Converts form text to a JSON value of the schema's type (invalid input stays a string
    /// so validation can report it; `{{variables}}` are kept verbatim).
    public static func typedValue(_ text: String, schema: Schema) -> SpecValue {
        let type = schema.primaryType
        if text.contains("{{"), type != "string" { return .raw(text) }
        switch type {
        case "integer":
            if let i = Int(text) { return .int(i) }
            if let d = Double(text) { return .double(d) }
            return .string(text)
        case "number":
            if let i = Int(text) { return .int(i) }
            if let d = Double(text) { return .double(d) }
            return .string(text)
        case "boolean":
            if text == "true" { return .bool(true) }
            if text == "false" { return .bool(false) }
            return .string(text)
        case "string":
            return .string(text)
        case "null":
            return text == "null" ? .null : .string(text)
        default:
            if let v = try? SpecValue.parseJSON(text) { return v }
            return .string(text)
        }
    }

    public enum FieldKind: Sendable, Hashable { case object, array, boolean, integer, number, enumeration, string, any }

    public static func fieldKind(_ schema: Schema) -> FieldKind {
        if schema.enumValues != nil { return .enumeration }
        switch schema.primaryType {
        case "object": return .object
        case "array": return .array
        case "boolean": return .boolean
        case "integer": return .integer
        case "number": return .number
        case "string": return .string
        default: return .any
        }
    }

    public func parameterValue(_ p: OpenAPIParameter, in state: OperationFormState) -> SpecValue? {
        guard let schema = p.schema else {
            guard let t = state.values[p.id], !t.isEmpty else { return nil }
            return .string(t)
        }
        return value(for: schema, at: p.id, in: state)
    }

    public func bodyValue(in state: OperationFormState) -> SpecValue? {
        guard let media = mediaType(state) else { return nil }
        if Self.bodyKind(media.contentType) == .raw || media.schema == nil {
            let t = state.text("body")
            return t.isEmpty ? nil : .string(t)
        }
        let v = value(for: media.schema!, at: "body", in: state)
        if v == nil, operation.requestBody?.required == true, Self.fieldKind(media.schema!) == .object { return .object([]) }
        return v
    }

    // MARK: Generation

    /// Builds the request. `baseURL` is e.g. `{{baseUrl}}` or `https://api.example.com/v1`.
    public func generate(_ state: OperationFormState, baseURL: String, auth: OpenAPISecurityScheme? = nil,
                         authVariables: AuthVariables = AuthVariables(), authProfile: String? = nil) -> GeneratedRequest {
        var path = operation.path
        var query: [String] = []
        var headers: [HTTPHeader] = []
        var cookies: [String] = []

        for p in operation.parameters where !state.disabledParameters.contains(p.id) {
            let v = parameterValue(p, in: state)
            switch p.location {
            case .path:
                let text = v.map { ParameterSerializer.serialize(p, value: $0).joined() } ?? "{{\(p.name)}}"
                path = path.replacingOccurrences(of: "{\(p.name)}", with: text)
            case .query:
                if let v { query += ParameterSerializer.serialize(p, value: v) }
            case .header:
                if let v { headers.append(HTTPHeader(name: p.name, value: Self.singleLine(ParameterSerializer.serialize(p, value: v).joined()))) }
            case .cookie:
                if let v { cookies += ParameterSerializer.serialize(p, value: v) }
            }
        }
        for row in state.extraQuery where row.enabled && !row.name.isEmpty {
            query.append("\(ParameterSerializer.encode(row.name))=\(ParameterSerializer.encode(row.value))")
        }

        if let auth {
            switch auth.kind {
            case .http(let scheme, _):
                if scheme.lowercased() == "basic" {
                    headers.append(HTTPHeader(name: "Authorization", value: "Basic {{\(authVariables.username)}} {{\(authVariables.password)}}"))
                } else {
                    let prefix = scheme.lowercased() == "bearer" ? "Bearer" : scheme.capitalized
                    headers.append(HTTPHeader(name: "Authorization", value: "\(prefix) {{\(authVariables.token)}}"))
                }
            case .apiKey(let name, let location):
                let value = "{{\(authVariables.apiKey)}}"
                switch location {
                case .header: headers.append(HTTPHeader(name: name, value: value))
                case .query: query.append("\(ParameterSerializer.encode(name))=\(value)")
                case .cookie: cookies.append("\(name)=\(value)")
                case .path: break
                }
            case .oauth2, .openIdConnect:
                let token = authProfile.map { "$auth.token(\"\($0)\")" } ?? authVariables.token
                headers.append(HTTPHeader(name: "Authorization", value: "Bearer {{\(token)}}"))
            case .mutualTLS, .unknown:
                break
            }
        }
        if !cookies.isEmpty { headers.append(HTTPHeader(name: "Cookie", value: cookies.joined(separator: "; "))) }

        var body: String?
        if let media = mediaType(state), let value = bodyValue(in: state) {
            let kind = Self.bodyKind(media.contentType)
            switch kind {
            case .json:
                headers.append(HTTPHeader(name: "Content-Type", value: media.contentType))
                body = value.json(pretty: true)
            case .formURLEncoded:
                headers.append(HTTPHeader(name: "Content-Type", value: media.contentType))
                body = Self.formURLEncoded(value)
            case .multipart:
                headers.append(HTTPHeader(name: "Content-Type", value: "multipart/form-data; boundary=\(Self.multipartBoundary)"))
                body = Self.multipart(value, schema: media.schema)
            case .raw:
                headers.append(HTTPHeader(name: "Content-Type", value: media.contentType))
                body = value.plainText
            }
        }
        if let accept = acceptHeader(), !headers.contains(where: { $0.name.lowercased() == "accept" }) {
            headers.insert(HTTPHeader(name: "Accept", value: accept), at: 0)
        }
        for row in state.extraHeaders where row.enabled && !row.name.isEmpty {
            headers.append(HTTPHeader(name: row.name, value: Self.singleLine(row.value)))
        }

        var base = baseURL
        while base.hasSuffix("/") { base.removeLast() }
        var url = base + path
        if !query.isEmpty { url += (url.contains("?") ? "&" : "?") + query.joined(separator: "&") }
        return GeneratedRequest(method: operation.method, url: url, headers: headers, body: body)
    }

    /// The content type of the first successful response, if any.
    func acceptHeader() -> String? {
        let success = operation.responses.filter { $0.status.hasPrefix("2") } + operation.responses.filter { $0.status == "default" }
        let types = success.flatMap { $0.content.map(\.contentType) }
        guard let first = types.first(where: { MediaTypes.isJSON($0) }) ?? types.first else { return nil }
        return first == "*/*" ? nil : first
    }

    static func singleLine(_ s: String) -> String {
        s.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
    }

    static func formURLEncoded(_ value: SpecValue) -> String {
        guard let members = value.members else { return ParameterSerializer.encode(value.plainText) }
        var pairs: [String] = []
        for m in members {
            let name = ParameterSerializer.encode(m.key)
            switch m.value {
            case .array(let items): pairs += items.map { "\(name)=\(ParameterSerializer.encode($0.plainText))" }
            default: pairs.append("\(name)=\(ParameterSerializer.encode(m.value.plainText))")
            }
        }
        return pairs.joined(separator: "&")
    }

    static func multipart(_ value: SpecValue, schema: Schema?) -> String {
        var lines: [String] = []
        for m in value.members ?? [] {
            let items: [SpecValue] = if case .array(let a) = m.value { a } else { [m.value] }
            let propSchema = schema?.property(m.key)
            let isFile = propSchema?.format == "binary" || propSchema?.items?.format == "binary"
            for item in items {
                lines.append("--\(multipartBoundary)")
                if isFile {
                    let path = item.plainText
                    let fileName = (path as NSString).lastPathComponent
                    lines.append("Content-Disposition: form-data; name=\"\(m.key)\"; filename=\"\(fileName)\"")
                    lines.append("")
                    lines.append("< \(path)")
                } else {
                    lines.append("Content-Disposition: form-data; name=\"\(m.key)\"")
                    if case .object = item { lines.append("Content-Type: application/json") }
                    lines.append("")
                    lines.append(item.plainText)
                }
            }
        }
        lines.append("--\(multipartBoundary)--")
        return lines.joined(separator: "\n")
    }

    // MARK: Prefill

    /// A fresh form: `default` / `const` values prefilled, first alternatives selected, arrays
    /// with `minItems` rows.
    public func initialState() -> OperationFormState {
        var state = OperationFormState()
        for p in operation.parameters {
            if let d = p.schema?.defaultValue ?? p.schema?.constValue {
                apply(d, schema: p.schema!, at: p.id, to: &state)
            } else if let schema = p.schema, Self.fieldKind(schema) == .object {
                prefill(schema, at: p.id, state: &state, depth: 0)
            }
        }
        if let media = mediaType(state), let schema = media.schema {
            prefill(schema, at: "body", state: &state, depth: 0)
        }
        return state
    }

    func prefill(_ schema: Schema, at path: String, state: inout OperationFormState, depth: Int) {
        guard depth <= maxDepth else { return }
        if let c = schema.constValue { state.values[path] = c.plainText; return }
        if let d = schema.defaultValue {
            apply(d, schema: schema, at: path, to: &state)
            return
        }
        if schema.hasAlternatives, !schema.alternatives.isEmpty {
            state.choices[path] = 0
            prefill(schema.merged(withAlternative: 0), at: path, state: &state, depth: depth + 1)
            return
        }
        switch Self.fieldKind(schema) {
        case .object:
            for p in schema.properties where !p.schema.readOnly {
                prefill(p.schema, at: path + "." + p.name, state: &state, depth: depth + 1)
            }
            // A discriminator property gets the value of the chosen alternative.
        case .array:
            if let min = schema.minItems, min > 0, let items = schema.items {
                state.arrayCounts[path] = min
                for i in 0..<min { prefill(items, at: "\(path)[\(i)]", state: &state, depth: depth + 1) }
            }
        default:
            break
        }
    }

    /// Writes an example (or default) value into the form at `path`.
    public func apply(_ value: SpecValue, schema: Schema?, at path: String, to state: inout OperationFormState, depth: Int = 0) {
        guard depth <= maxDepth + 2 else { return }
        var schema = schema
        if let s = schema, s.hasAlternatives, !s.alternatives.isEmpty {
            let validator = SchemaValidator(direction: .request)
            let index = s.alternatives.indices.first { validator.isValid(value, against: s.alternatives[$0]) } ?? 0
            state.choices[path] = index
            schema = s.merged(withAlternative: index)
        }
        switch value {
        case .object(let members):
            var extra = 0
            for m in members {
                if let ps = schema?.property(m.key) {
                    apply(m.value, schema: ps, at: path + "." + m.key, to: &state, depth: depth + 1)
                } else if schema == nil || schema?.properties.isEmpty == true {
                    // Free-form object: map rows.
                    state.values["\(path){\(extra)}.key"] = m.key
                    state.values["\(path){\(extra)}"] = m.value.plainText
                    extra += 1
                }
            }
            if extra > 0 { state.arrayCounts[path + "{}"] = extra }
        case .array(let items):
            state.arrayCounts[path] = items.count
            for (i, item) in items.enumerated() {
                apply(item, schema: schema?.items, at: "\(path)[\(i)]", to: &state, depth: depth + 1)
            }
        case .null:
            state.values[path] = nil
        default:
            state.values[path] = value.plainText
        }
    }

    /// Replaces the body fields with an example of the selected media type.
    public func applyBodyExample(_ example: SpecValue, to state: inout OperationFormState) {
        for key in state.values.keys where key == "body" || key.hasPrefix("body.") || key.hasPrefix("body[") || key.hasPrefix("body{") {
            state.values[key] = nil
        }
        state.arrayCounts = state.arrayCounts.filter { !$0.key.hasPrefix("body") }
        state.choices = state.choices.filter { !$0.key.hasPrefix("body") }
        guard let media = mediaType(state) else { return }
        if media.schema == nil || Self.bodyKind(media.contentType) == .raw {
            state.values["body"] = example.string ?? example.json(pretty: true)
        } else {
            apply(example, schema: media.schema, at: "body", to: &state)
        }
    }

    // MARK: Validation

    /// Problems per field path (`query.limit`, `body.items[0].sku`); `body` for the body as a whole.
    public func validate(_ state: OperationFormState) -> [String: [String]] {
        var out: [String: [String]] = [:]
        let validator = SchemaValidator(direction: .request)
        for p in operation.parameters where !state.disabledParameters.contains(p.id) {
            guard let v = parameterValue(p, in: state) else {
                if p.required { out[p.id, default: []].append("required") }
                continue
            }
            if let schema = p.schema {
                for issue in validator.validate(v, against: schema) {
                    out[Self.join(p.id, issue.fieldPath), default: []].append(issue.message)
                }
            }
        }
        if let media = mediaType(state), let schema = media.schema, Self.bodyKind(media.contentType) != .raw {
            if let v = bodyValue(in: state) {
                for issue in validator.validate(v, against: schema) {
                    out[Self.join("body", issue.fieldPath), default: []].append(issue.message)
                }
            } else if operation.requestBody?.required == true {
                out["body", default: []].append("request body is required")
            }
        }
        return out
    }

    static func join(_ base: String, _ sub: String) -> String {
        sub.isEmpty ? base : sub.hasPrefix("[") ? base + sub : base + "." + sub
    }

    // MARK: Auth

    /// The scheme to apply: the operation's override, else the collection's choice when the
    /// operation allows it, else the operation's (or document's) first requirement.
    public func effectiveAuth(operationChoice: AuthSelection, collectionChoice: AuthSelection) -> OpenAPISecurityScheme? {
        switch operationChoice {
        case .none: return nil
        case .scheme(let name): return document.securityScheme(named: name)
        case .inherit: break
        }
        let requirements = operation.security ?? document.security
        if operation.security != nil, requirements.isEmpty || requirements.allSatisfy(\.isAnonymous) { return nil }
        switch collectionChoice {
        case .none: return nil
        case .scheme(let name):
            let allowed = requirements.flatMap { $0.entries.map(\.name) }
            if requirements.isEmpty || allowed.contains(name) { return document.securityScheme(named: name) }
        case .inherit: break
        }
        guard let first = requirements.first(where: { !$0.isAnonymous })?.entries.first else { return nil }
        return document.securityScheme(named: first.name)
    }
}
