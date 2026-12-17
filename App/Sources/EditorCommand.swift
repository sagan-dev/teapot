import Foundation

/// Programmatic, undoable edits of the code editor (Prettify, Insert field path,
/// `_entities` query…). The editor is an `NSTextView` on macOS and a `UITextView` on iPad.
enum EditorCommand {
    case insertAtCaret(String)
    /// Replacements in file offsets, applied back to front.
    case replace([(range: NSRange, text: String)])
    case select(NSRange)
}

/// Text helpers shared by both editors (UTF-16 offsets, 1-based lines).
enum EditorText {
    static func line(at location: Int, in ns: NSString) -> Int {
        var line = 1
        var i = 0
        let end = min(location, ns.length)
        while i < end {
            let r = ns.range(of: "\n", options: [], range: NSRange(location: i, length: end - i))
            if r.location == NSNotFound { break }
            line += 1
            i = r.location + 1
        }
        return line
    }

    /// Offset of the start of `line` (1-based).
    static func offset(ofLine line: Int, in ns: NSString) -> Int {
        var current = 1
        var loc = 0
        while current < line, loc < ns.length {
            let r = ns.range(of: "\n", options: [], range: NSRange(location: loc, length: ns.length - loc))
            if r.location == NSNotFound { break }
            loc = r.location + 1
            current += 1
        }
        return min(loc, ns.length)
    }
}
