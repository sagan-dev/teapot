import Foundation

/// The Form view of one request of an `.http` file: method, URL, query parameters, headers and
/// body fields, read from the text.
///
/// The form is a *view* of the text, not a second copy of the request. `RequestFormEditor`
/// writes every change back as a small patch of the request's own text ranges, so comments,
/// `# @directives`, `< {% %}` / `> {% %}` scripts, `{{variables}}`, other requests, unknown headers
/// and the body's formatting stay exactly as they were.
public struct RequestForm: Hashable, Sendable {
    public struct Field: Hashable, Sendable {
        public var name: String
        public var value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    /// A top-level member of a JSON object body.
    public struct JSONField: Hashable, Sendable {
        /// The key (unescaped).
        public var name: String
        /// The value as written: `"Sencha"`, `42`, `true`, `{{id}}`, `{"nested": 1}`.
        public var rawValue: String

        public init(name: String, rawValue: String) {
            self.name = name
            self.rawValue = rawValue
        }

        /// The text of a string value (unescaped), nil for numbers, objects, `{{variables}}` …
        public var stringValue: String? { JSONLiteral.unquote(rawValue) }

        public var value: FieldValue { stringValue.map(FieldValue.string) ?? .raw(rawValue) }
    }

    public enum Body: Hashable, Sendable {
        case none
        /// A JSON object: its top-level members can be edited one by one.
        case json([JSONField])
        /// `application/x-www-form-urlencoded`: `name=value&…` fields.
        case form([Field])
        /// Any other text body (edited as a whole).
        case text(String)
        /// A body the form does not edit (file parts, multipart, GraphQL, WebSocket messages).
        case readOnly(text: String, reason: String)
    }

    public var requestIndex: Int
    public var method: String
    /// The method is written in the file (a bare URL means GET).
    public var hasExplicitMethod: Bool
    /// The URL before its query (`{{host}}/teas`), as written.
    public var url: String
    /// Query parameters of the URL and its `?` / `&` continuation lines, as written (not decoded).
    public var query: [Field]
    public var headers: [Field]
    public var body: Body
    /// Query parameters turned off: `# &name=value` comment lines under the URL (JetBrains reads
    /// them as comments). Not sent.
    public var disabledQuery: [Field] = []
    /// Headers turned off: `# Name: value` comment lines among the headers. Not sent.
    public var disabledHeaders: [Field] = []
    /// 1-based lines of `headers` and `disabledHeaders` (to show both in file order).
    public var headerLines: [Int] = []
    public var disabledHeaderLines: [Int] = []

    /// The form of the request at `index` (nil when there is no such request).
    public init?(text: String, requestIndex index: Int) {
        guard let layout = RequestLayout(text: text, requestIndex: index) else { return nil }
        self = layout.form
    }

    init(requestIndex: Int, method: String, hasExplicitMethod: Bool, url: String, query: [Field], headers: [Field], body: Body,
         disabledQuery: [Field] = [], disabledHeaders: [Field] = [], headerLines: [Int] = [], disabledHeaderLines: [Int] = []) {
        self.requestIndex = requestIndex
        self.method = method
        self.hasExplicitMethod = hasExplicitMethod
        self.url = url
        self.query = query
        self.headers = headers
        self.body = body
        self.disabledQuery = disabledQuery
        self.disabledHeaders = disabledHeaders
        self.headerLines = headerLines
        self.disabledHeaderLines = disabledHeaderLines
    }

    /// The URL with its query, as one line (`{{host}}/teas?limit=5&page=2`).
    public var fullURL: String {
        query.isEmpty ? url : url + "?" + query.map { $0.name + "=" + $0.value }.joined(separator: "&")
    }
}

/// A value written into a body field: a JSON string literal (escaped and quoted for JSON bodies)
/// or raw text written as-is (`42`, `true`, `{{id}}`, `{"nested": 1}`).
public enum FieldValue: Hashable, Sendable {
    case string(String)
    case raw(String)

    func json() -> String {
        switch self {
        case .string(let s): JSONLiteral.quote(s)
        case .raw(let s): s
        }
    }

    var text: String {
        switch self {
        case .string(let s), .raw(let s): s
        }
    }
}

/// One change made in the Form view.
public enum RequestFormEdit: Hashable, Sendable {
    case method(String)
    /// The URL before the query.
    case url(String)
    case queryName(Int, String)
    case queryValue(Int, String)
    case addQuery(name: String, value: String)
    case removeQuery(Int)
    case headerName(Int, String)
    case headerValue(Int, String)
    case addHeader(name: String, value: String)
    case removeHeader(Int)
    /// Turns query parameter `i` off: it leaves the URL and becomes a `# &name=value` line under it.
    case disableQuery(Int)
    /// Turns disabled parameter `i` (of `disabledQuery`) back on: appended to the query.
    case enableQuery(Int)
    case removeDisabledQuery(Int)
    /// Turns header `i` off by commenting its line out (`# Name: value`), in place.
    case disableHeader(Int)
    /// Turns disabled header `i` (of `disabledHeaders`) back on by removing the comment marker.
    case enableHeader(Int)
    case removeDisabledHeader(Int)
    /// A JSON member's key or a form field's name.
    case bodyFieldName(Int, String)
    case bodyFieldValue(Int, FieldValue)
    case addBodyField(name: String, value: FieldValue)
    case removeBodyField(Int)
    /// The whole body (text bodies; also adds a body to a request without one).
    case bodyText(String)
    /// Any body replaced as a whole, including the ones the form does not edit (`< file`,
    /// multipart, GraphQL); nil removes the body with the blank line before it.
    case replaceBody(String?)
    /// A `# @tag` line (no value) just above the request line; nothing when the tag is there.
    case addTag(String)
    /// The request's `# @tag` lines of that name.
    case removeTag(String)
    /// `# @tag value`: the first line of that tag rewritten, or a new one above the request line.
    case setTag(String, String)
}

public enum RequestFormError: Error, Equatable, CustomStringConvertible {
    case requestNotFound(Int)
    case noSuchField(String, Int)
    case bodyNotEditable(String)
    case overlappingEdits

    public var description: String {
        switch self {
        case .requestNotFound(let i): "Request \(i + 1) is no longer in the file."
        case .noSuchField(let kind, let i): "There is no \(kind) \(i + 1) in the request."
        case .bodyNotEditable(let reason): "The body cannot be edited in the form: \(reason)"
        case .overlappingEdits: "Internal error: overlapping edits."
        }
    }
}

/// Applies Form edits to the `.http` text as minimal patches of the request's ranges.
public enum RequestFormEditor {
    /// The text after `edit`; everything outside the changed spans is byte-identical.
    public static func apply(_ edit: RequestFormEdit, toRequest index: Int, in text: String) throws -> String {
        guard let layout = RequestLayout(text: text, requestIndex: index) else { throw RequestFormError.requestNotFound(index) }
        let patches = try layout.patches(for: edit)
        return try layout.source.applying(patches)
    }

    /// Applies several edits in order (each one sees the result of the previous one).
    public static func apply(_ edits: [RequestFormEdit], toRequest index: Int, in text: String) throws -> String {
        try edits.reduce(text) { try apply($1, toRequest: index, in: $0) }
    }
}

// MARK: - Layout: the form's fields with their source ranges

struct RequestLayout {
    struct QueryParam {
        var line: Int
        /// The `?` or `&` before the parameter (nil: none, e.g. a malformed URL).
        var separator: Int?
        var range: Range<Int>
        var nameRange: Range<Int>
        var valueRange: Range<Int>?
        /// The only parameter of a `?` / `&` continuation line.
        var ownsLine: Bool
    }

    struct HeaderLine {
        var line: Int
        var nameRange: Range<Int>
        var colon: Int
        var valueRange: Range<Int>
    }

    /// A `# &name=value` (or `// ?name=value`) line under the URL: one or more parameters.
    struct DisabledQuery {
        var param: QueryParam
        /// Parameters on the same comment line (1: the line goes when it is enabled).
        var siblings: Int
        /// The first parameter of the line (its separator is the line's leading `?` / `&`).
        var isFirstOnLine: Bool
    }

    /// A `# Name: value` line among the headers.
    struct DisabledHeader {
        var line: Int
        /// The comment marker and the spaces after it.
        var marker: Range<Int>
        var nameRange: Range<Int>
        var valueRange: Range<Int>
    }

    struct FormParam {
        var range: Range<Int>
        var nameRange: Range<Int>
        var valueRange: Range<Int>?
    }

    enum BodyLayout {
        case none
        case json(JSONObjectLayout)
        case form([FormParam])
        case text
        case readOnly(String)
    }

    let source: SourceText
    let request: HTTPRequestDefinition
    let methodRange: Range<Int>?
    let urlRange: Range<Int>
    /// End of the URL before `?` / `#`.
    let baseEnd: Int
    /// Where a first query parameter goes (`?` + param): before a `#fragment`, else the URL end.
    let queryInsert: Int
    /// The URL has a `?` with nothing after it.
    let hasEmptyQueryMark: Bool
    let lastURLLine: Int
    let query: [QueryParam]
    let headers: [HeaderLine]
    let disabledQuery: [DisabledQuery]
    let disabledHeaders: [DisabledHeader]
    let bodyRange: Range<Int>?
    let body: BodyLayout

    init?(text: String, requestIndex index: Int) {
        let parsed = HTTPFileParser().parse(text)
        guard let request = parsed.requests[safeIndex: index] else { return nil }
        let source = SourceText(text)
        self.source = source
        self.request = request

        // Request line: [METHOD] URL [HTTP/x]
        let lineNo = request.requestLineRange.startLine
        let content = source.lineUnits(lineNo)
        var tokens: [Range<Int>] = []
        var p = content.startIndex
        while p < content.endIndex {
            while p < content.endIndex, content[p].isLineSpace { p += 1 }
            let start = p
            while p < content.endIndex, !content[p].isLineSpace { p += 1 }
            if p > start { tokens.append(start..<p) }
        }
        // Slices of `SourceText` keep document offsets as their indices.
        let tokenText = { (r: Range<Int>) in source.substring(r) }
        var urlTokens = tokens[...]
        if tokens.count >= 2, tokenText(tokens[0]) == request.method {
            methodRange = tokens[0]
            urlTokens = urlTokens.dropFirst()
        } else {
            methodRange = nil
        }
        if urlTokens.count >= 2, let last = urlTokens.last, tokenText(last).uppercased().hasPrefix("HTTP/") {
            urlTokens = urlTokens.dropLast()
        }
        guard let first = urlTokens.first, let lastToken = urlTokens.last else { return nil }
        let urlRange = first.lowerBound..<lastToken.upperBound
        self.urlRange = urlRange

        // Query of the request line.
        var query: [QueryParam] = []
        var question: Int?
        var hash: Int?
        for o in urlRange {
            let u = source.unit(at: o)
            if question == nil, hash == nil, u == 0x3F { question = o }
            if hash == nil, u == 0x23 /* # */ { hash = o; break }
        }
        let queryEnd = hash ?? urlRange.upperBound
        baseEnd = min(question ?? queryEnd, queryEnd)
        queryInsert = queryEnd
        if let question {
            query += Self.params(source, in: (question + 1)..<queryEnd, line: lineNo, leading: question, ownsLine: false)
        }

        // `?` / `&` continuation lines.
        var lastURLLine = lineNo
        var l = lineNo + 1
        while l <= source.lineCount {
            let units = source.lineUnits(l)
            guard let firstUnit = units.first, firstUnit.isLineSpace else { break }
            guard let lead = units.firstIndex(where: { !$0.isLineSpace }), units[lead] == 0x3F || units[lead] == 0x26 else { break }
            var end = units.endIndex
            while end > lead, units[end - 1].isLineSpace { end -= 1 }
            let params = Self.params(source, in: (lead + 1)..<end, line: l, leading: lead, ownsLine: false)
            query += params.count == 1 ? params.map { var p = $0; p.ownsLine = true; return p } : params
            lastURLLine = l
            l += 1
        }
        self.lastURLLine = lastURLLine
        hasEmptyQueryMark = question != nil && query.isEmpty
        self.query = query

        // Headers (the parser's lines).
        headers = request.headers.compactMap { h -> HeaderLine? in
            let units = source.lineUnits(h.line)
            guard let lead = units.firstIndex(where: { !$0.isLineSpace }),
                  let colon = units[lead...].dropFirst().firstIndex(of: 0x3A) else { return nil }
            var nameEnd = colon
            while nameEnd > lead, units[nameEnd - 1].isLineSpace { nameEnd -= 1 }
            var valueStart = colon + 1
            while valueStart < units.endIndex, units[valueStart].isLineSpace { valueStart += 1 }
            var valueEnd = units.endIndex
            while valueEnd > valueStart, units[valueEnd - 1].isLineSpace { valueEnd -= 1 }
            return HeaderLine(line: h.line, nameRange: lead..<nameEnd, colon: colon, valueRange: valueStart..<valueEnd)
        }

        // Commented-out parameters and headers in the header section.
        let disabled = Self.disabledLines(source, from: lastURLLine + 1, through: min(request.range.endLine, source.lineCount))
        disabledQuery = disabled.0
        disabledHeaders = disabled.1

        // Body.
        if let b = request.body {
            let range = source.offset(line: b.range.startLine)..<source.offset(line: b.range.endLine, column: b.range.endColumn)
            bodyRange = range
            body = Self.bodyLayout(request: request, source: source, range: range)
        } else {
            bodyRange = nil
            body = .none
        }
    }

    /// `name=value` pieces separated by `&` in `range`; `leading` is the `?` / `&` before the first.
    static func params(_ source: SourceText, in range: Range<Int>, line: Int, leading: Int?, ownsLine: Bool) -> [QueryParam] {
        var out: [QueryParam] = []
        var separator = leading
        var start = range.lowerBound
        var p = range.lowerBound
        func flush(_ end: Int) {
            if end > start {
                let eq = (start..<end).first { source.unit(at: $0) == 0x3D }
                out.append(QueryParam(line: line, separator: separator, range: start..<end,
                                      nameRange: start..<(eq ?? end), valueRange: eq.map { ($0 + 1)..<end }, ownsLine: ownsLine))
            }
        }
        while p < range.upperBound {
            if source.unit(at: p) == 0x26 {
                flush(p)
                separator = p
                start = p + 1
            }
            p += 1
        }
        flush(range.upperBound)
        return out
    }

    /// Comment words that look like `Name: value` but are not headers (`# TODO: …`).
    static let commentWords: Set<String> = ["todo", "fixme", "note", "nb", "xxx", "hack", "see", "example", "warning", "tip", "info"]

    /// The comment lines of the header section (until the first blank line) that are a
    /// disabled parameter (`# &name=value`, `# ?name=value`) or header (`# Name: value`).
    static func disabledLines(_ source: SourceText, from first: Int, through last: Int) -> ([DisabledQuery], [DisabledHeader]) {
        var query: [DisabledQuery] = []
        var headers: [DisabledHeader] = []
        var l = first
        while l <= last {
            let units = source.lineUnits(l)
            guard let lead = units.firstIndex(where: { !$0.isLineSpace }) else { break }
            defer { l += 1 }
            var bodyStart: Int
            if units[lead] == 0x23 /* # */ {
                bodyStart = lead + 1
            } else if units[lead] == 0x2F, lead + 1 < units.endIndex, units[lead + 1] == 0x2F {
                bodyStart = lead + 2
            } else {
                continue
            }
            while bodyStart < units.endIndex, units[bodyStart].isLineSpace { bodyStart += 1 }
            var end = units.endIndex
            while end > bodyStart, units[end - 1].isLineSpace { end -= 1 }
            guard bodyStart < end else { continue }
            if units[bodyStart] == 0x3F || units[bodyStart] == 0x26 {
                let params = Self.params(source, in: (bodyStart + 1)..<end, line: l, leading: bodyStart, ownsLine: false)
                    .filter { !$0.nameRange.isEmpty }
                for (i, p) in params.enumerated() {
                    query.append(DisabledQuery(param: p, siblings: params.count, isFirstOnLine: i == 0))
                }
                continue
            }
            guard let colon = (bodyStart..<end).first(where: { source.unit(at: $0) == 0x3A }), colon > bodyStart else { continue }
            let nameRange = bodyStart..<colon
            let name = source.substring(nameRange)
            guard Self.isToken(name), !commentWords.contains(name.lowercased()) else { continue }
            var valueStart = colon + 1
            while valueStart < end, source.unit(at: valueStart)?.isLineSpace == true { valueStart += 1 }
            headers.append(DisabledHeader(line: l, marker: lead..<bodyStart, nameRange: nameRange, valueRange: valueStart..<end))
        }
        return (query, headers)
    }

    /// An RFC 9110 field name (`tchar`s only).
    static func isToken(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy { c in
            (c.value < 128 && (CharacterSet.alphanumerics.contains(c) || "!#$%&'*+-.^_`|~".unicodeScalars.contains(c)))
        }
    }

    static func bodyLayout(request: HTTPRequestDefinition, source: SourceText, range: Range<Int>) -> BodyLayout {
        let contentType = request.headers.last { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value.lowercased() ?? ""
        if request.body?.parts.contains(where: { if case .file = $0 { true } else { false } }) == true {
            return .readOnly("it sends a file (< ./path); edit it in the .http text.")
        }
        switch request.method {
        case "GRAPHQL": return .readOnly("GraphQL documents are edited in the .http text.")
        case "WEBSOCKET": return .readOnly("WebSocket messages are edited in the .http text.")
        default: break
        }
        if contentType.contains("multipart/") {
            return .readOnly("multipart bodies are edited in the .http text.")
        }
        if contentType.contains("x-www-form-urlencoded") {
            return .form(formParams(source, in: range))
        }
        let firstSolid = range.first { !(source.unit(at: $0)?.isJSONSpace ?? true) }
        if contentType.contains("json") || contentType.isEmpty || firstSolid.flatMap(source.unit(at:)) == 0x7B,
           let object = JSONObjectLayout.scan(source, range: range) {
            return .json(object)
        }
        return .text
    }

    static func formParams(_ source: SourceText, in range: Range<Int>) -> [FormParam] {
        var out: [FormParam] = []
        var start = range.lowerBound
        func flush(_ end: Int) {
            var s = start
            while s < end, source.unit(at: s)?.isJSONSpace == true { s += 1 }
            var e = end
            while e > s, source.unit(at: e - 1)?.isJSONSpace == true { e -= 1 }
            guard e > s else { return }
            let eq = (s..<e).first { source.unit(at: $0) == 0x3D }
            out.append(FormParam(range: s..<e, nameRange: s..<(eq ?? e), valueRange: eq.map { ($0 + 1)..<e }))
        }
        for p in range where source.unit(at: p) == 0x26 {
            flush(p)
            start = p + 1
        }
        flush(range.upperBound)
        return out
    }

    // MARK: The form

    var form: RequestForm {
        let s = { (r: Range<Int>) in source.substring(r) }
        let formBody: RequestForm.Body
        switch body {
        case .none: formBody = .none
        case .json(let o):
            formBody = .json(o.members.map { m in
                let key = s(m.keyRange)
                return RequestForm.JSONField(name: JSONLiteral.unquote(key) ?? key, rawValue: s(m.valueRange))
            })
        case .form(let params):
            formBody = .form(params.map { .init(name: s($0.nameRange), value: $0.valueRange.map(s) ?? "") })
        case .text: formBody = .text(bodyRange.map(s) ?? "")
        case .readOnly(let reason): formBody = .readOnly(text: bodyRange.map(s) ?? "", reason: reason)
        }
        return RequestForm(
            requestIndex: request.index,
            method: request.method,
            hasExplicitMethod: methodRange != nil,
            url: s(urlRange.lowerBound..<baseEnd),
            query: query.map { .init(name: s($0.nameRange), value: $0.valueRange.map(s) ?? "") },
            headers: headers.map { .init(name: s($0.nameRange), value: s($0.valueRange)) },
            body: formBody,
            disabledQuery: disabledQuery.map { .init(name: s($0.param.nameRange), value: $0.param.valueRange.map(s) ?? "") },
            disabledHeaders: disabledHeaders.map { .init(name: s($0.nameRange), value: s($0.valueRange)) },
            headerLines: headers.map(\.line),
            disabledHeaderLines: disabledHeaders.map(\.line)
        )
    }

    // MARK: Patches

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func patches(for edit: RequestFormEdit) throws -> [TextPatch] {
        let nl = source.newline
        switch edit {
        case .method(let method):
            if let methodRange { return [TextPatch(range: methodRange, replacement: method)] }
            return [.insert(method + " ", at: urlRange.lowerBound)]

        case .url(let url):
            return [TextPatch(range: urlRange.lowerBound..<baseEnd, replacement: url)]

        case .queryName(let i, let name):
            guard let q = query[safeIndex: i] else { throw RequestFormError.noSuchField("query parameter", i) }
            return [TextPatch(range: q.nameRange, replacement: name)]

        case .queryValue(let i, let value):
            guard let q = query[safeIndex: i] else { throw RequestFormError.noSuchField("query parameter", i) }
            if let v = q.valueRange { return [TextPatch(range: v, replacement: value)] }
            return [.insert("=" + value, at: q.nameRange.upperBound)]

        case .addQuery(let name, let value):
            return [addQueryPatch(name + "=" + value)]

        case .disableQuery(let i):
            guard let q = query[safeIndex: i] else { throw RequestFormError.noSuchField("query parameter", i) }
            let line = "# &" + source.substring(q.range)
            let after = disabledQuery.last?.param.line ?? lastURLLine
            if q.ownsLine, q.line == after {
                return [TextPatch(range: source.offset(line: q.line)..<source.contentEnd(line: q.line), replacement: line)]
            }
            return try patches(for: .removeQuery(i)) + [.insert(nl + line, at: source.contentEnd(line: after))]

        case .enableQuery(let i):
            guard let d = disabledQuery[safeIndex: i] else { throw RequestFormError.noSuchField("disabled query parameter", i) }
            return [removeDisabled(d), addQueryPatch(source.substring(d.param.range))]

        case .removeDisabledQuery(let i):
            guard let d = disabledQuery[safeIndex: i] else { throw RequestFormError.noSuchField("disabled query parameter", i) }
            return [removeDisabled(d)]

        case .disableHeader(let i):
            guard let h = headers[safeIndex: i] else { throw RequestFormError.noSuchField("header", i) }
            return [.insert("# ", at: h.nameRange.lowerBound)]

        case .enableHeader(let i):
            guard let h = disabledHeaders[safeIndex: i] else { throw RequestFormError.noSuchField("disabled header", i) }
            return [.delete(h.marker)]

        case .removeDisabledHeader(let i):
            guard let h = disabledHeaders[safeIndex: i] else { throw RequestFormError.noSuchField("disabled header", i) }
            return [.delete(source.wholeLineRange(h.line))]

        case .removeQuery(let i):
            guard let q = query[safeIndex: i] else { throw RequestFormError.noSuchField("query parameter", i) }
            var patches: [TextPatch]
            if q.ownsLine {
                patches = [.delete(source.wholeLineRange(q.line))]
            } else {
                patches = [.delete((q.separator ?? q.range.lowerBound)..<q.range.upperBound)]
            }
            // The first parameter keeps the `?`: the next one inherits it.
            if let sep = q.separator, source.unit(at: sep) == 0x3F, let next = query[safeIndex: i + 1], let nextSep = next.separator {
                patches.append(TextPatch(range: nextSep..<(nextSep + 1), replacement: "?"))
            }
            return patches

        case .headerName(let i, let name):
            guard let h = headers[safeIndex: i] else { throw RequestFormError.noSuchField("header", i) }
            return [TextPatch(range: h.nameRange, replacement: name)]

        case .headerValue(let i, let value):
            guard let h = headers[safeIndex: i] else { throw RequestFormError.noSuchField("header", i) }
            if h.valueRange.isEmpty && h.valueRange.lowerBound == h.colon + 1 && !value.isEmpty {
                return [.insert(" " + value, at: h.valueRange.lowerBound)]
            }
            return [TextPatch(range: h.valueRange, replacement: value)]

        case .addHeader(let name, let value):
            let after = headers.last?.line ?? lastURLLine
            return [.insert(nl + name + ": " + value, at: source.contentEnd(line: after))]

        case .removeHeader(let i):
            guard let h = headers[safeIndex: i] else { throw RequestFormError.noSuchField("header", i) }
            return [.delete(source.wholeLineRange(h.line))]

        case .bodyFieldName(let i, let name):
            switch body {
            case .json(let o):
                guard let m = o.members[safeIndex: i] else { throw RequestFormError.noSuchField("body field", i) }
                return [TextPatch(range: m.keyRange, replacement: JSONLiteral.quote(name))]
            case .form(let params):
                guard let f = params[safeIndex: i] else { throw RequestFormError.noSuchField("body field", i) }
                return [TextPatch(range: f.nameRange, replacement: name)]
            default:
                throw RequestFormError.bodyNotEditable("it has no fields.")
            }

        case .bodyFieldValue(let i, let value):
            switch body {
            case .json(let o):
                guard let m = o.members[safeIndex: i] else { throw RequestFormError.noSuchField("body field", i) }
                return [TextPatch(range: m.valueRange, replacement: value.json())]
            case .form(let params):
                guard let f = params[safeIndex: i] else { throw RequestFormError.noSuchField("body field", i) }
                if let v = f.valueRange { return [TextPatch(range: v, replacement: value.text)] }
                return [.insert("=" + value.text, at: f.nameRange.upperBound)]
            default:
                throw RequestFormError.bodyNotEditable("it has no fields.")
            }

        case .addBodyField(let name, let value):
            switch body {
            case .json(let o):
                return [jsonInsert(o, member: JSONLiteral.quote(name), value: value.json())]
            case .form(let params):
                let field = name + "=" + value.text
                guard let last = params.last else { throw RequestFormError.bodyNotEditable("the body is empty.") }
                return [.insert("&" + field, at: last.range.upperBound)]
            default:
                throw RequestFormError.bodyNotEditable("it has no fields.")
            }

        case .removeBodyField(let i):
            switch body {
            case .json(let o):
                guard o.members.indices.contains(i) else { throw RequestFormError.noSuchField("body field", i) }
                let m = o.members
                if m.count == 1 { return [.delete((o.open + 1)..<o.close)] }
                if i > 0 { return [.delete(m[i - 1].valueRange.upperBound..<m[i].valueRange.upperBound)] }
                return [.delete(m[0].keyRange.lowerBound..<m[1].keyRange.lowerBound)]
            case .form(let params):
                guard params.indices.contains(i) else { throw RequestFormError.noSuchField("body field", i) }
                if params.count == 1 { return [.delete(params[0].range)] }
                if i > 0 { return [.delete(params[i - 1].range.upperBound..<params[i].range.upperBound)] }
                return [.delete(params[0].range.lowerBound..<params[1].range.lowerBound)]
            default:
                throw RequestFormError.bodyNotEditable("it has no fields.")
            }

        case .bodyText(let text):
            if case .readOnly(let reason) = body { throw RequestFormError.bodyNotEditable(reason) }
            let normalized = source.normalizingNewlines(text)
            if let bodyRange { return [TextPatch(range: bodyRange, replacement: normalized)] }
            guard !normalized.isEmpty else { return [] }
            let after = headers.last?.line ?? lastURLLine
            return [.insert(nl + nl + normalized, at: source.contentEnd(line: after))]

        case .replaceBody(let new):
            let headEnd = source.contentEnd(line: headerSectionLastLine)
            if let bodyRange {
                guard let new else { return [.delete(headEnd..<bodyRange.upperBound)] }
                return [TextPatch(range: bodyRange, replacement: source.normalizingNewlines(new))]
            }
            guard let new else { return [] }
            return [.insert(nl + nl + source.normalizingNewlines(new), at: headEnd)]

        case .addTag(let name):
            guard tagLines(name).isEmpty else { return [] }
            return [.insert("# @" + name + nl, at: source.offset(line: request.requestLineRange.startLine))]

        case .removeTag(let name):
            return tagLines(name).map { .delete(source.wholeLineRange($0)) }

        case .setTag(let name, let value):
            let text = "@" + name + (value.isEmpty ? "" : " " + value)
            guard let line = tagLines(name).first else {
                return [.insert("# " + text + nl, at: source.offset(line: request.requestLineRange.startLine))]
            }
            let content = source.substring(source.offset(line: line)..<source.contentEnd(line: line))
            let trimmed = content.drop(while: { $0 == " " || $0 == "\t" })
            let marker = trimmed.hasPrefix("//") ? "// " : "# "
            return [TextPatch(range: (source.contentEnd(line: line) - trimmed.utf16.count)..<source.contentEnd(line: line), replacement: marker + text)]
        }
    }

    /// The last line of the URL, headers and commented-out parameters / headers.
    var headerSectionLastLine: Int {
        ([lastURLLine] + headers.map(\.line) + disabledHeaders.map(\.line) + disabledQuery.map(\.param.line)).max() ?? lastURLLine
    }

    /// A new last query parameter (`name=value` as written): after the `?` of the URL, on the
    /// request line, or as a new `&` continuation line when the query already uses them.
    private func addQueryPatch(_ param: String) -> TextPatch {
        guard let last = query.last else {
            return .insert((hasEmptyQueryMark ? "" : "?") + param, at: queryInsert)
        }
        if last.line != request.requestLineRange.startLine {
            return .insert(source.newline + source.indentation(ofLine: last.line) + "&" + param, at: source.contentEnd(line: last.line))
        }
        return .insert("&" + param, at: last.range.upperBound)
    }

    /// Removes a disabled parameter: its line when it is alone there, else its piece.
    private func removeDisabled(_ d: DisabledQuery) -> TextPatch {
        if d.siblings == 1 { return .delete(source.wholeLineRange(d.param.line)) }
        if d.isFirstOnLine, let next = disabledQuery.first(where: { $0.param.line == d.param.line && $0.param.range.lowerBound > d.param.range.lowerBound }) {
            // The line's leading `?` / `&` stays for the next parameter.
            return .delete(d.param.range.lowerBound..<next.param.range.lowerBound)
        }
        return .delete((d.param.separator ?? d.param.range.lowerBound)..<d.param.range.upperBound)
    }

    /// Lines before the request line that are a `# @name` / `// @name` tag.
    func tagLines(_ name: String) -> [Int] {
        let first = max(1, request.range.startLine)
        let requestLine = request.requestLineRange.startLine
        guard first < requestLine else { return [] }
        return (first..<requestLine).filter { line in
            let text = source.substring(source.offset(line: line)..<source.contentEnd(line: line))
            let trimmed = text.drop(while: { $0 == " " || $0 == "\t" })
            guard HTTPFileParser.isComment(trimmed) else { return false }
            let body = HTTPFileParser.commentBody(trimmed)
            guard body.hasPrefix("@") else { return false }
            return body.dropFirst().prefix(while: { !$0.isWhitespace }) == name
        }
    }

    /// A new last member, written like the existing ones (one per line with the same indent,
    /// or inline with the same separators).
    private func jsonInsert(_ o: JSONObjectLayout, member key: String, value: String) -> TextPatch {
        let nl = source.newline
        guard let first = o.members.first, let last = o.members.last else {
            let multiline = (o.open..<o.close).contains { source.unit(at: $0) == 0x0A || source.unit(at: $0) == 0x0D }
            if multiline {
                let line = lineOf(o.open)
                return .insert(nl + source.indentation(ofLine: line) + "  " + key + ": " + value, at: o.open + 1)
            }
            return .insert(key + ": " + value, at: o.open + 1)
        }
        let colon = source.substring(first.keyRange.upperBound..<first.valueRange.lowerBound)
        let multiline = (o.open..<first.keyRange.lowerBound).contains { source.unit(at: $0) == 0x0A || source.unit(at: $0) == 0x0D }
        let entry = key + colon + value
        if multiline {
            let line = lineOf(last.keyRange.lowerBound)
            let indentEnd = last.keyRange.lowerBound
            let lineStart = source.lineStarts[line - 1]
            let indent = source.substring(lineStart..<indentEnd).allSatisfy { $0 == " " || $0 == "\t" }
                ? source.substring(lineStart..<indentEnd) : source.indentation(ofLine: line)
            return .insert("," + nl + indent + entry, at: last.valueRange.upperBound)
        }
        var separator = ", "
        if o.members.count >= 2 {
            separator = source.substring(o.members[0].valueRange.upperBound..<o.members[1].keyRange.lowerBound)
        }
        return .insert(separator + entry, at: last.valueRange.upperBound)
    }

    private func lineOf(_ offset: Int) -> Int {
        var lo = 0
        var hi = source.lineStarts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if source.lineStarts[mid] <= offset { lo = mid } else { hi = mid - 1 }
        }
        return lo + 1
    }
}

extension Array {
    subscript(safeIndex index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
