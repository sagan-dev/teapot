import Foundation

/// A cookie as stored in a `CookieJar` (RFC 6265 §5.3 storage model).
public struct Cookie: Hashable, Sendable, Codable, Identifiable {
    public var name: String
    public var value: String
    /// Lower-case, without a leading dot.
    public var domain: String
    /// `true` when the cookie had no `Domain` attribute: it is only sent to exactly `domain`.
    public var hostOnly: Bool
    public var path: String
    /// `nil` = session cookie (kept until the jar is cleared or the app quits, see `CookieJar`).
    public var expires: Date?
    public var secure: Bool
    public var httpOnly: Bool
    /// `Strict`, `Lax`, `None` or `nil`. Stored and shown; an HTTP client has no
    /// cross-site context, so it is not enforced.
    public var sameSite: String?
    public var creation: Date
    public var lastAccess: Date

    public init(name: String, value: String, domain: String, hostOnly: Bool = true, path: String = "/",
                expires: Date? = nil, secure: Bool = false, httpOnly: Bool = false, sameSite: String? = nil,
                creation: Date = Date(), lastAccess: Date? = nil) {
        self.name = name
        self.value = value
        self.domain = domain.lowercased()
        self.hostOnly = hostOnly
        self.path = path
        self.expires = expires
        self.secure = secure
        self.httpOnly = httpOnly
        self.sameSite = sameSite
        self.creation = creation
        self.lastAccess = lastAccess ?? creation
    }

    /// Identity in the jar: a new cookie with the same name, domain and path replaces the old one.
    public var id: String { "\(domain)\t\(path)\t\(name)" }

    public var isSession: Bool { expires == nil }

    public func isExpired(at now: Date) -> Bool {
        guard let expires else { return false }
        return expires <= now
    }

    /// `name=value` as sent in a `Cookie` header.
    public var pair: String { "\(name)=\(value)" }

    // MARK: Matching (RFC 6265 §5.1.3, §5.1.4, §5.4)

    /// Whether this cookie is sent with a request to `url`.
    public func matches(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let scheme = url.scheme?.lowercased() ?? "http"
        if secure, scheme != "https", scheme != "wss" { return false }
        if hostOnly {
            guard host == domain else { return false }
        } else {
            guard Self.domainMatches(host: host, domain: domain) else { return false }
        }
        return Self.pathMatches(requestPath: url.path.isEmpty ? "/" : url.path, cookiePath: path)
    }

    /// RFC 6265 §5.1.3.
    public static func domainMatches(host: String, domain: String) -> Bool {
        let host = host.lowercased(), domain = domain.lowercased()
        if host == domain { return true }
        guard host.hasSuffix("." + domain), !isIPAddress(host) else { return false }
        return true
    }

    /// RFC 6265 §5.1.4.
    public static func pathMatches(requestPath: String, cookiePath: String) -> Bool {
        if requestPath == cookiePath { return true }
        guard requestPath.hasPrefix(cookiePath) else { return false }
        if cookiePath.hasSuffix("/") { return true }
        return requestPath.dropFirst(cookiePath.count).first == "/"
    }

    /// RFC 6265 §5.1.4 default-path of a request URI.
    public static func defaultPath(for url: URL) -> String {
        let p = url.path
        guard p.hasPrefix("/"), let last = p.lastIndex(of: "/"), last != p.startIndex else { return "/" }
        return String(p[..<last])
    }

    static func isIPAddress(_ host: String) -> Bool {
        if host.contains(":") { return true } // IPv6
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
    }
}

/// One `Set-Cookie` header of a response, parsed (Cookies tab, `response.cookies()`).
public struct SetCookieEntry: Hashable, Sendable, Identifiable {
    public var id: Int
    /// The header value as received.
    public var raw: String
    /// `nil` when the header was ignored (see `rejection`).
    public var cookie: Cookie?
    /// `Max-Age` as sent (seconds), for display.
    public var maxAge: Int?
    /// Why the cookie was not stored, e.g. "Domain does not match the request host".
    public var rejection: String?
    /// The URL that sent it (redirect hops included).
    public var url: URL?
    /// `true` when it deletes a cookie (expiry in the past / `Max-Age=0`).
    public var isDeletion: Bool { cookie.map { $0.expires.map { $0 <= Date() } ?? false } ?? false }
}

/// RFC 6265 §5.2 `Set-Cookie` parsing and §5.3 storage rules (without a public suffix list:
/// a `Domain` attribute without a dot is treated as a public suffix and rejected).
public enum SetCookieParser {
    public struct Result: Sendable {
        public var cookie: Cookie?
        public var maxAge: Int?
        public var rejection: String?
    }

    public static func parse(_ header: String, url: URL, now: Date = Date()) -> Result {
        var parts = header.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        let nameValue = parts.isEmpty ? "" : parts.removeFirst()
        guard let eq = nameValue.firstIndex(of: "=") else {
            return Result(rejection: "Missing '=' in name=value")
        }
        let name = nameValue[..<eq].trimmingCharacters(in: .whitespaces)
        var value = nameValue[nameValue.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") { value = String(value.dropFirst().dropLast()) }
        guard !name.isEmpty else { return Result(rejection: "Empty cookie name") }
        guard let host = url.host?.lowercased() else { return Result(rejection: "Request URL has no host") }

        var expires: Date?
        var maxAge: Int?
        var domainAttr: String?
        var path: String?
        var secure = false, httpOnly = false
        var sameSite: String?
        for attr in parts {
            let kv = attr.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = kv[0].trimmingCharacters(in: .whitespaces).lowercased()
            let val = kv.count > 1 ? kv[1].trimmingCharacters(in: .whitespaces) : ""
            switch key {
            case "expires":
                if let d = CookieDate.parse(val) { expires = d }
            case "max-age":
                // §5.2.2: first char must be a digit or '-', rest digits.
                guard let first = val.first, first == "-" || first.isNumber, val.dropFirst().allSatisfy(\.isNumber) else { continue }
                maxAge = Int(val) ?? (val.hasPrefix("-") ? Int.min : Int.max)
            case "domain":
                var d = val
                if d.hasPrefix(".") { d.removeFirst() }
                if !d.isEmpty { domainAttr = d.lowercased() }
            case "path":
                path = val.hasPrefix("/") ? val : nil
            case "secure": secure = true
            case "httponly": httpOnly = true
            case "samesite":
                switch val.lowercased() {
                case "strict": sameSite = "Strict"
                case "lax": sameSite = "Lax"
                case "none": sameSite = "None"
                default: sameSite = nil
                }
            default: break
            }
        }

        // Max-Age wins over Expires (§5.3 step 3).
        var expiry: Date?
        if let maxAge {
            expiry = maxAge <= 0 ? Date.distantPast : now.addingTimeInterval(TimeInterval(min(maxAge, 400 * 86_400 * 100)))
        } else if let expires {
            expiry = expires
        }

        var domain = host
        var hostOnly = true
        if let d = domainAttr {
            if !d.contains("."), d != host {
                return Result(maxAge: maxAge, rejection: "Domain \"\(d)\" is a public suffix")
            }
            guard Cookie.domainMatches(host: host, domain: d) else {
                return Result(maxAge: maxAge, rejection: "Domain \"\(d)\" does not match the request host \(host)")
            }
            domain = d
            hostOnly = false
        }
        let cookie = Cookie(name: name, value: value, domain: domain, hostOnly: hostOnly,
                            path: path ?? Cookie.defaultPath(for: url), expires: expiry,
                            secure: secure, httpOnly: httpOnly, sameSite: sameSite, creation: now)
        return Result(cookie: cookie, maxAge: maxAge)
    }

    /// Several `Set-Cookie` headers folded into one value with commas (as `HTTPURLResponse`
    /// reports them) → the individual headers. Commas inside `Expires` dates are kept.
    public static func split(_ combined: String) -> [String] {
        var out: [String] = []
        var current = ""
        let chars = Array(combined)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "," {
                // A new cookie starts if the rest looks like `token=` before any ';' or ','.
                var j = i + 1
                while j < chars.count, chars[j] == " " { j += 1 }
                var k = j
                while k < chars.count, !"=;,".contains(chars[k]), chars[k] != " " { k += 1 }
                if k > j, k < chars.count, chars[k] == "=" {
                    out.append(current.trimmingCharacters(in: .whitespaces))
                    current = ""
                    i += 1
                    continue
                }
            }
            current.append(c)
            i += 1
        }
        let last = current.trimmingCharacters(in: .whitespaces)
        if !last.isEmpty { out.append(last) }
        return out.filter { !$0.isEmpty }
    }

    /// All `Set-Cookie` values of a response's headers.
    public static func headerValues(_ headers: [HTTPHeader]) -> [String] {
        headers.filter { $0.name.caseInsensitiveCompare("Set-Cookie") == .orderedSame }.flatMap { split($0.value) }
    }

    /// Parsed `Set-Cookie` headers for the Cookies tab / scripts.
    public static func entries(_ headers: [HTTPHeader], url: URL, now: Date = Date(), startID: Int = 0) -> [SetCookieEntry] {
        headerValues(headers).enumerated().map { i, raw in
            let r = parse(raw, url: url, now: now)
            return SetCookieEntry(id: startID + i, raw: raw, cookie: r.cookie, maxAge: r.maxAge, rejection: r.rejection, url: url)
        }
    }
}

/// RFC 6265 §5.1.1 cookie-date parsing (lenient: any order of tokens).
public enum CookieDate {
    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    public static func parse(_ text: String) -> Date? {
        let delimiters = CharacterSet(charactersIn: "\t !\"#$%&'()*+,-./;<=>?@[\\]^_`{|}~")
        let tokens = text.components(separatedBy: delimiters).filter { !$0.isEmpty }
        var time: (Int, Int, Int)?
        var day: Int?, month: Int?, year: Int?
        for token in tokens {
            if time == nil, token.contains(":") {
                let hms = token.split(separator: ":").map { Int($0.prefix(while: \.isNumber)) }
                if hms.count == 3, let h = hms[0], let m = hms[1], let s = hms[2] { time = (h, m, s); continue }
            }
            let digits = token.prefix(while: \.isNumber)
            if day == nil, (1...2).contains(digits.count), let d = Int(digits) {
                day = d
                continue
            }
            if month == nil, token.count >= 3, let m = months.firstIndex(of: token.prefix(3).lowercased()) {
                month = m + 1
                continue
            }
            if year == nil, (2...4).contains(digits.count), let y = Int(digits) {
                year = y
                continue
            }
        }
        guard var y = year, let mo = month, let d = day, let t = time else { return nil }
        if (70...99).contains(y) { y += 1900 } else if (0...69).contains(y) { y += 2000 }
        guard y >= 1601, t.0 <= 23, t.1 <= 59, t.2 <= 59 else { return nil }
        var comps = DateComponents()
        comps.year = y; comps.month = mo; comps.day = d
        comps.hour = t.0; comps.minute = t.1; comps.second = t.2
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal.date(from: comps)
    }

    /// `Wed, 21 Oct 2026 07:28:00 GMT`.
    public static func format(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f.string(from: date)
    }
}
