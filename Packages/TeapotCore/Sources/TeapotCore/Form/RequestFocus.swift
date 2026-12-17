import Foundation

/// The focused-request view: the editor shows one request's block of the file. The block runs
/// from its `###` line (the file's preamble for the first request) through its pre-request
/// scripts, headers, body, handlers and response references, up to the next `###`. Edits are
/// spliced back into that range only, so every byte outside it stays as it was.
public enum RequestFocus {
    public struct Block: Equatable, Sendable {
        /// UTF-16 range in the file, including the last line's terminator.
        public var range: NSRange
        /// The block's first line (1-based): the line number its first line shows.
        public var firstLine: Int
        /// The block's last line (1-based).
        public var lastLine: Int

        /// A file line (1-based) as a line of the block (1-based), nil outside it.
        public func local(_ fileLine: Int) -> Int? {
            (firstLine...lastLine).contains(fileLine) ? fileLine - firstLine + 1 : nil
        }

        public func fileLine(_ localLine: Int) -> Int { localLine + firstLine - 1 }
    }

    public static func block(of request: HTTPRequestDefinition, in text: String) -> Block {
        let source = SourceText(text)
        let first = max(1, min(request.range.startLine, source.lineStarts.count))
        let last = max(first, min(request.range.endLine, source.lineStarts.count))
        let start = source.lineStarts[first - 1]
        let end = last < source.lineStarts.count ? source.lineStarts[last] : (text as NSString).length
        return Block(range: NSRange(location: start, length: end - start), firstLine: first, lastLine: last)
    }

    /// The block's text.
    public static func text(of block: Block, in text: String) -> String {
        (text as NSString).substring(with: block.range)
    }

    /// The file with the block replaced by `replacement`; nothing else changes.
    public static func splice(_ text: String, block: Block, replacement: String) -> String {
        (text as NSString).replacingCharacters(in: block.range, with: replacement)
    }

    /// The request after / before `index` (⌃⌘↓ / ⌃⌘↑), clamped.
    public static func neighbour(of index: Int, step: Int, count: Int) -> Int? {
        guard count > 0 else { return nil }
        let next = index + step
        return (0..<count).contains(next) ? next : nil
    }
}
