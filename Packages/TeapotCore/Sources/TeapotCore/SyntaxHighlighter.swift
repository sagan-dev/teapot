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
        // GraphQL (GRAPHQL request bodies, .graphql files)
        case gqlKeyword, gqlType, gqlField, gqlArgument, gqlVariable, gqlDirective, gqlString, gqlNumber, gqlLiteral, gqlComment, gqlPunctuation
        // HTML / XML response bodies
        case markupTag, markupAttribute, markupValue, markupComment, markupDeclaration, markupEntity, markupPunctuation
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

        enum Role { case other, requestLine, header, body, script, fileRef, graphql }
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
        // GRAPHQL bodies: the inline document and the JSON variables block.
        for r in parsed.requests where r.method == "GRAPHQL" {
            guard let body = r.body, case .text(let first)? = body.parts.first else { continue }
            let firstLine = body.range.startLine - 1
            guard firstLine >= 0, firstLine < starts.count else { continue }
            let base = starts[firstLine]
            let (query, _, varsOffset) = GQLRequestParts.splitText(first)
            for t in graphQLTokens(for: query) { tokens.append(SyntaxToken(kind: t.kind, range: NSRange(location: base + t.range.location, length: t.range.length))) }
            if let varsOffset {
                let vars = (first as NSString).substring(from: varsOffset)
                for t in jsonTokens(for: vars) {
                    tokens.append(SyntaxToken(kind: t.kind, range: NSRange(location: base + varsOffset + t.range.location, length: t.range.length)))
                }
            }
            let lineCount = first.components(separatedBy: "\n").count
            for l in firstLine..<min(lines.count, firstLine + lineCount) { roles[l] = .graphql }
        }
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
            case .graphql:
                break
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
            if roles[i] != .script, roles[i] != .graphql, !HTTPFileParser.isComment(trimmed) || roles[i] == .body {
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

    /// GraphQL tokens for a document (offsets relative to `text`). Names are classified by
    /// context: keywords, types, fields, arguments, variables, directives, enum literals.
    public static func graphQLTokens(for text: String) -> [SyntaxToken] {
        let (all, _) = GQLLexer.tokenize(text)
        let toks = all.filter { $0.kind != .eof }
        var out: [SyntaxToken] = []
        var stack: [Character] = [] // "s" selection, "p" paren, "b" bracket, "o" object value
        var lastSignificant: GQLToken?
        var expectType = false
        func add(_ kind: SyntaxToken.Kind, _ t: GQLToken) { out.append(SyntaxToken(kind: kind, range: t.span.nsRange)) }
        let keywords: Set<String> = ["query", "mutation", "subscription", "fragment", "on", "schema", "scalar", "type", "interface",
                                     "union", "enum", "input", "directive", "extend", "implements", "repeatable"]
        for (i, t) in toks.enumerated() {
            let next = toks[(i + 1)...].first { $0.kind != .comment }
            let inValue = ["p", "b", "o"].contains(stack.last ?? "s")
            switch t.kind {
            case .comment: add(.gqlComment, t); continue
            case .string, .blockString: add(.gqlString, t)
            case .int, .float: add(.gqlNumber, t)
            case .template: add(.variable, t)
            case .dollar:
                if let n = next, n.kind == .name, n.span.start == t.span.end {
                    out.append(SyntaxToken(kind: .gqlVariable, range: NSRange(location: t.span.start, length: n.span.end - t.span.start)))
                }
            case .at:
                if let n = next, n.kind == .name {
                    out.append(SyntaxToken(kind: .gqlDirective, range: NSRange(location: t.span.start, length: n.span.end - t.span.start)))
                }
            case .name:
                if lastSignificant?.kind == .dollar || lastSignificant?.kind == .at { break }
                if expectType || lastSignificant?.value == "on" && lastSignificant?.kind == .name {
                    add(.gqlType, t)
                } else if inValue && next?.kind == .colon {
                    add(.gqlArgument, t)
                } else if inValue && (t.value == "true" || t.value == "false" || t.value == "null") {
                    add(.gqlLiteral, t)
                } else if inValue {
                    add(lastSignificant?.kind == .colon && stack.last == "p" && isVariableDefinitionType(toks, i) ? .gqlType : .gqlLiteral, t)
                } else if stack.isEmpty && keywords.contains(t.value) {
                    add(.gqlKeyword, t)
                } else if t.value == "on" && lastSignificant?.kind == .spread {
                    add(.gqlKeyword, t)
                } else if stack.isEmpty {
                    add(lastSignificant.map { keywords.contains($0.value) && $0.value != "fragment" && $0.value != "query" && $0.value != "mutation" && $0.value != "subscription" } == true ? .gqlType : .gqlField, t)
                } else {
                    add(.gqlField, t)
                }
            case .braceL: stack.append(inValue ? "o" : "s"); add(.gqlPunctuation, t)
            case .braceR: _ = stack.popLast(); add(.gqlPunctuation, t)
            case .parenL: stack.append("p"); add(.gqlPunctuation, t)
            case .parenR: _ = stack.popLast(); add(.gqlPunctuation, t)
            case .bracketL: stack.append("b")
            case .bracketR: _ = stack.popLast()
            case .spread: add(.gqlPunctuation, t)
            default: break
            }
            expectType = false
            if t.kind == .colon, stack.last == "p", isVariableDefinitionContext(toks, i) { expectType = true }
            if t.kind == .bracketL, expectTypeAfterBracket(toks, i) { expectType = true }
            lastSignificant = t
        }
        return out
    }

    /// `$name:` inside parentheses — the next name is a type.
    private static func isVariableDefinitionContext(_ toks: [GQLToken], _ colon: Int) -> Bool {
        colon >= 2 && toks[colon - 1].kind == .name && toks[colon - 2].kind == .dollar
    }

    private static func isVariableDefinitionType(_ toks: [GQLToken], _ i: Int) -> Bool {
        i >= 3 && toks[i - 1].kind == .colon && toks[i - 2].kind == .name && toks[i - 3].kind == .dollar
    }

    private static func expectTypeAfterBracket(_ toks: [GQLToken], _ i: Int) -> Bool {
        var j = i - 1
        while j >= 0, toks[j].kind == .bracketL { j -= 1 }
        return j >= 2 && toks[j].kind == .colon && isVariableDefinitionContext(toks, j)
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
