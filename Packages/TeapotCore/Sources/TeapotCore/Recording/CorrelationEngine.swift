import Foundation

/// A step in a JSON document (`cart.items[0].id`).
public enum JSONPathComponent: Hashable, Sendable {
    case key(String)
    case index(Int)
}

extension Array where Element == JSONPathComponent {
    /// `cart.items[0].id` (keys that are not identifiers as `["key"]`).
    public var pathText: String {
        var out = ""
        for c in self {
            switch c {
            case .key(let k):
                if JSAccess.isIdentifier(k) { out += out.isEmpty ? k : "." + k } else { out += "[\(OrderedJSON.quote(k))]" }
            case .index(let i): out += "[\(i)]"
            }
        }
        return out
    }

    /// JavaScript accessors appended to a base expression (`.cart.items[0]["x-y"]`).
    var jsAccessors: String {
        map { c in
            switch c {
            case .key(let k): JSAccess.isIdentifier(k) ? "." + k : "[\(OrderedJSON.quote(k))]"
            case .index(let i): "[\(i)]"
            }
        }.joined()
    }

    var lastKey: String? {
        for c in reversed() { if case .key(let k) = c { return k } }
        return nil
    }

    /// The key above the last key (skipping array indices).
    var parentKey: String? {
        var seenLast = false
        for c in reversed() {
            guard case .key(let k) = c else { continue }
            if seenLast { return k }
            seenLast = true
        }
        return nil
    }
}

enum JSAccess {
    static let reserved: Set<String> = ["default", "class", "new", "delete", "function", "return", "var", "let", "const", "in", "do", "if", "for"]
    static func isIdentifier(_ s: String) -> Bool {
        guard let f = s.unicodeScalars.first, CharacterSet.letters.contains(f) || f == "_" || f == "$" else { return false }
        return s.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "$") }
            && !reserved.contains(s)
    }
}

/// Where a value sits in a recorded request.
public enum RequestValueLocation: Hashable, Sendable {
    /// 0-based index into the URL path segments.
    case pathSegment(Int)
    case query(name: String, occurrence: Int)
    /// A whole header value (lowercased header name).
    case header(String)
    /// `Authorization: <scheme> <value>` (Bearer, Token, …).
    case authorization(scheme: String)
    /// `Authorization: Basic …`: 0 = user, 1 = password.
    case basicAuth(part: Int)
    case jsonBody([JSONPathComponent])
    case formField(name: String, occurrence: Int)
    case multipartField(name: String, occurrence: Int)

    public var label: String {
        switch self {
        case .pathSegment: "URL path"
        case .query(let name, _): "query \(name)"
        case .header(let name): "header \(RecordingHeaders.displayName(name))"
        case .authorization(let scheme): "Authorization \(scheme)"
        case .basicAuth(let part): part == 0 ? "Basic auth user" : "Basic auth password"
        case .jsonBody(let path): "body \(path.pathText)"
        case .formField(let name, _): "form field \(name)"
        case .multipartField(let name, _): "multipart field \(name)"
        }
    }
}

/// Where a value comes from in a recorded response.
public enum ResponseValueSource: Hashable, Sendable {
    case jsonBody([JSONPathComponent])
    case header(String)
    /// A path segment of a URL header (`Location`), found after the `anchor` segment.
    case urlPathSegment(header: String, anchor: String?)
    case urlQuery(header: String, name: String)
    case htmlHiddenInput(String)
    case htmlMeta(String)

    public var label: String {
        switch self {
        case .jsonBody(let path): "response.body." + path.pathText
        case .header(let name): "header \(name)"
        case .urlPathSegment(let header, let anchor): "\(header) URL" + (anchor.map { " after /\($0)/" } ?? "")
        case .urlQuery(let header, let name): "\(header) URL ?\(name)="
        case .htmlHiddenInput(let name): "<input type=hidden name=\(name)>"
        case .htmlMeta(let name): "<meta name=\(name)>"
        }
    }
}

/// A request value that was found in a response, its producer and its uses.
public struct Correlation: Identifiable, Hashable, Sendable {
    public struct Use: Hashable, Sendable {
        /// 0-based step (index into the analysed exchanges).
        public var step: Int
        public var location: RequestValueLocation
    }

    public enum Kind: String, Sendable, Hashable {
        case jwt = "JWT"
        case uuid = "UUID"
        case token = "opaque token"
        case numericID = "numeric id"
        case identifier
        case timestamp
    }

    public var id: String
    public var name: String
    public var value: String
    public var kind: Kind
    /// Step whose response produces the value.
    public var producerStep: Int
    public var source: ResponseValueSource
    public var uses: [Use]
    /// Accepted unless the user rejects it (timestamps start rejected).
    public var acceptedByDefault: Bool

    /// `ey…Jx` style preview with the middle masked.
    public var maskedValue: String { ValueMasking.mask(value) }
}

/// A value only ever sent (credentials, ids typed by the user, constants) that becomes an
/// environment variable.
public struct ConstantVariable: Identifiable, Hashable, Sendable {
    public var name: String
    public var value: String
    /// Goes to `http-client.private.env.json` (or the Keychain), never into the `.http` file.
    public var isSecret: Bool
    public var uses: [Correlation.Use]
    public var reason: String
    public var id: String { name }
    public var maskedValue: String { isSecret ? Redactor.mask : ValueMasking.mask(value) }
}

public struct CorrelationAnalysis: Hashable, Sendable {
    public var correlations: [Correlation] = []
    public var constants: [ConstantVariable] = []
    public init(correlations: [Correlation] = [], constants: [ConstantVariable] = []) {
        self.correlations = correlations
        self.constants = constants
    }
}

enum ValueMasking {
    static func mask(_ v: String) -> String {
        let chars = Array(v)
        if chars.count <= 6 { return String(repeating: "•", count: chars.count) }
        let keep = chars.count >= 16 ? 4 : 2
        return String(chars.prefix(keep)) + "…" + String(chars.suffix(keep)) + " (\(chars.count))"
    }
}

/// Header rules shared by the correlation engine and the scenario writer.
public enum RecordingHeaders {
    /// Hop-by-hop, HTTP/2 pseudo headers and browser noise; `Cookie` is left to the cookie jar.
    static let dropped: Set<String> = [
        ":authority", ":method", ":path", ":scheme", "host", "connection", "keep-alive", "proxy-connection", "te", "trailer",
        "transfer-encoding", "upgrade", "content-length", "cookie", "accept-encoding", "accept-language", "dnt", "priority",
        "upgrade-insecure-requests", "pragma", "cache-control", "if-none-match", "if-modified-since", "referer", "purpose",
        "sec-purpose", "x-client-data", "sec-gpc", "save-data",
    ]

    public static func isDropped(_ name: String, keepUserAgent: Bool = false) -> Bool {
        let n = name.lowercased()
        if n.hasPrefix("sec-ch-") || n.hasPrefix("sec-fetch-") || n.hasPrefix(":") { return true }
        if n == "user-agent" { return !keepUserAgent }
        return dropped.contains(n)
    }

    /// Headers whose values are never correlated or turned into variables.
    static let notValues: Set<String> = ["content-type", "accept", "origin", "user-agent", "x-requested-with"]

    /// Response headers that never carry values a later request sends.
    static let responseNoise: Set<String> = [
        "set-cookie", "date", "content-length", "content-type", "content-encoding", "transfer-encoding", "connection", "keep-alive",
        "server", "cache-control", "expires", "pragma", "last-modified", "vary", "age", "via", "accept-ranges", "alt-svc",
        "strict-transport-security", "x-content-type-options", "x-frame-options", "x-xss-protection", "content-security-policy",
        "content-security-policy-report-only", "referrer-policy", "permissions-policy", "report-to", "nel", "server-timing",
        "timing-allow-origin", "x-powered-by", "priority",
    ]
    static let urlHeaders: Set<String> = ["location", "content-location"]

    static let secretHeaders: Set<String> = [
        "authorization", "proxy-authorization", "x-api-key", "api-key", "apikey", "x-auth-token", "x-access-token", "x-apikey",
    ]

    static func displayName(_ lower: String) -> String {
        if lower == "x-csrf-token" { return "X-CSRF-Token" }
        return lower.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: "-")
    }
}

/// Finds values that an earlier response produced and a later request sends (tokens, ids,
/// CSRF values), and values only ever sent (credentials, constants).
public enum CorrelationEngine {
    // MARK: Request values

    public struct RequestSlot: Hashable, Sendable {
        public var location: RequestValueLocation
        public var value: String
        /// Field / parameter / header name (for names and secret detection).
        public var key: String?
    }

    public static func requestSlots(_ e: RecordedExchange) -> [RequestSlot] {
        var slots: [RequestSlot] = []
        let components = URLComponents(string: e.url)
        // Path segments.
        let segments = pathSegments(of: e.url)
        for (i, s) in segments.enumerated() where !s.isEmpty {
            slots.append(.init(location: .pathSegment(i), value: s.removingPercentEncoding ?? s,
                               key: i > 0 ? segments[i - 1] : nil))
        }
        // Query.
        var seenQuery: [String: Int] = [:]
        for item in components?.percentEncodedQueryItems ?? [] {
            let name = item.name.removingPercentEncoding ?? item.name
            let n = seenQuery[name, default: 0]
            seenQuery[name] = n + 1
            guard let raw = item.value else { continue }
            slots.append(.init(location: .query(name: name, occurrence: n), value: raw.removingPercentEncoding ?? raw, key: name))
        }
        // Headers.
        for h in e.requestHeaders {
            let lower = h.name.lowercased()
            if RecordingHeaders.isDropped(lower, keepUserAgent: true) || RecordingHeaders.notValues.contains(lower) { continue }
            if lower == "authorization" || lower == "proxy-authorization" {
                let parts = h.value.split(separator: " ", maxSplits: 1).map(String.init)
                guard parts.count == 2 else {
                    slots.append(.init(location: .header(lower), value: h.value, key: h.name))
                    continue
                }
                if parts[0].lowercased() == "basic", lower == "authorization" {
                    if let (user, pass) = basicCredentials(parts[1]) {
                        slots.append(.init(location: .basicAuth(part: 0), value: user, key: "basicUser"))
                        slots.append(.init(location: .basicAuth(part: 1), value: pass, key: "basicPassword"))
                    }
                    continue
                }
                if lower == "authorization" {
                    slots.append(.init(location: .authorization(scheme: parts[0]), value: parts[1].trimmingCharacters(in: .whitespaces), key: "authorization"))
                }
                continue
            }
            slots.append(.init(location: .header(lower), value: h.value, key: h.name))
        }
        // Body.
        let type = MimeType.essence(e.contentType)
        guard !e.bodyIsHTTPText else { return slots }
        if let body = e.requestBody, MimeType.isJSON(type) || (type.isEmpty && looksLikeJSON(body)),
           let json = try? OrderedJSON.parse(body) {
            for leaf in jsonLeaves(json) {
                slots.append(.init(location: .jsonBody(leaf.path), value: leaf.value, key: leaf.path.lastKey))
            }
        } else if type == "application/x-www-form-urlencoded" {
            var seen: [String: Int] = [:]
            for (name, value) in formPairs(e) {
                let n = seen[name, default: 0]
                seen[name] = n + 1
                slots.append(.init(location: .formField(name: name, occurrence: n), value: value, key: name))
            }
        } else if type.hasPrefix("multipart/") {
            var seen: [String: Int] = [:]
            for p in multipartFields(e) where p.fileName == nil {
                let n = seen[p.name, default: 0]
                seen[p.name] = n + 1
                slots.append(.init(location: .multipartField(name: p.name, occurrence: n), value: p.value, key: p.name))
            }
        }
        return slots
    }

    /// `/a/b%20c/` → `["a", "b%20c", ""]` (raw, percent-encoded).
    static func pathSegments(of url: String) -> [String] {
        guard let path = URLComponents(string: url)?.percentEncodedPath, path.count > 1 else { return [] }
        return path.dropFirst().components(separatedBy: "/")
    }

    static func basicCredentials(_ text: String) -> (String, String)? {
        let t = text.trimmingCharacters(in: .whitespaces)
        // JetBrains style `Basic user pass` (from cURL `-u`).
        let words = t.split(separator: " ").map(String.init)
        if words.count == 2 { return (words[0], words[1]) }
        guard let data = Data(base64Encoded: t), let decoded = String(data: data, encoding: .utf8),
              let colon = decoded.firstIndex(of: ":") else { return nil }
        return (String(decoded[..<colon]), String(decoded[decoded.index(after: colon)...]))
    }

    static func looksLikeJSON(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("{") || t.hasPrefix("[")
    }

    struct Leaf {
        var path: [JSONPathComponent]
        var value: String
        var isNumber: Bool
    }

    static func jsonLeaves(_ v: OrderedJSON, path: [JSONPathComponent] = []) -> [Leaf] {
        switch v {
        case .string(let s): return [Leaf(path: path, value: s, isNumber: false)]
        case .number(let n): return [Leaf(path: path, value: n, isNumber: true)]
        case .array(let a): return a.enumerated().flatMap { jsonLeaves($1, path: path + [.index($0)]) }
        case .object(let o): return o.flatMap { jsonLeaves($0.1, path: path + [.key($0.0)]) }
        case .null, .bool: return []
        }
    }

    /// Decoded `name=value` pairs of a form body (HAR params win over the text).
    static func formPairs(_ e: RecordedExchange) -> [(String, String)] {
        if !e.formParams.isEmpty, e.requestBody == nil {
            return e.formParams.map { ($0.name, $0.value) }
        }
        return FormBody.pairs(e.requestBody ?? "").map { (FormBody.decode($0.0), FormBody.decode($0.1)) }
    }

    static func multipartFields(_ e: RecordedExchange) -> [RecordedExchange.FormParam] {
        if !e.formParams.isEmpty { return e.formParams }
        return MultipartBody.parse(e.requestBody ?? "", contentType: e.contentType ?? "")
    }

    // MARK: Response values

    public struct SourceValue: Hashable, Sendable {
        public var source: ResponseValueSource
        public var value: String
        public var key: String?
    }

    /// Candidate values of a response, best sources first (JSON body, headers, HTML).
    public static func responseSources(_ r: RecordedResponse) -> [SourceValue] {
        var out: [SourceValue] = []
        if let body = r.body {
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if r.isJSON || looksLikeJSON(trimmed), let json = try? OrderedJSON.parse(trimmed) {
                for leaf in jsonLeaves(json) {
                    out.append(.init(source: .jsonBody(leaf.path), value: leaf.value, key: leaf.path.lastKey))
                }
            }
        }
        for h in r.headers {
            let lower = h.name.lowercased()
            if RecordingHeaders.responseNoise.contains(lower) || lower.hasPrefix("access-control-") || lower.hasPrefix("cross-origin-") { continue }
            if RecordingHeaders.urlHeaders.contains(lower) {
                let segments = pathSegments(of: h.value)
                for (i, s) in segments.enumerated() where !s.isEmpty {
                    out.append(.init(source: .urlPathSegment(header: h.name, anchor: i > 0 ? segments[i - 1].removingPercentEncoding : nil),
                                     value: s.removingPercentEncoding ?? s, key: i > 0 ? segments[i - 1] : nil))
                }
                for item in URLComponents(string: h.value)?.percentEncodedQueryItems ?? [] {
                    guard let v = item.value else { continue }
                    out.append(.init(source: .urlQuery(header: h.name, name: item.name), value: v.removingPercentEncoding ?? v, key: item.name))
                }
            }
            out.append(.init(source: .header(h.name), value: h.value, key: h.name))
        }
        if let body = r.body, MimeType.essence(r.mimeType ?? r.header("Content-Type")).contains("html") || body.contains("<input") || body.contains("<meta") {
            for tag in HTMLScan.tags("input", in: body) {
                guard tag["type"]?.lowercased() == "hidden", let name = tag["name"], let value = tag["value"] else { continue }
                out.append(.init(source: .htmlHiddenInput(name), value: value, key: name))
            }
            for tag in HTMLScan.tags("meta", in: body) {
                guard let name = tag["name"] ?? tag["property"], let content = tag["content"] else { continue }
                let n = name.lowercased()
                guard n.contains("csrf") || n.contains("xsrf") || n.contains("token") || n.contains("nonce") else { continue }
                out.append(.init(source: .htmlMeta(name), value: content, key: name))
            }
        }
        return out
    }

    // MARK: Value classes

    /// The class of a value, or nil when it is too trivial to correlate (short strings,
    /// booleans, small or decimal numbers, plain words, MIME types, sentences).
    public static func classify(_ value: String) -> Correlation.Kind? {
        let v = value
        if v.count < 4 { return nil }
        let lower = v.lowercased()
        if ["true", "false", "null", "undefined", "none", "nan"].contains(lower) { return nil }
        if isTimestamp(v) { return .timestamp }
        if JWT.looksLikeJWT(v) { return .jwt }
        if v.range(of: #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#, options: .regularExpression) != nil {
            return .uuid
        }
        if v.allSatisfy(\.isASCIIDigit) {
            guard let n = Int(v) else { return .token } // very long digit strings
            return n < 1000 ? nil : .numericID
        }
        if Double(v) != nil { return nil } // decimals, exponents: amounts, not ids
        if v.range(of: #"^(application|text|image|audio|video|font|multipart|model|message)/[a-zA-Z0-9.+-]+$"#,
                   options: [.regularExpression, .caseInsensitive]) != nil { return nil } // MIME type
        let hasSpace = v.contains(where: \.isWhitespace)
        if hasSpace && v.count > 24 { return nil } // prose
        let hasDigit = v.contains(where: \.isASCIIDigit)
        let hasLetter = v.contains(where: \.isLetter)
        if !hasDigit {
            let wordLike = v.allSatisfy { $0.isLetter || $0 == " " || $0 == "-" || $0 == "_" || $0 == "." || $0 == "'" }
            // Natural words ("pending", "Kettleton", "SENCHA") are not ids; random letters are.
            let segments = v.split(whereSeparator: { !$0.isLetter })
            if wordLike && v.count < 24 && (hasSpace || v.count <= 6 || segments.allSatisfy { isPronounceable($0) }) { return nil }
        }
        if hasSpace { return hasDigit ? .identifier : nil }
        if v.count >= 16 && hasLetter { return .token }
        return .identifier
    }

    /// Enough vowels and no long consonant runs: a word, not a random string.
    static func isPronounceable(_ word: Substring) -> Bool {
        let vowels: Set<Character> = ["a", "e", "i", "o", "u", "y"]
        let lower = word.lowercased()
        guard !lower.isEmpty else { return true }
        let count = lower.filter { vowels.contains($0) }.count
        if lower.count > 6, Double(count) / Double(lower.count) < 0.2 { return false }
        var run = 0
        for ch in lower {
            run = vowels.contains(ch) ? 0 : run + 1
            if run >= 4 { return false }
        }
        return true
    }

    static func isTimestamp(_ v: String) -> Bool {
        if v.range(of: #"^\d{4}-\d{2}-\d{2}([T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?)?(Z|[+-]\d{2}:?\d{2})?$"#, options: .regularExpression) != nil {
            return true
        }
        if v.allSatisfy(\.isASCIIDigit), let n = Int64(v) {
            if v.count == 10 { return (946_684_800...4_102_444_800).contains(n) }
            if v.count == 13 { return (946_684_800_000...4_102_444_800_000).contains(n) }
        }
        return false
    }

    // MARK: Secrets and identities

    static let secretWords = ["password", "passwd", "passphrase", "secret", "apikey", "accesskey", "privatekey", "clientsecret",
                              "cardnumber", "creditcard", "cvv", "cvc", "authtoken", "accesstoken", "refreshtoken", "sessiontoken",
                              "idtoken", "signature"]
    static let secretExact: Set<String> = ["pass", "pwd", "pin", "otp", "totp", "key", "token", "ssn", "apitoken", "code2fa", "mfacode",
                                           "authorization", "basicpassword"]

    static func normalizedKey(_ key: String) -> String {
        key.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// A field / header name that holds credentials.
    public static func isSecretKey(_ key: String?) -> Bool {
        guard let key else { return false }
        if RecordingHeaders.secretHeaders.contains(key.lowercased()) { return true }
        let n = normalizedKey(key)
        return secretExact.contains(n) || secretWords.contains { n.contains($0) }
    }

    static let identityKeys: Set<String> = ["email", "emailaddress", "mail", "username", "user", "login", "userlogin", "phone",
                                            "phonenumber", "account", "basicuser", "tenant", "tenantid", "clientid"]

    static func isIdentity(key: String?, value: String) -> Bool {
        if let key, identityKeys.contains(normalizedKey(key)) { return true }
        return value.range(of: #"^[^@\s]+@[^@\s]+\.[A-Za-z]{2,}$"#, options: .regularExpression) != nil
    }

    // MARK: Analysis

    /// Correlates `steps` (already filtered, in order). `reservedNames` are taken already
    /// (environment variables such as `baseUrl`).
    public static func analyze(_ steps: [RecordedExchange], reservedNames: Set<String> = []) -> CorrelationAnalysis {
        var sentAt: [String: Int] = [:]
        var received: [String: (step: Int, source: SourceValue)] = [:]
        var correlations: [Correlation] = []
        var correlationIndex: [String: Int] = [:] // value → index
        var constantUses: [String: [(step: Int, slot: RequestSlot)]] = [:]
        var constantOrder: [String] = []

        for (step, e) in steps.enumerated() {
            let slots = requestSlots(e)
            for slot in slots {
                let v = slot.value
                guard !v.isEmpty else { continue }
                if let r = received[v], r.step < step, let kind = classify(v) {
                    let use = Correlation.Use(step: step, location: slot.location)
                    if let i = correlationIndex[v] {
                        if !correlations[i].uses.contains(use) { correlations[i].uses.append(use) }
                    } else {
                        correlationIndex[v] = correlations.count
                        correlations.append(Correlation(id: "\(r.step):\(r.source.source.label)", name: "", value: v, kind: kind,
                                                        producerStep: r.step, source: r.source.source, uses: [use],
                                                        acceptedByDefault: kind != .timestamp))
                    }
                } else {
                    if constantUses[v] == nil { constantOrder.append(v) }
                    constantUses[v, default: []].append((step, slot))
                }
                if sentAt[v] == nil { sentAt[v] = step }
            }
            guard let response = e.response else { continue }
            for source in responseSources(response) {
                let v = source.value
                // Sent before it came back: the client chose it (an echo), not the server.
                guard sentAt[v] == nil, received[v] == nil, classify(v) != nil else { continue }
                received[v] = (step, source)
            }
        }

        // Timestamps only when the exact value is reused.
        correlations.removeAll { $0.kind == .timestamp && Set($0.uses.map(\.step)).count < 2 }
        // Review order: by producer, then first use.
        correlations = correlations.enumerated().sorted { a, b in
            a.element.producerStep != b.element.producerStep ? a.element.producerStep < b.element.producerStep : a.offset < b.offset
        }.map(\.element)

        var names = Namer(reserved: reservedNames)
        for i in correlations.indices {
            let c = correlations[i]
            correlations[i].name = names.unique(correlationName(c, steps: steps), sharedKey: "c:\(c.source.label)")
        }

        var constants: [ConstantVariable] = []
        for v in constantOrder {
            guard let uses = constantUses[v], !uses.isEmpty, correlationIndex[v] == nil else { continue }
            let secretSlot = uses.first { isSecretKey($0.slot.key) || $0.slot.location == .basicAuth(part: 1) }
            let distinctSteps = Set(uses.map(\.step)).count
            let identity = uses.first { isIdentity(key: $0.slot.key, value: v) }
            var reason: String
            var isSecret = false
            var keyName: String?
            if let s = secretSlot, !isTrivialLocation(s.slot.location) {
                isSecret = true
                reason = "credential (\(s.slot.location.label))"
                keyName = s.slot.key
            } else if let idSlot = identity, v.count >= 3 {
                reason = "identity (\(idSlot.slot.location.label))"
                keyName = idSlot.slot.key
            } else if distinctSteps >= 2, let kind = classify(v), kind != .timestamp,
                      !uses.allSatisfy({ if case .pathSegment = $0.slot.location { return true } else { return false } }) {
                reason = "sent in \(distinctSteps) requests"
                keyName = uses.first?.slot.key
            } else {
                continue
            }
            if case .authorization = uses.first?.slot.location { keyName = "authToken" }
            let name = names.unique(variableName(fromKey: keyName) ?? "value", sharedKey: nil)
            constants.append(ConstantVariable(name: name, value: v, isSecret: isSecret,
                                              uses: uses.map { Correlation.Use(step: $0.step, location: $0.slot.location) },
                                              reason: reason))
        }
        return CorrelationAnalysis(correlations: correlations, constants: constants)
    }

    static func isTrivialLocation(_ l: RequestValueLocation) -> Bool {
        if case .pathSegment = l { return true }
        return false
    }

    // MARK: Names

    static let genericKeys: Set<String> = ["id", "uuid", "guid", "key", "value", "code", "number", "no", "ref", "data", "result",
                                           "href", "url", "uri", "location", "self", "_id", "pk"]
    static let containerKeys: Set<String> = ["data", "result", "results", "items", "payload", "response", "body", "attributes",
                                             "content", "entity", "object", "record"]

    static func correlationName(_ c: Correlation, steps: [RecordedExchange]) -> String {
        func isGeneric(_ k: String?) -> Bool { k.map { genericKeys.contains($0.lowercased()) } ?? true }
        func useName() -> String? {
            for use in c.uses {
                switch use.location {
                case .query(let n, _), .formField(let n, _), .multipartField(let n, _):
                    if !isGeneric(n) { return variableName(fromKey: n) }
                case .jsonBody(let path):
                    if let k = path.lastKey, !isGeneric(k) { return variableName(fromKey: k) }
                case .header(let h):
                    if !isGeneric(h) { return variableName(fromKey: h) }
                case .authorization:
                    return "token"
                case .pathSegment(let i):
                    let segments = pathSegments(of: steps[use.step].url)
                    if i > 0, let prev = segments[i - 1].removingPercentEncoding, !prev.isEmpty, prev.count <= 24,
                       prev.allSatisfy({ $0.isLetter || $0 == "-" || $0 == "_" }) {
                        return variableName(fromKey: singular(prev) + "Id")
                    }
                default: break
                }
            }
            return nil
        }
        func producerResource() -> String? {
            let segments = pathSegments(of: steps[c.producerStep].url).compactMap { $0.removingPercentEncoding }
            guard let last = segments.last(where: { !$0.isEmpty && $0.count <= 24 && $0.allSatisfy({ $0.isLetter || $0 == "-" || $0 == "_" }) })
            else { return nil }
            return singular(last)
        }
        switch c.source {
        case .jsonBody(let path):
            let key = path.lastKey
            if let key, !isGeneric(key) { return variableName(fromKey: key) ?? "value" }
            if let parent = path.parentKey, !containerKeys.contains(parent.lowercased()), !isGeneric(parent) {
                return variableName(fromKey: singular(parent) + "_" + (key ?? "value")) ?? "value"
            }
            if let fromUse = useName() { return fromUse }
            if let res = producerResource() { return variableName(fromKey: res + "_" + (key ?? "id")) ?? "value" }
            return variableName(fromKey: key ?? "value") ?? "value"
        case .header(let name):
            if c.uses.contains(where: { if case .authorization = $0.location { return true } else { return false } }) { return "token" }
            var n = name.lowercased()
            if n.hasPrefix("x-") { n.removeFirst(2) }
            if isGeneric(n), let fromUse = useName() { return fromUse }
            return variableName(fromKey: n) ?? "value"
        case .urlPathSegment(_, let anchor):
            if let anchor, !anchor.isEmpty, anchor.count <= 24, anchor.allSatisfy({ $0.isLetter || $0 == "-" || $0 == "_" }) {
                return variableName(fromKey: singular(anchor) + "Id") ?? "value"
            }
            return useName() ?? "location"
        case .urlQuery(_, let name):
            return isGeneric(name) ? (useName() ?? variableName(fromKey: name) ?? "value") : (variableName(fromKey: name) ?? "value")
        case .htmlHiddenInput(let name), .htmlMeta(let name):
            return variableName(fromKey: name) ?? "value"
        }
    }

    /// `access_token` → `accessToken`, `X-CSRF-Token` → `csrfToken`, `cart_id` → `cartId`.
    public static func variableName(fromKey key: String?) -> String? {
        guard var key, !key.isEmpty else { return nil }
        if key.lowercased().hasPrefix("x-") { key.removeFirst(2) }
        var words: [String] = []
        var current = ""
        for ch in key {
            if ch.isLetter || ch.isNumber, ch.isASCII {
                current.append(ch)
            } else if !current.isEmpty {
                words.append(current)
                current = ""
            }
        }
        if !current.isEmpty { words.append(current) }
        guard !words.isEmpty else { return nil }
        var out = ""
        for (i, w) in words.enumerated() {
            let allCaps = w == w.uppercased() && w.contains(where: \.isLetter)
            if i == 0 {
                out += allCaps ? w.lowercased() : w.prefix(1).lowercased() + w.dropFirst()
            } else {
                out += allCaps ? w.prefix(1).uppercased() + w.dropFirst().lowercased() : w.prefix(1).uppercased() + w.dropFirst()
            }
        }
        if let f = out.first, f.isNumber { out = "v" + out }
        return out
    }

    static func singular(_ word: String) -> String {
        let w = word
        let lower = w.lowercased()
        if lower.hasSuffix("ies"), w.count > 4 { return String(w.dropLast(3)) + "y" }
        if lower.hasSuffix("sses") || lower.hasSuffix("ches") || lower.hasSuffix("shes") || lower.hasSuffix("xes") { return String(w.dropLast(2)) }
        if lower.hasSuffix("ss") || lower.hasSuffix("us") { return w }
        if lower.hasSuffix("s"), w.count > 3 { return String(w.dropLast()) }
        return w
    }

    /// Unique variable names; values from the same kind of source share a name (a token that
    /// is refreshed later keeps `{{token}}`).
    struct Namer {
        var used: Set<String>
        var shared: [String: String] = [:] // sharedKey + base name → name
        init(reserved: Set<String>) { used = reserved }

        mutating func unique(_ base: String, sharedKey: String?) -> String {
            if let sharedKey, let name = shared[sharedKey + "|" + base] { return name }
            var name = base
            var n = 2
            while used.contains(name) { name = "\(base)\(n)"; n += 1 }
            used.insert(name)
            if let sharedKey { shared[sharedKey + "|" + base] = name }
            return name
        }
    }
}

// MARK: - Body helpers

enum FormBody {
    /// Raw `name=value` pairs (still encoded).
    static func pairs(_ text: String) -> [(String, String)] {
        text.split(separator: "&", omittingEmptySubsequences: true).map { pair in
            if let eq = pair.firstIndex(of: "=") {
                return (String(pair[..<eq]), String(pair[pair.index(after: eq)...]))
            }
            return (String(pair), "")
        }
    }

    static func decode(_ s: String) -> String {
        s.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? s
    }

    static func encode(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~*"))
        return (s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s)
    }
}

enum MultipartBody {
    /// Fields of a `multipart/form-data` text body (file parts carry `fileName`).
    static func parse(_ text: String, contentType: String) -> [RecordedExchange.FormParam] {
        guard let range = contentType.range(of: "boundary=") else { return [] }
        var boundary = String(contentType[range.upperBound...]).components(separatedBy: ";")[0]
        boundary = boundary.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        guard !boundary.isEmpty else { return [] }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var out: [RecordedExchange.FormParam] = []
        for part in normalized.components(separatedBy: "--" + boundary).dropFirst() {
            if part.hasPrefix("--") { break }
            let body = part.hasPrefix("\n") ? String(part.dropFirst()) : part
            guard let split = body.range(of: "\n\n") else { continue }
            let headers = body[..<split.lowerBound].components(separatedBy: "\n")
            var value = String(body[split.upperBound...])
            if value.hasSuffix("\n") { value.removeLast() }
            var name: String?
            var fileName: String?
            var type: String?
            for h in headers {
                let lower = h.lowercased()
                if lower.hasPrefix("content-disposition:") {
                    name = attribute("name", in: h)
                    fileName = attribute("filename", in: h)
                } else if lower.hasPrefix("content-type:") {
                    type = h.dropFirst("content-type:".count).trimmingCharacters(in: .whitespaces)
                }
            }
            guard let name else { continue }
            out.append(.init(name: name, value: fileName == nil ? value : "", fileName: fileName, contentType: type))
        }
        return out
    }

    static func attribute(_ name: String, in header: String) -> String? {
        let pattern = "(?:^|[;\\s])" + name + "=\"([^\"]*)\""
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let m = re.firstMatch(in: header, range: NSRange(header.startIndex..., in: header)),
              let r = Range(m.range(at: 1), in: header) else { return nil }
        return String(header[r])
    }
}

enum HTMLScan {
    /// Attributes of every `<tag …>` in `html` (names lowercased, entities decoded).
    static func tags(_ tag: String, in html: String) -> [[String: String]] {
        guard let re = try? NSRegularExpression(pattern: "<" + tag + "\\b[^>]*>", options: [.caseInsensitive]) else { return [] }
        let ns = html as NSString
        return re.matches(in: html, range: NSRange(location: 0, length: ns.length)).map { attributes(ns.substring(with: $0.range)) }
    }

    static func attributes(_ tag: String) -> [String: String] {
        let pattern = #"([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [:] }
        let ns = tag as NSString
        var out: [String: String] = [:]
        for m in re.matches(in: tag, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: m.range(at: 1)).lowercased()
            var value = ""
            for g in 2...4 where m.range(at: g).location != NSNotFound {
                value = ns.substring(with: m.range(at: g))
                break
            }
            if out[name] == nil { out[name] = decodeEntities(value) }
        }
        return out
    }

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = s
        for (entity, char) in [("&quot;", "\""), ("&#34;", "\""), ("&#39;", "'"), ("&#x27;", "'"), ("&apos;", "'"), ("&lt;", "<"),
                               ("&gt;", ">"), ("&#x2F;", "/"), ("&#x2f;", "/"), ("&#47;", "/"), ("&#x3D;", "="), ("&#61;", "=")] {
            out = out.replacingOccurrences(of: entity, with: char)
        }
        return out.replacingOccurrences(of: "&amp;", with: "&")
    }
}

extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
