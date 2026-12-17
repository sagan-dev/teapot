import Foundation

/// Drops the noise of a browser recording: static assets, analytics / tracking calls and
/// browser internals (CORS preflights, `data:` / `blob:` / extension URLs, WebSockets,
/// service-worker answers, cache hits, failed entries), then keeps the selected hosts.
public struct RecordingFilter: Hashable, Sendable {
    public enum Reason: String, Sendable, Hashable, CaseIterable {
        case staticAsset = "static asset"
        case tracker = "analytics / tracking"
        case preflight = "CORS preflight"
        case nonHTTP = "data: / blob: / extension URL"
        case webSocket = "WebSocket"
        case serviceWorker = "answered by a service worker"
        case cached = "served from the browser cache"
        case failed = "no response (blocked / cancelled)"
        case host = "host not selected"
    }

    public var dropStaticAssets = true
    public var dropTrackers = true
    public var dropBrowserInternals = true
    /// Hosts (`host[:port]`) to keep; nil keeps every host.
    public var hosts: Set<String>?

    public init(dropStaticAssets: Bool = true, dropTrackers: Bool = true, dropBrowserInternals: Bool = true, hosts: Set<String>? = nil) {
        self.dropStaticAssets = dropStaticAssets
        self.dropTrackers = dropTrackers
        self.dropBrowserInternals = dropBrowserInternals
        self.hosts = hosts
    }

    /// Why `e` is dropped (nil = kept).
    public func reason(for e: RecordedExchange) -> Reason? {
        if let r = noiseReason(for: e) { return r }
        if let hosts, let key = e.hostKey, !hosts.contains(key) { return .host }
        return nil
    }

    /// The reason without the host selection.
    public func noiseReason(for e: RecordedExchange) -> Reason? {
        let kind = Self.classify(e)
        switch kind {
        case .preflight, .nonHTTP, .webSocket, .serviceWorker, .cached, .failed:
            return dropBrowserInternals ? kind : nil
        case .staticAsset: return dropStaticAssets ? kind : nil
        case .tracker: return dropTrackers ? kind : nil
        default: return nil
        }
    }

    public func apply(_ exchanges: [RecordedExchange]) -> (kept: [RecordedExchange], dropped: [(exchange: RecordedExchange, reason: Reason)]) {
        var kept: [RecordedExchange] = []
        var dropped: [(RecordedExchange, Reason)] = []
        for e in exchanges {
            if let r = reason(for: e) { dropped.append((e, r)) } else { kept.append(e) }
        }
        return (kept, dropped)
    }

    // MARK: Classification

    /// The noise class of an exchange, independent of the toggles (nil = a real request).
    public static func classify(_ e: RecordedExchange) -> Reason? {
        let lower = e.url.lowercased()
        let scheme = lower.prefix { $0 != ":" }
        if ["ws", "wss"].contains(scheme) || e.resourceType == "websocket" || e.response?.status == 101
            || e.requestHeader("Upgrade")?.lowercased() == "websocket" {
            return .webSocket
        }
        if !["http", "https"].contains(scheme) { return .nonHTTP }
        if e.method == "OPTIONS", e.resourceType == "preflight" || e.requestHeader("Access-Control-Request-Method") != nil {
            return .preflight
        }
        if e.resourceType == "preflight" { return .preflight }
        if let host = URLComponents(string: e.url)?.host?.lowercased(), isTracker(host: host, path: URLComponents(string: e.url)?.path ?? "") {
            return .tracker
        }
        if isStaticAsset(e) { return .staticAsset }
        if e.viaServiceWorker { return .serviceWorker }
        if e.fromCache { return .cached }
        if e.origin == .har, (e.response?.status ?? 0) == 0 { return .failed }
        return nil
    }

    static let staticResourceTypes: Set<String> = ["image", "font", "stylesheet", "script", "media", "manifest", "texttrack", "imageset"]
    static let staticExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "svg", "webp", "avif", "ico", "bmp", "css", "js", "mjs", "map", "woff", "woff2", "ttf", "otf",
        "eot", "mp4", "webm", "mp3", "wav", "m4a", "ogg", "wasm", "webmanifest",
    ]

    static func isStaticAsset(_ e: RecordedExchange) -> Bool {
        if let t = e.resourceType, staticResourceTypes.contains(t) { return true }
        let path = (URLComponents(string: e.url)?.path ?? "").lowercased()
        if let dot = path.lastIndex(of: "."), staticExtensions.contains(String(path[path.index(after: dot)...])) { return true }
        // Without resource types (Firefox, Safari): judge by the response type of GETs.
        if e.resourceType == nil, e.method == "GET" {
            let mime = MimeType.essence(e.response?.mimeType ?? e.response?.header("Content-Type"))
            if mime.hasPrefix("image/") || mime.hasPrefix("font/") || mime.hasPrefix("audio/") || mime.hasPrefix("video/")
                || mime == "text/css" || mime.contains("javascript") || mime == "application/wasm" || mime.hasPrefix("application/font") {
                return true
            }
        }
        return false
    }

    /// Analytics, tag managers, ad / pixel endpoints and RUM / error beacons (host suffixes).
    public static let trackerHosts: [String] = [
        "google-analytics.com", "analytics.google.com", "googletagmanager.com", "doubleclick.net", "googleadservices.com",
        "googlesyndication.com", "connect.facebook.net", "facebook.net", "segment.io", "segment.com", "mixpanel.com",
        "amplitude.com", "hotjar.com", "hotjar.io", "clarity.ms", "bat.bing.com", "sentry.io", "browser-intake-datadoghq.com",
        "browser-intake-datadoghq.eu", "nr-data.net", "fullstory.com", "plausible.io", "heapanalytics.com", "posthog.com",
        "cloudflareinsights.com", "analytics.tiktok.com", "px.ads.linkedin.com", "analytics.twitter.com", "static.ads-twitter.com",
        "mc.yandex.ru", "hs-analytics.net", "track.hubspot.com", "stats.wp.com", "tr.snapchat.com", "pinimg.com", "ct.pinterest.com",
    ]

    static func isTracker(host: String, path: String) -> Bool {
        if trackerHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return true }
        // First-party beacons with well-known paths.
        return path.hasPrefix("/cdn-cgi/rum") || path == "/g/collect" || path.hasSuffix("/gtag/js")
    }

    // MARK: Hosts

    public struct HostSummary: Hashable, Sendable, Identifiable {
        public var host: String
        /// Requests left on this host after the noise filter.
        public var count: Int
        /// Has XHR / fetch calls, JSON responses or non-GET requests: looks like a first-party API.
        public var looksLikeAPI: Bool
        public var id: String { host }
    }

    /// Hosts of the exchanges that survive the noise filter, in order of first appearance.
    public func hostSummaries(_ exchanges: [RecordedExchange]) -> [HostSummary] {
        var order: [String] = []
        var counts: [String: Int] = [:]
        var api: Set<String> = []
        for e in exchanges where noiseReason(for: e) == nil {
            guard let key = e.hostKey else { continue }
            if counts[key] == nil { order.append(key) }
            counts[key, default: 0] += 1
            let isAPI = e.resourceType == "xhr" || e.resourceType == "fetch" || (e.response?.isJSON ?? false)
                || (e.method != "GET" && e.method != "HEAD") || e.origin == .curl
            if isAPI { api.insert(key) }
        }
        return order.map { HostSummary(host: $0, count: counts[$0] ?? 0, looksLikeAPI: api.contains($0)) }
    }

    /// The first-party API host(s): those with API-like traffic, else every remaining host.
    public func defaultHosts(_ exchanges: [RecordedExchange]) -> Set<String> {
        let summaries = hostSummaries(exchanges)
        let api = summaries.filter(\.looksLikeAPI).map(\.host)
        return Set(api.isEmpty ? summaries.map(\.host) : api)
    }
}
