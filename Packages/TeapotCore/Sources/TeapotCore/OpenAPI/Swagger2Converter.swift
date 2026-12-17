import Foundation

/// Converts a Swagger 2.0 document into an OpenAPI 3.0 document (both as `SpecValue`), so the
/// rest of Teapot only deals with 3.x. Good enough for typical specs:
///
/// - `host` / `basePath` / `schemes` → `servers` (the scheme of the source URL when `schemes`
///   is missing, `https` otherwise; a missing `host` gives a relative server);
/// - `definitions` → `components.schemas`, `responses` → `components.responses`,
///   `parameters` → `components.parameters` (non-body ones); `$ref`s are rewritten;
/// - `in: body` → `requestBody`, `in: formData` → `requestBody` with
///   `application/x-www-form-urlencoded` or `multipart/form-data` (files);
/// - `consumes` / `produces` (global or per operation) → content types;
/// - response `schema` / `examples` → `content`, response headers → header objects;
/// - `securityDefinitions` → `components.securitySchemes` (basic, apiKey, all four OAuth flows);
/// - `collectionFormat` → `style` / `explode`, `type: file` → binary strings,
///   `x-nullable` → `nullable`, string `discriminator` → `{ propertyName }`.
///
/// Not converted (reported as warnings): `tsv` collections, `$ref`s into other files (kept as
/// they are), `allowEmptyValue` on non-query parameters.
public enum Swagger2Converter {
    public struct Output: Sendable {
        public var document: SpecValue
        public var warnings: [String]
    }

    public static func isSwagger2(_ root: SpecValue) -> Bool {
        root["swagger"]?.plainText.hasPrefix("2") == true
    }

    /// - Parameter sourceURL: where the document came from; its scheme is used when the spec has
    ///   no `schemes`.
    public static func convert(_ root: SpecValue, sourceURL: URL? = nil) -> Output {
        var c = Converter(root: root, sourceURL: sourceURL)
        let doc = c.run()
        return Output(document: doc, warnings: c.warnings)
    }

    /// Text in, OpenAPI 3.0 JSON text out (pretty, keys in source order).
    public static func convert(text: String, sourceURL: URL? = nil) throws -> (json: String, warnings: [String]) {
        let root = try SpecValue.parse(text)
        let out = convert(root, sourceURL: sourceURL)
        return (out.document.json(pretty: true) + "\n", out.warnings)
    }
}

private struct Converter {
    let root: SpecValue
    let sourceURL: URL?
    var warnings: [String] = []

    static let methods = ["get", "put", "post", "delete", "options", "head", "patch"]

    init(root: SpecValue, sourceURL: URL?) {
        self.root = root
        self.sourceURL = sourceURL
    }

    mutating func warn(_ m: String) { if !warnings.contains(m) { warnings.append(m) } }

    var globalConsumes: [String] { strings(root["consumes"]) ?? ["application/json"] }
    var globalProduces: [String] { strings(root["produces"]) ?? ["application/json"] }

    func strings(_ v: SpecValue?) -> [String]? {
        guard let a = v?.array else { return nil }
        let s = a.compactMap(\.string)
        return s.isEmpty ? nil : s
    }

    mutating func run() -> SpecValue {
        var out: [SpecMember] = [SpecMember("openapi", .string("3.0.3"))]
        out.append(SpecMember("info", root["info"] ?? .object([SpecMember("title", .string("API")), SpecMember("version", .string(""))])))
        if let docs = root["externalDocs"] { out.append(SpecMember("externalDocs", docs)) }
        out.append(SpecMember("servers", .array(servers())))
        if let tags = root["tags"] { out.append(SpecMember("tags", tags)) }

        var paths: [SpecMember] = []
        for p in root["paths"]?.members ?? [] {
            if p.key.hasPrefix("x-") { paths.append(p); continue }
            paths.append(SpecMember(p.key, pathItem(p.value)))
        }
        out.append(SpecMember("paths", .object(paths)))

        var components: [SpecMember] = []
        if let defs = root["definitions"]?.members, !defs.isEmpty {
            components.append(SpecMember("schemas", .object(defs.map { SpecMember($0.key, schema($0.value)) })))
        }
        if let responses = root["responses"]?.members, !responses.isEmpty {
            components.append(SpecMember("responses", .object(responses.map { SpecMember($0.key, response($0.value, produces: globalProduces)) })))
        }
        let params = (root["parameters"]?.members ?? []).filter { !["body", "formData"].contains($0.value["in"]?.string ?? "") }
        if !params.isEmpty {
            components.append(SpecMember("parameters", .object(params.map { SpecMember($0.key, parameter($0.value)) })))
        }
        if let defs = root["securityDefinitions"]?.members, !defs.isEmpty {
            components.append(SpecMember("securitySchemes", .object(defs.map { SpecMember($0.key, securityScheme($0.value)) })))
        }
        if !components.isEmpty { out.append(SpecMember("components", .object(components))) }
        if let security = root["security"] { out.append(SpecMember("security", security)) }
        for m in root.members ?? [] where m.key.hasPrefix("x-") { out.append(m) }
        return .object(out)
    }

    // MARK: Servers

    func servers() -> [SpecValue] {
        let basePath = root["basePath"]?.string ?? ""
        guard let host = root["host"]?.string, !host.isEmpty else {
            return [.object([SpecMember("url", .string(basePath.isEmpty ? "/" : basePath))])]
        }
        var schemes = strings(root["schemes"]) ?? []
        if schemes.isEmpty {
            if let s = sourceURL?.scheme, s == "http" || s == "https" { schemes = [s] } else { schemes = ["https"] }
        }
        // https first: it is the one a client should pick by default.
        schemes.sort { a, b in a == "https" && b != "https" }
        return schemes.filter { $0 == "http" || $0 == "https" }.map {
            .object([SpecMember("url", .string("\($0)://\(host)\(basePath)"))])
        }
    }

    // MARK: $ref

    func rewriteRef(_ ref: String) -> String {
        for (from, to) in [("#/definitions/", "#/components/schemas/"), ("#/responses/", "#/components/responses/"),
                           ("#/parameters/", "#/components/parameters/")] where ref.hasPrefix(from) {
            return to + ref.dropFirst(from.count)
        }
        return ref
    }

    /// `#/parameters/x` → the parameter object; other values unchanged.
    func resolvedParameter(_ p: SpecValue) -> SpecValue {
        if let ref = p["$ref"]?.string, ref.hasPrefix("#/"), let target = root.pointer(String(ref.dropFirst())) { return target }
        return p
    }

    func resolvedResponse(_ r: SpecValue) -> SpecValue? {
        if let ref = r["$ref"]?.string, ref.hasPrefix("#/responses/") { return nil } // kept as a component $ref
        return r
    }

    // MARK: Schemas

    mutating func schema(_ v: SpecValue) -> SpecValue {
        switch v {
        case .object(let members):
            var out: [SpecMember] = []
            var nullable = false
            for m in members {
                switch m.key {
                case "$ref":
                    if let s = m.value.string {
                        if !s.hasPrefix("#") { warn("$ref to another file kept as is: \(s)") }
                        out.append(SpecMember("$ref", .string(rewriteRef(s))))
                    }
                case "type" where m.value.string == "file":
                    out.append(SpecMember("type", .string("string")))
                    out.append(SpecMember("format", .string("binary")))
                case "x-nullable":
                    nullable = m.value.bool == true
                case "discriminator":
                    if let name = m.value.string {
                        out.append(SpecMember("discriminator", .object([SpecMember("propertyName", .string(name))])))
                    } else {
                        out.append(m)
                    }
                case "properties", "definitions":
                    out.append(SpecMember(m.key, .object((m.value.members ?? []).map { SpecMember($0.key, schema($0.value)) })))
                case "items", "additionalProperties", "not":
                    if case .bool = m.value { out.append(m) } else { out.append(SpecMember(m.key, schema(m.value))) }
                case "allOf", "anyOf", "oneOf":
                    out.append(SpecMember(m.key, .array((m.value.array ?? []).map { schema($0) })))
                case "example", "default", "enum", "x-example":
                    out.append(m)
                default:
                    out.append(m)
                }
            }
            if nullable { out.append(SpecMember("nullable", .bool(true))) }
            return .object(out)
        case .array(let items):
            return .array(items.map { schema($0) })
        default:
            return v
        }
    }

    static let schemaKeys: Set<String> = ["type", "format", "items", "enum", "default", "maximum", "exclusiveMaximum", "minimum",
                                          "exclusiveMinimum", "maxLength", "minLength", "pattern", "maxItems", "minItems",
                                          "uniqueItems", "multipleOf", "x-nullable"]

    /// A non-body parameter's type keywords → a schema.
    mutating func parameterSchema(_ p: SpecValue) -> SpecValue {
        var members: [SpecMember] = []
        for m in p.members ?? [] where Self.schemaKeys.contains(m.key) { members.append(m) }
        if members.isEmpty { members = [SpecMember("type", .string("string"))] }
        return schema(.object(members))
    }

    // MARK: Parameters

    mutating func parameter(_ raw: SpecValue) -> SpecValue {
        if let ref = raw["$ref"]?.string { return .object([SpecMember("$ref", .string(rewriteRef(ref)))]) }
        let location = raw["in"]?.string ?? "query"
        var out: [SpecMember] = []
        for key in ["name", "in", "description"] { if let v = raw[key] { out.append(SpecMember(key, v)) } }
        if location == "path" {
            out.append(SpecMember("required", .bool(true)))
        } else if let r = raw["required"] {
            out.append(SpecMember("required", r))
        }
        if raw["allowEmptyValue"]?.bool == true {
            if location == "query" { out.append(SpecMember("allowEmptyValue", .bool(true))) } else { warn("allowEmptyValue dropped for \(location) parameter") }
        }
        if raw["type"]?.string == "array" {
            let format = raw["collectionFormat"]?.string ?? "csv"
            switch format {
            case "multi":
                out.append(SpecMember("style", .string("form")))
                out.append(SpecMember("explode", .bool(true)))
            case "ssv":
                out.append(SpecMember("style", .string("spaceDelimited")))
                out.append(SpecMember("explode", .bool(false)))
            case "pipes":
                out.append(SpecMember("style", .string("pipeDelimited")))
                out.append(SpecMember("explode", .bool(false)))
            default:
                if format == "tsv" { warn("collectionFormat tsv has no OpenAPI 3 equivalent; read as csv") }
                out.append(SpecMember("style", .string(location == "query" || location == "cookie" ? "form" : "simple")))
                out.append(SpecMember("explode", .bool(false)))
            }
        }
        out.append(SpecMember("schema", parameterSchema(raw)))
        if let ex = raw["x-example"] { out.append(SpecMember("example", ex)) }
        for m in raw.members ?? [] where m.key.hasPrefix("x-") && m.key != "x-example" { out.append(m) }
        return .object(out)
    }

    // MARK: Paths and operations

    mutating func pathItem(_ item: SpecValue) -> SpecValue {
        if let ref = item["$ref"]?.string {
            warn("Path item $ref kept as is: \(ref)")
            return item
        }
        let shared = (item["parameters"]?.array ?? []).map(resolvedParameter)
        var out: [SpecMember] = []
        let plainShared = shared.filter { !["body", "formData"].contains($0["in"]?.string ?? "") }
        if !plainShared.isEmpty { out.append(SpecMember("parameters", .array(plainShared.map { parameter($0) }))) }
        for m in item.members ?? [] {
            if Self.methods.contains(m.key.lowercased()) {
                out.append(SpecMember(m.key, operation(m.value, sharedBodyParameters: shared.filter { ["body", "formData"].contains($0["in"]?.string ?? "") })))
            } else if m.key.hasPrefix("x-") {
                out.append(m)
            }
        }
        return .object(out)
    }

    mutating func operation(_ op: SpecValue, sharedBodyParameters: [SpecValue]) -> SpecValue {
        let consumes = strings(op["consumes"]) ?? globalConsumes
        let produces = strings(op["produces"]) ?? globalProduces
        var out: [SpecMember] = []
        for key in ["tags", "summary", "description", "externalDocs", "operationId"] {
            if let v = op[key] { out.append(SpecMember(key, v)) }
        }
        let params = (op["parameters"]?.array ?? []).map(resolvedParameter)
        var bodyParams = sharedBodyParameters
        for p in params where ["body", "formData"].contains(p["in"]?.string ?? "") {
            bodyParams.removeAll { $0["name"] == p["name"] && $0["in"] == p["in"] }
            bodyParams.append(p)
        }
        let plain = (op["parameters"]?.array ?? []).filter { raw in
            !["body", "formData"].contains(resolvedParameter(raw)["in"]?.string ?? "")
        }
        if !plain.isEmpty { out.append(SpecMember("parameters", .array(plain.map { parameter($0) }))) }
        if let body = requestBody(bodyParams, consumes: consumes) { out.append(SpecMember("requestBody", body)) }

        var responses: [SpecMember] = []
        for r in op["responses"]?.members ?? [] {
            if r.key.hasPrefix("x-") { responses.append(r); continue }
            if let ref = r.value["$ref"]?.string {
                responses.append(SpecMember(r.key, .object([SpecMember("$ref", .string(rewriteRef(ref)))])))
            } else {
                responses.append(SpecMember(r.key, response(r.value, produces: produces)))
            }
        }
        if responses.isEmpty { responses = [SpecMember("default", .object([SpecMember("description", .string(""))]))] }
        out.append(SpecMember("responses", .object(responses)))
        for key in ["deprecated", "security"] { if let v = op[key] { out.append(SpecMember(key, v)) } }
        if let schemes = strings(op["schemes"]), let host = root["host"]?.string {
            let base = root["basePath"]?.string ?? ""
            out.append(SpecMember("servers", .array(schemes.map { .object([SpecMember("url", .string("\($0)://\(host)\(base)"))]) })))
        }
        for m in op.members ?? [] where m.key.hasPrefix("x-") { out.append(m) }
        return .object(out)
    }

    mutating func requestBody(_ params: [SpecValue], consumes: [String]) -> SpecValue? {
        if let body = params.first(where: { $0["in"]?.string == "body" }) {
            let s = schema(body["schema"] ?? .object([]))
            var content: [SpecMember] = []
            let types = consumes.filter { !$0.contains("form-urlencoded") && !$0.contains("multipart") }
            for t in (types.isEmpty ? ["application/json"] : types) {
                var media: [SpecMember] = [SpecMember("schema", s)]
                if let ex = body["x-example"] { media.append(SpecMember("example", ex)) }
                content.append(SpecMember(t, .object(media)))
            }
            var out: [SpecMember] = []
            if let d = body["description"] { out.append(SpecMember("description", d)) }
            out.append(SpecMember("content", .object(content)))
            if body["required"]?.bool == true { out.append(SpecMember("required", .bool(true))) }
            if let name = body["name"]?.string { out.append(SpecMember("x-body-name", .string(name))) }
            return .object(out)
        }
        let form = params.filter { $0["in"]?.string == "formData" }
        guard !form.isEmpty else { return nil }
        let hasFile = form.contains { $0["type"]?.string == "file" }
        let type = hasFile || consumes.contains("multipart/form-data") ? "multipart/form-data" : "application/x-www-form-urlencoded"
        var properties: [SpecMember] = []
        var required: [SpecValue] = []
        for p in form {
            guard let name = p["name"]?.string else { continue }
            var s = parameterSchema(p)
            if let d = p["description"], case .object(var m) = s { m.append(SpecMember("description", d)); s = .object(m) }
            properties.append(SpecMember(name, s))
            if p["required"]?.bool == true { required.append(.string(name)) }
        }
        var schemaMembers: [SpecMember] = [SpecMember("type", .string("object")), SpecMember("properties", .object(properties))]
        if !required.isEmpty { schemaMembers.append(SpecMember("required", .array(required))) }
        var out: [SpecMember] = [SpecMember("content", .object([SpecMember(type, .object([SpecMember("schema", .object(schemaMembers))]))]))]
        if !required.isEmpty { out.append(SpecMember("required", .bool(true))) }
        return .object(out)
    }

    mutating func response(_ r: SpecValue, produces: [String]) -> SpecValue {
        var out: [SpecMember] = [SpecMember("description", r["description"] ?? .string(""))]
        if let headers = r["headers"]?.members, !headers.isEmpty {
            out.append(SpecMember("headers", .object(headers.map { h in
                var m: [SpecMember] = []
                if let d = h.value["description"] { m.append(SpecMember("description", d)) }
                m.append(SpecMember("schema", parameterSchema(h.value)))
                return SpecMember(h.key, .object(m))
            })))
        }
        let examples = r["examples"]?.members ?? []
        if let s = r["schema"] {
            let converted = schema(s)
            var content: [SpecMember] = []
            var types = produces
            for e in examples where !types.contains(e.key) { types.append(e.key) }
            for t in types {
                var media: [SpecMember] = [SpecMember("schema", converted)]
                if let ex = examples.first(where: { $0.key == t }) { media.append(SpecMember("example", ex.value)) }
                content.append(SpecMember(t, .object(media)))
            }
            out.append(SpecMember("content", .object(content)))
        } else if !examples.isEmpty {
            out.append(SpecMember("content", .object(examples.map { SpecMember($0.key, .object([SpecMember("example", $0.value)])) })))
        }
        for m in r.members ?? [] where m.key.hasPrefix("x-") { out.append(m) }
        return .object(out)
    }

    // MARK: Security

    func securityScheme(_ v: SpecValue) -> SpecValue {
        var out: [SpecMember] = []
        switch v["type"]?.string {
        case "basic":
            out = [SpecMember("type", .string("http")), SpecMember("scheme", .string("basic"))]
        case "apiKey":
            out = [SpecMember("type", .string("apiKey")), SpecMember("name", v["name"] ?? .string("api_key")),
                   SpecMember("in", v["in"] ?? .string("header"))]
        case "oauth2":
            let flowName: String = switch v["flow"]?.string {
            case "implicit": "implicit"
            case "password": "password"
            case "application": "clientCredentials"
            default: "authorizationCode"
            }
            var flow: [SpecMember] = []
            if flowName == "implicit" || flowName == "authorizationCode" {
                flow.append(SpecMember("authorizationUrl", v["authorizationUrl"] ?? .string("")))
            }
            if flowName != "implicit" { flow.append(SpecMember("tokenUrl", v["tokenUrl"] ?? .string(""))) }
            flow.append(SpecMember("scopes", v["scopes"] ?? .object([])))
            out = [SpecMember("type", .string("oauth2")), SpecMember("flows", .object([SpecMember(flowName, .object(flow))]))]
        default:
            out = [SpecMember("type", v["type"] ?? .string("unknown"))]
        }
        if let d = v["description"] { out.append(SpecMember("description", d)) }
        return .object(out)
    }
}
