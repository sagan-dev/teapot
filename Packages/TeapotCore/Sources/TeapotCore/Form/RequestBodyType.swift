import Foundation

/// M13: the Body tab's type picker. The type is read from the request (method, `Content-Type`,
/// body shape) and a change is written as Form edits: the `Content-Type` header, the method for
/// GraphQL, and the body converted where it can be (JSON ↔ form fields) or a small template.
public enum RequestBodyType: String, CaseIterable, Sendable, Identifiable {
    case none = "None"
    case json = "JSON"
    case form = "Form URL-encoded"
    case multipart = "Multipart"
    case text = "Raw text"
    case graphQL = "GraphQL"
    case file = "Binary file"

    public var id: String { rawValue }

    /// The `Content-Type` the type writes (nil: none; GraphQL sets its own when sent).
    public var contentType: String? {
        switch self {
        case .none, .graphQL: nil
        case .json: "application/json"
        case .form: "application/x-www-form-urlencoded"
        case .multipart: "multipart/form-data; boundary=\(Self.boundary)"
        case .text: "text/plain"
        case .file: "application/octet-stream"
        }
    }

    static let boundary = "TeapotBoundary"

    /// The type of the request at `index` of `text`.
    public init?(text: String, requestIndex index: Int) {
        guard let layout = RequestLayout(text: text, requestIndex: index) else { return nil }
        self = Self.detect(layout)
    }

    static func detect(_ layout: RequestLayout) -> RequestBodyType {
        let request = layout.request
        if request.method == "GRAPHQL" { return .graphQL }
        guard let body = request.body else { return .none }
        let contentType = request.headers.last { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value.lowercased() ?? ""
        if contentType.contains("multipart/") { return .multipart }
        if body.parts.count == 1, case .file = body.parts[0] {
            return contentType.contains("json") ? .json : contentType.hasPrefix("text/") ? .text : .file
        }
        if contentType.contains("x-www-form-urlencoded") { return .form }
        if case .json = layout.body { return .json }
        if contentType.contains("json") { return .json }
        return .text
    }

    /// What a change of type writes, and what it costs.
    public struct Change: Sendable {
        public var edits: [RequestFormEdit]
        /// The request's current body is dropped (replaced by a template or nothing), not converted.
        public var discardsBody: Bool
        /// The method the change writes (GET → POST when a body is added, GRAPHQL …).
        public var newMethod: String?
    }

    public enum ConversionError: Error, Equatable, CustomStringConvertible {
        /// JSON ↔ form would change or drop data; the reason says what.
        case lossy(String)

        public var description: String {
            switch self { case .lossy(let why): "Not converted: \(why). Edit the body in the .http text, or pick the type again after." }
        }
    }

    /// The edits that turn the request into this type (empty when it already is).
    public func edits(text: String, requestIndex index: Int) throws -> [RequestFormEdit] {
        try change(text: text, requestIndex: index).edits
    }

    public func change(text: String, requestIndex index: Int) throws -> Change {
        guard let layout = RequestLayout(text: text, requestIndex: index) else { throw RequestFormError.requestNotFound(index) }
        let current = Self.detect(layout)
        guard current != self else { return Change(edits: [], discardsBody: false, newMethod: nil) }
        let form = layout.form
        var edits: [RequestFormEdit] = []
        var method: String?

        // Method: GraphQL is a method of its own in JetBrains' format.
        if self == .graphQL {
            method = "GRAPHQL"
        } else if current == .graphQL {
            method = "POST"
        } else if self != .none, ["GET", "HEAD"].contains(form.method) {
            method = "POST"
        }
        if let method { edits.append(.method(method)) }

        // Content-Type: changed in place, added after the headers, or removed.
        let ct = form.headers.lastIndex { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }
        switch (ct, contentType) {
        case (let i?, let value?): if form.headers[i].value != value { edits.append(.headerValue(i, value)) }
        case (nil, let value?): edits.append(.addHeader(name: "Content-Type", value: value))
        case (let i?, nil): edits.append(.removeHeader(i))
        case (nil, nil): break
        }

        let existing = layout.request.body?.sourceText
        let body = try convertedBody(from: form.body, current: current, existing: existing)
        edits.append(.replaceBody(body.text))
        let hadBody = !(existing ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return Change(edits: edits, discardsBody: hadBody && !body.kept, newMethod: method)
    }

    /// The new body text (nil: no body) and whether it carries the old body's content over.
    func convertedBody(from body: RequestForm.Body, current: RequestBodyType, existing: String?) throws -> (text: String?, kept: Bool) {
        let isEmpty = (existing ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch self {
        case .none:
            return (nil, false)
        case .json:
            if current == .form, !isEmpty, let existing { return (try FormJSON.json(fromForm: existing), true) }
            if current == .text, let existing, Self.isJSON(existing) { return (existing, true) }
            return ("{\n  \"name\": \"value\"\n}", false)
        case .form:
            if current == .json, !isEmpty {
                guard case .json(let fields) = body else { throw ConversionError.lossy("the JSON body is not one object (an array, or not valid JSON)") }
                return (try FormJSON.form(fromJSON: fields), true)
            }
            return ("name=value", false)
        case .multipart:
            let b = Self.boundary
            return ("--\(b)\nContent-Disposition: form-data; name=\"field\"\n\nvalue\n--\(b)\nContent-Disposition: form-data; name=\"file\"; filename=\"file.txt\"\nContent-Type: text/plain\n\n< ./file.txt\n--\(b)--", false)
        case .text:
            if let existing, [.json, .form].contains(current) { return (existing, true) }
            return ("text", false)
        case .graphQL:
            return ("query {\n  __typename\n}", false)
        case .file:
            return ("< ./file.bin", false)
        }
    }

    static func isJSON(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("{") || t.hasPrefix("[")
    }
}

/// Lossless JSON object ↔ `application/x-www-form-urlencoded` conversion. Anything that would not
/// come back the same (nested values, duplicate keys, a string that reads as a number …) is refused.
enum FormJSON {
    /// A JSON number, as JSON writes it (no `00123`, `+48`, `nan` or `inf`).
    static func isJSONNumber(_ s: String) -> Bool {
        s.wholeMatch(of: /-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?/) != nil
    }

    static func isLiteral(_ s: String) -> Bool { isJSONNumber(s) || ["true", "false", "null"].contains(s) }

    /// `{{name}}` with nothing around it.
    static func isVariable(_ s: String) -> Bool {
        s.wholeMatch(of: /\{\{[^{}]+\}\}/) != nil
    }

    // MARK: form → JSON

    static func json(fromForm text: String) throws -> String {
        var seen = Set<String>()
        var members: [String] = []
        for raw in text.split(separator: "&", omittingEmptySubsequences: false) {
            let pair = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if pair.isEmpty { continue }
            guard let eq = pair.firstIndex(of: "=") else {
                throw RequestBodyType.ConversionError.lossy("“\(pair)” has no value (name=value)")
            }
            let name = decode(String(pair[..<eq]))
            let value = decode(String(pair[pair.index(after: eq)...]))
            guard seen.insert(name).inserted else {
                throw RequestBodyType.ConversionError.lossy("“\(name)” appears more than once; a JSON object has one value per key")
            }
            // Numbers (as JSON writes them), booleans and null become JSON values; the rest,
            // `{{variables}}` included, stays a string.
            let json = isLiteral(value) ? value : JSONLiteral.quote(value)
            members.append("  " + JSONLiteral.quote(name) + ": " + json)
        }
        return members.isEmpty ? "{}" : "{\n" + members.joined(separator: ",\n") + "\n}"
    }

    // MARK: JSON → form

    static func form(fromJSON fields: [RequestForm.JSONField]) throws -> String {
        var seen = Set<String>()
        var pairs: [String] = []
        for f in fields {
            guard seen.insert(f.name).inserted else {
                throw RequestBodyType.ConversionError.lossy("“\(f.name)” appears more than once")
            }
            let raw = f.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let value: String
            if let s = f.stringValue {
                // A string that would come back as a number, boolean or null.
                guard !isLiteral(s) else {
                    throw RequestBodyType.ConversionError.lossy("“\(f.name)” is the string \"\(s)\"; as a form field it would come back as \(s)")
                }
                value = s
            } else if isLiteral(raw) {
                value = raw
            } else if isVariable(raw) {
                throw RequestBodyType.ConversionError.lossy("“\(f.name)” is \(raw) without quotes; a form field would bring it back as a string")
            } else {
                throw RequestBodyType.ConversionError.lossy("“\(f.name)” holds an object or array, which a form field cannot")
            }
            pairs.append(encode(f.name) + "=" + encode(value))
        }
        return pairs.joined(separator: "&")
    }

    // MARK: Encoding

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// Percent-encoding (space as `+`); `{{variables}}` are left as written.
    static func encode(_ s: String) -> String {
        segments(s).map { seg, isVar in
            isVar ? seg : seg.split(separator: " ", omittingEmptySubsequences: false)
                .map { $0.addingPercentEncoding(withAllowedCharacters: unreserved) ?? String($0) }
                .joined(separator: "+")
        }.joined()
    }

    /// `+` is a space and `%XX` a byte; `{{variables}}` are left as written.
    static func decode(_ s: String) -> String {
        segments(s).map { seg, isVar in
            if isVar { return seg }
            let spaced = seg.replacingOccurrences(of: "+", with: " ")
            return spaced.removingPercentEncoding ?? spaced
        }.joined()
    }

    private static func segments(_ s: String) -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        var rest = Substring(s)
        while let open = rest.range(of: "{{"), let close = rest.range(of: "}}", range: open.upperBound..<rest.endIndex) {
            if open.lowerBound > rest.startIndex { out.append((String(rest[..<open.lowerBound]), false)) }
            out.append((String(rest[open.lowerBound..<close.upperBound]), true))
            rest = rest[close.upperBound...]
        }
        if !rest.isEmpty { out.append((String(rest), false)) }
        return out
    }
}
