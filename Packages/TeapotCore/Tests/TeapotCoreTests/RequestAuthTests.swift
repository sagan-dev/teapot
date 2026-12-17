import Foundation
import Testing
@testable import TeapotCore

@Suite("Digest, OAuth 1.0a and AWS Signature V4", .serialized)
struct RequestAuthTests {
    // MARK: Digest

    @Test func digestRFC2617Example() throws {
        let challenge = try #require(DigestChallenge.parse([
            #"Digest realm="testrealm@host.com", qop="auth,auth-int", nonce="dcd98b7102dd2f0e8b11d0f600bfb0c093", opaque="5ccc069c403ebaf9f0171e9517f40e41""#,
        ]))
        #expect(challenge.qop == ["auth", "auth-int"])
        let header = try #require(DigestAuth.authorization(
            challenge: challenge, credentials: DigestCredentials(username: "Mufasa", password: "Circle Of Life"),
            method: "GET", uri: "/dir/index.html", body: nil, cnonce: "0a4f113b", nc: 1))
        #expect(header.contains(#"response="6629fae49393a05397450978507c4ef1""#))
        #expect(header.contains("nc=00000001"))
        #expect(header.contains(#"opaque="5ccc069c403ebaf9f0171e9517f40e41""#))
    }

    @Test func digestRFC7616SHA256Example() throws {
        let challenge = try #require(DigestChallenge.parse([
            #"Basic realm="x", Digest realm="http-auth@example.org", qop="auth, auth-int", algorithm=SHA-256, nonce="7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v", opaque="FQhe/qaU925kfnzjCev0ciny7QMkPqMAFRtzCUYo5tdS""#,
        ]))
        #expect(challenge.algorithm == "SHA-256")
        let header = try #require(DigestAuth.authorization(
            challenge: challenge, credentials: DigestCredentials(username: "Mufasa", password: "Circle of Life"),
            method: "GET", uri: "/dir/index.html", body: nil, cnonce: "f2/wE4q74E6zIJEtWaHKaf5wv/H5QzzpXusqGemxURZJ", nc: 1))
        #expect(header.contains(#"response="753927fa0e85d155564e2e272a28d1802ca10daf4496794697cf8db5856cb6c1""#))
    }

    @Test func digestHeaderSyntaxIsJetBrains() throws {
        let file = HTTPFileParser().parse("GET http://127.0.0.1/x\nAuthorization: Digest tea pot\n")
        let prepared = try RequestBuilder(resolver: VariableResolver(layers: []), baseDirectory: nil).build(file.requests[0])
        #expect(prepared.digest == DigestCredentials(username: "tea", password: "pot"))
        #expect(!prepared.headers.contains { $0.name == "Authorization" })
        #expect(prepared.curlCommand.contains("--digest -u 'tea:pot'"))
        #expect(Redactor().redact(prepared).digest?.password == Redactor.mask)
        // A complete Digest header is sent as written.
        let raw = HTTPFileParser().parse(#"GET http://127.0.0.1/x"# + "\n" + #"Authorization: Digest username="a", realm="b""# + "\n")
        let p2 = try RequestBuilder(resolver: VariableResolver(layers: []), baseDirectory: nil).build(raw.requests[0])
        #expect(p2.digest == nil)
    }

    static func digestServer(_ req: TestServer.Request) -> TestServer.Response {
        let challenge = #"Digest realm="tea@127.0.0.1", qop="auth", nonce="n-418", opaque="op", algorithm=MD5"#
        guard let auth = req.headers["authorization"], auth.hasPrefix("Digest ") else {
            return .init(status: 401, headers: ["WWW-Authenticate": challenge])
        }
        let params = AuthParams.parse(String(auth.dropFirst(7)))
        let expected = DigestAuth.authorization(
            challenge: DigestChallenge.parse([challenge])!, credentials: DigestCredentials(username: "tea", password: "earl-grey"),
            method: req.method, uri: req.path, body: nil, cnonce: params["cnonce"] ?? "", nc: Int(params["nc"] ?? "", radix: 16) ?? 0)
        let ok = expected.map { AuthParams.parse(String($0.dropFirst(7)))["response"] == params["response"] } ?? false
        return ok ? .init(status: 200, body: Data(#"{"authenticated":true}"#.utf8)) : .init(status: 401, headers: ["WWW-Authenticate": challenge])
    }

    @Test func digestRoundTripAgainstLocalServer() async throws {
        let server = try TestServer(handler: Self.digestServer)
        let port = try await server.start()
        defer { server.stop() }
        for (password, status) in [("earl-grey", 200), ("wrong", 401)] {
            let file = HTTPFileParser().parse("GET http://127.0.0.1:\(port)/digest?q=1\nAuthorization: Digest tea \(password)\n")
            let prepared = try RequestBuilder(resolver: VariableResolver(layers: []), baseDirectory: nil).build(file.requests[0])
            let r = try await HTTPExecutor().execute(prepared)
            #expect(r.statusCode == status)
            #expect(r.digestChallenged)
            #expect(r.request.headers.contains { $0.name == "Authorization" && $0.value.contains(#"uri="/digest?q=1""#) })
        }
    }

    // MARK: OAuth 1.0a

    /// The signing example of the X (Twitter) API documentation.
    @Test func oauth1HMACSHA1KnownSignature() throws {
        var p = OAuth1Parameters()
        p.consumerKey = "xvz1evFS4wEEPTGEFPHBog"
        p.consumerSecret = "kAcSOqF21Fu85e7zjz7ZN2U4ZRhfV3WpwPAoE3Z7kBw"
        p.token = "370773112-GmHxMAgYyLbNEtIKZeRNFsMKPR9EyMZeS9weJAEb"
        p.tokenSecret = "LswwdoUaIvS8ltyTt5jkRh4J50vUPVVHtR2YPi5kE"
        p.nonce = "kYjzVBB8Y0ZFabxSWbWovY3uYSQ2pTgmZeNu2VS4cg"
        p.timestamp = "1318622958"
        let signed = try OAuth1Signer.sign(
            method: "POST", url: URL(string: "https://api.twitter.com/1.1/statuses/update.json?include_entities=true")!,
            headers: [HTTPHeader(name: "Content-Type", value: "application/x-www-form-urlencoded")],
            body: Data("status=Hello%20Ladies%20%2b%20Gentlemen%2c%20a%20signed%20OAuth%20request%21".utf8), parameters: p)
        let auth = try #require(signed.headers.first { $0.name == "Authorization" }?.value)
        #expect(auth.hasPrefix("OAuth "))
        #expect(auth.contains(#"oauth_signature="hCtSmYh%2BiHYCEqBWrE7C7hYmtUk%3D""#))
    }

    @Test func oauth1TagInHTTPFile() throws {
        let text = """
        # @oauth1 consumerKey={{ck}} consumerSecret="s e" token=t tokenSecret=ts signatureMethod=HMAC-SHA256 realm=tea
        GET http://127.0.0.1:8080/oauth?b=2&a=1
        """
        let file = HTTPFileParser().parse(text)
        let prepared = try RequestBuilder(resolver: VariableResolver(layers: [["ck": "key-1"]]), baseDirectory: nil).build(file.requests[0])
        let auth = try #require(prepared.headers.first { $0.name == "Authorization" }?.value)
        #expect(auth.hasPrefix(#"OAuth realm="tea", oauth_consumer_key="key-1""#))
        #expect(auth.contains(#"oauth_signature_method="HMAC-SHA256""#))
        #expect(auth.contains(#"oauth_token="t""#))

        let query = HTTPFileParser().parse("# @oauth1 consumerKey=k consumerSecret=s in=query signatureMethod=PLAINTEXT\nGET http://h.test/x?a=1")
        let q = try RequestBuilder(resolver: VariableResolver(layers: []), baseDirectory: nil).build(query.requests[0])
        #expect(q.url.query?.contains("oauth_signature=s%26") == true)
        #expect(q.url.query?.hasPrefix("a=1&oauth_consumer_key=k") == true)

        let bad = HTTPFileParser().parse("# @oauth1 consumerKey=k colour=red\nGET http://h.test/x")
        #expect(throws: RequestBuildError.self) { try RequestBuilder(resolver: VariableResolver(layers: []), baseDirectory: nil).build(bad.requests[0]) }
    }

    @Test func authTagPairs() {
        let pairs = AuthTagParser.pairs(#"a=1 b="x \"y\" z" c={{$random.integer(1, 9)}} d="#)
        #expect(pairs.map(\.key) == ["a", "b", "c", "d"])
        #expect(pairs[1].value == #"x "y" z"#)
        #expect(pairs[2].value == "{{$random.integer(1, 9)}}")
        #expect(AuthTagParser.format([("k", "v"), ("s", "a b"), ("e", "")]) == #"k=v s="a b" e="""#)
    }

    // MARK: AWS Signature V4

    /// `get-vanilla` of the AWS SigV4 test suite.
    @Test func awsGetVanilla() throws {
        let p = AWSSigV4Parameters(accessKey: "AKIDEXAMPLE", secretKey: "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY",
                                   region: "us-east-1", service: "service")
        let signed = try AWSSigV4Signer.sign(method: "GET", url: URL(string: "https://example.amazonaws.com/")!,
                                             headers: [HTTPHeader(name: "X-Amz-Date", value: "20150830T123600Z")], body: nil, parameters: p)
        let auth = try #require(signed.headers.first { $0.name == "Authorization" }?.value)
        #expect(auth == "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request, SignedHeaders=host;x-amz-date, Signature=5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31")
    }

    @Test func awsTagAddsDateTokenAndS3PayloadHash() throws {
        let text = """
        # @aws-sigv4 accessKey={{ak}} secretKey={{sk}} region=eu-central-1 service=s3 sessionToken=tok
        PUT https://bucket.s3.eu-central-1.amazonaws.com/tea%20pot.txt?x-id=PutObject
        Content-Type: text/plain

        hello
        """
        let file = HTTPFileParser().parse(text)
        let prepared = try RequestBuilder(resolver: VariableResolver(layers: [["ak": "AKID", "sk": "SECRET"]]), baseDirectory: nil)
            .build(file.requests[0])
        let names = Set(prepared.headers.map { $0.name.lowercased() })
        #expect(names.isSuperset(of: ["x-amz-date", "x-amz-security-token", "x-amz-content-sha256", "authorization"]))
        let auth = try #require(prepared.headers.first { $0.name == "Authorization" }?.value)
        #expect(auth.contains("/eu-central-1/s3/aws4_request"))
        #expect(auth.contains("SignedHeaders=content-type;host;x-amz-content-sha256;x-amz-date;x-amz-security-token"))
        #expect(prepared.headers.first { $0.name == "X-Amz-Content-Sha256" }?.value
            == "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
    }
}
