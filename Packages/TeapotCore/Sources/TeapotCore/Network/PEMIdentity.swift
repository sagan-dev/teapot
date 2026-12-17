import CommonCrypto
import CryptoKit
import Foundation
import Security

/// A client identity from a PEM / DER certificate and a separate (or bundled) private key —
/// JetBrains `clientCertificate` + `clientCertificateKey`.
///
/// Apple platforms only create `SecIdentity`s from PKCS#12 data (or Keychain items), so the
/// certificate and key are wrapped into a PKCS#12 structure in memory (key bag encrypted with
/// `pbeWithSHAAnd3-KeyTripleDES-CBC`, SHA-1 MAC, a random one-time password) and imported with
/// `SecPKCS12Import` + `kSecImportToMemoryOnly`: public API, nothing is written to the Keychain.
///
/// Keys: PKCS#8 (`BEGIN PRIVATE KEY`), RSA PKCS#1 (`BEGIN RSA PRIVATE KEY`), EC SEC1
/// (`BEGIN EC PRIVATE KEY`), PEM or DER; encrypted PKCS#8 (`BEGIN ENCRYPTED PRIVATE KEY`) with the
/// certificate passphrase. Legacy OpenSSL-encrypted PEM keys (`Proc-Type: 4,ENCRYPTED`) are not read.
public enum PEMIdentity {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case noCertificate(String)
        case noKey(String)
        case legacyEncryptedKey(String)
        case passphraseRequired(String)
        case unsupportedKey(String)
        case importFailed(String, OSStatus)

        static let convertHint = "or convert to PKCS#12: `openssl pkcs12 -export -in cert.pem -inkey key.pem -out client.p12`"

        public var description: String {
            switch self {
            case .noCertificate(let p): "No certificate in \(p) (PEM `BEGIN CERTIFICATE` or DER)"
            case .noKey(let p): "No private key for \(p) — set clientCertificateKey (PEM or DER) \(Self.convertHint)"
            case .legacyEncryptedKey(let p):
                "\(p): OpenSSL legacy-encrypted PEM keys are not supported — `openssl pkcs8 -topk8 -in key.pem -out key-pkcs8.pem`, \(Self.convertHint)"
            case .passphraseRequired(let p): "\(p) is an encrypted private key — set hasCertificatePassphrase and the passphrase in Network Settings"
            case .unsupportedKey(let p): "\(p): unrecognised private key format \(Self.convertHint)"
            case .importFailed(let p, let status):
                status == errSecAuthFailed ? "Wrong passphrase for the private key \(p)"
                    : "Could not combine the certificate and key of \(p) (OSStatus \(status)) — does the key belong to the certificate? \(Self.convertHint)"
            }
        }
    }

    /// - Parameters:
    ///   - certificate: PEM (one or more certificates; the first is the client certificate) or DERCoder.
    ///   - key: PEM or DER private key; `nil` looks for a key inside `certificate` (combined PEM).
    ///   - passphrase: for encrypted PKCS#8 keys.
    public static func identity(certificate: Data, key: Data?, passphrase: String?, name: String) throws -> ClientIdentity {
        let certs = derBlocks(certificate, label: "CERTIFICATE")
        guard !certs.isEmpty else { throw Failure.noCertificate(name) }
        let keyData = key ?? certificate
        let keyInfo = try privateKey(keyData, name: name)
        let p12: Data
        let password: String
        switch keyInfo {
        case .plain(let pkcs8):
            password = DigestAuth.randomHex(16)
            p12 = pkcs12(certificates: certs, privateKey: .plain(pkcs8), password: password)
        case .encrypted(let epki):
            guard let passphrase, !passphrase.isEmpty else { throw Failure.passphraseRequired(name) }
            password = passphrase
            p12 = pkcs12(certificates: certs, privateKey: .encrypted(epki), password: password)
        }
        do {
            return try NetworkSettingsLoader.importPKCS12(p12, passphrase: password, name: name)
        } catch NetworkSettingsError.pkcs12(_, let status) {
            throw Failure.importFailed(name, status)
        }
    }

    // MARK: Keys

    enum KeyInfo: Equatable {
        /// PKCS#8 `PrivateKeyInfo` DERCoder.
        case plain(Data)
        /// PKCS#8 `EncryptedPrivateKeyInfo` DERCoder.
        case encrypted(Data)
    }

    static func privateKey(_ data: Data, name: String) throws -> KeyInfo {
        if let text = String(data: data, encoding: .utf8), text.contains("-----BEGIN") {
            if text.contains("Proc-Type: 4,ENCRYPTED") { throw Failure.legacyEncryptedKey(name) }
            if let der = derBlocks(data, label: "ENCRYPTED PRIVATE KEY").first { return .encrypted(der) }
            if let der = derBlocks(data, label: "PRIVATE KEY").first { return .plain(der) }
            if let der = derBlocks(data, label: "RSA PRIVATE KEY").first { return .plain(pkcs8(rsa: der)) }
            if let der = derBlocks(data, label: "EC PRIVATE KEY").first {
                guard let wrapped = pkcs8(sec1: der) else { throw Failure.unsupportedKey(name) }
                return .plain(wrapped)
            }
            throw Failure.noKey(name)
        }
        // DER: tell PKCS#8, EncryptedPrivateKeyInfo, PKCS#1 and SEC1 apart by their first fields.
        guard let seq = DERCoder.parse(data).first, seq.tag == 0x30 else { throw Failure.unsupportedKey(name) }
        let fields = DERCoder.parse(seq.content)
        guard fields.count >= 2 else { throw Failure.unsupportedKey(name) }
        switch (fields[0].tag, fields[1].tag) {
        case (0x30, 0x04): return .encrypted(data)
        case (0x02, 0x30): return .plain(data)
        case (0x02, 0x02): return .plain(pkcs8(rsa: data))
        case (0x02, 0x04):
            guard let wrapped = pkcs8(sec1: data) else { throw Failure.unsupportedKey(name) }
            return .plain(wrapped)
        default: throw Failure.unsupportedKey(name)
        }
    }

    /// PKCS#1 `RSAPrivateKey` → PKCS#8.
    static func pkcs8(rsa: Data) -> Data {
        DERCoder.sequence([DERCoder.integer(0), DERCoder.sequence([DERCoder.oid("1.2.840.113549.1.1.1"), DERCoder.null]), DERCoder.octetString(rsa)])
    }

    /// SEC1 `ECPrivateKey` (with its `[0]` curve parameters) → PKCS#8.
    static func pkcs8(sec1: Data) -> Data? {
        guard let seq = DERCoder.parse(sec1).first, seq.tag == 0x30,
              let params = DERCoder.parse(seq.content).first(where: { $0.tag == 0xA0 }),
              let curve = DERCoder.parse(params.content).first, curve.tag == 0x06 else { return nil }
        return DERCoder.sequence([DERCoder.integer(0), DERCoder.sequence([DERCoder.oid("1.2.840.10045.2.1"), curve.encoded]), DERCoder.octetString(sec1)])
    }

    /// Base64 bodies of `-----BEGIN <label>-----` blocks, or the data itself when it is DER
    /// (for `CERTIFICATE` only when no PEM header is present).
    static func derBlocks(_ data: Data, label: String) -> [Data] {
        guard let text = String(data: data, encoding: .utf8), text.contains("-----BEGIN") else {
            return label == "CERTIFICATE" && SecCertificateCreateWithData(nil, data as CFData) != nil ? [data] : []
        }
        var out: [Data] = []
        let begin = "-----BEGIN \(label)-----", end = "-----END \(label)-----"
        var rest = Substring(text)
        while let b = rest.range(of: begin), let e = rest[b.upperBound...].range(of: end) {
            let body = rest[b.upperBound..<e.lowerBound].split(separator: "\n").filter { !$0.contains(":") }.joined()
            if let der = Data(base64Encoded: body.filter { !$0.isWhitespace }) { out.append(der) }
            rest = rest[e.upperBound...]
        }
        return out
    }

    // MARK: PKCS#12

    static let pbeSHA3DES = "1.2.840.113549.1.12.1.3"

    static func pkcs12(certificates: [Data], privateKey: KeyInfo, password: String, iterations: Int = 2048) -> Data {
        let localKeyID = DERCoder.sequence([DERCoder.oid("1.2.840.113549.1.9.21"), DERCoder.set([DERCoder.octetString(Data(Insecure.SHA1.hash(data: certificates[0])))])])
        let keyBag: Data
        switch privateKey {
        case .plain(let pkcs8):
            let salt = randomBytes(8)
            let key = kdf(password: password, salt: salt, id: 1, iterations: iterations, length: 24)
            let iv = kdf(password: password, salt: salt, id: 2, iterations: iterations, length: 8)
            let encrypted = tripleDESCBC(pkcs8, key: key, iv: iv)
            let algorithm = DERCoder.sequence([DERCoder.oid(pbeSHA3DES), DERCoder.sequence([DERCoder.octetString(salt), DERCoder.integer(iterations)])])
            keyBag = DERCoder.sequence([algorithm, DERCoder.octetString(encrypted)])
        case .encrypted(let epki):
            keyBag = epki
        }
        var bags = [DERCoder.sequence([DERCoder.oid("1.2.840.113549.1.12.10.1.2"), DERCoder.explicit(0, keyBag), DERCoder.set([localKeyID])])]
        for (i, cert) in certificates.enumerated() {
            let certBag = DERCoder.sequence([DERCoder.oid("1.2.840.113549.1.9.22.1"), DERCoder.explicit(0, DERCoder.octetString(cert))])
            bags.append(DERCoder.sequence([DERCoder.oid("1.2.840.113549.1.12.10.1.3"), DERCoder.explicit(0, certBag)] + (i == 0 ? [DERCoder.set([localKeyID])] : [])))
        }
        let safeContents = DERCoder.sequence(bags)
        let authenticatedSafe = DERCoder.sequence([dataContentInfo(safeContents)])
        let macSalt = randomBytes(8)
        let macKey = kdf(password: password, salt: macSalt, id: 3, iterations: iterations, length: 20)
        let mac = Data(HMAC<Insecure.SHA1>.authenticationCode(for: authenticatedSafe, using: SymmetricKey(data: macKey)))
        let macData = DERCoder.sequence([
            DERCoder.sequence([DERCoder.sequence([DERCoder.oid("1.3.14.3.2.26"), DERCoder.null]), DERCoder.octetString(mac)]),
            DERCoder.octetString(macSalt), DERCoder.integer(iterations),
        ])
        return DERCoder.sequence([DERCoder.integer(3), dataContentInfo(authenticatedSafe), macData])
    }

    static func dataContentInfo(_ content: Data) -> Data {
        DERCoder.sequence([DERCoder.oid("1.2.840.113549.1.7.1"), DERCoder.explicit(0, DERCoder.octetString(content))])
    }

    /// RFC 7292 appendix B.2 key derivation (SHA-1, `v` = 64), password as BMPString + 0x0000.
    static func kdf(password: String, salt: Data, id: UInt8, iterations: Int, length: Int) -> Data {
        let u = 20, v = 64
        var pass = Data()
        for unit in password.utf16 { pass.append(UInt8(unit >> 8)); pass.append(UInt8(unit & 0xFF)) }
        pass.append(contentsOf: [0, 0])
        func stretch(_ d: Data) -> [UInt8] {
            guard !d.isEmpty else { return [] }
            let n = v * ((d.count + v - 1) / v)
            return (0..<n).map { d[d.startIndex + $0 % d.count] }
        }
        var i = stretch(salt) + stretch(pass)
        let d = [UInt8](repeating: id, count: v)
        var out: [UInt8] = []
        while out.count < length {
            var a = Array(Insecure.SHA1.hash(data: Data(d + i)))
            for _ in 1..<max(1, iterations) { a = Array(Insecure.SHA1.hash(data: Data(a))) }
            out += a
            let b = (0..<v).map { a[$0 % u] }
            for block in stride(from: 0, to: i.count, by: v) {
                var carry = 1
                for k in stride(from: v - 1, through: 0, by: -1) {
                    let sum = Int(i[block + k]) + Int(b[k]) + carry
                    i[block + k] = UInt8(sum & 0xFF)
                    carry = sum >> 8
                }
            }
        }
        return Data(out.prefix(length))
    }

    static func tripleDESCBC(_ data: Data, key: Data, iv: Data) -> Data {
        var out = Data(count: data.count + kCCBlockSize3DES)
        var written = 0
        let capacity = out.count
        let status = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { d in
                key.withUnsafeBytes { k in
                    iv.withUnsafeBytes { ivp in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithm3DES), CCOptions(kCCOptionPKCS7Padding),
                                k.baseAddress, key.count, ivp.baseAddress, d.baseAddress, data.count, o.baseAddress, capacity, &written)
                    }
                }
            }
        }
        return status == kCCSuccess ? out.prefix(written) : Data()
    }

    static func randomBytes(_ n: Int) -> Data { Data((0..<n).map { _ in UInt8.random(in: 0...255) }) }
}

/// Minimal DER encoding / decoding for PKCS#8 and PKCS#12 structures.
enum DERCoder {
    struct Node {
        var tag: UInt8
        var content: Data
        var encoded: Data
    }

    static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        var out = Data([tag])
        let n = content.count
        if n < 0x80 {
            out.append(UInt8(n))
        } else {
            var bytes: [UInt8] = []
            var m = n
            while m > 0 { bytes.insert(UInt8(m & 0xFF), at: 0); m >>= 8 }
            out.append(0x80 | UInt8(bytes.count))
            out.append(contentsOf: bytes)
        }
        out.append(content)
        return out
    }

    static func sequence(_ items: [Data]) -> Data { tlv(0x30, items.reduce(Data(), +)) }
    static func set(_ items: [Data]) -> Data { tlv(0x31, items.reduce(Data(), +)) }
    static func octetString(_ d: Data) -> Data { tlv(0x04, d) }
    static func explicit(_ n: UInt8, _ d: Data) -> Data { tlv(0xA0 | n, d) }
    static let null = Data([0x05, 0x00])

    static func integer(_ value: Int) -> Data {
        var bytes: [UInt8] = []
        var v = value
        repeat { bytes.insert(UInt8(v & 0xFF), at: 0); v >>= 8 } while v > 0
        if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return tlv(0x02, Data(bytes))
    }

    static func oid(_ dotted: String) -> Data {
        let parts = dotted.split(separator: ".").compactMap { UInt64($0) }
        var out: [UInt8] = [UInt8(parts[0] * 40 + parts[1])]
        for p in parts.dropFirst(2) {
            var chunk: [UInt8] = [UInt8(p & 0x7F)]
            var v = p >> 7
            while v > 0 { chunk.insert(UInt8(v & 0x7F) | 0x80, at: 0); v >>= 7 }
            out += chunk
        }
        return tlv(0x06, Data(out))
    }

    /// Top-level TLVs of `data` (stops at the first malformed one).
    static func parse(_ data: Data) -> [Node] {
        let bytes = [UInt8](data)
        var out: [Node] = []
        var i = 0
        while i + 2 <= bytes.count {
            let tag = bytes[i]
            var len = Int(bytes[i + 1])
            var head = 2
            if len & 0x80 != 0 {
                let n = len & 0x7F
                guard n > 0, n <= 4, i + 2 + n <= bytes.count else { break }
                len = bytes[(i + 2)..<(i + 2 + n)].reduce(0) { $0 << 8 | Int($1) }
                head += n
            }
            guard i + head + len <= bytes.count else { break }
            out.append(Node(tag: tag, content: Data(bytes[(i + head)..<(i + head + len)]), encoded: Data(bytes[i..<(i + head + len)])))
            i += head + len
        }
        return out
    }
}
