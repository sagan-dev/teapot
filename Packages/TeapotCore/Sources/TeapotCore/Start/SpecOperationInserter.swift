import Foundation

/// "Add Operation to Spec…" for collections backed by a local file: one operation inserted into
/// `paths` with a minimal diff (JSON through `JSONTextEditor`; YAML as an indented block in the
/// file's own indentation). Every edit is checked by parsing the result: the document must
/// equal the original plus exactly the new operation, otherwise nothing is written.
public enum SpecOperationInserter {
    public struct Operation: Hashable, Sendable {
        public var method: String
        public var path: String
        public var summary: String
        public var tag: String
        /// JSON text (optional): request body example / 200 response example.
        public var requestExample: String
        public var responseExample: String

        public init(method: String, path: String, summary: String = "", tag: String = "", requestExample: String = "", responseExample: String = "") {
            self.method = method
            self.path = path
            self.summary = summary
            self.tag = tag
            self.requestExample = requestExample
            self.responseExample = responseExample
        }
    }

    public enum InsertError: Error, Hashable, Sendable, CustomStringConvertible {
        case invalidPath
        case invalidMethod
        case invalidExample(String)
        case exists(String)
        case notEditable(String)

        public var description: String {
            switch self {
            case .invalidPath: "The path must start with /."
            case .invalidMethod: "Choose an HTTP method."
            case .invalidExample(let which): "The \(which) example is not valid JSON."
            case .exists(let op): "\(op) is already in the spec."
            case .notEditable(let why): "The spec cannot be edited in place: \(why)"
            }
        }
    }

    static let methods: Set<String> = ["get", "put", "post", "delete", "options", "head", "patch", "trace"]

    /// The operation object (keys in the order they are written).
    public static func operationValue(_ op: Operation) throws -> SpecValue {
        var m: [SpecMember] = []
        if !op.summary.trimmingCharacters(in: .whitespaces).isEmpty { m.append(SpecMember("summary", .string(op.summary.trimmingCharacters(in: .whitespaces)))) }
        if !op.tag.trimmingCharacters(in: .whitespaces).isEmpty { m.append(SpecMember("tags", .array([.string(op.tag.trimmingCharacters(in: .whitespaces))]))) }
        let params = pathParameters(op.path)
        if !params.isEmpty {
            m.append(SpecMember("parameters", .array(params.map { name in
                .object([SpecMember("name", .string(name)), SpecMember("in", .string("path")), SpecMember("required", .bool(true)),
                         SpecMember("schema", .object([SpecMember("type", .string("string"))]))])
            })))
        }
        if !op.requestExample.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let ex = try? SpecValue.parseJSON(op.requestExample) else { throw InsertError.invalidExample("request") }
            m.append(SpecMember("requestBody", .object([SpecMember("content", .object([
                SpecMember("application/json", .object([SpecMember("example", ex)])),
            ]))])))
        }
        var ok: [SpecMember] = [SpecMember("description", .string("OK"))]
        if !op.responseExample.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let ex = try? SpecValue.parseJSON(op.responseExample) else { throw InsertError.invalidExample("response") }
            ok.append(SpecMember("content", .object([SpecMember("application/json", .object([SpecMember("example", ex)]))])))
        }
        m.append(SpecMember("responses", .object([SpecMember("200", .object(ok))])))
        return .object(m)
    }

    /// `/kettles/{id}/boil` → `["id"]`.
    static func pathParameters(_ path: String) -> [String] {
        DocsPageScanner.captures(#"\{([^}/]+)\}"#, in: path).map { $0[1] }
    }

    /// The spec text with the operation added. `isYAML` from the file extension.
    public static func insert(_ op: Operation, into text: String, isYAML: Bool) throws -> String {
        let method = op.method.lowercased().trimmingCharacters(in: .whitespaces)
        guard methods.contains(method) else { throw InsertError.invalidMethod }
        let path = op.path.trimmingCharacters(in: .whitespaces)
        guard path.hasPrefix("/") else { throw InsertError.invalidPath }
        let original: SpecValue
        do { original = try SpecValue.parse(text) } catch { throw InsertError.notEditable("it does not parse (\(error))") }
        if original["paths"]?[path]?[method] != nil { throw InsertError.exists("\(method.uppercased()) \(path)") }
        let value = try operationValue(op)

        let result: String
        if isYAML {
            result = try insertYAML(value, method: method, path: path, into: text)
        } else {
            guard let ordered = try? OrderedJSON.parse(value.json(pretty: false)),
                  let edited = JSONTextEditor.setting(ordered, at: ["paths", path, method], in: text) else {
                throw InsertError.notEditable("the JSON layout is not supported")
            }
            result = edited
        }
        try verify(result, original: original, path: path, method: method, value: value)
        return result
    }

    /// The edited document must be the original plus the operation, nothing else.
    static func verify(_ text: String, original: SpecValue, path: String, method: String, value: SpecValue) throws {
        guard let edited = try? SpecValue.parse(text) else { throw InsertError.notEditable("the result would not parse") }
        guard edited["paths"]?[path]?[method] == value else { throw InsertError.notEditable("the operation was not read back as written") }
        var expected = original
        var paths = expected["paths"]?.members ?? []
        if let i = paths.firstIndex(where: { $0.key == path }), case .object(var item) = paths[i].value {
            item.append(SpecMember(method, value))
            paths[i] = SpecMember(path, .object(item))
        } else {
            paths.append(SpecMember(path, .object([SpecMember(method, value)])))
        }
        guard case .object(var root) = expected else { throw InsertError.notEditable("not an object") }
        if let i = root.firstIndex(where: { $0.key == "paths" }) { root[i] = SpecMember("paths", .object(paths)) } else { root.append(SpecMember("paths", .object(paths))) }
        expected = .object(root)
        guard edited == expected else { throw InsertError.notEditable("other parts of the document would change") }
    }

    // MARK: YAML

    static func insertYAML(_ value: SpecValue, method: String, path: String, into text: String) throws -> String {
        let src = SourceText(text)
        let nl = src.newline
        let lines = (1...max(1, src.lineCount)).map { src.lineText($0) }
        func indent(_ s: String) -> Int { s.prefix { $0 == " " }.count }
        func isBlankOrComment(_ s: String) -> Bool {
            let t = s.trimmingCharacters(in: .whitespaces)
            return t.isEmpty || t.hasPrefix("#")
        }
        if lines.contains(where: { $0.hasPrefix("\t") }) { throw InsertError.notEditable("tabs in the YAML") }
        // The unit: the first indented line.
        let unit = max(2, lines.first { !isBlankOrComment($0) && indent($0) > 0 }.map(indent) ?? 2)

        guard let pathsLine = lines.firstIndex(where: { $0.range(of: #"^paths\s*:\s*(\{\s*\}\s*)?(#.*)?$"#, options: .regularExpression) != nil }) else {
            // No `paths:` at all: append one at the end.
            let block = ["paths:"] + yamlEntry(key: path, value: .object([SpecMember(method, value)]), indent: unit, unit: unit)
            var t = text
            if !t.isEmpty, !t.hasSuffix("\n") { t += nl }
            return t + block.joined(separator: nl) + nl
        }
        var out = lines
        let emptyFlow = lines[pathsLine].contains("{")
        // The extent of the `paths` block: indented lines (and blank / comment lines) below it.
        var end = pathsLine + 1
        var lastContent = pathsLine
        while end < lines.count {
            let l = lines[end]
            if !isBlankOrComment(l) {
                if indent(l) == 0 { break }
                lastContent = end
            }
            end += 1
        }
        let childIndent = emptyFlow ? unit : (lines[(pathsLine + 1)..<end].first { !isBlankOrComment($0) }.map(indent) ?? unit)
        if emptyFlow { out[pathsLine] = "paths:" }

        // An existing path item?
        let keyPattern = ##"^ {\##(childIndent)}(?:"((?:[^"\\]|\\.)*)"|'((?:[^']|'')*)'|([^\s'"#][^#]*?))\s*:\s*(#.*)?$"##
        var itemLine: Int?
        for i in (pathsLine + 1)..<max(pathsLine + 1, end) {
            guard let g = DocsPageScanner.captures(keyPattern, in: lines[i]).first else { continue }
            let key = !g[1].isEmpty ? g[1].replacingOccurrences(of: "\\\"", with: "\"") : !g[2].isEmpty ? g[2].replacingOccurrences(of: "''", with: "'") : g[3]
            if key == path { itemLine = i; break }
        }
        if let itemLine {
            var itemEnd = itemLine + 1
            var itemLast = itemLine
            while itemEnd < end {
                let l = lines[itemEnd]
                if !isBlankOrComment(l) {
                    if indent(l) <= childIndent { break }
                    itemLast = itemEnd
                }
                itemEnd += 1
            }
            guard itemLast > itemLine else { throw InsertError.notEditable("the path item \(path) is not a block mapping") }
            let methodIndent = lines[(itemLine + 1)...itemLast].first { !isBlankOrComment($0) }.map(indent) ?? childIndent + unit
            let block = yamlEntry(key: method, value: value, indent: methodIndent, unit: unit)
            out.insert(contentsOf: block, at: itemLast + 1)
        } else {
            let block = yamlEntry(key: path, value: .object([SpecMember(method, value)]), indent: childIndent, unit: unit)
            out.insert(contentsOf: block, at: lastContent + 1)
        }
        // Rejoin with the original terminators: unchanged lines keep theirs (only `nl` is used
        // for new lines), and the trailing newline state is kept.
        var result = out.joined(separator: nl)
        if text.hasSuffix("\n") || text.hasSuffix("\r") { if !result.hasSuffix(nl) { result += nl } }
        // `SourceText` yields an empty last "line" after a final newline; avoid doubling it.
        if lines.last == "", out.last == "" { result = out.dropLast().joined(separator: nl) + nl }
        return result
    }

    /// `key: value` as block YAML lines. Scalars are JSON-quoted (valid YAML); examples are
    /// written as one-line JSON (flow YAML).
    static func yamlEntry(key: String, value: SpecValue, indent: Int, unit: Int) -> [String] {
        let pad = String(repeating: " ", count: indent)
        let k = yamlKey(key)
        switch value {
        case .object(let members) where !members.isEmpty && key != "example":
            return ["\(pad)\(k):"] + members.flatMap { yamlEntry(key: $0.key, value: $0.value, indent: indent + unit, unit: unit) }
        case .array(let items) where !items.isEmpty && key != "example" && items.allSatisfy({ if case .object = $0 { true } else { false } }):
            var out = ["\(pad)\(k):"]
            for item in items {
                guard case .object(let members) = item else { continue }
                var sub = members.flatMap { yamlEntry(key: $0.key, value: $0.value, indent: indent + unit + 2, unit: unit) }
                if !sub.isEmpty {
                    let first = sub[0]
                    let dropped = first.dropFirst(indent + unit + 2)
                    sub[0] = String(repeating: " ", count: indent + unit) + "- " + dropped
                }
                out += sub
            }
            return out
        default:
            return ["\(pad)\(k): \(value.json(pretty: false))"]
        }
    }

    static func yamlKey(_ key: String) -> String {
        // Paths are plain scalars in block YAML (`/kettles/{id}/boil:`), as specs usually write them.
        if key.range(of: #"^/[A-Za-z0-9_./{}~$-]*$"#, options: .regularExpression) != nil { return key }
        if key.range(of: #"^[A-Za-z_][A-Za-z0-9_./+-]*$"#, options: .regularExpression) != nil,
           !["true", "false", "null", "yes", "no", "on", "off", "y", "n"].contains(key.lowercased()) { return key }
        return SpecValue.quote(key)
    }
}
