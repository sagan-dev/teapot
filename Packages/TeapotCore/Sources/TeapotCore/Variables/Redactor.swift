import Foundation

/// Masks secrets before anything is shown in History / Console or exported (cURL).
///
/// - Values of credential headers (`Authorization`, `Proxy-Authorization`, `Cookie`,
///   `X-API-Key`, …) are masked, keeping the scheme (`Bearer ••••••`).
/// - Every known secret value (Keychain variables, private env values, OAuth tokens) is
///   replaced wherever it appears (URL, headers, body, log lines).
public struct Redactor: Sendable, Hashable {
    public static let mask = "••••••"
    public static let sensitiveHeaders: Set<String> = [
        "authorization", "proxy-authorization", "cookie", "set-cookie",
        "x-api-key", "api-key", "x-auth-token", "x-access-token",
    ]

    /// Longest first, so a secret containing another one is masked whole.
    public private(set) var secrets: [String]

    /// Values shorter than this are not masked (they would mangle ordinary text).
    public static let minimumLength = 4

    public init(secrets: [String] = []) {
        self.secrets = []
        add(secrets)
    }

    public mutating func add(_ values: [String]) {
        var set = Set(secrets)
        for v in values where v.count >= Self.minimumLength { set.insert(v) }
        secrets = set.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
    }

    public func redact(_ text: String) -> String {
        var out = text
        for s in secrets where out.contains(s) {
            out = out.replacingOccurrences(of: s, with: Self.mask)
        }
        return out
    }

    public func redactHeader(name: String, value: String) -> String {
        guard Self.sensitiveHeaders.contains(name.lowercased()) else { return redact(value) }
        let parts = value.split(separator: " ", maxSplits: 1)
        if parts.count == 2, ["bearer", "basic", "digest", "token", "dpop", "negotiate", "oauth", "aws4-hmac-sha256"].contains(parts[0].lowercased()) {
            return "\(parts[0]) \(Self.mask)"
        }
        return Self.mask
    }

    public func redact(_ request: PreparedRequest) -> PreparedRequest {
        var r = request
        if r.digest != nil { r.digest?.password = Self.mask }
        r.headers = request.headers.map { HTTPHeader(name: $0.name, value: redactHeader(name: $0.name, value: $0.value), line: $0.line) }
        if let body = request.body, let text = String(data: body, encoding: .utf8) {
            let masked = redact(text)
            if masked != text { r.body = Data(masked.utf8) }
        }
        return r
    }

    public func redact(_ line: ConsoleLine) -> ConsoleLine {
        var l = line
        l.text = redact(line.text)
        return l
    }
}

extension PreparedRequest {
    /// `curl` command with credentials masked unless `includeSecrets` is set.
    public func curlCommand(redactor: Redactor, includeSecrets: Bool = false) -> String {
        // Header values are masked structurally, everything else (URL, body) textually.
        includeSecrets ? curlCommand : redactor.redact(redactor.redact(self).curlCommand)
    }
}
