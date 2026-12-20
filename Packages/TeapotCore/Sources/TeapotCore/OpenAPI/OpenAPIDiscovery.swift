import CryptoKit
import Foundation

/// One GET of the discovery. Redirects are not followed by the fetcher: the discovery follows
/// them itself (so the optional auth header never leaves the user's host).
public struct DiscoveryRequest: Hashable, Sendable {
    public var url: URL
    public var headers: [String: String]
    public var timeout: TimeInterval
}

public struct DiscoveryResponse: Sendable {
    public var status: Int
    /// Lowercased names.
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        self.body = body
    }
}

public typealias DiscoveryFetcher = @Sendable (DiscoveryRequest) async throws -> DiscoveryResponse

/// A spec found and parsed by the existing loader.
public struct DiscoveredSpec: Hashable, Sendable, Identifiable {
    public var url: URL
    public var title: String
    public var version: String
    /// The document's own version: `3.1.0`, `3.0.3`, `2.0` (converted on load).
    public var openAPIVersion: String
    public var operationCount: Int
    public var convertedFromSwagger2: Bool
    /// How it was found ("Swagger UI url", "well-known /openapi.json", …).
    public var source: String
    public var contentHash: String
    public var text: String
    public var isYAML: Bool
    /// Other URLs that returned the same document.
    public var alsoAt: [URL] = []
    public var id: String { url.absoluteString }

    /// `kettle-fleet-api.openapi.json` / `….swagger.yaml` for Download.
    public var suggestedFileName: String {
        NewAPIGenerator.slug(title) + (convertedFromSwagger2 ? ".swagger" : ".openapi") + (isYAML ? ".yaml" : ".json")
    }

    /// Where Save to Folder writes the spec in `folder`: `suggestedFileName`, `…-2`, … The first
    /// file that already holds this very text is reused (`exists`), so saving twice keeps one file.
    public func saveTarget(in folder: URL) -> (url: URL, exists: Bool) {
        let name = suggestedFileName
        let ext = [".openapi.yaml", ".openapi.json", ".swagger.yaml", ".swagger.json"].first { name.hasSuffix($0) }
            ?? "." + (name as NSString).pathExtension
        var n = 1
        while true {
            let url = folder.appendingPathComponent(n == 1 ? name : String(name.dropLast(ext.count)) + "-\(n)" + ext)
            guard let data = FileManager.default.contents(atPath: url.path) else { return (url, false) }
            if data == Data(text.utf8) { return (url, true) }
            n += 1
        }
    }
}

/// One line of the live progress list ("checked /openapi.json – 404").
public struct DiscoveryStep: Hashable, Sendable, Identifiable {
    public enum Outcome: Hashable, Sendable {
        case running
        case status(Int)
        case redirect(URL)
        case spec(String)
        case duplicate
        case page(Int)
        case links(Int)
        case notSpec(String)
        case failed(String)
    }

    public var id: Int
    public var url: URL
    public var purpose: String
    public var outcome: Outcome
    /// The URL as shown: the path on the user's host, the full URL elsewhere.
    public var label: String

    public var summary: String {
        switch outcome {
        case .running: "checking \(label)…"
        case .status(let s): "checked \(label) – \(s)"
        case .redirect(let u): "checked \(label) – redirect to \(u.absoluteString)"
        case .spec(let title): "checked \(label) – spec: \(title)"
        case .duplicate: "checked \(label) – same spec as above"
        case .page(let n): "checked \(label) – page, \(n == 1 ? "1 reference" : "\(n) references")"
        case .links(let n): "checked \(label) – \(n == 1 ? "1 link" : "\(n) links") to specs"
        case .notSpec(let why): "checked \(label) – \(why)"
        case .failed(let m): "checked \(label) – \(m)"
        }
    }
}

public struct DiscoveryOptions: Sendable {
    public var maxRequests = 25
    public var concurrency = 4
    public var timeout: TimeInterval = 10
    public var maxRedirects = 5
    /// Sent only to the user's host (optional, for protected docs). Never by default.
    public var authHeader: (name: String, value: String)?
    /// Probe well-known paths even when the page named a spec.
    public var alwaysProbeWellKnown = false
    /// Directories the host is also looked up in (the app passes `SpecCatalog.defaultSources`).
    public var catalogs: [SpecCatalog] = []
    /// Where their lists are cached (nil: fetched every time).
    public var catalogCacheDirectory: URL?

    public init(maxRequests: Int = 25, concurrency: Int = 4, timeout: TimeInterval = 10, authHeader: (name: String, value: String)? = nil) {
        self.maxRequests = maxRequests
        self.concurrency = concurrency
        self.timeout = timeout
        self.authHeader = authHeader
    }
}

public struct DiscoveryResult: Sendable {
    public var specs: [DiscoveredSpec]
    public var steps: [DiscoveryStep]
    public var requestCount: Int
    public var budgetExhausted: Bool
    public var cancelled: Bool
    /// Why nothing (or not everything) was found: an OpenID Connect configuration (always
    /// reported), a docs page that builds its specs in the browser (only when no spec was found).
    public var hints: [DiscoveryHint] = []
}

/// Find OpenAPI: from any URL (a docs page, the API's base URL, the spec itself) to the API
/// descriptions it leads to.
///
/// 1. The URL itself is a spec (JSON/YAML with `openapi` / `swagger`) → done.
/// 2. An HTML page is scanned (`DocsPageScanner`): Swagger UI / Redoc / Scalar / Stoplight
///    Elements / RapiDoc configurations, `<link rel=alternate|service-desc>`, spec-looking
///    `<a href>`s; configuring scripts (`swagger-initializer.js`) and Swagger UI configs are
///    fetched and scanned too; a `Link: rel="service-desc"` header counts.
/// 3. When that found nothing: well-known paths relative to the page and to the origin
///    (`/openapi.json`, `/v3/api-docs`, `/swagger.json`, `/.well-known/api-catalog`, `/apis.json`, …).
///
/// Limits: only the user's host and hosts the fetched content names explicitly; at most
/// `maxRequests` GETs, `concurrency` at a time, `timeout` each; cancellable. Every candidate
/// is parsed with `OpenAPIParser` (Swagger 2.0 included); results are deduplicated by URL
/// and by content hash.
public struct OpenAPIDiscovery: Sendable {
    public var fetcher: DiscoveryFetcher
    public var options: DiscoveryOptions

    public init(options: DiscoveryOptions = DiscoveryOptions(), fetcher: @escaping DiscoveryFetcher) {
        self.options = options
        self.fetcher = fetcher
    }

    /// `petstore3.swagger.io` → `https://petstore3.swagger.io`.
    public static func normalize(_ input: String) -> URL? {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") { s = "https://" + s }
        guard var url = URL(string: s), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host() != nil else { return nil }
        if url.path.isEmpty, let rooted = URL(string: "/", relativeTo: url)?.absoluteURL { url = rooted }
        return url
    }

    /// Well-known locations: a few relative to the page's directory, then the origin's.
    public static func wellKnownURLs(for page: URL) -> [URL] {
        var out: [URL] = []
        let originPaths = ["openapi.json", "openapi.yaml", "v3/api-docs", "swagger.json", ".well-known/api-catalog", "api-docs",
                           "v2/api-docs", "swagger/v1/swagger.json", "api/openapi.json", "docs/openapi.json",
                           ".well-known/openapi.json", "v3/api-docs.yaml", "apis.json"]
        var dir = page.deletingLastPathComponent()
        if page.path.hasSuffix("/") { dir = page }
        if dir.path != "/" && !dir.path.isEmpty {
            for p in ["openapi.json", "openapi.yaml", "swagger.json", "v3/api-docs"] {
                if let u = URL(string: p, relativeTo: dir)?.absoluteURL { out.append(u) }
            }
        }
        var origin = URLComponents()
        origin.scheme = page.scheme
        origin.host = page.host()
        origin.port = page.port
        origin.path = "/"
        if let base = origin.url {
            for p in originPaths { if let u = URL(string: p, relativeTo: base)?.absoluteURL { out.append(u) } }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0.absoluteString).inserted }
    }

    // MARK: Run

    private enum JobKind: Sendable { case entry, spec, script, config, wellKnown }

    private struct Job: Sendable {
        var url: URL
        var kind: JobKind
        var via: String
        var redirects = 0
        /// The page a script belongs to (relative URLs in scripts resolve against the page).
        var pageURL: URL?
        var priority: Int
    }

    private enum JobResult: Sendable {
        case response(DiscoveryResponse)
        case failure(String)
    }

    public func run(_ input: String, progress: @escaping @Sendable (DiscoveryStep) -> Void = { _ in }) async -> DiscoveryResult {
        guard let start = Self.normalize(input) else {
            return DiscoveryResult(specs: [], steps: [], requestCount: 0, budgetExhausted: false, cancelled: false)
        }
        let userHost = start.host()?.lowercased() ?? ""
        var allowedHosts: Set<String> = [userHost]
        var queue: [Job] = [Job(url: start, kind: .entry, via: "the URL you entered", priority: 0)]
        var visited = Set<String>()
        var steps: [DiscoveryStep] = []
        var specs: [DiscoveredSpec] = []
        // Launch order of the step that found each spec: results are reported in that order,
        // not in the order the concurrent fetches finished.
        var specOrder: [Int] = []
        var hashes: [String: Int] = [:]
        var requestCount = 0
        var budgetExhausted = false
        var wellKnownQueued = false
        var entryWasSpec = false
        var wellKnownBases: [URL] = [start]
        var pageHints: [DiscoveryHint] = []
        var oidcHints: [DiscoveryHint] = []

        func key(_ url: URL) -> String {
            guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
            c.fragment = nil
            let scheme = c.scheme?.lowercased(), host = c.host?.lowercased()
            c.scheme = scheme
            c.host = host
            return c.url?.absoluteString ?? url.absoluteString
        }
        func label(_ url: URL) -> String {
            guard url.host()?.lowercased() == userHost else { return url.absoluteString }
            let q = url.query().map { "?" + $0 } ?? ""
            return (url.path.isEmpty ? "/" : url.path) + q
        }
        func enqueue(_ job: Job) {
            guard let host = job.url.host()?.lowercased(), allowedHosts.contains(host) else { return }
            guard !visited.contains(key(job.url)), !queue.contains(where: { key($0.url) == key(job.url) }) else { return }
            queue.append(job)
        }
        func record(_ step: DiscoveryStep) {
            if let i = steps.firstIndex(where: { $0.id == step.id }) { steps[i] = step } else { steps.append(step) }
            progress(step)
        }

        let fetcher = self.fetcher
        let timeout = options.timeout
        let auth = options.authHeader
        var nextStepID = 0
        // Queued once the page's own references are done (not when the URL itself is a spec).
        var catalogJobs: [Job] = []

        // Directories: the host (or a parent domain) listed → its specs are candidates.
        for catalog in options.catalogs where !Task.isCancelled {
            let id = nextStepID
            nextStepID += 1
            let url = catalog.listURL
            record(DiscoveryStep(id: id, url: url, purpose: "\(catalog.name) directory", outcome: .running, label: url.absoluteString))
            let (entries, fetched, error) = await catalog.load(cacheDirectory: options.catalogCacheDirectory, fetcher: fetcher, timeout: max(timeout, 30))
            if fetched { requestCount += 1 }
            let found = SpecCatalog.matches(entries, host: userHost)
            record(DiscoveryStep(id: id, url: url, purpose: "\(catalog.name) directory" + (fetched ? "" : " (cached)"),
                                 outcome: error.map { .failed($0) } ?? .links(found.count), label: url.absoluteString))
            catalogJobs += found.map { Job(url: $0.specURL, kind: .spec, via: catalog.name, priority: 1) }
        }

        await withTaskGroup(of: (Job, Int, JobResult).self) { group in
            var running = 0
            while true {
                if Task.isCancelled { group.cancelAll(); break }
                // Launch.
                while running < options.concurrency, !queue.isEmpty {
                    if requestCount >= options.maxRequests {
                        budgetExhausted = true
                        queue.removeAll()
                        break
                    }
                    let i = queue.indices.min { queue[$0].priority < queue[$1].priority } ?? 0
                    let job = queue.remove(at: i)
                    visited.insert(key(job.url))
                    requestCount += 1
                    let id = nextStepID
                    nextStepID += 1
                    record(DiscoveryStep(id: id, url: job.url, purpose: job.via, outcome: .running, label: label(job.url)))
                    var headers = ["Accept": "application/json, application/yaml, text/yaml, text/html;q=0.9, */*;q=0.5"]
                    if let auth, job.url.host()?.lowercased() == userHost { headers[auth.name] = auth.value }
                    let request = DiscoveryRequest(url: job.url, headers: headers, timeout: timeout)
                    running += 1
                    group.addTask {
                        do {
                            let response = try await Self.withTimeout(timeout) { try await fetcher(request) }
                            return (job, id, .response(response))
                        } catch is CancellationError {
                            return (job, id, .failure("cancelled"))
                        } catch {
                            return (job, id, .failure(Self.describe(error)))
                        }
                    }
                }
                guard running > 0 else {
                    // Nothing running and nothing queued: the directories' specs, and well-known
                    // paths once, if the explicit references found nothing.
                    if !entryWasSpec, !Task.isCancelled {
                        for job in catalogJobs {
                            if let host = job.url.host()?.lowercased() { allowedHosts.insert(host) }
                            enqueue(job)
                        }
                        catalogJobs = []
                        if !wellKnownQueued, specs.isEmpty || options.alwaysProbeWellKnown {
                            wellKnownQueued = true
                            for base in wellKnownBases {
                                for u in Self.wellKnownURLs(for: base) {
                                    enqueue(Job(url: u, kind: .wellKnown, via: "well-known " + u.path, priority: 5))
                                }
                            }
                        }
                        if !queue.isEmpty { continue }
                    }
                    break
                }
                guard let (job, id, result) = await group.next() else { break }
                running -= 1
                let stepLabel = label(job.url)
                switch result {
                case .failure(let message):
                    record(DiscoveryStep(id: id, url: job.url, purpose: job.via, outcome: .failed(message), label: stepLabel))
                case .response(let response):
                    // Redirects.
                    if (300..<400).contains(response.status), let location = response.headers["location"],
                       let target = URL(string: location, relativeTo: job.url)?.absoluteURL {
                        record(DiscoveryStep(id: id, url: job.url, purpose: job.via, outcome: .redirect(target), label: stepLabel))
                        guard job.redirects < options.maxRedirects, let host = target.host()?.lowercased() else { continue }
                        // A redirect of an allowed URL is followed (the server names the target).
                        allowedHosts.insert(host)
                        var next = job
                        next.url = target
                        next.redirects += 1
                        next.priority = min(job.priority, 1)
                        if job.kind == .entry { wellKnownBases.append(target) }
                        enqueue(next)
                        continue
                    }
                    guard (200..<300).contains(response.status) else {
                        record(DiscoveryStep(id: id, url: job.url, purpose: job.via, outcome: .status(response.status), label: stepLabel))
                        continue
                    }
                    let text = String(decoding: response.body, as: UTF8.self)
                    let contentType = response.headers["content-type"]?.lowercased() ?? ""
                    var refs: [SpecReference] = []
                    if let link = response.headers["link"] { refs += DocsPageScanner.scanLinkHeader(link, documentURL: job.url) }

                    // A spec?
                    if let spec = Self.parseSpec(text, url: job.url, via: job.via) {
                        if let existing = hashes[spec.contentHash] {
                            if !specs[existing].alsoAt.contains(job.url), specs[existing].url != job.url { specs[existing].alsoAt.append(job.url) }
                            record(DiscoveryStep(id: id, url: job.url, purpose: job.via, outcome: .duplicate, label: stepLabel))
                        } else {
                            hashes[spec.contentHash] = specs.count
                            specs.append(spec)
                            specOrder.append(id)
                            record(DiscoveryStep(id: id, url: job.url, purpose: job.via, outcome: .spec(spec.title), label: stepLabel))
                        }
                        if job.kind == .entry { entryWasSpec = true; queue.removeAll() }
                        continue
                    }
                    let trimmed = text.drop { $0.isWhitespace }
                    let isHTML = contentType.contains("html") || trimmed.hasPrefix("<")
                    var outcome: DiscoveryStep.Outcome
                    if isHTML {
                        if job.kind == .entry {
                            refs += DocsPageScanner.scanHTML(text, pageURL: job.url)
                            if let docs = DiscoveryHints.browserBuiltDocs(html: text, pageURL: job.url) { pageHints.append(.browserBuiltDocs(docs)) }
                            wellKnownBases.append(job.url)
                            outcome = .page(refs.count)
                        } else {
                            outcome = .notSpec("an HTML page")
                        }
                    } else if job.kind == .script || contentType.contains("javascript") {
                        refs += DocsPageScanner.scanScriptReferences(text, pageURL: job.pageURL ?? job.url)
                        outcome = .links(refs.count)
                    } else if trimmed.hasPrefix("{"), let oidc = DiscoveryHints.openIDConfiguration(json: text, url: job.url) {
                        if !oidcHints.contains(.openIDConfiguration(oidc)) { oidcHints.append(.openIDConfiguration(oidc)) }
                        outcome = .notSpec("OpenID Connect configuration, not a spec")
                    } else if trimmed.hasPrefix("{") || trimmed.hasPrefix("["), let json = try? SpecValue.parseJSON(text) {
                        refs += DocsPageScanner.scanJSON(json, documentURL: job.url, allowPlainURL: job.kind == .config || job.url.path.contains("swagger-config"))
                        outcome = refs.isEmpty ? .notSpec("JSON, not a spec") : .links(refs.count)
                    } else {
                        outcome = .notSpec(text.isEmpty ? "empty" : "not a spec")
                    }
                    record(DiscoveryStep(id: id, url: job.url, purpose: job.via, outcome: outcome, label: stepLabel))
                    for ref in refs {
                        // Hosts named explicitly by fetched content are allowed.
                        if let host = ref.url.host()?.lowercased() { allowedHosts.insert(host) }
                        switch ref.kind {
                        case .spec: enqueue(Job(url: ref.url, kind: .spec, via: ref.via, priority: 1))
                        case .script: enqueue(Job(url: ref.url, kind: .script, via: ref.via, pageURL: job.url, priority: 2))
                        case .config: enqueue(Job(url: ref.url, kind: .config, via: ref.via, pageURL: job.pageURL ?? job.url, priority: 2))
                        }
                    }
                }
            }
        }
        let ordered = zip(specOrder, specs).sorted { $0.0 < $1.0 }.map(\.1)
        let cancelled = Task.isCancelled
        return DiscoveryResult(specs: ordered, steps: steps, requestCount: requestCount, budgetExhausted: budgetExhausted,
                               cancelled: cancelled, hints: oidcHints + (ordered.isEmpty && !cancelled ? pageHints : []))
    }

    // MARK: Helpers

    /// A parsed spec (OpenAPI 3.x or Swagger 2.0), or nil.
    static func parseSpec(_ text: String, url: URL, via: String) -> DiscoveredSpec? {
        let trimmed = text.drop { $0.isWhitespace }
        guard !trimmed.hasPrefix("<"), text.contains("openapi") || text.contains("swagger") else { return nil }
        guard OpenAPIParser.kind(of: text) != .unknown, let doc = try? OpenAPIParser().parse(text: text, url: url) else { return nil }
        let hash = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        return DiscoveredSpec(url: url, title: doc.title, version: doc.version,
                              openAPIVersion: doc.convertedFromSwagger2 ? "2.0" : doc.openAPIVersion,
                              operationCount: doc.operations.count, convertedFromSwagger2: doc.convertedFromSwagger2,
                              source: via, contentHash: hash, text: text, isYAML: !trimmed.hasPrefix("{"))
    }

    static func describe(_ error: Error) -> String {
        if error is TimeoutError { return "timed out" }
        if let u = error as? URLError { return u.localizedDescription }
        if let h = error as? HTTPExecutionError { return String(describing: h) }
        return String(describing: error)
    }

    struct TimeoutError: Error {}

    /// The fetch, or `TimeoutError` after `seconds` (also for fetchers that ignore the timeout).
    static func withTimeout<T: Sendable>(_ seconds: TimeInterval, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw TimeoutError()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw TimeoutError() }
            return first
        }
    }
}

extension OpenAPIDiscovery {
    /// The app's fetcher: `HTTPExecutor` with the environment's proxy / TLS settings, no
    /// cookies, no redirects (the discovery follows them), no credentials unless the auth
    /// header option adds one.
    public static func executorFetcher(_ executor: HTTPExecutor, network: NetworkConfiguration) -> DiscoveryFetcher {
        { request in
            let prepared = PreparedRequest(method: "GET", url: request.url,
                                           headers: request.headers.map { HTTPHeader(name: $0.key, value: $0.value) },
                                           followRedirects: false, timeout: request.timeout)
            let record = try await executor.execute(prepared, settings: ExecutionSettings(followRedirects: false, timeout: request.timeout, network: network))
            var headers: [String: String] = [:]
            for h in record.headers { headers[h.name.lowercased()] = h.value }
            return DiscoveryResponse(status: record.statusCode, headers: headers, body: record.body)
        }
    }
}
