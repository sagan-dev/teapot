import Foundation

/// The top-level members of a JSON object body, with their exact positions in the source.
///
/// Tolerant of `.http` bodies: values may be unquoted `{{variables}}` (or contain them), and
/// a trailing comma is accepted. Anything that is not a single object (an array, text after the
/// closing brace, a key that is not a string) is refused, and the body stays plain text.
struct JSONObjectLayout {
    struct Member {
        /// The key with its quotes.
        var keyRange: Range<Int>
        /// The value as written (no surrounding whitespace).
        var valueRange: Range<Int>
    }

    var open: Int
    var close: Int
    var members: [Member]

    /// Scans `units[range]`; positions are offsets into `units` (the whole document).
    static func scan(_ text: SourceText, range: Range<Int>) -> JSONObjectLayout? {
        var p = range.lowerBound
        let end = range.upperBound
        func peek() -> UInt16? { p < end ? text.unit(at: p) : nil }
        func skipSpace() { while let u = peek(), u.isJSONSpace { p += 1 } }

        skipSpace()
        guard peek() == 0x7B /* { */ else { return nil }
        let open = p
        p += 1
        var members: [Member] = []
        var close: Int?
        loop: while true {
            skipSpace()
            guard let u = peek() else { return nil }
            if u == 0x7D /* } */ { close = p; p += 1; break loop }
            guard u == 0x22 /* " */, let keyEnd = skipString(text, from: p, end: end) else { return nil }
            let keyRange = p..<keyEnd
            p = keyEnd
            skipSpace()
            guard peek() == 0x3A /* : */ else { return nil }
            p += 1
            skipSpace()
            let valueStart = p
            guard let valueEnd = skipValue(text, from: p, end: end), valueEnd > valueStart else { return nil }
            members.append(Member(keyRange: keyRange, valueRange: valueStart..<valueEnd))
            p = valueEnd
            skipSpace()
            switch peek() {
            case 0x2C: p += 1                         // ,
            case 0x7D: close = p; p += 1; break loop  // }
            default: return nil
            }
        }
        skipSpace()
        guard p == end, let close else { return nil }
        return JSONObjectLayout(open: open, close: close, members: members)
    }

    /// End of a string literal that starts at `start` (just after its closing quote).
    static func skipString(_ text: SourceText, from start: Int, end: Int) -> Int? {
        var p = start + 1
        while p < end, let u = text.unit(at: p) {
            if u == 0x5C /* \ */ { p += 2; continue }
            if u == 0x22 { return p + 1 }
            if u == 0x0A || u == 0x0D { return nil }
            p += 1
        }
        return nil
    }

    /// End of a value (trailing whitespace excluded): stops at a `,`, `}` or `]` outside nested
    /// brackets and strings. `{{variable}}` is balanced, so it needs no special case.
    static func skipValue(_ text: SourceText, from start: Int, end: Int) -> Int? {
        var p = start
        var depth = 0
        var lastSolid = start
        while p < end, let u = text.unit(at: p) {
            switch u {
            case 0x22:
                guard let next = skipString(text, from: p, end: end) else { return nil }
                p = next
                lastSolid = p
                continue
            case 0x7B, 0x5B:
                depth += 1
            case 0x7D, 0x5D:
                if depth == 0 { return lastSolid }
                depth -= 1
            case 0x2C where depth == 0:
                return lastSolid
            default:
                break
            }
            p += 1
            if !u.isJSONSpace { lastSolid = p }
        }
        return depth == 0 ? lastSolid : nil
    }
}

/// JSON string literals for keys and string values.
enum JSONLiteral {
    /// `"text"` with the escapes JSON requires (`/` is left alone).
    static func quote(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    /// The text of a string literal, or nil when `literal` is not one.
    static func unquote(_ literal: String) -> String? {
        guard literal.count >= 2, literal.hasPrefix("\""), literal.hasSuffix("\"") else { return nil }
        if !literal.contains("\\") { return String(literal.dropFirst().dropLast()) }
        guard let data = literal.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? String else { return nil }
        return value
    }
}
