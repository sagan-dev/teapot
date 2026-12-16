import Foundation
import Yams

/// One key/value pair of an ordered object.
public struct SpecMember: Hashable, Sendable {
    public var key: String
    public var value: SpecValue

    public init(_ key: String, _ value: SpecValue) {
        self.key = key
        self.value = value
    }
}

/// A JSON/YAML value that keeps object key order (OpenAPI property order matters for
/// forms and examples) and distinguishes integers from floating-point numbers.
public enum SpecValue: Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([SpecValue])
    case object([SpecMember])
    /// Emitted verbatim when printed as JSON — used for `{{variable}}` placeholders in
    /// number/boolean fields of generated request bodies.
    case raw(String)

    // MARK: Accessors

    public subscript(key: String) -> SpecValue? {
        guard case .object(let members) = self else { return nil }
        return members.first { $0.key == key }?.value
    }

    public var members: [SpecMember]? { if case .object(let m) = self { m } else { nil } }
    public var array: [SpecValue]? { if case .array(let a) = self { a } else { nil } }
    public var string: String? { if case .string(let s) = self { s } else { nil } }
    public var bool: Bool? { if case .bool(let b) = self { b } else { nil } }
    public var isNull: Bool { self == .null }

    public var int: Int? {
        switch self {
        case .int(let i): i
        case .double(let d) where d.rounded() == d && abs(d) < 9e15: Int(d)
        default: nil
        }
    }

    public var number: Double? {
        switch self {
        case .int(let i): Double(i)
        case .double(let d): d
        default: nil
        }
    }

    /// The JSON Schema type name of the value (`integer` for whole numbers).
    public var typeName: String {
        switch self {
        case .null: "null"
        case .bool: "boolean"
        case .int: "integer"
        case .double(let d): d.rounded() == d && d.isFinite ? "integer" : "number"
        case .string: "string"
        case .array: "array"
        case .object: "object"
        case .raw: "placeholder"
        }
    }

    /// Text for parameters and form fields: strings as-is, numbers without a needless `.0`.
    public var plainText: String {
        switch self {
        case .null: "null"
        case .bool(let b): b ? "true" : "false"
        case .int(let i): String(i)
        case .double(let d): Self.format(d)
        case .string(let s): s
        case .raw(let r): r
        case .array, .object: json(pretty: false)
        }
    }

    public static func format(_ d: Double) -> String {
        if d.rounded() == d, abs(d) < 1e15 { return String(Int(d)) }
        return String(d)
    }

    /// JSON pointer (`/components/schemas/Order`, `~1` = `/`, `~0` = `~`, percent-decoded).
    public func pointer(_ pointer: String) -> SpecValue? {
        var p = pointer
        if p.hasPrefix("#") { p.removeFirst() }
        if p.isEmpty { return self }
        guard p.hasPrefix("/") else { return nil }
        var current = self
        for raw in p.dropFirst().split(separator: "/", omittingEmptySubsequences: false) {
            let token = (String(raw).removingPercentEncoding ?? String(raw))
                .replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
            switch current {
            case .object:
                guard let next = current[token] else { return nil }
                current = next
            case .array(let a):
                guard let i = Int(token), a.indices.contains(i) else { return nil }
                current = a[i]
            default:
                return nil
            }
        }
        return current
    }

    // MARK: Printing

    /// JSON text. `pretty` uses 2-space indentation and keeps key order.
    public func json(pretty: Bool = true, indent: String = "  ") -> String {
        var out = ""
        write(to: &out, pretty: pretty, indent: indent, level: 0)
        return out
    }

    private func write(to out: inout String, pretty: Bool, indent: String, level: Int) {
        switch self {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .int(let i): out += String(i)
        case .double(let d): out += d.isFinite ? Self.format(d) : "null"
        case .string(let s): out += Self.quote(s)
        case .raw(let r): out += r
        case .array(let items):
            if items.isEmpty { out += "[]"; return }
            out += "["
            for (i, item) in items.enumerated() {
                if i > 0 { out += "," }
                if pretty { out += "\n" + String(repeating: indent, count: level + 1) }
                item.write(to: &out, pretty: pretty, indent: indent, level: level + 1)
            }
            if pretty { out += "\n" + String(repeating: indent, count: level) }
            out += "]"
        case .object(let members):
            if members.isEmpty { out += "{}"; return }
            out += "{"
            for (i, m) in members.enumerated() {
                if i > 0 { out += "," }
                if pretty { out += "\n" + String(repeating: indent, count: level + 1) }
                out += Self.quote(m.key) + (pretty ? ": " : ":")
                m.value.write(to: &out, pretty: pretty, indent: indent, level: level + 1)
            }
            if pretty { out += "\n" + String(repeating: indent, count: level) }
            out += "}"
        }
    }

    public static func quote(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }

    // MARK: Conversions

    /// Converts to the untyped `JSONValue` used by scripts.
    public var jsonValue: JSONValue {
        switch self {
        case .null: .null
        case .bool(let b): .bool(b)
        case .int(let i): .number(Double(i))
        case .double(let d): .number(d)
        case .string(let s), .raw(let s): .string(s)
        case .array(let a): .array(a.map(\.jsonValue))
        case .object(let m): .object(Dictionary(m.map { ($0.key, $0.value.jsonValue) }, uniquingKeysWith: { _, b in b }))
        }
    }
}

// MARK: - Parsing

public struct SpecParseError: Error, Hashable, Sendable, CustomStringConvertible {
    public var message: String
    public var line: Int?

    public init(_ message: String, line: Int? = nil) {
        self.message = message
        self.line = line
    }

    public var description: String { line.map { "Line \($0): \(message)" } ?? message }
}

extension SpecValue {
    /// JSON when the text starts with `{` or `[`, YAML otherwise.
    public static func parse(_ text: String) throws -> SpecValue {
        let first = text.unicodeScalars.first { !CharacterSet.whitespacesAndNewlines.contains($0) && $0 != "\u{FEFF}" }
        if first == "{" || first == "[" { return try parseJSON(text) }
        return try parseYAML(text)
    }

    /// Strict JSON (RFC 8259) keeping key order.
    public static func parseJSON(_ text: String) throws -> SpecValue {
        var parser = JSONTextParser(Array(text.utf8))
        return try parser.parseDocument()
    }

    /// YAML 1.2 (core schema for plain scalars), via Yams/libyaml.
    public static func parseYAML(_ text: String) throws -> SpecValue {
        do {
            guard let node = try Yams.compose(yaml: text, .basic) else { return .null }
            return try convert(node, depth: 0)
        } catch let error as SpecParseError {
            throw error
        } catch let error as YamlError {
            throw SpecParseError("YAML: \(error)")
        } catch {
            throw SpecParseError("YAML: \(error)")
        }
    }

    private static func convert(_ node: Node, depth: Int) throws -> SpecValue {
        guard depth < 512 else { throw SpecParseError("YAML is nested too deeply") }
        switch node {
        case .scalar(let s):
            if s.style != .plain { return .string(s.string) }
            return plainScalar(s.string)
        case .mapping(let m):
            var members: [SpecMember] = []
            for (k, v) in m {
                let key: String
                if case .scalar(let ks) = k { key = ks.string } else { key = try convert(k, depth: depth + 1).plainText }
                if key == "<<" { // merge key
                    if case .object(let inner) = try convert(v, depth: depth + 1) {
                        for im in inner where !members.contains(where: { $0.key == im.key }) { members.append(im) }
                    }
                    continue
                }
                let value = try convert(v, depth: depth + 1)
                if let i = members.firstIndex(where: { $0.key == key }) { members[i].value = value } else { members.append(SpecMember(key, value)) }
            }
            return .object(members)
        case .sequence(let seq):
            return .array(try seq.map { try convert($0, depth: depth + 1) })
        case .alias:
            return .null
        }
    }

    /// YAML 1.2 core schema resolution (so `yes`/`no`/`on` stay strings, unlike YAML 1.1).
    static func plainScalar(_ s: String) -> SpecValue {
        switch s {
        case "", "~", "null", "Null", "NULL": return .null
        case "true", "True", "TRUE": return .bool(true)
        case "false", "False", "FALSE": return .bool(false)
        case ".inf", ".Inf", ".INF", "+.inf", "+.Inf", "+.INF": return .double(.infinity)
        case "-.inf", "-.Inf", "-.INF": return .double(-.infinity)
        case ".nan", ".NaN", ".NAN": return .double(.nan)
        default: break
        }
        let body = s.hasPrefix("-") || s.hasPrefix("+") ? s.dropFirst() : Substring(s)
        if !body.isEmpty, body.allSatisfy(\.isASCII) {
            if body.allSatisfy(\.isNumber) {
                if let i = Int(s.hasPrefix("+") ? String(body) : s) { return .int(i) }
                if let d = Double(s) { return .double(d) }
            }
            if body.hasPrefix("0x"), let i = Int(body.dropFirst(2), radix: 16) { return .int(s.hasPrefix("-") ? -i : i) }
            if body.hasPrefix("0o"), let i = Int(body.dropFirst(2), radix: 8) { return .int(s.hasPrefix("-") ? -i : i) }
            let floatChars = Set("0123456789.eE+-")
            if body.contains(where: \.isNumber), body.allSatisfy({ floatChars.contains($0) }),
               body.first != "e", body.first != "E", let d = Double(s) {
                return .double(d)
            }
        }
        return .string(s)
    }
}

/// Byte-level JSON parser (keeps key order, tracks lines for errors).
private struct JSONTextParser {
    let bytes: [UInt8]
    var i = 0
    var line = 1

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { i = 3 }
    }

    mutating func parseDocument() throws -> SpecValue {
        skipWhitespace()
        let v = try parseValue(depth: 0)
        skipWhitespace()
        guard i == bytes.count else { throw error("Unexpected text after the JSON value") }
        return v
    }

    func error(_ message: String) -> SpecParseError { SpecParseError("JSON: \(message)", line: line) }

    mutating func skipWhitespace() {
        while i < bytes.count {
            switch bytes[i] {
            case 0x0A: line += 1; i += 1
            case 0x20, 0x09, 0x0D: i += 1
            default: return
            }
        }
    }

    mutating func parseValue(depth: Int) throws -> SpecValue {
        guard depth < 512 else { throw error("Nested too deeply") }
        guard i < bytes.count else { throw error("Unexpected end of input") }
        switch bytes[i] {
        case UInt8(ascii: "{"): return try parseObject(depth: depth)
        case UInt8(ascii: "["): return try parseArray(depth: depth)
        case UInt8(ascii: "\""): return .string(try parseString())
        case UInt8(ascii: "t"): try literal("true"); return .bool(true)
        case UInt8(ascii: "f"): try literal("false"); return .bool(false)
        case UInt8(ascii: "n"): try literal("null"); return .null
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return try parseNumber()
        default: throw error("Unexpected character '\(Character(UnicodeScalar(bytes[i])))'")
        }
    }

    mutating func literal(_ word: String) throws {
        let w = Array(word.utf8)
        guard i + w.count <= bytes.count, Array(bytes[i..<i + w.count]) == w else { throw error("Invalid literal") }
        i += w.count
    }

    mutating func parseObject(depth: Int) throws -> SpecValue {
        i += 1
        var members: [SpecMember] = []
        skipWhitespace()
        if i < bytes.count, bytes[i] == UInt8(ascii: "}") { i += 1; return .object([]) }
        while true {
            skipWhitespace()
            guard i < bytes.count, bytes[i] == UInt8(ascii: "\"") else { throw error("Expected a property name") }
            let key = try parseString()
            skipWhitespace()
            guard i < bytes.count, bytes[i] == UInt8(ascii: ":") else { throw error("Expected ':'") }
            i += 1
            skipWhitespace()
            let value = try parseValue(depth: depth + 1)
            if let k = members.firstIndex(where: { $0.key == key }) { members[k].value = value } else { members.append(SpecMember(key, value)) }
            skipWhitespace()
            guard i < bytes.count else { throw error("Unterminated object") }
            if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
            if bytes[i] == UInt8(ascii: "}") { i += 1; return .object(members) }
            throw error("Expected ',' or '}'")
        }
    }

    mutating func parseArray(depth: Int) throws -> SpecValue {
        i += 1
        var items: [SpecValue] = []
        skipWhitespace()
        if i < bytes.count, bytes[i] == UInt8(ascii: "]") { i += 1; return .array([]) }
        while true {
            skipWhitespace()
            items.append(try parseValue(depth: depth + 1))
            skipWhitespace()
            guard i < bytes.count else { throw error("Unterminated array") }
            if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
            if bytes[i] == UInt8(ascii: "]") { i += 1; return .array(items) }
            throw error("Expected ',' or ']'")
        }
    }

    mutating func parseString() throws -> String {
        i += 1
        var buffer: [UInt8] = []
        while i < bytes.count {
            let c = bytes[i]
            if c == UInt8(ascii: "\"") { i += 1; return String(decoding: buffer, as: UTF8.self) }
            if c == UInt8(ascii: "\\") {
                i += 1
                guard i < bytes.count else { break }
                let e = bytes[i]
                i += 1
                switch e {
                case UInt8(ascii: "\""): buffer.append(0x22)
                case UInt8(ascii: "\\"): buffer.append(0x5C)
                case UInt8(ascii: "/"): buffer.append(0x2F)
                case UInt8(ascii: "b"): buffer.append(0x08)
                case UInt8(ascii: "f"): buffer.append(0x0C)
                case UInt8(ascii: "n"): buffer.append(0x0A)
                case UInt8(ascii: "r"): buffer.append(0x0D)
                case UInt8(ascii: "t"): buffer.append(0x09)
                case UInt8(ascii: "u"):
                    var scalar = try hex4()
                    if (0xD800...0xDBFF).contains(scalar), i + 1 < bytes.count,
                       bytes[i] == UInt8(ascii: "\\"), bytes[i + 1] == UInt8(ascii: "u") {
                        i += 2
                        let low = try hex4()
                        scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
                    }
                    let u = UnicodeScalar(scalar) ?? "\u{FFFD}"
                    buffer.append(contentsOf: Array(String(Character(u)).utf8))
                default: throw error("Invalid escape")
                }
                continue
            }
            if c < 0x20 { throw error("Control character in string") }
            buffer.append(c)
            i += 1
        }
        throw error("Unterminated string")
    }

    mutating func hex4() throws -> UInt32 {
        guard i + 4 <= bytes.count, let v = UInt32(String(decoding: bytes[i..<i + 4], as: UTF8.self), radix: 16) else {
            throw error("Invalid \\u escape")
        }
        i += 4
        return v
    }

    mutating func parseNumber() throws -> SpecValue {
        let start = i
        var isFloat = false
        if bytes[i] == UInt8(ascii: "-") { i += 1 }
        while i < bytes.count {
            let c = bytes[i]
            if (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(c) { i += 1; continue }
            if c == UInt8(ascii: ".") || c == UInt8(ascii: "e") || c == UInt8(ascii: "E") || c == UInt8(ascii: "+") || c == UInt8(ascii: "-") {
                isFloat = true; i += 1; continue
            }
            break
        }
        let text = String(decoding: bytes[start..<i], as: UTF8.self)
        if !isFloat, let n = Int(text) { return .int(n) }
        guard let d = Double(text) else { throw error("Invalid number \(text)") }
        return .double(d)
    }
}
