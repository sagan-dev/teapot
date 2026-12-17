import Foundation

/// One line of a diff hunk.
public struct GitDiffLine: Sendable, Hashable {
    public enum Kind: Sendable, Hashable { case context, added, removed, noNewline }
    public var kind: Kind
    public var text: String
    /// 1-based line in the old / new file (nil for added / removed lines on the other side).
    public var oldLine: Int?
    public var newLine: Int?

    public init(kind: Kind, text: String, oldLine: Int? = nil, newLine: Int? = nil) {
        self.kind = kind
        self.text = text
        self.oldLine = oldLine
        self.newLine = newLine
    }
}

public struct GitDiffHunk: Sendable, Hashable {
    /// `@@ -1,4 +1,5 @@ ### Section`
    public var header: String
    public var oldStart: Int
    public var oldCount: Int
    public var newStart: Int
    public var newCount: Int
    public var lines: [GitDiffLine]
}

/// The diff of one file.
public struct GitFileDiff: Sendable, Hashable {
    public var oldPath: String?
    public var newPath: String?
    public var isNew = false
    public var isDeleted = false
    public var isBinary = false
    public var renamedFrom: String?
    public var hunks: [GitDiffHunk] = []

    public init(oldPath: String? = nil, newPath: String? = nil) {
        self.oldPath = oldPath
        self.newPath = newPath
    }

    public var path: String { newPath ?? oldPath ?? "" }
    public var additions: Int { hunks.reduce(0) { $0 + $1.lines.filter { $0.kind == .added }.count } }
    public var deletions: Int { hunks.reduce(0) { $0 + $1.lines.filter { $0.kind == .removed }.count } }
    /// Text of the added lines (secret scanning).
    public var addedText: String { hunks.flatMap(\.lines).filter { $0.kind == .added }.map(\.text).joined(separator: "\n") }
}

/// Parser for `git diff` (unified format, `diff --git` headers).
public enum GitDiffParser {
    public static func parse(_ output: String) -> [GitFileDiff] {
        var files: [GitFileDiff] = []
        var current: GitFileDiff?
        var hunk: GitDiffHunk?
        var oldLine = 0
        var newLine = 0

        func flushHunk() {
            if let h = hunk { current?.hunks.append(h) }
            hunk = nil
        }
        func flushFile() {
            flushHunk()
            if let f = current { files.append(f) }
            current = nil
        }

        var lines = output.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        for raw in lines {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            if line.hasPrefix("diff --git ") {
                flushFile()
                let (a, b) = splitGitPaths(String(line.dropFirst("diff --git ".count)))
                current = GitFileDiff(oldPath: a, newPath: b)
                continue
            }
            guard current != nil else { continue }
            if hunk != nil {
                if line.hasPrefix("+") { hunk!.lines.append(GitDiffLine(kind: .added, text: String(line.dropFirst()), newLine: newLine)); newLine += 1; continue }
                if line.hasPrefix("-") { hunk!.lines.append(GitDiffLine(kind: .removed, text: String(line.dropFirst()), oldLine: oldLine)); oldLine += 1; continue }
                if line.hasPrefix(" ") || line.isEmpty {
                    hunk!.lines.append(GitDiffLine(kind: .context, text: String(line.dropFirst()), oldLine: oldLine, newLine: newLine))
                    oldLine += 1; newLine += 1
                    continue
                }
                if line.hasPrefix("\\") { hunk!.lines.append(GitDiffLine(kind: .noNewline, text: String(line.dropFirst(2)))); continue }
            }
            if line.hasPrefix("@@"), let parsed = parseHunkHeader(line) {
                flushHunk()
                hunk = parsed
                oldLine = parsed.oldStart
                newLine = parsed.newStart
                continue
            }
            flushHunk()
            if line.hasPrefix("new file mode") { current?.isNew = true; current?.oldPath = nil }
            else if line.hasPrefix("deleted file mode") { current?.isDeleted = true; current?.newPath = nil }
            else if line.hasPrefix("rename from ") { current?.renamedFrom = unquote(String(line.dropFirst("rename from ".count))) }
            else if line.hasPrefix("rename to ") { current?.newPath = unquote(String(line.dropFirst("rename to ".count))) }
            else if line.hasPrefix("Binary files ") || line == "GIT binary patch" { current?.isBinary = true }
            else if line.hasPrefix("--- ") {
                let p = String(line.dropFirst(4))
                if p == "/dev/null" { current?.isNew = true; current?.oldPath = nil } else { current?.oldPath = stripPrefix(unquote(p)) }
            } else if line.hasPrefix("+++ ") {
                let p = String(line.dropFirst(4))
                if p == "/dev/null" { current?.isDeleted = true; current?.newPath = nil } else { current?.newPath = stripPrefix(unquote(p)) }
            }
        }
        flushFile()
        return files
    }

    /// `@@ -1,4 +1,5 @@ heading` (a missing count means 1).
    static func parseHunkHeader(_ line: String) -> GitDiffHunk? {
        let parts = line.split(separator: " ")
        guard parts.count >= 3, parts[0] == "@@", parts[1].hasPrefix("-"), parts[2].hasPrefix("+") else { return nil }
        func range(_ s: Substring) -> (Int, Int)? {
            let nums = s.dropFirst().split(separator: ",")
            guard let start = Int(nums[0]) else { return nil }
            let count = nums.count > 1 ? Int(nums[1]) ?? 1 : 1
            return (start, count)
        }
        guard let old = range(parts[1]), let new = range(parts[2]) else { return nil }
        return GitDiffHunk(header: line, oldStart: old.0, oldCount: old.1, newStart: new.0, newCount: new.1, lines: [])
    }

    /// `a/x b/x` (or quoted forms) → paths without the `a/` `b/` prefixes.
    static func splitGitPaths(_ s: String) -> (String?, String?) {
        if s.hasPrefix("\"") {
            // "a/x y" "b/x y" or "a/x" b/x
            var rest = s.dropFirst()
            var first = ""
            var escaped = false
            while let c = rest.first {
                rest = rest.dropFirst()
                if escaped { first.append(c); escaped = false; continue }
                if c == "\\" { escaped = true; first.append(c); continue }
                if c == "\"" { break }
                first.append(c)
            }
            let second = rest.trimmingCharacters(in: .whitespaces)
            return (stripPrefix(unquote("\"" + first + "\"")), stripPrefix(unquote(second)))
        }
        // Unquoted: both halves are equal for non-renames ("a/P b/P").
        let chars = Array(s)
        if chars.count > 5, (chars.count - 5) % 2 == 0, s.hasPrefix("a/") {
            let n = (chars.count - 5) / 2
            let first = String(chars[2..<(2 + n)])
            let second = String(chars[(5 + n)...])
            if first == second, String(chars[(2 + n)..<(5 + n)]) == " b/" { return (first, second) }
        }
        if let r = s.range(of: " b/") {
            return (stripPrefix(String(s[..<r.lowerBound])), String(s[r.upperBound...]))
        }
        return (stripPrefix(s), nil)
    }

    static func stripPrefix(_ p: String) -> String {
        if p.hasPrefix("a/") || p.hasPrefix("b/") || p.hasPrefix("i/") || p.hasPrefix("w/") || p.hasPrefix("c/") || p.hasPrefix("o/") {
            return String(p.dropFirst(2))
        }
        return p
    }

    /// C-style quoted path (`"tab\there"`, octal UTF-8 bytes) → plain path.
    static func unquote(_ s: String) -> String {
        guard s.count >= 2, s.hasPrefix("\""), s.hasSuffix("\"") else { return s }
        var bytes: [UInt8] = []
        var chars = Array(s.dropFirst().dropLast().utf8)[...]
        while let c = chars.popFirst() {
            guard c == UInt8(ascii: "\\"), let n = chars.popFirst() else { bytes.append(c); continue }
            switch n {
            case UInt8(ascii: "n"): bytes.append(10)
            case UInt8(ascii: "t"): bytes.append(9)
            case UInt8(ascii: "r"): bytes.append(13)
            case UInt8(ascii: "\""): bytes.append(34)
            case UInt8(ascii: "\\"): bytes.append(92)
            case UInt8(ascii: "0")...UInt8(ascii: "7"):
                var value = Int(n - UInt8(ascii: "0"))
                for _ in 0..<2 {
                    if let d = chars.first, d >= UInt8(ascii: "0"), d <= UInt8(ascii: "7") {
                        value = value * 8 + Int(d - UInt8(ascii: "0"))
                        chars = chars.dropFirst()
                    }
                }
                bytes.append(UInt8(truncatingIfNeeded: value))
            default: bytes.append(n)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The diff of an untracked file: every line added (no `git` call needed).
    public static func addition(path: String, contents: Data) -> GitFileDiff {
        var diff = GitFileDiff(oldPath: nil, newPath: path)
        diff.isNew = true
        if contents.prefix(8000).contains(0) {
            diff.isBinary = true
            return diff
        }
        let text = String(decoding: contents, as: UTF8.self)
        guard !text.isEmpty else { return diff }
        var lines = text.components(separatedBy: "\n")
        let endsWithNewline = lines.last == ""
        if endsWithNewline { lines.removeLast() }
        var out = lines.enumerated().map { GitDiffLine(kind: .added, text: $1.hasSuffix("\r") ? String($1.dropLast()) : $1, newLine: $0 + 1) }
        if !endsWithNewline { out.append(GitDiffLine(kind: .noNewline, text: "No newline at end of file")) }
        diff.hunks = [GitDiffHunk(header: "@@ -0,0 +1,\(lines.count) @@", oldStart: 0, oldCount: 0, newStart: 1, newCount: lines.count, lines: out)]
        return diff
    }
}
