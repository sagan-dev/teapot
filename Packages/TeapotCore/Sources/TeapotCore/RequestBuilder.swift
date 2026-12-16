import Foundation

/// A request with all variables substituted and the body materialised — ready to send.
public struct PreparedRequest: Hashable, Sendable {
    public var method: String
    public var url: URL
    public var headers: [HTTPHeader]
    public var body: Data?
    public var followRedirects: Bool
    public var timeout: TimeInterval?
    /// Variables that could not be resolved (left as `{{name}}` in the output).
    public var unresolvedVariables: [String]
    /// Set for `GRAPHQL` requests: the operation that is sent and how to map error locations.
    public var graphQL: GQLPreparedOperation?

    public init(method: String, url: URL, headers: [HTTPHeader] = [], body: Data? = nil,
                followRedirects: Bool = true, timeout: TimeInterval? = nil, unresolvedVariables: [String] = [],
                graphQL: GQLPreparedOperation? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.followRedirects = followRedirects
        self.timeout = timeout
        self.unresolvedVariables = unresolvedVariables
        self.graphQL = graphQL
    }

    public var urlRequest: URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = method
        for h in headers { r.addValue(h.value, forHTTPHeaderField: h.name) }
        r.httpBody = body
        if let timeout { r.timeoutInterval = timeout }
        return r
    }

    /// `curl` command line equivalent (single-quoted for POSIX shells).
    public var curlCommand: String {
        if graphQL?.isWebSocket == true {
            return "# GraphQL subscription over WebSocket (graphql-transport-ws) — not expressible as cURL\n# \(url.absoluteString)\n"
                + (body.flatMap { String(data: $0, encoding: .utf8) }.map { "# subscribe payload: \($0)" } ?? "")
        }
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        var parts = ["curl"]
        if method != "GET" || body != nil { parts += ["-X", method] }
        parts.append(q(url.absoluteString))
        for h in headers { parts += ["-H", q("\(h.name): \(h.value)")] }
        if let body {
            if let s = String(data: body, encoding: .utf8) { parts += ["--data-raw", q(s)] } else { parts += ["--data-binary", "@-"] }
        }
        if followRedirects { parts.append("-L") }
        return parts.joined(separator: " ")
    }
}

public enum RequestBuildError: Error, Equatable, CustomStringConvertible {
    case invalidURL(String)
    case unresolvedVariables([String])
    case bodyFileNotFound(String)
    case unsupportedMethod(String)
    case invalidGraphQLVariables(String)
    case graphQLQueryFileNotFound(String)
    case graphQLOperationNotFound(String)

    public var description: String {
        switch self {
        case .invalidURL(let s): "Invalid URL: \(s)"
        case .unresolvedVariables(let names): "Unresolved variables: " + names.joined(separator: ", ")
        case .bodyFileNotFound(let p): "Body file not found: \(p)"
        case .unsupportedMethod(let m): "\(m) requests are not supported yet"
        case .invalidGraphQLVariables(let m): "GraphQL variables are not valid JSON: \(m)"
        case .graphQLQueryFileNotFound(let p): "GraphQL query file not found: \(p)"
        case .graphQLOperationNotFound(let n): "Operation \"\(n)\" is not defined in the document"
        }
    }
}

public struct RequestBuilder: Sendable {
    public var resolver: VariableResolver
    /// Directory of the `.http` file; relative `< ./file` paths are resolved against it.
    public var baseDirectory: URL?
    /// When true (default), unresolved variables in the URL are an error.
    public var failOnUnresolvedURLVariables = true
    /// `GRAPHQL`: the operation to send (picker / caret); falls back to `# @operation` and the first operation.
    public var graphQLOperationName: String?
    /// `GRAPHQL` with `# @apq`: `nil` derives `.hashOnly` from the tag; the runner sets `.register` for the retry.
    public var persistedQuery: GQLPersistedQueryMode?

    public init(resolver: VariableResolver, baseDirectory: URL?) {
        self.resolver = resolver
        self.baseDirectory = baseDirectory
    }

    public func build(_ def: HTTPRequestDefinition) throws -> PreparedRequest {
        guard !["WEBSOCKET", "GRPC"].contains(def.method) else { throw RequestBuildError.unsupportedMethod(def.method) }
        var unresolved: [String] = []

        let urlResult = resolver.resolve(def.url)
        unresolved += urlResult.unresolved
        if failOnUnresolvedURLVariables, !urlResult.unresolved.isEmpty {
            throw RequestBuildError.unresolvedVariables(urlResult.unresolved)
        }
        let url = try Self.makeURL(urlResult.text)
        if def.method == "GRAPHQL" { return try buildGraphQL(def, url: url, unresolved: unresolved) }

        var headers: [HTTPHeader] = []
        for h in def.headers {
            let name = resolver.resolve(h.name)
            let value = resolver.resolve(h.value)
            unresolved += name.unresolved + value.unresolved
            headers.append(HTTPHeader(name: name.text, value: Self.expandBasicAuth(name: name.text, value: value.text), line: h.line))
        }
        // Multipart bodies need CRLF line breaks (as the JetBrains client sends them).
        let isMultipart = headers.contains { $0.name.lowercased() == "content-type" && $0.value.lowercased().hasPrefix("multipart/") }

        var body: Data?
        if let b = def.body {
            var data = Data()
            for (i, part) in b.parts.enumerated() {
                if i > 0 {
                    if isMultipart { data.append(0x0D) }
                    data.append(0x0A)
                }
                switch part {
                case .text(let s):
                    let r = resolver.resolve(s)
                    unresolved += r.unresolved
                    let text = isMultipart
                        ? r.text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
                        : r.text
                    data.append(Data(text.utf8))
                case .file(let path):
                    let resolvedPath = resolver.resolve(path).text
                    let fileURL = resolveFile(resolvedPath)
                    guard let contents = try? Data(contentsOf: fileURL) else {
                        throw RequestBuildError.bodyFileNotFound(resolvedPath)
                    }
                    data.append(contents)
                }
            }
            body = data
        }
        let method = def.method
        var seen = Set<String>()
        return PreparedRequest(
            method: method, url: url, headers: headers, body: body,
            followRedirects: def.followRedirects, timeout: def.timeout,
            unresolvedVariables: unresolved.filter { seen.insert($0).inserted }
        )
    }

    /// A `WEBSOCKET` request: resolved URL (`ws://` added when missing), headers and scripted steps.
    public func buildWebSocket(_ def: HTTPRequestDefinition) throws -> (request: PreparedRequest, steps: [WebSocketStep]) {
        var unresolved: [String] = []
        let urlResult = resolver.resolve(def.url)
        unresolved += urlResult.unresolved
        if failOnUnresolvedURLVariables, !urlResult.unresolved.isEmpty {
            throw RequestBuildError.unresolvedVariables(urlResult.unresolved)
        }
        var text = urlResult.text.trimmingCharacters(in: .whitespaces)
        if !text.contains("://") { text = "ws://" + text }
        guard let url = URL(string: text), url.host != nil, ["ws", "wss", "http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw RequestBuildError.invalidURL(text)
        }
        let headers = resolvedHeaders(def, unresolved: &unresolved)
        var script = ""
        for (i, part) in (def.body?.parts ?? []).enumerated() {
            if i > 0 { script += "\n" }
            switch part {
            case .text(let s):
                let r = resolver.resolve(s)
                unresolved += r.unresolved
                script += r.text
            case .file(let path):
                let resolvedPath = resolver.resolve(path).text
                guard let contents = try? String(contentsOf: resolveFile(resolvedPath), encoding: .utf8) else {
                    throw RequestBuildError.bodyFileNotFound(resolvedPath)
                }
                script += resolver.resolve(contents).text
            }
        }
        var seen = Set<String>()
        let prepared = PreparedRequest(method: "WEBSOCKET", url: url, headers: headers, body: script.isEmpty ? nil : Data(script.utf8),
                                       followRedirects: false, timeout: def.timeout,
                                       unresolvedVariables: unresolved.filter { seen.insert($0).inserted })
        return (prepared, WebSocketScript.parse(script))
    }

    /// `Authorization: Basic user password` → `Basic base64(user:password)` (JetBrains syntax).
    static func expandBasicAuth(name: String, value: String) -> String {
        guard name.caseInsensitiveCompare("Authorization") == .orderedSame else { return value }
        let parts = value.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3, parts[0].caseInsensitiveCompare("Basic") == .orderedSame else { return value }
        return "Basic " + Data("\(parts[1]):\(parts[2])".utf8).base64EncodedString()
    }

    func resolveFile(_ path: String) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded) }
        let base = baseDirectory ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        return base.appendingPathComponent(expanded).standardizedFileURL
    }

    /// Resolved headers (`Authorization: Basic user pass` expanded).
    public func resolvedHeaders(_ def: HTTPRequestDefinition, unresolved: inout [String]) -> [HTTPHeader] {
        def.headers.map { h in
            let name = resolver.resolve(h.name)
            let value = resolver.resolve(h.value)
            unresolved += name.unresolved + value.unresolved
            return HTTPHeader(name: name.text, value: Self.expandBasicAuth(name: name.text, value: value.text), line: h.line)
        }
    }

    static func makeURL(_ string: String) throws -> URL {
        var s = string.trimmingCharacters(in: .whitespaces)
        if !s.contains("://") { s = "http://" + s }
        if let url = URL(string: s), url.host != nil { return url }
        // Percent-encode characters such as spaces or `{` that the user typed literally.
        let allowed = CharacterSet.urlQueryAllowed.union(.urlPathAllowed).union(CharacterSet(charactersIn: "#%"))
        if let encoded = s.addingPercentEncoding(withAllowedCharacters: allowed),
           let url = URL(string: encoded), url.host != nil {
            return url
        }
        throw RequestBuildError.invalidURL(string)
    }
}
