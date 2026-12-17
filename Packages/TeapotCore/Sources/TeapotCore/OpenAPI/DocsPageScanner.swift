import Foundation

/// A URL that a documentation page, script or config names as (possibly) an API description.
public struct SpecReference: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        /// Probably a spec: fetch and parse it.
        case spec
        /// A script that may configure a docs generator (`swagger-initializer.js`).
        case script
        /// A Swagger UI config (`configUrl`): JSON with `url` / `urls`.
        case config
    }

    public var url: URL
    public var kind: Kind
    /// How it was found, e.g. "Swagger UI (urls: v1)", "Redoc spec-url".
    public var via: String

    public init(url: URL, kind: Kind = .spec, via: String) {
        self.url = url
        self.kind = kind
        self.via = via
    }
}

/// Finds API description URLs in documentation pages, the scripts that configure them and the
/// small JSON documents that point at specs. Pure text processing (regular expressions over
/// the markup), so it never runs page scripts.
///
/// Recognised: Swagger UI (`SwaggerUIBundle({ url | urls | configUrl })`, `swagger-initializer.js`),
/// Redoc (`<redoc spec-url>`, `Redoc.init('…')`), Scalar (`data-url`, `data-configuration`,
/// `createApiReference({ url | spec: { url } })`), Stoplight Elements (`<elements-api
/// apiDescriptionUrl>`), RapiDoc (`<rapi-doc spec-url>`), `<link rel="alternate"
/// type="application/openapi+json|yaml">`, `rel="service-desc"` (links and the `Link` header),
/// plain `<a href>` links ending in openapi / swagger(.json|.yaml|.yml), Swagger UI configs,
/// RFC 9727 API catalogs (linksets) and APIs.json.
public enum DocsPageScanner {
    // MARK: HTML

    public static func scanHTML(_ html: String, pageURL: URL) -> [SpecReference] {
        var base = pageURL
        var out: [SpecReference] = []
        for tag in tags(in: html) {
            let a = tag.attributes
            switch tag.name {
            case "base":
                if let href = a["href"], let u = resolve(href, against: pageURL) { base = u }
            case "redoc":
                add(&out, a["spec-url"], base, "Redoc spec-url")
            case "rapi-doc":
                add(&out, a["spec-url"], base, "RapiDoc spec-url")
            case "elements-api":
                add(&out, a["apidescriptionurl"], base, "Stoplight Elements apiDescriptionUrl")
            case "link":
                let rel = (a["rel"] ?? "").lowercased().split(separator: " ").map(String.init)
                let type = (a["type"] ?? "").lowercased()
                if rel.contains("service-desc") {
                    add(&out, a["href"], base, "link rel=service-desc")
                } else if rel.contains("alternate"), type.contains("openapi") || type.contains("swagger") || type.contains("vnd.oai") {
                    add(&out, a["href"], base, "link rel=alternate (\(type))")
                }
            case "a":
                if let href = a["href"], looksLikeSpecPath(href) { add(&out, href, base, "link") }
            case "script":
                if let src = a["src"], isConfigScript(src), let u = resolve(src, against: base) {
                    out.append(SpecReference(url: u, kind: .script, via: "script \(u.lastPathComponent)"))
                }
            default:
                break
            }
            // Scalar and others: `data-url` on any element, `data-configuration` JSON.
            if let dataURL = a["data-url"] {
                add(&out, dataURL, base, tag.attributes["id"] == "api-reference" ? "Scalar data-url" : "data-url")
            }
            if let config = a["data-configuration"] {
                for (url, via) in scanScript(config) { add(&out, url, base, "Scalar data-configuration" + (via.isEmpty ? "" : " " + via)) }
                if let v = try? SpecValue.parseJSON(config) {
                    if let u = v["spec"]?["url"]?.string ?? v["url"]?.string { add(&out, u, base, "Scalar data-configuration") }
                }
            }
        }
        // Inline scripts (and anything else in the markup): Swagger UI / Redoc / Scalar calls.
        for (url, via) in scanScript(html) {
            if via.hasPrefix("configUrl") {
                if let u = resolve(url, against: base) { out.append(SpecReference(url: u, kind: .config, via: "Swagger UI configUrl")) }
            } else {
                add(&out, url, base, via)
            }
        }
        return dedupe(out)
    }

    /// References in a script (`swagger-initializer.js`). Relative URLs are resolved against
    /// the page that loads the script, as a browser would.
    public static func scanScriptReferences(_ script: String, pageURL: URL) -> [SpecReference] {
        dedupe(scanScript(script).compactMap { url, via in
            guard let u = resolve(url, against: pageURL) else { return nil }
            return SpecReference(url: u, kind: via.hasPrefix("configUrl") ? .config : .spec, via: via.hasPrefix("configUrl") ? "Swagger UI configUrl" : via)
        })
    }

    /// `(url, via)` pairs from script text.
    static func scanScript(_ text: String) -> [(String, String)] {
        var out: [(String, String)] = []
        let decoded = decodeEntities(text)
        // Swagger UI: SwaggerUIBundle({ … }) / SwaggerUI({ … }); the option object follows the call.
        for start in matches(#"SwaggerUI(?:Bundle|StandalonePreset)?\s*\("#, in: decoded) {
            let window = substring(decoded, from: start, length: 6000)
            let named = captures(#"\{\s*(?:url\s*:\s*(["'`])([^"'`]+)\1\s*,\s*name\s*:\s*(["'`])([^"'`]+)\3|name\s*:\s*(["'`])([^"'`]+)\5\s*,\s*url\s*:\s*(["'`])([^"'`]+)\7)"#, in: window)
            var namedURLs = Set<String>()
            for g in named {
                let url = g[2].isEmpty ? g[8] : g[2]
                let name = g[2].isEmpty ? g[6] : g[4]
                namedURLs.insert(url)
                out.append((url, "Swagger UI urls: \(name)"))
            }
            for g in captures(#"(?<![A-Za-z0-9_])url\s*:\s*(["'`])([^"'`]+)\1"#, in: window) where !namedURLs.contains(g[2]) {
                out.append((g[2], "Swagger UI url"))
            }
            for g in captures(#"configUrl\s*:\s*(["'`])([^"'`]+)\1"#, in: window) {
                out.append((g[2], "configUrl"))
            }
        }
        // Redoc.init('spec.yaml', …)
        for g in captures(#"Redoc\.init\s*\(\s*(["'`])([^"'`]+)\1"#, in: decoded) {
            out.append((g[2], "Redoc.init"))
        }
        // Scalar: createApiReference('#app', { url: … }) / { spec: { url: … } } / JSON configuration.
        for start in matches(#"(?:createApiReference|Scalar\.(?:create|init))\s*\("#, in: decoded) {
            let window = substring(decoded, from: start, length: 3000)
            for g in captures(#"(?<![A-Za-z0-9_])url\s*:\s*(["'`])([^"'`]+)\1"#, in: window) {
                out.append((g[2], "Scalar url"))
            }
        }
        for g in captures(#"["']?spec["']?\s*:\s*\{\s*["']?url["']?\s*:\s*(["'`])([^"'`]+)\1"#, in: decoded) {
            out.append((g[2], "Scalar spec.url"))
        }
        // Stoplight Elements / RapiDoc written from scripts.
        for g in captures(#"apiDescriptionUrl\s*[:=]\s*(["'`])([^"'`]+)\1"#, in: decoded) {
            out.append((g[2], "Stoplight Elements apiDescriptionUrl"))
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0.0 + "|" + $0.1).inserted }
    }

    // MARK: JSON pointers to specs

    /// Swagger UI config (`url`, `urls`), RFC 9727 API catalog (`linkset[].service-desc`),
    /// APIs.json (`apis[].properties[type ~ swagger|openapi].url`). `allowPlainURL`: a top-level
    /// `url` counts (only for documents fetched as a Swagger UI config).
    public static func scanJSON(_ value: SpecValue, documentURL: URL, allowPlainURL: Bool) -> [SpecReference] {
        var out: [SpecReference] = []
        if let urls = value["urls"]?.array {
            for u in urls {
                if let s = u["url"]?.string, let url = resolve(s, against: documentURL) {
                    out.append(SpecReference(url: url, via: "Swagger UI config urls" + (u["name"]?.string.map { ": " + $0 } ?? "")))
                }
            }
        }
        if allowPlainURL, let s = value["url"]?.string, let url = resolve(s, against: documentURL) {
            out.append(SpecReference(url: url, via: "Swagger UI config url"))
        }
        for entry in value["linkset"]?.array ?? [] {
            for link in entry["service-desc"]?.array ?? [] {
                if let href = link["href"]?.string, let url = resolve(href, against: documentURL) {
                    out.append(SpecReference(url: url, via: "API catalog service-desc"))
                }
            }
        }
        for api in value["apis"]?.array ?? [] {
            for p in api["properties"]?.array ?? [] {
                let type = (p["type"]?.string ?? "").lowercased()
                guard type.contains("swagger") || type.contains("openapi") || type.contains("oas") else { continue }
                if let s = p["url"]?.string, let url = resolve(s, against: documentURL) {
                    out.append(SpecReference(url: url, via: "APIs.json \(p["type"]?.string ?? "")"))
                }
            }
        }
        return dedupe(out)
    }

    /// `Link: </openapi.json>; rel="service-desc"` (RFC 8631).
    public static func scanLinkHeader(_ value: String, documentURL: URL) -> [SpecReference] {
        var out: [SpecReference] = []
        for g in captures(#"<([^>]+)>\s*;([^,]*)"#, in: value) {
            let params = g[2].lowercased()
            guard params.contains("service-desc") else { continue }
            if let url = resolve(g[1], against: documentURL) { out.append(SpecReference(url: url, via: "Link header rel=service-desc")) }
        }
        return out
    }

    // MARK: Helpers

    /// `…/openapi`, `…/swagger.json`, `…/petstore.openapi.yaml`, `…/api-docs.yaml` (query ignored).
    public static func looksLikeSpecPath(_ href: String) -> Bool {
        let path = (href.split(separator: "?").first.map(String.init) ?? href).split(separator: "#").first.map(String.init) ?? href
        let last = (path.split(separator: "/").last.map(String.init) ?? "").lowercased()
        return last.range(of: #"^(.*[._-])?(openapi|swagger)(\.(json|ya?ml))?$"#, options: .regularExpression) != nil
    }

    static func isConfigScript(_ src: String) -> Bool {
        let name = (src.split(separator: "?").first.map(String.init) ?? src).split(separator: "/").last.map { $0.lowercased() } ?? ""
        return name.contains("initializer") || name.contains("swagger-config") || name == "swagger-ui-init.js" || name == "config.js" && src.contains("swagger")
    }

    static func add(_ out: inout [SpecReference], _ raw: String?, _ base: URL, _ via: String) {
        guard let raw, let url = resolve(raw, against: base) else { return }
        out.append(SpecReference(url: url, via: via))
    }

    /// An absolute http(s) URL, or nil (`javascript:`, `data:`, templates, empty values).
    public static func resolve(_ raw: String, against base: URL) -> URL? {
        let s = decodeEntities(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.hasPrefix("#"), !s.contains("${"), !s.contains("{{") else { return nil }
        let lower = s.lowercased()
        if lower.hasPrefix("javascript:") || lower.hasPrefix("data:") || lower.hasPrefix("mailto:") { return nil }
        guard let url = URL(string: s, relativeTo: base)?.absoluteURL, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host() != nil else { return nil }
        return url
    }

    static func dedupe(_ refs: [SpecReference]) -> [SpecReference] {
        var seen = Set<String>()
        return refs.filter { seen.insert($0.url.absoluteString + "|\($0.kind)").inserted }
    }

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var t = s
        for (k, v) in [("&quot;", "\""), ("&#34;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&#x27;", "'"), ("&#x2F;", "/"),
                       ("&#47;", "/"), ("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&")] {
            t = t.replacingOccurrences(of: k, with: v)
        }
        return t
    }

    struct Tag {
        var name: String
        var attributes: [String: String]
    }

    /// Start tags with their attributes (names lowercased; values entity-decoded).
    static func tags(in html: String) -> [Tag] {
        guard let tagRegex = try? NSRegularExpression(pattern: #"<([A-Za-z][A-Za-z0-9-]*)((?:\s+[^\s=>/]+(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+))?)*)\s*/?>"#),
              let attrRegex = try? NSRegularExpression(pattern: #"([^\s=>/]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+)))?"#) else { return [] }
        let ns = html as NSString
        var out: [Tag] = []
        for m in tagRegex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: m.range(at: 1)).lowercased()
            var attrs: [String: String] = [:]
            if m.range(at: 2).location != NSNotFound {
                let attrText = ns.substring(with: m.range(at: 2))
                let ans = attrText as NSString
                for a in attrRegex.matches(in: attrText, range: NSRange(location: 0, length: ans.length)) {
                    let key = ans.substring(with: a.range(at: 1)).lowercased()
                    var value = ""
                    for i in 2...4 where a.range(at: i).location != NSNotFound { value = ans.substring(with: a.range(at: i)) }
                    if attrs[key] == nil { attrs[key] = decodeEntities(value) }
                }
            }
            out.append(Tag(name: name, attributes: attrs))
        }
        return out
    }

    static func matches(_ pattern: String, in text: String) -> [Int] {
        guard let r = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return r.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { $0.range.location + $0.range.length }
    }

    /// Every match as its capture groups (index 0 = whole match; missing groups are "").
    static func captures(_ pattern: String, in text: String) -> [[String]] {
        guard let r = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return r.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
            (0..<m.numberOfRanges).map { i in m.range(at: i).location == NSNotFound ? "" : ns.substring(with: m.range(at: i)) }
        }
    }

    static func substring(_ text: String, from utf16Offset: Int, length: Int) -> String {
        let ns = text as NSString
        let start = min(utf16Offset, ns.length)
        return ns.substring(with: NSRange(location: start, length: min(length, ns.length - start)))
    }
}
