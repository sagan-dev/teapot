import Foundation

// M14: what the spec of a folder gives its `.http` requests — validation before sending and of
// the response, and completion of paths, query parameters, headers and body fields.

/// A finding of the spec check, e.g. "Missing required field `name`".
public struct SpecIssue: Hashable, Sendable, Identifiable {
    public enum Severity: String, Hashable, Sendable { case warning, error }
    public var severity: Severity
    public var message: String
    /// `body.name`, `query.limit`, `header.X-Request-Id`, `status`.
    public var field: String?

    public var id: String { (field ?? "") + "|" + message }

    public init(_ severity: Severity, _ message: String, field: String? = nil) {
        self.severity = severity
        self.message = message
        self.field = field
    }
}

public enum SpecCheck {
    /// Headers the spec may list as parameters but that OpenAPI says are ignored there.
    static let ignoredHeaders: Set<String> = ["accept", "content-type", "authorization"]

    /// Checks a request before it is sent. `url`, `headers` and `body` should be resolved where
    /// possible; `{{variables}}` that are left count as present.
    public static func request(method: String, url: String, headers: [(name: String, value: String)], body: String?,
                               operation op: OpenAPIOperation) -> [SpecIssue] {
        var issues: [SpecIssue] = []
        if op.deprecated {
            issues.append(SpecIssue(.warning, "The operation is deprecated", field: "operation"))
        }
        // Query.
        let query = queryNames(url)
        for p in op.parameters(in: .query) where p.required && !query.contains(p.name) {
            issues.append(SpecIssue(.error, "Missing required query parameter `\(p.name)`", field: "query.\(p.name)"))
        }
        let known = Set(op.parameters(in: .query).map(\.name))
        let documentedExplodedObject = op.parameters(in: .query).contains { $0.schema?.primaryType == "object" }
        if !documentedExplodedObject {
            for name in query where !known.contains(name) && !name.contains("{{") {
                issues.append(SpecIssue(.warning, "Query parameter `\(name)` is not in the spec", field: "query.\(name)"))
            }
        }
        for p in op.parameters(in: .query) where p.deprecated && query.contains(p.name) {
            issues.append(SpecIssue(.warning, "Query parameter `\(p.name)` is deprecated", field: "query.\(p.name)"))
        }
        // Headers.
        let sent = Set(headers.map { $0.name.lowercased() })
        for p in op.parameters(in: .header) where p.required && !Self.ignoredHeaders.contains(p.name.lowercased()) && !sent.contains(p.name.lowercased()) {
            issues.append(SpecIssue(.error, "Missing required header `\(p.name)`", field: "header.\(p.name)"))
        }
        // Body.
        let text = body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let rb = op.requestBody {
            if text.isEmpty {
                if rb.required { issues.append(SpecIssue(.error, "Missing required request body", field: "body")) }
            } else {
                let contentType = headers.first { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value
                let media = MediaTypes.bestMatch(contentType, in: rb.content) ?? rb.preferredMediaType
                if let contentType, !rb.content.isEmpty, MediaTypes.bestMatch(contentType, in: rb.content) == nil {
                    issues.append(SpecIssue(.warning, "Content-Type \(MediaTypes.essence(contentType)) is not one the spec accepts (\(rb.content.map(\.contentType).joined(separator: ", ")))", field: "header.Content-Type"))
                }
                if let media, media.isJSON, let schema = media.schema, !text.hasPrefix("<") {
                    if let value = (try? SpecValue.parseJSON(quotingPlaceholders(text))).map(placeholdersAsRaw) {
                        for i in SchemaValidator(direction: .request).validate(value, against: schema).prefix(20) {
                            issues.append(SpecIssue(.error, describe(i), field: "body" + (i.fieldPath.isEmpty ? "" : "." + i.fieldPath)))
                        }
                    } else {
                        issues.append(SpecIssue(.warning, "The body is not valid JSON", field: "body"))
                    }
                }
            }
        } else if !text.isEmpty, ["GET", "HEAD", "DELETE"].contains(method.uppercased()) {
            issues.append(SpecIssue(.warning, "The spec describes no request body for \(method.uppercased()) \(op.path)", field: "body"))
        }
        return issues
    }

    /// Checks a response: an undocumented status, a content type the spec does not list, and the
    /// JSON body against the documented schema.
    public static func response(status: Int, contentType: String?, body: String, operation op: OpenAPIOperation) -> [SpecIssue] {
        guard let spec = op.response(for: status) else {
            let documented = op.responses.map(\.status).joined(separator: ", ")
            return [SpecIssue(.warning, "Status \(status) is not described in the spec" + (documented.isEmpty ? "" : " (\(documented))"), field: "status")]
        }
        guard !spec.content.isEmpty else { return [] }
        guard let media = MediaTypes.bestMatch(contentType, in: spec.content) else {
            if let contentType, !body.isEmpty {
                return [SpecIssue(.warning, "Content-Type \(MediaTypes.essence(contentType)) is not described for \(spec.status)", field: "header.Content-Type")]
            }
            return []
        }
        guard media.isJSON, let schema = media.schema else { return [] }
        guard let value = try? SpecValue.parseJSON(body) else {
            return [SpecIssue(.error, "The body is not valid JSON", field: "body")]
        }
        return SchemaValidator(direction: .response).validate(value, against: schema).prefix(50).map {
            SpecIssue(.error, describe($0), field: "body" + ($0.fieldPath.isEmpty ? "" : "." + $0.fieldPath))
        }
    }

    static func describe(_ issue: SchemaIssue) -> String {
        let field = issue.fieldPath
        switch issue.kind {
        case .required: return "Missing required field `\(field)`"
        case .additionalProperty: return "Field `\(field)` is not in the spec"
        default: return field.isEmpty ? issue.message.prefix(1).uppercased() + issue.message.dropFirst() : "`\(field)`: \(issue.message)"
        }
    }

    /// Names of the query parameters of a URL (`?a=1&b` → a, b), continuation lines included.
    public static func queryNames(_ url: String) -> [String] {
        guard let q = url.firstIndex(of: "?") else { return [] }
        let query = url[url.index(after: q)...].split(separator: "#").first ?? ""
        return query.split(separator: "&").compactMap { pair in
            let name = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return name.isEmpty ? nil : (name.removingPercentEncoding ?? name)
        }
    }

    static let marker = "\u{E000}"

    /// Unquoted placeholders (marked by `quotingPlaceholders`) become `.raw`: any type.
    static func placeholdersAsRaw(_ v: SpecValue) -> SpecValue {
        switch v {
        case .string(let s) where s.hasPrefix(marker): .raw(String(s.dropFirst()))
        case .array(let items): .array(items.map(placeholdersAsRaw))
        case .object(let members): .object(members.map { var m = $0; m.value = placeholdersAsRaw(m.value); return m })
        default: v
        }
    }

    /// `"count": {{n}}` → `"count": "\u{1}{{n}}"`, so a body with variables still parses as JSON.
    static func quotingPlaceholders(_ text: String) -> String {
        var out = ""
        var inString = false
        var escaped = false
        var i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            if inString {
                out.append(c)
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
                i = text.index(after: i)
                continue
            }
            if c == "\"" { inString = true; out.append(c); i = text.index(after: i); continue }
            if text[i...].hasPrefix("{{"), let close = text[i...].range(of: "}}") {
                out += "\"" + marker + text[i..<close.upperBound].replacingOccurrences(of: "\"", with: "'") + "\""
                i = close.upperBound
                continue
            }
            out.append(c)
            i = text.index(after: i)
        }
        return out
    }
}

// MARK: - Completion

/// Completion in a `.http` request from the operations of its folder's spec.
public enum SpecCompletion {
    public struct Result: Sendable {
        public var items: [GQLCompletionItem]
        /// UTF-16 range of the text the chosen item replaces.
        public var replaceRange: NSRange
    }

    static let requestLine = try! NSRegularExpression(pattern: #"^(GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS|TRACE)\s+(\S*)"#)

    /// Completion at a UTF-16 `offset` of a `.http` file's text:
    /// - the URL of a request line: paths of the operations (`{param}` → `{{param}}`); after `?`
    ///   or `&`, the query parameters of the matched operation;
    /// - a header line before the `:`: the header parameters (and Content-Type / Accept); after
    ///   `Content-Type:`, the media types of the request body;
    /// - a JSON body: the property names of the request body schema at that place.
    public static func complete(text: String, offset: Int, operations: [OpenAPIOperation]) -> Result? {
        let ns = text as NSString
        guard offset <= ns.length, !operations.isEmpty else { return nil }
        let lineRange = ns.lineRange(for: NSRange(location: min(offset, max(0, ns.length - 1)), length: 0))
        let lineStart = offset == ns.length && ns.length > 0 && ns.character(at: ns.length - 1) == 10 ? ns.length : lineRange.location
        let prefix = ns.substring(with: NSRange(location: lineStart, length: offset - lineStart))
        // Lines of the current request: back to its request line.
        let before = ns.substring(to: lineStart)
        var lines = before.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        // The request line itself.
        if let m = requestLine.firstMatch(in: prefix, range: NSRange(location: 0, length: (prefix as NSString).length)) {
            let method = (prefix as NSString).substring(with: m.range(at: 1))
            let urlRange = m.range(at: 2)
            let url = (prefix as NSString).substring(with: urlRange)
            guard NSMaxRange(urlRange) == (prefix as NSString).length else { return nil }
            return completeURL(method: method, url: url, urlStart: lineStart + urlRange.location, operations: operations)
        }
        // Find the request line above (stop at `###`).
        var requestIndex: Int?
        for i in stride(from: lines.count - 1, through: 0, by: -1) {
            let l = lines[i]
            if l.hasPrefix("###") { break }
            if requestLine.firstMatch(in: l, range: NSRange(location: 0, length: (l as NSString).length)) != nil { requestIndex = i; break }
        }
        guard let ri = requestIndex else { return nil }
        let reqLine = lines[ri]
        let m = requestLine.firstMatch(in: reqLine, range: NSRange(location: 0, length: (reqLine as NSString).length))!
        let method = (reqLine as NSString).substring(with: m.range(at: 1))
        var url = (reqLine as NSString).substring(with: m.range(at: 2))
        // `?a=1` / `&b=2` continuation lines belong to the URL.
        var j = ri + 1
        while j < lines.count, let first = lines[j].trimmingCharacters(in: .whitespaces).first, first == "?" || first == "&" {
            url += lines[j].trimmingCharacters(in: .whitespaces)
            j += 1
        }
        guard let op = OperationMatcher.match(method: method, url: url, in: operations)?.operation else { return nil }
        let between = lines[(ri + 1)...]
        let blank = between.firstIndex { $0.trimmingCharacters(in: .whitespaces).isEmpty }
        if blank == nil {
            // Header section.
            let trimmed = prefix.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("?") || trimmed.hasPrefix("&") {
                return completeQuery(op: op, prefix: prefix, lineStart: lineStart)
            }
            if trimmed.hasPrefix("#") || trimmed.hasPrefix("//") || trimmed.hasPrefix("<") || trimmed.hasPrefix(">") { return nil }
            if let colon = prefix.firstIndex(of: ":") {
                let name = prefix[..<colon].trimmingCharacters(in: .whitespaces)
                guard name.caseInsensitiveCompare("Content-Type") == .orderedSame, let rb = op.requestBody else { return nil }
                let typed = prefix[prefix.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                let start = offset - (typed as NSString).length
                let items = rb.content.map(\.contentType).filter { typed.isEmpty || $0.hasPrefix(typed) }
                    .map { GQLCompletionItem($0, kind: .value, detail: "request body") }
                return items.isEmpty ? nil : Result(items: items, replaceRange: NSRange(location: start, length: offset - start))
            }
            let present = Set(lines[(ri + 1)...].compactMap { $0.split(separator: ":").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } })
            var items = op.parameters(in: .header).filter { !present.contains($0.name.lowercased()) }.map {
                GQLCompletionItem($0.name, kind: .field, detail: ($0.required ? "required · " : "") + ($0.schema?.primaryType ?? "header"),
                                  documentation: $0.description, isDeprecated: $0.deprecated, insertText: $0.name + ": ")
            }
            if let rb = op.requestBody, !present.contains("content-type"), let ct = rb.preferredMediaType?.contentType {
                items.append(GQLCompletionItem("Content-Type", kind: .field, detail: ct, insertText: "Content-Type: " + ct))
            }
            if let ct = op.responses.flatMap(\.content).first?.contentType, !present.contains("accept") {
                items.append(GQLCompletionItem("Accept", kind: .field, detail: ct, insertText: "Accept: " + ct))
            }
            items = items.filter { trimmed.isEmpty || $0.label.lowercased().hasPrefix(trimmed.lowercased()) }
            let start = offset - (trimmed as NSString).length
            return items.isEmpty ? nil : Result(items: items, replaceRange: NSRange(location: start, length: offset - start))
        }
        // Body: JSON keys.
        guard let media = op.requestBody?.preferredMediaType, media.isJSON, let schema = media.schema else { return nil }
        let bodyStart = ri + 1 + (between.distance(from: between.startIndex, to: blank!)) + 1
        let bodyLines = lines.count > bodyStart ? Array(lines[bodyStart...]) : []
        let body = (bodyLines + [prefix]).joined(separator: "\n")
        guard let context = JSONKeyContext.at(end: body) else { return nil }
        guard let target = schemaAt(context.path, in: schema) else { return nil }
        let props = flattenedProperties(target).filter { !context.siblings.contains($0.name) && !$0.schema.readOnly }
        let typed = context.typed
        let items = props.filter { typed.isEmpty || $0.name.lowercased().hasPrefix(typed.lowercased()) }.map { p in
            GQLCompletionItem(p.name, kind: .inputField,
                              detail: (target.required.contains(p.name) ? "required · " : "") + (p.schema.primaryType ?? p.schema.refName ?? "value"),
                              documentation: p.schema.description, isDeprecated: p.schema.deprecated,
                              insertText: "\"\(p.name)\": ")
        }
        let replace = (typed as NSString).length + (context.openQuote ? 1 : 0)
        return items.isEmpty ? nil : Result(items: items, replaceRange: NSRange(location: offset - replace, length: replace))
    }

    static func completeURL(method: String, url: String, urlStart: Int, operations: [OpenAPIOperation]) -> Result? {
        let ns = url as NSString
        if let q = url.lastIndex(where: { $0 == "?" || $0 == "&" }) {
            let path = String(url[..<(url.firstIndex(of: "?") ?? q)])
            guard let op = OperationMatcher.match(method: method, url: path, in: operations)?.operation else { return nil }
            let typed = String(url[url.index(after: q)...])
            guard !typed.contains("=") else { return nil }
            let present = Set(SpecCheck.queryNames(url))
            let items = op.parameters(in: .query).filter { !present.contains($0.name) && (typed.isEmpty || $0.name.hasPrefix(typed)) }.map {
                GQLCompletionItem($0.name, kind: .argument, detail: ($0.required ? "required · " : "") + ($0.schema?.primaryType ?? "query"),
                                  documentation: $0.description, isDeprecated: $0.deprecated, insertText: $0.name + "=")
            }
            let len = (typed as NSString).length
            return items.isEmpty ? nil : Result(items: items, replaceRange: NSRange(location: urlStart + ns.length - len, length: len))
        }
        // Path after the base (`{{baseUrl}}`, `https://host`).
        var pathStart = 0
        if url.hasPrefix("{{"), let close = url.range(of: "}}") {
            pathStart = (String(url[..<close.upperBound]) as NSString).length
        } else if let scheme = url.range(of: "://") {
            let rest = url[scheme.upperBound...]
            let host = rest.prefix { $0 != "/" }
            pathStart = (String(url[..<scheme.upperBound]) as NSString).length + (String(host) as NSString).length
        } else if !url.hasPrefix("/") {
            return nil
        }
        let typed = ns.substring(from: pathStart)
        let typedSegments = typed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let sameMethod = operations.filter { $0.method.caseInsensitiveCompare(method) == .orderedSame }
        var seen = Set<String>()
        let items = sameMethod.compactMap { op -> GQLCompletionItem? in
            guard pathMatchesPrefix(op.path, typedSegments: typedSegments), seen.insert(op.path).inserted else { return nil }
            let insert = op.path.replacingOccurrences(of: #"\{([^}/]+)\}"#, with: "{{$1}}", options: .regularExpression)
            guard insert != typed else { return nil }
            return GQLCompletionItem(op.path, kind: .field, detail: op.summary ?? op.operationId, documentation: op.description,
                                     isDeprecated: op.deprecated, insertText: insert)
        }
        return items.isEmpty ? nil : Result(items: Array(items.prefix(40)), replaceRange: NSRange(location: urlStart + pathStart, length: ns.length - pathStart))
    }

    /// A `?name=` / `&name=` continuation line under the request line.
    static func completeQuery(op: OpenAPIOperation, prefix: String, lineStart: Int) -> Result? {
        guard let q = prefix.lastIndex(where: { $0 == "?" || $0 == "&" }) else { return nil }
        let typed = String(prefix[prefix.index(after: q)...])
        guard !typed.contains("=") else { return nil }
        let items = op.parameters(in: .query).filter { typed.isEmpty || $0.name.hasPrefix(typed) }.map {
            GQLCompletionItem($0.name, kind: .argument, detail: ($0.required ? "required · " : "") + ($0.schema?.primaryType ?? "query"),
                              documentation: $0.description, isDeprecated: $0.deprecated, insertText: $0.name + "=")
        }
        let len = (typed as NSString).length
        let end = lineStart + (prefix as NSString).length
        return items.isEmpty ? nil : Result(items: items, replaceRange: NSRange(location: end - len, length: len))
    }

    /// `/teas/{teaId}` against what was typed (`/teas/4`, `/te`): earlier segments must match
    /// (a `{param}` or a `{{variable}}` matches anything), the last one is a prefix.
    static func pathMatchesPrefix(_ template: String, typedSegments: [String]) -> Bool {
        let parts = template.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard typedSegments.count <= parts.count else { return false }
        for (i, typed) in typedSegments.enumerated() {
            let p = parts[i]
            let isLast = i == typedSegments.count - 1
            if p.hasPrefix("{") || typed.contains("{{") { continue }
            if isLast ? !p.lowercased().hasPrefix(typed.lowercased()) : p != typed { return false }
        }
        return true
    }

    static func schemaAt(_ path: [String?], in schema: Schema) -> Schema? {
        var current = schema
        for step in path {
            if let key = step {
                guard let next = flattenedProperties(current).first(where: { $0.name == key })?.schema else { return nil }
                current = next
            } else {
                guard let items = current.items ?? current.alternatives.compactMap(\.items).first else { return nil }
                current = items
            }
        }
        if current.primaryType == "array", let items = current.items { return items }
        return current
    }

    /// Properties, including those of every `oneOf` / `anyOf` alternative.
    public static func flattenedProperties(_ schema: Schema) -> [Schema.Property] {
        var out = schema.properties
        for alt in schema.alternatives {
            for p in alt.properties where !out.contains(where: { $0.name == p.name }) { out.append(p) }
        }
        return out
    }
}

/// Where the end of a JSON text is, as far as key completion cares.
struct JSONKeyContext {
    /// Keys and array steps (nil) from the root to the object being written.
    var path: [String?]
    /// Keys already in that object.
    var siblings: Set<String>
    /// What was typed of the key so far.
    var typed: String
    /// The key was started with a quote.
    var openQuote: Bool

    /// nil when the end is not at a key position (inside a value, after a `:`).
    static func at(end text: String) -> JSONKeyContext? {
        enum Frame { case object(key: String?, siblings: Set<String>, expectsKey: Bool), array }
        var stack: [Frame] = []
        var inString = false, escaped = false
        var string = ""
        var lastString: String?
        var parentKeys: [String?] = []
        for c in text {
            if inString {
                if escaped { escaped = false; string.append(c); continue }
                if c == "\\" { escaped = true; continue }
                if c == "\"" { inString = false; lastString = string; string = "" } else { string.append(c) }
                continue
            }
            switch c {
            case "\"":
                inString = true
                string = ""
            case "{":
                if case .object(let key, _, _)? = stack.last { parentKeys.append(key) } else if case .array? = stack.last { parentKeys.append(nil) }
                stack.append(.object(key: nil, siblings: [], expectsKey: true))
            case "[":
                if case .object(let key, _, _)? = stack.last { parentKeys.append(key) } else if case .array? = stack.last { parentKeys.append(nil) }
                stack.append(.array)
            case "}", "]":
                if !stack.isEmpty { stack.removeLast() }
                if !parentKeys.isEmpty { parentKeys.removeLast() }
            case ":":
                if case .object(_, var siblings, _)? = stack.last, let k = lastString {
                    siblings.insert(k)
                    stack[stack.count - 1] = .object(key: k, siblings: siblings, expectsKey: false)
                }
                lastString = nil
            case ",":
                if case .object(let key, let siblings, _)? = stack.last {
                    stack[stack.count - 1] = .object(key: key, siblings: siblings, expectsKey: true)
                }
                lastString = nil
            default:
                break
            }
        }
        guard case .object(_, let siblings, let expectsKey)? = stack.last, expectsKey else { return nil }
        if inString {
            return JSONKeyContext(path: parentKeys, siblings: siblings, typed: string, openQuote: true)
        }
        // Only whitespace (or a bare word being typed) since the `{` / `,`.
        let tail = text.reversed().prefix { $0 != "{" && $0 != "," }
        let word = String(tail.reversed()).trimmingCharacters(in: .whitespacesAndNewlines)
        guard word.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { return nil }
        return JSONKeyContext(path: parentKeys, siblings: siblings, typed: word, openQuote: false)
    }
}
