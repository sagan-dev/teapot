import Foundation
import Testing
@testable import TeapotCore

/// Find OpenAPI against offline fixtures: an injected fetcher serves fictional sites.
@Suite("OpenAPI discovery")
struct DiscoveryTests {
    final class Site: @unchecked Sendable {
        private let lock = NSLock()
        var routes: [String: DiscoveryResponse]
        var delay: Duration?
        private(set) var requests: [DiscoveryRequest] = []
        private var inFlight = 0
        private(set) var maxInFlight = 0

        init(_ routes: [String: DiscoveryResponse], delay: Duration? = nil) {
            self.routes = routes
            self.delay = delay
        }

        var fetcher: DiscoveryFetcher {
            { [self] request in
                lock.withLock {
                    requests.append(request)
                    inFlight += 1
                    maxInFlight = max(maxInFlight, inFlight)
                }
                defer { lock.withLock { inFlight -= 1 } }
                if let delay { try await Task.sleep(for: delay) }
                return lock.withLock { routes[request.url.absoluteString] } ?? DiscoveryResponse(status: 404, body: Data("Not found".utf8))
            }
        }

        var paths: [String] { lock.withLock { requests.map(\.url.absoluteString) } }
    }

    static func html(_ body: String) -> DiscoveryResponse {
        DiscoveryResponse(status: 200, headers: ["Content-Type": "text/html; charset=utf-8"], body: Data("<!doctype html><html><head><title>Docs</title></head><body>\(body)</body></html>".utf8))
    }
    static func json(_ text: String) -> DiscoveryResponse { DiscoveryResponse(status: 200, headers: ["Content-Type": "application/json"], body: Data(text.utf8)) }
    static func js(_ text: String) -> DiscoveryResponse { DiscoveryResponse(status: 200, headers: ["Content-Type": "application/javascript"], body: Data(text.utf8)) }
    static func spec(_ title: String, ops: Int = 1, version: String = "3.1.0") -> DiscoveryResponse {
        let paths = (0..<ops).map { "\"/k\($0)\": {\"get\": {\"responses\": {\"200\": {\"description\": \"ok\"}}}}" }.joined(separator: ", ")
        return json(#"{"openapi": "\#(version)", "info": {"title": "\#(title)", "version": "2.4"}, "paths": {\#(paths)}}"#)
    }
    static func yamlSpec(_ title: String) -> DiscoveryResponse {
        DiscoveryResponse(status: 200, headers: ["Content-Type": "application/yaml"],
                          body: Data("openapi: 3.0.3\ninfo:\n  title: \(title)\n  version: '1'\npaths:\n  /a:\n    get:\n      responses:\n        '200':\n          description: ok\n".utf8))
    }

    static func run(_ site: Site, _ url: String, options: DiscoveryOptions = DiscoveryOptions()) async -> DiscoveryResult {
        await OpenAPIDiscovery(options: options, fetcher: site.fetcher).run(url)
    }

    @Test func theURLItselfIsASpec() async {
        let site = Site(["https://api.kettle.example/openapi.json": Self.spec("Kettle Fleet API", ops: 3)])
        let r = await Self.run(site, "https://api.kettle.example/openapi.json")
        #expect(r.specs.count == 1)
        #expect(r.specs[0].title == "Kettle Fleet API" && r.specs[0].operationCount == 3 && r.specs[0].openAPIVersion == "3.1.0")
        #expect(r.specs[0].version == "2.4")
        #expect(r.requestCount == 1)
        #expect(r.steps.map(\.summary) == ["checked /openapi.json – spec: Kettle Fleet API"])
    }

    @Test func swaggerUIInitializerScriptRelativeToThePage() async {
        let site = Site([
            "https://docs.kettle.example/swagger-ui/": Self.html(#"<div id="swagger-ui"></div><script src="./swagger-ui-bundle.js"></script><script src="./swagger-initializer.js" charset="UTF-8"></script>"#),
            "https://docs.kettle.example/swagger-ui/swagger-initializer.js": Self.js("""
                window.onload = function() {
                  window.ui = SwaggerUIBundle({
                    url: "../api/v3/openapi.json",
                    dom_id: '#swagger-ui',
                    oauth2RedirectUrl: "https://docs.kettle.example/oauth2-redirect.html",
                  });
                };
                """),
            "https://docs.kettle.example/api/v3/openapi.json": Self.spec("Kettle Fleet API"),
        ])
        let r = await Self.run(site, "docs.kettle.example/swagger-ui/")
        #expect(r.specs.map(\.url.absoluteString) == ["https://docs.kettle.example/api/v3/openapi.json"])
        #expect(r.specs.first?.source == "Swagger UI url")
        // No bundle fetch, no well-known probing once the page named the spec.
        #expect(site.paths == ["https://docs.kettle.example/swagger-ui/", "https://docs.kettle.example/swagger-ui/swagger-initializer.js",
                               "https://docs.kettle.example/api/v3/openapi.json"])
    }

    @Test func swaggerUIInlineUrlsAndConfigUrl() async {
        let site = Site([
            "https://docs.kettle.example/": Self.html("""
                <script>
                const ui = SwaggerUIBundle({ urls: [{url: "/v1/openapi.json", name: "Fleet v1"}, {name: "Fleet v2", url: "/v2/openapi.yaml"}], dom_id: "#ui" })
                </script>
                """),
            "https://docs.kettle.example/v1/openapi.json": Self.spec("Fleet v1"),
            "https://docs.kettle.example/v2/openapi.yaml": Self.yamlSpec("Fleet v2"),
        ])
        let r = await Self.run(site, "https://docs.kettle.example/")
        #expect(r.specs.map(\.title) == ["Fleet v1", "Fleet v2"])
        #expect(r.specs.map(\.source) == ["Swagger UI urls: Fleet v1", "Swagger UI urls: Fleet v2"])
        #expect(r.specs[1].isYAML && r.specs[1].openAPIVersion == "3.0.3")

        let springdoc = Site([
            "https://api.kettle.example/swagger-ui/index.html": Self.html(#"<script src="./swagger-initializer.js"></script>"#),
            "https://api.kettle.example/swagger-ui/swagger-initializer.js": Self.js(#"window.ui = SwaggerUIBundle({ configUrl: "/v3/api-docs/swagger-config", dom_id: '#swagger-ui' });"#),
            "https://api.kettle.example/v3/api-docs/swagger-config": Self.json(#"{"configUrl": "/v3/api-docs/swagger-config", "urls": [{"url": "/v3/api-docs/public", "name": "public"}], "validatorUrl": ""}"#),
            "https://api.kettle.example/v3/api-docs/public": Self.spec("Kettle Public"),
        ])
        let s = await Self.run(springdoc, "https://api.kettle.example/swagger-ui/index.html")
        #expect(s.specs.map(\.title) == ["Kettle Public"])
        #expect(s.specs.first?.source == "Swagger UI config urls: public")
    }

    @Test func redocScalarElementsRapiDocAndLinks() async throws {
        let cases: [(String, String)] = [
            (#"<redoc spec-url="specs/fleet.yaml"></redoc>"#, "Redoc spec-url"),
            (#"<div id="redoc"></div><script>Redoc.init('specs/fleet.yaml', {}, document.getElementById('redoc'))</script>"#, "Redoc.init"),
            (#"<script id="api-reference" data-url="specs/fleet.yaml"></script>"#, "Scalar data-url"),
            (#"<script id="api-reference" type="application/json" data-configuration="{&quot;spec&quot;:{&quot;url&quot;:&quot;specs/fleet.yaml&quot;}}"></script>"#, "Scalar data-configuration"),
            (#"<script>Scalar.createApiReference('#app', { url: 'specs/fleet.yaml', proxyUrl: 'https://proxy.scalar.com' })</script>"#, "Scalar url"),
            (#"<elements-api apiDescriptionUrl="specs/fleet.yaml" router="hash" />"#, "Stoplight Elements apiDescriptionUrl"),
            (#"<rapi-doc spec-url = "specs/fleet.yaml" theme="dark"></rapi-doc>"#, "RapiDoc spec-url"),
            (#"<link rel="alternate" type="application/openapi+yaml" href="specs/fleet.yaml">"#, "link rel=alternate (application/openapi+yaml)"),
            (#"<link rel="service-desc" href="specs/fleet.yaml">"#, "link rel=service-desc"),
            (#"<p>Download the <a href="specs/fleet.openapi.yaml?v=2">OpenAPI file</a> or <a href="/blog/openapi-news">news</a>.</p>"#, "link"),
        ]
        for (markup, via) in cases {
            let target = markup.contains("fleet.openapi.yaml") ? "https://docs.kettle.example/guide/specs/fleet.openapi.yaml?v=2" : "https://docs.kettle.example/guide/specs/fleet.yaml"
            let site = Site(["https://docs.kettle.example/guide/": Self.html(markup), target: Self.yamlSpec("Fleet")])
            let r = await Self.run(site, "https://docs.kettle.example/guide/")
            #expect(r.specs.map(\.url.absoluteString) == [target], "\(via)")
            #expect(r.specs.first?.source.hasPrefix(via) == true, "\(via): \(r.specs.first?.source ?? "-")")
            #expect(!site.paths.contains { $0.contains("/blog/") }, "plain links that do not name a spec are not followed")
        }
    }

    @Test func linkHeaderAndBaseHref() async {
        var page = Self.html(#"<base href="https://docs.kettle.example/v9/"><a href="openapi.json">spec</a>"#)
        page.headers["link"] = #"</meta/service.json>; rel="service-desc"; type="application/openapi+json""#
        let site = Site([
            "https://docs.kettle.example/": page,
            "https://docs.kettle.example/v9/openapi.json": Self.spec("Base"),
            "https://docs.kettle.example/meta/service.json": Self.spec("From Link"),
        ])
        let r = await Self.run(site, "https://docs.kettle.example/")
        #expect(Set(r.specs.map(\.title)) == ["Base", "From Link"])
    }

    @Test func wellKnownPathsWhenThePageNamesNothing() async {
        let site = Site([
            "https://api.kettle.example/": Self.json(#"{"status": "ok", "url": "https://api.kettle.example/health"}"#),
            "https://api.kettle.example/v3/api-docs": Self.spec("Spring Kettles"),
        ])
        let r = await Self.run(site, "https://api.kettle.example")
        #expect(r.specs.map(\.title) == ["Spring Kettles"])
        #expect(r.specs.first?.source == "well-known /v3/api-docs")
        #expect(r.steps.contains { $0.summary == "checked /openapi.json – 404" })
        // A plain JSON `url` of an API response is not taken for a Swagger UI config.
        #expect(!site.paths.contains("https://api.kettle.example/health"))
        // Only the user's host.
        #expect(site.paths.allSatisfy { $0.hasPrefix("https://api.kettle.example/") })
    }

    @Test func wellKnownRelativeToThePageAndTheOrigin() {
        let urls = OpenAPIDiscovery.wellKnownURLs(for: URL(string: "https://kettle.example/docs/api/index.html")!).map(\.absoluteString)
        #expect(urls.prefix(2) == ["https://kettle.example/docs/api/openapi.json", "https://kettle.example/docs/api/openapi.yaml"])
        #expect(urls.contains("https://kettle.example/.well-known/api-catalog"))
        #expect(urls.contains("https://kettle.example/apis.json"))
        #expect(urls.contains("https://kettle.example/swagger/v1/swagger.json"))
        #expect(Set(urls).count == urls.count)
    }

    @Test func apiCatalogLinksetAndAPIsJSON() async {
        let catalog = Site([
            "https://kettle.example/": Self.html("<h1>Kettles</h1>"),
            "https://kettle.example/.well-known/api-catalog": DiscoveryResponse(status: 200, headers: ["Content-Type": "application/linkset+json"],
                body: Data(#"{"linkset": [{"anchor": "https://api.kettle.example/fleet", "service-desc": [{"href": "https://api.kettle.example/fleet/openapi.json", "type": "application/openapi+json"}]}]}"#.utf8)),
            "https://api.kettle.example/fleet/openapi.json": Self.spec("Fleet from catalog"),
        ])
        let r = await Self.run(catalog, "https://kettle.example/")
        #expect(r.specs.map(\.title) == ["Fleet from catalog"])
        #expect(r.specs.first?.source == "API catalog service-desc")

        let apis = Site([
            "https://kettle.example/": Self.html("<h1>Kettles</h1>"),
            "https://kettle.example/apis.json": Self.json(#"{"name": "Kettle", "apis": [{"name": "Fleet", "properties": [{"type": "Swagger", "url": "/specs/fleet-v2.json"}, {"type": "x-docs", "url": "/docs"}]}]}"#),
            "https://kettle.example/specs/fleet-v2.json": Self.json(#"{"swagger": "2.0", "info": {"title": "Fleet v2", "version": "1"}, "host": "kettle.example", "paths": {"/a": {"get": {"responses": {"200": {"description": "ok"}}}}}}"#),
        ])
        let a = await Self.run(apis, "https://kettle.example/")
        #expect(a.specs.map(\.title) == ["Fleet v2"])
        #expect(a.specs.first?.convertedFromSwagger2 == true && a.specs.first?.openAPIVersion == "2.0")
        #expect(a.specs.first?.suggestedFileName == "fleet-v2.swagger.json")
        #expect(!apis.paths.contains("https://kettle.example/docs"))
    }

    @Test func redirectsAreFollowedAndTheAuthHeaderStaysOnTheUsersHost() async {
        let site = Site([
            "https://kettle.example/docs": DiscoveryResponse(status: 301, headers: ["Location": "/docs/"]),
            "https://kettle.example/docs/": Self.html(#"<redoc spec-url="https://cdn.kettle-cdn.example/fleet.json"></redoc><a href="https://kettle.example/old/openapi.json">old</a>"#),
            "https://cdn.kettle-cdn.example/fleet.json": Self.spec("Fleet"),
            "https://kettle.example/old/openapi.json": DiscoveryResponse(status: 302, headers: ["Location": "https://cdn.kettle-cdn.example/fleet.json?copy=1"]),
            "https://cdn.kettle-cdn.example/fleet.json?copy=1": Self.spec("Fleet"),
        ])
        var options = DiscoveryOptions()
        options.authHeader = ("Authorization", "Bearer docs-token")
        let r = await Self.run(site, "https://kettle.example/docs", options: options)
        #expect(r.specs.count == 1, "the same document twice is listed once")
        #expect(r.specs.first?.alsoAt.map(\.absoluteString) == ["https://cdn.kettle-cdn.example/fleet.json?copy=1"])
        #expect(r.steps.first?.summary == "checked /docs – redirect to https://kettle.example/docs/")
        #expect(r.steps.contains { $0.summary == "checked https://cdn.kettle-cdn.example/fleet.json?copy=1 – same spec as above" })
        for request in site.requests {
            let own = request.url.host() == "kettle.example"
            #expect((request.headers["Authorization"] != nil) == own, "\(request.url)")
            #expect(request.timeout == 10)
        }
        // No auth header unless asked for.
        let plain = Site(site.routes)
        _ = await Self.run(plain, "https://kettle.example/docs")
        #expect(plain.requests.allSatisfy { $0.headers["Authorization"] == nil })
    }

    @Test func relativeURLsInScriptsResolveAgainstThePage() {
        let refs = DocsPageScanner.scanScriptReferences(#"SwaggerUIBundle({url: "openapi.json"})"#, pageURL: URL(string: "https://k.example/a/b/index.html")!)
        #expect(refs.map(\.url.absoluteString) == ["https://k.example/a/b/openapi.json"])
        #expect(DocsPageScanner.resolve("javascript:alert(1)", against: URL(string: "https://k.example/")!) == nil)
        #expect(DocsPageScanner.resolve("{{specUrl}}", against: URL(string: "https://k.example/")!) == nil)
        #expect(DocsPageScanner.resolve("//other.example/x.json", against: URL(string: "https://k.example/")!)?.absoluteString == "https://other.example/x.json")
        #expect(DocsPageScanner.looksLikeSpecPath("/v1/swagger.yml"))
        #expect(DocsPageScanner.looksLikeSpecPath("/specs/kettle.openapi.json?x=1"))
        #expect(!DocsPageScanner.looksLikeSpecPath("/blog/openapi-news"))
    }

    @Test func requestLimitAndPoliteConcurrency() async {
        // A page that names 40 candidates, none of them a spec.
        let links = (0..<40).map { #"<a href="/s\#($0)/openapi.json">s</a>"# }.joined()
        let site = Site(["https://kettle.example/": Self.html(links)], delay: .milliseconds(20))
        let r = await Self.run(site, "https://kettle.example/")
        #expect(r.requestCount == 25 && site.requests.count == 25)
        #expect(r.budgetExhausted)
        #expect(site.maxInFlight <= 4 && site.maxInFlight >= 2)
        #expect(r.steps.filter { $0.summary.hasSuffix("– 404") }.count == 24)
    }

    @Test func eachRequestTimesOut() async {
        let site = Site(["https://slow.kettle.example/openapi.json": Self.spec("Slow")], delay: .seconds(5))
        var options = DiscoveryOptions()
        options.timeout = 0.2
        options.maxRequests = 3
        let started = Date()
        let r = await Self.run(site, "https://slow.kettle.example/openapi.json", options: options)
        #expect(Date().timeIntervalSince(started) < 3)
        #expect(r.specs.isEmpty)
        #expect(r.steps.first?.summary == "checked /openapi.json – timed out")
    }

    @Test func cancellation() async {
        let links = (0..<20).map { #"<a href="/s\#($0)/openapi.json">s</a>"# }.joined()
        let site = Site(["https://kettle.example/": Self.html(links)], delay: .milliseconds(300))
        let task = Task { await Self.run(site, "https://kettle.example/") }
        try? await Task.sleep(for: .milliseconds(450))
        task.cancel()
        let r = await task.value
        #expect(r.cancelled)
        #expect(site.requests.count < 10)
    }

    @Test func progressIsReportedLive() async {
        let site = Site(["https://kettle.example/": Self.html(#"<a href="/openapi.yaml">x</a>"#), "https://kettle.example/openapi.yaml": Self.yamlSpec("K")])
        final class Box: @unchecked Sendable { var lines: [String] = []; let lock = NSLock() }
        let box = Box()
        _ = await OpenAPIDiscovery(fetcher: site.fetcher).run("https://kettle.example/") { step in box.lock.withLock { box.lines.append(step.summary) } }
        #expect(box.lines == ["checking /…", "checked / – page, 1 reference", "checking /openapi.yaml…", "checked /openapi.yaml – spec: K"])
    }

    @Test func brokenCandidatesAreReportedNotListed() async {
        let site = Site([
            "https://kettle.example/": Self.html(#"<a href="/broken/openapi.json">x</a><a href="/page/openapi">y</a>"#),
            "https://kettle.example/broken/openapi.json": Self.json(#"{"openapi": "4.0", "info": {}}"#),
            "https://kettle.example/page/openapi": Self.html("<p>Our OpenAPI docs are coming soon</p>"),
        ])
        let r = await Self.run(site, "https://kettle.example/")
        #expect(r.specs.isEmpty)
        #expect(r.steps.contains { $0.summary == "checked /page/openapi – an HTML page" })
    }
}
