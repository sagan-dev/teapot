import CryptoKit
import Foundation
import Security

/// A public key or shared secret that can check a JWS signature.
public struct JWTVerificationKey: @unchecked Sendable { // SecKey is immutable and thread-safe
    public enum Material {
        case hmac(Data)
        case rsa(SecKey)
        case p256(P256.Signing.PublicKey)
        case p384(P384.Signing.PublicKey)
        case p521(P521.Signing.PublicKey)
    }

    public var material: Material
    public var keyID: String?
    /// `alg` from a JWK, if present.
    public var algorithm: String?

    public init(_ material: Material, keyID: String? = nil, algorithm: String? = nil) {
        self.material = material
        self.keyID = keyID
        self.algorithm = algorithm
    }

    public var kindDescription: String {
        switch material {
        case .hmac: "shared secret"
        case .rsa(let k): "RSA \((SecKeyCopyAttributes(k) as? [String: Any])?[kSecAttrKeySizeInBits as String] as? Int ?? 0)"
        case .p256: "EC P-256"
        case .p384: "EC P-384"
        case .p521: "EC P-521"
        }
    }

    public static func secret(_ text: String, base64: Bool = false) -> JWTVerificationKey {
        let data = base64 ? (Base64URL.decode(text) ?? Data(base64Encoded: text) ?? Data(text.utf8)) : Data(text.utf8)
        return JWTVerificationKey(.hmac(data))
    }

    // MARK: Parsing

    public enum KeyError: Error, Equatable, CustomStringConvertible {
        case unrecognized
        case unsupported(String)
        case invalid(String)

        public var description: String {
            switch self {
            case .unrecognized: "Paste a PEM public key / certificate, a JWK or a JWKS"
            case .unsupported(let s): "Unsupported key: \(s)"
            case .invalid(let s): "Invalid key: \(s)"
            }
        }
    }

    /// PEM (`PUBLIC KEY`, `RSA PUBLIC KEY`, `CERTIFICATE`), a JWK or a JWKS (`{"keys": […]}`).
    public static func parse(_ text: String) throws -> [JWTVerificationKey] {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("{") {
            let json = try OrderedJSON.parse(t)
            if case .array(let keys)? = json["keys"] {
                let parsed = keys.compactMap { try? fromJWK($0) }
                guard !parsed.isEmpty else { throw KeyError.invalid("no usable key in the JWKS") }
                return parsed
            }
            return [try fromJWK(json)]
        }
        if t.contains("-----BEGIN") { return [try fromPEM(t)] }
        throw KeyError.unrecognized
    }

    public static func fromPEM(_ pem: String) throws -> JWTVerificationKey {
        let lines = pem.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let begin = lines.first(where: { $0.hasPrefix("-----BEGIN ") }) else { throw KeyError.unrecognized }
        let label = begin.replacingOccurrences(of: "-----BEGIN ", with: "").replacingOccurrences(of: "-----", with: "")
        let b64 = lines.filter { !$0.hasPrefix("-----") && !$0.contains(":") }.joined()
        guard let der = Data(base64Encoded: b64) else { throw KeyError.invalid("PEM body is not base64") }
        switch label {
        case "RSA PUBLIC KEY":
            return JWTVerificationKey(.rsa(try rsaKey(pkcs1: der)))
        case "PUBLIC KEY":
            return try fromSPKI(der)
        case "CERTIFICATE":
            guard let cert = SecCertificateCreateWithData(nil, der as CFData), let key = SecCertificateCopyKey(cert) else {
                throw KeyError.invalid("cannot read the certificate")
            }
            return try fromSecKey(key)
        default:
            throw KeyError.unsupported("PEM \(label) (private keys are never needed to verify)")
        }
    }

    static func fromSPKI(_ der: Data) throws -> JWTVerificationKey {
        if let k = try? P256.Signing.PublicKey(derRepresentation: der) { return JWTVerificationKey(.p256(k)) }
        if let k = try? P384.Signing.PublicKey(derRepresentation: der) { return JWTVerificationKey(.p384(k)) }
        if let k = try? P521.Signing.PublicKey(derRepresentation: der) { return JWTVerificationKey(.p521(k)) }
        // RSA: SEQUENCE { SEQUENCE { rsaEncryption, NULL }, BIT STRING { PKCS#1 } }
        var outer = DER.Reader(der)
        guard let spki = outer.read(tag: 0x30) else { throw KeyError.invalid("not a SubjectPublicKeyInfo") }
        var inner = DER.Reader(spki)
        guard let algID = inner.read(tag: 0x30), algID.range(of: DER.rsaEncryptionOID) != nil,
              let bits = inner.read(tag: 0x03), bits.first == 0 else {
            throw KeyError.unsupported("only RSA and EC P-256/384/521 public keys")
        }
        return JWTVerificationKey(.rsa(try rsaKey(pkcs1: bits.dropFirst())))
    }

    static func fromSecKey(_ key: SecKey) throws -> JWTVerificationKey {
        let attrs = SecKeyCopyAttributes(key) as? [String: Any] ?? [:]
        let type = attrs[kSecAttrKeyType as String] as? String
        if type == (kSecAttrKeyTypeRSA as String) { return JWTVerificationKey(.rsa(key)) }
        guard let data = SecKeyCopyExternalRepresentation(key, nil) as Data? else { throw KeyError.invalid("cannot export the key") }
        if let k = try? P256.Signing.PublicKey(x963Representation: data) { return JWTVerificationKey(.p256(k)) }
        if let k = try? P384.Signing.PublicKey(x963Representation: data) { return JWTVerificationKey(.p384(k)) }
        if let k = try? P521.Signing.PublicKey(x963Representation: data) { return JWTVerificationKey(.p521(k)) }
        throw KeyError.unsupported("certificate key type")
    }

    public static func fromJWK(_ jwk: OrderedJSON) throws -> JWTVerificationKey {
        func b64(_ k: String) throws -> Data {
            guard let s = jwk[k]?.stringValue, let d = Base64URL.decode(s) else { throw KeyError.invalid("JWK \"\(k)\" missing") }
            return d
        }
        let kid = jwk["kid"]?.stringValue
        let alg = jwk["alg"]?.stringValue
        switch jwk["kty"]?.stringValue {
        case "RSA":
            let pkcs1 = DER.sequence([DER.integer(try b64("n")), DER.integer(try b64("e"))])
            return JWTVerificationKey(.rsa(try rsaKey(pkcs1: pkcs1)), keyID: kid, algorithm: alg)
        case "EC":
            let raw = try b64("x") + b64("y")
            switch jwk["crv"]?.stringValue {
            case "P-256": return JWTVerificationKey(.p256(try P256.Signing.PublicKey(rawRepresentation: raw)), keyID: kid, algorithm: alg)
            case "P-384": return JWTVerificationKey(.p384(try P384.Signing.PublicKey(rawRepresentation: raw)), keyID: kid, algorithm: alg)
            case "P-521": return JWTVerificationKey(.p521(try P521.Signing.PublicKey(rawRepresentation: raw)), keyID: kid, algorithm: alg)
            case let c: throw KeyError.unsupported("curve \(c ?? "?")")
            }
        case "oct":
            return JWTVerificationKey(.hmac(try b64("k")), keyID: kid, algorithm: alg)
        case let k:
            throw KeyError.unsupported("kty \(k ?? "?")")
        }
    }

    static func rsaKey(pkcs1: Data) throws -> SecKey {
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(Data(pkcs1) as CFData, attrs as CFDictionary, &error) else {
            throw KeyError.invalid("RSA key: \(error?.takeRetainedValue().localizedDescription ?? "unknown")")
        }
        return key
    }
}

/// Result of a signature check.
public enum JWTSignatureVerdict: Hashable, Sendable {
    case valid(String)
    case invalid(String)
    case unverified(String)
    /// `alg: none` — the token is not signed at all.
    case algNone

    public var isValid: Bool { if case .valid = self { true } else { false } }

    public var title: String {
        switch self {
        case .valid: "Valid signature"
        case .invalid: "Invalid signature"
        case .unverified: "Signature not verified"
        case .algNone: "Unsigned token (alg: none)"
        }
    }

    public var detail: String {
        switch self {
        case .valid(let s), .invalid(let s), .unverified(let s): s
        case .algNone: "Anyone can forge this token; servers must reject alg none."
        }
    }
}

/// Verifies JWS signatures: HS256/384/512, RS256/384/512, PS256/384/512, ES256/384/512.
public enum JWTVerifier {
    public static let supportedAlgorithms = ["HS256", "HS384", "HS512", "RS256", "RS384", "RS512",
                                             "PS256", "PS384", "PS512", "ES256", "ES384", "ES512"]

    /// Tries `keys` (matching `kid` first). No keys → `.unverified`.
    public static func verify(_ jwt: JWT, keys: [JWTVerificationKey]) -> JWTSignatureVerdict {
        guard let alg = jwt.algorithm else { return .invalid("The header has no alg") }
        if alg.lowercased() == "none" { return .algNone }
        guard supportedAlgorithms.contains(alg) else { return .unverified("Algorithm \(alg) is not supported") }
        guard !keys.isEmpty else {
            return .unverified(alg.hasPrefix("HS") ? "Enter the shared secret to verify" : "Provide a public key, JWK/JWKS or fetch the issuer's JWKS")
        }
        var candidates = keys
        if let kid = jwt.keyID, keys.contains(where: { $0.keyID != nil }) {
            let matching = keys.filter { $0.keyID == kid }
            if matching.isEmpty { return .unverified("No key with kid \"\(kid)\" in the key set") }
            candidates = matching
        }
        var lastReason = "Signature does not match"
        for key in candidates {
            switch check(alg: alg, key: key, signature: jwt.signature, input: jwt.signingInput) {
            case .success(true):
                return .valid("\(alg) · \(key.kindDescription)" + (key.keyID.map { " · kid \($0)" } ?? ""))
            case .success(false):
                lastReason = "\(alg) signature does not match the \(key.kindDescription) key"
            case .failure(let reason):
                lastReason = reason.message
            }
        }
        return .invalid(lastReason)
    }

    struct Mismatch: Error { var message: String }

    static func check(alg: String, key: JWTVerificationKey, signature: Data, input: Data) -> Result<Bool, Mismatch> {
        let family = String(alg.prefix(2))
        let bits = String(alg.dropFirst(2))
        switch (family, key.material) {
        case ("HS", .hmac(let secret)):
            let k = SymmetricKey(data: secret)
            switch bits {
            case "256": return .success(HMAC<SHA256>.isValidAuthenticationCode(signature, authenticating: input, using: k))
            case "384": return .success(HMAC<SHA384>.isValidAuthenticationCode(signature, authenticating: input, using: k))
            default: return .success(HMAC<SHA512>.isValidAuthenticationCode(signature, authenticating: input, using: k))
            }
        case ("RS", .rsa(let k)), ("PS", .rsa(let k)):
            let algorithm: SecKeyAlgorithm = switch (family, bits) {
            case ("RS", "256"): .rsaSignatureMessagePKCS1v15SHA256
            case ("RS", "384"): .rsaSignatureMessagePKCS1v15SHA384
            case ("RS", _): .rsaSignatureMessagePKCS1v15SHA512
            case ("PS", "256"): .rsaSignatureMessagePSSSHA256
            case ("PS", "384"): .rsaSignatureMessagePSSSHA384
            default: .rsaSignatureMessagePSSSHA512
            }
            return .success(SecKeyVerifySignature(k, algorithm, input as CFData, signature as CFData, nil))
        case ("ES", .p256(let k)) where bits == "256":
            guard let s = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return .success(false) }
            return .success(k.isValidSignature(s, for: input))
        case ("ES", .p384(let k)) where bits == "384":
            guard let s = try? P384.Signing.ECDSASignature(rawRepresentation: signature) else { return .success(false) }
            return .success(k.isValidSignature(s, for: input))
        case ("ES", .p521(let k)) where bits == "512":
            guard let s = try? P521.Signing.ECDSASignature(rawRepresentation: signature) else { return .success(false) }
            return .success(k.isValidSignature(s, for: input))
        default:
            return .failure(Mismatch(message: "\(alg) cannot be verified with a \(key.kindDescription) key"))
        }
    }

    /// Fetches the issuer's JWKS (`<iss>/.well-known/openid-configuration` → `jwks_uri`).
    public static func fetchJWKS(issuer: String, client: OAuthClient) async throws -> [JWTVerificationKey] {
        guard let d = OIDCDiscovery.discoveryURL(forIssuer: issuer) else { throw OAuthError.invalidResponse("bad issuer URL") }
        let disc = try await client.discover(d)
        guard let jwks = disc.jwksURI else { throw OAuthError.invalidResponse("discovery has no jwks_uri") }
        return try await client.fetchKeys(jwks)
    }
}

extension OAuthClient {
    public func fetchKeys(_ url: URL) async throws -> [JWTVerificationKey] {
        let (data, response) = try await session.data(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw OAuthError.invalidResponse("JWKS returned \(status)") }
        return try JWTVerificationKey.parse(String(decoding: data, as: UTF8.self))
    }
}

/// Minimal DER helpers for RSA keys.
enum DER {
    /// 1.2.840.113549.1.1.1
    static let rsaEncryptionOID = Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01])

    static func length(_ n: Int) -> Data {
        if n < 0x80 { return Data([UInt8(n)]) }
        var bytes: [UInt8] = []
        var v = n
        while v > 0 { bytes.insert(UInt8(v & 0xFF), at: 0); v >>= 8 }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    static func tlv(_ tag: UInt8, _ content: Data) -> Data { Data([tag]) + length(content.count) + content }

    static func integer(_ bigEndian: Data) -> Data {
        var d = Data(bigEndian.drop { $0 == 0 })
        if d.isEmpty { d = Data([0]) }
        if d.first! & 0x80 != 0 { d.insert(0, at: 0) }
        return tlv(0x02, d)
    }

    static func sequence(_ items: [Data]) -> Data { tlv(0x30, items.reduce(Data(), +)) }

    struct Reader {
        var data: Data
        var i: Int

        init(_ data: Data) {
            self.data = Data(data)
            i = 0
        }

        /// Reads one element with `tag`, returning its contents.
        mutating func read(tag: UInt8) -> Data? {
            guard i < data.count, data[i] == tag, i + 1 < data.count else { return nil }
            var len = Int(data[i + 1])
            var p = i + 2
            if len & 0x80 != 0 {
                let n = len & 0x7F
                guard n <= 4, p + n <= data.count else { return nil }
                len = data[p..<p + n].reduce(0) { $0 << 8 | Int($1) }
                p += n
            }
            guard p + len <= data.count else { return nil }
            i = p + len
            return data[p..<p + len]
        }
    }
}
