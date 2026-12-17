import Foundation

/// What a pasted or dropped blob is, so Import (and the editor, and the sidebar) can pick the
/// right pipeline without asking: cURL, Postman, HAR, an OpenAPI / Swagger document, a URL,
/// JetBrains `.http` text or a file path.
public enum ImportKind: Hashable, Sendable {
    /// One or more `curl …` commands (bash or cmd).
    case curl(commands: Int)
    case postmanCollection(version: String, requests: Int)
    case postmanEnvironment(name: String, variables: Int)
    case postmanGlobals(variables: Int)
    case har(entries: Int)
    case openAPI(title: String, version: String, openAPIVersion: String, operations: Int, swagger2: Bool)
    /// A URL that names a spec (path with .json / .yaml / openapi / swagger): Find OpenAPI.
    case specURL(URL)
    /// Any other http(s) URL: a new GET request.
    case url(URL)
    /// JetBrains `.http` text.
    case httpFile(requests: Int)
    /// A file URL or a path: load the file and detect again.
    case file(URL)
    case unknown
}

public struct ImportDetection: Hashable, Sendable {
    public var kind: ImportKind
    /// "Detected: Postman collection v2.1 – 22 requests".
    public var summary: String
    /// The text to hand to the pipeline: markdown fences and `$ ` prompts removed for cURL.
    public var text: String

    public init(kind: ImportKind, summary: String, text: String) {
        self.kind = kind
        self.summary = summary
        self.text = text
    }
}

public enum ImportDetector {
    /// Shown when nothing matches.
    public static let supportedDescription = """
        Supported: cURL commands (bash or cmd, also several from "Copy all as cURL"), Postman \
        collections v2.0 / v2.1, environments and globals, HAR recordings, OpenAPI 3.x and \
        Swagger 2.0 (JSON or YAML), JetBrains .http text, a URL, or a file path.
        """

    public static func detect(data: Data) -> ImportDetection {
        detect(text: String(decoding: data, as: UTF8.self))
    }

    public static func detect(text raw: String) -> ImportDetection {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        func result(_ kind: ImportKind, _ summary: String, _ t: String? = nil) -> ImportDetection {
            ImportDetection(kind: kind, summary: summary, text: t ?? text)
        }
        guard !text.isEmpty else { return result(.unknown, "The clipboard is empty.") }

        // cURL (also inside a markdown code block, with `$ ` prompts).
        let curlText = unwrapCode(text)
        if CurlImporter.looksLikeCurl(curlText) {
            let count = max(1, MultiCurlParser.split(curlText).count)
            return result(.curl(commands: count), count == 1 ? "Detected: cURL command" : "Detected: \(count) cURL commands", curlText)
        }

        // JSON documents.
        if text.hasPrefix("{") || text.hasPrefix("[") {
            let data = Data(text.utf8)
            if HARParser.looksLikeHAR(data) {
                let entries = (try? SpecValue.parseJSON(text))?["log"]?["entries"]?.array?.count ?? 0
                return result(.har(entries: entries), "Detected: HAR recording – \(plural(entries, "entry", "entries"))")
            }
            if let kind = PostmanImporter.detect(data), let root = try? SpecValue.parseJSON(text) {
                switch kind {
                case .collection:
                    let schema = root["info"]?["schema"]?.string ?? ""
                    let version = schema.contains("v2.0") ? "v2.0" : schema.contains("v2.1") ? "v2.1" : "v2"
                    let n = countRequests(root["item"])
                    return result(.postmanCollection(version: version, requests: n), "Detected: Postman collection \(version) – \(plural(n, "request", "requests"))")
                case .environment:
                    let n = root["values"]?.array?.count ?? 0
                    let name = root["name"]?.string ?? "environment"
                    return result(.postmanEnvironment(name: name, variables: n), "Detected: Postman environment \"\(name)\" – \(plural(n, "variable", "variables"))")
                case .globals:
                    let n = root["values"]?.array?.count ?? 0
                    return result(.postmanGlobals(variables: n), "Detected: Postman globals – \(plural(n, "variable", "variables"))")
                }
            }
        }

        // OpenAPI / Swagger (JSON or YAML).
        if let spec = openAPI(text) { return result(spec.0, spec.1) }

        // A single line: URL or file path.
        if !text.contains("\n") {
            if let url = URL(string: text), let scheme = url.scheme?.lowercased() {
                if scheme == "file" { return result(.file(url), "Detected: file \(url.lastPathComponent)") }
                if (scheme == "http" || scheme == "https"), url.host() != nil, !text.contains(" ") {
                    if looksLikeSpecURL(url) { return result(.specURL(url), "Detected: a spec URL – Find OpenAPI") }
                    return result(.url(url), "Detected: URL – a new GET request")
                }
            }
            if text.hasPrefix("/") || text.hasPrefix("~/") {
                let path = (text as NSString).expandingTildeInPath
                if !(path as NSString).pathExtension.isEmpty {
                    return result(.file(URL(fileURLWithPath: path)), "Detected: file \((path as NSString).lastPathComponent)")
                }
            }
        }

        // JetBrains .http text.
        if looksLikeHTTPFile(text) {
            let n = HTTPFileParser().parse(text).requests.count
            return result(.httpFile(requests: n), "Detected: .http text – \(plural(n, "request", "requests"))")
        }

        if text.hasPrefix("{") || text.hasPrefix("[") {
            return result(.unknown, "JSON, but not a Postman file, a HAR recording or an OpenAPI document. " + supportedDescription)
        }
        return result(.unknown, "Not recognised. " + supportedDescription)
    }

    // MARK: Helpers

    static func plural(_ n: Int, _ one: String, _ many: String) -> String { "\(n) \(n == 1 ? one : many)" }

    /// The content of a markdown code block (```bash … ```), and `$ ` prompts removed per line.
    static func unwrapCode(_ text: String) -> String {
        var t = text
        if let open = t.range(of: "```") {
            let afterOpen = t[open.upperBound...]
            // Skip the info string (```bash).
            let bodyStart = afterOpen.firstIndex(of: "\n").map { t.index(after: $0) } ?? open.upperBound
            if let close = t[bodyStart...].range(of: "```") {
                t = String(t[bodyStart..<close.lowerBound])
            }
        }
        let lines = t.components(separatedBy: "\n").map { line -> String in
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if trimmed.hasPrefix("$ ") { return String(trimmed.dropFirst(2)) }
            if trimmed.hasPrefix("% curl") || trimmed.hasPrefix("> curl") { return String(trimmed.dropFirst(2)) }
            return line
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func countRequests(_ items: SpecValue?) -> Int {
        (items?.array ?? []).reduce(0) { n, item in
            if item["request"] != nil { return n + 1 }
            return n + countRequests(item["item"])
        }
    }

    static func openAPI(_ text: String) -> (ImportKind, String)? {
        // Cheap guard before a YAML parse of arbitrary text.
        guard text.contains("openapi") || text.contains("swagger") else { return nil }
        let kind = OpenAPIParser.kind(of: text)
        guard kind != .unknown else { return nil }
        if kind == .swagger2, let root = try? SpecValue.parse(text) {
            // Swagger 2.0 is recognised (title, operation count) but not loaded as a collection.
            let title = root["info"]?["title"]?.plainText ?? "Untitled"
            let version = root["info"]?["version"]?.plainText ?? ""
            let methods: Set<String> = ["get", "put", "post", "delete", "options", "head", "patch"]
            let count = (root["paths"]?.members ?? []).reduce(0) { n, item in n + (item.value.members ?? []).filter { methods.contains($0.key) }.count }
            return (.openAPI(title: title, version: version, openAPIVersion: "2.0", operations: count, swagger2: true),
                    "Detected: Swagger 2.0 \"\(title)\" – \(plural(count, "operation", "operations"))")
        }
        guard let doc = try? OpenAPIParser().parse(text: text) else {
            return (.unknown, "Looks like an OpenAPI document but could not be read. " + supportedDescription)
        }
        return (.openAPI(title: doc.title, version: doc.version, openAPIVersion: doc.openAPIVersion,
                         operations: doc.operations.count, swagger2: false),
                "Detected: OpenAPI \(doc.openAPIVersion) \"\(doc.title)\" – \(plural(doc.operations.count, "operation", "operations"))")
    }

    static func looksLikeSpecURL(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        return path.hasSuffix(".json") || path.hasSuffix(".yaml") || path.hasSuffix(".yml")
            || path.contains("openapi") || path.contains("swagger") || path.contains("api-docs")
    }

    static let methods: Set<String> = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "TRACE", "CONNECT", "GRAPHQL", "WEBSOCKET"]

    /// `###` separators or a request line (`GET https://…`, `POST {{baseUrl}}/x`).
    static func looksLikeHTTPFile(_ text: String) -> Bool {
        for line in text.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") && !t.hasPrefix("###") || t.hasPrefix("//") { continue }
            if t.hasPrefix("###") { return HTTPFileParser().parse(text).requests.count > 0 }
            let parts = t.split(separator: " ", maxSplits: 1)
            if parts.count == 2, methods.contains(String(parts[0])) {
                let target = parts[1]
                return target.hasPrefix("http") || target.hasPrefix("{{") || target.hasPrefix("/")
            }
            return false
        }
        return false
    }
}
