import Foundation

/// A request produced by an importer, before it is written as `.http` text.
public struct ImportedRequest: Hashable, Sendable {
    public struct Header: Hashable, Sendable {
        public var name: String
        public var value: String
        /// Disabled in the source (written as a comment).
        public var disabled = false

        public init(name: String, value: String, disabled: Bool = false) {
            self.name = name
            self.value = value
            self.disabled = disabled
        }
    }

    public var name: String?
    /// Comment lines above the request (descriptions, notes).
    public var comments: [String] = []
    /// `# @tag value` lines, e.g. `no-redirect`.
    public var tags: [String] = []
    public var method: String
    public var url: String
    public var headers: [Header] = []
    /// Body text as written in the `.http` file (may contain `< ./file` lines).
    public var body: String?
    public var preRequestScript: String?
    public var responseScript: String?
    /// JetBrains response references (`<> ./responses/…json`) written after the handler.
    public var responseReferences: [String] = []

    public init(name: String? = nil, method: String, url: String) {
        self.name = name
        self.method = method
        self.url = url
    }

    public func header(_ name: String) -> String? {
        headers.first { !$0.disabled && $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// Writes imported requests in the JetBrains `.http` format.
public enum HTTPWriter {
    public static func render(_ requests: [ImportedRequest], header: [String] = []) -> String {
        var blocks: [String] = []
        if !header.isEmpty { blocks.append(header.map { comment($0) }.joined(separator: "\n")) }
        for r in requests { blocks.append(render(r)) }
        return blocks.joined(separator: "\n\n") + "\n"
    }

    static func comment(_ line: String) -> String { line.isEmpty ? "#" : "# " + line }

    public static func render(_ r: ImportedRequest) -> String {
        var lines: [String] = []
        let title = r.name.map { $0.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces) }
        lines.append(title.map { "### " + $0 } ?? "###")
        for c in r.comments { lines += c.components(separatedBy: "\n").map(comment) }
        for t in r.tags { lines.append("# @" + t) }
        if let pre = r.preRequestScript, !pre.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("< {%")
            lines.append(indentScript(pre))
            lines.append("%}")
        }
        lines.append("\(r.method) \(r.url)")
        for h in r.headers {
            lines.append((h.disabled ? "# " : "") + "\(h.name): \(h.value)")
        }
        if let body = r.body, !body.isEmpty {
            lines.append("")
            lines.append(safeBody(body))
        }
        if let post = r.responseScript, !post.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("")
            lines.append("> {%")
            lines.append(indentScript(post))
            lines.append("%}")
        }
        if !r.responseReferences.isEmpty {
            lines.append("")
            for ref in r.responseReferences { lines.append("<> " + ref) }
        }
        return lines.joined(separator: "\n")
    }

    static func indentScript(_ code: String) -> String {
        code.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
            .map { $0.isEmpty ? "" : "    " + $0 }.joined(separator: "\n")
    }

    /// Body lines that the `.http` parser would read as separators or handlers get a leading space.
    static func safeBody(_ body: String) -> String {
        body.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").map { line in
            if line.hasPrefix("###") || line.hasPrefix("> ") || line.hasPrefix(">{%") || line.hasPrefix("<> ") { return " " + line }
            return line
        }.joined(separator: "\n")
    }
}
