import Foundation

/// A parsed CSV file: a header row (variable names) and data rows of the same width.
public struct CSVTable: Sendable, Hashable {
    public var columns: [String]
    public var rows: [[String]]
    /// The field separator that was used (detected or forced).
    public var delimiter: Character
    /// Problems that did not stop parsing (ragged rows, renamed headers, …).
    public var warnings: [String]

    public init(columns: [String], rows: [[String]], delimiter: Character = ",", warnings: [String] = []) {
        self.columns = columns
        self.rows = rows
        self.delimiter = delimiter
        self.warnings = warnings
    }

    /// Values of one column, top to bottom.
    public func values(of column: String) -> [String]? {
        guard let i = columns.firstIndex(of: column) else { return nil }
        return rows.map { $0[i] }
    }
}

public enum CSVError: Error, Equatable, CustomStringConvertible {
    case empty
    case unterminatedQuote(line: Int)
    case undecodable

    public var description: String {
        switch self {
        case .empty: "The CSV file is empty (a header row with column names is required)."
        case .unterminatedQuote(let line): "Unterminated quoted field starting on line \(line)."
        case .undecodable: "The CSV file is not valid UTF-8, UTF-16 or Windows-1252 text."
        }
    }
}

/// RFC 4180 CSV reader with the usual real-world extensions:
///
/// - `"quoted"` fields with `""` escapes, delimiters and line breaks inside quotes;
/// - CRLF, LF or CR line endings; a UTF-8 / UTF-16 byte order mark is skipped;
/// - the delimiter is detected from the header row (`,`, `;` — Excel/Numbers in many
///   European locales — or tab), unless one is given;
/// - the first row is the header: its cells become variable names (trimmed; empty or duplicate
///   names are renamed and reported);
/// - empty lines are skipped, short rows are padded and long rows truncated (with a warning).
public enum CSVParser {
    public static let candidateDelimiters: [Character] = [",", ";", "\t", "|"]

    public static func parse(data: Data, delimiter: Character? = nil) throws -> CSVTable {
        try parse(decode(data), delimiter: delimiter)
    }

    /// Text from bytes: BOM-aware UTF-8 / UTF-16, then Windows-1252 as a last resort.
    public static func decode(_ data: Data) throws -> String {
        let bytes = [UInt8](data.prefix(3))
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            guard let s = String(data: data.dropFirst(3), encoding: .utf8) else { throw CSVError.undecodable }
            return s
        }
        if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) {
            guard let s = String(data: data, encoding: .utf16) else { throw CSVError.undecodable }
            return s
        }
        if let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .windowsCP1252) { return s }
        throw CSVError.undecodable
    }

    public static func parse(_ text: String, delimiter forced: Character? = nil) throws -> CSVTable {
        var text = text
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let delimiter = forced ?? detectDelimiter(text)
        var records = try records(in: text, delimiter: delimiter)
        // Skip empty lines (a record with a single empty, unquoted field).
        records.removeAll { $0.fields.count == 1 && $0.fields[0].isEmpty && !$0.quoted }
        guard let header = records.first else { throw CSVError.empty }

        var warnings: [String] = []
        var columns: [String] = []
        var used = Set<String>()
        for (i, raw) in header.fields.enumerated() {
            var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty {
                name = "column\(i + 1)"
                warnings.append("Column \(i + 1) has no name; using \"\(name)\".")
            }
            if used.contains(name) {
                var n = 2
                while used.contains("\(name)_\(n)") { n += 1 }
                warnings.append("Duplicate column \"\(name)\" renamed to \"\(name)_\(n)\".")
                name = "\(name)_\(n)"
            }
            if !isVariableName(name) {
                warnings.append("Column \"\(name)\" is not a plain variable name; use letters, digits, _ , - or . to reference it as {{\(name)}}.")
            }
            used.insert(name)
            columns.append(name)
        }

        var rows: [[String]] = []
        var ragged: [Int] = []
        for record in records.dropFirst() {
            var fields = record.fields
            if fields.count != columns.count {
                ragged.append(record.line)
                if fields.count < columns.count {
                    fields += Array(repeating: "", count: columns.count - fields.count)
                } else {
                    fields = Array(fields.prefix(columns.count))
                }
            }
            rows.append(fields)
        }
        if !ragged.isEmpty {
            let lines = ragged.prefix(5).map(String.init).joined(separator: ", ") + (ragged.count > 5 ? ", …" : "")
            warnings.append("\(ragged.count) row\(ragged.count == 1 ? " has" : "s have") a different number of fields than the header (line \(lines)); missing fields are empty, extra fields are ignored.")
        }
        return CSVTable(columns: columns, rows: rows, delimiter: delimiter, warnings: warnings)
    }

    /// The candidate that occurs most often (outside quotes) in the first record; `,` on a tie.
    public static func detectDelimiter(_ text: String) -> Character {
        var counts: [Character: Int] = [:]
        var inQuotes = false
        for ch in text {
            if ch == "\"" { inQuotes.toggle(); continue }
            if inQuotes { continue }
            if ch == "\n" || ch == "\r" { break }
            if candidateDelimiters.contains(ch) { counts[ch, default: 0] += 1 }
        }
        var best: Character = ","
        var bestCount = counts[","] ?? 0
        for c in candidateDelimiters where (counts[c] ?? 0) > bestCount {
            best = c
            bestCount = counts[c] ?? 0
        }
        return best
    }

    /// A column name usable as `{{name}}`.
    public static func isVariableName(_ name: String) -> Bool {
        !name.isEmpty && name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "_-.".unicodeScalars.contains($0) }
    }

    struct Record {
        var fields: [String]
        var line: Int
        var quoted: Bool
    }

    static func records(in text: String, delimiter: Character) throws -> [Record] {
        var records: [Record] = []
        var fields: [String] = []
        var field = ""
        var quoted = false        // the current field started with a quote
        var anyQuoted = false
        var inQuotes = false
        var line = 1
        var recordLine = 1
        var quoteLine = 1
        var chars = Array(text)   // Characters: "\r\n" is a single grapheme
        if chars.last != "\n" && chars.last != "\r" && chars.last != "\r\n" { chars.append("\n") }
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if inQuotes {
                if ch == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        field.append("\"")
                        i += 2
                        continue
                    }
                    inQuotes = false
                } else {
                    if ch == "\n" || ch == "\r\n" || ch == "\r" { line += 1 }
                    field.append(ch)
                }
                i += 1
                continue
            }
            switch ch {
            case "\"" where field.isEmpty && !quoted:
                inQuotes = true
                quoted = true
                anyQuoted = true
                quoteLine = line
            case delimiter:
                fields.append(field)
                field = ""
                quoted = false
            case "\n", "\r\n", "\r":
                fields.append(field)
                records.append(Record(fields: fields, line: recordLine, quoted: anyQuoted))
                fields = []
                field = ""
                quoted = false
                anyQuoted = false
                line += 1
                recordLine = line
            default:
                // Text after a closing quote ("a"b) is kept as-is (lenient, like spreadsheets).
                field.append(ch)
            }
            i += 1
        }
        if inQuotes { throw CSVError.unterminatedQuote(line: quoteLine) }
        return records
    }

    /// Writes a table as RFC 4180 CSV (CRLF line endings, quotes only where needed).
    public static func write(columns: [String], rows: [[String]], delimiter: Character = ",") -> String {
        func cell(_ s: String) -> String {
            let needsQuotes = s.contains(delimiter) || s.contains("\"") || s.contains("\n") || s.contains("\r")
                || s.hasPrefix(" ") || s.hasSuffix(" ")
            return needsQuotes ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
        }
        return ([columns] + rows).map { $0.map(cell).joined(separator: String(delimiter)) }.joined(separator: "\r\n") + "\r\n"
    }
}
