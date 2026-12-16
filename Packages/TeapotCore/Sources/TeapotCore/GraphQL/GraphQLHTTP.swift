import CryptoKit
import Foundation

/// The body of a `GRAPHQL` request in an `.http` file, split the JetBrains way: the operation
/// document first, then an optional JSON variables object. The document may come from a
/// file (`< ./query.graphql`).
public struct GQLRequestParts: Hashable, Sendable {
    /// The document as written (before `{{variable}}` substitution); `nil` when it comes from a file.
    public var queryText: String?
    /// `< ./file.graphql` reference, if the document is read from a file.
    public var queryFile: String?
    /// The JSON variables block as written, if present.
    public var variablesText: String?
    /// 1-based `.http` line of the first query line (when inline) and of the variables block.
    public var queryStartLine: Int?
    public var variablesStartLine: Int?
    /// UTF-16 offset of the variables block inside the inline text part (when it shares a part with the query).
    public var variablesOffset: Int?

    /// Splits a `GRAPHQL` request body. The variables block is the first top-level `{` that is
    /// followed by a string or `}` — a selection set can never start like that.
    public static func split(_ body: RequestBody?) -> GQLRequestParts {
        var parts = GQLRequestParts()
        guard let body else { return parts }
        var line = body.range.startLine
        for part in body.parts {
            switch part {
            case .file(let path):
                if parts.queryText == nil && parts.queryFile == nil { parts.queryFile = path }
                line += 1
            case .text(let text):
                let lineCount = text.components(separatedBy: "\n").count
                if parts.queryText == nil && parts.queryFile == nil {
                    let (query, vars, offset) = splitText(text)
                    parts.queryText = query
                    parts.queryStartLine = line
                    if let vars {
                        parts.variablesText = vars
                        parts.variablesOffset = offset
                        parts.variablesStartLine = line + text.utf16.prefix(offset ?? 0).filter { $0 == 0x0A }.count
                    }
                } else if parts.variablesText == nil {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        parts.variablesText = trimmed
                        let leading = text.prefix { $0 == "\n" || $0 == " " || $0 == "\t" }.filter { $0 == "\n" }.count
                        parts.variablesStartLine = line + leading
                    }
                }
                line += lineCount
            }
        }
        return parts
    }

    /// Returns the query text, the variables text (if any) and the UTF-16 offset where it starts.
    public static func splitText(_ text: String) -> (query: String, variables: String?, offset: Int?) {
        let (tokens, _) = GQLLexer.tokenize(text)
        let significant = tokens.filter { $0.kind != .comment }
        var depth = 0
        for (i, t) in significant.enumerated() {
            switch t.kind {
            case .braceL, .parenL, .bracketL:
                if depth == 0, t.kind == .braceL, i > 0, i + 1 < significant.count,
                   [.string, .braceR].contains(significant[i + 1].kind) {
                    let ns = text as NSString
                    let query = trimTrailing(ns.substring(to: t.span.start))
                    let vars = ns.substring(from: t.span.start).trimmingCharacters(in: .whitespacesAndNewlines)
                    return (query, vars, t.span.start)
                }
                depth += 1
            case .braceR, .parenR, .bracketR:
                depth = max(0, depth - 1)
            default: break
            }
        }
        return (trimTrailing(text), nil, nil)
    }

    /// Only trailing whitespace is removed so error locations keep their columns.
    static func trimTrailing(_ s: String) -> String {
        var out = Substring(s)
        while let last = out.last, last.isWhitespace { out = out.dropLast() }
        return String(out)
    }
}

/// How the request is sent with Automatic Persisted Queries (`# @apq`, Teapot extension).
public enum GQLPersistedQueryMode: String, Hashable, Sendable {
    case off
    /// First attempt: only the sha256 hash in `extensions.persistedQuery`.
    case hashOnly
    /// Retry after `PersistedQueryNotFound`: query + hash (registers the query).
    case register
}

public enum GQLHTTP {
    public static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The operation to send: an explicit name, else the only operation, else the first one.
    public static func selectOperation(in document: GQLDocument, preferred: String?) -> GQLOperation? {
        let ops = document.operations
        if let preferred, !preferred.isEmpty, let op = ops.first(where: { $0.name?.value == preferred }) { return op }
        return ops.first
    }

    /// GraphQL-over-HTTP request body `{"query", "operationName", "variables", "extensions"}`.
    /// - `operationName` is included for named operations (required by servers when the document
    ///   has several operations).
    /// - Variables are sent only when the request has a variables block.
    public static func body(query: String, operationName: String?, variables: SpecValue?, persisted: GQLPersistedQueryMode = .off,
                            extensions: [SpecMember] = []) -> SpecValue {
        var members: [SpecMember] = []
        if persisted != .hashOnly { members.append(SpecMember("query", .string(query))) }
        if let operationName { members.append(SpecMember("operationName", .string(operationName))) }
        if let variables { members.append(SpecMember("variables", variables)) }
        var ext = extensions
        if persisted != .off {
            ext.append(SpecMember("persistedQuery", .object([SpecMember("version", .int(1)), SpecMember("sha256Hash", .string(sha256Hex(query)))])))
        }
        if !ext.isEmpty { members.append(SpecMember("extensions", .object(ext))) }
        return .object(members)
    }

    /// Variables restricted to those an operation defines (used for batches).
    public static func variables(_ all: SpecValue?, for op: GQLOperation) -> SpecValue? {
        guard case .object(let members)? = all else { return all }
        let names = Set(op.variableDefinitions.map(\.variable.value))
        let filtered = members.filter { names.contains($0.key) }
        return filtered.isEmpty && op.variableDefinitions.isEmpty ? nil : .object(filtered)
    }

    /// True when the response asks the client to send the full query (APQ miss).
    public static func isPersistedQueryNotFound(_ response: GQLResponse?) -> Bool {
        guard let response else { return false }
        return response.errors.contains { e in
            e.code == "PERSISTED_QUERY_NOT_FOUND" || e.message == "PersistedQueryNotFound"
                || e.code == "PERSISTED_QUERY_NOT_SUPPORTED" || e.message == "PersistedQueryNotSupported"
        }
    }

    public static func isWebSocketURL(_ url: String) -> Bool {
        let lower = url.trimmingCharacters(in: .whitespaces).lowercased()
        return lower.hasPrefix("ws://") || lower.hasPrefix("wss://")
    }
}

// MARK: - Responses

public struct GQLError: Hashable, Sendable, Identifiable {
    public var id: Int
    public var message: String
    public var locations: [GQLLocation]
    /// Response path (`["teas", 0, "origin"]`), keys as strings, indexes as numbers.
    public var path: [SpecValue]
    public var extensions: SpecValue?

    public var code: String? { extensions?["code"]?.string }

    /// `teas[0].origin`
    public var pathText: String {
        var out = ""
        for p in path {
            switch p {
            case .int(let i): out += "[\(i)]"
            case .double(let d): out += "[\(Int(d))]"
            default: out += (out.isEmpty ? "" : ".") + p.plainText
            }
        }
        return out
    }
}

/// A GraphQL response (`data`, `errors`, `extensions`) — or one entry of a batch.
public struct GQLResponse: Hashable, Sendable {
    public var data: SpecValue?
    public var errors: [GQLError]
    public var extensions: SpecValue?
    /// Present when the response is an incremental/streamed payload (`hasNext`).
    public var hasNext: Bool?

    /// Some fields resolved, others failed (`data` and `errors` both present).
    public var isPartial: Bool {
        guard let data, data != .null else { return false }
        return !errors.isEmpty
    }

    /// Request errors (no `data` at all): parse / validation / unknown operation.
    public var isRequestError: Bool { (data == nil || data == .null) && !errors.isEmpty }

    public init(data: SpecValue?, errors: [GQLError] = [], extensions: SpecValue? = nil) {
        self.data = data
        self.errors = errors
        self.extensions = extensions
    }

    public init?(_ value: SpecValue) {
        guard case .object(let members) = value,
              members.contains(where: { ["data", "errors"].contains($0.key) }) else { return nil }
        data = value["data"]
        extensions = value["extensions"]
        hasNext = value["hasNext"]?.bool
        errors = (value["errors"]?.array ?? []).enumerated().map { i, e in
            GQLError(
                id: i,
                message: e["message"]?.string ?? e.plainText,
                locations: (e["locations"]?.array ?? []).compactMap { l in
                    guard let line = l["line"]?.int, let column = l["column"]?.int else { return nil }
                    return GQLLocation(line: line, column: column)
                },
                path: e["path"]?.array ?? [],
                extensions: e["extensions"]
            )
        }
    }

    /// Parses a response body: a single response or a batch (JSON array).
    public static func parse(_ data: Data) -> [GQLResponse]? {
        guard let text = String(data: data, encoding: .utf8), let value = try? SpecValue.parseJSON(text) else { return nil }
        if case .array(let items) = value {
            let parsed = items.compactMap(GQLResponse.init)
            return parsed.count == items.count && !parsed.isEmpty ? parsed : nil
        }
        return GQLResponse(value).map { [$0] }
    }
}

/// Maps GraphQL error locations (relative to the sent document) back to the `.http` file.
public struct GQLLocationMapper: Hashable, Sendable {
    /// `.http` line where the inline query starts; `nil` when the query comes from a file.
    public var queryStartLine: Int?
    public var queryFile: String?

    public init(parts: GQLRequestParts) {
        queryStartLine = parts.queryStartLine
        queryFile = parts.queryFile
    }

    public init(queryStartLine: Int?, queryFile: String? = nil) {
        self.queryStartLine = queryStartLine
        self.queryFile = queryFile
    }

    public enum Target: Hashable, Sendable {
        /// Line/column in the `.http` file.
        case httpFile(line: Int, column: Int)
        /// Line/column in the referenced `.graphql` file.
        case queryFile(path: String, line: Int, column: Int)
    }

    /// The query text sent is the body text trimmed of leading blank lines, so line 1 of the
    /// document is the first non-blank body line.
    public func map(_ location: GQLLocation) -> Target? {
        if let queryFile { return .queryFile(path: queryFile, line: location.line, column: location.column) }
        guard let start = queryStartLine else { return nil }
        return .httpFile(line: start + location.line - 1, column: location.column)
    }
}
