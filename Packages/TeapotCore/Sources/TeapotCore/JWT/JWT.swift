import Foundation

/// A decoded compact JWS (`header.payload.signature`). Encrypted tokens (JWE, five parts)
/// are recognised but cannot be decoded.
public struct JWT: Hashable, Sendable {
    public var raw: String
    public var header: OrderedJSON
    public var payload: OrderedJSON
    public var signature: Data
    /// `base64url(header) + "." + base64url(payload)` — what the signature covers.
    public var signingInput: Data

    public enum DecodeError: Error, Equatable, CustomStringConvertible {
        case notAJWT
        case encrypted
        case invalidBase64(String)
        case invalidJSON(String)

        public var description: String {
            switch self {
            case .notAJWT: "Not a JWT (expected header.payload.signature)"
            case .encrypted: "Encrypted token (JWE) — cannot be decoded"
            case .invalidBase64(let part): "The \(part) is not valid base64url"
            case .invalidJSON(let part): "The \(part) is not valid JSON"
            }
        }
    }

    public init(_ token: String) throws {
        var t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.lowercased().hasPrefix("bearer ") { t = String(t.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
        let parts = t.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if parts.count == 5 { throw DecodeError.encrypted }
        guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty else { throw DecodeError.notAJWT }
        guard let h = Base64URL.decode(parts[0]) else { throw DecodeError.invalidBase64("header") }
        guard let header = try? OrderedJSON.parse(h), header.objectPairs != nil else { throw DecodeError.invalidJSON("header") }
        if header["enc"] != nil { throw DecodeError.encrypted }
        guard let p = Base64URL.decode(parts[1]) else { throw DecodeError.invalidBase64("payload") }
        guard let payload = try? OrderedJSON.parse(p), payload.objectPairs != nil else { throw DecodeError.invalidJSON("payload") }
        guard let sig = parts[2].isEmpty ? Data() : Base64URL.decode(parts[2]) else { throw DecodeError.invalidBase64("signature") }
        raw = t
        self.header = header
        self.payload = payload
        signature = sig
        signingInput = Data("\(parts[0]).\(parts[1])".utf8)
    }

    public var algorithm: String? { header["alg"]?.stringValue }
    public var keyID: String? { header["kid"]?.stringValue }
    public var type: String? { header["typ"]?.stringValue }
    public var issuer: String? { payload["iss"]?.stringValue }

    public func date(_ claim: String) -> Date? {
        guard let v = payload[claim], case .number(let n) = v, let d = Double(n) else { return nil }
        return Date(timeIntervalSince1970: d)
    }

    public var expiresAt: Date? { date("exp") }
    public var issuedAt: Date? { date("iat") }
    public var notBefore: Date? { date("nbf") }

    public enum TimeValidity: Hashable, Sendable {
        case valid
        case expired(Date)
        case notYetValid(Date)
        case noExpiry
    }

    /// `exp` / `nbf` check with clock skew tolerance.
    public func timeValidity(now: Date = Date(), skew: TimeInterval = 30) -> TimeValidity {
        if let nbf = notBefore, now.addingTimeInterval(skew) < nbf { return .notYetValid(nbf) }
        if let exp = expiresAt {
            return now.addingTimeInterval(-skew) >= exp ? .expired(exp) : .valid
        }
        return .noExpiry
    }

    /// `header` / `payload` as indented JSON.
    public var headerText: String { header.formatted() }
    public var payloadText: String { payload.formatted() }

    /// A compact JWS (or JWE) as a whole value, e.g. a token in a response or a header.
    public static func looksLikeJWT(_ value: String) -> Bool {
        guard value.hasPrefix("eyJ"), !value.contains(where: \.isWhitespace) else { return false }
        switch Result(catching: { try JWT(value) }) {
        case .success: return true
        case .failure(let e as DecodeError): return e == .encrypted
        default: return false
        }
    }

    /// Strings that look like a JWS (`eyJ….eyJ….sig`) or JWE (five parts starting with `eyJ`).
    public static func candidates(in text: String) -> [String] {
        let pattern = #"eyJ[A-Za-z0-9_-]{6,}\.(?:eyJ[A-Za-z0-9_-]*\.[A-Za-z0-9_-]*|[A-Za-z0-9_-]*\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        var seen = Set<String>()
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            let s = ns.substring(with: m.range)
            guard seen.insert(s).inserted else { return nil }
            switch Result(catching: { try JWT(s) }) {
            case .success: return s
            case .failure(let e as DecodeError) where e == .encrypted: return s
            default: return nil
            }
        }
    }

    /// Relative time like "in 12 min", "3 h ago".
    public static func relative(_ date: Date, now: Date = Date()) -> String {
        let d = date.timeIntervalSince(now)
        let a = abs(d)
        let text: String
        switch a {
        case ..<60: text = "\(Int(a)) s"
        case ..<3600: text = "\(Int(a / 60)) min"
        case ..<86400: text = String(format: "%.0f h", (a / 3600).rounded(.down)) + (Int(a) % 3600 >= 60 ? " \(Int(a.truncatingRemainder(dividingBy: 3600) / 60)) min" : "")
        default: text = "\(Int(a / 86400)) d"
        }
        return d >= 0 ? "in \(text)" : "\(text) ago"
    }
}
