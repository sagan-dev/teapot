import Foundation

/// `# @data ./file.csv` — a Teapot extension that binds a CSV file to a request: every column
/// becomes a variable and every row an iteration (like a JetBrains loop over parallel arrays).
///
/// It is a comment, so the JetBrains HTTP Client ignores it and sends the request once.
/// The path is relative to the `.http` file; quote it when it contains spaces.
public struct DataBinding: Sendable, Hashable {
    public static let tag = "data"

    /// Path as written (without quotes).
    public var path: String

    public init(path: String) {
        self.path = path
    }

    public init?(_ def: HTTPRequestDefinition) {
        guard let raw = def.tags[Self.tag] else { return nil }
        let path = Self.unquote(raw.trimmingCharacters(in: .whitespaces))
        guard !path.isEmpty else { return nil }
        self.path = path
    }

    static func unquote(_ s: String) -> String {
        if s.count >= 2, let f = s.first, f == s.last, f == "\"" || f == "'" {
            return String(s.dropFirst().dropLast())
        }
        return s
    }

    /// The file, relative to the `.http` file's directory (absolute paths and `~` are kept).
    public func url(relativeTo baseDirectory: URL?) -> URL {
        RequestBuilder(resolver: VariableResolver(layers: []), baseDirectory: baseDirectory).resolveFile(path)
    }

    /// Reads and parses the bound file. `.tsv` files are tab separated; other files are
    /// detected (`,` / `;` / tab).
    ///
    /// Apple Numbers documents are refused with export instructions: `.numbers` is a ZIP (or
    /// package) of Snappy-compressed protobuf "IWA" archives whose schema is private and
    /// changes between Numbers versions, so it cannot be read with public APIs.
    public func load(relativeTo baseDirectory: URL?) throws -> CSVTable {
        let url = url(relativeTo: baseDirectory)
        switch url.pathExtension.lowercased() {
        case "numbers":
            throw DataSourceError.numbersDocument(url.lastPathComponent)
        case "xlsx", "xls", "ods":
            throw DataSourceError.unsupported("Spreadsheet documents are not supported; save the sheet as CSV.")
        default:
            break
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw DataSourceError.unreadable(path)
        }
        do {
            return try CSVParser.parse(data: data, delimiter: url.pathExtension.lowercased() == "tsv" ? "\t" : nil)
        } catch let error as CSVError {
            throw DataSourceError.invalid(path, error)
        }
    }

    /// Path for a `# @data` line: relative to `directory` (`./data/users.csv`, `../shared/x.csv`).
    public static func relativePath(of file: URL, from directory: URL) -> String {
        let a = directory.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let b = file.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        var common = 0
        while common < min(a.count, b.count) && a[common] == b[common] { common += 1 }
        if common <= 1 { return file.path } // nothing in common but "/"
        let up = Array(repeating: "..", count: a.count - common)
        let rest = Array(b[common...])
        let parts = up + rest
        let path = parts.joined(separator: "/")
        return up.isEmpty ? "./" + path : path
    }

    /// The text written after `# @data` (quoted when the path contains whitespace).
    /// An Apple Numbers document (a `.numbers` file or package): not readable, see `load`.
    public static func isNumbersDocument(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "numbers"
    }

    /// The CSV a Numbers document should be exported to (`orders.numbers` → `orders.csv`).
    public static func csvExportName(for url: URL) -> String {
        url.deletingPathExtension().lastPathComponent + ".csv"
    }

    public static func directiveValue(for path: String) -> String {
        path.contains(where: \.isWhitespace) ? "\"\(path)\"" : path
    }
}

public enum DataSourceError: Error, Equatable, CustomStringConvertible {
    case unreadable(String)
    case invalid(String, CSVError)
    case unsupported(String)
    /// An Apple Numbers document (file name): the user has to export it as CSV.
    case numbersDocument(String)

    public var description: String {
        switch self {
        case .numbersDocument(let name):
            "\(name) is an Apple Numbers document, which Teapot cannot read (a private format). In Numbers choose "
                + "File ▸ Export To ▸ CSV…, save it next to this .http file and bind the .csv instead."
        case .unreadable(let path): "Data file \(path) not found or not readable."
        case .invalid(let path, let error): "Data file \(path): \(error)"
        case .unsupported(let message): message
        }
    }
}

/// Edits of the `# @data` line of a request in the `.http` text.
public enum DataDirective {
    /// The text with the request's `# @data` line set to `path` (added after the `###`
    /// separator, replaced in place) or removed when `path` is `nil`.
    public static func setting(_ path: String?, for request: HTTPRequestDefinition, in text: String) -> String {
        settingTag(DataBinding.tag, to: path.map(DataBinding.directiveValue(for:)), for: request, in: text)
    }

    /// `# @pre-request-per-row` (Teapot): the request's pre-request scripts run before every row.
    public static let perRowTag = "pre-request-per-row"

    /// The text with the request's `# @<tag> value` line set (`""` = a tag without value), replaced
    /// in place or added after the `###` separator; removed when `value` is `nil`.
    public static func settingTag(_ tag: String, to value: String?, for request: HTTPRequestDefinition, in text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        let first = max(0, request.range.startLine - 1)
        let requestLine = min(lines.count, max(first, request.requestLineRange.startLine - 1))
        let existing = (first..<requestLine).first { isTagLine(lines[$0], tag: tag) }
        let newLine = value.map { $0.isEmpty ? "# @\(tag)" : "# @\(tag) \($0)" }

        switch (existing, newLine) {
        case (let index?, let line?):
            lines[index] = line
        case (let index?, nil):
            lines.remove(at: index)
        case (nil, let line?):
            // After the `###` separator (or at the start of the block).
            let insertAt = lines.indices.contains(first) && HTTPFileParser.isSeparator(lines[first]) ? first + 1 : first
            lines.insert(line, at: min(insertAt, lines.count))
        case (nil, nil):
            break
        }
        return lines.joined(separator: "\n")
    }

    /// `# @<tag> …` or `// @<tag> …`.
    public static func isTagLine(_ line: String, tag: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        let body: Substring
        if t.hasPrefix("#") { body = t.dropFirst() } else if t.hasPrefix("//") { body = t.dropFirst(2) } else { return false }
        let b = body.trimmingCharacters(in: .whitespaces)
        guard b.hasPrefix("@\(tag)") else { return false }
        let rest = b.dropFirst(tag.count + 1)
        return rest.isEmpty || rest.first?.isWhitespace == true
    }

    /// `# @data …` or `// @data …`.
    public static func isDataLine(_ line: String) -> Bool { isTagLine(line, tag: DataBinding.tag) }
}
