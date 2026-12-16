import Foundation

/// A half-open range of UTF-16 offsets into a GraphQL source (maps 1:1 onto `NSRange`).
public struct GQLSpan: Hashable, Sendable {
    public var start: Int
    public var end: Int

    public init(_ start: Int, _ end: Int) {
        self.start = start
        self.end = max(start, end)
    }

    public var length: Int { end - start }
    public var nsRange: NSRange { NSRange(location: start, length: length) }
    public func contains(_ offset: Int) -> Bool { offset >= start && offset <= end }
    public static let zero = GQLSpan(0, 0)
}

/// A 1-based line/column position, as in GraphQL error `locations` (columns in UTF-16 units).
public struct GQLLocation: Hashable, Sendable, Codable {
    public var line: Int
    public var column: Int

    public init(line: Int, column: Int) {
        self.line = line
        self.column = column
    }
}

/// Source text with fast offset ↔ line/column conversion.
public struct GQLSource: Sendable {
    public let text: String
    let units: [UInt16]
    let lineStarts: [Int]

    public init(_ text: String) {
        self.text = text
        units = Array(text.utf16)
        var starts = [0]
        var i = 0
        while i < units.count {
            let c = units[i]
            if c == 0x0A {
                starts.append(i + 1)
            } else if c == 0x0D {
                if i + 1 < units.count, units[i + 1] == 0x0A { i += 1 }
                starts.append(i + 1)
            }
            i += 1
        }
        lineStarts = starts
    }

    public var length: Int { units.count }

    public func location(of offset: Int) -> GQLLocation {
        let o = min(max(0, offset), units.count)
        var lo = 0, hi = lineStarts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if lineStarts[mid] <= o { lo = mid } else { hi = mid - 1 }
        }
        return GQLLocation(line: lo + 1, column: o - lineStarts[lo] + 1)
    }

    /// UTF-16 offset of a 1-based line/column (clamped to the source).
    public func offset(of location: GQLLocation) -> Int {
        let line = min(max(1, location.line), lineStarts.count)
        let start = lineStarts[line - 1]
        let lineEnd = line < lineStarts.count ? lineStarts[line] : units.count
        return min(start + max(0, location.column - 1), lineEnd)
    }

    public func substring(_ span: GQLSpan) -> String {
        let s = max(0, min(span.start, units.count)), e = max(s, min(span.end, units.count))
        return String(decoding: units[s..<e], as: UTF16.self)
    }
}

public struct GQLDiagnostic: Hashable, Sendable, Identifiable, CustomStringConvertible {
    public enum Severity: String, Hashable, Sendable { case error, warning }
    public var severity: Severity
    public var message: String
    public var span: GQLSpan
    /// Short rule identifier (e.g. `FieldsOnCorrectType`).
    public var rule: String

    public init(_ severity: Severity, _ message: String, span: GQLSpan, rule: String = "Syntax") {
        self.severity = severity
        self.message = message
        self.span = span
        self.rule = rule
    }

    public var id: String { "\(span.start):\(span.end):\(rule):\(message)" }
    public var description: String { "\(severity.rawValue): \(message)" }
}

public struct GQLToken: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        case eof, bang, dollar, amp, parenL, parenR, spread, colon, equals, at
        case bracketL, bracketR, braceL, pipe, braceR
        case name, int, float, string, blockString, comment
        /// `{{variable}}` of the `.http` file — substituted before sending.
        case template
        case invalid
    }

    public var kind: Kind
    public var span: GQLSpan
    /// Names, numbers and comment text as written; strings decoded (escapes, block-string dedent).
    public var value: String

    public var isPunctuator: Bool {
        switch kind {
        case .bang, .dollar, .amp, .parenL, .parenR, .spread, .colon, .equals, .at, .bracketL, .bracketR, .braceL, .pipe, .braceR: true
        default: false
        }
    }
}

/// GraphQL lexer (October 2021 spec + current draft): ignores whitespace, commas and BOM,
/// keeps comments as tokens (filtered by the parser), decodes strings (`\uXXXX`, surrogate
/// pairs, `\u{…}`) and block strings (common-indent removal). Errors never stop lexing.
public struct GQLLexer {
    let u: [UInt16]
    var pos = 0
    public private(set) var diagnostics: [GQLDiagnostic] = []

    public init(_ source: GQLSource) { u = source.units }
    public init(_ text: String) { u = Array(text.utf16) }

    /// All tokens including comments, ending with `.eof`.
    public static func tokenize(_ text: String) -> (tokens: [GQLToken], diagnostics: [GQLDiagnostic]) {
        var lexer = GQLLexer(text)
        var tokens: [GQLToken] = []
        while true {
            let t = lexer.next()
            tokens.append(t)
            if t.kind == .eof { break }
        }
        return (tokens, lexer.diagnostics)
    }

    private func peek(_ k: Int = 0) -> UInt16? { pos + k < u.count ? u[pos + k] : nil }

    static func isNameStart(_ c: UInt16) -> Bool { (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F }
    static func isNameContinue(_ c: UInt16) -> Bool { isNameStart(c) || isDigit(c) }
    static func isDigit(_ c: UInt16) -> Bool { c >= 0x30 && c <= 0x39 }

    private mutating func error(_ message: String, _ start: Int, _ end: Int) {
        diagnostics.append(GQLDiagnostic(.error, message, span: GQLSpan(start, max(end, start + 1))))
    }

    public mutating func next() -> GQLToken {
        // Ignored tokens.
        while let c = peek() {
            if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x2C || c == 0xFEFF { pos += 1 } else { break }
        }
        let start = pos
        guard let c = peek() else { return GQLToken(kind: .eof, span: GQLSpan(pos, pos), value: "") }

        func single(_ kind: GQLToken.Kind) -> GQLToken {
            pos += 1
            return GQLToken(kind: kind, span: GQLSpan(start, pos), value: String(UnicodeScalar(UInt8(c))))
        }

        switch c {
        case 0x23: // # comment
            while let d = peek(), d != 0x0A, d != 0x0D { pos += 1 }
            return GQLToken(kind: .comment, span: GQLSpan(start, pos), value: String(decoding: u[(start + 1)..<pos], as: UTF16.self))
        case 0x21: return single(.bang)
        case 0x24: return single(.dollar)
        case 0x26: return single(.amp)
        case 0x28: return single(.parenL)
        case 0x29: return single(.parenR)
        case 0x3A: return single(.colon)
        case 0x3D: return single(.equals)
        case 0x40: return single(.at)
        case 0x5B: return single(.bracketL)
        case 0x5D: return single(.bracketR)
        case 0x7C: return single(.pipe)
        case 0x7D: return single(.braceR)
        case 0x7B:
            if peek(1) == 0x7B, let t = template(start) { return t }
            return single(.braceL)
        case 0x2E:
            if peek(1) == 0x2E, peek(2) == 0x2E {
                pos += 3
                return GQLToken(kind: .spread, span: GQLSpan(start, pos), value: "...")
            }
            pos += 1
            while peek() == 0x2E { pos += 1 }
            error("Unexpected '.' (did you mean '...'?)", start, pos)
            return GQLToken(kind: .invalid, span: GQLSpan(start, pos), value: ".")
        case 0x22:
            if peek(1) == 0x22, peek(2) == 0x22 { return blockString(start) }
            return string(start)
        default:
            if Self.isNameStart(c) {
                while let d = peek(), Self.isNameContinue(d) { pos += 1 }
                return GQLToken(kind: .name, span: GQLSpan(start, pos), value: String(decoding: u[start..<pos], as: UTF16.self))
            }
            if Self.isDigit(c) || c == 0x2D { return number(start) }
            // Unknown character: consume one scalar (a surrogate pair counts as one).
            pos += (c >= 0xD800 && c <= 0xDBFF && pos + 1 < u.count) ? 2 : 1
            let text = String(decoding: u[start..<pos], as: UTF16.self)
            error("Unexpected character \(Self.describe(text))", start, pos)
            return GQLToken(kind: .invalid, span: GQLSpan(start, pos), value: text)
        }
    }

    static func describe(_ text: String) -> String {
        guard let s = text.unicodeScalars.first else { return "<EOF>" }
        if s.value < 0x20 || s.value == 0x7F { return String(format: "U+%04X", s.value) }
        return "\"\(text)\""
    }

    /// `{{name}}` on one line — a `.http` template variable.
    private mutating func template(_ start: Int) -> GQLToken? {
        var j = start + 2
        while j + 1 < u.count {
            if u[j] == 0x0A || u[j] == 0x0D { return nil }
            if u[j] == 0x7D, u[j + 1] == 0x7D {
                let name = String(decoding: u[(start + 2)..<j], as: UTF16.self).trimmingCharacters(in: .whitespaces)
                pos = j + 2
                return GQLToken(kind: .template, span: GQLSpan(start, pos), value: name)
            }
            j += 1
        }
        return nil
    }

    private mutating func number(_ start: Int) -> GQLToken {
        var isFloat = false
        if peek() == 0x2D { pos += 1 }
        if peek() == 0x30 {
            pos += 1
            if let d = peek(), Self.isDigit(d) {
                error("Invalid number, unexpected digit after 0", pos, pos + 1)
                while let d = peek(), Self.isDigit(d) { pos += 1 }
            }
        } else if let d = peek(), Self.isDigit(d) {
            while let d = peek(), Self.isDigit(d) { pos += 1 }
        } else {
            error("Invalid number, expected digit but got \(peek().map { Self.describe(String(decoding: [$0], as: UTF16.self)) } ?? "<EOF>")", pos, pos + 1)
            return GQLToken(kind: .invalid, span: GQLSpan(start, pos), value: "-")
        }
        if peek() == 0x2E, let d = peek(1), Self.isDigit(d) {
            isFloat = true
            pos += 1
            while let d = peek(), Self.isDigit(d) { pos += 1 }
        } else if peek() == 0x2E {
            isFloat = true
            pos += 1
            error("Invalid number, expected digit after '.'", pos - 1, pos)
        }
        if peek() == 0x65 || peek() == 0x45 {
            isFloat = true
            pos += 1
            if peek() == 0x2B || peek() == 0x2D { pos += 1 }
            if let d = peek(), Self.isDigit(d) {
                while let d = peek(), Self.isDigit(d) { pos += 1 }
            } else {
                error("Invalid number, expected digit in exponent", pos, pos + 1)
            }
        }
        // A number must not be directly followed by a name start or '.'.
        if let d = peek(), d == 0x2E || Self.isNameStart(d) {
            let bad = pos
            while let d = peek(), Self.isNameContinue(d) || d == 0x2E { pos += 1 }
            error("Invalid number, unexpected \(Self.describe(String(decoding: [u[bad]], as: UTF16.self)))", bad, pos)
        }
        return GQLToken(kind: isFloat ? .float : .int, span: GQLSpan(start, pos), value: String(decoding: u[start..<pos], as: UTF16.self))
    }

    private mutating func string(_ start: Int) -> GQLToken {
        pos += 1
        var scalars = String.UnicodeScalarView()
        while let c = peek() {
            if c == 0x22 {
                pos += 1
                return GQLToken(kind: .string, span: GQLSpan(start, pos), value: String(scalars))
            }
            if c == 0x0A || c == 0x0D { break }
            if c == 0x5C {
                let escStart = pos
                pos += 1
                guard let e = peek() else { break }
                pos += 1
                switch e {
                case 0x22: scalars.append("\"")
                case 0x5C: scalars.append("\\")
                case 0x2F: scalars.append("/")
                case 0x62: scalars.append("\u{08}")
                case 0x66: scalars.append("\u{0C}")
                case 0x6E: scalars.append("\n")
                case 0x72: scalars.append("\r")
                case 0x74: scalars.append("\t")
                case 0x75: // u
                    if let scalar = unicodeEscape(escStart) { scalars.append(scalar) }
                default:
                    error("Invalid character escape sequence: \"\\\(String(decoding: [e], as: UTF16.self))\"", escStart, pos)
                }
                continue
            }
            if c < 0x20, c != 0x09 {
                error("Invalid character within String: \(Self.describe(String(decoding: [c], as: UTF16.self)))", pos, pos + 1)
                pos += 1
                continue
            }
            // Copy one scalar (surrogate pairs from the source text).
            if c >= 0xD800 && c <= 0xDBFF, let lo = peek(1), lo >= 0xDC00 && lo <= 0xDFFF {
                let v = 0x10000 + ((UInt32(c) - 0xD800) << 10) + (UInt32(lo) - 0xDC00)
                if let s = Unicode.Scalar(v) { scalars.append(s) }
                pos += 2
            } else {
                if let s = Unicode.Scalar(UInt32(c)) { scalars.append(s) }
                pos += 1
            }
        }
        error("Unterminated string", start, pos)
        return GQLToken(kind: .string, span: GQLSpan(start, pos), value: String(scalars))
    }

    /// After `\u`: `XXXX` (with surrogate pairs `😀`) or `{X…}` (current draft).
    private mutating func unicodeEscape(_ escStart: Int) -> Unicode.Scalar? {
        func hex(_ c: UInt16) -> UInt32? {
            switch c {
            case 0x30...0x39: UInt32(c - 0x30)
            case 0x41...0x46: UInt32(c - 0x41 + 10)
            case 0x61...0x66: UInt32(c - 0x61 + 10)
            default: nil
            }
        }
        func readFixed() -> UInt32? {
            guard pos + 4 <= u.count else { return nil }
            var v: UInt32 = 0
            for k in 0..<4 { guard let h = hex(u[pos + k]) else { return nil }; v = v * 16 + h }
            pos += 4
            return v
        }
        if peek() == 0x7B {
            var j = pos + 1
            var v: UInt32 = 0
            var digits = 0
            while j < u.count, let h = hex(u[j]) { v = v &* 16 &+ h; digits += 1; j += 1; if digits > 8 { break } }
            if j < u.count, u[j] == 0x7D, digits > 0, digits <= 8, let s = Unicode.Scalar(v) {
                pos = j + 1
                return s
            }
            pos = min(j + 1, u.count)
            error("Invalid Unicode escape sequence", escStart, pos)
            return nil
        }
        guard let v = readFixed() else {
            error("Invalid Unicode escape sequence", escStart, min(pos + 4, u.count))
            pos = min(pos + 4, u.count)
            return nil
        }
        if v >= 0xD800 && v <= 0xDBFF {
            // Leading surrogate: needs a trailing `\uDC00`–`\uDFFF`.
            if peek() == 0x5C, peek(1) == 0x75 {
                let save = pos
                pos += 2
                if let lo = readFixed(), lo >= 0xDC00 && lo <= 0xDFFF {
                    return Unicode.Scalar(0x10000 + ((v - 0xD800) << 10) + (lo - 0xDC00))
                }
                pos = save
            }
            error("Invalid Unicode escape sequence: lone leading surrogate", escStart, pos)
            return nil
        }
        if v >= 0xDC00 && v <= 0xDFFF {
            error("Invalid Unicode escape sequence: lone trailing surrogate", escStart, pos)
            return nil
        }
        return Unicode.Scalar(v)
    }

    private mutating func blockString(_ start: Int) -> GQLToken {
        pos += 3
        var raw: [UInt16] = []
        while pos < u.count {
            if u[pos] == 0x22, peek(1) == 0x22, peek(2) == 0x22 {
                pos += 3
                let value = Self.blockStringValue(String(decoding: raw, as: UTF16.self))
                return GQLToken(kind: .blockString, span: GQLSpan(start, pos), value: value)
            }
            if u[pos] == 0x5C, peek(1) == 0x22, peek(2) == 0x22, peek(3) == 0x22 {
                raw += [0x22, 0x22, 0x22]
                pos += 4
                continue
            }
            raw.append(u[pos])
            pos += 1
        }
        error("Unterminated block string", start, pos)
        return GQLToken(kind: .blockString, span: GQLSpan(start, pos), value: Self.blockStringValue(String(decoding: raw, as: UTF16.self)))
    }

    /// The spec's `BlockStringValue()`: common indentation removed, leading/trailing blank lines dropped.
    public static func blockStringValue(_ raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.components(separatedBy: "\n")
        func indent(_ line: String) -> Int { line.prefix(while: { $0 == " " || $0 == "\t" }).count }
        var common: Int?
        for line in lines.dropFirst() {
            let i = indent(line)
            if i < line.count, common == nil || i < common! { common = i }
        }
        if let common, common > 0 {
            for i in lines.indices.dropFirst() { lines[i] = String(lines[i].dropFirst(min(common, indent(lines[i])))) }
        }
        func isBlank(_ s: String) -> Bool { s.allSatisfy { $0 == " " || $0 == "\t" } }
        while let f = lines.first, isBlank(f) { lines.removeFirst() }
        while let l = lines.last, isBlank(l) { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// Prints `value` as a block string (`"""…"""`), indented for a description.
    public static func printBlockString(_ value: String, indent: String = "") -> String {
        let escaped = value.replacingOccurrences(of: "\"\"\"", with: "\\\"\"\"")
        if !escaped.contains("\n"), escaped.count < 70, !escaped.hasSuffix("\""), !escaped.hasSuffix("\\") {
            return "\"\"\"\(escaped)\"\"\""
        }
        let body = escaped.components(separatedBy: "\n").map { $0.isEmpty ? "" : indent + $0 }.joined(separator: "\n")
        return "\"\"\"\n\(body)\n\(indent)\"\"\""
    }
}
