import Foundation

/// Order-preserving JSON pretty printer (JSONSerialization would reorder object keys).
public enum JSONFormatter {
    public static func looksLikeJSON(_ data: Data) -> Bool {
        guard let first = data.first(where: { !($0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09) }) else { return false }
        return first == UInt8(ascii: "{") || first == UInt8(ascii: "[")
    }

    /// Returns nil when `data` is not valid JSON.
    public static func prettyPrint(_ data: Data, indent: String = "  ") -> String? {
        guard (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil,
              let text = String(data: data, encoding: .utf8) else { return nil }
        return reindent(text, indent: indent)
    }

    public static func prettyPrint(_ text: String, indent: String = "  ") -> String? {
        prettyPrint(Data(text.utf8), indent: indent)
    }

    static func reindent(_ text: String, indent: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count * 2)
        var level = 0
        var inString = false
        var escaped = false
        let chars = Array(text)
        var i = 0
        func newline() { out.append("\n"); out.append(String(repeating: indent, count: max(0, level))) }
        while i < chars.count {
            let c = chars[i]
            if inString {
                out.append(c)
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
                i += 1
                continue
            }
            switch c {
            case "\"":
                inString = true
                out.append(c)
            case "{", "[":
                // Keep empty containers compact.
                var j = i + 1
                while j < chars.count, chars[j].isWhitespace { j += 1 }
                if j < chars.count, (c == "{" && chars[j] == "}") || (c == "[" && chars[j] == "]") {
                    out.append(c); out.append(chars[j])
                    i = j + 1
                    continue
                }
                out.append(c)
                level += 1
                newline()
            case "}", "]":
                level -= 1
                newline()
                out.append(c)
            case ",":
                out.append(c)
                newline()
            case ":":
                out.append(": ")
            case " ", "\n", "\r", "\t":
                break
            default:
                out.append(c)
            }
            i += 1
        }
        return out
    }
}
