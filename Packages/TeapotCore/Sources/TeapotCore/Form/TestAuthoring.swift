import Foundation

/// The Tests tab without writing JS: the `client.test("name", …)` calls a request declares (listed
/// before it runs), templates for common checks, and inserting a snippet into the request's
/// response handler (or a new `> {% %}` after the request) as a minimal patch.
public enum TestAuthoring {
    public struct DeclaredTest: Hashable, Sendable, Identifiable {
        public var name: String
        /// 1-based line in the `.http` file (nil for a test in an external handler file).
        public var line: Int?
        /// The name is built at run time (`"stamp for " + id`): `name` is its fixed beginning.
        public var isPrefix = false
        public var id: String { "\(line ?? 0)|\(name)" }
        public init(name: String, line: Int?, isPrefix: Bool = false) { self.name = name; self.line = line; self.isPrefix = isPrefix }

        public func matches(_ resultName: String) -> Bool { isPrefix ? resultName.hasPrefix(name) : resultName == name }
    }

    /// `client.test("…"` / `client.test('…'` / `` client.test(`…` `` calls of `code`, with the
    /// 0-based line within the code.
    public static func testNames(in code: String) -> [(name: String, line: Int, isPrefix: Bool)] {
        var out: [(String, Int, Bool)] = []
        for (i, line) in code.components(separatedBy: "\n").enumerated() {
            var rest = line[...]
            while let r = rest.range(of: "client.test(") {
                rest = rest[r.upperBound...]
                let trimmed = rest.drop { $0 == " " }
                guard let quote = trimmed.first, "\"'`".contains(quote) else { continue }
                let body = trimmed.dropFirst()
                if let close = body.firstIndex(of: quote) {
                    let after = body[body.index(after: close)...].drop { $0 == " " }
                    let isPrefix = after.first == "+" || (quote == "`" && body[..<close].contains("${"))
                    var name = String(body[..<close])
                    if quote == "`", let r = name.range(of: "${") { name = String(name[..<r.lowerBound]) }
                    out.append((name, i, isPrefix))
                }
            }
        }
        return out
    }

    /// The tests of the request's inline response handlers, with their file lines.
    public static func declaredTests(of request: HTTPRequestDefinition) -> [DeclaredTest] {
        request.responseHandlers.flatMap { script -> [DeclaredTest] in
            guard case .inline(let code) = script.source else { return [] }
            return testNames(in: code).map { DeclaredTest(name: $0.name, line: script.firstCodeLine + $0.line, isPrefix: $0.isPrefix) }
        }
    }

    // MARK: Templates

    public enum JSONType: String, CaseIterable, Sendable { case string, number, boolean, object, array, null }

    public enum Template: Hashable, Sendable {
        case status(Int)
        case responseTimeBelow(Int)
        case headerExists(String)
        case headerEquals(String, String)
        case jsonPathExists([PathSegment])
        case jsonPathEquals([PathSegment], JSONValue)
        case jsonPathType([PathSegment], JSONType)
        case bodyContains(String)
        case saveToGlobal([PathSegment], variable: String)
    }

    public enum PathSegment: Hashable, Sendable {
        case key(String)
        case index(Int)
    }

    /// `response.body.items[0]["content-type"]`.
    public static func accessor(_ path: [PathSegment]) -> String {
        path.reduce("response.body") { js, segment in
            switch segment {
            case .index(let i): return js + "[\(i)]"
            case .key(let k):
                let identifier = k.first.map { $0.isLetter || $0 == "_" || $0 == "$" } == true
                    && k.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }
                return identifier ? js + "." + k : js + "[" + jsString(k) + "]"
            }
        }
    }

    /// `$.items[0].id` (the test name).
    public static func displayPath(_ path: [PathSegment]) -> String {
        path.reduce("$") { s, segment in
            switch segment {
            case .index(let i): s + "[\(i)]"
            case .key(let k): s + "." + k
            }
        }
    }

    static func jsString(_ s: String) -> String {
        var out = "\""
        for c in s.unicodeScalars {
            switch c {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.unicodeScalars.append(c)
            }
        }
        return out + "\""
    }

    /// The JavaScript (JetBrains HTTP Client API) for a template.
    public static func snippet(_ template: Template) -> String {
        switch template {
        case .status(let code):
            return "client.test(\"Status is \(code)\", () => client.assert(response.status === \(code), \"Expected \(code), got \" + response.status));"
        case .responseTimeBelow(let ms):
            // `response.responseTime` is a Teapot extension; the JetBrains client skips the check.
            return "client.test(\"Responds in under \(ms) ms\", () => client.assert(response.responseTime === undefined || response.responseTime < \(ms), \"Took \" + response.responseTime + \" ms\"));"
        case .headerExists(let name):
            return "client.test(\(jsString("Header " + name + " is present")), () => client.assert(response.headers.valueOf(\(jsString(name))) != null, \(jsString("Missing " + name))));"
        case .headerEquals(let name, let value):
            return "client.test(\(jsString("Header " + name + " is " + value)), () => client.assert(response.headers.valueOf(\(jsString(name))) === \(jsString(value)), \"Got \" + response.headers.valueOf(\(jsString(name)))));"
        case .jsonPathExists(let path):
            return "client.test(\(jsString(displayPath(path) + " exists")), () => client.assert(\(accessor(path)) !== undefined, \(jsString(displayPath(path) + " is missing"))));"
        case .jsonPathEquals(let path, let value):
            let literal = value.jsonText
            return "client.test(\(jsString(displayPath(path) + " is " + literal)), () => client.assert(JSON.stringify(\(accessor(path))) === JSON.stringify(\(literal)), \"Got \" + JSON.stringify(\(accessor(path)))));"
        case .jsonPathType(let path, let type):
            let check: String = switch type {
            case .array: "Array.isArray(\(accessor(path)))"
            case .null: "\(accessor(path)) === null"
            case .object: "typeof \(accessor(path)) === \"object\" && \(accessor(path)) !== null && !Array.isArray(\(accessor(path)))"
            default: "typeof \(accessor(path)) === \"\(type.rawValue)\""
            }
            let actual = "(Array.isArray(\(accessor(path))) ? \"array\" : \(accessor(path)) === null ? \"null\" : typeof \(accessor(path)))"
            let article = type == .array || type == .object ? "an " : "a "
            return "client.test(\(jsString(displayPath(path) + " is " + article + type.rawValue)), () => client.assert(\(check), \(jsString("Expected " + article + type.rawValue + ", got ")) + \(actual)));"
        case .bodyContains(let text):
            return "client.test(\(jsString("Body contains " + text)), () => client.assert((typeof response.body === \"string\" ? response.body : JSON.stringify(response.body)).includes(\(jsString(text))), \(jsString("Body does not contain " + text))));"
        case .saveToGlobal(let path, let variable):
            return "client.global.set(\(jsString(variable)), \(accessor(path)));"
        }
    }

    // MARK: Insertion

    /// `fileText` with `snippet` added to the request's inline response handler (before its
    /// closing `%}`, indented like its code), or a new handler after the request's last line.
    /// Everything else stays byte for byte; the file's line ending is kept.
    public static func insert(_ snippet: String, into request: HTTPRequestDefinition, fileText: String) -> String {
        let source = SourceText(fileText)
        let nl = source.newline
        let lines = (0..<source.lineStarts.count).map {
            source.substring(source.lineStarts[$0]..<(source.lineStarts[$0] + source.contentLengths[$0]))
        }
        if let handler = request.responseHandlers.last(where: { if case .inline = $0.source { true } else { false } }) {
            let closeLine = handler.range.endLine - 1
            let close = lines[closeLine]
            if handler.range.startLine == handler.range.endLine {
                // `> {% code %}` on one line: the snippet goes in before ` %}`.
                guard let r = close.range(of: "%}", options: .backwards) else { return fileText }
                let start = source.lineStarts[closeLine] + close[..<r.lowerBound].utf16.count
                let before = close[..<r.lowerBound]
                let pad = before.hasSuffix(" ") ? "" : " "
                return replacing(fileText, at: start, length: 0, with: pad + snippet + " ")
            }
            let codeLines = lines[(handler.firstCodeLine - 1)..<closeLine]
            let indent = codeLines.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .map { String($0.prefix { $0 == " " || $0 == "\t" }) } ?? "    "
            if let r = close.range(of: "%}"), !close[..<r.lowerBound].trimmingCharacters(in: .whitespaces).isEmpty {
                // Code and `%}` share the last line: break the line before `%}`.
                let start = source.lineStarts[closeLine] + close[..<r.lowerBound].utf16.count
                return replacing(fileText, at: start, length: 0, with: nl + indent + snippet + nl)
            }
            return replacing(fileText, at: source.lineStarts[closeLine], length: 0, with: indent + snippet + nl)
        }
        // No handler: after the last non-blank line of the request's block.
        let first = max(1, request.range.startLine) - 1
        var last = min(request.range.endLine, lines.count) - 1
        while last > first, lines[last].trimmingCharacters(in: .whitespaces).isEmpty { last -= 1 }
        let end = source.lineStarts[last] + lines[last].utf16.count
        return replacing(fileText, at: end, length: 0, with: nl + nl + "> {%" + nl + "    " + snippet + nl + "%}")
    }

    private static func replacing(_ text: String, at location: Int, length: Int, with string: String) -> String {
        (text as NSString).replacingCharacters(in: NSRange(location: location, length: length), with: string)
    }

    // MARK: JSON paths of a response (the path picker)

    /// Leaf and container paths of a JSON value, depth-first, capped.
    public static func paths(in value: JSONValue, limit: Int = 200) -> [(path: [PathSegment], value: JSONValue)] {
        var out: [([PathSegment], JSONValue)] = []
        func walk(_ v: JSONValue, _ path: [PathSegment]) {
            guard out.count < limit else { return }
            if !path.isEmpty { out.append((path, v)) }
            switch v {
            case .object(let pairs): for (k, child) in pairs.sorted(by: { $0.key < $1.key }) { walk(child, path + [.key(k)]) }
            case .array(let items): for (i, child) in items.prefix(20).enumerated() { walk(child, path + [.index(i)]) }
            default: break
            }
        }
        walk(value, [])
        return out
    }

    /// The JSON path of the value (or key) under UTF-16 `offset` of JSON `text`, with the value
    /// (right-click "Add test: equals this value"). Nil outside any value or for invalid JSON.
    public static func value(at offset: Int, in text: String) -> (path: [PathSegment], value: JSONValue)? {
        guard let root = JSONValue(jsonText: text) else { return nil }
        let u = Array(text.utf16)
        guard offset >= 0, offset < u.count else { return nil }
        enum Frame { case object(key: String?), array(index: Int) }
        var stack: [Frame] = []
        var found: [PathSegment]?
        func currentPath() -> [PathSegment] {
            stack.compactMap { frame -> PathSegment? in
                switch frame {
                case .object(let key): key.map(PathSegment.key)
                case .array(let index): .index(index)
                }
            }
        }
        var expectingKey = false
        var i = 0
        while i < u.count, found == nil {
            let c = u[i]
            switch c {
            case _ where (c == 0x7B || c == 0x5B) && offset == i: // the container under the pointer
                found = currentPath()
            case 0x7B: // {
                stack.append(.object(key: nil)); expectingKey = true; i += 1
            case 0x5B: // [
                stack.append(.array(index: 0)); expectingKey = false; i += 1
            case 0x7D, 0x5D: // } ]
                if offset == i, !stack.isEmpty { stack.removeLast(); found = currentPath(); break }
                if !stack.isEmpty { stack.removeLast() }
                i += 1
            case 0x2C: // ,
                if case .array(let n)? = stack.last { stack[stack.count - 1] = .array(index: n + 1) }
                if case .object? = stack.last { expectingKey = true }
                i += 1
            case 0x3A: // :
                expectingKey = false; i += 1
            case 0x22: // "
                var j = i + 1
                while j < u.count, u[j] != 0x22 { j += u[j] == 0x5C ? 2 : 1 }
                let end = min(j, u.count - 1)
                if expectingKey, case .object? = stack.last {
                    let key = (String(utf16CodeUnits: Array(u[(i + 1)..<end]), count: end - i - 1) as String)
                    let decoded = (try? JSONDecoder().decode(String.self, from: Data(("\"" + key + "\"").utf8))) ?? key
                    stack[stack.count - 1] = .object(key: decoded)
                    if (i...end).contains(offset) { found = currentPath() }
                } else if (i...end).contains(offset) {
                    found = currentPath()
                }
                i = end + 1
            case 0x20, 0x0A, 0x0D, 0x09:
                i += 1
            default: // number, true, false, null
                var j = i
                while j < u.count, ![0x2C, 0x7D, 0x5D, 0x20, 0x0A, 0x0D, 0x09].contains(u[j]) { j += 1 }
                if (i..<j).contains(offset) { found = currentPath() }
                i = max(j, i + 1)
            }
        }
        guard let path = found else { return nil }
        var value = root
        for segment in path {
            switch (segment, value) {
            case (.key(let k), .object(let o)): guard let v = o[k] else { return nil }; value = v
            case (.index(let n), .array(let a)): guard n < a.count else { return nil }; value = a[n]
            default: return nil
            }
        }
        return (path, value)
    }
}
