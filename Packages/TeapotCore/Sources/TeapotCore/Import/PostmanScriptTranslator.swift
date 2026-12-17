import Foundation

/// Translates Postman scripts (`pm.*` and the legacy `postman.*` / `tests[…]` API) to the
/// JetBrains HTTP Client API (`client.*`, `request.*`, `response.*`).
///
/// - Variables of every Postman scope become `client.global` values (`get` falls back to
///   `request.environment.get`, where imported collection / environment variables live).
/// - `pm.test` → `client.test`; `pm.expect(…)` chai chains and `pm.response.to.*` → `client.assert`.
/// - What has no JetBrains equivalent (`pm.sendRequest`, `pm.iterationData`, `require`, …)
///   is kept as a comment starting with `// TODO(postman):` so the script still runs.
public struct PostmanScriptTranslator: Sendable {
    public struct Output: Sendable, Equatable {
        public var code: String
        /// `pm.*` / legacy API uses that were translated.
        public var translated: Int
        /// Lines turned into `// TODO(postman):` comments.
        public var todoLines: Int
        public var notes: [String]

        public var isComplete: Bool { todoLines == 0 }
    }

    public enum Kind: Sendable { case preRequest, test }

    /// Request name (for `pm.info.requestName`).
    public var requestName: String
    public var kind: Kind

    public init(requestName: String = "", kind: Kind = .test) {
        self.requestName = requestName
        self.kind = kind
    }

    public func translate(_ source: String) -> Output {
        let normalized = Self.renameShadowingDeclarations(Array(source.replacingOccurrences(of: "\r\n", with: "\n")))
        var t = Translation(source: normalized, requestName: requestName, kind: kind)
        let code = t.run(0, t.source.count)
        var out = Output(code: code, translated: t.translated, todoLines: 0, notes: t.notes)
        Self.markTODOs(&out)
        return out
    }

    // MARK: Shadowing

    /// Names of the JetBrains script API that Postman scripts often declare themselves
    /// (`const response = pm.response.json()`); such variables are renamed so the
    /// translated code can still reach the real objects.
    static let reservedNames = ["response", "request", "client"]

    static func renameShadowingDeclarations(_ s: [Character]) -> [Character] {
        let mask = JSScan.codeMask(s)
        func identifier(at i: Int) -> String? {
            guard mask[i], JSScan.isIdent(s[i]), i == 0 || (!JSScan.isIdent(s[i - 1]) && s[i - 1] != ".") else { return nil }
            var k = i
            while k < s.count, JSScan.isIdent(s[k]) { k += 1 }
            return String(s[i..<k])
        }
        // Declared names: `const|let|var <name>` and function parameters are left alone (rare).
        var declared = Set<String>()
        var i = 0
        while i < s.count {
            if let word = identifier(at: i) {
                let after = i + word.count
                if ["const", "let", "var"].contains(word) {
                    var k = after
                    while k < s.count, s[k] == " " || s[k] == "\t" { k += 1 }
                    if let name = identifier(at: k), reservedNames.contains(name) { declared.insert(name) }
                }
                i = after
            } else {
                i += 1
            }
        }
        guard !declared.isEmpty else { return s }
        var out: [Character] = []
        i = 0
        while i < s.count {
            if let word = identifier(at: i) {
                var k = i + word.count
                while k < s.count, s[k] == " " { k += 1 }
                let isKey = k < s.count && s[k] == ":" && !(k + 1 < s.count && s[k + 1] == ":")
                out += declared.contains(word) && !isKey ? Array("pm" + word.prefix(1).uppercased() + word.dropFirst()) : Array(word)
                i += word.count
            } else {
                out.append(s[i])
                i += 1
            }
        }
        return out
    }

    // MARK: Leftovers → TODO comments

    static let leftoverPatterns: [(prefix: String, note: String)] = [
        ("pm.sendRequest", "pm.sendRequest has no JetBrains equivalent: move the call into its own request in the .http file and pass values with client.global"),
        ("pm.iterationData", "Postman data files (iterationData) have no JetBrains equivalent yet: use request.variables arrays for loops"),
        ("postman.setNextRequest", "setNextRequest(\"name\") (jumping to another request) has no equivalent: requests run in file order (setNextRequest(null) becomes client.stopRun())"),
        ("pm.execution.setNextRequest", "setNextRequest(\"name\") (jumping to another request) has no equivalent: requests run in file order (setNextRequest(null) becomes client.stopRun())"),
        ("pm.execution.skipRequest", "pm.execution.skipRequest has no equivalent: remove the request or move it to another file"),
        ("pm.", "untranslated Postman API"),
        ("postman.", "untranslated legacy Postman API"),
        ("require(", "require() is not available in JetBrains scripts"),
        ("_.", "lodash (_) is not available in JetBrains scripts"),
        ("xml2Json(", "xml2Json is not available in JetBrains scripts"),
        ("cheerio", "cheerio is not available in JetBrains scripts"),
        ("tv4.", "this tv4 function has no equivalent: jsonSchema.validate(data, schema) (Teapot) covers validate / validateResult / validateMultiple"),
        ("CryptoJS.", "CryptoJS is not available: use crypto.sha256() / crypto.hmac.* from the JetBrains API"),
        ("responseHeaders", "legacy responseHeaders: use response.headers.valueOf(name)"),
        ("responseTime", "response time: use response.responseTime (Teapot extension, milliseconds)"),
    ]

    static func markTODOs(_ out: inout Output) {
        let lines = out.code.components(separatedBy: "\n")
        let all = Array(out.code)
        let mask = JSScan.codeMask(all)
        var starts: [Int] = []
        var offset = 0
        for l in lines { starts.append(offset); offset += l.count + 1 }

        func leftover(in lineIndex: Int) -> String? {
            let chars = Array(lines[lineIndex])
            let base = starts[lineIndex]
            for (prefix, note) in leftoverPatterns {
                let p = Array(prefix)
                var i = 0
                while i + p.count <= chars.count {
                    if mask[base + i], Array(chars[i..<(i + p.count)]) == p,
                       i == 0 || (!JSScan.isIdent(chars[i - 1]) && chars[i - 1] != ".") {
                        return note
                    }
                    i += 1
                }
            }
            return nil
        }
        func delta(_ lineIndex: Int) -> Int {
            let base = starts[lineIndex]
            var d = 0
            for (i, c) in lines[lineIndex].enumerated() where mask[base + i] {
                if "([{".contains(c) { d += 1 }
                if ")]}".contains(c) { d -= 1 }
            }
            return d
        }

        var result: [String] = []
        var notes = out.notes
        var todo = 0
        var i = 0
        while i < lines.count {
            guard let note = leftover(in: i) else { result.append(lines[i]); i += 1; continue }
            // The statement: from this line until brackets balance at a line end.
            var depth = delta(i)
            var j = i
            while depth > 0, j + 1 < lines.count {
                j += 1
                depth += delta(j)
            }
            if delta(i) < 0 { j = i } // the line closes an outer block: comment only this line
            let indent = String(lines[i].prefix { $0 == " " || $0 == "\t" })
            result.append("\(indent)// TODO(postman): \(note)")
            let first = lines[i].trimmingCharacters(in: .whitespaces)
            var declared: String?
            for kw in ["const ", "let ", "var "] where first.hasPrefix(kw) {
                let rest = first.dropFirst(kw.count)
                let name = rest.prefix { JSScan.isIdent($0) }
                if !name.isEmpty, rest.dropFirst(name.count).trimmingCharacters(in: .whitespaces).hasPrefix("=") { declared = String(name) }
            }
            for k in i...j {
                let l = lines[k]
                let lead = String(l.prefix { $0 == " " || $0 == "\t" })
                result.append("\(lead)// \(l.dropFirst(lead.count))")
            }
            // `const x = pm.something(…)`: keep `x` declared so later lines still run.
            if let declared { result.append("\(indent)var \(declared) = undefined;") }
            todo += j - i + 1
            if !notes.contains(note) { notes.append(note) }
            i = j + 1
        }
        out.code = result.joined(separator: "\n")
        out.todoLines = todo
        out.notes = notes
    }
}

// MARK: - JavaScript scanning helpers

enum JSScan {
    static func isIdent(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" || c == "$" }

    /// `true` for characters that are code (not inside strings or comments).
    /// Template literal `${…}` expressions count as code.
    static func codeMask(_ s: [Character]) -> [Bool] {
        var mask = [Bool](repeating: true, count: s.count)
        var i = 0
        var templateDepth: [Int] = [] // brace depth at which a `${` started
        var braceDepth = 0
        func markUntil(_ end: Int, from start: Int) { for k in start..<min(end, s.count) { mask[k] = false } }
        while i < s.count {
            let c = s[i]
            if c == "/", i + 1 < s.count, s[i + 1] == "/" {
                let end = s[i...].firstIndex(of: "\n") ?? s.count
                markUntil(end, from: i)
                i = end
                continue
            }
            if c == "/", i + 1 < s.count, s[i + 1] == "*" {
                var end = i + 2
                while end + 1 < s.count, !(s[end] == "*" && s[end + 1] == "/") { end += 1 }
                end = min(end + 2, s.count)
                markUntil(end, from: i)
                i = end
                continue
            }
            if c == "\"" || c == "'" {
                let end = stringEnd(s, from: i)
                markUntil(end, from: i)
                i = end
                continue
            }
            if c == "`" || (c == "}" && templateDepth.last == braceDepth) {
                if c == "}" { templateDepth.removeLast() }
                // Template text until the closing backtick or the next `${`.
                var k = i + 1
                var reopened = false
                while k < s.count {
                    if s[k] == "\\" { k += 2; continue }
                    if s[k] == "`" { k += 1; break }
                    if s[k] == "$", k + 1 < s.count, s[k + 1] == "{" { reopened = true; k += 2; break }
                    k += 1
                }
                // `${` and its closing `}` are template syntax, not code braces.
                markUntil(k, from: i)
                if reopened { templateDepth.append(braceDepth) }
                i = k
                continue
            }
            if c == "{" { braceDepth += 1 }
            if c == "}" { braceDepth -= 1 }
            i += 1
        }
        return mask
    }

    /// Index just past the string literal starting at `start` (quote char at `start`).
    static func stringEnd(_ s: [Character], from start: Int) -> Int {
        let q = s[start]
        var k = start + 1
        while k < s.count {
            if s[k] == "\\" { k += 2; continue }
            if s[k] == q { return k + 1 }
            if s[k] == "\n" { return k }
            k += 1
        }
        return s.count
    }

    /// Net `([{` minus `)]}` in code positions of one line.
    static func bracketDelta(_ line: [Character]) -> Int {
        let mask = codeMask(line)
        var d = 0
        for (i, c) in line.enumerated() where mask[i] {
            if "([{".contains(c) { d += 1 }
            if ")]}".contains(c) { d -= 1 }
        }
        return d
    }
}

// MARK: - The rewriter

private struct Translation {
    let source: [Character]
    let mask: [Bool]
    let requestName: String
    let kind: PostmanScriptTranslator.Kind
    var translated = 0
    var notes: [String] = []

    init(source: [Character], requestName: String, kind: PostmanScriptTranslator.Kind) {
        self.source = source
        mask = JSScan.codeMask(source)
        self.requestName = requestName
        self.kind = kind
    }

    func text(_ a: Int, _ b: Int) -> String { String(source[a..<b]) }

    /// Index of the `)` / `]` / `}` matching the opener at `open` (code-aware), or nil.
    func matching(_ open: Int, end: Int) -> Int? {
        var depth = 0
        var i = open
        while i < end {
            if mask[i] {
                let c = source[i]
                if "([{".contains(c) { depth += 1 }
                if ")]}".contains(c) {
                    depth -= 1
                    if depth == 0 { return i }
                }
            }
            i += 1
        }
        return nil
    }

    /// Top-level comma-separated argument ranges inside `(…)` at `open`…`close`.
    func arguments(_ open: Int, _ close: Int) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        var depth = 0
        var start = open + 1
        var i = open + 1
        while i < close {
            if mask[i] {
                let c = source[i]
                if "([{".contains(c) { depth += 1 }
                if ")]}".contains(c) { depth -= 1 }
                if c == ",", depth == 0 {
                    out.append((start, i))
                    start = i + 1
                }
            }
            i += 1
        }
        if !text(start, close).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !out.isEmpty { out.append((start, close)) }
        return out
    }

    func skipSpaces(_ i: Int, _ end: Int) -> Int {
        var k = i
        while k < end, source[k] == " " || source[k] == "\t" { k += 1 }
        return k
    }

    /// `a.b.c` starting at `i`: the dotted path and the index after it.
    func dottedPath(_ i: Int, end: Int) -> (String, Int) {
        var k = i
        var path = ""
        while k < end {
            let identStart = k
            while k < end, JSScan.isIdent(source[k]) { k += 1 }
            path += text(identStart, k)
            if k < end, source[k] == ".", k + 1 < end, JSScan.isIdent(source[k + 1]) {
                path += "."
                k += 1
            } else {
                break
            }
        }
        return (path, k)
    }

    func startsWith(_ s: String, at i: Int, end: Int) -> Bool {
        let p = Array(s)
        guard i + p.count <= end else { return false }
        return Array(source[i..<(i + p.count)]) == p
    }

    // MARK: Main loop

    mutating func run(_ start: Int, _ end: Int) -> String {
        var out = ""
        var i = start
        while i < end {
            let c = source[i]
            let boundary = i == 0 || (!JSScan.isIdent(source[i - 1]) && source[i - 1] != ".")
            if mask[i], boundary, JSScan.isIdent(c) {
                if let (replacement, next) = rewrite(at: i, end: end) {
                    out += replacement
                    i = next
                    continue
                }
                // Copy the identifier whole so we never match inside it.
                var k = i
                while k < end, JSScan.isIdent(source[k]) { k += 1 }
                out += text(i, k)
                i = k
                continue
            }
            out.append(c)
            i += 1
        }
        return out
    }

    func callArgs(after k: Int, end: Int) -> (open: Int, close: Int)? {
        let p = skipSpaces(k, end)
        guard p < end, source[p] == "(", let close = matching(p, end: end) else { return nil }
        return (p, close)
    }

    mutating func argText(_ r: (Int, Int)) -> String {
        run(r.0, r.1).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    mutating func rewrite(at i: Int, end: Int) -> (String, Int)? {
        // Legacy `tests["name"] = expression;`
        if startsWith("tests[", at: i, end: end), let close = matching(i + 5, end: end) {
            var k = skipSpaces(close + 1, end)
            guard k < end, source[k] == "=", k + 1 < end, source[k + 1] != "=" else { return nil }
            k += 1
            // Expression until `;` or newline at depth 0.
            var e = k
            var depth = 0
            while e < end {
                if mask[e] {
                    let c = source[e]
                    if "([{".contains(c) { depth += 1 }
                    if ")]}".contains(c) { depth -= 1 }
                    if depth == 0, c == ";" || c == "\n" { break }
                }
                e += 1
            }
            let name = run(i + 6, close).trimmingCharacters(in: .whitespaces)
            let expr = run(k, e).trimmingCharacters(in: .whitespaces)
            translated += 1
            return ("client.test(\(name), function () { client.assert(\(expr), \(name)); })", e)
        }
        if startsWith("responseBody", at: i, end: end), !JSScan.isIdent(source[safe: i + 12] ?? " ") {
            translated += 1
            // Postman's sandbox adds String.prototype.has: `responseBody.has("x")`.
            if startsWith(".has(", at: i + 12, end: end) { return (Self.responseText + ".includes(", i + 17) }
            return (Self.responseText, i + 12)
        }
        if startsWith("responseCode.code", at: i, end: end) {
            translated += 1
            return ("response.status", i + 17)
        }
        if startsWith("responseTime", at: i, end: end), !JSScan.isIdent(source[safe: i + 12] ?? " ") {
            translated += 1
            return ("response.responseTime", i + 12)
        }
        if startsWith("tv4.", at: i, end: end) {
            let (path, k) = dottedPath(i, end: end)
            switch path {
            case "tv4.validate", "tv4.validateResult", "tv4.validateMultiple":
                guard let call = callArgs(after: k, end: end) else { return nil }
                let args = arguments(call.open, call.close)
                guard args.count >= 2 else { return nil }
                translated += 1
                let validation = "jsonSchema.validate(\(argText(args[0])), \(argText(args[1])))"
                return (path == "tv4.validate" ? validation + ".valid" : validation, call.close + 1)
            case "tv4.error":
                translated += 1
                return ("jsonSchema.lastError", k)
            default:
                return nil
            }
        }
        guard startsWith("pm.", at: i, end: end) || startsWith("postman.", at: i, end: end) else { return nil }
        let (path, k) = dottedPath(i, end: end)
        let call = callArgs(after: k, end: end)

        let scopes = ["environment", "collectionVariables", "globals", "variables"]
        let parts = path.split(separator: ".").map(String.init)

        // Variables.
        if parts.count == 3, parts[0] == "pm", scopes.contains(parts[1]) {
            guard let call else { return nil }
            let args = arguments(call.open, call.close)
            func a(_ n: Int) -> String { n < args.count ? argText(args[n]) : "undefined" }
            translated += 1
            switch parts[2] {
            case "set": return ("client.global.set(\(a(0)), \(a(1)))", call.close + 1)
            case "get": return (Self.variableGet(a(0)), call.close + 1)
            case "unset": return ("client.global.clear(\(a(0)))", call.close + 1)
            case "has": return ("(\(Self.variableGet(a(0))) != null)", call.close + 1)
            case "clear": return ("client.global.clearAll()", call.close + 1)
            case "replaceIn": return (Self.replaceIn(a(0)), call.close + 1)
            default:
                translated -= 1
                return nil
            }
        }
        if parts.count == 2, parts[0] == "postman", let call {
            let args = arguments(call.open, call.close)
            func a(_ n: Int) -> String { n < args.count ? argText(args[n]) : "undefined" }
            translated += 1
            switch parts[1] {
            case "setEnvironmentVariable", "setGlobalVariable": return ("client.global.set(\(a(0)), \(a(1)))", call.close + 1)
            case "getEnvironmentVariable", "getGlobalVariable": return (Self.variableGet(a(0)), call.close + 1)
            case "clearEnvironmentVariable", "clearGlobalVariable": return ("client.global.clear(\(a(0)))", call.close + 1)
            case "getResponseHeader": return ("response.headers.valueOf(\(a(0)))", call.close + 1)
            case "setNextRequest" where a(0) == "null": return ("client.stopRun()", call.close + 1)
            default:
                translated -= 1
                return nil
            }
        }

        switch path {
        case "pm.test":
            translated += 1
            return ("client.test", k)
        case "pm.expect":
            guard let call else { return nil }
            return translateExpect(call: call, end: end)
        case "pm.response.json":
            guard let call else { return nil }
            translated += 1
            return ("response.body", call.close + 1)
        case "pm.response.text":
            guard let call else { return nil }
            translated += 1
            return (Self.responseText, call.close + 1)
        case "pm.response.code":
            translated += 1
            return ("response.status", k)
        case "pm.response.headers.get":
            translated += 1
            return ("response.headers.valueOf", k)
        case "pm.response.headers.has":
            guard let call else { return nil }
            translated += 1
            let args = arguments(call.open, call.close)
            return ("(response.headers.valueOf(\(args.first.map { argText($0) } ?? "\"\"")) !== null)", call.close + 1)
        case "pm.response.cookies.get", "pm.cookies.get":
            guard let call else { return nil }
            translated += 1
            let args = arguments(call.open, call.close)
            return ("(response.cookiesByName(\(args.first.map { argText($0) } ?? "\"\"")).map((c) => c.value)[0] ?? null)", call.close + 1)
        case "pm.response.cookies.has", "pm.cookies.has":
            guard let call else { return nil }
            translated += 1
            let args = arguments(call.open, call.close)
            return ("(response.cookiesByName(\(args.first.map { argText($0) } ?? "\"\"")).length > 0)", call.close + 1)
        case "pm.request.headers.get":
            guard let call else { return nil }
            translated += 1
            let args = arguments(call.open, call.close)
            let name = args.first.map { argText($0) } ?? "\"\""
            return ("(request.headers.findByName(\(name)) ? request.headers.findByName(\(name)).value() : null)", call.close + 1)
        case "pm.request.url", "pm.request.url.toString":
            translated += 1
            if path.hasSuffix("toString"), let call { return ("request.url()", call.close + 1) }
            return ("request.url()", k)
        case "pm.request.method":
            translated += 1
            return ("request.method", k)
        case "pm.request.body.raw", "pm.request.body.toString":
            translated += 1
            if path.hasSuffix("toString"), let call { return ("request.body()", call.close + 1) }
            return ("request.body()", k)
        case "pm.info.requestName":
            translated += 1
            return (Self.jsString(requestName), k)
        case "pm.info.eventName":
            translated += 1
            return (kind == .test ? "\"test\"" : "\"prerequest\"", k)
        case "pm.info.iteration":
            translated += 1
            return ("request.iteration()", k)
        case "pm.response.status":
            translated += 1
            return ("response.statusText", k)
        case "pm.expect.fail":
            guard let call else { return nil }
            let args = arguments(call.open, call.close)
            translated += 1
            return ("client.assert(false, \(args.first.map { argText($0) } ?? "\"expect.fail()\""))", call.close + 1)
        case "pm.response.responseTime":
            translated += 1
            return ("response.responseTime", k)
        case "pm.execution.setNextRequest":
            guard let call else { return nil }
            let args = arguments(call.open, call.close)
            guard args.count == 1, argText(args[0]) == "null" else { return nil }
            translated += 1
            return ("client.stopRun()", call.close + 1)
        case "pm.request.headers.upsert", "pm.request.headers.add", "pm.request.addHeader",
             "pm.request.headers.remove", "pm.request.removeHeader":
            guard let call else { return nil }
            let args = arguments(call.open, call.close)
            guard let first = args.first else { return nil }
            let value = argText(first)
            translated += 1
            if path.hasSuffix("remove") || path.hasSuffix("removeHeader") {
                // `remove("Name")` or `remove({ key: "Name" })`.
                return ("request.headers.remove(((h) => typeof h === \"object\" && h !== null ? h.key : h)(\(value)))", call.close + 1)
            }
            let method = path.hasSuffix("upsert") ? "set" : "add"
            // `{ key, value }` objects (a `"Name: value"` string also works in Postman).
            return ("((h) => typeof h === \"string\" ? request.headers.\(method)(h.split(\":\")[0].trim(), h.split(\":\").slice(1).join(\":\").trim()) : request.headers.\(method)(h.key, h.value))(\(value))", call.close + 1)
        default:
            break
        }
        if path.hasPrefix("pm.response.to.") {
            return translateResponseAssertion(path: path, call: call, after: k, end: end)
        }
        return nil
    }

    static let responseText = #"(typeof response.body === "string" ? response.body : JSON.stringify(response.body))"#

    /// `pm.variables.replaceIn(text)`: `{{name}}` from request variables, globals and the
    /// environment (JetBrains API only); dynamic `{{$…}}` variables stay as written.
    static func replaceIn(_ text: String) -> String {
        "String(\(text)).replace(/\\{\\{\\s*([^{}]+?)\\s*\\}\\}/g, (m, n) => { const v = request.variables.get(n) ?? "
            + "client.global.get(n) ?? request.environment.get(n); return v == null ? m : String(v); })"
    }

    static func variableGet(_ name: String) -> String {
        "(client.global.get(\(name)) ?? request.environment.get(\(name)))"
    }

    static func jsString(_ s: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [s], options: [.fragmentsAllowed])
        let arr = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return String(arr.dropFirst().dropLast())
    }

    // MARK: pm.response.to.*

    mutating func translateResponseAssertion(path: String, call: (open: Int, close: Int)?, after k: Int, end: Int) -> (String, Int)? {
        var words = path.split(separator: ".").map(String.init).dropFirst(3) // drop pm.response.to
        var negate = false
        words = words.filter { w in
            if w == "not" { negate.toggle(); return false }
            return !["be", "have", "is", "and", "that", "a", "an"].contains(w)
        }
        guard let last = words.last, words.count == 1 else { return nil }
        let args = call.map { arguments($0.open, $0.close) } ?? []
        func a(_ n: Int) -> String? { n < args.count ? argText(args[n]) : nil }
        let next = call.map { $0.close + 1 } ?? k
        var cond: String
        var message: String
        switch last {
        case "status":
            guard let v = a(0) else { return nil }
            // `status(200)` or `status("OK")` (reason phrase: not available, compare codes only for numbers).
            if v.hasPrefix("\"") || v.hasPrefix("'") {
                return nil
            }
            cond = "response.status === \(v)"
            message = "\"Expected status \" + \(v) + \" but got \" + response.status"
        case "header":
            guard let name = a(0) else { return nil }
            if let value = a(1) {
                cond = "response.headers.valueOf(\(name)) === \(value)"
            } else {
                cond = "response.headers.valueOf(\(name)) !== null"
            }
            message = "\"Expected header \" + \(name)"
        case "ok", "success":
            cond = "response.status >= 200 && response.status < 300"
            message = "\"Expected a 2xx status but got \" + response.status"
        case "error":
            cond = "response.status >= 400"
            message = "\"Expected an error status but got \" + response.status"
        case "clientError":
            cond = "response.status >= 400 && response.status < 500"
            message = "\"Expected a 4xx status but got \" + response.status"
        case "serverError":
            cond = "response.status >= 500"
            message = "\"Expected a 5xx status but got \" + response.status"
        case "json", "withBody":
            cond = last == "json" ? "typeof response.body === \"object\" && response.body !== null" : "response.body !== null && response.body !== \"\""
            message = last == "json" ? "\"Expected a JSON body\"" : "\"Expected a body\""
        case "body":
            if let v = a(0) {
                cond = "\(Self.responseText) === \(v)"
            } else {
                cond = "response.body !== null && response.body !== \"\""
            }
            message = "\"Unexpected body\""
        case "jsonBody":
            if let p = a(0) {
                if let v = a(1) {
                    cond = "JSON.stringify(response.body[\(p)]) === JSON.stringify(\(v))"
                } else if p.hasPrefix("\"") || p.hasPrefix("'") {
                    cond = "response.body !== null && typeof response.body === \"object\" && (\(p) in response.body)"
                } else {
                    cond = "JSON.stringify(response.body) === JSON.stringify(\(p))"
                }
            } else {
                cond = "typeof response.body === \"object\" && response.body !== null"
            }
            message = "\"Unexpected JSON body\""
        case "jsonSchema":
            guard let schema = a(0) else { return nil }
            cond = "jsonSchema.validate(response.body, \(schema)).valid"
            message = "\"Response does not match the JSON schema: \" + jsonSchema.lastError"
        case "responseTime", "schema":
            return nil
        default:
            return nil
        }
        translated += 1
        if negate { cond = "!(\(cond))"; message = "\"Negated: \" + \(message)" }
        return ("client.assert(\(cond), \(message))", next)
    }

    // MARK: pm.expect chains

    mutating func translateExpect(call: (open: Int, close: Int), end: Int) -> (String, Int)? {
        let args = arguments(call.open, call.close)
        guard let first = args.first else { return nil }
        let rawSubject = text(first.0, first.1).trimmingCharacters(in: .whitespacesAndNewlines)
        let isResponse = rawSubject == "pm.response"
        var subject = isResponse ? "response" : argText(first)
        let customMessage = args.count > 1 ? argText(args[1]) : nil

        var conds: [String] = []
        var negate = false
        var anyKeys = false
        var k = call.close + 1
        let chainWords: Set<String> = ["to", "be", "been", "is", "that", "which", "and", "has", "have", "with", "at", "of", "same", "but", "does", "still", "also", "deep", "own", "nested", "ordered", "itself"]
        var described: [String] = []
        while true {
            // Allow line breaks / indentation between chain links.
            var p = k
            while p < end, source[p] == " " || source[p] == "\t" || source[p] == "\n" { p += 1 }
            guard p < end, source[p] == ".", p + 1 < end, JSScan.isIdent(source[p + 1]) else { break }
            var q = p + 1
            let ws = q
            while q < end, JSScan.isIdent(source[q]) { q += 1 }
            let word = text(ws, q)
            var wordArgs: [String]?
            var afterWord = q
            if let c = callArgs(after: q, end: end) {
                wordArgs = arguments(c.open, c.close).map { argText($0) }
                afterWord = c.close + 1
            }
            k = afterWord
            described.append(word + (wordArgs.map { "(" + $0.joined(separator: ", ") + ")" } ?? ""))
            if chainWords.contains(word), wordArgs == nil { continue }
            if word == "not" { negate.toggle(); continue }
            if word == "any" { anyKeys = true; continue }
            if word == "all" { anyKeys = false; continue }
            if (word == "length" || word == "lengthOf"), wordArgs == nil { subject = "(\(subject)).length"; continue }
            let s = subject
            let a0 = wordArgs?.first ?? "undefined"
            var cond: String?
            switch (word, wordArgs != nil) {
            case ("equal", true), ("equals", true), ("eq", true):
                cond = "\(s) === \(a0)"
            case ("eql", true), ("eqls", true):
                cond = "JSON.stringify(\(s)) === JSON.stringify(\(a0))"
            case ("above", true), ("gt", true), ("greaterThan", true): cond = "\(s) > \(a0)"
            case ("least", true), ("gte", true), ("greaterThanOrEqual", true): cond = "\(s) >= \(a0)"
            case ("below", true), ("lt", true), ("lessThan", true): cond = "\(s) < \(a0)"
            case ("most", true), ("lte", true), ("lessThanOrEqual", true): cond = "\(s) <= \(a0)"
            case ("within", true):
                let a1 = wordArgs.flatMap { $0.count > 1 ? $0[1] : nil } ?? "undefined"
                cond = "\(s) >= \(a0) && \(s) <= \(a1)"
            case ("a", true), ("an", true):
                cond = Self.typeCheck(s, a0)
            case ("include", true), ("includes", true), ("contain", true), ("contains", true), ("string", true):
                cond = "(typeof \(s) === \"string\" || Array.isArray(\(s)) ? \(s).includes(\(a0)) : "
                    + "Object.entries(\(a0)).every(([k, v]) => \(s) != null && JSON.stringify(\(s)[k]) === JSON.stringify(v)))"
            case ("property", true):
                let name = a0
                if let a1 = wordArgs.flatMap({ $0.count > 1 ? $0[1] : nil }) {
                    cond = "(\(s) != null && (\(name) in Object(\(s))) && JSON.stringify(\(s)[\(name)]) === JSON.stringify(\(a1)))"
                } else {
                    cond = "(\(s) != null && (\(name) in Object(\(s))))"
                }
                if !negate { conds.append(cond!); cond = nil; subject = "(\(s))[\(name)]" }
            case ("lengthOf", true), ("length", true):
                cond = "(\(s)).length === \(a0)"
            case ("keys", true), ("key", true):
                let list = wordArgs!.count == 1 && wordArgs![0].hasPrefix("[") ? wordArgs![0] : "[" + wordArgs!.joined(separator: ", ") + "]"
                cond = "\(list).\(anyKeys ? "some" : "every")((k) => \(s) != null && (k in Object(\(s))))"
            case ("oneOf", true): cond = "\(a0).includes(\(s))"
            case ("match", true), ("matches", true): cond = "\(a0).test(\(s))"
            case ("members", true):
                cond = "JSON.stringify([...\(s)].sort()) === JSON.stringify([...\(a0)].sort())"
            case ("instanceOf", true), ("instanceof", true): cond = "\(s) instanceof \(a0)"
            case ("jsonSchema", true): cond = "jsonSchema.validate(\(s), \(a0)).valid"
            case ("status", true) where isResponse: cond = "response.status === \(a0)"
            case ("header", true) where isResponse: cond = "response.headers.valueOf(\(a0)) !== null"
            case ("true", false): cond = "\(s) === true"
            case ("false", false): cond = "\(s) === false"
            case ("null", false): cond = "\(s) === null"
            case ("undefined", false): cond = "\(s) === undefined"
            case ("ok", false): cond = "!!(\(s))"
            case ("exist", false), ("exists", false): cond = "\(s) != null"
            case ("NaN", false): cond = "Number.isNaN(\(s))"
            case ("finite", false): cond = "Number.isFinite(\(s))"
            case ("empty", false):
                cond = "(\(s) != null && (typeof \(s) === \"string\" || Array.isArray(\(s)) ? \(s).length === 0 : Object.keys(\(s)).length === 0))"
            case ("json", false) where isResponse: cond = "typeof response.body === \"object\" && response.body !== null"
            case ("ok", false) where isResponse, ("success", false) where isResponse:
                cond = "response.status >= 200 && response.status < 300"
            default:
                return nil
            }
            if let c = cond { conds.append(negate ? "!(\(c))" : c) }
        }
        guard !conds.isEmpty else { return nil }
        translated += 1
        let condition = conds.count == 1 ? conds[0] : conds.map { "(\($0))" }.joined(separator: " && ")
        let message = customMessage ?? (Self.jsString("expected \(rawSubject) to \(described.joined(separator: "."))") + " + \" (actual: \" + JSON.stringify(\(isResponse ? "response.status" : subjectBase(subject))) + \")\"")
        return ("client.assert(\(condition), \(message))", k)
    }

    func subjectBase(_ s: String) -> String { s }

    static func typeCheck(_ s: String, _ type: String) -> String {
        let t = type.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")).lowercased()
        switch t {
        case "array": return "Array.isArray(\(s))"
        case "null": return "\(s) === null"
        case "object": return "(typeof \(s) === \"object\" && \(s) !== null && !Array.isArray(\(s)))"
        case "string", "number", "boolean", "undefined", "function", "bigint", "symbol": return "typeof \(s) === \"\(t)\""
        case "date": return "\(s) instanceof Date"
        case "regexp": return "\(s) instanceof RegExp"
        default: return "typeof \(s) === \(type)"
        }
    }
}

