import Foundation

/// Token-based GraphQL pretty printer ("Prettify"): two-space indentation, one selection per
/// line, arguments inline separated by `, `. Unlike an AST printer it keeps comments,
/// `{{templates}}` and string literals exactly as written, and works on incomplete documents.
public enum GQLFormatter {
    private enum Ctx { case document, selection, paren, bracket, object }

    public static func format(_ text: String) -> String {
        let source = GQLSource(text)
        let (tokens, _) = GQLLexer.tokenize(text)
        var out = ""
        var indent = 0
        var stack: [Ctx] = [.document]
        var prev: GQLToken?
        var prevSignificant: GQLToken?
        var definitions = 0

        func newline() {
            while out.hasSuffix(" ") { out.removeLast() }
            if !out.isEmpty && !out.hasSuffix("\n") { out += "\n" }
            out += String(repeating: "  ", count: indent)
        }
        func space() {
            if !out.isEmpty, !out.hasSuffix(" "), !out.hasSuffix("\n"), !out.hasSuffix("(") , !out.hasSuffix("["), !out.hasSuffix("  ") { out += " " }
        }
        func isValueEnd(_ t: GQLToken?) -> Bool {
            guard let t else { return false }
            return [.name, .int, .float, .string, .blockString, .template, .bracketR, .braceR, .bang].contains(t.kind)
        }
        func raw(_ t: GQLToken) -> String {
            switch t.kind {
            case .string, .blockString, .template, .comment, .invalid: source.substring(t.span)
            default: t.kind == .name || t.kind == .int || t.kind == .float ? t.value : source.substring(t.span)
            }
        }
        func hadNewline(before t: GQLToken) -> Bool {
            guard let p = prev else { return true }
            return source.substring(GQLSpan(p.span.end, t.span.start)).contains(where: { $0 == "\n" || $0 == "\r" })
        }

        for t in tokens where t.kind != .eof {
            let ctx = stack.last!
            if t.kind == .comment {
                if prev != nil, !hadNewline(before: t) {
                    space()
                    out += raw(t)
                } else {
                    if ctx == .document, definitions > 0, prevSignificant?.kind == .braceR { newline(); out += "\n" } else if !out.isEmpty { newline() }
                    out += raw(t)
                }
                // The next token always starts on a fresh line.
                out += "\n" + String(repeating: "  ", count: indent)
                prev = t
                continue
            }
            let afterComment = prev?.kind == .comment
            defer {
                prev = t
                prevSignificant = t
            }
            switch ctx {
            case .document, .selection:
                switch t.kind {
                case .braceL:
                    if ctx == .document, prevSignificant == nil || prevSignificant?.kind == .braceR {
                        // Shorthand query `{ … }`.
                        if definitions > 0 { newline(); out += "\n" }
                        definitions += 1
                        out += "{"
                    } else {
                        space()
                        out += "{"
                    }
                    stack.append(.selection)
                    indent += 1
                case .braceR:
                    if stack.count > 1 { stack.removeLast() }
                    indent = max(0, indent - 1)
                    newline()
                    out += "}"
                case .parenL:
                    if out.hasSuffix(" ") { out.removeLast() }
                    out += "("
                    stack.append(.paren)
                case .at:
                    space()
                    out += "@"
                case .spread:
                    if !afterComment { newline() }
                    out += "..."
                case .colon:
                    out += ": "
                case .name, .template, .string, .blockString:
                    let p = prevSignificant
                    if ctx == .document {
                        let starts = t.kind == .name && ["query", "mutation", "subscription", "fragment"].contains(t.value)
                            && (p == nil || p?.kind == .braceR)
                        if p?.kind == .at || p?.kind == .dollar {
                            out += raw(t)
                        } else if starts {
                            if definitions > 0, !afterComment { newline(); out += "\n" }
                            definitions += 1
                            out += raw(t)
                        } else {
                            space()
                            out += raw(t)
                        }
                    } else if p?.kind == .colon || p?.kind == .at || (p?.kind == .spread && t.value != "on") {
                        out += raw(t)
                    } else if p?.kind == .spread || (p?.kind == .name && p?.value == "on" && prev?.kind != .comment && isInlineFragmentOn(p, tokens: tokens)) {
                        space()
                        out += raw(t)
                    } else {
                        if !afterComment { newline() }
                        out += raw(t)
                    }
                default:
                    space()
                    out += raw(t)
                }
            case .paren, .bracket, .object:
                switch t.kind {
                case .parenR:
                    stack.removeLast()
                    while out.hasSuffix(" ") { out.removeLast() }
                    out += ")"
                case .bracketR:
                    stack.removeLast()
                    while out.hasSuffix(" ") { out.removeLast() }
                    out += "]"
                case .braceR:
                    stack.removeLast()
                    while out.hasSuffix(" ") { out.removeLast() }
                    out += out.hasSuffix("{") ? "}" : " }"
                case .colon:
                    out += ": "
                case .equals:
                    space()
                    out += "= "
                case .at:
                    space()
                    out += "@"
                case .bang:
                    out += "!"
                case .parenL:
                    out += "("
                    stack.append(.paren)
                case .dollar, .name, .int, .float, .string, .blockString, .template, .bracketL, .braceL:
                    if isValueEnd(prevSignificant) { out += ", " }
                    if t.kind == .bracketL { out += "["; stack.append(.bracket) } else if t.kind == .braceL { out += "{ "; stack.append(.object) } else {
                        out += t.kind == .dollar ? "$" : raw(t)
                    }
                default:
                    out += raw(t)
                }
            }
        }
        while out.hasSuffix(" ") || out.hasSuffix("\n") { out.removeLast() }
        return out
    }

    /// `on` after `...` (inline fragment), as opposed to a field named `on`.
    private static func isInlineFragmentOn(_ on: GQLToken?, tokens: [GQLToken]) -> Bool {
        guard let on, let i = tokens.firstIndex(of: on) else { return false }
        var j = i - 1
        while j >= 0, tokens[j].kind == .comment { j -= 1 }
        return j >= 0 && tokens[j].kind == .spread
    }

    /// Prettifies a `GRAPHQL` request body (query + JSON variables block), keeping key order.
    public static func formatRequestBody(_ body: String) -> String {
        let (query, variables, _) = GQLRequestParts.splitText(body)
        var out = format(query)
        if let variables {
            out += "\n\n" + (JSONFormatter.prettyPrint(variables) ?? variables)
        }
        return out
    }
}
