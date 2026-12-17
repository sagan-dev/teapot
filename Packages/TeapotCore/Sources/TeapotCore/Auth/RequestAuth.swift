import CryptoKit
import Foundation

// Request authentication schemes that need more than a static header:
//
// - HTTP Digest (RFC 7616 / 2617) — JetBrains syntax `Authorization: Digest user password`;
//   the request is sent once without credentials and repeated with the answer to the
//   server's `WWW-Authenticate: Digest …` challenge.
// - OAuth 1.0a (RFC 5849) — Teapot extension `# @oauth1 consumerKey=… consumerSecret=… …`.
// - AWS Signature Version 4 — Teapot extension `# @aws-sigv4 accessKey=… secretKey=… region=… service=…`.
//
// The comment tags are ignored by the JetBrains client (the request is sent unsigned there).

/// `Authorization: Digest user password` credentials, answered after the server's challenge.
public struct DigestCredentials: Hashable, Sendable {
    public var username: String
    public var password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

/// A `WWW-Authenticate: Digest …` challenge.
public struct DigestChallenge: Hashable, Sendable {
    public var realm: String
    public var nonce: String
    public var opaque: String?
    /// Offered quality-of-protection values (`auth`, `auth-int`); empty for RFC 2069 servers.
    public var qop: [String]
    /// `MD5` (default), `MD5-sess`, `SHA-256`, `SHA-256-sess`.
    public var algorithm: String
    public var userhash: Bool

    /// Finds the Digest challenge in one or more `WWW-Authenticate` values.
    public static func parse(_ values: [String]) -> DigestChallenge? {
        for value in values {
            guard let r = value.range(of: "digest ", options: [.caseInsensitive]) else { continue }
            let params = AuthParams.parse(String(value[r.upperBound...]))
            guard let nonce = params["nonce"] else { continue }
            let qop = (params["qop"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                .filter { !$0.isEmpty }
            return DigestChallenge(realm: params["realm"] ?? "", nonce: nonce, opaque: params["opaque"], qop: qop,
                                   algorithm: params["algorithm"] ?? "MD5", userhash: params["userhash"]?.lowercased() == "true")
        }
        return nil
    }
}

public enum DigestAuth {
    public static let supportedAlgorithms = ["MD5", "MD5-SESS", "SHA-256", "SHA-256-SESS"]

    /// The `Authorization` header value answering `challenge`.
    /// - Parameters:
    ///   - uri: request target as sent (path + query).
    ///   - cnonce / nc: fixed in tests; random / `00000001` otherwise.
    public static func authorization(challenge: DigestChallenge, credentials: DigestCredentials, method: String, uri: String,
                                     body: Data?, cnonce: String = randomHex(16), nc: Int = 1) -> String? {
        let alg = challenge.algorithm.uppercased()
        guard supportedAlgorithms.contains(alg) else { return nil }
        let sha = alg.hasPrefix("SHA-256")
        func h(_ s: String) -> String { h(Data(s.utf8)) }
        func h(_ d: Data) -> String {
            sha ? SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
                : Insecure.MD5.hash(data: d).map { String(format: "%02x", $0) }.joined()
        }
        let qop: String? = challenge.qop.contains("auth") ? "auth" : challenge.qop.contains("auth-int") ? "auth-int" : nil
        let ncValue = String(format: "%08x", nc)
        var ha1 = h("\(credentials.username):\(challenge.realm):\(credentials.password)")
        if alg.hasSuffix("-SESS") { ha1 = h("\(ha1):\(challenge.nonce):\(cnonce)") }
        let ha2 = qop == "auth-int" ? h("\(method):\(uri):\(h(body ?? Data()))") : h("\(method):\(uri)")
        let response = qop.map { h("\(ha1):\(challenge.nonce):\(ncValue):\(cnonce):\($0):\(ha2)") } ?? h("\(ha1):\(challenge.nonce):\(ha2)")
        let username = challenge.userhash ? h("\(credentials.username):\(challenge.realm)") : credentials.username
        var parts = [
            "username=\(quote(username))", "realm=\(quote(challenge.realm))", "nonce=\(quote(challenge.nonce))",
            "uri=\(quote(uri))", "algorithm=\(challenge.algorithm)", "response=\(quote(response))",
        ]
        if let opaque = challenge.opaque { parts.append("opaque=\(quote(opaque))") }
        if let qop { parts += ["qop=\(qop)", "nc=\(ncValue)", "cnonce=\(quote(cnonce))"] }
        if challenge.userhash { parts.append("userhash=true") }
        return "Digest " + parts.joined(separator: ", ")
    }

    /// Request target of `url` as sent on the request line.
    public static func requestURI(_ url: URL) -> String {
        let c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var path = c?.percentEncodedPath ?? url.path
        if path.isEmpty { path = "/" }
        if let q = c?.percentEncodedQuery { path += "?" + q }
        return path
    }

    static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    public static func randomHex(_ bytes: Int) -> String {
        (0..<bytes).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }
}

/// `key=value, key="quoted value"` lists (auth-params of `WWW-Authenticate`).
enum AuthParams {
    static func parse(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        var i = text.startIndex
        func skip(_ set: Set<Character>) { while i < text.endIndex, set.contains(text[i]) { i = text.index(after: i) } }
        while i < text.endIndex {
            skip([" ", ",", "\t"])
            let keyStart = i
            while i < text.endIndex, text[i] != "=", text[i] != ",", text[i] != " " { i = text.index(after: i) }
            let key = text[keyStart..<i].lowercased()
            guard i < text.endIndex, text[i] == "=" else {
                // A token without `=` starts the next challenge (`…, Basic realm="x"`).
                if !key.isEmpty, !out.isEmpty { return out }
                continue
            }
            i = text.index(after: i)
            var value = ""
            if i < text.endIndex, text[i] == "\"" {
                i = text.index(after: i)
                while i < text.endIndex, text[i] != "\"" {
                    if text[i] == "\\", text.index(after: i) < text.endIndex { i = text.index(after: i) }
                    value.append(text[i])
                    i = text.index(after: i)
                }
                if i < text.endIndex { i = text.index(after: i) }
            } else {
                while i < text.endIndex, text[i] != "," { value.append(text[i]); i = text.index(after: i) }
                value = value.trimmingCharacters(in: .whitespaces)
            }
            if !key.isEmpty, out[key] == nil { out[key] = value }
        }
        return out
    }
}

/// `key=value key="value with spaces"` pairs of a Teapot auth tag (`# @oauth1 …`, `# @aws-sigv4 …`).
public enum AuthTagParser {
    public static func pairs(_ text: String) -> [(key: String, value: String)] {
        var out: [(String, String)] = []
        var i = text.startIndex
        while i < text.endIndex {
            while i < text.endIndex, text[i].isWhitespace { i = text.index(after: i) }
            guard i < text.endIndex else { break }
            var key = ""
            while i < text.endIndex, text[i] != "=", !text[i].isWhitespace { key.append(text[i]); i = text.index(after: i) }
            var value = ""
            if i < text.endIndex, text[i] == "=" {
                i = text.index(after: i)
                if i < text.endIndex, text[i] == "\"" {
                    i = text.index(after: i)
                    while i < text.endIndex, text[i] != "\"" {
                        if text[i] == "\\", text.index(after: i) < text.endIndex { i = text.index(after: i) }
                        value.append(text[i])
                        i = text.index(after: i)
                    }
                    if i < text.endIndex { i = text.index(after: i) }
                } else {
                    // `{{…}}` may contain spaces (`{{$random.integer(1, 9)}}`).
                    var depth = 0
                    while i < text.endIndex, depth > 0 || !text[i].isWhitespace {
                        if text[i...].hasPrefix("{{") { depth += 1 } else if text[i...].hasPrefix("}}"), depth > 0 { depth -= 1 }
                        value.append(text[i])
                        i = text.index(after: i)
                    }
                }
            }
            if !key.isEmpty { out.append((key, value)) }
        }
        return out
    }

    /// Writes pairs back (quoting values with spaces or quotes) — used by the importers.
    public static func format(_ pairs: [(String, String)]) -> String {
        pairs.map { k, v in
            let needsQuotes = v.isEmpty || v.contains(where: { $0.isWhitespace || $0 == "\"" })
            return needsQuotes ? "\(k)=\(DigestAuth.quote(v))" : "\(k)=\(v)"
        }.joined(separator: " ")
    }
}

// MARK: - OAuth 1.0a

public struct OAuth1Parameters: Hashable, Sendable {
    public enum Placement: String, Hashable, Sendable { case header, query, body }

    public var consumerKey = ""
    public var consumerSecret = ""
    public var token = ""
    public var tokenSecret = ""
    /// `HMAC-SHA1` (default), `HMAC-SHA256`, `HMAC-SHA512` or `PLAINTEXT`.
    public var signatureMethod = "HMAC-SHA1"
    public var version: String? = "1.0"
    public var realm: String?
    public var callback: String?
    public var verifier: String?
    public var placement: Placement = .header
    /// Fixed in tests; random / now otherwise.
    public var nonce: String?
    public var timestamp: String?

    public init() {}

    /// Reads `# @oauth1` pairs (values already resolved). Unknown keys are reported.
    public init(pairs: [(key: String, value: String)], unknown: inout [String]) {
        for (k, v) in pairs {
            switch k.lowercased() {
            case "consumerkey", "consumer_key": consumerKey = v
            case "consumersecret", "consumer_secret": consumerSecret = v
            case "token", "accesstoken": token = v
            case "tokensecret", "token_secret": tokenSecret = v
            case "signaturemethod", "signature_method", "method": signatureMethod = v.uppercased()
            case "version": version = v.isEmpty ? nil : v
            case "realm": realm = v.isEmpty ? nil : v
            case "callback": callback = v.isEmpty ? nil : v
            case "verifier": verifier = v.isEmpty ? nil : v
            case "in", "placement": placement = Placement(rawValue: v.lowercased()) ?? .header
            case "nonce": nonce = v.isEmpty ? nil : v
            case "timestamp": timestamp = v.isEmpty ? nil : v
            default: unknown.append(k)
            }
        }
    }
}

public enum OAuth1Signer {
    public static let supportedMethods = ["HMAC-SHA1", "HMAC-SHA256", "HMAC-SHA512", "PLAINTEXT"]

    public struct Signed: Sendable {
        public var url: URL
        public var headers: [HTTPHeader]
        public var body: Data?
        public var signatureBaseString: String
    }

    public enum SignError: Error, CustomStringConvertible {
        case unsupportedMethod(String)
        case missingConsumerKey
        public var description: String {
            switch self {
            case .unsupportedMethod(let m): "OAuth 1.0: unsupported signature method \(m) (use \(OAuth1Signer.supportedMethods.joined(separator: ", ")))"
            case .missingConsumerKey: "OAuth 1.0: consumerKey is missing"
            }
        }
    }

    /// Signs the request: the `oauth_*` parameters go to the `Authorization` header (default),
    /// the query string or a form body.
    public static func sign(method: String, url: URL, headers: [HTTPHeader], body: Data?, parameters p: OAuth1Parameters) throws -> Signed {
        guard supportedMethods.contains(p.signatureMethod) else { throw SignError.unsupportedMethod(p.signatureMethod) }
        guard !p.consumerKey.isEmpty else { throw SignError.missingConsumerKey }
        var oauth: [(String, String)] = [
            ("oauth_consumer_key", p.consumerKey),
            ("oauth_nonce", p.nonce ?? DigestAuth.randomHex(16)),
            ("oauth_signature_method", p.signatureMethod),
            ("oauth_timestamp", p.timestamp ?? String(Int(Date().timeIntervalSince1970))),
        ]
        if !p.token.isEmpty { oauth.append(("oauth_token", p.token)) }
        if let v = p.version { oauth.append(("oauth_version", v)) }
        if let c = p.callback { oauth.append(("oauth_callback", c)) }
        if let v = p.verifier { oauth.append(("oauth_verifier", v)) }

        let isForm = headers.contains { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame
            && $0.value.lowercased().hasPrefix("application/x-www-form-urlencoded") }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false) ?? URLComponents()
        var params: [(String, String)] = oauth
        params += formPairs(components.percentEncodedQuery ?? "")
        if isForm, let body, let text = String(data: body, encoding: .utf8) { params += formPairs(text) }

        // Base string URI: scheme and host lowercased, default ports dropped, no query / fragment.
        var base = URLComponents()
        base.scheme = components.scheme?.lowercased()
        base.host = components.host?.lowercased()
        if let port = components.port, !isDefaultPort(port, scheme: base.scheme) { base.port = port }
        base.percentEncodedPath = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        let baseURI = base.string ?? url.absoluteString
        let normalized = normalize(params)
        let baseString = [method.uppercased(), encode(baseURI), encode(normalized)].joined(separator: "&")
        let key = encode(p.consumerSecret) + "&" + encode(p.tokenSecret)
        let signature: String
        switch p.signatureMethod {
        case "PLAINTEXT": signature = key
        case "HMAC-SHA256": signature = Data(HMAC<SHA256>.authenticationCode(for: Data(baseString.utf8), using: SymmetricKey(data: Data(key.utf8)))).base64EncodedString()
        case "HMAC-SHA512": signature = Data(HMAC<SHA512>.authenticationCode(for: Data(baseString.utf8), using: SymmetricKey(data: Data(key.utf8)))).base64EncodedString()
        default: signature = Data(HMAC<Insecure.SHA1>.authenticationCode(for: Data(baseString.utf8), using: SymmetricKey(data: Data(key.utf8)))).base64EncodedString()
        }
        oauth.append(("oauth_signature", signature))

        var out = Signed(url: url, headers: headers, body: body, signatureBaseString: baseString)
        let encodedPairs = oauth.map { "\(encode($0.0))=\(encode($0.1))" }
        switch p.placement {
        case .query:
            let existing = components.percentEncodedQuery.map { $0.isEmpty ? [] : [$0] } ?? []
            components.percentEncodedQuery = (existing + encodedPairs).joined(separator: "&")
            out.url = components.url ?? url
        case .body where isForm || body == nil || body?.isEmpty == true:
            var text = body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            text += (text.isEmpty ? "" : "&") + encodedPairs.joined(separator: "&")
            out.body = Data(text.utf8)
            if !isForm { out.headers.append(HTTPHeader(name: "Content-Type", value: "application/x-www-form-urlencoded")) }
        default:
            var fields = p.realm.map { ["realm=\(DigestAuth.quote($0))"] } ?? []
            fields += oauth.map { "\(encode($0.0))=\"\(encode($0.1))\"" }
            out.headers.removeAll { $0.name.caseInsensitiveCompare("Authorization") == .orderedSame }
            out.headers.append(HTTPHeader(name: "Authorization", value: "OAuth " + fields.joined(separator: ", ")))
        }
        return out
    }

    /// Percent-encodes, sorts by name then value and joins with `&`.
    static func normalize(_ pairs: [(String, String)]) -> String {
        let encoded: [(String, String)] = pairs.map { (encode($0.0), encode($0.1)) }
        let sorted = encoded.sorted { (a: (String, String), b: (String, String)) -> Bool in
            a.0 != b.0 ? a.0 < b.0 : a.1 < b.1
        }
        return sorted.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
    }

    static func isDefaultPort(_ port: Int, scheme: String?) -> Bool {
        (port == 80 && scheme == "http") || (port == 443 && scheme == "https")
    }

    /// `a=1&b=x%20y` (`+` is a space) → decoded pairs.
    static func formPairs(_ text: String) -> [(String, String)] {
        text.split(separator: "&").compactMap { pair in
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            func decode(_ s: Substring) -> String {
                s.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(s)
            }
            guard let k = kv.first, !k.isEmpty else { return nil }
            return (decode(k), kv.count > 1 ? decode(kv[1]) : "")
        }
    }

    /// RFC 3986 percent-encoding: everything but `A-Z a-z 0-9 - . _ ~`.
    public static func encode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s
    }

    static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
}

// MARK: - AWS Signature Version 4

public struct AWSSigV4Parameters: Hashable, Sendable {
    public var accessKey = ""
    public var secretKey = ""
    public var region = "us-east-1"
    public var service = ""
    public var sessionToken: String?

    public init(accessKey: String = "", secretKey: String = "", region: String = "us-east-1", service: String = "",
                sessionToken: String? = nil) {
        self.accessKey = accessKey
        self.secretKey = secretKey
        self.region = region
        self.service = service
        self.sessionToken = sessionToken
    }

    public init(pairs: [(key: String, value: String)], unknown: inout [String]) {
        for (k, v) in pairs {
            switch k.lowercased() {
            case "accesskey", "access_key", "accesskeyid": accessKey = v
            case "secretkey", "secret_key", "secretaccesskey": secretKey = v
            case "region": region = v
            case "service": service = v
            case "sessiontoken", "session_token": sessionToken = v.isEmpty ? nil : v
            default: unknown.append(k)
            }
        }
    }
}

public enum AWSSigV4Signer {
    public enum SignError: Error, CustomStringConvertible {
        case missing(String)
        public var description: String {
            switch self { case .missing(let k): "AWS Signature V4: \(k) is missing" }
        }
    }

    /// Headers that the HTTP stack may add or change after signing; they are sent but not signed.
    static let unsignedHeaders: Set<String> = ["user-agent", "accept-encoding", "connection", "expect", "content-length",
                                               "authorization", "cookie", "x-amzn-trace-id"]

    /// Adds `X-Amz-Date`, `X-Amz-Security-Token` (session credentials), `X-Amz-Content-Sha256` (S3)
    /// and the `Authorization` header. An `X-Amz-Date` already set is kept (and signed).
    public static func sign(method: String, url: URL, headers: [HTTPHeader], body: Data?, parameters p: AWSSigV4Parameters,
                            now: Date = Date()) throws -> (headers: [HTTPHeader], canonicalRequest: String) {
        for (name, value) in [("accessKey", p.accessKey), ("secretKey", p.secretKey), ("region", p.region), ("service", p.service)]
        where value.isEmpty { throw SignError.missing(name) }
        var headers = headers.filter { $0.name.caseInsensitiveCompare("Authorization") != .orderedSame }
        func has(_ name: String) -> Bool { headers.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame } }
        let amzDate: String
        if let existing = headers.first(where: { $0.name.caseInsensitiveCompare("X-Amz-Date") == .orderedSame }) {
            amzDate = existing.value.trimmingCharacters(in: .whitespaces)
        } else {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "UTC")
            f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
            amzDate = f.string(from: now)
            headers.append(HTTPHeader(name: "X-Amz-Date", value: amzDate))
        }
        let dateStamp = String(amzDate.prefix(8))
        let payloadHash = hex(SHA256.hash(data: body ?? Data()))
        let isS3 = p.service.lowercased() == "s3"
        if isS3, !has("X-Amz-Content-Sha256") { headers.append(HTTPHeader(name: "X-Amz-Content-Sha256", value: payloadHash)) }
        if let token = p.sessionToken, !has("X-Amz-Security-Token") { headers.append(HTTPHeader(name: "X-Amz-Security-Token", value: token)) }

        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var host = (components?.host ?? "").lowercased()
        if let port = components?.port, !OAuth1Signer.isDefaultPort(port, scheme: components?.scheme?.lowercased()) {
            host += ":\(port)"
        }
        var canonicalHeaders: [String: [String]] = ["host": [host]]
        for h in headers where !unsignedHeaders.contains(h.name.lowercased()) && h.name.lowercased() != "host" {
            let value = h.value.trimmingCharacters(in: .whitespaces).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
            canonicalHeaders[h.name.lowercased(), default: []].append(value)
        }
        let names = canonicalHeaders.keys.sorted()
        let headerBlock = names.map { "\($0):\(canonicalHeaders[$0]!.joined(separator: ","))\n" }.joined()
        let signedHeaders = names.joined(separator: ";")

        // Path: every segment URI-encoded twice (once for S3).
        let rawPath = components?.percentEncodedPath ?? "/"
        let segments = (rawPath.isEmpty ? "/" : rawPath).split(separator: "/", omittingEmptySubsequences: false).map { seg -> String in
            let once = OAuth1Signer.encode(String(seg).removingPercentEncoding ?? String(seg))
            return isS3 ? once : OAuth1Signer.encode(once)
        }
        var canonicalURI = segments.joined(separator: "/")
        if canonicalURI.isEmpty { canonicalURI = "/" }
        let queryPairs = OAuth1Signer.formPairs((components?.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B"))
        let query = OAuth1Signer.normalize(queryPairs)
        let canonicalRequest = [method.uppercased(), canonicalURI, query, headerBlock, signedHeaders, payloadHash].joined(separator: "\n")
        let scope = "\(dateStamp)/\(p.region)/\(p.service)/aws4_request"
        let stringToSign = ["AWS4-HMAC-SHA256", amzDate, scope, hex(SHA256.hash(data: Data(canonicalRequest.utf8)))].joined(separator: "\n")
        func hmac(_ key: Data, _ text: String) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: key)))
        }
        var key = hmac(Data("AWS4\(p.secretKey)".utf8), dateStamp)
        key = hmac(key, p.region)
        key = hmac(key, p.service)
        key = hmac(key, "aws4_request")
        let signature = hmac(key, stringToSign).map { String(format: "%02x", $0) }.joined()
        headers.append(HTTPHeader(name: "Authorization",
                                  value: "AWS4-HMAC-SHA256 Credential=\(p.accessKey)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)"))
        return (headers, canonicalRequest)
    }

    static func hex<D: Sequence>(_ d: D) -> String where D.Element == UInt8 { d.map { String(format: "%02x", $0) }.joined() }
}
