import Foundation

/// New Request: what the user entered.
public struct RequestDraft: Hashable, Sendable {
    public var method: String
    public var url: String
    public var name: String
    /// An OpenAPI tag the request belongs to (written as a comment).
    public var tag: String?
    /// `# @name` when the title (`### …`) is not a usable name: an operationId for a summary
    /// that several operations share, so `run #…` can tell them apart.
    public var id: String?
    public var headers: [HTTPHeader]
    /// nil = the skeleton for the method (JSON object, GraphQL query); "" = no body.
    public var body: String?

    public init(method: String = "GET", url: String = "", name: String = "", tag: String? = nil, headers: [HTTPHeader] = [], body: String? = nil) {
        self.method = method
        self.url = url
        self.name = name
        self.tag = tag
        self.headers = headers
        self.body = body
    }

    public static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "GRAPHQL", "WEBSOCKET"]
    static let bodyMethods: Set<String> = ["POST", "PUT", "PATCH"]

    /// A cURL command pasted into the URL field → a full draft (method, URL, headers, body).
    public static func fromCurl(_ text: String) -> (draft: RequestDraft, warnings: [String])? {
        guard CurlImporter.looksLikeCurl(text), let r = try? CurlImporter.parse(text) else { return nil }
        let d = RequestDraft(method: r.request.method, url: r.request.url, name: r.request.name ?? "",
                             headers: r.request.headers.filter { !$0.disabled }.map { HTTPHeader(name: $0.name, value: $0.value) },
                             body: r.request.body ?? "")
        return (d, r.warnings)
    }
}

/// Minimal-diff edits of `.http` text for New Request, Duplicate Request, Add Request Below and
/// Move to…: the inserted or removed block is the only change; every other byte stays (line
/// endings included). The text before an appended block gets a line break and one blank line
/// when it lacks them.
public enum RequestInserter {
    public struct Edit: Hashable, Sendable {
        public var text: String
        /// 1-based line of the new request's request line (`GET …`), for the caret.
        public var requestLine: Int
    }

    public enum InsertError: Error, Hashable, Sendable, CustomStringConvertible {
        case noRequest
        case emptyMethod
        public var description: String {
            switch self {
            case .noRequest: "The request is not in the file any more."
            case .emptyMethod: "Enter a method."
            }
        }
    }

    // MARK: Blocks

    /// The `.http` text of a new request (no trailing newline).
    public static func block(for draft: RequestDraft) -> String {
        let method = draft.method.trimmingCharacters(in: .whitespaces).uppercased()
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        var lines = [name.isEmpty ? "###" : "### " + name]
        if let id = draft.id?.trimmingCharacters(in: .whitespaces), !id.isEmpty, id != name {
            lines.append("# @name " + id)
        } else if !name.isEmpty, name.range(of: #"^[A-Za-z_][A-Za-z0-9_-]*$"#, options: .regularExpression) != nil {
            lines.append("# @name " + name)
        }
        if let tag = draft.tag, !tag.isEmpty { lines.append("# Tag: " + tag) }
        let url = draft.url.trimmingCharacters(in: .whitespacesAndNewlines)
        lines.append("\(method) \(url.isEmpty ? "{{baseUrl}}/" : url)")
        var headers = draft.headers
        let body: String
        if let b = draft.body {
            body = b
        } else if method == "GRAPHQL" {
            body = "query {\n  __typename\n}"
        } else if RequestDraft.bodyMethods.contains(method) {
            let isGraphQLEndpoint = url.lowercased().split(separator: "?").first.map { $0.hasSuffix("/graphql") } ?? false
            body = isGraphQLEndpoint ? "{\n  \"query\": \"\",\n  \"variables\": {}\n}" : "{\n  \n}"
            if !headers.contains(where: { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }) {
                headers.append(HTTPHeader(name: "Content-Type", value: "application/json"))
            }
        } else {
            body = ""
        }
        for h in headers { lines.append("\(h.name): \(h.value)") }
        if !body.isEmpty {
            lines.append("")
            lines.append(HTTPWriter.safeBody(body))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Append / insert

    /// `block` at the end of `text`, after one blank line.
    public static func append(_ block: String, to text: String) -> Edit {
        let src = SourceText(text)
        let nl = src.newline
        let body = block.replacingOccurrences(of: "\n", with: nl)
        var prefix = ""
        if !text.isEmpty {
            if !(text.hasSuffix("\n") || text.hasSuffix("\r")) { prefix += nl }
            let lastLineBlank: Bool = {
                // The last complete line (before the final terminator) is blank.
                let lines = (text + prefix).components(separatedBy: nl)
                return lines.count >= 2 && lines[lines.count - 2].trimmingCharacters(in: .whitespaces).isEmpty
            }()
            if !lastLineBlank { prefix += nl }
        }
        let newText = text + prefix + body + nl
        return Edit(text: newText, requestLine: requestLine(in: newText, blockStartOffset: (text + prefix).utf16.count))
    }

    /// `block` right after the request `index` (before the next `###`), with blank lines around it.
    public static func insert(_ block: String, after index: Int, in text: String) throws -> Edit {
        let parsed = HTTPFileParser().parse(text)
        guard let req = parsed.requests[safe: index] else { throw InsertError.noRequest }
        let src = SourceText(text)
        let nl = src.newline
        // The line after the block (the next separator), or the end.
        let nextLine = req.range.endLine // 1-based end line → 0-based index of the following line
        guard nextLine < src.lineCount, src.lineStarts.indices.contains(nextLine) else { return append(block, to: text) }
        let offset = src.lineStarts[nextLine]
        let previousBlank = src.lineText(nextLine).trimmingCharacters(in: .whitespaces).isEmpty
        let insertion = (previousBlank ? "" : nl) + block.replacingOccurrences(of: "\n", with: nl) + nl + nl
        let ns = text as NSString
        let newText = ns.replacingCharacters(in: NSRange(location: offset, length: 0), with: insertion)
        return Edit(text: newText, requestLine: requestLine(in: newText, blockStartOffset: offset + (previousBlank ? 0 : nl.utf16.count)))
    }

    // MARK: Duplicate / move

    /// The text of request `index` as a block: from its `###` (added when the request has none)
    /// to its last non-blank line.
    public static func blockText(of index: Int, in text: String) throws -> String {
        let parsed = HTTPFileParser().parse(text)
        guard let req = parsed.requests[safe: index] else { throw InsertError.noRequest }
        let src = SourceText(text)
        var last = req.range.endLine
        while last > req.range.startLine, src.lineText(last).trimmingCharacters(in: .whitespaces).isEmpty { last -= 1 }
        var lines = (req.range.startLine...last).map { src.lineText($0) }
        if !HTTPFileParser.isSeparator(lines[0]) {
            // The first request of a file has no separator: start the block at the request's own
            // preamble (comments directly above it) and give it one.
            lines.insert("###", at: 0)
        }
        return lines.joined(separator: "\n")
    }

    /// Duplicate Request: a copy right below, titled "… (copy)" with a fresh `@name`.
    public static func duplicate(_ index: Int, in text: String) throws -> Edit {
        var lines = try blockText(of: index, in: text).components(separatedBy: "\n")
        let title = lines[0].trimmingCharacters(in: .whitespaces).drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
        let req = HTTPFileParser().parse(text).requests[index]
        let fallback = "\(req.method) \(req.url)"
        lines[0] = "### " + (title.isEmpty ? fallback : title) + " (copy)"
        for (i, line) in lines.enumerated() {
            let t = line.trimmingCharacters(in: .whitespaces)
            for marker in ["# @name ", "// @name ", "# @name=", "// @name="] where t.hasPrefix(marker) {
                let name = t.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
                lines[i] = line.replacingOccurrences(of: name, with: uniqueName(name + "-copy", in: text))
            }
        }
        return try insert(lines.joined(separator: "\n"), after: index, in: text)
    }

    static func uniqueName(_ base: String, in text: String) -> String {
        let names = Set(HTTPFileParser().parse(text).requests.compactMap { $0.tags["name"] })
        var name = base, n = 2
        while names.contains(name) { name = "\(base)-\(n)"; n += 1 }
        return name
    }

    /// The text without request `index` (its block and the blank lines after it).
    public static func removing(_ index: Int, from text: String) throws -> String {
        let parsed = HTTPFileParser().parse(text)
        guard let req = parsed.requests[safe: index] else { throw InsertError.noRequest }
        let src = SourceText(text)
        let start = src.lineStarts[req.range.startLine - 1]
        let end = req.range.endLine < src.lineCount ? src.lineStarts[req.range.endLine] : src.length
        return (text as NSString).replacingCharacters(in: NSRange(location: start, length: end - start), with: "")
    }

    /// Move to…: request `index` of `source` appended to `target` (the same text twice when the
    /// target is the source file: removed, then appended at the end).
    public static func move(_ index: Int, from source: String, to target: String) throws -> (source: String, target: Edit) {
        let block = try blockText(of: index, in: source)
        let newSource = try removing(index, from: source)
        return (newSource, append(block, to: target))
    }

    // MARK: Helpers

    static func requestLine(in text: String, blockStartOffset: Int) -> Int {
        let src = SourceText(text)
        let first = src.line(at: blockStartOffset)
        let parsed = HTTPFileParser().parse(text)
        return parsed.requests.first { $0.requestLineRange.startLine >= first }?.requestLineRange.startLine ?? first
    }
}

extension SourceText {
    /// Line `n` (1-based) without its terminator.
    func lineText(_ n: Int) -> String {
        guard n >= 1, n <= lineStarts.count else { return "" }
        return (text as NSString).substring(with: NSRange(location: lineStarts[n - 1], length: contentLengths[n - 1]))
    }
}

/// Scratch requests (like a new Postman tab): `.teapot/scratch.http` in the opened folder, kept
/// out of git (`GitSafety`, and the folder's `.gitignore` when the file is created in a repository).
public enum ScratchFile {
    public static let fileName = "scratch.http"
    public static let relativePath = CollectionsConfig.directoryName + "/" + fileName

    public static func url(in folder: URL) -> URL {
        folder.appendingPathComponent(CollectionsConfig.directoryName, isDirectory: true).appendingPathComponent(fileName)
    }

    public static let header = "# Scratch requests (418 Teapot) — not committed; use Move to… to keep one in a real file.\n"
}
