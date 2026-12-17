import Foundation

/// A source text with its exact line table: where every line starts, how long its content is and
/// which terminator (`\n`, `\r\n`, `\r` or none) ends it. Offsets count UTF-16 code units.
///
/// Edits are expressed as `TextPatch`es on these offsets, so everything outside a patch stays
/// byte-identical (line endings, indentation, comments, other requests).
struct SourceText {
    let text: String
    private let units: [UInt16]
    /// UTF-16 offset of the first character of each line.
    let lineStarts: [Int]
    /// Length of each line without its terminator.
    let contentLengths: [Int]
    /// Length of each line's terminator (0 for the last line without one).
    let terminatorLengths: [Int]
    /// The text's first line terminator (`\n` when the text has none).
    let newline: String

    init(_ text: String) {
        self.text = text
        units = Array(text.utf16)
        var starts = [0]
        var lengths: [Int] = []
        var terminators: [Int] = []
        var newline: String?
        var lineStart = 0
        var i = 0
        while i < units.count {
            let u = units[i]
            if u == 0x0A || u == 0x0D {
                let crlf = u == 0x0D && i + 1 < units.count && units[i + 1] == 0x0A
                let length = crlf ? 2 : 1
                if newline == nil { newline = crlf ? "\r\n" : (u == 0x0A ? "\n" : "\r") }
                lengths.append(i - lineStart)
                terminators.append(length)
                i += length
                lineStart = i
                starts.append(lineStart)
            } else {
                i += 1
            }
        }
        lengths.append(units.count - lineStart)
        terminators.append(0)
        lineStarts = starts
        contentLengths = lengths
        terminatorLengths = terminators
        self.newline = newline ?? "\n"
    }

    var lineCount: Int { lineStarts.count }
    var length: Int { units.count }

    /// Offset of a 1-based line and a 1-based UTF-16 column.
    func offset(line: Int, column: Int = 1) -> Int {
        let l = min(max(line, 1), lineCount) - 1
        return lineStarts[l] + min(max(column - 1, 0), contentLengths[l])
    }

    /// Offset just after the content of a 1-based line (before its terminator).
    func contentEnd(line: Int) -> Int {
        let l = min(max(line, 1), lineCount) - 1
        return lineStarts[l] + contentLengths[l]
    }

    /// The range that removes a whole 1-based line with its terminator (or, for a last line
    /// without one, with the terminator before it).
    func wholeLineRange(_ line: Int) -> Range<Int> {
        let l = min(max(line, 1), lineCount) - 1
        if terminatorLengths[l] > 0 || l == 0 {
            return lineStarts[l]..<(lineStarts[l] + contentLengths[l] + terminatorLengths[l])
        }
        return (lineStarts[l] - terminatorLengths[l - 1])..<(lineStarts[l] + contentLengths[l])
    }

    /// The content of a 1-based line as UTF-16 units.
    func lineUnits(_ line: Int) -> ArraySlice<UInt16> {
        let l = min(max(line, 1), lineCount) - 1
        return units[lineStarts[l]..<(lineStarts[l] + contentLengths[l])]
    }

    func unit(at offset: Int) -> UInt16? { offset >= 0 && offset < units.count ? units[offset] : nil }

    func substring(_ range: Range<Int>) -> String {
        String(utf16CodeUnits: Array(units[range]), count: range.count)
    }

    /// Leading spaces / tabs of a 1-based line.
    func indentation(ofLine line: Int) -> String {
        let content = lineUnits(line)
        let count = content.prefix { $0 == 0x20 || $0 == 0x09 }.count
        return substring(content.startIndex..<(content.startIndex + count))
    }

    /// `text` with `\n`, `\r\n` and `\r` written as this text's line terminator.
    func normalizingNewlines(_ text: String) -> String {
        let lf = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return newline == "\n" ? lf : lf.replacingOccurrences(of: "\n", with: newline)
    }

    /// Applies non-overlapping patches; everything outside them is copied unchanged.
    func applying(_ patches: [TextPatch]) throws -> String {
        let sorted = patches.sorted { ($0.range.lowerBound, $0.range.upperBound) < ($1.range.lowerBound, $1.range.upperBound) }
        var out: [UInt16] = []
        out.reserveCapacity(units.count + sorted.reduce(0) { $0 + $1.replacement.utf16.count })
        var cursor = 0
        for patch in sorted {
            guard patch.range.lowerBound >= cursor, patch.range.upperBound <= units.count else {
                throw RequestFormError.overlappingEdits
            }
            out.append(contentsOf: units[cursor..<patch.range.lowerBound])
            out.append(contentsOf: patch.replacement.utf16)
            cursor = patch.range.upperBound
        }
        out.append(contentsOf: units[cursor...])
        return String(utf16CodeUnits: out, count: out.count)
    }
}

/// Replaces a UTF-16 range of a source text (an empty range inserts).
struct TextPatch: Equatable {
    var range: Range<Int>
    var replacement: String

    static func insert(_ text: String, at offset: Int) -> TextPatch { TextPatch(range: offset..<offset, replacement: text) }
    static func delete(_ range: Range<Int>) -> TextPatch { TextPatch(range: range, replacement: "") }
}

extension UInt16 {
    var isLineSpace: Bool { self == 0x20 || self == 0x09 }
    var isJSONSpace: Bool { self == 0x20 || self == 0x09 || self == 0x0A || self == 0x0D }
}
