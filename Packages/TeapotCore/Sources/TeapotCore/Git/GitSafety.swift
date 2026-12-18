import Foundation

/// Files and contents that must not end up in a commit.
public enum GitSafety {
    public struct SensitiveFile: Sendable, Hashable {
        public var path: String
        public var reason: String
        /// The `.gitignore` line that keeps the file out.
        public var ignorePattern: String
    }

    /// Why `path` (relative to the repository) looks like a secret, or `nil`.
    public static func sensitivity(of path: String) -> SensitiveFile? {
        let name = (path.split(separator: "/").last.map(String.init) ?? path)
        let lower = name.lowercased()
        let ext = (lower as NSString).pathExtension

        if lower == "http-client.private.env.json" || lower.hasSuffix(".private.env.json") {
            return SensitiveFile(path: path, reason: "Private environment file (secrets)", ignorePattern: name)
        }
        let components = path.split(separator: "/").map(String.init)
        if let i = components.firstIndex(of: ".teapot"), components.count > i + 2, components[i + 1] == "runs" {
            return SensitiveFile(path: path, reason: "Scenario run history (response excerpts)", ignorePattern: RunLog.directoryPath + "/")
        }
        if components.count >= 2, components[components.count - 2] == CollectionsConfig.directoryName, name == ScratchFile.fileName {
            return SensitiveFile(path: path, reason: "Scratch requests (personal, may hold tokens)", ignorePattern: ScratchFile.relativePath)
        }
        if lower == "http-client.cookies" {
            return SensitiveFile(path: path, reason: "Cookie jar (session cookies)", ignorePattern: name)
        }
        if lower == ".env" || (lower.hasPrefix(".env.") && !["example", "sample", "template", "dist"].contains(ext)) {
            return SensitiveFile(path: path, reason: "Environment file (.env)", ignorePattern: name)
        }
        if ["p12", "pfx", "pem", "key", "jks", "keystore", "p8"].contains(ext) {
            return SensitiveFile(path: path, reason: "Private key or certificate bundle", ignorePattern: name)
        }
        if ["id_rsa", "id_ecdsa", "id_ed25519", "id_dsa"].contains(lower) {
            return SensitiveFile(path: path, reason: "SSH private key", ignorePattern: name)
        }
        return nil
    }

    /// Kind of a changed file for the commit list: request files first.
    public enum FileKind: Int, Sendable, Comparable {
        case request, environment, teapot, data, other
        public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    public static func kind(of path: String) -> FileKind {
        let lower = path.lowercased()
        let name = lower.split(separator: "/").last.map(String.init) ?? lower
        if lower.hasSuffix(".http") || lower.hasSuffix(".rest") { return .request }
        if name.hasSuffix("env.json") || name == "http-client.cookies" { return .environment }
        if lower.hasPrefix(".teapot/") || lower.contains("/.teapot/") || name.hasSuffix(".graphql") || name.hasSuffix(".graphqls")
            || name.hasSuffix(".js") || name.contains("openapi") { return .teapot }
        if name.hasSuffix(".csv") || name.hasSuffix(".tsv") || name.hasSuffix(".json") { return .data }
        return .other
    }

    // MARK: Contents

    public struct Finding: Sendable, Hashable {
        public var path: String
        public var kind: String
        /// The matched text, masked (`eyJh…`).
        public var preview: String
    }

    private static let patterns: [(String, String)] = [
        ("Private key", #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#),
        ("JSON Web Token", #"eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#),
        ("AWS access key", #"\b(AKIA|ASIA)[0-9A-Z]{16}\b"#),
        ("GitHub token", #"\b(ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{36}\b|\bgithub_pat_[A-Za-z0-9_]{40,}\b"#),
        ("Slack token", #"\bxox[abprs]-[A-Za-z0-9-]{10,}\b"#),
        ("Stripe live key", #"\b[sr]k_live_[A-Za-z0-9]{16,}\b"#),
        ("Google API key", #"\bAIza[0-9A-Za-z_-]{35}\b"#),
    ]

    /// Secrets that look real in added lines (heuristics; a warning, not a block).
    public static func findings(in text: String, path: String) -> [Finding] {
        var out: [Finding] = []
        let ns = text as NSString
        for (kind, pattern) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).prefix(3) {
                let found = ns.substring(with: match.range)
                out.append(Finding(path: path, kind: kind, preview: String(found.prefix(6)) + "…"))
            }
        }
        return out
    }
}

/// `.gitignore` editing.
public enum GitIgnore {
    public static let header = "# Secrets — never commit (added by 418 Teapot)"

    /// Whether a line of `text` ignores a file called `fileName` (in any folder): the name itself,
    /// `/name`, `**/name` or a `*` pattern matching it. A later `!` line re-including it wins.
    public static func covers(fileName: String, in text: String) -> Bool {
        var ignored = false
        for raw in text.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let negated = line.hasPrefix("!")
            if negated { line.removeFirst() }
            for prefix in ["**/", "/"] where line.hasPrefix(prefix) { line.removeFirst(prefix.count) }
            guard !line.contains("/") else { continue }
            if line == fileName || fnmatch(line, fileName, 0) == 0 { ignored = !negated }
        }
        return ignored
    }

    /// The text with every pattern not already present appended (under a header comment).
    public static func appending(_ patterns: [String], to existing: String) -> String {
        let present = Set(existing.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) })
        var seen = Set<String>()
        let missing = patterns.filter { !present.contains($0) && !present.contains("/" + $0) && seen.insert($0).inserted }
        guard !missing.isEmpty else { return existing }
        var text = existing
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        if !text.isEmpty { text += "\n" }
        if !present.contains(header) { text += header + "\n" }
        text += missing.joined(separator: "\n") + "\n"
        return text
    }
}
