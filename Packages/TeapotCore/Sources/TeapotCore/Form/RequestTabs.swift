import Foundation

// M13: the request side of an `.http` request as tabs (Params, Headers, Body, Auth, Cookies,
// JWT, Scripts, Data, Tests), mirroring the response side. "Raw" is the `.http` editor itself,
// a view toggle rather than a tab. Pure functions here; the views only draw and call them.

/// The request pane's tabs with their content state, in canonical order.
public enum RequestTabs {
    public enum Tab: String, CaseIterable, Sendable {
        case params = "Params", headers = "Headers", body = "Body", auth = "Auth", cookies = "Cookies"
        case jwt = "JWT", scripts = "Scripts", data = "Data", tests = "Tests"
    }

    public enum TestsState: Sendable, Hashable {
        /// No `client.test` in the handler.
        case none
        /// Tests written, not run yet.
        case defined
        case passed
        case failed
    }

    /// What the selected request has, for the tab bar.
    public struct Content: Sendable, Hashable {
        public var params = 0
        public var headers = 0
        public var hasBody = false
        public var hasAuth = false
        /// Cookies the jar sends with this URL.
        public var cookies = 0
        public var jwtSignal: JWTSignal = .none
        public var scripts = 0
        public var hasData = false
        public var tests: TestsState = .none

        public init(params: Int = 0, headers: Int = 0, hasBody: Bool = false, hasAuth: Bool = false, cookies: Int = 0,
                    jwtSignal: JWTSignal = .none, scripts: Int = 0, hasData: Bool = false, tests: TestsState = .none) {
            self.params = params
            self.headers = headers
            self.hasBody = hasBody
            self.hasAuth = hasAuth
            self.cookies = cookies
            self.jwtSignal = jwtSignal
            self.scripts = scripts
            self.hasData = hasData
            self.tests = tests
        }
    }

    /// Core: Params, Headers, Body, Auth, Cookies. Dynamic: JWT, Scripts, Data, Tests. Everything
    /// that adds content (all but Cookies and JWT) stays clickable while empty; Cookies is a
    /// viewer (disabled when empty); JWT shows only when a token is sent. No counts in labels.
    public static func tabs(_ c: Content) -> [TabBarModel.Tab] {
        typealias T = TabBarModel.Tab
        let testsSignal: TabBarModel.Indicator? = switch c.tests {
        case .passed: .green
        case .failed: .red
        case .none, .defined: nil
        }
        return [
            T(id: Tab.params.rawValue, group: .core, hasContent: c.params > 0, enabledWhenEmpty: true),
            T(id: Tab.headers.rawValue, group: .core, hasContent: c.headers > 0, enabledWhenEmpty: true),
            T(id: Tab.body.rawValue, group: .core, hasContent: c.hasBody, enabledWhenEmpty: true),
            T(id: Tab.auth.rawValue, group: .core, hasContent: c.hasAuth, enabledWhenEmpty: true),
            T(id: Tab.cookies.rawValue, group: .core, hasContent: c.cookies > 0, emptyHint: "No cookies are sent to this URL"),
            T(id: Tab.jwt.rawValue, group: .dynamic, hasContent: c.jwtSignal != .none, hiddenWhenEmpty: true,
              indicator: c.jwtSignal.indicator),
            T(id: Tab.scripts.rawValue, group: .dynamic, hasContent: c.scripts > 0, enabledWhenEmpty: true),
            T(id: Tab.data.rawValue, group: .dynamic, hasContent: c.hasData, enabledWhenEmpty: true),
            T(id: Tab.tests.rawValue, group: .dynamic, hasContent: c.tests != .none, enabledWhenEmpty: true, indicator: testsSignal),
        ]
    }

    /// VoiceOver detail and section subtitle ("3 headers"): counts live here, not in the labels.
    public static func countText(_ tab: Tab, _ c: Content) -> String? {
        func n(_ count: Int, _ one: String, _ many: String) -> String? { count == 0 ? nil : count == 1 ? "1 \(one)" : "\(count) \(many)" }
        return switch tab {
        case .params: n(c.params, "parameter", "parameters")
        case .headers: n(c.headers, "header", "headers")
        case .cookies: n(c.cookies, "cookie", "cookies")
        case .scripts: n(c.scripts, "script", "scripts")
        default: nil
        }
    }
}

// MARK: - JWT signal

/// Whether tokens are present and how fresh they are (red: expired, amber: under 5 minutes).
public enum JWTSignal: Sendable, Hashable {
    case none, valid, expiringSoon, expired

    public init(tokens: [String], now: Date = Date()) {
        let jwts = tokens.compactMap { try? JWT($0) }
        if tokens.isEmpty { self = .none; return }
        if jwts.contains(where: { if case .expired = $0.timeValidity(now: now) { true } else { false } }) { self = .expired; return }
        if jwts.contains(where: { ($0.expiresAt?.timeIntervalSince(now) ?? .infinity) < 300 }) { self = .expiringSoon; return }
        self = .valid
    }

    public var indicator: TabBarModel.Indicator? {
        switch self {
        case .expired: .red
        case .expiringSoon: .amber
        case .none, .valid: nil
        }
    }
}

// MARK: - JWTs in an outgoing request

/// A JWT the request carries, and where.
public struct OutgoingJWT: Sendable, Hashable, Identifiable {
    public enum Location: Sendable, Hashable {
        case bearer
        case header(String)
        case cookie(String)
        case query(String)
        case body(String)
    }

    public var token: String
    public var location: Location
    public var id: String { token }

    public var locationText: String {
        switch location {
        case .bearer: "Authorization: Bearer"
        case .header(let n): "header \(n)"
        case .cookie(let n): "cookie \(n)"
        case .query(let n): "query parameter \(n)"
        case .body(let n): "body field \(n)"
        }
    }

    /// Tokens in the resolved request: the Bearer value first, then other headers (cookies
    /// split per pair), query parameters and the top-level fields of a JSON body. Each token is
    /// listed once, at its first place.
    public static func find(headers: [(name: String, value: String)], query: [(name: String, value: String)], body: String?) -> [OutgoingJWT] {
        var out: [OutgoingJWT] = []
        var seen = Set<String>()
        func add(_ token: String, _ location: Location) {
            guard seen.insert(token).inserted else { return }
            out.append(OutgoingJWT(token: token, location: location))
        }
        for h in headers where h.name.caseInsensitiveCompare("Authorization") == .orderedSame {
            let parts = h.value.split(separator: " ", maxSplits: 1).map(String.init)
            if parts.count == 2, parts[0].caseInsensitiveCompare("Bearer") == .orderedSame {
                let token = parts[1].trimmingCharacters(in: .whitespaces)
                if JWT.looksLikeJWT(token) { add(token, .bearer) }
            }
        }
        for h in headers where h.name.caseInsensitiveCompare("Authorization") != .orderedSame {
            if h.name.caseInsensitiveCompare("Cookie") == .orderedSame {
                for pair in h.value.split(separator: ";") {
                    let kv = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    if kv.count == 2, JWT.looksLikeJWT(kv[1]) { add(kv[1], .cookie(kv[0])) }
                }
            } else {
                for token in JWT.candidates(in: h.value) { add(token, .header(h.name)) }
            }
        }
        for q in query {
            let value = q.value.removingPercentEncoding ?? q.value
            if JWT.looksLikeJWT(value) { add(value, .query(q.name)) }
        }
        if let body, let data = body.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in object.keys.sorted() {
                if let s = object[key] as? String, JWT.looksLikeJWT(s) { add(s, .body(key)) }
            }
        }
        return out
    }
}

// MARK: - Auth tab

/// The request's authentication as the Auth tab shows it, read from its headers and tags.
public enum RequestAuth: Sendable, Hashable {
    /// No auth of its own ("Inherit"): nothing in the request's text.
    case none
    /// `# @no-auth`: explicitly none. A plain comment to JetBrains; Teapot sends no auth either way.
    case disabled
    case bearer(token: String)
    /// JetBrains' plain form `Basic user password` (written as typed, encoded when sent).
    case basic(username: String, password: String)
    case digest(username: String, password: String)
    case apiKey(header: String, value: String)
    /// `Bearer {{$auth.token("id")}}` (or `$auth.idToken`): an auth profile.
    case profile(id: String)
    /// `# @oauth1 consumerKey=… …` (Teapot): the request is signed when sent.
    case oauth1([AuthTagPair])
    /// `# @aws-sigv4 accessKey=… …` (Teapot): the request is signed when sent.
    case awsSigV4([AuthTagPair])
    /// Set up in a way the tab does not edit (encoded Basic, several Authorization headers, …).
    case readOnly(String)

    public enum Kind: String, CaseIterable, Sendable, Identifiable {
        case none = "Inherit", disabled = "No auth", bearer = "Bearer", apiKey = "API key", basic = "Basic", digest = "Digest"
        case profile = "OAuth 2.0 / OpenID Connect"
        case oauth1 = "OAuth 1.0a", awsSigV4 = "AWS Signature V4"
        public var id: String { rawValue }
    }

    /// The tags of `.oauth1` and `.awsSigV4`.
    public static let oauth1Tag = "oauth1"
    public static let sigV4Tag = "aws-sigv4"

    /// The tag of `.disabled`.
    public static let noAuthTag = "no-auth"

    public var kind: Kind? {
        switch self {
        case .none: Kind.none
        case .disabled: .disabled
        case .bearer: .bearer
        case .basic: .basic
        case .digest: .digest
        case .apiKey: .apiKey
        case .profile: .profile
        case .oauth1: .oauth1
        case .awsSigV4: .awsSigV4
        case .readOnly: nil
        }
    }

    /// Header names treated as an API key.
    public static let apiKeyHeaders: Set<String> = ["x-api-key", "api-key", "apikey", "x-apikey", "x-auth-token"]

    /// From the form's headers and the request's `# @tags`.
    public init(headers: [RequestForm.Field], tags: [String: String] = [:]) {
        if tags[Self.oauth1Tag] != nil, tags[Self.sigV4Tag] != nil {
            self = .readOnly("both # @oauth1 and # @aws-sigv4")
            return
        }
        if let tag = tags[Self.oauth1Tag] {
            let pairs = AuthTagPair.parse(tag)
            var unknown: [String] = []
            _ = OAuth1Parameters(pairs: pairs.map { ($0.key, $0.value) }, unknown: &unknown)
            self = unknown.isEmpty ? .oauth1(pairs) : .readOnly("# @oauth1 with \(unknown.joined(separator: ", "))")
            return
        }
        if let tag = tags[Self.sigV4Tag] {
            let pairs = AuthTagPair.parse(tag)
            var unknown: [String] = []
            _ = AWSSigV4Parameters(pairs: pairs.map { ($0.key, $0.value) }, unknown: &unknown)
            self = unknown.isEmpty ? .awsSigV4(pairs) : .readOnly("# @aws-sigv4 with \(unknown.joined(separator: ", "))")
            return
        }
        let auths = headers.filter { $0.name.caseInsensitiveCompare("Authorization") == .orderedSame }
        if auths.count > 1 { self = .readOnly("more than one Authorization header"); return }
        if let a = auths.first {
            self = Self.parse(a.value)
            return
        }
        let keys = headers.filter { Self.apiKeyHeaders.contains($0.name.lowercased()) }
        if keys.count == 1, let k = keys.first { self = .apiKey(header: k.name, value: k.value); return }
        self = tags[Self.noAuthTag] != nil ? .disabled : .none
    }

    static func parse(_ value: String) -> RequestAuth {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let scheme = parts.first else { return .readOnly("an empty Authorization header") }
        switch scheme.lowercased() {
        case "bearer":
            let token = String(trimmed.dropFirst(scheme.count)).trimmingCharacters(in: .whitespaces)
            if let id = profileID(in: token) { return .profile(id: id) }
            return .bearer(token: token)
        case "basic":
            if parts.count == 3 { return .basic(username: parts[1], password: parts[2]) }
            return .readOnly("Basic with an encoded value")
        case "digest":
            if parts.count == 3 { return .digest(username: parts[1], password: parts[2]) }
            return .readOnly("Digest with parameters")
        default:
            return .readOnly("\(scheme) authorization")
        }
    }

    /// `{{$auth.token("kettle")}}` → `kettle` (also `$auth.idToken`, single quotes).
    static func profileID(in value: String) -> String? {
        let pattern = #"^\{\{\s*\$auth\.(?:token|idToken)\(\s*["']([^"']+)["']\s*\)\s*\}\}$"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = value as NSString
        guard let m = re.firstMatch(in: value, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    /// The header this auth writes (nil: none).
    public var header: (name: String, value: String)? {
        switch self {
        case .none, .disabled, .readOnly, .oauth1, .awsSigV4: nil
        case .bearer(let t): ("Authorization", "Bearer \(t)")
        case .basic(let u, let p): ("Authorization", "Basic \(u) \(p)")
        case .digest(let u, let p): ("Authorization", "Digest \(u) \(p)")
        case .apiKey(let h, let v): (h, v)
        case .profile(let id): ("Authorization", "Bearer {{$auth.token(\"\(id)\")}}")
        }
    }

    /// Form edits from the request's current headers to `self`: the existing auth header is
    /// changed in place when the name stays, otherwise removed and the new one added after the
    /// other headers; `# @no-auth` added for `.disabled` and removed otherwise. Nothing for
    /// read-only auth.
    public func edits(from headers: [RequestForm.Field], tags: [String: String] = [:]) -> [RequestFormEdit] {
        if case .readOnly = self { return [] }
        let current = RequestAuth(headers: headers, tags: tags)
        if case .readOnly = current { return [] }
        let hasTag = tags[Self.noAuthTag] != nil
        var tagEdits: [RequestFormEdit] = switch (self == .disabled, hasTag) {
        case (true, false): [.addTag(Self.noAuthTag)]
        case (false, true): [.removeTag(Self.noAuthTag)]
        default: []
        }
        // Signing directives: written as one `# @tag key=value …` line, removed otherwise.
        for (tag, pairs) in [(Self.oauth1Tag, signingPairs(oauth: true)), (Self.sigV4Tag, signingPairs(oauth: false))] {
            if let pairs {
                let value = AuthTagParser.format(pairs.map { ($0.key, $0.value) })
                // Compared as parsed pairs: a line written differently but meaning the same stays as it is.
                if tags[tag].map(AuthTagPair.parse) != pairs { tagEdits.append(.setTag(tag, value)) }
            } else if tags[tag] != nil {
                tagEdits.append(.removeTag(tag))
            }
        }
        return headerEdits(from: headers, current: current) + tagEdits
    }

    private func signingPairs(oauth: Bool) -> [AuthTagPair]? {
        switch self {
        case .oauth1(let p) where oauth: p
        case .awsSigV4(let p) where !oauth: p
        default: nil
        }
    }

    /// A new OAuth 1.0a setup with `{{variables}}` to fill in.
    public static let oauth1Template = RequestAuth.oauth1([
        .init("consumerKey", "{{consumerKey}}"), .init("consumerSecret", "{{consumerSecret}}"),
        .init("token", "{{oauthToken}}"), .init("tokenSecret", "{{oauthTokenSecret}}"),
    ])

    /// A new AWS Signature V4 setup with `{{variables}}` to fill in.
    public static let sigV4Template = RequestAuth.awsSigV4([
        .init("accessKey", "{{awsAccessKey}}"), .init("secretKey", "{{awsSecretKey}}"),
        .init("region", "us-east-1"), .init("service", "execute-api"),
    ])

    private func headerEdits(from headers: [RequestForm.Field], current: RequestAuth) -> [RequestFormEdit] {
        let authorization = headers.firstIndex { $0.name.caseInsensitiveCompare("Authorization") == .orderedSame }
        let currentIndex: Int? = switch current {
        case .none, .disabled, .readOnly: nil
        // A signing directive with an Authorization header left in the request (the signer
        // replaces it when sent): a new header scheme takes that header over, not a second one.
        case .oauth1, .awsSigV4: authorization
        case .apiKey(let name, _): headers.firstIndex { $0.name == name }
        default: headers.firstIndex { $0.name.caseInsensitiveCompare("Authorization") == .orderedSame }
        }
        switch (currentIndex, header) {
        case (nil, nil):
            return []
        case (nil, let new?):
            return [.addHeader(name: new.name, value: new.value)]
        case (let i?, nil):
            // To a signing directive: the old header is commented out (kept, not sent), so the
            // switch leaves a trace and is easy to undo; otherwise removed.
            switch self {
            case .oauth1, .awsSigV4: return [.disableHeader(i)]
            default: return [.removeHeader(i)]
            }
        case (let i?, let new?):
            if headers[i].name.caseInsensitiveCompare(new.name) == .orderedSame {
                return headers[i].value == new.value ? [] : [.headerValue(i, new.value)]
            }
            return [.removeHeader(i), .addHeader(name: new.name, value: new.value)]
        }
    }
}

/// One `key=value` of a `# @oauth1` / `# @aws-sigv4` line, as written (keys keep their spelling).
public struct AuthTagPair: Hashable, Sendable {
    public var key: String
    public var value: String

    public init(_ key: String, _ value: String) {
        self.key = key
        self.value = value
    }

    public static func parse(_ tag: String) -> [AuthTagPair] {
        AuthTagParser.pairs(tag).map { AuthTagPair($0.key, $0.value) }
    }

    /// Spellings of the same parameter (`consumerKey`, `consumer_key`).
    static let aliases: [[String]] = [
        ["consumerkey", "consumer_key"], ["consumersecret", "consumer_secret"], ["token", "accesstoken"],
        ["tokensecret", "token_secret"], ["signaturemethod", "signature_method", "method"], ["in", "placement"],
        ["accesskey", "access_key", "accesskeyid"], ["secretkey", "secret_key", "secretaccesskey"],
        ["sessiontoken", "session_token"],
    ]

    static func same(_ a: String, _ b: String) -> Bool {
        let a = a.lowercased(), b = b.lowercased()
        if a == b { return true }
        return aliases.contains { $0.contains(a) && $0.contains(b) }
    }
}

extension Array where Element == AuthTagPair {
    /// The value of `key` (or one of its spellings).
    public func value(_ key: String) -> String? { first { AuthTagPair.same($0.key, key) }?.value }

    /// `key` set to `value` in place (or appended); an empty value removes optional keys.
    public func setting(_ key: String, _ value: String, removeWhenEmpty: Bool = false) -> [AuthTagPair] {
        var out = self
        if let i = out.firstIndex(where: { AuthTagPair.same($0.key, key) }) {
            if value.isEmpty, removeWhenEmpty { out.remove(at: i) } else { out[i].value = value }
        } else if !(value.isEmpty && removeWhenEmpty) {
            out.append(AuthTagPair(key, value))
        }
        return out
    }
}

// MARK: - Scripts tab

/// Edits the request's inline pre-request (`< {% %}`) and response handler (`> {% %}`) scripts
/// in place: only the code lines change. A block that is not in the plain multi-line shape
/// (`< {%` alone on its line … `%}` alone on its line), a file script or several blocks of one
/// kind are shown read-only.
public enum RequestScriptEditor {
    public enum State: Sendable, Hashable {
        case empty
        case editable(String)
        case readOnly(String, reason: String)
    }

    public static func state(_ kind: RequestScript.Kind, request: HTTPRequestDefinition, text: String) -> State {
        let scripts = kind == .preRequest ? request.preRequestScripts : request.responseHandlers
        guard !scripts.isEmpty else { return .empty }
        let all = scripts.map { script -> String in
            switch script.source {
            case .inline(let code): code
            case .file(let path): (kind == .preRequest ? "< " : "> ") + path
            }
        }.joined(separator: "\n")
        guard scripts.count == 1, let script = scripts.first else {
            return .readOnly(all, reason: "The request has \(scripts.count) \(kind == .preRequest ? "pre-request scripts" : "response handlers").")
        }
        if case .file(let path) = script.source { return .readOnly(all, reason: "The script is in \(path).") }
        guard let code = codeLines(script, in: SourceText(text)) else {
            return .readOnly(all, reason: "Only a block with `{%` and `%}` on lines of their own is edited here.")
        }
        return .editable(code)
    }

    /// The code between the marker lines, as written (nil: not the plain multi-line shape).
    static func codeLines(_ script: RequestScript, in source: SourceText) -> String? {
        let start = script.range.startLine, end = script.range.endLine
        guard end > start, end <= source.lineCount else { return nil }
        let open = source.substring(source.offset(line: start)..<source.contentEnd(line: start)).trimmingCharacters(in: .whitespaces)
        let close = source.substring(source.offset(line: end)..<source.contentEnd(line: end)).trimmingCharacters(in: .whitespaces)
        guard open == "< {%" || open == "> {%" || open == "<{%" || open == ">{%", close == "%}" else { return nil }
        if end == start + 1 { return "" }
        return source.substring(source.offset(line: start + 1)..<source.contentEnd(line: end - 1))
    }

    public enum EditError: Error, Equatable, CustomStringConvertible {
        case requestNotFound(Int)
        case notEditable
        public var description: String {
            switch self {
            case .requestNotFound(let i): "Request \(i + 1) is no longer in the file."
            case .notEditable: "This script is edited in the .http text."
            }
        }
    }

    /// The text with the script of `kind` set to `code`: the code lines replaced, a new block
    /// added (pre-request before the request line, handler after the request's last line), or
    /// the block removed when `code` is empty.
    public static func set(_ kind: RequestScript.Kind, to code: String, requestIndex: Int, in text: String) throws -> String {
        let file = HTTPFileParser().parse(text)
        guard let request = file.requests.first(where: { $0.index == requestIndex }) else { throw EditError.requestNotFound(requestIndex) }
        let source = SourceText(text)
        let nl = source.newline
        let newCode = source.normalizingNewlines(code)
        let isEmpty = code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch state(kind, request: request, text: text) {
        case .readOnly:
            throw EditError.notEditable
        case .editable(let old):
            guard let script = (kind == .preRequest ? request.preRequestScripts : request.responseHandlers).first else { throw EditError.notEditable }
            let start = script.range.startLine, end = script.range.endLine
            if isEmpty {
                // The whole block goes, with the line terminator of its last line.
                let range = source.wholeLineRange(start).lowerBound..<source.wholeLineRange(end).upperBound
                return try source.applying([.delete(range)])
            }
            guard old != newCode else { return text }
            if end == start + 1 {
                return try source.applying([.insert(newCode + nl, at: source.offset(line: end))])
            }
            let range = source.offset(line: start + 1)..<source.contentEnd(line: end - 1)
            return try source.applying([TextPatch(range: range, replacement: newCode)])
        case .empty:
            if isEmpty { return text }
            if kind == .preRequest {
                let at = source.offset(line: request.requestLineRange.startLine)
                return try source.applying([.insert("< {%" + nl + newCode + nl + "%}" + nl, at: at)])
            }
            // After the last non-blank line of the request.
            var last = min(request.range.endLine, source.lineCount)
            while last > request.requestLineRange.startLine,
                  source.substring(source.offset(line: last)..<source.contentEnd(line: last)).trimmingCharacters(in: .whitespaces).isEmpty {
                last -= 1
            }
            let blank = request.body == nil ? "" : nl
            return try source.applying([.insert(nl + blank + "> {%" + nl + newCode + nl + "%}", at: source.contentEnd(line: last))])
        }
    }
}
