import Foundation
import Testing
@testable import TeapotCore

@Suite("Cookies: RFC 6265 parsing and matching")
struct CookieParsingTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let url = URL(string: "https://shop.teapot.example/api/orders/42")!

    func parse(_ header: String, _ url: URL? = nil) -> SetCookieParser.Result {
        SetCookieParser.parse(header, url: url ?? self.url, now: now)
    }

    @Test func hostOnlyDefaultsAndDefaultPath() throws {
        let c = try #require(parse("session=abc123").cookie)
        #expect(c.name == "session")
        #expect(c.value == "abc123")
        #expect(c.domain == "shop.teapot.example")
        #expect(c.hostOnly)
        #expect(c.path == "/api/orders") // default-path: up to the last '/'
        #expect(c.isSession)
        #expect(!c.secure && !c.httpOnly)
    }

    @Test func attributesAreParsedCaseInsensitively() throws {
        let c = try #require(parse("id=7; DOMAIN=.Teapot.Example; path=/; SECURE; HttpOnly; SameSite=lax").cookie)
        #expect(c.domain == "teapot.example")
        #expect(!c.hostOnly)
        #expect(c.path == "/")
        #expect(c.secure)
        #expect(c.httpOnly)
        #expect(c.sameSite == "Lax")
    }

    @Test func maxAgeWinsOverExpires() throws {
        let c = try #require(parse("a=1; Expires=Wed, 21 Oct 2015 07:28:00 GMT; Max-Age=60").cookie)
        #expect(c.expires == now.addingTimeInterval(60))
        let past = try #require(parse("a=1; Max-Age=0").cookie)
        #expect(past.isExpired(at: now))
        #expect(parse("a=1; Max-Age=abc").maxAge == nil)
    }

    @Test func expiresDateFormats() {
        let rfc1123 = CookieDate.parse("Wed, 21 Oct 2026 07:28:00 GMT")
        let rfc850 = CookieDate.parse("Wednesday, 21-Oct-26 07:28:00 GMT")
        let asctime = CookieDate.parse("Wed Oct 21 07:28:00 2026")
        #expect(rfc1123 != nil)
        #expect(rfc1123 == rfc850)
        #expect(rfc1123 == asctime)
        #expect(CookieDate.parse("not a date") == nil)
        #expect(CookieDate.format(rfc1123!) == "Wed, 21 Oct 2026 07:28:00 GMT")
    }

    @Test func quotedValueAndMissingEquals() {
        #expect(parse(#"q="hello world""#).cookie?.value == "hello world")
        #expect(parse("novalue").cookie == nil)
        #expect(parse("=x").cookie == nil)
    }

    @Test func foreignAndPublicSuffixDomainsAreRejected() {
        #expect(parse("a=1; Domain=other.example").rejection?.contains("does not match") == true)
        #expect(parse("a=1; Domain=example").rejection?.contains("public suffix") == true)
        // A single-label host may set its own name as Domain.
        let local = SetCookieParser.parse("a=1; Domain=localhost", url: URL(string: "http://localhost/x")!, now: now)
        #expect(local.cookie?.domain == "localhost")
    }

    @Test func invalidPathAttributeFallsBackToDefault() {
        #expect(parse("a=1; Path=relative").cookie?.path == "/api/orders")
    }

    @Test func domainMatching() {
        #expect(Cookie.domainMatches(host: "a.b.teapot.example", domain: "teapot.example"))
        #expect(Cookie.domainMatches(host: "teapot.example", domain: "teapot.example"))
        #expect(!Cookie.domainMatches(host: "evilteapot.example", domain: "teapot.example"))
        #expect(!Cookie.domainMatches(host: "10.0.0.1", domain: "0.0.1"))
    }

    @Test func pathMatching() {
        #expect(Cookie.pathMatches(requestPath: "/api", cookiePath: "/api"))
        #expect(Cookie.pathMatches(requestPath: "/api/x", cookiePath: "/api"))
        #expect(Cookie.pathMatches(requestPath: "/api/x", cookiePath: "/api/"))
        #expect(!Cookie.pathMatches(requestPath: "/apix", cookiePath: "/api"))
        #expect(!Cookie.pathMatches(requestPath: "/", cookiePath: "/api"))
    }

    @Test func secureAndHostOnlyMatching() {
        let secure = Cookie(name: "s", value: "1", domain: "teapot.example", secure: true)
        #expect(secure.matches(URL(string: "https://teapot.example/")!))
        #expect(!secure.matches(URL(string: "http://teapot.example/")!))
        let hostOnly = Cookie(name: "h", value: "1", domain: "teapot.example", hostOnly: true)
        #expect(!hostOnly.matches(URL(string: "https://www.teapot.example/")!))
        let domain = Cookie(name: "d", value: "1", domain: "teapot.example", hostOnly: false)
        #expect(domain.matches(URL(string: "https://www.teapot.example/")!))
    }

    @Test func splittingFoldedSetCookieHeaders() {
        let folded = "a=1; Expires=Wed, 21 Oct 2026 07:28:00 GMT; Path=/, b=2; HttpOnly,c=3"
        #expect(SetCookieParser.split(folded) == ["a=1; Expires=Wed, 21 Oct 2026 07:28:00 GMT; Path=/", "b=2; HttpOnly", "c=3"])
    }
}

@Suite("Cookie jar")
struct CookieJarTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func sendsMatchingCookiesInRFCOrder() {
        let jar = CookieJar()
        let url = URL(string: "https://teapot.example/api/orders")!
        jar.store(setCookieHeaders: ["root=r; Path=/", "api=a; Path=/api", "other=o; Path=/admin"], from: url, now: now)
        #expect(jar.cookieHeader(for: url, now: now) == "api=a; root=r")
        #expect(jar.cookieHeader(for: URL(string: "https://teapot.example/")!, now: now) == "root=r")
    }

    @Test func replacementKeepsCreationAndDeletionRemoves() throws {
        let jar = CookieJar()
        let url = URL(string: "http://localhost/")!
        jar.store(setCookieHeaders: ["s=1"], from: url, now: now)
        let created = try #require(jar.all(now: now).first).creation
        jar.store(setCookieHeaders: ["s=2"], from: url, now: now.addingTimeInterval(10))
        let c = try #require(jar.all(now: now).first)
        #expect(c.value == "2")
        #expect(c.creation == created)
        jar.store(setCookieHeaders: ["s=gone; Expires=Thu, 01 Jan 1970 00:00:00 GMT"], from: url, now: now)
        #expect(jar.all(now: now).isEmpty)
    }

    @Test func expiredCookiesAreNotSent() {
        let jar = CookieJar()
        let url = URL(string: "http://localhost/")!
        jar.store(setCookieHeaders: ["short=1; Max-Age=5"], from: url, now: now)
        #expect(jar.cookieHeader(for: url, now: now.addingTimeInterval(1)) == "short=1")
        #expect(jar.cookieHeader(for: url, now: now.addingTimeInterval(6)) == nil)
    }

    @Test func capacityEvictsLeastRecentlyUsed() {
        let jar = CookieJar(capacity: 2)
        let url = URL(string: "http://localhost/")!
        jar.store(setCookieHeaders: ["a=1"], from: url, now: now)
        jar.store(setCookieHeaders: ["b=1"], from: url, now: now.addingTimeInterval(1))
        _ = jar.cookies(for: url, now: now.addingTimeInterval(2)) // touches a and b
        jar.store(setCookieHeaders: ["c=1"], from: url, now: now.addingTimeInterval(3))
        #expect(jar.all(now: now).count == 2)
    }

    @Test func persistsAndReloads() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jar-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CookieJarStore(directory: dir)
        let dev = store.jar(for: "dev")
        dev.store(setCookieHeaders: ["sid=dev-1; Max-Age=3600", "temp=1"], from: URL(string: "http://localhost/")!)
        store.jar(for: "prod").store(setCookieHeaders: ["sid=prod-1"], from: URL(string: "http://localhost/")!)
        store.saveAll()

        let reloaded = CookieJarStore(directory: dir)
        #expect(Set(reloaded.jar(for: "dev").all().map(\.pair)) == ["sid=dev-1", "temp=1"])
        #expect(reloaded.jar(for: "prod").all().map(\.pair) == ["sid=prod-1"])
        #expect(reloaded.jar(for: nil).all().isEmpty)
        reloaded.jar(for: "dev").clearSessionCookies()
        #expect(reloaded.jar(for: "dev").all().map(\.pair) == ["sid=dev-1"])
    }

    @Test func jetBrainsCookieFileRoundTrip() throws {
        let text = """
        # domain\tpath\tname\tvalue\tdate
        .teapot.example\t/\tuserId\t0x4d2\t-1
        localhost\t/api\ttheme\tdark\tWed, 21 Oct 2037 07:28:00 GMT
        """
        let jar = CookieJar()
        #expect(jar.importJetBrains(text, now: now) == 2)
        let user = try #require(jar.all(now: now).first { $0.name == "userId" })
        #expect(!user.hostOnly)
        #expect(user.domain == "teapot.example")
        #expect(user.expires == JetBrainsCookieFile.never)
        let theme = try #require(jar.all(now: now).first { $0.name == "theme" })
        #expect(theme.hostOnly)
        #expect(theme.path == "/api")
        let out = jar.jetBrainsText(now: now)
        #expect(out.hasPrefix(JetBrainsCookieFile.header))
        #expect(out.contains(".teapot.example\t/\tuserId\t0x4d2\t-1"))
        #expect(out.contains("localhost\t/api\ttheme\tdark\tWed, 21 Oct 2037 07:28:00 GMT"))
    }

    @Test func manualCookieHeaderOverridesJarByName() {
        let jar = [Cookie(name: "theme", value: "light", domain: "x"), Cookie(name: "sid", value: "s1", domain: "x")]
        #expect(CookieHeader.merge(manual: ["theme=dark; lang=pl"], jar: jar) == ["theme=dark", "lang=pl", "sid=s1"])
    }
}

@Suite("Cookies over HTTP", .serialized)
struct CookieExecutionTests {
    static func route(_ req: TestServer.Request) -> TestServer.Response {
        switch req.path {
        case "/login":
            return .init(status: 200, multiHeaders: [
                ("Set-Cookie", "sid=s-42; Path=/; HttpOnly"),
                ("Set-Cookie", "theme=green; Expires=Wed, 21 Oct 2037 07:28:00 GMT; Path=/"),
            ])
        case "/hop":
            return .init(status: 302, headers: ["Location": "/whoami"], multiHeaders: [("Set-Cookie", "hop=1; Path=/")])
        case "/whoami":
            return .init(status: 200, body: Data((req.headers["cookie"] ?? "").utf8))
        default:
            return .init(status: 404)
        }
    }

    func runFile(_ text: String, jar: CookieJar) async throws -> [ExchangeResult] {
        let server = try TestServer(handler: Self.route)
        let port = try await server.start()
        defer { server.stop() }
        var context = RunContext(file: HTTPFileParser().parse(text), environment: ["host": "http://127.0.0.1:\(port)"])
        context.cookieJar = jar
        return await RequestRunner(globals: GlobalVariableStore()).runAll(context: context)
    }

    @Test func jarStoresAndSendsCookiesAcrossRequestsAndRedirects() async throws {
        let jar = CookieJar()
        let results = try await runFile("""
        ### Login
        GET {{host}}/login

        > {%
        client.test("cookies", () => {
          client.assert(response.cookies().length === 2, "two cookies");
          client.assert(response.cookiesByName("sid")[0].httpOnly === true, "httpOnly");
          client.assert(response.cookiesByName("theme")[0].value === "green", "value");
        });
        %}

        ### Redirect sets a cookie on the hop
        GET {{host}}/hop

        ### Manual header wins by name
        GET {{host}}/whoami
        Cookie: theme=dark; extra=1
        """, jar: jar)
        #expect(results.count == 3)
        #expect(results[0].tests.map(\.passed) == [true])
        #expect(results[0].response?.cookies.count == 2)
        // The redirect target received the jar cookies plus the hop's own cookie.
        let afterHop = results[1].response?.bodyText ?? ""
        #expect(afterHop.contains("sid=s-42"))
        #expect(afterHop.contains("hop=1"))
        #expect(results[1].response?.cookies.map(\.raw) == ["hop=1; Path=/"])
        let manual = results[2].response?.bodyText ?? ""
        #expect(manual.hasPrefix("theme=dark; extra=1"))
        #expect(manual.contains("sid=s-42"))
        #expect(!manual.contains("theme=green"))
        #expect(Set(jar.all().map(\.name)) == ["sid", "theme", "hop"])
    }

    @Test func noCookieJarTagDoesNotSave() async throws {
        let jar = CookieJar()
        let results = try await runFile("""
        # @no-cookie-jar
        GET {{host}}/login
        """, jar: jar)
        #expect(results[0].response?.cookies.count == 2)
        #expect(jar.isEmpty)
    }
}
