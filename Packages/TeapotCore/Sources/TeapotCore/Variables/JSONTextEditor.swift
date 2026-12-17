import Foundation

/// Minimal-diff edits of a JSON document's text (`http-client.env.json` and its private file):
/// setting or removing one member changes only that member. Everything else — indentation,
/// spacing, key order, number spelling, line endings — stays byte-identical. A new member is
/// appended after the last member of its object, indented like it; a missing object on the path
/// is created as a nested member.
///
/// Returns nil when the text cannot be edited in place (not a JSON object, a non-object on the
/// path); `EnvironmentDocument` then falls back to formatting the whole document.
public enum JSONTextEditor {
    public static func setting(_ value: OrderedJSON, at path: [String], in text: String) -> String? {
        guard !path.isEmpty else { return nil }
        let src = SourceText(text)
        guard var object = JSONObjectLayout.scan(src, range: 0..<src.length) else { return nil }
        let unit = indentUnit(src)
        var depth = 0
        while true {
            let key = path[depth]
            guard let member = object.members.last(where: { JSONLiteral.unquote(src.substring($0.keyRange)) == key }) else {
                var nested = value
                for k in path[(depth + 1)...].reversed() { nested = .object([(k, nested)]) }
                return insert(key: key, value: nested, into: object, src, unit: unit)
            }
            if depth == path.count - 1 {
                let indent = src.indentation(ofLine: src.line(at: member.keyRange.lowerBound))
                return try? src.applying([TextPatch(range: member.valueRange, replacement: render(value, indent: indent, unit: unit, src))])
            }
            guard let inner = JSONObjectLayout.scan(src, range: member.valueRange) else { return nil }
            object = inner
            depth += 1
        }
    }

    /// `text` without the member at `path`; the text itself when there is no such member.
    public static func removing(at path: [String], in text: String) -> String? {
        guard !path.isEmpty else { return nil }
        let src = SourceText(text)
        guard var object = JSONObjectLayout.scan(src, range: 0..<src.length) else { return nil }
        for (depth, key) in path.enumerated() {
            guard let i = object.members.lastIndex(where: { JSONLiteral.unquote(src.substring($0.keyRange)) == key }) else { return text }
            let member = object.members[i]
            if depth < path.count - 1 {
                guard let inner = JSONObjectLayout.scan(src, range: member.valueRange) else { return text }
                object = inner
                continue
            }
            let range: Range<Int>
            if i > 0 {
                // From the end of the previous value: its comma, the line break and this member.
                range = object.members[i - 1].valueRange.upperBound..<member.valueRange.upperBound
            } else if object.members.count > 1 {
                range = member.keyRange.lowerBound..<object.members[1].keyRange.lowerBound
            } else {
                return try? src.applying([TextPatch(range: object.open..<(object.close + 1), replacement: "{}")])
            }
            return try? src.applying([.delete(range)])
        }
        return text
    }

    private static func insert(key: String, value: OrderedJSON, into object: JSONObjectLayout, _ src: SourceText, unit: String) -> String? {
        let name = JSONLiteral.quote(key)
        if let last = object.members.last {
            let lastLine = src.line(at: last.keyRange.lowerBound)
            if lastLine == src.line(at: object.open) {
                // A one-line object stays on one line.
                return try? src.applying([.insert(", \(name): \(value.compactText)", at: last.valueRange.upperBound)])
            }
            let indent = src.indentation(ofLine: lastLine)
            return try? src.applying([.insert(",\(src.newline)\(indent)\(name): \(render(value, indent: indent, unit: unit, src))",
                                              at: last.valueRange.upperBound)])
        }
        let outer = src.indentation(ofLine: src.line(at: object.open))
        let inner = outer + unit
        let replacement = "{\(src.newline)\(inner)\(name): \(render(value, indent: inner, unit: unit, src))\(src.newline)\(outer)}"
        return try? src.applying([TextPatch(range: object.open..<(object.close + 1), replacement: replacement)])
    }

    /// `value` formatted with the document's indent unit, continuation lines indented under `indent`.
    private static func render(_ value: OrderedJSON, indent: String, unit: String, _ src: SourceText) -> String {
        value.formatted(indent: unit).replacingOccurrences(of: "\n", with: src.newline + indent)
    }

    /// The indentation of the first indented line (two spaces when there is none).
    private static func indentUnit(_ src: SourceText) -> String {
        for line in 1...src.lineCount {
            let indent = src.indentation(ofLine: line)
            if !indent.isEmpty { return indent }
        }
        return "  "
    }
}

extension SourceText {
    /// The 1-based line that contains `offset`.
    func line(at offset: Int) -> Int {
        var low = 0, high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lineStarts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return low + 1
    }
}
