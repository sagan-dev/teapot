import Foundation

/// One validation problem, located by a JSON path such as `$.items[0].sku`.
public struct SchemaIssue: Hashable, Sendable, CustomStringConvertible {
    public enum Kind: String, Hashable, Sendable {
        case type, required, enumeration, const, format, range, length, pattern
        case additionalProperty, items, uniqueItems, properties, oneOf, anyOf
    }

    public var path: [PathComponent]
    public var kind: Kind
    public var message: String

    public enum PathComponent: Hashable, Sendable {
        case key(String)
        case index(Int)
    }

    public init(path: [PathComponent], kind: Kind, message: String) {
        self.path = path
        self.kind = kind
        self.message = message
    }

    /// `$.items[0].sku`
    public var jsonPath: String {
        path.reduce("$") { acc, c in
            switch c {
            case .key(let k): acc + "." + k
            case .index(let i): acc + "[\(i)]"
            }
        }
    }

    /// The path in the form-field notation (`items[0].sku`) used by `OperationFormState`.
    public var fieldPath: String {
        var out = ""
        for c in path {
            switch c {
            case .key(let k): out += out.isEmpty ? k : "." + k
            case .index(let i): out += "[\(i)]"
            }
        }
        return out
    }

    public var description: String { "\(jsonPath): \(message)" }
}

/// Validates values against `Schema` — the JSON Schema subset OpenAPI uses: `type`
/// (+ nullable), `required`, `properties`, `additionalProperties`, `items`, `enum`, `const`,
/// basic `format`s, length/number/item limits, `pattern`, `oneOf` / `anyOf` (`allOf` is
/// merged by the parser). `{{placeholders}}` (`SpecValue.raw`) are not checked.
public struct SchemaValidator: Sendable {
    public enum Direction: Sendable {
        /// Validating a request: `readOnly` properties are not required.
        case request
        /// Validating a response: `writeOnly` properties are not required.
        case response
    }

    public var direction: Direction
    public var maxDepth = 48
    public var maxIssues = 100

    public init(direction: Direction = .response) {
        self.direction = direction
    }

    public func validate(_ value: SpecValue, against schema: Schema) -> [SchemaIssue] {
        var issues: [SchemaIssue] = []
        check(value, schema, path: [], depth: 0, into: &issues)
        return Array(issues.prefix(maxIssues))
    }

    public func isValid(_ value: SpecValue, against schema: Schema) -> Bool {
        validate(value, against: schema).isEmpty
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func check(_ value: SpecValue, _ s: Schema, path: [SchemaIssue.PathComponent], depth: Int, into issues: inout [SchemaIssue]) {
        guard depth < maxDepth, issues.count < maxIssues else { return }
        if case .raw = value { return }
        func add(_ kind: SchemaIssue.Kind, _ message: String) { issues.append(SchemaIssue(path: path, kind: kind, message: message)) }

        if value == .null {
            if s.nullable || (s.types.isEmpty && !s.hasAlternatives && s.enumValues == nil && s.constValue == nil) { return }
            if let e = s.enumValues, e.contains(.null) { return }
            if s.hasAlternatives, s.alternatives.contains(where: { $0.nullable }) { return }
            add(.type, "expected \(expectedTypes(s)), got null")
            return
        }

        // type
        if !s.types.isEmpty, !s.types.contains(where: { Self.matches(value, type: $0) }) {
            add(.type, "expected \(expectedTypes(s)), got \(value.typeName)")
            return
        }
        // enum / const
        if let e = s.enumValues, !e.contains(where: { Self.equal($0, value) }), !Self.isPlaceholder(value) {
            add(.enumeration, "\(value.json(pretty: false)) is not one of " + e.map { $0.json(pretty: false) }.joined(separator: ", "))
        }
        if let c = s.constValue, !Self.equal(c, value), !Self.isPlaceholder(value) {
            add(.const, "expected \(c.json(pretty: false))")
        }

        switch value {
        case .string(let str) where str.contains("{{"):
            break // `{{variable}}` placeholders are checked after substitution, not here
        case .string(let str):
            let length = str.count
            if let min = s.minLength, length < min { add(.length, "shorter than \(min) characters") }
            if let max = s.maxLength, length > max { add(.length, "longer than \(max) characters") }
            if let p = s.pattern, let re = try? NSRegularExpression(pattern: p),
               re.firstMatch(in: str, range: NSRange(str.startIndex..., in: str)) == nil {
                add(.pattern, "does not match \(p)")
            }
            if let f = s.format, let problem = Self.formatProblem(str, format: f) { add(.format, problem) }
        case .int, .double:
            let n = value.number ?? 0
            if let m = s.minimum, n < m { add(.range, "less than minimum \(SpecValue.format(m))") }
            if let m = s.maximum, n > m { add(.range, "greater than maximum \(SpecValue.format(m))") }
            if let m = s.exclusiveMinimum, n <= m { add(.range, "must be greater than \(SpecValue.format(m))") }
            if let m = s.exclusiveMaximum, n >= m { add(.range, "must be less than \(SpecValue.format(m))") }
            if let m = s.multipleOf, m > 0 {
                let q = n / m
                if abs(q - q.rounded()) > 1e-9 { add(.range, "not a multiple of \(SpecValue.format(m))") }
            }
            if let f = s.format {
                if f == "int32", let i = value.int, i < Int(Int32.min) || i > Int(Int32.max) { add(.format, "out of int32 range") }
            }
        case .array(let items):
            if let min = s.minItems, items.count < min { add(.items, "fewer than \(min) items") }
            if let max = s.maxItems, items.count > max { add(.items, "more than \(max) items") }
            if s.uniqueItems, Set(items).count != items.count { add(.uniqueItems, "items are not unique") }
            if let itemSchema = s.items {
                for (i, item) in items.enumerated() {
                    check(item, itemSchema, path: path + [.index(i)], depth: depth + 1, into: &issues)
                }
            }
        case .object(let members):
            let keys = Set(members.map(\.key))
            for r in s.required where !keys.contains(r) {
                let prop = s.property(r)
                if direction == .request, prop?.readOnly == true { continue }
                if direction == .response, prop?.writeOnly == true { continue }
                issues.append(SchemaIssue(path: path + [.key(r)], kind: .required, message: "required property is missing"))
            }
            if let min = s.minProperties, members.count < min { add(.properties, "fewer than \(min) properties") }
            if let max = s.maxProperties, members.count > max { add(.properties, "more than \(max) properties") }
            for m in members {
                if let ps = s.property(m.key) {
                    check(m.value, ps, path: path + [.key(m.key)], depth: depth + 1, into: &issues)
                } else {
                    switch s.additionalProperties {
                    case .allowed: break
                    case .forbidden:
                        // With oneOf/anyOf the alternatives declare the properties.
                        if !s.hasAlternatives {
                            issues.append(SchemaIssue(path: path + [.key(m.key)], kind: .additionalProperty, message: "property is not allowed"))
                        }
                    case .schema(let extra):
                        check(m.value, extra, path: path + [.key(m.key)], depth: depth + 1, into: &issues)
                    }
                }
            }
        default:
            break
        }

        // oneOf / anyOf
        if s.hasAlternatives {
            let alternatives = s.alternatives
            // A discriminator picks the alternative directly.
            if let d = s.discriminator, let tag = value[d.propertyName]?.string {
                let name = d.mapping[tag] ?? tag
                if let alt = alternatives.first(where: { $0.refName == name }) {
                    check(value, alt, path: path, depth: depth + 1, into: &issues)
                    return
                }
                add(s.oneOf.isEmpty ? .anyOf : .oneOf, "unknown \(d.propertyName) \"\(tag)\"")
                return
            }
            var results: [[SchemaIssue]] = []
            for alt in alternatives {
                var sub: [SchemaIssue] = []
                check(value, alt, path: path, depth: depth + 1, into: &sub)
                results.append(sub)
            }
            let passing = results.filter(\.isEmpty).count
            if !s.oneOf.isEmpty {
                if passing == 0 {
                    // Report the problems of the closest alternative.
                    issues += results.min { $0.count < $1.count } ?? []
                } else if passing > 1 {
                    add(.oneOf, "matches \(passing) alternatives of oneOf (exactly one expected)")
                }
            } else if passing == 0 {
                issues += results.min { $0.count < $1.count } ?? []
            }
        }
    }

    private func expectedTypes(_ s: Schema) -> String {
        if s.types.isEmpty { return "a value" }
        return s.types.joined(separator: " or ") + (s.nullable ? " or null" : "")
    }

    static func isPlaceholder(_ value: SpecValue) -> Bool { value.string?.contains("{{") == true }

    static func matches(_ value: SpecValue, type: String) -> Bool {
        switch type {
        case "string": if case .string = value { return true }
        case "integer": return value.typeName == "integer"
        case "number": return value.number != nil
        case "boolean": if case .bool = value { return true }
        case "array": if case .array = value { return true }
        case "object": if case .object = value { return true }
        case "null": return value == .null
        default: return true
        }
        return false
    }

    /// Numeric equality across int/double, structural otherwise (object key order ignored).
    static func equal(_ a: SpecValue, _ b: SpecValue) -> Bool {
        if let x = a.number, let y = b.number { return x == y }
        switch (a, b) {
        case (.object(let x), .object(let y)):
            guard x.count == y.count else { return false }
            return x.allSatisfy { m in y.first { $0.key == m.key }.map { equal(m.value, $0.value) } ?? false }
        case (.array(let x), .array(let y)):
            return x.count == y.count && zip(x, y).allSatisfy { equal($0, $1) }
        default:
            return a == b
        }
    }

    private static let uuidRE = try! NSRegularExpression(pattern: "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
    private static let emailRE = try! NSRegularExpression(pattern: "^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$")
    private static let dateRE = try! NSRegularExpression(pattern: "^\\d{4}-\\d{2}-\\d{2}$")
    private static let dateTimeRE = try! NSRegularExpression(
        pattern: "^\\d{4}-\\d{2}-\\d{2}[Tt ]\\d{2}:\\d{2}:\\d{2}(\\.\\d+)?([Zz]|[+-]\\d{2}:\\d{2})$")
    private static let ipv4RE = try! NSRegularExpression(pattern: "^((25[0-5]|2[0-4]\\d|1?\\d?\\d)\\.){3}(25[0-5]|2[0-4]\\d|1?\\d?\\d)$")

    /// Basic checks for common formats; unknown formats always pass.
    public static func formatProblem(_ s: String, format: String) -> String? {
        func test(_ re: NSRegularExpression) -> Bool { re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
        switch format {
        case "uuid": return test(uuidRE) ? nil : "not a valid UUID"
        case "email", "idn-email": return test(emailRE) ? nil : "not a valid e-mail address"
        case "date": return test(dateRE) ? nil : "not a date (YYYY-MM-DD)"
        case "date-time": return test(dateTimeRE) ? nil : "not an RFC 3339 date-time"
        case "ipv4": return test(ipv4RE) ? nil : "not an IPv4 address"
        case "uri", "url":
            guard let u = URL(string: s), u.scheme != nil else { return "not an absolute URI" }
            return nil
        default: return nil
        }
    }
}
