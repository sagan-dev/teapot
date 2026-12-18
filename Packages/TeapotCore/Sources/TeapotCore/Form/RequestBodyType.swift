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

    /// The edits that turn the request into this type (empty when it already is).
    public func edits(text: String, requestIndex index: Int) throws -> [RequestFormEdit] {
        guard let layout = RequestLayout(text: text, requestIndex: index) else { throw RequestFormError.requestNotFound(index) }
        let current = Self.detect(layout)
        guard current != self else { return [] }
        let form = layout.form
        var edits: [RequestFormEdit] = []

        // Method: GraphQL is a method of its own in JetBrains' format.
        if self == .graphQL {
            edits.append(.method("GRAPHQL"))
        } else if current == .graphQL {
            edits.append(.method("POST"))
        } else if self != .none, ["GET", "HEAD"].contains(form.method) {
            edits.append(.method("POST"))
        }

        // Content-Type: changed in place, added after the headers, or removed.
        let ct = form.headers.lastIndex { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }
        switch (ct, contentType) {
        case (let i?, let value?): if form.headers[i].value != value { edits.append(.headerValue(i, value)) }
        case (nil, let value?): edits.append(.addHeader(name: "Content-Type", value: value))
        case (let i?, nil): edits.append(.removeHeader(i))
        case (nil, nil): break
        }

        edits.append(.replaceBody(convertedBody(from: form.body, current: current, existing: layout.request.body?.sourceText)))
        return edits
    }

    /// The new body text (nil: no body).
    func convertedBody(from body: RequestForm.Body, current: RequestBodyType, existing: String?) -> String? {
        switch self {
        case .none:
            return nil
        case .json:
            if case .form(let fields) = body {
                guard !fields.isEmpty else { return "{}" }
                return "{\n" + fields.map { "  " + JSONLiteral.quote($0.name) + ": " + Self.jsonValue($0.value) }.joined(separator: ",\n") + "\n}"
            }
            if current == .text, let existing, Self.isJSON(existing) { return existing }
            return "{\n  \"name\": \"value\"\n}"
        case .form:
            if case .json(let fields) = body, !fields.isEmpty {
                return fields.map { $0.name + "=" + ($0.stringValue ?? $0.rawValue) }.joined(separator: "&")
            }
            return "name=value"
        case .multipart:
            let b = Self.boundary
            return "--\(b)\nContent-Disposition: form-data; name=\"field\"\n\nvalue\n--\(b)\nContent-Disposition: form-data; name=\"file\"; filename=\"file.txt\"\nContent-Type: text/plain\n\n< ./file.txt\n--\(b)--"
        case .text:
            if let existing, [.json, .form].contains(current) { return existing }
            return "text"
        case .graphQL:
            return "query {\n  __typename\n}"
        case .file:
            return "< ./file.bin"
        }
    }

    /// A form value as a JSON value: numbers, booleans, null and `{{variables}}` as written.
    static func jsonValue(_ v: String) -> String {
        let t = v.trimmingCharacters(in: .whitespaces)
        if ["true", "false", "null"].contains(t) || (Double(t) != nil && !t.isEmpty) || (t.hasPrefix("{{") && t.hasSuffix("}}")) { return t }
        return JSONLiteral.quote(v.removingPercentEncoding ?? v)
    }

    static func isJSON(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("{") || t.hasPrefix("[")
    }
}
