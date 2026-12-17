import Foundation

/// Builds mock routes from `.http` files and OpenAPI documents.
///
/// `.http` requests become routes when they carry a response:
/// - a Teapot `# @mock` directive (a comment, ignored by the JetBrains client):
///   `# @mock 404`, `# @mock 200 ./mocks/tea.json`, or `# @mock 201` followed by an inline
///   response in `# |` comment lines (optional header lines, an empty `# |` line, the body);
/// - a JetBrains response reference `<> ./2026-01-01T120000.200.json` (the body of a saved
///   response; the status comes from the file name, the content type from the extension).
///   A `# @mock` directive wins over `<>` references; of several references the first is used.
public enum MockRouteBuilder {
    public static let tag = "mock"

    public struct Problem: Hashable, Sendable {
        public var file: String
        public var line: Int
        public var message: String
    }

    /// Routes of one `.http` file.
    /// - Parameters:
    ///   - relativePath: shown in the route list (`api/teas.http`).
    ///   - variables: known variables (environment, file `@vars`) used to turn the URL into a
    ///     path; unknown `{{vars}}` in the path match any segment.
    ///   - extraDirectories: where `<>` response files are also looked up (JetBrains keeps them
    ///     in `.idea/httpRequests`).
    public static func routes(
        file: HTTPFile, text: String, relativePath: String, baseDirectory: URL?,
        variables: [String: String] = [:], extraDirectories: [URL] = [],
        problems: inout [Problem]
    ) -> [MockRoute] {
        let lines = text.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        var out: [MockRoute] = []
        for request in file.requests {
            guard !["GRAPHQL", "WEBSOCKET"].contains(request.method.uppercased()) else { continue }
            let name = request.displayName
            let line = request.requestLineRange.startLine
            func problem(_ message: String) { problems.append(Problem(file: relativePath, line: line, message: message)) }
            let response: MockResponse?
            let summary: String
            do {
                if let directive = request.tags[tag] {
                    let inline = inlineResponseLines(lines, request: request)
                    (response, summary) = try mockDirective(directive, inline: inline, baseDirectory: baseDirectory)
                } else if let ref = responseReferences(lines, request: request).first {
                    let url = try locate(ref, baseDirectory: baseDirectory, extraDirectories: extraDirectories)
                    response = try responseFile(url)
                    summary = "\(response!.status) · \(url.lastPathComponent)"
                } else {
                    continue
                }
            } catch {
                problem(String(describing: error))
                continue
            }
            guard let response else { continue }
            let path = path(ofURL: request.url, variables: variables.merging(file.variables) { a, _ in a })
            out.append(MockRoute(
                method: request.method, pattern: MockPathPattern(template: path),
                source: .http(file: relativePath, request: name, line: line), body: .fixed(response), summary: summary))
        }
        return out
    }

    /// Routes of an OpenAPI document: every operation, mounted at its path and also below the
    /// path of the first server URL (`https://api.example.com/v1` → `/v1/teas`).
    public static func routes(openAPI document: OpenAPIDocument, collection: String) -> [MockRoute] {
        var out: [MockRoute] = []
        for op in document.operations {
            var prefixes: Set<String> = [""]
            if let server = op.servers.first ?? document.servers.first { prefixes.insert(serverPath(server.resolvedURL())) }
            let statuses = op.responses.map(\.status)
            let summary = "OpenAPI · " + (statuses.isEmpty ? "no responses" : statuses.joined(separator: ", "))
            for prefix in prefixes.sorted() {
                out.append(MockRoute(
                    method: op.method, pattern: MockPathPattern(template: prefix + op.path),
                    source: .openAPI(collection: collection, operation: op.operationId ?? op.id),
                    body: .openAPI(op), summary: summary))
            }
        }
        return out
    }

    /// The path of a server URL (`https://h/v1` → `/v1`, `/v1/` → `/v1`, `https://h` → ``).
    static func serverPath(_ url: String) -> String {
        var s = url
        if let r = s.range(of: "://") {
            s = String(s[r.upperBound...])
            guard let slash = s.firstIndex(of: "/") else { return "" }
            s = String(s[slash...])
        }
        while s.hasSuffix("/") { s.removeLast() }
        return s.hasPrefix("/") ? s : (s.isEmpty ? "" : "/" + s)
    }

    /// The path template of a request URL: known variables substituted, scheme and host
    /// (or a leading `{{host}}` placeholder) removed, query and fragment dropped.
    public static func path(ofURL url: String, variables: [String: String] = [:]) -> String {
        var s = substitute(url.trimmingCharacters(in: .whitespaces), variables)
        if let q = s.firstIndex(where: { $0 == "?" || $0 == "#" }) { s = String(s[..<q]) }
        if let r = s.range(of: "://") {
            let rest = s[r.upperBound...]
            s = rest.firstIndex(of: "/").map { String(rest[$0...]) } ?? "/"
        } else if s.hasPrefix("{{"), let close = s.range(of: "}}") {
            // `{{host}}/teas` — an unresolved host placeholder.
            let rest = s[close.upperBound...]
            s = rest.hasPrefix("/") ? String(rest) : "/" + rest
        } else if !s.hasPrefix("/") {
            // `localhost:8080/teas`, `example.com/teas`
            s = s.firstIndex(of: "/").map { String(s[$0...]) } ?? "/"
        }
        return s.isEmpty ? "/" : s
    }

    /// Replaces `{{name}}` with known values (a few rounds for nested variables).
    static func substitute(_ text: String, _ variables: [String: String]) -> String {
        guard !variables.isEmpty else { return text }
        var s = text
        for _ in 0..<4 {
            var changed = false
            for (k, v) in variables where s.contains("{{\(k)}}") {
                s = s.replacingOccurrences(of: "{{\(k)}}", with: v)
                changed = true
            }
            if !changed { break }
        }
        return s
    }

    // MARK: `# @mock`

    enum MockError: Error, CustomStringConvertible, Equatable {
        case badStatus(String)
        case missingFile(String)

        var description: String {
            switch self {
            case .badStatus(let s): "# @mock: \"\(s)\" is not an HTTP status (100–599)."
            case .missingFile(let p): "Response file \(p) not found."
            }
        }
    }

    /// `# @mock [status] [file]` plus inline `# |` lines.
    static func mockDirective(_ value: String, inline: [String], baseDirectory: URL?) throws -> (MockResponse, String) {
        var parts = value.split(whereSeparator: \.isWhitespace).map(String.init)
        var status: Int?
        if let first = parts.first, first.allSatisfy(\.isNumber) {
            guard let s = Int(first), (100...599).contains(s) else { throw MockError.badStatus(first) }
            status = s
            parts.removeFirst()
        } else if let first = parts.first, !looksLikePath(first) {
            throw MockError.badStatus(first)
        }
        if !parts.isEmpty {
            let filePath = DataBinding.unquote(parts.joined(separator: " "))
            let url = try locate(filePath, baseDirectory: baseDirectory, extraDirectories: [])
            var r = try responseFile(url)
            if let status { r.status = status }
            return (r, "\(r.status) · \(url.lastPathComponent)")
        }
        var r = parseInline(inline)
        r.status = status ?? 200
        return (r, inline.isEmpty ? "\(r.status) · empty" : "\(r.status) · inline")
    }

    static func looksLikePath(_ s: String) -> Bool {
        s.hasPrefix("./") || s.hasPrefix("../") || s.hasPrefix("/") || s.hasPrefix("~") || s.hasPrefix("\"") || s.hasPrefix("'") || s.contains(".")
    }

    /// The `# |` (or `// |`) lines of the request's comment block, without the marker.
    static func inlineResponseLines(_ lines: [String], request: HTTPRequestDefinition) -> [String] {
        let first = max(0, request.range.startLine - 1)
        let last = min(lines.count, max(first, request.requestLineRange.startLine - 1))
        var out: [String] = []
        for i in first..<last {
            let t = lines[i].trimmingCharacters(in: .whitespaces)
            var body: Substring
            if t.hasPrefix("#"), !t.hasPrefix("###") { body = t.dropFirst() } else if t.hasPrefix("//") { body = t.dropFirst(2) } else { continue }
            body = body.drop(while: { $0 == " " })
            guard body.hasPrefix("|") else { continue }
            body = body.dropFirst()
            if body.hasPrefix(" ") { body = body.dropFirst() }
            out.append(String(body))
        }
        return out
    }

    /// Optional `Name: value` header lines, an empty line, then the body. Without an empty
    /// line every line is body. A JSON body gets `Content-Type: application/json`.
    static func parseInline(_ lines: [String]) -> MockResponse {
        var headers: [HTTPHeader] = []
        var bodyLines = lines
        if let blank = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }), blank > 0,
           lines[..<blank].allSatisfy(isHeaderLine) {
            headers = lines[..<blank].map { line in
                let colon = line.firstIndex(of: ":")!
                return HTTPHeader(name: String(line[..<colon]).trimmingCharacters(in: .whitespaces),
                                  value: String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
            }
            bodyLines = Array(lines[(blank + 1)...])
        }
        while bodyLines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { bodyLines.removeFirst() }
        while bodyLines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { bodyLines.removeLast() }
        let body = bodyLines.joined(separator: "\n")
        if !body.isEmpty, !headers.contains(where: { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }) {
            let t = body.trimmingCharacters(in: .whitespaces)
            let type = (t.hasPrefix("{") || t.hasPrefix("[")) && (try? SpecValue.parseJSON(t)) != nil
                ? "application/json" : t.hasPrefix("<") ? "application/xml" : "text/plain; charset=utf-8"
            headers.append(HTTPHeader(name: "Content-Type", value: type))
        }
        return MockResponse(status: 200, headers: headers, body: Data(body.utf8))
    }

    static func isHeaderLine(_ line: String) -> Bool {
        guard let colon = line.firstIndex(of: ":"), colon > line.startIndex else { return false }
        return line[..<colon].allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    // MARK: `<>` response references

    /// Paths of the request's `<> file` lines, in order.
    static func responseReferences(_ lines: [String], request: HTTPRequestDefinition) -> [String] {
        let first = max(0, request.range.startLine - 1)
        let last = min(lines.count, request.range.endLine)
        guard first < last else { return [] }
        return lines[first..<last].compactMap { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("<>") else { return nil }
            let p = t.dropFirst(2).trimmingCharacters(in: .whitespaces)
            return p.isEmpty ? nil : DataBinding.unquote(p)
        }
    }

    static func locate(_ path: String, baseDirectory: URL?, extraDirectories: [URL]) throws -> URL {
        let primary = DataBinding(path: path).url(relativeTo: baseDirectory)
        if FileManager.default.fileExists(atPath: primary.path) { return primary }
        let name = (path as NSString).lastPathComponent
        for dir in extraDirectories {
            let u = dir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        throw MockError.missingFile(path)
    }

    /// A saved response body (`2026-01-01T120000.200.json` → status 200, JSON).
    static func responseFile(_ url: URL) throws -> MockResponse {
        let data = try Data(contentsOf: url)
        return MockResponse(status: status(inFileName: url.lastPathComponent) ?? 200,
                            headers: [HTTPHeader(name: "Content-Type", value: MockResponse.contentType(forExtension: url.pathExtension))],
                            body: data)
    }

    /// The status of a JetBrains response file name (`….200.json`).
    static func status(inFileName name: String) -> Int? {
        let parts = name.split(separator: ".")
        guard parts.count >= 3, let s = Int(parts[parts.count - 2]), (100...599).contains(s) else { return nil }
        return s
    }
}
