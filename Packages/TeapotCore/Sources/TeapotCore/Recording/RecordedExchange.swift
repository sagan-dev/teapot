import Foundation

/// One request (and its response, when known) of a recorded browser flow: an entry of a HAR
/// file or one command of a "Copy all as cURL" paste. Input of the recording pipeline
/// (filter → correlation → `.http` scenario).
public struct RecordedExchange: Hashable, Sendable, Identifiable {
    public struct Header: Hashable, Sendable {
        public var name: String
        public var value: String
        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    /// A field of a form body as listed by the HAR `postData.params` (multipart file parts
    /// carry `fileName`).
    public struct FormParam: Hashable, Sendable {
        public var name: String
        public var value: String
        public var fileName: String?
        public var contentType: String?
        public init(name: String, value: String, fileName: String? = nil, contentType: String? = nil) {
            self.name = name
            self.value = value
            self.fileName = fileName
            self.contentType = contentType
        }
    }

    public enum Origin: String, Sendable, Hashable { case har, curl }

    /// Position in the source (0-based), stable across filtering.
    public var id: Int
    public var origin: Origin = .har
    public var startedAt: Date?
    public var method: String
    public var url: String
    public var requestHeaders: [Header] = []
    /// Request body text (nil when there is none or it is binary).
    public var requestBody: String?
    public var requestMimeType: String?
    public var formParams: [FormParam] = []
    /// The body is already written in `.http` syntax (cURL `-F` parts with `< ./file` lines).
    public var bodyIsHTTPText = false
    public var response: RecordedResponse?
    /// Chrome's `_resourceType` (`xhr`, `fetch`, `document`, `script`, `image`, `preflight`, …).
    public var resourceType: String?
    /// Served from the browser cache (Chrome `_fromCache`).
    public var fromCache = false
    /// Answered by a service worker (Chrome `response._fetchedViaServiceWorker`).
    public var viaServiceWorker = false

    public init(id: Int, method: String, url: String) {
        self.id = id
        self.method = method
        self.url = url
    }

    public func requestHeader(_ name: String) -> String? {
        requestHeaders.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// `host[:port]` of the URL (lowercased), or nil for URLs without a host.
    public var hostKey: String? { Self.hostKey(of: url) }

    static func hostKey(of url: String) -> String? {
        guard let c = URLComponents(string: url), let host = c.host?.lowercased(), !host.isEmpty else { return nil }
        return c.port.map { "\(host):\($0)" } ?? host
    }

    /// `scheme://host[:port]`.
    public var originURL: String? { Self.originURL(of: url) }

    static func originURL(of url: String) -> String? {
        guard let c = URLComponents(string: url), let scheme = c.scheme, let host = c.host, !host.isEmpty else { return nil }
        return "\(scheme.lowercased())://\(host.lowercased())" + (c.port.map { ":\($0)" } ?? "")
    }

    /// Request content type (header first, then the HAR `postData.mimeType`).
    public var contentType: String? {
        requestHeader("Content-Type") ?? requestMimeType
    }
}

public struct RecordedResponse: Hashable, Sendable {
    public var status: Int
    public var statusText: String
    public var headers: [RecordedExchange.Header]
    public var mimeType: String?
    /// Body text (nil when the export left it out or it is binary).
    public var body: String?

    public init(status: Int, statusText: String = "", headers: [RecordedExchange.Header] = [], mimeType: String? = nil, body: String? = nil) {
        self.status = status
        self.statusText = statusText
        self.headers = headers
        self.mimeType = mimeType
        self.body = body
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    public var isJSON: Bool { MimeType.isJSON(mimeType ?? header("Content-Type")) }
}

enum MimeType {
    static func essence(_ type: String?) -> String {
        (type ?? "").split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
    }

    static func isJSON(_ type: String?) -> Bool {
        let e = essence(type)
        return e == "application/json" || e.hasSuffix("+json") || e == "text/json"
    }

    static func isTextual(_ type: String?) -> Bool {
        let e = essence(type)
        if e.isEmpty { return true }
        return e.hasPrefix("text/") || isJSON(e) || e.hasSuffix("+xml") || e.hasSuffix("/xml")
            || e == "application/javascript" || e == "application/x-www-form-urlencoded" || e == "application/graphql"
    }
}

// MARK: - HAR

/// HAR 1.2 reader (Chrome, Safari, Firefox and Edge exports).
public enum HARParser {
    public struct Recording: Sendable {
        public var creator: String?
        public var exchanges: [RecordedExchange]
        public var warnings: [String]
    }

    public enum HARError: Error, Equatable, CustomStringConvertible {
        case notJSON
        case notHAR

        public var description: String {
            switch self {
            case .notJSON: "The file is not JSON"
            case .notHAR: "Not a HAR file (no log.entries)"
            }
        }
    }

    public static func looksLikeHAR(_ data: Data) -> Bool {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let log = root["log"] as? [String: Any] else { return false }
        return log["entries"] is [Any]
    }

    public static func parse(_ data: Data) throws -> Recording {
        guard let any = try? JSONSerialization.jsonObject(with: data) else { throw HARError.notJSON }
        guard let root = any as? [String: Any], let log = root["log"] as? [String: Any],
              let entries = log["entries"] as? [Any] else { throw HARError.notHAR }
        var warnings: [String] = []
        let creator = (log["creator"] as? [String: Any]).map { c in
            [c["name"] as? String, c["version"] as? String].compactMap { $0 }.joined(separator: " ")
        }
        var out: [RecordedExchange] = []
        for (i, item) in entries.enumerated() {
            guard let entry = item as? [String: Any], let req = entry["request"] as? [String: Any],
                  let url = req["url"] as? String else {
                warnings.append("Entry \(i + 1) has no request URL and was skipped")
                continue
            }
            var e = RecordedExchange(id: i, method: ((req["method"] as? String) ?? "GET").uppercased(), url: url)
            e.startedAt = (entry["startedDateTime"] as? String).flatMap(parseDate)
            e.requestHeaders = headers(req["headers"])
            e.resourceType = (entry["_resourceType"] as? String)?.lowercased()
            if let cache = entry["_fromCache"] as? String, !cache.isEmpty { e.fromCache = true }
            if let post = req["postData"] as? [String: Any] {
                e.requestMimeType = post["mimeType"] as? String
                if let text = post["text"] as? String, !text.isEmpty {
                    if (post["encoding"] as? String) == "base64" {
                        e.requestBody = Data(base64Encoded: text).flatMap { String(data: $0, encoding: .utf8) }
                    } else {
                        e.requestBody = text
                    }
                }
                for case let p as [String: Any] in post["params"] as? [Any] ?? [] {
                    guard let name = p["name"] as? String else { continue }
                    e.formParams.append(.init(name: name, value: p["value"] as? String ?? "",
                                              fileName: (p["fileName"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                              contentType: p["contentType"] as? String))
                }
            }
            if let res = entry["response"] as? [String: Any] {
                let status = (res["status"] as? Int) ?? Int(res["status"] as? String ?? "") ?? 0
                var response = RecordedResponse(status: status, statusText: res["statusText"] as? String ?? "",
                                                headers: headers(res["headers"]))
                if let content = res["content"] as? [String: Any] {
                    response.mimeType = content["mimeType"] as? String
                    if let text = content["text"] as? String {
                        if (content["encoding"] as? String) == "base64" {
                            if MimeType.isTextual(response.mimeType) {
                                response.body = Data(base64Encoded: text).flatMap { String(data: $0, encoding: .utf8) }
                            }
                        } else {
                            response.body = text
                        }
                    }
                }
                if (res["_fetchedViaServiceWorker"] as? Bool) == true { e.viaServiceWorker = true }
                e.response = response
            }
            out.append(e)
        }
        // Chronological order (stable for equal start times).
        let sorted = out.enumerated().sorted { a, b in
            switch (a.element.startedAt, b.element.startedAt) {
            case let (x?, y?) where x != y: return x < y
            default: return a.offset < b.offset
            }
        }.map(\.element)
        return Recording(creator: creator, exchanges: sorted, warnings: warnings)
    }

    static func headers(_ v: Any?) -> [RecordedExchange.Header] {
        (v as? [Any] ?? []).compactMap { item in
            guard let h = item as? [String: Any], let name = h["name"] as? String else { return nil }
            return .init(name: name, value: h["value"] as? String ?? "")
        }
    }

    static func parseDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}

// MARK: - Several cURL commands

/// "Copy all as cURL" from browser DevTools (bash: commands joined with ` ;` lines, cmd:
/// ` &` lines) or any list of `curl` commands → recorded exchanges without responses.
public enum MultiCurlParser {
    /// The individual commands of `text` (each starting with `curl`), separators removed.
    public static func split(_ text: String) -> [String] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var commands: [String] = []
        var current: [String] = []
        var continues = false
        func flush() {
            var cmd = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            // Separators between commands: `;`, `&`, `&&` at the end.
            while let last = cmd.last, last == ";" || last == "&" {
                cmd.removeLast()
                cmd = cmd.trimmingCharacters(in: .whitespaces)
            }
            if !cmd.isEmpty { commands.append(cmd) }
            current = []
        }
        for line in lines {
            var t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("$ ") { t.removeFirst(2) }
            let startsCommand = t.lowercased().hasPrefix("curl ") || t.lowercased().hasPrefix("curl.exe ") || t.lowercased() == "curl"
            if startsCommand && !continues {
                flush()
                current.append(t)
            } else if !current.isEmpty {
                current.append(line)
            } else if !t.isEmpty {
                // Text before the first command (a prompt, a comment) is ignored.
            }
            let trimmedEnd = line.trimmingCharacters(in: .whitespaces)
            continues = trimmedEnd.hasSuffix("\\") || trimmedEnd.hasSuffix("^")
        }
        flush()
        return commands
    }

    /// True when `text` holds more than one `curl` command.
    public static func isMultiple(_ text: String) -> Bool { split(text).count > 1 }

    public static func parse(_ text: String) -> (exchanges: [RecordedExchange], warnings: [String]) {
        var out: [RecordedExchange] = []
        var warnings: [String] = []
        for (i, command) in split(text).enumerated() {
            do {
                let result = try CurlImporter.parse(command)
                let r = result.request
                var e = RecordedExchange(id: i, method: r.method, url: r.url)
                e.origin = .curl
                e.requestHeaders = r.headers.filter { !$0.disabled }.map { .init(name: $0.name, value: $0.value) }
                e.requestBody = r.body
                e.bodyIsHTTPText = MimeType.essence(r.header("Content-Type")).hasPrefix("multipart/") || (r.body?.contains("\n< ") ?? false)
                    || (r.body?.hasPrefix("< ") ?? false)
                out.append(e)
                warnings += result.warnings.map { "Command \(i + 1): \($0)" }
            } catch {
                warnings.append("Command \(i + 1) skipped: \(error)")
            }
        }
        return (out, warnings)
    }
}
