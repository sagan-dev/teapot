import Foundation

/// Tolerant HTML / XML tokenizer and pretty-printer for response bodies. It never fails on
/// broken markup: unknown end tags are kept as text, unclosed elements close at the end, and
/// `pre`, `textarea`, `script` and `style` contents are kept exactly as received.
public enum MarkupFormatter {
    public enum Dialect: Sendable, Equatable { case html, xml }

    public enum Token: Equatable, Sendable {
        case text(String)
        /// `raw` is the whole tag as received (`<a href="x">`).
        case startTag(name: String, raw: String, selfClosing: Bool)
        case endTag(name: String, raw: String)
        case comment(String)
        /// `<!DOCTYPE …>`, `<?xml …?>`, `<![CDATA[…]]>`: kept verbatim.
        case declaration(String)
    }

    public static let voidElements: Set<String> = ["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta",
                                                   "param", "source", "track", "wbr"]
    /// Contents kept byte for byte.
    public static let rawTextElements: Set<String> = ["pre", "textarea", "script", "style"]
    /// Bodies larger than this are formatted off the main thread / on request.
    public static let largeBodyLimit = 2 * 1024 * 1024

    /// HTML or XML from the content type, else from the first bytes; nil for anything else.
    public static func dialect(contentType: String?, body: String) -> Dialect? {
        let type = (contentType ?? "").lowercased()
        if type.contains("html") { return .html }
        if type.contains("xml") || type.contains("svg") { return .xml }
        if !type.isEmpty, !type.hasPrefix("text/plain"), !type.contains("octet-stream") { return nil }
        let start = body.prefix(512).drop { $0.isWhitespace || $0 == "\u{FEFF}" }.lowercased()
        if start.hasPrefix("<!doctype html") || start.hasPrefix("<html") { return .html }
        if start.hasPrefix("<?xml") || start.hasPrefix("<svg") { return .xml }
        return nil
    }

    // MARK: Tokenizer

    public static func tokenize(_ text: String, dialect: Dialect = .html) -> [Token] {
        let s = Array(text.unicodeScalars)
        var out: [Token] = []
        var i = 0
        var textStart = 0
        func flushText(_ end: Int) {
            if end > textStart { out.append(.text(String(String.UnicodeScalarView(s[textStart..<end])))) }
        }
        func string(_ a: Int, _ b: Int) -> String { String(String.UnicodeScalarView(s[a..<min(b, s.count)])) }
        func find(_ needle: String, from: Int, caseInsensitive: Bool = false) -> Int? {
            let n = Array(needle.unicodeScalars)
            guard !n.isEmpty, s.count >= n.count else { return nil }
            var j = from
            while j + n.count <= s.count {
                var match = true
                for k in 0..<n.count {
                    let a = s[j + k], b = n[k]
                    if caseInsensitive ? (a.properties.lowercaseMapping != b.properties.lowercaseMapping) : (a != b) { match = false; break }
                }
                if match { return j }
                j += 1
            }
            return nil
        }
        while i < s.count {
            guard s[i] == "<", i + 1 < s.count else { i += 1; continue }
            let next = s[i + 1]
            if string(i, i + 4) == "<!--" {
                flushText(i)
                let end = find("-->", from: i + 4).map { $0 + 3 } ?? s.count
                out.append(.comment(string(i, end)))
                i = end; textStart = i
            } else if string(i, i + 9) == "<![CDATA[" {
                flushText(i)
                let end = find("]]>", from: i + 9).map { $0 + 3 } ?? s.count
                out.append(.declaration(string(i, end)))
                i = end; textStart = i
            } else if next == "!" || next == "?" {
                flushText(i)
                let end = find(">", from: i + 2).map { $0 + 1 } ?? s.count
                out.append(.declaration(string(i, end)))
                i = end; textStart = i
            } else if next == "/" || next.properties.isAlphabetic {
                let isEnd = next == "/"
                var j = i + (isEnd ? 2 : 1)
                let nameStart = j
                while j < s.count, !s[j].properties.isWhitespace, s[j] != ">", s[j] != "/" { j += 1 }
                let name = string(nameStart, j)
                guard !name.isEmpty, name.unicodeScalars.first!.properties.isAlphabetic else { i += 1; continue }
                // The end of the tag, skipping quoted attribute values.
                var quote: Unicode.Scalar?
                while j < s.count {
                    let c = s[j]
                    if let q = quote { if c == q { quote = nil } } else if c == "\"" || c == "'" { quote = c } else if c == ">" { break }
                    j += 1
                }
                let end = min(j + 1, s.count)
                flushText(i)
                let raw = string(i, end)
                let lower = dialect == .html ? name.lowercased() : name
                if isEnd {
                    out.append(.endTag(name: lower, raw: raw))
                    i = end; textStart = i
                } else {
                    let selfClosing = raw.hasSuffix("/>") || (dialect == .html && voidElements.contains(lower))
                    out.append(.startTag(name: lower, raw: raw, selfClosing: selfClosing))
                    i = end; textStart = i
                    if dialect == .html, !selfClosing, rawTextElements.contains(lower) {
                        // Everything up to the matching end tag, as received.
                        let close = find("</" + lower, from: i, caseInsensitive: true) ?? s.count
                        if close > i { out.append(.text(string(i, close))) }
                        i = close; textStart = i
                    }
                }
            } else {
                i += 1
            }
        }
        flushText(s.count)
        return out
    }

    // MARK: Pretty-printing

    /// The pretty-printed document, or nil when the text holds no markup.
    public static func format(_ text: String, dialect: Dialect = .html, indent: String = "  ") -> String? {
        let tokens = tokenize(text, dialect: dialect)
        guard tokens.contains(where: { if case .startTag = $0 { true } else { false } }) else { return nil }
        var lines: [String] = []
        var stack: [String] = []
        var preserve = 0   // inside pre / textarea / script / style
        func pad() -> String { String(repeating: indent, count: stack.count) }
        func append(_ line: String) { lines.append(pad() + line) }

        var k = 0
        while k < tokens.count {
            let token = tokens[k]
            switch token {
            case .text(let t):
                if preserve > 0 {
                    // Kept as received: glued to the open tag's line.
                    if lines.isEmpty { lines.append(t) } else { lines[lines.count - 1] += t }
                } else {
                    let collapsed = t.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                    if !collapsed.isEmpty { append(collapsed) }
                }
            case .comment(let c), .declaration(let c):
                if preserve > 0 { lines[lines.count - 1] += c } else { append(c) }
            case .startTag(let name, let raw, let selfClosing):
                if preserve > 0 { lines[lines.count - 1] += raw; break }
                if selfClosing { append(raw); break }
                // `<p>short text</p>` on one line.
                if k + 2 < tokens.count, case .text(let t) = tokens[k + 1], case .endTag(let endName, let endRaw) = tokens[k + 2], endName == name,
                   !rawTextElements.contains(name) || dialect == .xml {
                    let collapsed = t.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                    if collapsed.count <= 80, !t.contains("\n") || collapsed.count <= 60 {
                        append(raw + collapsed + endRaw)
                        k += 3
                        continue
                    }
                }
                if k + 1 < tokens.count, case .endTag(let endName, let endRaw) = tokens[k + 1], endName == name {
                    append(raw + endRaw)
                    k += 2
                    continue
                }
                append(raw)
                stack.append(name)
                if dialect == .html, rawTextElements.contains(name) { preserve += 1 }
            case .endTag(let name, let raw):
                if preserve > 0 {
                    if stack.last == name, rawTextElements.contains(name) {
                        preserve -= 1
                        stack.removeLast()
                        lines[lines.count - 1] += raw
                    } else {
                        lines[lines.count - 1] += raw
                    }
                    break
                }
                if let idx = stack.lastIndex(of: name) {
                    // Elements left open inside it close here (tolerant: `<li>` without `</li>`).
                    stack.removeSubrange(idx...)
                    append(raw)
                } else {
                    append(raw)   // a stray end tag is kept where it was
                }
            }
            k += 1
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Highlighting

    /// Tokens for the editor (UTF-16 ranges): tag names, attributes, values, comments,
    /// declarations, entities and the `<` `>` `/` `=` punctuation.
    public static func highlight(_ text: String) -> [SyntaxToken] {
        let ns = text as NSString
        var out: [SyntaxToken] = []
        let length = ns.length
        var i = 0
        func char(_ k: Int) -> unichar { ns.character(at: k) }
        func add(_ kind: SyntaxToken.Kind, _ start: Int, _ end: Int) {
            if end > start { out.append(SyntaxToken(kind: kind, range: NSRange(location: start, length: end - start))) }
        }
        func range(of s: String, from: Int) -> Int? {
            let r = ns.range(of: s, options: [], range: NSRange(location: from, length: length - from))
            return r.location == NSNotFound ? nil : r.location
        }
        let lt: unichar = 60, gt: unichar = 62, slash: unichar = 47, eq: unichar = 61, amp: unichar = 38, semi: unichar = 59
        let dq: unichar = 34, sq: unichar = 39
        func isSpace(_ c: unichar) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 }
        while i < length {
            let c = char(i)
            if c == amp {
                var j = i + 1
                while j < length, j - i < 12, char(j) != semi, !isSpace(char(j)), char(j) != lt { j += 1 }
                if j < length, char(j) == semi, j > i + 1 { add(.markupEntity, i, j + 1); i = j + 1; continue }
                i += 1; continue
            }
            guard c == lt, i + 1 < length else { i += 1; continue }
            if ns.substring(with: NSRange(location: i, length: min(4, length - i))) == "<!--" {
                let end = range(of: "-->", from: i + 4).map { $0 + 3 } ?? length
                add(.markupComment, i, end); i = end; continue
            }
            let next = char(i + 1)
            if next == 33 || next == 63 { // ! ?
                let end = range(of: ">", from: i + 1).map { $0 + 1 } ?? length
                add(.markupDeclaration, i, end); i = end; continue
            }
            let isEnd = next == slash
            var j = i + (isEnd ? 2 : 1)
            let nameStart = j
            while j < length, !isSpace(char(j)), char(j) != gt, char(j) != slash { j += 1 }
            guard j > nameStart else { i += 1; continue }
            add(.markupPunctuation, i, nameStart)
            add(.markupTag, nameStart, j)
            // Attributes.
            while j < length, char(j) != gt {
                let a = char(j)
                if isSpace(a) { j += 1; continue }
                if a == slash { add(.markupPunctuation, j, j + 1); j += 1; continue }
                if a == eq { add(.markupPunctuation, j, j + 1); j += 1; continue }
                if a == dq || a == sq {
                    var e = j + 1
                    while e < length, char(e) != a { e += 1 }
                    add(.markupValue, j, min(e + 1, length)); j = min(e + 1, length); continue
                }
                let s = j
                while j < length, !isSpace(char(j)), char(j) != eq, char(j) != gt, char(j) != slash { j += 1 }
                add(.markupAttribute, s, j)
            }
            if j < length { add(.markupPunctuation, j, j + 1); j += 1 }
            i = j
        }
        return out
    }
}

/// `application/x-www-form-urlencoded` bodies as name / value rows.
public enum FormURLEncoded {
    public static func rows(_ body: String) -> [(name: String, value: String)] {
        body.split(separator: "&", omittingEmptySubsequences: true).map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            func decode(_ s: Substring) -> String {
                String(s).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(s)
            }
            return (decode(parts[0]), parts.count > 1 ? decode(parts[1]) : "")
        }
    }

    public static func isFormURLEncoded(_ contentType: String?) -> Bool {
        contentType?.lowercased().contains("application/x-www-form-urlencoded") == true
    }
}
