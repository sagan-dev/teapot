import Foundation

/// Platform-neutral tokenizer for `.http` files. Produces UTF-16 ranges that the
/// macOS (NSTextView) and future iPad (UITextView) editors map to colours.
public struct SyntaxToken: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case separator, comment, tag, variableDeclaration
        case method, url, httpVersion
        case headerName, headerValue
        case variable
        case jsonKey, jsonString, jsonNumber, jsonLiteral
        case scriptDelimiter, script, filePath
    }

    public var kind: Kind
    public var range: NSRange
}

public enum SyntaxHighlighter {
    public static func tokens(for text: String, file: HTTPFile? = nil) -> [SyntaxToken] {
        let parsed = file ?? HTTPFileParser().parse(text)
        let ns = text as NSString
        let lines = HTTPFileParser.splitLines(text)
        // UTF-16 offset of each line start (handles \n and \r\n).
        var starts: [Int] = []
        var offset = 0
        for line in lines {
            starts.append(offset)
            offset += line.utf16.count
            if offset < ns.length {
                offset += ns.character(at: offset) == 0x0D && offset + 1 < ns.length && ns.character(at: offset + 1) == 0x0A ? 2 : 1
            }
        }

        enum Role { case other, requestLine, header, body, script, fileRef }
        var roles = [Role](repeating: .other, count: lines.count)
        for r in parsed.requests {
            roles[safe: r.requestLineRange.startLine - 1] = .requestLine
            for h in r.headers where h.line > 0 { roles[safe: h.line - 1] = .header }
            if let b = r.body {
                for l in b.range.startLine...b.range.endLine { roles[safe: l - 1] = .body }
            }
            for s in r.preRequestScripts + r.responseHandlers {
                for l in s.range.startLine...s.range.endLine { roles[safe: l - 1] = .script }
            }
        }

        var tokens: [SyntaxToken] = []
        func add(_ kind: SyntaxToken.Kind, _ line: Int, _ col: Int, _ len: Int) {
            guard len > 0 else { return }
            tokens.append(SyntaxToken(kind: kind, range: NSRange(location: starts[line] + col, length: len)))
        }

        for (i, line) in lines.enumerated() {
            let u = Array(line.utf16)
            let lead = u.prefix(while: { $0 == 0x20 || $0 == 0x09 }).count
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            let len = u.count - lead

            if HTTPFileParser.isSeparator(line) { add(.separator, i, lead, len); continue }

            switch roles[i] {
            case .requestLine:
                if let p = HTTPFileParser.parseRequestLine(trimmed) {
                    var col = lead
                    let hasMethod = trimmed.hasPrefix(p.method + " ") || trimmed.hasPrefix(p.method + "\t")
                    if hasMethod {
                        add(.method, i, col, p.method.utf16.count)
                        col += p.method.utf16.count
                        while col < u.count, u[col] == 0x20 || u[col] == 0x09 { col += 1 }
                    }
                    add(.url, i, col, p.url.utf16.count)
                    if let v = p.version, let r = line.range(of: v, options: .backwards) {
                        add(.httpVersion, i, line.utf16.distance(from: line.utf16.startIndex, to: r.lowerBound), v.utf16.count)
                    }
                }
            case .header:
                if let colon = u.firstIndex(of: 0x3A) {
                    add(.headerName, i, lead, colon - lead)
                    add(.headerValue, i, colon + 1, u.count - colon - 1)
                }
            case .body:
                if trimmed.hasPrefix("<") && !trimmed.hasPrefix("<>") && trimmed.dropFirst().first?.isWhitespace == true {
                    add(.filePath, i, lead, len)
                } else {
                    jsonTokens(u, lineIndex: i, add: add)
                }
            case .script:
                let markers = ["< {%", "> {%", "<{%", ">{%", "%}"]
                if markers.contains(where: { trimmed.hasPrefix($0) }) || trimmed.trimmingCharacters(in: .whitespaces) == "%}" {
                    add(.scriptDelimiter, i, lead, len)
                } else if trimmed.hasPrefix("<") || trimmed.hasPrefix(">") {
                    add(.filePath, i, lead, len)
                } else {
                    add(.script, i, lead, len)
                }
            case .fileRef, .other:
                if HTTPFileParser.isComment(trimmed) {
                    let body = HTTPFileParser.commentBody(trimmed)
                    add(body.hasPrefix("@") ? .tag : .comment, i, lead, len)
                } else if HTTPFileParser.parseVariableDeclaration(trimmed) != nil {
                    add(.variableDeclaration, i, lead, len)
                } else if trimmed.hasPrefix("<>") || trimmed.hasPrefix(">") || trimmed.hasPrefix("<") {
                    add(.filePath, i, lead, len)
                }
            }

            // Variables overlay everything except comments.
            if roles[i] != .script, !HTTPFileParser.isComment(trimmed) || roles[i] == .body {
                var idx = 0
                while idx + 1 < u.count {
                    if u[idx] == 0x7B, u[idx + 1] == 0x7B { // {{
                        var j = idx + 2
                        while j + 1 < u.count, !(u[j] == 0x7D && u[j + 1] == 0x7D) { j += 1 }
                        if j + 1 < u.count {
                            add(.variable, i, idx, j + 2 - idx)
                            idx = j + 2
                            continue
                        }
                    }
                    idx += 1
                }
            }
        }
        return tokens
    }

    /// JSON tokens for a whole document (used by the response viewer).
    public static func jsonTokens(for text: String) -> [SyntaxToken] {
        let u = Array(text.utf16)
        var tokens: [SyntaxToken] = []
        jsonTokens(u, lineIndex: 0) { kind, _, col, len in
            if len > 0 { tokens.append(SyntaxToken(kind: kind, range: NSRange(location: col, length: len))) }
        }
        return tokens
    }

    private static func jsonTokens(_ u: [UInt16], lineIndex: Int, add: (SyntaxToken.Kind, Int, Int, Int) -> Void) {
        var i = 0
        while i < u.count {
            let c = u[i]
            if c == 0x22 { // "
                var j = i + 1
                while j < u.count {
                    if u[j] == 0x5C { j += 2; continue }
                    if u[j] == 0x22 { break }
                    j += 1
                }
                let end = min(j + 1, u.count)
                var k = end
                while k < u.count, u[k] == 0x20 || u[k] == 0x09 { k += 1 }
                let isKey = k < u.count && u[k] == 0x3A
                add(isKey ? .jsonKey : .jsonString, lineIndex, i, end - i)
                i = end
                continue
            }
            if (c >= 0x30 && c <= 0x39) || c == 0x2D {
                var j = i + 1
                while j < u.count, (u[j] >= 0x30 && u[j] <= 0x39) || u[j] == 0x2E || u[j] == 0x65 || u[j] == 0x45 || u[j] == 0x2B || u[j] == 0x2D { j += 1 }
                // Only treat as a number when not part of a word.
                let prevIsWord = i > 0 && isWordChar(u[i - 1])
                if !prevIsWord { add(.jsonNumber, lineIndex, i, j - i) }
                i = j
                continue
            }
            if isWordChar(c) {
                var j = i
                while j < u.count, isWordChar(u[j]) { j += 1 }
                let word = String(decoding: u[i..<j], as: UTF16.self)
                if word == "true" || word == "false" || word == "null" { add(.jsonLiteral, lineIndex, i, j - i) }
                i = j
                continue
            }
            i += 1
        }
    }

    private static func isWordChar(_ c: UInt16) -> Bool {
        (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39) || c == 0x5F
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        get { indices.contains(index) ? self[index] : nil }
        set { if let newValue, indices.contains(index) { self[index] = newValue } }
    }
}
