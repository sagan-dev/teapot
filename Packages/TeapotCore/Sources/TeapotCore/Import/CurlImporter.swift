import Foundation

/// Converts a `curl …` command line (bash/zsh or Windows `cmd` quoting, line continuations)
/// into a JetBrains `.http` request.
public enum CurlImporter {
    public struct Result: Sendable {
        public var request: ImportedRequest
        public var warnings: [String]
        /// The request as `.http` text.
        public var httpText: String { HTTPWriter.render(request) }
    }

    public enum CurlError: Error, Equatable, CustomStringConvertible {
        case notCurl
        case missingURL
        case unterminatedQuote

        public var description: String {
            switch self {
            case .notCurl: "The text is not a curl command"
            case .missingURL: "The curl command has no URL"
            case .unterminatedQuote: "Unterminated quote in the curl command"
            }
        }
    }

    public enum Shell: Sendable { case posix, windowsCmd }

    /// `curl …` / `curl.exe …` (after optional leading whitespace or a `$ ` prompt).
    public static func looksLikeCurl(_ text: String) -> Bool {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("$ ") { t.removeFirst(2) }
        let lower = t.lowercased()
        return lower.hasPrefix("curl ") || lower.hasPrefix("curl.exe ") || lower.hasPrefix("curl\t") || lower.hasPrefix("curl\\\n")
    }

    static func detectShell(_ text: String) -> Shell {
        if text.contains("^\n") || text.contains("^\r\n") || text.contains("^\"") { return .windowsCmd }
        return .posix
    }

    // MARK: Tokenizing

    static func tokenize(_ text: String, shell: Shell) throws -> [String] {
        switch shell {
        case .posix: try tokenizePOSIX(text)
        case .windowsCmd: try tokenizeCmd(text)
        }
    }

    static func tokenizePOSIX(_ text: String) throws -> [String] {
        var tokens: [String] = []
        var current = ""
        var inToken = false
        let chars = Array(text.replacingOccurrences(of: "\r\n", with: "\n"))
        var i = 0
        func flush() {
            if inToken { tokens.append(current) }
            current = ""
            inToken = false
        }
        while i < chars.count {
            let c = chars[i]
            switch c {
            case " ", "\t", "\n":
                flush()
                i += 1
            case "\\":
                if i + 1 < chars.count {
                    if chars[i + 1] == "\n" { i += 2; continue } // line continuation
                    current.append(chars[i + 1])
                    inToken = true
                    i += 2
                } else { i += 1 }
            case "'":
                inToken = true
                i += 1
                guard let end = chars[i...].firstIndex(of: "'") else { throw CurlError.unterminatedQuote }
                current += String(chars[i..<end])
                i = end + 1
            case "$" where i + 1 < chars.count && chars[i + 1] == "'":
                inToken = true
                i += 2
                var closed = false
                while i < chars.count {
                    let ch = chars[i]
                    if ch == "'" { closed = true; i += 1; break }
                    if ch == "\\", i + 1 < chars.count {
                        let n = chars[i + 1]
                        i += 2
                        switch n {
                        case "n": current.append("\n")
                        case "t": current.append("\t")
                        case "r": current.append("\r")
                        case "0": current.append("\0")
                        case "x", "u":
                            let maxLen = n == "x" ? 2 : 4
                            var hex = ""
                            while hex.count < maxLen, i < chars.count, chars[i].isHexDigit { hex.append(chars[i]); i += 1 }
                            if let v = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(v) { current.unicodeScalars.append(scalar) }
                        default: current.append(n)
                        }
                        continue
                    }
                    current.append(ch)
                    i += 1
                }
                if !closed { throw CurlError.unterminatedQuote }
            case "\"":
                inToken = true
                i += 1
                var closed = false
                while i < chars.count {
                    let ch = chars[i]
                    if ch == "\"" { closed = true; i += 1; break }
                    if ch == "\\", i + 1 < chars.count, "\"\\$`\n".contains(chars[i + 1]) {
                        if chars[i + 1] != "\n" { current.append(chars[i + 1]) }
                        i += 2
                        continue
                    }
                    current.append(ch)
                    i += 1
                }
                if !closed { throw CurlError.unterminatedQuote }
            default:
                current.append(c)
                inToken = true
                i += 1
            }
        }
        flush()
        return tokens
    }

    /// `cmd.exe`: `^` escapes the next character (and `^` + newline continues the line),
    /// then the C runtime splits arguments (`"` groups, `\"` is a quote, `""` inside quotes is a quote).
    static func tokenizeCmd(_ text: String) throws -> [String] {
        var unescaped = ""
        let chars = Array(text.replacingOccurrences(of: "\r\n", with: "\n"))
        var i = 0
        while i < chars.count {
            if chars[i] == "^", i + 1 < chars.count {
                if chars[i + 1] != "\n" { unescaped.append(chars[i + 1]) }
                i += 2
                continue
            }
            unescaped.append(chars[i])
            i += 1
        }
        var tokens: [String] = []
        var current = ""
        var inToken = false
        var inQuotes = false
        let cs = Array(unescaped)
        i = 0
        while i < cs.count {
            let c = cs[i]
            if c == "\\" {
                var n = 0
                while i < cs.count, cs[i] == "\\" { n += 1; i += 1 }
                if i < cs.count, cs[i] == "\"" {
                    current += String(repeating: "\\", count: n / 2)
                    if n % 2 == 1 { current.append("\""); i += 1 }
                } else {
                    current += String(repeating: "\\", count: n)
                }
                inToken = true
                continue
            }
            if c == "\"" {
                if inQuotes, i + 1 < cs.count, cs[i + 1] == "\"" { current.append("\""); i += 2; continue }
                inQuotes.toggle()
                inToken = true
                i += 1
                continue
            }
            if !inQuotes, c == " " || c == "\t" || c == "\n" {
                if inToken { tokens.append(current) }
                current = ""
                inToken = false
                i += 1
                continue
            }
            current.append(c)
            inToken = true
            i += 1
        }
        if inQuotes { throw CurlError.unterminatedQuote }
        if inToken { tokens.append(current) }
        return tokens
    }

    // MARK: Options

    private static let withArgument: Set<String> = [
        "-X", "--request", "-H", "--header", "-d", "--data", "--data-raw", "--data-binary", "--data-ascii", "--data-urlencode",
        "--json", "-F", "--form", "--form-string", "-u", "--user", "-b", "--cookie", "-A", "--user-agent", "-e", "--referer",
        "--url", "-o", "--output", "-c", "--cookie-jar", "-m", "--max-time", "--connect-timeout", "-x", "--proxy", "-U",
        "--proxy-user", "--cacert", "--capath", "--cert", "-E", "--key", "--cert-type", "--key-type", "-w", "--write-out",
        "-T", "--upload-file", "-r", "--range", "--retry", "--retry-delay", "--resolve", "-K", "--config", "--oauth2-bearer",
        "--max-redirs", "--interface", "--limit-rate", "-y", "-Y", "--speed-time", "--speed-limit", "--trace", "--trace-ascii",
        "--dump-header", "-D", "--proto", "--proto-redir", "--aws-sigv4", "--pass", "--ciphers", "--tls-max", "--noproxy",
        "--variable", "--expand-url", "--expand-data", "--expand-header",
    ]
    private static let shortWithArgument: Set<Character> = ["X", "H", "d", "F", "u", "b", "A", "e", "o", "c", "m", "x", "U", "E", "w", "T", "r", "K", "y", "Y", "D"]

    public static func parse(_ command: String) throws -> Result {
        var text = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("$ ") { text.removeFirst(2) }
        var tokens = try tokenize(text, shell: detectShell(text))
        guard let first = tokens.first, ["curl", "curl.exe"].contains(first.lowercased()) else { throw CurlError.notCurl }
        tokens.removeFirst()

        // Expand short option clusters (`-sSL`, `-XPOST`, `-HAccept: x`).
        var args: [String] = []
        for t in tokens {
            guard t.hasPrefix("-"), !t.hasPrefix("--"), t.count > 2 else { args.append(t); continue }
            let opts = Array(t.dropFirst())
            var k = 0
            while k < opts.count {
                let o = opts[k]
                if shortWithArgument.contains(o) {
                    args.append("-\(o)")
                    let rest = String(opts[(k + 1)...])
                    if !rest.isEmpty { args.append(rest) }
                    break
                }
                args.append("-\(o)")
                k += 1
            }
        }

        var warnings: [String] = []
        var method: String?
        var url: String?
        var headers: [ImportedRequest.Header] = []
        var dataParts: [String] = []
        var dataFile: String?
        var dataIsJSON = false
        var formParts: [(name: String, value: String, isFile: Bool, type: String?, filename: String?)] = []
        var getMode = false
        var head = false
        var user: String?
        var insecure = false
        var bearer: String?
        var timeoutTag: Int?
        var digest = false
        var awsSigV4: String?

        var i = 0
        func next() -> String? {
            i += 1
            return i < args.count ? args[i] : nil
        }
        while i < args.count {
            let a = args[i]
            defer { i += 1 }
            if !a.hasPrefix("-") || a == "-" {
                if url == nil { url = a } else { warnings.append("Ignored extra argument: \(a)") }
                continue
            }
            switch a {
            case "-X", "--request": method = next()?.uppercased()
            case "-H", "--header":
                guard let h = next() else { break }
                if let colon = h.firstIndex(of: ":") {
                    let name = h[..<colon].trimmingCharacters(in: .whitespaces)
                    let value = h[h.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if !value.isEmpty { headers.append(.init(name: name, value: value)) }
                } else if h.hasSuffix(";") {
                    headers.append(.init(name: String(h.dropLast()), value: ""))
                } else if h.hasPrefix("@") {
                    warnings.append("Headers from a file (\(h)) are not imported")
                }
            case "-d", "--data", "--data-ascii", "--data-binary", "--data-raw", "--json":
                guard let d = next() else { break }
                if a == "--json" {
                    dataIsJSON = true
                }
                if a != "--data-raw", d.hasPrefix("@") {
                    let path = String(d.dropFirst())
                    if path == "-" { warnings.append("Data from stdin (@-) cannot be imported") } else { dataFile = path }
                } else {
                    // `-d` strips newlines from files only; literal data is sent as given.
                    dataParts.append(d)
                }
            case "--data-urlencode":
                guard let d = next() else { break }
                dataParts.append(urlEncodeArgument(d, warnings: &warnings))
            case "-F", "--form", "--form-string":
                guard let f = next(), let eq = f.firstIndex(of: "=") else { break }
                let name = String(f[..<eq])
                var value = String(f[f.index(after: eq)...])
                var type: String?
                var filename: String?
                var isFile = false
                if a != "--form-string", value.hasPrefix("@") || value.hasPrefix("<") {
                    isFile = true
                    let attrs = value.dropFirst().components(separatedBy: ";")
                    value = attrs[0]
                    for attr in attrs.dropFirst() {
                        let kv = attr.split(separator: "=", maxSplits: 1).map(String.init)
                        guard kv.count == 2 else { continue }
                        if kv[0] == "type" { type = kv[1] }
                        if kv[0] == "filename" { filename = kv[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
                    }
                    if f.contains("=<") { filename = nil } // `<file`: contents as a plain field
                    else if filename == nil { filename = (value as NSString).lastPathComponent }
                } else if a != "--form-string", value.contains(";type=") {
                    let parts = value.components(separatedBy: ";type=")
                    value = parts[0]
                    type = parts[1]
                }
                formParts.append((name, value, isFile, type, filename))
            case "-u", "--user": user = next()
            case "-b", "--cookie":
                guard let c = next() else { break }
                if c.contains("=") {
                    headers.append(.init(name: "Cookie", value: c))
                } else {
                    warnings.append("Cookies from a file (-b \(c)) are not imported — Teapot's cookie jar sends stored cookies automatically")
                }
            case "-A", "--user-agent": if let v = next() { headers.append(.init(name: "User-Agent", value: v)) }
            case "-e", "--referer": if let v = next() { headers.append(.init(name: "Referer", value: v)) }
            case "--url": url = next()
            case "--oauth2-bearer": bearer = next()
            case "--digest": digest = true
            case "--basic": digest = false
            case "--aws-sigv4": awsSigV4 = next()
            case "-G", "--get": getMode = true
            case "-I", "--head": head = true
            case "-k", "--insecure": insecure = true
            case "-L", "--location", "--compressed", "-s", "--silent", "-S", "--show-error", "-v", "--verbose", "-i", "--include",
                 "-f", "--fail", "--fail-with-body", "-N", "--no-buffer", "--http1.1", "--http2", "--http2-prior-knowledge", "--http1.0",
                 "-0", "--globoff", "-g", "-#", "--progress-bar", "--location-trusted", "-O", "--remote-name", "-J", "--remote-header-name",
                 "-Z", "--parallel", "-q", "--disable", "--tr-encoding", "--raw", "--no-keepalive", "--tcp-nodelay", "--ipv4", "-4",
                 "--ipv6", "-6", "--path-as-is", "--ssl-no-revoke", "--styled-output", "--no-progress-meter":
                break
            case "-x", "--proxy", "-U", "--proxy-user":
                _ = next()
                warnings.append("Proxy options are not imported — set a proxy for the environment in Network Settings")
            case "--cacert", "--capath", "--cert", "-E", "--key", "--cert-type", "--key-type":
                let v = next() ?? ""
                warnings.append("\(a) \(v): configure certificates with SSLConfiguration in http-client.private.env.json")
            case "-m", "--max-time":
                if let v = next(), let seconds = Double(v) { timeoutTag = Int(seconds.rounded(.up)) }
            default:
                if withArgument.contains(a) { _ = next(); warnings.append("Ignored option \(a)") } else {
                    warnings.append("Ignored unknown option \(a)")
                }
            }
        }
        guard var finalURL = url else { throw CurlError.missingURL }

        var body: String?
        let joinedData = dataParts.joined(separator: "&")
        if getMode, !dataParts.isEmpty {
            finalURL += (finalURL.contains("?") ? "&" : "?") + joinedData
        } else if let dataFile {
            body = (joinedData.isEmpty ? "" : joinedData + "\n") + "< " + (dataFile.hasPrefix("/") || dataFile.hasPrefix(".") ? dataFile : "./" + dataFile)
        } else if !dataParts.isEmpty {
            body = joinedData
        }
        if !formParts.isEmpty {
            let boundary = "WebAppBoundary"
            var lines: [String] = []
            for p in formParts {
                lines.append("--\(boundary)")
                var disposition = "Content-Disposition: form-data; name=\"\(p.name)\""
                if let fn = p.filename { disposition += "; filename=\"\(fn)\"" }
                lines.append(disposition)
                if let t = p.type { lines.append("Content-Type: \(t)") }
                lines.append("")
                if p.isFile {
                    lines.append("< " + (p.value.hasPrefix("/") || p.value.hasPrefix(".") || p.value.hasPrefix("~") ? p.value : "./" + p.value))
                } else {
                    lines.append(p.value)
                }
            }
            lines.append("--\(boundary)--")
            body = lines.joined(separator: "\n")
            headers.removeAll { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }
            headers.append(.init(name: "Content-Type", value: "multipart/form-data; boundary=\(boundary)"))
        }
        let hasBody = body != nil
        let resolvedMethod = method ?? (head ? "HEAD" : (getMode ? "GET" : (hasBody ? "POST" : "GET")))

        if hasBody, formParts.isEmpty, !headers.contains(where: { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }) {
            headers.append(.init(name: "Content-Type", value: dataIsJSON ? "application/json" : "application/x-www-form-urlencoded"))
        }
        if dataIsJSON, !headers.contains(where: { $0.name.caseInsensitiveCompare("Accept") == .orderedSame }) {
            headers.append(.init(name: "Accept", value: "application/json"))
        }
        var awsTag: String?
        if let provider = awsSigV4 {
            // `--aws-sigv4 "aws:amz:region:service"` with `-u accessKey:secretKey`.
            let fields = provider.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            let keys = (user ?? "").split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            var pairs = [("accessKey", keys.first ?? ""), ("secretKey", keys.count > 1 ? keys[1] : "")]
            pairs.append(("region", fields.count > 2 && !fields[2].isEmpty ? fields[2] : "us-east-1"))
            pairs.append(("service", fields.count > 3 ? fields[3] : ""))
            if fields.count < 4 { warnings.append("--aws-sigv4 \(provider): region / service not given — fill them in the @aws-sigv4 line") }
            awsTag = "aws-sigv4 " + AuthTagParser.format(pairs)
            user = nil
        }
        if let user, digest {
            let parts = user.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2, !parts[0].contains(" "), !parts[1].contains(" ") {
                headers.append(.init(name: "Authorization", value: "Digest \(parts[0]) \(parts[1])"))
            } else {
                warnings.append("--digest with a user name or password containing spaces is not imported")
            }
        } else if let user {
            let parts = user.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2, !parts[0].contains(" "), !parts[1].contains(" ") {
                headers.append(.init(name: "Authorization", value: "Basic \(parts[0]) \(parts[1])"))
            } else {
                headers.append(.init(name: "Authorization", value: "Basic " + Data(user.utf8).base64EncodedString()))
            }
        }
        if let bearer { headers.append(.init(name: "Authorization", value: "Bearer \(bearer)")) }

        var request = ImportedRequest(method: resolvedMethod, url: finalURL)
        request.headers = headers
        request.body = body
        if insecure {
            request.comments.append("curl -k: TLS verification was disabled. Turn it off for this environment in Network Settings")
            request.comments.append("(SSLConfiguration.verifyHostCertificate = false) only for test servers.")
            warnings.append("-k / --insecure is not per request in .http files: use verifyHostCertificate=false for the environment")
        }
        if let t = timeoutTag { request.tags.append("timeout \(t)") }
        if let awsTag { request.tags.append(awsTag) }
        return Result(request: request, warnings: warnings)
    }

    /// `--data-urlencode` forms: `content`, `=content`, `name=content`, `@file`, `name@file`.
    static func urlEncodeArgument(_ arg: String, warnings: inout [String]) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s }
        if let eq = arg.firstIndex(of: "=") {
            let name = String(arg[..<eq])
            let content = String(arg[arg.index(after: eq)...])
            if name.contains("@") { warnings.append("--data-urlencode with a file (\(arg)) is not imported") }
            return name.isEmpty ? enc(content) : "\(name)=\(enc(content))"
        }
        if arg.contains("@") {
            warnings.append("--data-urlencode with a file (\(arg)) is not imported")
            return ""
        }
        return enc(arg)
    }
}
