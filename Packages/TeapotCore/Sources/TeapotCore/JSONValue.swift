import Foundation

/// A JSON-like value. Script variables (`request.variables`, `client.global`) keep their
/// structure so arrays can drive loops and objects can be addressed with paths such as
/// `{{user.name}}` or `{{users[*].id}}`.
public enum JSONValue: Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    /// From a Foundation / JavaScriptCore object graph (`JSValue.toObject()`, `JSONSerialization`).
    public init(any value: Any?) {
        switch value {
        case nil, is NSNull: self = .null
        case let s as String: self = .string(s)
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue) } else { self = .number(n.doubleValue) }
        case let d as Date: self = .string(ISO8601DateFormatter().string(from: d))
        case let a as [Any]: self = .array(a.map { JSONValue(any: $0) })
        case let o as [String: Any]: self = .object(o.mapValues { JSONValue(any: $0) })
        default: self = .string(String(describing: value!))
        }
    }

    /// Parses JSON text; returns `nil` when it is not valid JSON.
    public init?(jsonText: String) {
        guard let data = jsonText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        self.init(any: obj)
    }

    /// Foundation representation (for `JSONSerialization` / `JSValue(object:in:)`).
    public var foundation: Any {
        switch self {
        case .null: NSNull()
        case .bool(let b): NSNumber(value: b)
        case .number(let d): NSNumber(value: d)
        case .string(let s): s
        case .array(let a): a.map(\.foundation)
        case .object(let o): o.mapValues(\.foundation)
        }
    }

    /// Compact JSON (object keys sorted for stable output).
    public var jsonText: String {
        switch self {
        case .string(let s):
            let data = (try? JSONSerialization.data(withJSONObject: s, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data()
            return String(decoding: data, as: UTF8.self)
        case .number, .bool, .null: return stringValue
        case .array, .object:
            let data = (try? JSONSerialization.data(withJSONObject: foundation, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
            return String(decoding: data, as: UTF8.self)
        }
    }

    /// The text substituted for `{{name}}`: strings as-is, integers without a fraction,
    /// arrays and objects as compact JSON.
    public var stringValue: String {
        switch self {
        case .null: "null"
        case .bool(let b): b ? "true" : "false"
        case .number(let d):
            if d.isFinite, d.rounded() == d, abs(d) < 1e15 { String(Int64(d)) } else { String(d) }
        case .string(let s): s
        case .array, .object: jsonText
        }
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { a } else { nil }
    }
}

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let d = try? c.decode(Double.self) { self = .number(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}

/// A small subset of JSONPath used inside `{{…}}`: `name`, `name.prop`, `name[0]`,
/// `name[*].prop`, `name['key.with.dots']`, optionally prefixed with `$.`.
/// A property applied to an array maps over its elements (so `{{users.name}}` and
/// `{{users[*].name}}` are the same list).
public enum VariablePath {
    enum Segment: Equatable { case key(String), index(Int), wildcard }

    /// Splits `users[*].name` into the root variable name and the remaining segments.
    static func parse(_ expression: String) -> (root: String, segments: [Segment])? {
        var s = Substring(expression.trimmingCharacters(in: .whitespaces))
        if s.hasPrefix("$.") { s = s.dropFirst(2) }
        guard !s.isEmpty, !s.hasPrefix("$") else { return nil }
        var segments: [Segment] = []
        var root: String?
        var current = ""
        func flushKey() {
            guard !current.isEmpty else { return }
            if root == nil { root = current } else { segments.append(.key(current)) }
            current = ""
        }
        var i = s.startIndex
        while i < s.endIndex {
            let ch = s[i]
            if ch == "." {
                flushKey()
                i = s.index(after: i)
            } else if ch == "[" {
                flushKey()
                guard let close = s[i...].firstIndex(of: "]") else { return nil }
                let inner = s[s.index(after: i)..<close].trimmingCharacters(in: .whitespaces)
                if inner == "*" {
                    segments.append(.wildcard)
                } else if let n = Int(inner) {
                    segments.append(.index(n))
                } else if inner.count >= 2, let q = inner.first, q == "'" || q == "\"", inner.last == q {
                    let key = String(inner.dropFirst().dropLast())
                    if root == nil { root = key } else { segments.append(.key(key)) }
                } else {
                    return nil
                }
                i = s.index(after: close)
            } else {
                current.append(ch)
                i = s.index(after: i)
            }
        }
        flushKey()
        guard let root else { return nil }
        return (root, segments)
    }

    /// Evaluates the path segments against `value`. `nil` when a key/index is missing.
    static func evaluate(_ segments: [Segment], on value: JSONValue) -> JSONValue? {
        var v = value
        for seg in segments {
            switch (seg, v) {
            case (.wildcard, .array): continue
            case (.wildcard, .object(let o)): v = .array(o.keys.sorted().compactMap { o[$0] })
            case (.index(let n), .array(let a)):
                let idx = n < 0 ? a.count + n : n
                guard a.indices.contains(idx) else { return nil }
                v = a[idx]
            case (.key(let k), .object(let o)):
                guard let next = o[k] else { return nil }
                v = next
            case (.key(let k), .array(let a)):
                let mapped = a.compactMap { el -> JSONValue? in
                    if case .object(let o) = el { return o[k] }
                    return nil
                }
                v = .array(mapped)
            default: return nil
            }
        }
        return v
    }

    /// Resolves `expression` against named structured variables (first dictionary wins).
    public static func resolve(_ expression: String, in scopes: [[String: JSONValue]]) -> JSONValue? {
        guard let (root, segments) = parse(expression) else { return nil }
        for scope in scopes {
            if let base = scope[root] { return evaluate(segments, on: base) }
        }
        return nil
    }
}
