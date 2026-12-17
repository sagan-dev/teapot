import Foundation

/// A CSV data file opened for editing in the Data table: change cells, add and delete rows.
///
/// Saving rewrites only the rows that changed. Untouched records (and the header) keep their
/// exact text — quoting, spacing and line endings — and the file keeps its encoding, byte order
/// mark, delimiter and line terminator.
public struct CSVDocument: Sendable, Hashable {
    public enum Encoding: Sendable, Hashable {
        case utf8(bom: Bool)
        case utf16
        case windows1252
    }

    /// One line of the file as it was read (a record with its terminator), or a new / changed row.
    struct Record: Sendable, Hashable {
        /// The original text, nil when the row is new or changed.
        var raw: String?
        var fields: [String]
        /// An empty line (kept as it was, not a data row).
        var isBlank: Bool
    }

    public private(set) var columns: [String]
    public private(set) var delimiter: Character
    public private(set) var encoding: Encoding
    /// `\r\n`, `\n` or `\r`, as used by the file (CRLF for a file without line breaks).
    public private(set) var lineTerminator: String
    var records: [Record]
    /// Index of the header in `records`.
    var headerIndex: Int
    /// The file ended with a line terminator.
    var endsWithTerminator: Bool

    /// Opens CSV bytes (BOM-aware UTF-8 / UTF-16, else Windows-1252, like `CSVParser`).
    public init(data: Data, delimiter forced: Character? = nil) throws {
        let bytes = [UInt8](data.prefix(3))
        let text: String
        let enc: Encoding
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            enc = .utf8(bom: true)
            guard let s = String(data: data.dropFirst(3), encoding: .utf8) else { throw CSVError.undecodable }
            text = s
        } else if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) {
            enc = .utf16
            guard let s = String(data: data, encoding: .utf16) else { throw CSVError.undecodable }
            text = s.hasPrefix("\u{FEFF}") ? String(s.dropFirst()) : s
        } else if let s = String(data: data, encoding: .utf8) {
            enc = .utf8(bom: false)
            text = s
        } else if let s = String(data: data, encoding: .windowsCP1252) {
            enc = .windows1252
            text = s
        } else {
            throw CSVError.undecodable
        }
        try self.init(text: text, delimiter: forced, encoding: enc)
    }

    public init(text: String, delimiter forced: Character? = nil) throws {
        var text = text
        let bom = text.hasPrefix("\u{FEFF}")
        if bom { text.removeFirst() }
        try self.init(text: text, delimiter: forced, encoding: .utf8(bom: bom))
    }

    private init(text: String, delimiter forced: Character?, encoding: Encoding) throws {
        self.encoding = encoding
        let delimiter = forced ?? CSVParser.detectDelimiter(text)
        self.delimiter = delimiter
        // The same columns (renamed duplicates, trimmed names) as the parser that runs the rows.
        let table = try CSVParser.parse(text, delimiter: delimiter)
        columns = table.columns

        let raws = Self.splitRecords(text)
        lineTerminator = raws.lazy.compactMap(\.terminator).first ?? "\r\n"
        endsWithTerminator = raws.last?.terminator != nil
        var records: [Record] = []
        var header: Int?
        for raw in raws {
            let fields = (try? CSVParser.records(in: raw.body, delimiter: delimiter).first?.fields) ?? [raw.body]
            let blank = raw.body.isEmpty
            var record = Record(raw: raw.body + (raw.terminator ?? ""), fields: fields, isBlank: blank)
            if !blank && header != nil {
                // Rows are padded / truncated to the header like the parser does.
                if record.fields.count < columns.count {
                    record.fields += Array(repeating: "", count: columns.count - record.fields.count)
                } else if record.fields.count > columns.count {
                    record.fields = Array(record.fields.prefix(columns.count))
                }
            }
            if !blank && header == nil { header = records.count }
            records.append(record)
        }
        guard let header else { throw CSVError.empty }
        headerIndex = header
        self.records = records
    }

    /// Records with their terminators (quoted line breaks stay inside a record).
    static func splitRecords(_ text: String) -> [(body: String, terminator: String?)] {
        var out: [(String, String?)] = []
        var current = ""
        var inQuotes = false
        for ch in text {
            if ch == "\"" { inQuotes.toggle() }
            if !inQuotes, ch == "\n" || ch == "\r\n" || ch == "\r" {
                out.append((current, String(ch)))
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { out.append((current, nil)) }
        return out
    }

    private var rowRecordIndices: [Int] {
        records.indices.filter { $0 > headerIndex && !records[$0].isBlank }
    }

    /// The data rows (same width as `columns`).
    public var rows: [[String]] { rowRecordIndices.map { records[$0].fields } }

    public mutating func setValue(_ value: String, row: Int, column: Int) {
        let indices = rowRecordIndices
        guard indices.indices.contains(row), columns.indices.contains(column) else { return }
        let r = indices[row]
        guard records[r].fields[column] != value else { return }
        records[r].fields[column] = value
        records[r].raw = nil
    }

    /// Appends a row (missing values are empty); returns its index.
    @discardableResult
    public mutating func addRow(_ values: [String] = []) -> Int {
        var fields = Array(values.prefix(columns.count))
        fields += Array(repeating: "", count: columns.count - fields.count)
        // The last record of a file without a final line break gets one before the new row.
        if let last = records.indices.last, let raw = records[last].raw, !endsWithTerminator {
            records[last].raw = raw + lineTerminator
        }
        records.append(Record(raw: nil, fields: fields, isBlank: false))
        return rows.count - 1
    }

    public mutating func deleteRow(_ row: Int) {
        let indices = rowRecordIndices
        guard indices.indices.contains(row) else { return }
        let r = indices[row]
        let wasLast = r == records.count - 1
        records.remove(at: r)
        // Keep the file's final-line-break style when the last row goes.
        if wasLast, !endsWithTerminator, let last = records.indices.last, var raw = records[last].raw {
            if raw.hasSuffix(lineTerminator) { raw.removeLast(lineTerminator.count) }
            records[last].raw = raw
        }
    }

    /// The file's text: untouched records verbatim, changed and new rows written with the
    /// file's delimiter and line terminator.
    public var text: String {
        var out = ""
        for (i, record) in records.enumerated() {
            if let raw = record.raw {
                out += raw
            } else {
                out += Self.line(record.fields, delimiter: delimiter)
                if i < records.count - 1 || endsWithTerminator { out += lineTerminator }
            }
        }
        return out
    }

    /// The bytes to save, in the file's encoding (with its byte order mark).
    public func data() -> Data {
        switch encoding {
        case .utf8(let bom):
            return (bom ? Data([0xEF, 0xBB, 0xBF]) : Data()) + Data(text.utf8)
        case .utf16:
            return text.data(using: .utf16) ?? Data(text.utf8)
        case .windows1252:
            return text.data(using: .windowsCP1252, allowLossyConversion: true) ?? Data(text.utf8)
        }
    }

    static func line(_ fields: [String], delimiter: Character) -> String {
        fields.map { s in
            let needsQuotes = s.contains(delimiter) || s.contains("\"") || s.contains("\n") || s.contains("\r")
                || s.hasPrefix(" ") || s.hasSuffix(" ")
            return needsQuotes ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
        }.joined(separator: String(delimiter))
    }
}
