import Foundation

/// A position range inside an `.http` source file. Lines and columns are 1-based;
/// `endColumn` is exclusive. Columns count UTF-16 code units so they map directly
/// onto `NSString` / `NSTextView` ranges.
public struct SourceRange: Hashable, Sendable, Codable {
    public var startLine: Int
    public var startColumn: Int
    public var endLine: Int
    public var endColumn: Int

    public init(startLine: Int, startColumn: Int = 1, endLine: Int, endColumn: Int = 1) {
        self.startLine = startLine
        self.startColumn = startColumn
        self.endLine = endLine
        self.endColumn = endColumn
    }

    public func contains(line: Int) -> Bool { line >= startLine && line <= endLine }
}

public struct HTTPHeader: Hashable, Sendable, Codable {
    public var name: String
    public var value: String
    public var line: Int

    public init(name: String, value: String, line: Int = 0) {
        self.name = name
        self.value = value
        self.line = line
    }
}

/// One piece of a request body: literal text (variables are substituted) or a file
/// reference written as `< ./path` (contents are sent verbatim).
public enum BodyPart: Hashable, Sendable, Codable {
    case text(String)
    case file(path: String)
}

public struct RequestBody: Hashable, Sendable, Codable {
    public var parts: [BodyPart]
    public var range: SourceRange

    public init(parts: [BodyPart], range: SourceRange) {
        self.parts = parts
        self.range = range
    }

    /// The body as written in the file (file references rendered as `< path`).
    public var sourceText: String {
        parts.map { part in
            switch part {
            case .text(let s): s
            case .file(let p): "< \(p)"
            }
        }.joined(separator: "\n")
    }
}

/// A script attached to a request (`< {% %}` pre-request, `> {% %}` response handler,
/// or a `.js` file reference). Executed by `ScriptEngine`.
public struct RequestScript: Hashable, Sendable, Codable {
    public enum Kind: String, Sendable, Codable { case preRequest, responseHandler }
    public enum Source: Hashable, Sendable, Codable {
        case inline(String)
        case file(path: String)
    }

    public var kind: Kind
    public var source: Source
    public var range: SourceRange
    /// 1-based line of the first code line of an inline script (for error line numbers).
    public var firstCodeLine: Int

    public init(kind: Kind, source: Source, range: SourceRange, firstCodeLine: Int? = nil) {
        self.kind = kind
        self.source = source
        self.range = range
        self.firstCodeLine = firstCodeLine ?? range.startLine
    }
}

/// A single request parsed from an `.http` file.
public struct HTTPRequestDefinition: Hashable, Sendable, Identifiable {
    /// Stable within one parse: index of the request in the file.
    public var index: Int
    public var id: Int { index }
    /// Name from `### Name` or `# @name Name`.
    public var name: String?
    public var method: String
    /// URL exactly as written (continuation lines joined), before substitution.
    public var url: String
    public var httpVersion: String?
    public var headers: [HTTPHeader]
    public var body: RequestBody?
    public var preRequestScripts: [RequestScript]
    public var responseHandlers: [RequestScript]
    /// Tags such as `@no-redirect`, `@no-log`, `@timeout 5` (key → value, value may be empty).
    public var tags: [String: String]
    /// Whole block from the separator/first comment to the last line of the request.
    public var range: SourceRange
    /// The method + URL line — where the editor shows the "Run" gutter marker.
    public var requestLineRange: SourceRange

    public init(
        index: Int, name: String? = nil, method: String, url: String, httpVersion: String? = nil,
        headers: [HTTPHeader] = [], body: RequestBody? = nil,
        preRequestScripts: [RequestScript] = [], responseHandlers: [RequestScript] = [],
        tags: [String: String] = [:], range: SourceRange, requestLineRange: SourceRange
    ) {
        self.index = index
        self.name = name
        self.method = method
        self.url = url
        self.httpVersion = httpVersion
        self.headers = headers
        self.body = body
        self.preRequestScripts = preRequestScripts
        self.responseHandlers = responseHandlers
        self.tags = tags
        self.range = range
        self.requestLineRange = requestLineRange
    }

    /// Name if present, otherwise the URL path (without scheme/host when possible).
    public var displayName: String {
        if let name, !name.isEmpty { return name }
        return Self.displayPath(of: url)
    }

    static func displayPath(of url: String) -> String {
        var s = url
        if let r = s.range(of: "://") { s = String(s[r.upperBound...]) }
        // Strip a leading host or {{host}} segment.
        if let slash = s.firstIndex(of: "/") {
            let head = s[..<slash]
            if !head.isEmpty { s = String(s[slash...]) }
        }
        return s.isEmpty ? url : s
    }

    public var followRedirects: Bool { tags["no-redirect"] == nil }
    public var timeout: TimeInterval? {
        tags["timeout"].flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) }
    }
}

public struct ParseDiagnostic: Hashable, Sendable {
    public enum Severity: Sendable { case warning, error }
    public var severity: Severity
    public var message: String
    public var line: Int
}

/// The result of parsing one `.http` file.
public struct HTTPFile: Hashable, Sendable {
    public var requests: [HTTPRequestDefinition]
    /// In-place variables declared with `@name = value`.
    public var variables: [String: String]
    public var diagnostics: [ParseDiagnostic]
    /// `import ./other.http` lines: files whose named requests `run #name` can run.
    public var imports: [String]

    public init(requests: [HTTPRequestDefinition], variables: [String: String], diagnostics: [ParseDiagnostic], imports: [String] = []) {
        self.requests = requests
        self.variables = variables
        self.diagnostics = diagnostics
        self.imports = imports
    }

    /// The file runs other requests (`run` lines): a scenario.
    public var isScenario: Bool { requests.contains { $0.method == RunDirective.method } }

    /// The request whose block contains `line` (1-based), if any.
    public func request(atLine line: Int) -> HTTPRequestDefinition? {
        requests.first { $0.range.contains(line: line) }
    }
}
