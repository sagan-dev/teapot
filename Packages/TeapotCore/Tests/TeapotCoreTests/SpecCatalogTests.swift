import Foundation
import Testing
@testable import TeapotCore

/// Find OpenAPI with a directory in the APIs.guru list.json format, against a shortened list.
@Suite("Spec directories")
struct SpecCatalogTests {
    typealias Site = DiscoveryTests.Site

    static let list = DiscoveryTests.json("""
        {
          "kettle.example": {"preferred": "2.0", "versions": {
            "1.0": {"swaggerUrl": "https://api.apis.guru/v2/specs/kettle.example/1.0/openapi.json", "info": {"title": "Old"}},
            "2.0": {"swaggerUrl": "https://api.apis.guru/v2/specs/kettle.example/2.0/openapi.json",
                    "swaggerYamlUrl": "https://api.apis.guru/v2/specs/kettle.example/2.0/openapi.yaml",
                    "openapiVer": "3.0.0", "info": {"title": "Kettle Fleet API", "x-origin": [{"format": "openapi", "url": "https://raw.githubusercontent.com/kettle/openapi/main/fleet.yaml"}]}}}},
          "teapots.example:brewing": {"preferred": "v1", "versions": {
            "v1": {"swaggerYamlUrl": "https://api.apis.guru/v2/specs/teapots.example/brewing/v1/openapi.yaml", "info": {"title": "Brewing"}}}},
          "other.example": {"preferred": "1", "versions": {"1": {"swaggerUrl": "https://api.apis.guru/v2/specs/other.example/1/openapi.json"}}}
        }
        """)

    static func catalogSite(_ extra: [String: DiscoveryResponse] = [:]) -> Site {
        var routes = ["https://directory.kettle.example/list.json": Self.list,
                      "https://api.apis.guru/v2/specs/kettle.example/2.0/openapi.json": DiscoveryTests.spec("Kettle Fleet API", ops: 4)]
        routes.merge(extra) { a, _ in a }
        return Site(routes)
    }

    static let source = SpecCatalog(name: "Kettle Directory", listURL: URL(string: "https://directory.kettle.example/list.json")!)

    static func options(cache: URL?) -> DiscoveryOptions {
        var o = DiscoveryOptions()
        o.catalogs = [source]
        o.catalogCacheDirectory = cache
        return o
    }

    @Test func entriesUseThePreferredVersionAndOrigins() throws {
        let entries = SpecCatalog.entries(in: Self.list.body)
        #expect(entries.map(\.key) == ["kettle.example", "other.example", "teapots.example:brewing"])
        let kettle = try #require(entries.first)
        #expect(kettle.specURL.absoluteString == "https://api.apis.guru/v2/specs/kettle.example/2.0/openapi.json")
        #expect(kettle.hosts == ["kettle.example", "raw.githubusercontent.com"])
        // Only a YAML URL: that one.
        #expect(entries[2].specURL.absoluteString.hasSuffix("brewing/v1/openapi.yaml"))
    }

    @Test func matchedByHostParentDomainAndServiceKey() {
        let entries = SpecCatalog.entries(in: Self.list.body)
        #expect(SpecCatalog.matches(entries, host: "kettle.example").map(\.key) == ["kettle.example"])
        #expect(SpecCatalog.matches(entries, host: "api.kettle.example").map(\.key) == ["kettle.example"])
        #expect(SpecCatalog.matches(entries, host: "www.docs.kettle.example").map(\.key) == ["kettle.example"])
        #expect(SpecCatalog.matches(entries, host: "teapots.example").map(\.key) == ["teapots.example:brewing"])
        #expect(SpecCatalog.matches(entries, host: "raw.githubusercontent.com").map(\.key) == ["kettle.example"])
        #expect(SpecCatalog.matches(entries, host: "brewhouse.example").isEmpty)
        #expect(SpecCatalog.matches(entries, host: "example").isEmpty, "no match on a bare TLD")
    }

    @Test func discoveryListsTheDirectorysSpec() async throws {
        let site = Self.catalogSite(["https://docs.kettle.example/": DiscoveryTests.html("<p>Welcome</p>")])
        let r = await DiscoveryTests.run(site, "https://docs.kettle.example/", options: Self.options(cache: nil))
        #expect(r.specs.map(\.title) == ["Kettle Fleet API"])
        #expect(r.specs.first?.source == "Kettle Directory")
        #expect(r.specs.first?.operationCount == 4)
        #expect(r.steps.first?.summary == "checked https://directory.kettle.example/list.json – 1 link to specs")
        // The site's own well-known paths are still probed (a directory hit is not the site's own spec).
        #expect(site.paths.contains("https://docs.kettle.example/openapi.json"))
        // Nothing else of the directory's host.
        #expect(site.paths.filter { $0.contains("apis.guru") || $0.contains("directory.") }.count == 2)
    }

    @Test func everySourceHasItsOwnCacheFile() {
        let dir = URL(fileURLWithPath: "/tmp/c")
        let other = SpecCatalog(name: "Other", listURL: URL(string: "https://specs.kettle.example/list.json")!)
        #expect(Self.source.cacheFile(in: dir) != other.cacheFile(in: dir))
    }

    @Test func theTeapotCatalogComesAfterAPIsGuru() {
        #expect(SpecCatalog.defaultSources.map(\.name) == ["APIs.guru", "Teapot Catalog"])
        #expect(SpecCatalog.defaultSources.map(\.listURL.absoluteString) == [
            "https://api.apis.guru/v2/list.json",
            "https://raw.githubusercontent.com/sagan-dev/teapot-catalog/main/v2/list.json",
        ])
        let dir = URL(fileURLWithPath: "/tmp/c")
        #expect(Set(SpecCatalog.defaultSources.map { $0.cacheFile(in: dir) }).count == 2)
    }

    /// The Teapot catalog's shape: one spec under the provider's key and under more keys for
    /// the domains its tenants are served from, with absolute spec URLs.
    static let teapotList = DiscoveryTests.json("""
        {
          "cidaas.com": {"added": "2026-12-19T15:03:15.809Z", "preferred": "latest", "versions": {"latest": {
            "swaggerUrl": "https://raw.githubusercontent.com/sagan-dev/teapot-catalog/main/v2/specs/cidaas.com/latest/openapi.json",
            "swaggerYamlUrl": "https://raw.githubusercontent.com/sagan-dev/teapot-catalog/main/v2/specs/cidaas.com/latest/openapi.yaml",
            "openapiVer": "3.2.0", "info": {"title": "cidaas API", "x-providerName": "cidaas.com",
              "x-origin": [{"format": "openapi", "version": "3.2.0", "url": "https://docs.cidaas.com/reference/users.yaml"}]}}}},
          "cidaas.de": {"preferred": "latest", "versions": {"latest": {
            "swaggerUrl": "https://raw.githubusercontent.com/sagan-dev/teapot-catalog/main/v2/specs/cidaas.com/latest/openapi.json", "info": {"title": "cidaas API"}}}},
          "cidaas.eu": {"preferred": "latest", "versions": {"latest": {
            "swaggerUrl": "https://raw.githubusercontent.com/sagan-dev/teapot-catalog/main/v2/specs/cidaas.com/latest/openapi.json", "info": {"title": "cidaas API"}}}}
        }
        """)

    @Test func aTenantDomainFindsTheSpecThroughAnAliasKey() throws {
        let entries = SpecCatalog.entries(in: Self.teapotList.body)
        let spec = "https://raw.githubusercontent.com/sagan-dev/teapot-catalog/main/v2/specs/cidaas.com/latest/openapi.json"
        for (host, key) in [("docs.cidaas.com", "cidaas.com"), ("www.cidaas.com", "cidaas.com"),
                            ("acme.cidaas.de", "cidaas.de"), ("demo.cidaas.eu", "cidaas.eu")] {
            let found = SpecCatalog.matches(entries, host: host)
            #expect(found.map(\.key) == [key], "\(host)")
            #expect(found.first?.specURL.absoluteString == spec)
        }
        #expect(SpecCatalog.matches(entries, host: "cidaas.example").isEmpty)
    }

    /// Against the published list and spec: `TEAPOT_LIVE_CATALOG=1 swift test --filter SpecCatalog`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TEAPOT_LIVE_CATALOG"] != nil))
    func liveTeapotCatalogFindsCidaas() async throws {
        let fetcher: DiscoveryFetcher = { request in
            var r = URLRequest(url: request.url, timeoutInterval: request.timeout)
            for (k, v) in request.headers { r.setValue(v, forHTTPHeaderField: k) }
            let (data, response) = try await URLSession.shared.data(for: r)
            let http = response as? HTTPURLResponse
            return DiscoveryResponse(status: http?.statusCode ?? 0, headers: (http?.allHeaderFields as? [String: String]) ?? [:], body: data)
        }
        let catalog = try #require(SpecCatalog.defaultSources.last)
        let (entries, _, error) = await catalog.load(cacheDirectory: nil, fetcher: fetcher, timeout: 30)
        #expect(error == nil)
        for host in ["docs.cidaas.com", "acme.cidaas.de", "demo.cidaas.eu"] {
            #expect(SpecCatalog.matches(entries, host: host).first?.specURL.path().hasSuffix("/cidaas.com/latest/openapi.json") == true, "\(host)")
        }
        var options = DiscoveryOptions()
        options.catalogs = [catalog]
        options.timeout = 60
        let r = await OpenAPIDiscovery(options: options, fetcher: fetcher).run("https://demo.cidaas.de/")
        let spec = try #require(r.specs.first { $0.source == "Teapot Catalog" })
        #expect(spec.title == "cidaas API")
        #expect(spec.operationCount > 500)
    }

    @Test func noHitForAnUnknownHost() async {
        let site = Self.catalogSite(["https://docs.brewhouse.example/": DiscoveryTests.html("<p>Docs</p>")])
        let r = await DiscoveryTests.run(site, "https://docs.brewhouse.example/", options: Self.options(cache: nil))
        #expect(r.specs.isEmpty)
        #expect(r.steps.first?.summary == "checked https://directory.kettle.example/list.json – 0 links to specs")
    }

    @Test func theListIsCachedOnDisk() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("apis-guru-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = Self.source.cacheFile(in: dir)
        let site = Self.catalogSite(["https://api.kettle.example/openapi.json": DiscoveryTests.spec("Own")])
        _ = await DiscoveryTests.run(site, "https://api.kettle.example/openapi.json", options: Self.options(cache: dir))
        #expect(FileManager.default.fileExists(atPath: cache.path))
        let second = Self.catalogSite(["https://api.kettle.example/openapi.json": DiscoveryTests.spec("Own")])
        let r = await DiscoveryTests.run(second, "https://api.kettle.example/openapi.json", options: Self.options(cache: dir))
        #expect(!second.paths.contains(Self.source.listURL.absoluteString))
        #expect(r.steps.first?.purpose == "Kettle Directory directory (cached)")
        // The URL itself was a spec: the directory's candidates are dropped.
        #expect(r.specs.map(\.title) == ["Own"])

        // Older than maxAge: fetched again.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -25 * 3600)], ofItemAtPath: cache.path)
        let third = Self.catalogSite()
        _ = await DiscoveryTests.run(third, "https://api.kettle.example/", options: Self.options(cache: dir))
        #expect(third.paths.first == Self.source.listURL.absoluteString)
    }
}
