import Foundation

/// Scenario run history kept in the opened folder, one small JSON file per run:
///
///     .teapot/runs/<file-stem>/<yyyyMMdd'T'HHmmss.SSS'Z'>-<environment>.json
///
/// `<file-stem>` is the `.http` file's path relative to the folder without its extension, with
/// `/` written as `--` (`api/shop.http` → `api--shop`); `<environment>` is the environment name
/// (`no-env` without one), both reduced to `[A-Za-z0-9._-]`. Each file is a `ScenarioRunRecord`
/// (format version 1, ISO-8601 dates, sorted keys). The newest `limit` runs per file are kept.
///
/// The folder may live in iCloud Drive, so another device (Teapot on iPhone) can read the latest
/// runs that the Mac's scheduler wrote. Response excerpts are masked (`RunLogMasking`); the
/// directory is still flagged by `GitSafety` so it is never committed.
public struct RunLog: Sendable {
    public static let directoryPath = ".teapot/runs"
    public static let defaultLimit = 200

    public let folder: URL
    public var limit: Int

    public init(folder: URL, limit: Int = RunLog.defaultLimit) {
        self.folder = folder
        self.limit = max(1, limit)
    }

    public var directory: URL { folder.appendingPathComponent(Self.directoryPath, isDirectory: true) }

    // MARK: Names

    /// `api/shop.http` → `api--shop`.
    public static func stem(for file: String) -> String {
        var path = file
        if path.hasPrefix("./") { path.removeFirst(2) }
        let ext = (path as NSString).pathExtension
        if !ext.isEmpty { path = String(path.dropLast(ext.count + 1)) }
        let joined = path.split(separator: "/").map(String.init).joined(separator: "--")
        return sanitize(joined.isEmpty ? "file" : joined)
    }

    public static func sanitize(_ s: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let mapped = String(s.map { allowed.contains($0) ? $0 : "_" })
        let trimmed = mapped.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return trimmed.isEmpty ? "_" : String(trimmed.prefix(80))
    }

    static let timestampFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss.SSS'Z'"
        return f
    }()

    /// `20261217T064500.123Z-shop.json`
    public static func fileName(for record: ScenarioRunRecord) -> String {
        "\(timestampFormat.string(from: record.startedAt))-\(sanitize(record.environment ?? "no-env")).json"
    }

    public func directory(forFile file: String) -> URL {
        directory.appendingPathComponent(Self.stem(for: file), isDirectory: true)
    }

    // MARK: Writing

    /// Writes the run and drops the oldest runs of the same file beyond `limit`.
    @discardableResult
    public func write(_ record: ScenarioRunRecord) throws -> URL {
        let dir = directory(forFile: record.file)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var url = dir.appendingPathComponent(Self.fileName(for: record))
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent(Self.fileName(for: record).replacingOccurrences(of: ".json", with: "-\(n).json"))
            n += 1
        }
        try JSONCoding.encoder.encode(record).write(to: url, options: .atomic)
        try rotate(dir)
        return url
    }

    func rotate(_ dir: URL) throws {
        let files = Self.runFiles(in: dir)
        guard files.count > limit else { return }
        for url in files.dropFirst(limit) { try? FileManager.default.removeItem(at: url) }
    }

    /// Run files of one directory, newest first (the names sort by time).
    static func runFiles(in dir: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
            .sorted(by: >)
            .map { dir.appendingPathComponent($0) }
    }

    // MARK: Reading

    /// Runs of one `.http` file, newest first.
    public func records(forFile file: String, limit: Int? = nil) -> [ScenarioRunRecord] {
        Self.decode(Self.runFiles(in: directory(forFile: file)).prefix(limit ?? Int.max))
    }

    /// Stems (one per file) that have runs.
    public func fileStems() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    /// The newest runs across every file, newest first.
    public func latest(limit: Int = 20) -> [ScenarioRunRecord] {
        let all = fileStems().flatMap { Self.runFiles(in: directory.appendingPathComponent($0, isDirectory: true)).prefix(limit) }
        let newest = all.sorted { $0.lastPathComponent > $1.lastPathComponent }.prefix(limit)
        return Self.decode(newest)
    }

    public func removeAll(forFile file: String) throws {
        let dir = directory(forFile: file)
        if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
    }

    static func decode<S: Sequence>(_ urls: S) -> [ScenarioRunRecord] where S.Element == URL {
        urls.compactMap { url in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONCoding.decoder.decode(ScenarioRunRecord.self, from: data)
        }
        .sorted { $0.startedAt > $1.startedAt }
    }
}

/// Masks response excerpts before they are written to a run file (which may sync to other devices):
/// the run's known secrets (`Redactor`: Keychain / private env values, OAuth tokens), JSON
/// values of secret-looking keys (`token`, `password`, `secret`, …), JWTs and `Bearer` / cookie values.
public enum RunLogMasking {
    public static let excerptLength = 300

    public static func excerpt(_ data: Data?, redactor: Redactor, length: Int = excerptLength) -> String? {
        guard let data, !data.isEmpty else { return nil }
        let text = String(decoding: data.prefix(16_384), as: UTF8.self)
        let masked = mask(text, redactor: redactor)
        let trimmed = masked.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > length ? String(trimmed.prefix(length)) + "…" : trimmed
    }

    public static func mask(_ text: String, redactor: Redactor) -> String {
        var out = redactor.redact(text)
        out = maskJSONSecrets(out)
        out = maskHTMLSecrets(out)
        out = replace(#"eyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]*"#, in: out, with: Redactor.mask)
        out = replace(#"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}"#, in: out, with: "$1 " + Redactor.mask)
        out = replace(#"(?i)((?:set-)?cookie:\s*[^=;\s]+=)[^;\s]+"#, in: out, with: "$1" + Redactor.mask)
        return out
    }

    /// `"accessToken": "abc…"` → `"accessToken": "••••••"` (string and number values).
    static func maskJSONSecrets(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #""([^"\\]{1,64})"\s*:\s*("(?:[^"\\]|\\.)*"|-?\d[\d.eE+-]*)"#) else { return text }
        let ns = text as NSString
        var out = ""
        var last = 0
        for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let key = ns.substring(with: m.range(at: 1))
            guard CorrelationEngine.isSecretKey(key) else { continue }
            let valueRange = m.range(at: 2)
            out += ns.substring(with: NSRange(location: last, length: valueRange.location - last))
            out += "\"\(Redactor.mask)\""
            last = valueRange.location + valueRange.length
        }
        out += ns.substring(from: last)
        return out
    }

    /// `<meta name="csrf-token" content="…">`, `<input type="hidden" name="api_token" value="…">`.
    static func maskHTMLSecrets(_ text: String) -> String {
        guard text.contains("<"), let tagRegex = try? NSRegularExpression(pattern: #"<(?:meta|input)\b[^>]*>"#, options: .caseInsensitive),
              let nameRegex = try? NSRegularExpression(pattern: #"\bname\s*=\s*["']([^"']*)["']"#, options: .caseInsensitive),
              let valueRegex = try? NSRegularExpression(pattern: #"(\b(?:content|value)\s*=\s*["'])[^"']*(["'])"#, options: .caseInsensitive)
        else { return text }
        let ns = text as NSString
        var out = ""
        var last = 0
        for m in tagRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let tag = ns.substring(with: m.range)
            let tagNS = tag as NSString
            guard let n = nameRegex.firstMatch(in: tag, range: NSRange(location: 0, length: tagNS.length)) else { continue }
            let name = tagNS.substring(with: n.range(at: 1)).lowercased()
            guard CorrelationEngine.isSecretKey(name) || ["csrf", "xsrf", "nonce"].contains(where: name.contains) else { continue }
            let masked = valueRegex.stringByReplacingMatches(in: tag, range: NSRange(location: 0, length: tagNS.length),
                                                             withTemplate: "$1" + Redactor.mask + "$2")
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last)) + masked
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    static func replace(_ pattern: String, in text: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        return regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: template)
    }
}
