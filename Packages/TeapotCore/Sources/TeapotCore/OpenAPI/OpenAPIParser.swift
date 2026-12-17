import Foundation

public enum OpenAPIError: Error, Hashable, Sendable, CustomStringConvertible {
    case swagger2
    case notOpenAPI
    case unsupportedVersion(String)
    case syntax(String)
    case io(String)

    public var description: String {
        switch self {
        case .swagger2: "Swagger 2.0 could not be converted"
        case .notOpenAPI: "Not an OpenAPI document (no \"openapi\" field)"
        case .unsupportedVersion(let v): "OpenAPI \(v) is not supported (3.0 and 3.1 are)"
        case .syntax(let m): m
        case .io(let m): m
        }
    }
}

/// Parses OpenAPI 3.0 / 3.1 documents (JSON or YAML) into `OpenAPIDocument`. Swagger 2.0
/// documents are converted to OpenAPI 3.0 first (`Swagger2Converter`) and flagged with
/// `convertedFromSwagger2`.
///
/// `$ref`s are resolved within the document (`#/components/...`) and to other files relative
/// to the referring file (`./schemas/order.yaml#/Order`). Recursive schema references are
/// kept as cycles (the same `Schema` instance). Remote (`http://`) references are not loaded.
public struct OpenAPIParser: Sendable {
    public typealias FileLoader = @Sendable (URL) throws -> String

    public var loadFile: FileLoader

    public init(loadFile: @escaping FileLoader = { try String(contentsOf: $0, encoding: .utf8) }) {
        self.loadFile = loadFile
    }

    public func parse(fileAt url: URL) throws -> OpenAPIDocument {
        let text: String
        do { text = try loadFile(url) } catch { throw OpenAPIError.io("Could not read \(url.lastPathComponent): \(error.localizedDescription)") }
        return try parse(text: text, url: url)
    }

    /// - Parameter url: where the text came from; relative file `$ref`s and relative server
    ///   URLs of downloaded specs are resolved against it.
    public func parse(text: String, url: URL? = nil) throws -> OpenAPIDocument {
        let root: SpecValue
        do { root = try SpecValue.parse(text) } catch let e as SpecParseError {
            throw OpenAPIError.syntax(e.description)
        }
        let context = Context(root: root, rootURL: url, loadFile: loadFile)
        return try context.document()
    }

    /// A standalone JSON Schema (draft-04 … 2020-12 subset): local `$ref`s such as
    /// `#/definitions/x` or `#/$defs/x` are resolved inside it; remote ones are not loaded.
    public static func jsonSchema(_ value: SpecValue) -> Schema {
        let context = Context(root: value, rootURL: nil, loadFile: { url in
            throw OpenAPIError.io("Remote $ref \(url.absoluteString) is not loaded")
        })
        context.is31 = true
        return context.schema(value, base: nil)
    }

    public enum Kind: Sendable, Hashable { case openAPI3, swagger2, unknown }

    /// Cheap check of the `openapi` / `swagger` field.
    public static func kind(of text: String) -> Kind {
        guard let root = try? SpecValue.parse(text) else { return .unknown }
        if root["openapi"]?.plainText.hasPrefix("3.") == true { return .openAPI3 }
        if root["swagger"] != nil { return .swagger2 }
        return .unknown
    }
}

private final class Context {
    let rootURL: URL?
    let loadFile: OpenAPIParser.FileLoader
    var documents: [String: SpecValue] = [:]
    var schemaCache: [String: Schema] = [:]
    var warnings: [String] = []
    var is31 = false

    init(root: SpecValue, rootURL: URL?, loadFile: @escaping OpenAPIParser.FileLoader) {
        self.rootURL = rootURL
        self.loadFile = loadFile
        documents[Self.key(rootURL)] = root
    }

    static func key(_ url: URL?) -> String { url?.standardizedFileURL.absoluteString ?? "#root" }

    var root: SpecValue { documents[Self.key(rootURL)]! }

    func warn(_ message: String) {
        if !warnings.contains(message) { warnings.append(message) }
    }

    // MARK: Document

    func document() throws -> OpenAPIDocument {
        var root = self.root
        guard case .object = root else { throw OpenAPIError.notOpenAPI }
        var converted = false
        if root["swagger"] != nil {
            guard Swagger2Converter.isSwagger2(root) else {
                throw OpenAPIError.unsupportedVersion("swagger \(root["swagger"]?.plainText ?? "?")")
            }
            let out = Swagger2Converter.convert(root, sourceURL: rootURL)
            root = out.document
            documents[Self.key(rootURL)] = root
            for w in out.warnings { warn("Swagger 2.0: " + w) }
            converted = true
        }
        guard let version = root["openapi"]?.plainText else { throw OpenAPIError.notOpenAPI }
        guard version.hasPrefix("3.") else { throw OpenAPIError.unsupportedVersion(version) }
        if !version.hasPrefix("3.0"), !version.hasPrefix("3.1") { warn("OpenAPI \(version) is read as 3.1") }
        is31 = !version.hasPrefix("3.0")

        let info = root["info"]
        var doc = OpenAPIDocument(
            openAPIVersion: version,
            title: info?["title"]?.string ?? rootURL?.deletingPathExtension().lastPathComponent ?? "API",
            version: info?["version"]?.plainText ?? "",
            description: info?["description"]?.string
        )
        doc.convertedFromSwagger2 = converted
        doc.servers = servers(root["servers"], base: rootURL)
        if doc.servers.isEmpty { doc.servers = [OpenAPIServer(url: "/")] }
        doc.tags = (root["tags"]?.array ?? []).compactMap { t in
            t["name"]?.string.map { OpenAPITag(name: $0, description: t["description"]?.string) }
        }
        for m in root["components"]?["securitySchemes"]?.members ?? [] {
            let (v, _, _) = deref(m.value, base: rootURL)
            doc.securitySchemes.append(securityScheme(name: m.key, v))
        }
        doc.security = securityRequirements(root["security"]) ?? []

        for pathMember in root["paths"]?.members ?? [] {
            let (item, itemBase, _) = deref(pathMember.value, base: rootURL)
            let path = pathMember.key
            let shared = parameters(item["parameters"], base: itemBase)
            let pathServers = servers(item["servers"], base: itemBase)
            for opMember in item.members ?? [] where HTTPMethodName.all.contains(opMember.key.lowercased()) {
                let op = opMember.value
                var operation = OpenAPIOperation(method: opMember.key.uppercased(), path: path)
                operation.operationId = op["operationId"]?.string
                operation.summary = op["summary"]?.string ?? item["summary"]?.string
                operation.description = op["description"]?.string ?? item["description"]?.string
                operation.tags = (op["tags"]?.array ?? []).compactMap(\.string)
                operation.deprecated = op["deprecated"]?.bool ?? false
                var params = shared
                for p in parameters(op["parameters"], base: itemBase) {
                    if let i = params.firstIndex(where: { $0.name == p.name && $0.location == p.location }) { params[i] = p } else { params.append(p) }
                }
                operation.parameters = params
                if let body = op["requestBody"] {
                    let (b, bBase, _) = deref(body, base: itemBase)
                    operation.requestBody = OpenAPIRequestBody(
                        description: b["description"]?.string,
                        required: b["required"]?.bool ?? false,
                        content: mediaTypes(b["content"], base: bBase))
                }
                for r in op["responses"]?.members ?? [] {
                    let (resp, rBase, _) = deref(r.value, base: itemBase)
                    operation.responses.append(OpenAPIResponse(
                        status: r.key.uppercased() == "DEFAULT" ? "default" : r.key.uppercased(),
                        description: resp["description"]?.string,
                        content: mediaTypes(resp["content"], base: rBase),
                        headers: (resp["headers"]?.members ?? []).map(\.key)))
                }
                operation.security = securityRequirements(op["security"])
                let opServers = servers(op["servers"], base: itemBase)
                operation.servers = opServers.isEmpty ? pathServers : opServers
                doc.operations.append(operation)
            }
        }
        doc.warnings = warnings
        return doc
    }

    // MARK: $ref

    /// Follows `$ref` chains. Returns the target, the URL of the file it lives in, and the
    /// name of the last referenced component (`Order` for `#/components/schemas/Order`).
    func deref(_ value: SpecValue, base: URL?) -> (SpecValue, URL?, String?) {
        var current = value
        var currentBase = base
        var name: String?
        var hops = 0
        while let ref = current["$ref"]?.string {
            hops += 1
            guard hops < 32 else { warn("$ref chain too long: \(ref)"); return (.object([]), currentBase, name) }
            guard let (target, targetBase, refName, _) = lookup(ref, base: currentBase) else { return (.object([]), currentBase, name) }
            current = target
            currentBase = targetBase
            name = refName
        }
        return (current, currentBase, name)
    }

    /// Resolves one `$ref` string → (value, its file, component name, cache key).
    func lookup(_ ref: String, base: URL?) -> (SpecValue, URL?, String?, String)? {
        let parts = ref.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let filePart = String(parts.first ?? "")
        let pointer = parts.count > 1 ? String(parts[1]) : ""
        var docURL = base
        if !filePart.isEmpty {
            if filePart.hasPrefix("http://") || filePart.hasPrefix("https://") {
                warn("Remote $ref not supported: \(ref)")
                return nil
            }
            guard let b = base, b.isFileURL || b.scheme == nil else {
                warn("Cannot resolve file $ref without a base file: \(ref)")
                return nil
            }
            docURL = URL(fileURLWithPath: filePart, relativeTo: b.deletingLastPathComponent()).standardizedFileURL
        }
        let key = Self.key(docURL)
        if documents[key] == nil, let docURL {
            do {
                documents[key] = try SpecValue.parse(try loadFile(docURL))
            } catch {
                warn("Could not load \(filePart): \(error)")
                return nil
            }
        }
        guard let doc = documents[key], let target = doc.pointer(pointer) else {
            warn("Unresolved $ref: \(ref)")
            return nil
        }
        let lastComponent = pointer.split(separator: "/").last.map(String.init)
            ?? docURL.map { $0.deletingPathExtension().lastPathComponent }
        let refName = lastComponent.map { ($0.removingPercentEncoding ?? $0).replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~") }
        return (target, docURL, refName, key + "#" + pointer)
    }

    // MARK: Schemas

    func schema(_ value: SpecValue, base: URL?, depth: Int = 0) -> Schema {
        if case .bool = value { return Schema() } // `true` / `false` schemas (3.1)
        guard depth < 64 else { return Schema() }
        if let ref = value["$ref"]?.string {
            guard let (target, targetBase, name, key) = lookup(ref, base: base) else { return Schema() }
            let resolved: Schema
            if let cached = schemaCache[key] {
                resolved = cached
            } else {
                let s = Schema()
                s.refName = name
                schemaCache[key] = s
                fill(s, from: target, base: targetBase, depth: depth + 1)
                if s.refName == nil { s.refName = name }
                resolved = s
            }
            // 3.1 allows keywords next to $ref (e.g. a description override).
            let siblings = (value.members ?? []).filter { $0.key != "$ref" }
            guard !siblings.isEmpty else { return resolved }
            let s = Schema()
            fill(s, from: .object(siblings), base: base, depth: depth + 1)
            s.mergeIn(resolved, otherPropertiesFirst: true)
            s.refName = resolved.refName
            return s
        }
        let s = Schema()
        fill(s, from: value, base: base, depth: depth + 1)
        return s
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func fill(_ s: Schema, from v: SpecValue, base: URL?, depth: Int) {
        func sub(_ x: SpecValue) -> Schema { schema(x, base: base, depth: depth) }
        func num(_ key: String) -> Double? { v[key]?.number }
        func int(_ key: String) -> Int? { v[key]?.int }

        if let target = v["$ref"]?.string, v.members?.count == 1 {
            // A schema that is itself only a reference (e.g. a $ref target that is a $ref).
            if let (t, tBase, name, _) = lookup(target, base: base) {
                if s.refName == nil { s.refName = name }
                fill(s, from: t, base: tBase, depth: depth + 1)
            }
            return
        }
        switch v["type"] {
        case .string(let t)?:
            if t == "null" { s.nullable = true } else { s.types = [t] }
        case .array(let ts)?:
            for t in ts.compactMap(\.string) {
                if t == "null" { s.nullable = true } else { s.types.append(t) }
            }
        default: break
        }
        if v["nullable"]?.bool == true { s.nullable = true }
        s.title = v["title"]?.string
        s.description = v["description"]?.string
        s.format = v["format"]?.string
        s.pattern = v["pattern"]?.string
        if let e = v["enum"]?.array {
            s.enumValues = e
            if e.contains(.null) { s.nullable = true }
        }
        s.enumDescriptions = enumDescriptions(v, values: s.enumValues ?? [])
        s.constValue = v["const"]
        s.defaultValue = v["default"]
        s.example = v["example"]
        if let ex = v["examples"]?.array { s.examples = ex }
        s.minimum = num("minimum")
        s.maximum = num("maximum")
        switch v["exclusiveMinimum"] {
        case .bool(true)?: s.exclusiveMinimum = s.minimum; s.minimum = nil
        case let x? where x.number != nil: s.exclusiveMinimum = x.number
        default: break
        }
        switch v["exclusiveMaximum"] {
        case .bool(true)?: s.exclusiveMaximum = s.maximum; s.maximum = nil
        case let x? where x.number != nil: s.exclusiveMaximum = x.number
        default: break
        }
        s.multipleOf = num("multipleOf")
        s.minLength = int("minLength")
        s.maxLength = int("maxLength")
        s.minItems = int("minItems")
        s.maxItems = int("maxItems")
        s.uniqueItems = v["uniqueItems"]?.bool ?? false
        s.minProperties = int("minProperties")
        s.maxProperties = int("maxProperties")
        s.readOnly = v["readOnly"]?.bool ?? false
        s.writeOnly = v["writeOnly"]?.bool ?? false
        s.deprecated = v["deprecated"]?.bool ?? false
        s.required = (v["required"]?.array ?? []).compactMap(\.string)
        for p in v["properties"]?.members ?? [] {
            s.properties.append(Schema.Property(name: p.key, schema: sub(p.value)))
        }
        switch v["additionalProperties"] {
        case .bool(false)?: s.additionalProperties = .forbidden
        case .bool(true)?, nil: s.additionalProperties = .allowed
        case let x?: s.additionalProperties = .schema(sub(x))
        }
        if let items = v["items"], items.array == nil { s.items = sub(items) }
        else if let prefix = v["prefixItems"]?.array?.first { s.items = sub(prefix) }
        s.oneOf = (v["oneOf"]?.array ?? []).map(sub)
        s.anyOf = (v["anyOf"]?.array ?? []).map(sub)
        if let d = v["discriminator"], let name = d["propertyName"]?.string {
            var mapping: [String: String] = [:]
            for m in d["mapping"]?.members ?? [] {
                if let ref = m.value.string { mapping[m.key] = ref.split(separator: "/").last.map(String.init) ?? ref }
            }
            s.discriminator = Schema.Discriminator(propertyName: name, mapping: mapping)
        }
        if let all = v["allOf"]?.array, !all.isEmpty {
            let acc = Schema()
            for part in all { acc.mergeIn(sub(part)) }
            s.mergeIn(acc, otherPropertiesFirst: true)
        }
    }

    func enumDescriptions(_ v: SpecValue, values: [SpecValue]) -> [String?] {
        for key in ["x-enum-descriptions", "x-enumDescriptions", "x-enum-varnames", "x-enumNames"] {
            switch v[key] {
            case .array(let a)?:
                return a.map { $0.isNull ? nil : $0.plainText }
            case .object(let map)?:
                return values.map { value in map.first { $0.key == value.plainText }?.value.plainText }
            default:
                continue
            }
        }
        return []
    }

    // MARK: Parameters, bodies, responses

    func parameters(_ value: SpecValue?, base: URL?) -> [OpenAPIParameter] {
        (value?.array ?? []).compactMap { raw in
            let (p, pBase, _) = deref(raw, base: base)
            guard let name = p["name"]?.string, let inRaw = p["in"]?.string else {
                warn("Parameter without name or location skipped")
                return nil
            }
            guard let location = OpenAPIParameter.Location(rawValue: inRaw) else {
                warn("Unknown parameter location '\(inRaw)' for \(name)")
                return nil
            }
            var style: ParameterStyle?
            if let st = p["style"]?.string {
                style = ParameterStyle(rawValue: st)
                if style == nil { warn("Unknown parameter style '\(st)' for \(name); using the default") }
            }
            var schema = p["schema"].map { self.schema($0, base: pBase) }
            var contentType: String?
            if schema == nil, let content = p["content"]?.members?.first {
                contentType = content.key
                schema = content.value["schema"].map { self.schema($0, base: pBase) }
            }
            return OpenAPIParameter(
                name: name, location: location,
                description: p["description"]?.string,
                required: p["required"]?.bool ?? false,
                deprecated: p["deprecated"]?.bool ?? false,
                schema: schema, style: style, explode: p["explode"]?.bool,
                allowReserved: p["allowReserved"]?.bool ?? false,
                example: p["example"], examples: examples(p["examples"], base: pBase),
                contentType: contentType)
        }
    }

    func examples(_ value: SpecValue?, base: URL?) -> [NamedExample] {
        (value?.members ?? []).map { m in
            let (e, _, _) = deref(m.value, base: base)
            return NamedExample(name: m.key, summary: e["summary"]?.string, description: e["description"]?.string,
                                value: e["value"], externalValue: e["externalValue"]?.string)
        }
    }

    func mediaTypes(_ value: SpecValue?, base: URL?) -> [OpenAPIMediaType] {
        (value?.members ?? []).map { m in
            OpenAPIMediaType(contentType: m.key,
                             schema: m.value["schema"].map { schema($0, base: base) },
                             example: m.value["example"],
                             examples: examples(m.value["examples"], base: base))
        }
    }

    // MARK: Servers & security

    func servers(_ value: SpecValue?, base: URL?) -> [OpenAPIServer] {
        (value?.array ?? []).compactMap { s in
            guard var url = s["url"]?.string else { return nil }
            if let base, base.scheme == "http" || base.scheme == "https", !url.contains("://"),
               let absolute = URL(string: url, relativeTo: base)?.absoluteString {
                url = absolute
            }
            let vars = (s["variables"]?.members ?? []).map { v in
                OpenAPIServer.Variable(name: v.key, defaultValue: v.value["default"]?.plainText ?? "",
                                       enumValues: (v.value["enum"]?.array ?? []).map(\.plainText),
                                       description: v.value["description"]?.string)
            }
            return OpenAPIServer(url: url, description: s["description"]?.string, variables: vars)
        }
    }

    func securityRequirements(_ value: SpecValue?) -> [SecurityRequirement]? {
        guard let list = value?.array else { return nil }
        return list.map { req in
            SecurityRequirement(entries: (req.members ?? []).map {
                SecurityRequirement.Entry(name: $0.key, scopes: ($0.value.array ?? []).compactMap(\.string))
            })
        }
    }

    func securityScheme(name: String, _ v: SpecValue) -> OpenAPISecurityScheme {
        let type = v["type"]?.string ?? ""
        let kind: OpenAPISecurityScheme.Kind
        switch type {
        case "http":
            kind = .http(scheme: v["scheme"]?.string ?? "bearer", bearerFormat: v["bearerFormat"]?.string)
        case "apiKey":
            kind = .apiKey(name: v["name"]?.string ?? name,
                           location: OpenAPIParameter.Location(rawValue: v["in"]?.string ?? "header") ?? .header)
        case "oauth2":
            kind = .oauth2(flows: (v["flows"]?.members ?? []).map { f in
                OAuthFlow(kind: f.key, authorizationURL: f.value["authorizationUrl"]?.string,
                          tokenURL: f.value["tokenUrl"]?.string, refreshURL: f.value["refreshUrl"]?.string,
                          scopes: f.value["scopes"]?.members ?? [])
            })
        case "openIdConnect":
            kind = .openIdConnect(url: v["openIdConnectUrl"]?.string ?? "")
        case "mutualTLS":
            kind = .mutualTLS
        default:
            kind = .unknown(type)
        }
        var extensions: [String: String] = [:]
        for m in v.members ?? [] where m.key.hasPrefix("x-") {
            if let s = m.value.string { extensions[m.key] = s } else if let b = m.value.bool { extensions[m.key] = b ? "true" : "false" }
            else if let list = m.value.array { extensions[m.key] = list.compactMap(\.string).joined(separator: " ") }
        }
        return OpenAPISecurityScheme(name: name, kind: kind, description: v["description"]?.string, extensions: extensions)
    }
}
