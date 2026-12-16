import CryptoKit
import Foundation
import Security
import Testing
@testable import TeapotCore

/// Test-only token factory: every key is generated in memory for the test run.
enum TestJWT {
    static func b64(_ d: Data) -> String { Base64URL.encode(d) }

    static func json(_ s: String) -> String { b64(Data(s.utf8)) }

    static func unsigned(alg: String, kid: String? = nil, payload: String) -> String {
        let header = kid.map { #"{"alg":"\#(alg)","typ":"JWT","kid":"\#($0)"}"# } ?? #"{"alg":"\#(alg)","typ":"JWT"}"#
        return json(header) + "." + json(payload)
    }

    static let payload = #"{"iss":"https://id.teapot.example","sub":"kettle-42","aud":"teapot-api","scope":"brew pour","iat":1700000000,"exp":1700003600}"#

    static func hs(_ bits: Int, secret: String, payload: String = payload) -> String {
        let input = unsigned(alg: "HS\(bits)", payload: payload)
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac: Data = switch bits {
        case 256: Data(HMAC<SHA256>.authenticationCode(for: Data(input.utf8), using: key))
        case 384: Data(HMAC<SHA384>.authenticationCode(for: Data(input.utf8), using: key))
        default: Data(HMAC<SHA512>.authenticationCode(for: Data(input.utf8), using: key))
        }
        return input + "." + b64(mac)
    }

    static func rsaKeyPair() -> (private: SecKey, publicPKCS1: Data) {
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 2048,
                                    kSecAttrIsPermanent as String: false]
        let priv = SecKeyCreateRandomKey(attrs as CFDictionary, nil)!
        let pub = SecKeyCopyPublicKey(priv)!
        return (priv, SecKeyCopyExternalRepresentation(pub, nil)! as Data)
    }

    static func rsa(_ alg: String, key: SecKey, kid: String? = nil, payload: String = payload) -> String {
        let input = unsigned(alg: alg, kid: kid, payload: payload)
        let a: SecKeyAlgorithm = switch alg {
        case "RS256": .rsaSignatureMessagePKCS1v15SHA256
        case "RS384": .rsaSignatureMessagePKCS1v15SHA384
        case "RS512": .rsaSignatureMessagePKCS1v15SHA512
        case "PS256": .rsaSignatureMessagePSSSHA256
        case "PS384": .rsaSignatureMessagePSSSHA384
        default: .rsaSignatureMessagePSSSHA512
        }
        let sig = SecKeyCreateSignature(key, a, Data(input.utf8) as CFData, nil)! as Data
        return input + "." + b64(sig)
    }

    static func spkiPEM(rsaPKCS1 pkcs1: Data) -> String {
        let alg = DER.sequence([DER.rsaEncryptionOID, Data([0x05, 0x00])])
        let spki = DER.sequence([alg, DER.tlv(0x03, Data([0]) + pkcs1)])
        return pem(spki, label: "PUBLIC KEY")
    }

    static func pem(_ der: Data, label: String) -> String {
        "-----BEGIN \(label)-----\n" + der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
            + "\n-----END \(label)-----\n"
    }

    static func rsaJWK(pkcs1: Data, kid: String) -> String {
        var r = DER.Reader(pkcs1)
        var seq = DER.Reader(r.read(tag: 0x30)!)
        let n = seq.read(tag: 0x02)!.drop { $0 == 0 }
        let e = seq.read(tag: 0x02)!
        return #"{"kty":"RSA","kid":"\#(kid)","use":"sig","n":"\#(b64(Data(n)))","e":"\#(b64(Data(e)))"}"#
    }

    static func es256(_ key: P256.Signing.PrivateKey, kid: String? = nil, payload: String = payload) -> String {
        let input = unsigned(alg: "ES256", kid: kid, payload: payload)
        return input + "." + b64(try! key.signature(for: Data(input.utf8)).rawRepresentation)
    }

    static func es384(_ key: P384.Signing.PrivateKey) -> String {
        let input = unsigned(alg: "ES384", payload: payload)
        return input + "." + b64(try! key.signature(for: Data(input.utf8)).rawRepresentation)
    }

    static func es512(_ key: P521.Signing.PrivateKey) -> String {
        let input = unsigned(alg: "ES512", payload: payload)
        return input + "." + b64(try! key.signature(for: Data(input.utf8)).rawRepresentation)
    }

    static func ecJWK(_ key: P256.Signing.PublicKey, kid: String) -> String {
        let raw = key.rawRepresentation
        return #"{"kty":"EC","crv":"P-256","kid":"\#(kid)","x":"\#(b64(raw.prefix(32)))","y":"\#(b64(raw.suffix(32)))"}"#
    }
}

@Suite("JWT decode")
struct JWTDecodeTests {
    @Test func decodesHeaderPayloadAndClaims() throws {
        let jwt = try JWT(TestJWT.hs(256, secret: "kettle-secret"))
        #expect(jwt.algorithm == "HS256")
        #expect(jwt.type == "JWT")
        #expect(jwt.issuer == "https://id.teapot.example")
        #expect(jwt.payload["sub"]?.stringValue == "kettle-42")
        #expect(jwt.issuedAt == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(jwt.expiresAt == Date(timeIntervalSince1970: 1_700_003_600))
        // Pretty JSON keeps claim order.
        #expect(jwt.payloadText.hasPrefix("{\n  \"iss\": \"https://id.teapot.example\",\n  \"sub\""))
    }

    @Test func bearerPrefixIsAccepted() throws {
        let jwt = try JWT("Bearer " + TestJWT.hs(256, secret: "s3cr3t-value"))
        #expect(jwt.algorithm == "HS256")
    }

    @Test func detectsEncryptedTokens() {
        let jwe = TestJWT.json(#"{"alg":"RSA-OAEP","enc":"A256GCM"}"#) + ".abc.def.ghi.jkl"
        #expect(throws: JWT.DecodeError.encrypted) { try JWT(jwe) }
        #expect(JWT.candidates(in: "token=\(jwe)") == [jwe])
    }

    @Test func rejectsNonTokens() {
        #expect(throws: JWT.DecodeError.notAJWT) { try JWT("not-a-token") }
        #expect(throws: JWT.DecodeError.invalidJSON("header")) { try JWT("eyJub3Q.eyJhIjoxfQ.sig") }
    }

    @Test func timeValidity() throws {
        let jwt = try JWT(TestJWT.hs(256, secret: "kettle-secret"))
        #expect(jwt.timeValidity(now: Date(timeIntervalSince1970: 1_700_001_000)) == .valid)
        #expect(jwt.timeValidity(now: Date(timeIntervalSince1970: 1_700_010_000)) == .expired(Date(timeIntervalSince1970: 1_700_003_600)))
        let nbf = try JWT(TestJWT.hs(256, secret: "k3y-value", payload: #"{"nbf":1700000600,"exp":1700003600}"#))
        #expect(nbf.timeValidity(now: Date(timeIntervalSince1970: 1_700_000_000)) == .notYetValid(Date(timeIntervalSince1970: 1_700_000_600)))
        let forever = try JWT(TestJWT.hs(256, secret: "k3y-value", payload: #"{"sub":"x"}"#))
        #expect(forever.timeValidity() == .noExpiry)
    }

    @Test func relativeTimes() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(JWT.relative(now.addingTimeInterval(12 * 60 + 5), now: now) == "in 12 min")
        #expect(JWT.relative(now.addingTimeInterval(-3 * 3600), now: now) == "3 h ago")
        #expect(JWT.relative(now.addingTimeInterval(45), now: now) == "in 45 s")
        #expect(JWT.relative(now.addingTimeInterval(-2 * 86400), now: now) == "2 d ago")
    }

    @Test func findsTokensInResponseBodies() {
        let t1 = TestJWT.hs(256, secret: "kettle-secret")
        let body = #"{"access_token":"\#(t1)","token_type":"Bearer","note":"eyJnot.a.token"}"#
        #expect(JWT.candidates(in: body) == [t1])
    }
}

@Suite("JWT signature verification")
struct JWTVerifyTests {
    @Test(arguments: [256, 384, 512])
    func hmac(bits: Int) throws {
        let jwt = try JWT(TestJWT.hs(bits, secret: "a-shared-kettle-secret"))
        #expect(JWTVerifier.verify(jwt, keys: [.secret("a-shared-kettle-secret")]).isValid)
        #expect(JWTVerifier.verify(jwt, keys: [.secret("wrong-secret")]) == .invalid("HS\(bits) signature does not match the shared secret key"))
    }

    @Test func hmacWithBase64Secret() throws {
        let jwt = try JWT(TestJWT.hs(256, secret: "kettle"))
        #expect(JWTVerifier.verify(jwt, keys: [.secret(Base64URL.encode(Data("kettle".utf8)), base64: true)]).isValid)
    }

    @Test(arguments: ["RS256", "RS384", "RS512", "PS256", "PS384", "PS512"])
    func rsa(alg: String) throws {
        let (priv, pkcs1) = TestJWT.rsaKeyPair()
        let jwt = try JWT(TestJWT.rsa(alg, key: priv))
        let pem = try JWTVerificationKey.parse(TestJWT.spkiPEM(rsaPKCS1: pkcs1))
        #expect(JWTVerifier.verify(jwt, keys: pem).isValid)
        let pkcs1PEM = try JWTVerificationKey.parse(TestJWT.pem(pkcs1, label: "RSA PUBLIC KEY"))
        #expect(JWTVerifier.verify(jwt, keys: pkcs1PEM).isValid)
        let jwk = try JWTVerificationKey.parse(TestJWT.rsaJWK(pkcs1: pkcs1, kid: "k1"))
        #expect(JWTVerifier.verify(jwt, keys: jwk).isValid)
        let (_, other) = TestJWT.rsaKeyPair()
        let wrong = try JWTVerificationKey.parse(TestJWT.spkiPEM(rsaPKCS1: other))
        #expect(!JWTVerifier.verify(jwt, keys: wrong).isValid)
    }

    @Test func es256WithPEMAndJWK() throws {
        let key = P256.Signing.PrivateKey()
        let jwt = try JWT(TestJWT.es256(key))
        #expect(JWTVerifier.verify(jwt, keys: try JWTVerificationKey.parse(key.publicKey.pemRepresentation)).isValid)
        #expect(JWTVerifier.verify(jwt, keys: try JWTVerificationKey.parse(TestJWT.ecJWK(key.publicKey, kid: "ec1"))).isValid)
        let other = P256.Signing.PrivateKey()
        #expect(!JWTVerifier.verify(jwt, keys: try JWTVerificationKey.parse(other.publicKey.pemRepresentation)).isValid)
    }

    @Test func es384AndEs512() throws {
        let k384 = P384.Signing.PrivateKey()
        #expect(JWTVerifier.verify(try JWT(TestJWT.es384(k384)), keys: try JWTVerificationKey.parse(k384.publicKey.pemRepresentation)).isValid)
        let k521 = P521.Signing.PrivateKey()
        #expect(JWTVerifier.verify(try JWT(TestJWT.es512(k521)), keys: try JWTVerificationKey.parse(k521.publicKey.pemRepresentation)).isValid)
    }

    @Test func jwksSelectsKeyByKid() throws {
        let a = P256.Signing.PrivateKey(), b = P256.Signing.PrivateKey()
        let jwks = #"{"keys":[\#(TestJWT.ecJWK(a.publicKey, kid: "a")),\#(TestJWT.ecJWK(b.publicKey, kid: "b"))]}"#
        let keys = try JWTVerificationKey.parse(jwks)
        #expect(keys.count == 2)
        #expect(JWTVerifier.verify(try JWT(TestJWT.es256(b, kid: "b")), keys: keys) == .valid("ES256 · EC P-256 · kid b"))
        #expect(JWTVerifier.verify(try JWT(TestJWT.es256(b, kid: "zzz")), keys: keys) == .unverified("No key with kid \"zzz\" in the key set"))
    }

    @Test func algNoneAndConfusion() throws {
        let none = TestJWT.unsigned(alg: "none", payload: #"{"sub":"x"}"#) + "."
        #expect(JWTVerifier.verify(try JWT(none), keys: []) == .algNone)
        // An HS256 token must not verify against an RSA public key (algorithm confusion).
        let (_, pkcs1) = TestJWT.rsaKeyPair()
        let rsaKeys = try JWTVerificationKey.parse(TestJWT.spkiPEM(rsaPKCS1: pkcs1))
        let verdict = JWTVerifier.verify(try JWT(TestJWT.hs(256, secret: "x")), keys: rsaKeys)
        #expect(verdict == .invalid("HS256 cannot be verified with a RSA 2048 key"))
    }

    @Test func noKeyIsUnverified() throws {
        let verdict = JWTVerifier.verify(try JWT(TestJWT.hs(256, secret: "x")), keys: [])
        #expect(!verdict.isValid)
        #expect(verdict.title == "Signature not verified")
    }

    @Test func rejectsPrivateKeysAndGarbage() {
        #expect(throws: JWTVerificationKey.KeyError.unrecognized) { try JWTVerificationKey.parse("hello") }
        #expect(throws: (any Error).self) { try JWTVerificationKey.parse("-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----") }
    }

    @Test func fetchesJWKSThroughDiscovery() async throws {
        let key = P256.Signing.PrivateKey()
        let jwks = #"{"keys":[\#(TestJWT.ecJWK(key.publicKey, kid: "idp-1"))]}"#
        let portBox = PortBox()
        let server = try TestServer { req in
            let base = "http://127.0.0.1:\(portBox.port)"
            switch req.path {
            case "/realms/tea/.well-known/openid-configuration":
                return .init(status: 200, headers: ["Content-Type": "application/json"],
                             body: Data(#"{"issuer":"\#(base)/realms/tea","jwks_uri":"\#(base)/realms/tea/certs"}"#.utf8))
            case "/realms/tea/certs":
                return .init(status: 200, body: Data(jwks.utf8))
            default:
                return .init(status: 404)
            }
        }
        portBox.port = try await server.start()
        defer { server.stop() }
        let keys = try await JWTVerifier.fetchJWKS(issuer: "http://127.0.0.1:\(portBox.port)/realms/tea", client: OAuthClient())
        #expect(JWTVerifier.verify(try JWT(TestJWT.es256(key, kid: "idp-1")), keys: keys).isValid)
    }
}

final class PortBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _port: UInt16 = 0
    var port: UInt16 {
        get { lock.withLock { _port } }
        set { lock.withLock { _port = newValue } }
    }
}
