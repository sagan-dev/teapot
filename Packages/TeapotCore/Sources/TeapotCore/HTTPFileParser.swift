import Foundation

/// Parser for the JetBrains HTTP Client `.http` / `.rest` format.
///
/// Supported syntax (M1):
/// - `###` separates requests; text after `###` is the request name.
/// - `# @name id`, other `# @tag value` lines (e.g. `@no-redirect`, `@timeout 5`).
/// - `#` and `//` line comments (outside the body).
/// - `@var = value` in-place file variables.
/// - `METHOD URL [HTTP/x]` or bare `URL` (defaults to GET); indented continuation
///   lines starting with `?` or `&` are appended to the URL.
/// - Headers until the first blank line, then the body until the next `###`.
/// - `< ./file` body lines (file contents), `< {% ... %}` / `< script.js` pre-request
///   scripts, `> {% ... %}` / `> handler.js` response handlers, `<> response` refs (ignored).
/// - `import ./other.http` and `run #Request name (@var=value)` / `run ./other.http`
///   (JetBrains "Import HTTP requests from other .http files"): each `run` line is a request
///   with the method `RUN` (`RunDirective`).
public struct HTTPFileParser: Sendable {
    public static let knownMethods: Set<String> = [
        "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "TRACE", "CONNECT",
        "WEBSOCKET", "GRAPHQL", "GRPC",
    ]

    public init() {}

    public func parse(_ text: String) -> HTTPFile {
        var state = ParserState(lines: Self.splitLines(text))
        state.run()
        return HTTPFile(requests: state.requests, variables: state.variables, diagnostics: state.diagnostics, imports: state.imports)
    }

    static func splitLines(_ text: String) -> [String] {
        // Keep every line, including a trailing empty one, so line numbers match the editor.
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return normalized.components(separatedBy: "\n")
    }

    // MARK: - Line classification helpers (also used by the syntax highlighter)

    static func isSeparator(_ line: String) -> Bool {
        line.drop(while: { $0 == " " || $0 == "\t" }).hasPrefix("###")
    }

    static func isComment(_ trimmed: Substring) -> Bool {
        trimmed.hasPrefix("#") || trimmed.hasPrefix("//")
    }

    /// Text after the comment marker, e.g. `# @name foo` → `@name foo`.
    static func commentBody(_ trimmed: Substring) -> Substring {
        if trimmed.hasPrefix("//") { return trimmed.dropFirst(2).drop(while: \.isWhitespace) }
        return trimmed.dropFirst().drop(while: \.isWhitespace)
    }

    /// Parses `METHOD URL [HTTP/x.y]`. Returns nil for lines that cannot be a request line.
    static func parseRequestLine(_ trimmed: Substring) -> (method: String, url: String, version: String?)? {
        var tokens = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard !tokens.isEmpty else { return nil }
        var method = "GET"
        if tokens.count >= 2, knownMethods.contains(tokens[0]) || isUppercaseWord(tokens[0]) {
            method = tokens.removeFirst()
        }
        var version: String?
        if tokens.count >= 2, let last = tokens.last, last.uppercased().hasPrefix("HTTP/") {
            version = last
            tokens.removeLast()
        }
        guard !tokens.isEmpty else { return nil }
        return (method, tokens.joined(separator: " "), version)
    }

    private static func isUppercaseWord(_ s: String) -> Bool {
        !s.isEmpty && s.allSatisfy { $0.isASCII && $0.isUppercase }
    }

    /// `@name = value` in-place variable declaration.
    static func parseVariableDeclaration(_ trimmed: Substring) -> (String, String)? {
        guard trimmed.hasPrefix("@"), let eq = trimmed.firstIndex(of: "=") else { return nil }
        let name = trimmed[trimmed.index(after: trimmed.startIndex)..<eq].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." }) else {
            return nil
        }
        let value = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        return (name, value)
    }
}

// MARK: - State machine

private struct ParserState {
    let lines: [String]
    var requests: [HTTPRequestDefinition] = []
    var variables: [String: String] = [:]
    var diagnostics: [ParseDiagnostic] = []
    var imports: [String] = []

    init(lines: [String]) { self.lines = lines }

    mutating func run() {
        // Determine block boundaries.
        var blockStarts: [(index: Int, title: String?)] = [(0, nil)]
        for (i, line) in lines.enumerated() where HTTPFileParser.isSeparator(line) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let title = trimmed.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
            if i == 0 {
                blockStarts[0] = (0, title.isEmpty ? nil : title)
            } else {
                blockStarts.append((i, title.isEmpty ? nil : title))
            }
        }
        for (n, block) in blockStarts.enumerated() {
            let end = n + 1 < blockStarts.count ? blockStarts[n + 1].index : lines.count
            let firstContent = HTTPFileParser.isSeparator(lines[block.index]) ? block.index + 1 : block.index
            parseBlock(startLine: block.index, contentStart: firstContent, end: end, title: block.title)
        }
    }

    private enum Section { case preamble, headers, body, handlers }

    // swiftlint:disable:next function_body_length cyclomatic_complexity
    private mutating func parseBlock(startLine: Int, contentStart: Int, end: Int, title: String?) {
        var section = Section.preamble
        var nameTag: String?
        var tags: [String: String] = [:]
        var method = ""
        var url = ""
        var version: String?
        var requestLine = -1
        var requestLineCols = (1, 1)
        var headers: [HTTPHeader] = []
        var preScripts: [RequestScript] = []
        var handlers: [RequestScript] = []
        var bodyLines: [(line: Int, text: String)] = []
        var lastContentLine = startLine

        var i = contentStart
        while i < end {
            let raw = lines[i]
            let trimmed = raw.drop(while: { $0 == " " || $0 == "\t" })
            let isBlank = trimmed.trimmingCharacters(in: .whitespaces).isEmpty

            switch section {
            case .preamble:
                if isBlank { i += 1; continue }
                if HTTPFileParser.isComment(trimmed) {
                    let body = HTTPFileParser.commentBody(trimmed)
                    if body.hasPrefix("@") {
                        let tag = body.dropFirst()
                        let key = String(tag.prefix(while: { !$0.isWhitespace }))
                        let value = tag.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
                        if key == "name" { nameTag = value } else if !key.isEmpty { tags[key] = value }
                    }
                    lastContentLine = i
                    i += 1; continue
                }
                if let (name, value) = HTTPFileParser.parseVariableDeclaration(trimmed) {
                    variables[name] = value
                    i += 1; continue
                }
                if let path = RunDirective.importPath(trimmed) {
                    imports.append(path)
                    i += 1; continue
                }
                if let argument = RunDirective.argument(trimmed) {
                    // One request per `run` line; the block's name goes to the first.
                    let lead = raw.utf16.count - trimmed.utf16.count
                    let line = SourceRange(startLine: i + 1, startColumn: lead + 1, endLine: i + 1, endColumn: raw.utf16.count + 1)
                    let first = !requests.contains { $0.range.startLine == startLine + 1 }
                    requests.append(HTTPRequestDefinition(
                        index: requests.count, name: first ? (title ?? nameTag) : nil, method: RunDirective.method, url: argument,
                        range: SourceRange(startLine: first ? startLine + 1 : i + 1, startColumn: 1, endLine: i + 1, endColumn: raw.utf16.count + 1),
                        requestLineRange: line))
                    lastContentLine = i
                    i += 1; continue
                }
                if trimmed.hasPrefix("<") && !trimmed.hasPrefix("<>") {
                    let (script, next) = collectScript(at: i, marker: "<", kind: .preRequest, end: end)
                    if let script { preScripts.append(script) }
                    lastContentLine = next - 1
                    i = next; continue
                }
                guard let parsed = HTTPFileParser.parseRequestLine(trimmed) else { i += 1; continue }
                method = parsed.method
                url = parsed.url
                version = parsed.version
                requestLine = i
                let lead = raw.utf16.count - trimmed.utf16.count
                requestLineCols = (lead + 1, raw.utf16.count + 1)
                lastContentLine = i
                section = .headers
                // URL continuation lines (indented, starting with ? or &).
                var j = i + 1
                while j < end {
                    let cont = lines[j]
                    guard let first = cont.first, first == " " || first == "\t" else { break }
                    let t = cont.trimmingCharacters(in: .whitespaces)
                    guard t.hasPrefix("?") || t.hasPrefix("&") else { break }
                    url += t
                    lastContentLine = j
                    j += 1
                }
                i = j
                continue

            case .headers:
                if isBlank { section = .body; i += 1; continue }
                if HTTPFileParser.isComment(trimmed) { i += 1; continue }
                if trimmed.hasPrefix(">") && !trimmed.hasPrefix(">>") {
                    section = .handlers
                    continue
                }
                if trimmed.hasPrefix("<>") { lastContentLine = i; i += 1; continue }
                if let colon = trimmed.firstIndex(of: ":"), colon != trimmed.startIndex {
                    let name = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
                    let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers.append(HTTPHeader(name: name, value: value, line: i + 1))
                } else {
                    diagnostics.append(.init(severity: .warning, message: "Expected header 'Name: value'", line: i + 1))
                }
                lastContentLine = i
                i += 1

            case .body:
                if trimmed.hasPrefix(">") && !trimmed.hasPrefix(">>") && isHandlerStart(trimmed) {
                    section = .handlers
                    continue
                }
                if trimmed.hasPrefix("<>") { section = .handlers; continue }
                bodyLines.append((i, raw))
                if !isBlank { lastContentLine = i }
                i += 1

            case .handlers:
                if isBlank || HTTPFileParser.isComment(trimmed) { i += 1; continue }
                if trimmed.hasPrefix("<>") { lastContentLine = i; i += 1; continue }
                if trimmed.hasPrefix(">") {
                    let (script, next) = collectScript(at: i, marker: ">", kind: .responseHandler, end: end)
                    if let script { handlers.append(script) }
                    lastContentLine = next - 1
                    i = next; continue
                }
                diagnostics.append(.init(severity: .warning, message: "Unexpected content after response handler", line: i + 1))
                i += 1
            }
        }

        guard requestLine >= 0 else {
            if !preScripts.isEmpty {
                diagnostics.append(.init(severity: .warning, message: "Script without a request", line: preScripts[0].range.startLine))
            }
            return
        }

        let body = makeBody(from: bodyLines)
        let blockRange = SourceRange(
            startLine: startLine + 1, startColumn: 1,
            endLine: max(lastContentLine, requestLine) + 1,
            endColumn: lines[max(lastContentLine, requestLine)].utf16.count + 1
        )
        var finalRange = blockRange
        // Extend the block through trailing blank lines up to the next separator so the
        // whole block maps to the request for "run request under cursor".
        finalRange.endLine = max(blockRange.endLine, end)
        finalRange.endColumn = lines[end - 1].utf16.count + 1

        let req = HTTPRequestDefinition(
            index: requests.count,
            name: title ?? nameTag,
            method: method,
            url: url,
            httpVersion: version,
            headers: headers,
            body: body,
            preRequestScripts: preScripts,
            responseHandlers: handlers,
            tags: nameTag.map { tags.merging(["name": $0]) { a, _ in a } } ?? tags,
            range: finalRange,
            requestLineRange: SourceRange(
                startLine: requestLine + 1, startColumn: requestLineCols.0,
                endLine: requestLine + 1, endColumn: requestLineCols.1
            )
        )
        requests.append(req)
    }

    private func isHandlerStart(_ trimmed: Substring) -> Bool {
        let rest = trimmed.dropFirst()
        return rest.first == " " || rest.first == "\t" || rest.hasPrefix("{%")
    }

    /// Collects `< {% ... %}`, `> {% ... %}` or `< path` / `> path` starting at line `start`.
    private mutating func collectScript(at start: Int, marker: Character, kind: RequestScript.Kind, end: Int) -> (RequestScript?, Int) {
        let first = lines[start].drop(while: { $0 == " " || $0 == "\t" }).dropFirst() // drop marker
        let afterMarker = first.drop(while: { $0 == " " || $0 == "\t" })
        if afterMarker.hasPrefix("{%") {
            var content = afterMarker.dropFirst(2)
            // Single-line form.
            if let close = content.range(of: "%}") {
                let code = String(content[..<close.lowerBound]).trimmingCharacters(in: .whitespaces)
                let range = SourceRange(startLine: start + 1, endLine: start + 1, endColumn: lines[start].utf16.count + 1)
                return (RequestScript(kind: kind, source: .inline(code), range: range), start + 1)
            }
            var codeLines: [String] = []
            let firstRest = content.trimmingCharacters(in: .whitespaces)
            if !firstRest.isEmpty { codeLines.append(String(content)) }
            // Code starts on the marker line when text follows `{%`, otherwise on the next line.
            let firstCodeLine = firstRest.isEmpty ? start + 2 : start + 1
            var j = start + 1
            while j < end {
                let line = lines[j]
                if let close = line.range(of: "%}") {
                    let before = line[..<close.lowerBound]
                    if !before.trimmingCharacters(in: .whitespaces).isEmpty { codeLines.append(String(before)) }
                    let range = SourceRange(startLine: start + 1, endLine: j + 1, endColumn: line.utf16.count + 1)
                    return (RequestScript(kind: kind, source: .inline(codeLines.joined(separator: "\n")), range: range,
                                          firstCodeLine: firstCodeLine), j + 1)
                }
                codeLines.append(line)
                j += 1
            }
            content = ""
            diagnostics.append(.init(severity: .error, message: "Unterminated script block (missing %})", line: start + 1))
            let range = SourceRange(startLine: start + 1, endLine: end, endColumn: 1)
            return (RequestScript(kind: kind, source: .inline(codeLines.joined(separator: "\n")), range: range,
                                  firstCodeLine: firstCodeLine), end)
        }
        let path = afterMarker.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { return (nil, start + 1) }
        let range = SourceRange(startLine: start + 1, endLine: start + 1, endColumn: lines[start].utf16.count + 1)
        return (RequestScript(kind: kind, source: .file(path: path), range: range), start + 1)
    }

    private func makeBody(from bodyLines: [(line: Int, text: String)]) -> RequestBody? {
        var items = bodyLines
        while let f = items.first, f.text.trimmingCharacters(in: .whitespaces).isEmpty { items.removeFirst() }
        while let l = items.last, l.text.trimmingCharacters(in: .whitespaces).isEmpty { items.removeLast() }
        guard let firstItem = items.first, let lastItem = items.last else { return nil }

        var parts: [BodyPart] = []
        var textBuffer: [String] = []
        func flush() {
            if !textBuffer.isEmpty { parts.append(.text(textBuffer.joined(separator: "\n"))); textBuffer.removeAll() }
        }
        for item in items {
            let trimmed = item.text.drop(while: { $0 == " " || $0 == "\t" })
            if trimmed.hasPrefix("<") && !trimmed.hasPrefix("<>") {
                var rest = trimmed.dropFirst()
                if rest.hasPrefix("@") { rest = rest.dropFirst() } // `<@ file` (substitution) treated as plain file in M1
                if rest.first == " " || rest.first == "\t" {
                    let path = rest.trimmingCharacters(in: .whitespaces)
                    if !path.isEmpty {
                        flush()
                        parts.append(.file(path: path))
                        continue
                    }
                }
            }
            textBuffer.append(item.text)
        }
        flush()
        return RequestBody(
            parts: parts,
            range: SourceRange(startLine: firstItem.line + 1, endLine: lastItem.line + 1, endColumn: lastItem.text.utf16.count + 1)
        )
    }
}
