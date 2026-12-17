import Foundation
import Security
import Testing
@testable import TeapotCore

/// PEM / DER client certificates: a throw-away EC key and a self-signed certificate are made in
/// memory (nothing is committed or written to the Keychain) and combined into an identity.
@Suite("PEM / DER client identities")
struct PEMIdentityTests {
    struct Material {
        var key: SecKey
        var certificate: Data
        /// SEC1 `ECPrivateKey` DER.
        var sec1: Data
    }

    static func makeMaterial() throws -> Material {
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits as String: 256]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error), let pub = SecKeyCopyPublicKey(key),
              let x963 = SecKeyCopyExternalRepresentation(key, &error) as Data?,
              let pubData = SecKeyCopyExternalRepresentation(pub, &error) as Data? else { throw error!.takeRetainedValue() as Error }
        let d = x963.suffix(32)
        let curve = DERCoder.oid("1.2.840.10045.3.1.7")
        let name = DERCoder.sequence([DERCoder.set([DERCoder.sequence([DERCoder.oid("2.5.4.3"), DERCoder.tlv(0x0C, Data("Teapot Test Client".utf8))])])])
        let ecdsaSHA256 = DERCoder.sequence([DERCoder.oid("1.2.840.10045.4.3.2")])
        let spki = DERCoder.sequence([DERCoder.sequence([DERCoder.oid("1.2.840.10045.2.1"), curve]), DERCoder.tlv(0x03, Data([0]) + pubData)])
        let validity = DERCoder.sequence([DERCoder.tlv(0x17, Data("260101000000Z".utf8)), DERCoder.tlv(0x17, Data("361231000000Z".utf8))])
        let tbs = DERCoder.sequence([DERCoder.explicit(0, DERCoder.integer(2)), DERCoder.integer(418), ecdsaSHA256, name, validity, name, spki])
        guard let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, tbs as CFData, &error) as Data? else {
            throw error!.takeRetainedValue() as Error
        }
        let cert = DERCoder.sequence([tbs, ecdsaSHA256, DERCoder.tlv(0x03, Data([0]) + signature)])
        let sec1 = DERCoder.sequence([DERCoder.integer(1), DERCoder.octetString(d), DERCoder.explicit(0, curve), DERCoder.explicit(1, DERCoder.tlv(0x03, Data([0]) + pubData))])
        return Material(key: key, certificate: cert, sec1: sec1)
    }

    static func pem(_ der: Data, _ label: String) -> String {
        let b64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN \(label)-----\n\(b64)\n-----END \(label)-----\n"
    }

    func check(_ identity: ClientIdentity, _ m: Material) throws {
        var cert: SecCertificate?
        SecIdentityCopyCertificate(identity.identity, &cert)
        #expect(cert.map { SecCertificateCopyData($0) as Data } == m.certificate)
        var key: SecKey?
        SecIdentityCopyPrivateKey(identity.identity, &key)
        let message = Data("short and stout".utf8)
        let signature = try #require(key.flatMap { SecKeyCreateSignature($0, .ecdsaSignatureMessageX962SHA256, message as CFData, nil) as Data? })
        #expect(SecKeyVerifySignature(SecKeyCopyPublicKey(m.key)!, .ecdsaSignatureMessageX962SHA256, message as CFData, signature as CFData, nil))
        #expect(identity.summary.contains("Teapot Test Client"))
    }

    @Test func pemCertificateWithSEC1AndPKCS8Keys() throws {
        let m = try Self.makeMaterial()
        let certPEM = Data(Self.pem(m.certificate, "CERTIFICATE").utf8)
        try check(PEMIdentity.identity(certificate: certPEM, key: Data(Self.pem(m.sec1, "EC PRIVATE KEY").utf8), passphrase: nil, name: "c.pem"), m)
        let pkcs8 = try #require(PEMIdentity.pkcs8(sec1: m.sec1))
        try check(PEMIdentity.identity(certificate: certPEM, key: Data(Self.pem(pkcs8, "PRIVATE KEY").utf8), passphrase: nil, name: "c.pem"), m)
        // Combined PEM (certificate and key in one file) and DER files.
        let combined = Data((Self.pem(m.certificate, "CERTIFICATE") + Self.pem(pkcs8, "PRIVATE KEY")).utf8)
        try check(PEMIdentity.identity(certificate: combined, key: nil, passphrase: nil, name: "c.pem"), m)
        try check(PEMIdentity.identity(certificate: m.certificate, key: m.sec1, passphrase: nil, name: "c.der"), m)
    }

    @Test func clearErrors() throws {
        let m = try Self.makeMaterial()
        let certPEM = Data(Self.pem(m.certificate, "CERTIFICATE").utf8)
        #expect(throws: PEMIdentity.Failure.noKey("c.pem")) { try PEMIdentity.identity(certificate: certPEM, key: nil, passphrase: nil, name: "c.pem") }
        let legacy = Data("-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,00\n\nAAAA\n-----END RSA PRIVATE KEY-----\n".utf8)
        #expect(throws: PEMIdentity.Failure.legacyEncryptedKey("c.pem")) {
            try PEMIdentity.identity(certificate: certPEM, key: legacy, passphrase: nil, name: "c.pem")
        }
        #expect(throws: PEMIdentity.Failure.noCertificate("x.pem")) { try PEMIdentity.identity(certificate: Data("nope".utf8), key: nil, passphrase: nil, name: "x.pem") }
        // A key that does not belong to the certificate.
        let other = try Self.makeMaterial()
        #expect(throws: (any Error).self) { try PEMIdentity.identity(certificate: certPEM, key: other.sec1, passphrase: nil, name: "c.pem") }
    }

    @Test func loaderUsesClientCertificateKey() throws {
        let m = try Self.makeMaterial()
        let dir = try scratch("pem-identity")
        defer { try? FileManager.default.removeItem(at: dir) }
        try Self.pem(m.certificate, "CERTIFICATE").write(to: dir.appendingPathComponent("client.crt"), atomically: true, encoding: .utf8)
        try Self.pem(m.sec1, "EC PRIVATE KEY").write(to: dir.appendingPathComponent("client.key"), atomically: true, encoding: .utf8)
        let spec = SSLConfigurationSpec(clientCertificate: .init(path: "client.crt"), clientCertificateKey: .init(path: "client.key"))
        let (tls, errors) = NetworkSettingsLoader.tlsSettings(spec, baseDirectory: dir, passphrase: nil)
        #expect(errors.isEmpty, "\(errors)")
        try check(try #require(tls.clientIdentity), m)
    }

    /// RSA PKCS#1 and encrypted PKCS#8 files made with `openssl` (opt-in: TEAPOT_PEM_FIXTURES=<dir>
    /// with client.crt, rsa.key (PKCS#1), enc.key (PKCS#8, passphrase "teapot")).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TEAPOT_PEM_FIXTURES"] != nil))
    func opensslFiles() throws {
        let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TEAPOT_PEM_FIXTURES"]!)
        let cert = try Data(contentsOf: dir.appendingPathComponent("client.crt"))
        let rsa = try PEMIdentity.identity(certificate: cert, key: Data(contentsOf: dir.appendingPathComponent("rsa.key")), passphrase: nil, name: "rsa")
        #expect(rsa.summary.contains("rsa"))
        let enc = try PEMIdentity.identity(certificate: cert, key: Data(contentsOf: dir.appendingPathComponent("enc.key")), passphrase: "teapot", name: "enc")
        #expect(enc.summary.contains("enc"))
        #expect(throws: PEMIdentity.Failure.passphraseRequired("enc")) {
            try PEMIdentity.identity(certificate: cert, key: Data(contentsOf: dir.appendingPathComponent("enc.key")), passphrase: nil, name: "enc")
        }
    }
}
