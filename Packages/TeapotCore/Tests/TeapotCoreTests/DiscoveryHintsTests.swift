import Foundation
import Testing
@testable import TeapotCore

/// Find OpenAPI hints: pages that build their specs in the browser, OpenID Connect configurations.
@Suite("OpenAPI discovery hints")
struct DiscoveryHintsTests {
    typealias Site = DiscoveryTests.Site

    static func page(head: String, body: String) -> DiscoveryResponse {
        DiscoveryResponse(status: 200, headers: ["Content-Type": "text/html; charset=utf-8"],
                          body: Data("<!doctype html><html><head>\(head)</head><body>\(body)</body></html>".utf8))
    }

    /// The shape of a docusaurus-plugin-openapi-docs site (unquoted attributes as minified).
    static let docusaurusPage = page(
        head: #"<meta charset="UTF-8"><meta name=generator content="Docusaurus v3.10.2"><title>OpenAPI | Kettle Docs</title>"#,
        body: """
            <nav><a href="/docs/intro">Docs</a></nav>
            <ul>
              <li><a href="/openapi/downloads?spec=authentication">Authentication</a></li>
              <li><a href="/openapi/downloads?spec=app-settings">App settings</a></li>
              <li><a class="x" href=/openapi/downloads?spec=users>Users</a></li>
              <li><a href="/openapi/downloads?spec=authentication">Authentication (again)</a></li>
            </ul>
            """)

    static let oidcConfiguration = DiscoveryTests.json("""
        {"issuer":"https://id.kettle.example","authorization_endpoint":"https://id.kettle.example/authz","token_endpoint":"https://id.kettle.example/token",
         "jwks_uri":"https://id.kettle.example/.well-known/jwks.json","scopes_supported":["openid","profile"]}
        """)

    @Test func docusaurusDownloadLinksGiveAHintWhenNothingIsFound() async throws {
        let site = Site(["https://docs.kettle.example/openapi": Self.docusaurusPage])
        let r = await DiscoveryTests.run(site, "https://docs.kettle.example/openapi")
        #expect(r.specs.isEmpty)
        #expect(r.hints.count == 1)
        guard case .browserBuiltDocs(let docs) = try #require(r.hints.first) else { Issue.record("expected browser-built docs"); return }
        #expect(docs.generator == "Docusaurus v3.10.2")
        #expect(docs.specNames == ["authentication", "app-settings", "users"])
        #expect(docs.downloads.first?.url.absoluteString == "https://docs.kettle.example/openapi/downloads?spec=authentication")
        #expect(docs.downloadPageURL.absoluteString == "https://docs.kettle.example/openapi/downloads")
        #expect(docs.message == "This page builds the spec files in the browser, so Teapot can't fetch them directly. Download the file on the page (e.g. Downloads → authentication) and drag it here.")
        // The download links are pages, not specs: they are not fetched.
        #expect(!site.paths.contains { $0.contains("spec=") })
    }

    @Test func noHintWhenASpecIsFound() async {
        let site = Site([
            "https://docs.kettle.example/openapi": Self.docusaurusPage,
            "https://docs.kettle.example/openapi.json": DiscoveryTests.spec("Kettle Fleet API"),
        ])
        let r = await DiscoveryTests.run(site, "https://docs.kettle.example/openapi")
        #expect(r.specs.map(\.title) == ["Kettle Fleet API"])
        #expect(r.hints.isEmpty)
    }

    @Test func generatorAndDownloadLinksAreBothRequired() {
        let url = URL(string: "https://docs.kettle.example/api")!
        // Download links without a known generator.
        #expect(DiscoveryHints.browserBuiltDocs(html: #"<meta name="generator" content="WordPress 6.5"><a href="/downloads?spec=fleet">x</a>"#, pageURL: url) == nil)
        #expect(DiscoveryHints.browserBuiltDocs(html: #"<a href="/downloads?spec=fleet">x</a>"#, pageURL: url) == nil)
        // A known generator without download links (an ordinary Docusaurus site).
        #expect(DiscoveryHints.browserBuiltDocs(html: #"<meta name="generator" content="Docusaurus v3.1"><a href="/docs/intro">Intro</a><a href="/blog?page=2">More</a>"#, pageURL: url) == nil)
        // Redocly / Scalar with a plain downloads link; generator attribute order does not matter.
        let redocly = DiscoveryHints.browserBuiltDocs(html: #"<meta content="Redocly" name="generator"><a href="downloads">Get the files</a>"#, pageURL: url)
        #expect(redocly?.generator == "Redocly")
        #expect(redocly?.specNames == [])
        #expect(redocly?.downloadPageURL.absoluteString == "https://docs.kettle.example/downloads")
        #expect(redocly?.message.contains("(e.g. Downloads)") == true)
        let scalar = DiscoveryHints.browserBuiltDocs(html: #"<meta name="generator" content="Scalar"><a href="/ref/download?spec=fleet&amp;format=yaml">YAML</a>"#, pageURL: url)
        #expect(scalar?.specNames == ["fleet"])
        #expect(scalar?.downloads.first?.url.absoluteString == "https://docs.kettle.example/ref/download?spec=fleet&format=yaml")
    }

    @Test func openIDConfigurationIsRecognisedAndOffersTheIssuer() async throws {
        let site = Site(["https://id.kettle.example/.well-known/openid-configuration": Self.oidcConfiguration])
        let r = await DiscoveryTests.run(site, "https://id.kettle.example/.well-known/openid-configuration")
        #expect(r.specs.isEmpty)
        #expect(r.hints.count == 1)
        guard case .openIDConfiguration(let oidc) = try #require(r.hints.first) else { Issue.record("expected OIDC"); return }
        #expect(oidc.issuer == "https://id.kettle.example")
        #expect(oidc.url.absoluteString == "https://id.kettle.example/.well-known/openid-configuration")
        #expect(oidc.message.hasPrefix("This is an OpenID Connect sign-in configuration, not an API description."))
        #expect(r.steps.first?.summary == "checked /.well-known/openid-configuration – OpenID Connect configuration, not a spec")
    }

    @Test func openIDConfigurationHintStaysWhenASpecIsFoundToo() async {
        let site = Site([
            "https://id.kettle.example/.well-known/openid-configuration": Self.oidcConfiguration,
            "https://id.kettle.example/openapi.json": DiscoveryTests.spec("Kettle Identity API"),
        ])
        let r = await DiscoveryTests.run(site, "https://id.kettle.example/.well-known/openid-configuration")
        #expect(r.specs.map(\.title) == ["Kettle Identity API"])
        #expect(r.hints.count == 1)
    }

    @Test func openIDConfigurationNeedsIssuerAndAnEndpointAndNoSpecKeys() {
        let url = URL(string: "https://id.kettle.example/.well-known/openid-configuration")!
        #expect(DiscoveryHints.openIDConfiguration(json: #"{"issuer": "https://id.kettle.example", "token_endpoint": "https://id.kettle.example/t"}"#, url: url)?.issuer == "https://id.kettle.example")
        #expect(DiscoveryHints.openIDConfiguration(json: #"{"issuer": "https://id.kettle.example", "jwks_uri": "https://id.kettle.example/k"}"#, url: url) == nil)
        #expect(DiscoveryHints.openIDConfiguration(json: #"{"authorization_endpoint": "https://id.kettle.example/a"}"#, url: url) == nil)
        #expect(DiscoveryHints.openIDConfiguration(json: #"{"openapi": "3.1.0", "issuer": "x", "token_endpoint": "y"}"#, url: url) == nil)
        #expect(DiscoveryHints.openIDConfiguration(json: #"{"issuer": "", "token_endpoint": "y"}"#, url: url) == nil)
        #expect(DiscoveryHints.openIDConfiguration(json: "[1, 2]", url: url) == nil)
    }
}
