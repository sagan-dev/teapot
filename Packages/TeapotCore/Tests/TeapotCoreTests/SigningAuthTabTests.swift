import Foundation
import Testing
@testable import TeapotCore

@Suite("Auth tab: OAuth 1.0a and AWS Signature V4")
struct SigningAuthTabTests {
    private func auth(_ text: String) throws -> RequestAuth {
        let form = try #require(RequestForm(text: text, requestIndex: 0))
        let def = HTTPFileParser().parse(text).requests[0]
        return RequestAuth(headers: form.headers, tags: def.tags)
    }

    private func set(_ new: RequestAuth, in text: String) throws -> String {
        let form = try #require(RequestForm(text: text, requestIndex: 0))
        let def = HTTPFileParser().parse(text).requests[0]
        return try RequestFormEditor.apply(new.edits(from: form.headers, tags: def.tags), toRequest: 0, in: text)
    }

    @Test func readsTheDirectives() throws {
        let o = try auth("# @oauth1 consumerKey={{ck}} consumerSecret=\"a b\" signatureMethod=HMAC-SHA256\nGET /a\n")
        guard case .oauth1(let p) = o else { Issue.record("\(o)"); return }
        #expect(p.value("consumerKey") == "{{ck}}")
        #expect(p.value("consumer_secret") == "a b")
        #expect(o.kind == .oauth1)
        let s = try auth("// @aws-sigv4 accessKey=AK secretKey={{sk}} region=eu-west-1 service=s3\nGET /a\n")
        guard case .awsSigV4(let q) = s else { Issue.record("\(s)"); return }
        #expect(q.value("region") == "eu-west-1")
        // Unknown keys stay read-only (the tab would drop them).
        #expect(try auth("# @oauth1 consumerKey=k colour=green\nGET /a\n") == .readOnly("# @oauth1 with colour"))
    }

    @Test func editsInPlaceKeepingTheMarker() throws {
        let text = "### s3\n// @aws-sigv4 accessKey=AK secretKey={{sk}} region=eu-west-1 service=s3\nGET https://b.s3.amazonaws.com/x\nAccept: */*\n"
        guard case .awsSigV4(let p) = try auth(text) else { Issue.record("not sigv4"); return }
        let out = try set(.awsSigV4(p.setting("region", "us-east-1")), in: text)
        #expect(out == "### s3\n// @aws-sigv4 accessKey=AK secretKey={{sk}} region=us-east-1 service=s3\nGET https://b.s3.amazonaws.com/x\nAccept: */*\n")
        // An optional key goes away when emptied; values with spaces are quoted.
        let token = try set(.awsSigV4(p.setting("sessionToken", "{{st}}")), in: text)
        #expect(token.contains("service=s3 sessionToken={{st}}\n"))
        guard case .awsSigV4(let q) = try auth(token) else { Issue.record("not sigv4"); return }
        #expect(try set(.awsSigV4(q.setting("sessionToken", "", removeWhenEmpty: true)), in: token) == text)
    }

    @Test func switchingTypes() throws {
        let text = "GET /a\nAuthorization: Bearer {{token}}\n"
        let o = try set(RequestAuth.oauth1Template, in: text)
        // The Bearer header stays as a comment (not sent).
        #expect(o == "# @oauth1 consumerKey={{consumerKey}} consumerSecret={{consumerSecret}} token={{oauthToken}} tokenSecret={{oauthTokenSecret}}\nGET /a\n# Authorization: Bearer {{token}}\n")
        let s = try set(RequestAuth.sigV4Template, in: o)
        #expect(s == "# @aws-sigv4 accessKey={{awsAccessKey}} secretKey={{awsSecretKey}} region=us-east-1 service=execute-api\nGET /a\n# Authorization: Bearer {{token}}\n")
        #expect(try set(.bearer(token: "{{token}}"), in: s) == "GET /a\nAuthorization: Bearer {{token}}\n# Authorization: Bearer {{token}}\n")
    }

    @Test func signsWhatTheTabWrites() throws {
        var text = "GET https://api.example/teas\n"
        text = try set(.oauth1([.init("consumerKey", "ck"), .init("consumerSecret", "cs")]), in: text)
        let def = HTTPFileParser().parse(text).requests[0]
        let built = try RequestBuilder(resolver: VariableResolver(fileVariables: [:], environment: [:]), baseDirectory: nil).build(def)
        let header = try #require(built.headers.first { $0.name == "Authorization" }?.value)
        #expect(header.hasPrefix("OAuth ") && header.contains("oauth_consumer_key=\"ck\""))
        #expect(RequestAuth.oauth1([.init("in", "query")]).maskedHeader?.hasPrefix("oauth_* query") == true)
    }

    @Test func switchingKeepsOneAuthorizationHeader() throws {
        // A directive with an Authorization header still in the request: Bearer takes that header over.
        let both = "# @oauth1 consumerKey=ck consumerSecret={{cs}}\nGET /a\nAuthorization: Bearer old\nAccept: */*\n"
        let bearer = try set(.bearer(token: "{{token}}"), in: both)
        #expect(bearer == "GET /a\nAuthorization: Bearer {{token}}\nAccept: */*\n")
        // Bearer → OAuth 1.0a: the header is commented out, not lost.
        let signed = try set(RequestAuth.oauth1Template, in: "GET /a\nAuthorization: Bearer {{token}}\nAccept: */*\n")
        #expect(signed == "# @oauth1 consumerKey={{consumerKey}} consumerSecret={{consumerSecret}} token={{oauthToken}} tokenSecret={{oauthTokenSecret}}\nGET /a\n# Authorization: Bearer {{token}}\nAccept: */*\n")
        #expect(HTTPFileParser().parse(signed).requests[0].headers.map(\.name) == ["Accept"])
        // And back: one Authorization header (the commented one stays a comment).
        let back = try set(.bearer(token: "{{token}}"), in: signed)
        let form = try #require(RequestForm(text: back, requestIndex: 0))
        #expect(form.headers.filter { $0.name == "Authorization" }.count == 1)
    }

    @Test func sameValuesWrittenDifferentlyAreNotRewritten() throws {
        let text = "#   @aws-sigv4   accessKey=AK  secretKey={{sk}} region=\"eu-west-1\" service=s3 sessionToken={{$random.integer(1, 9)}}\nGET /a\n"
        guard case .awsSigV4(let p) = try auth(text) else { Issue.record("not sigv4"); return }
        #expect(try set(.awsSigV4(p), in: text) == text)
        // A real change still rewrites the line.
        #expect(try set(.awsSigV4(p.setting("region", "us-east-1")), in: text) != text)
    }
}
