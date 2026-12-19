import Foundation

/// M13: the headers that go out without being written in the request: those URLSession and
/// `HTTPExecutor` add, the cookie jar's, and those a signing directive (`# @oauth1`,
/// `# @aws-sigv4`) or Digest adds. The Headers tab shows them greyed; *Override* writes one
/// into the request, which then wins.
public enum AutomaticHeaders {
    public struct Item: Hashable, Sendable, Identifiable {
        public var name: String
        /// The value that is sent (masked for credentials), or a description when it is only
        /// known at send time.
        public var value: String
        /// Who adds it.
        public var source: String
        /// The value can be written into the request as it is (Override).
        public var canOverride: Bool
        public var id: String { name.lowercased() }

        public init(name: String, value: String, source: String, canOverride: Bool = true) {
            self.name = name
            self.value = value
            self.source = source
            self.canOverride = canOverride
        }
    }

    /// Headers URLSession adds to every request it sends unless the request has them.
    public static let acceptDefault = "*/*"
    public static let acceptEncodingDefault = "gzip, deflate, br"

    /// - Parameters:
    ///   - declared: the request's own (enabled) headers, resolved.
    ///   - prepared: the request as it would be sent (built with the current variables), when it builds.
    ///   - url: the resolved URL (for Host when the request does not build).
    ///   - hasBody: the request has a body.
    ///   - cookies: `name=value` pairs the jar sends to the URL.
    ///   - tags: the request's `# @tags`.
    public static func items(declared: [(name: String, value: String)], prepared: PreparedRequest?, url: URL?, method: String,
                             hasBody: Bool, cookies: [String], tags: [String: String]) -> [Item] {
        let names = Set(declared.map { $0.name.lowercased() })
        func has(_ n: String) -> Bool { names.contains(n.lowercased()) }
        var out: [Item] = []
        func add(_ item: Item) {
            guard !has(item.name), !out.contains(where: { $0.id == item.id }) else { return }
            out.append(item)
        }

        if let host = (prepared?.url ?? url).flatMap(hostValue) {
            add(Item(name: "Host", value: host, source: "from the URL"))
        }
        add(Item(name: "User-Agent", value: HTTPExecutor.defaultUserAgent, source: "418 Teapot"))
        add(Item(name: "Accept", value: acceptDefault, source: "URLSession"))
        add(Item(name: "Accept-Encoding", value: acceptEncodingDefault, source: "URLSession", canOverride: true))
        add(Item(name: "Connection", value: "keep-alive", source: "URLSession (HTTP/1.1)"))

        let isGraphQL = method == "GRAPHQL"
        if hasBody || isGraphQL {
            if isGraphQL {
                add(Item(name: "Content-Type", value: "application/json", source: "GraphQL request"))
            } else {
                add(Item(name: "Content-Type", value: "application/x-www-form-urlencoded", source: "URLSession default for a body"))
            }
            let length = prepared?.body.map { "\($0.count)" } ?? "the body's size"
            add(Item(name: "Content-Length", value: length, source: "computed when sent", canOverride: false))
        }
        if !cookies.isEmpty {
            let shown = cookies.map { pair in pair.split(separator: "=", maxSplits: 1).first.map { "\($0)=••••" } ?? pair }
            add(Item(name: "Cookie", value: shown.joined(separator: "; "), source: "cookie jar", canOverride: false))
        }

        // Signing and Digest: what the prepared request has beyond the declared headers.
        if let prepared {
            if prepared.digest != nil {
                add(Item(name: "Authorization", value: "Digest … (after the 401 challenge)", source: "Digest", canOverride: false))
            }
            let signer = tags["aws-sigv4"] != nil ? "# @aws-sigv4" : tags["oauth1"] != nil ? "# @oauth1" : nil
            if let signer {
                for h in prepared.headers where !has(h.name) {
                    let lower = h.name.lowercased()
                    let secret = lower == "authorization" || lower == "x-amz-security-token"
                    add(Item(name: h.name, value: secret ? "signed when sent ••••" : h.value, source: signer, canOverride: false))
                }
            }
        } else if tags["aws-sigv4"] != nil || tags["oauth1"] != nil {
            add(Item(name: "Authorization", value: "signed when sent", source: tags["aws-sigv4"] != nil ? "# @aws-sigv4" : "# @oauth1",
                     canOverride: false))
        }
        return out
    }

    /// `host` or `host:port` (a default port is not written).
    static func hostValue(_ url: URL) -> String? {
        guard let host = url.host(percentEncoded: false), !host.isEmpty else { return nil }
        let h = host.contains(":") ? "[\(host)]" : host
        guard let port = url.port else { return h }
        let scheme = url.scheme?.lowercased()
        if (scheme == "http" && port == 80) || (scheme == "https" && port == 443) { return h }
        return "\(h):\(port)"
    }
}
