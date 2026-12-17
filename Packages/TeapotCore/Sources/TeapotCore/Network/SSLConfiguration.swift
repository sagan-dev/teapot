import Foundation
import Security

/// JetBrains `SSLConfiguration` of an environment in `http-client.private.env.json`:
///
/// ```json
/// "dev": {
///   "SSLConfiguration": {
///     "clientCertificate": "certs/client.p12",
///     "hasCertificatePassphrase": true,
///     "verifyHostCertificate": true
///   } }
/// ```
/// `clientCertificate` / `clientCertificateKey` may also be `{"path": "…", "format": "PEM|P12|DER"}`.
/// Teapot extensions (ignored by JetBrains): `"clientIdentity"` (a Keychain identity, by label
/// or subject) and `"caCertificates"` (`"ca.pem"` or `[{"path": "ca.pem", "hosts": ["*.test"]}]`).
public struct SSLConfigurationSpec: Hashable, Sendable {
    public static let key = "SSLConfiguration"

    public enum Format: String, Hashable, Sendable, CaseIterable { case pem = "PEM", p12 = "P12", der = "DER" }

    public struct FileRef: Hashable, Sendable {
        public var path: String
        public var format: Format?

        public init(path: String, format: Format? = nil) {
            self.path = path
            self.format = format
        }

        /// The explicit format, otherwise from the extension (`.p12`/`.pfx` → P12, `.der`/`.cer` → DER, else PEM).
        public var effectiveFormat: Format {
            if let format { return format }
            switch (path as NSString).pathExtension.lowercased() {
            case "p12", "pfx": return .p12
            case "der", "cer": return .der
            default: return .pem
            }
        }

        static func parse(_ v: OrderedJSON?) -> FileRef? {
            guard let v else { return nil }
            if let s = v.stringValue { return s.isEmpty ? nil : FileRef(path: s) }
            guard let path = v["path"]?.stringValue, !path.isEmpty else { return nil }
            return FileRef(path: path, format: v["format"]?.stringValue.flatMap { Format(rawValue: $0.uppercased()) })
        }

        var json: OrderedJSON {
            guard let format else { return .string(path) }
            return .object([("path", .string(path)), ("format", .string(format.rawValue))])
        }
    }

    public struct CA: Hashable, Sendable {
        public var path: String
        public var hosts: [String]
        public init(path: String, hosts: [String] = []) {
            self.path = path
            self.hosts = hosts
        }
    }

    public var clientCertificate: FileRef?
    public var clientCertificateKey: FileRef?
    public var hasCertificatePassphrase = false
    public var verifyHostCertificate = true
    public var clientIdentity: String?
    public var caCertificates: [CA] = []

    public init(clientCertificate: FileRef? = nil, clientCertificateKey: FileRef? = nil, hasCertificatePassphrase: Bool = false,
                verifyHostCertificate: Bool = true, clientIdentity: String? = nil, caCertificates: [CA] = []) {
        self.clientCertificate = clientCertificate
        self.clientCertificateKey = clientCertificateKey
        self.hasCertificatePassphrase = hasCertificatePassphrase
        self.verifyHostCertificate = verifyHostCertificate
        self.clientIdentity = clientIdentity
        self.caCertificates = caCertificates
    }

    public static func parse(_ json: OrderedJSON) -> SSLConfigurationSpec {
        var s = SSLConfigurationSpec()
        s.clientCertificate = FileRef.parse(json["clientCertificate"])
        s.clientCertificateKey = FileRef.parse(json["clientCertificateKey"])
        s.hasCertificatePassphrase = json["hasCertificatePassphrase"]?.boolValue ?? (json["hasCertificatePassphrase"]?.stringValue == "true")
        if let v = json["verifyHostCertificate"] {
            s.verifyHostCertificate = v.boolValue ?? (v.stringValue.map { $0.lowercased() != "false" } ?? true)
        }
        s.clientIdentity = json["clientIdentity"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        if let ca = json["caCertificates"] {
            if let p = ca.stringValue {
                s.caCertificates = [CA(path: p)]
            } else if case .array(let items) = ca {
                s.caCertificates = items.compactMap { item in
                    if let p = item.stringValue { return CA(path: p) }
                    guard let p = item["path"]?.stringValue else { return nil }
                    var hosts: [String] = []
                    if case .array(let hs)? = item["hosts"] { hosts = hs.compactMap(\.stringValue) }
                    return CA(path: p, hosts: hosts)
                }
            }
        }
        return s
    }

    /// JSON in JetBrains key order (defaults omitted).
    public var json: OrderedJSON {
        var pairs: [(String, OrderedJSON)] = []
        if let c = clientCertificate { pairs.append(("clientCertificate", c.json)) }
        if let k = clientCertificateKey { pairs.append(("clientCertificateKey", k.json)) }
        if hasCertificatePassphrase { pairs.append(("hasCertificatePassphrase", .bool(true))) }
        if !verifyHostCertificate { pairs.append(("verifyHostCertificate", .bool(false))) }
        if let id = clientIdentity { pairs.append(("clientIdentity", .string(id))) }
        if !caCertificates.isEmpty {
            pairs.append(("caCertificates", .array(caCertificates.map { ca in
                ca.hosts.isEmpty ? .object([("path", .string(ca.path))])
                    : .object([("path", .string(ca.path)), ("hosts", .array(ca.hosts.map(OrderedJSON.string)))])
            })))
        }
        return .object(pairs)
    }

    public var isEmpty: Bool { self == SSLConfigurationSpec() }
}

extension ProxySettings {
    /// Teapot extension key in the env files: `"Proxy": {"mode": "manual", "type": "http", "host": "…",
    /// "port": 3128, "username": "…", "noProxy": ["localhost", "*.local"]}`.
    public static let key = "Proxy"

    public static func parse(_ json: OrderedJSON) -> ProxySettings {
        var p = ProxySettings()
        p.mode = json["mode"]?.stringValue.flatMap { Mode(rawValue: $0.lowercased()) } ?? (json["host"] != nil ? .manual : .system)
        p.kind = json["type"]?.stringValue.flatMap { Kind(rawValue: $0.lowercased()) } ?? .http
        p.host = json["host"]?.stringValue ?? ""
        if let port = json["port"]?.scalarText.flatMap({ Int($0) }) { p.port = port }
        p.username = json["username"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        if case .array(let items)? = json["noProxy"] {
            p.noProxy = items.compactMap(\.stringValue)
        } else if let s = json["noProxy"]?.stringValue {
            p.noProxy = s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        return p
    }

    public var json: OrderedJSON {
        var pairs: [(String, OrderedJSON)] = [("mode", .string(mode.rawValue))]
        if mode == .manual {
            pairs += [("type", .string(kind.rawValue)), ("host", .string(host)), ("port", .number(String(port)))]
            if let username { pairs.append(("username", .string(username))) }
            if !noProxy.isEmpty { pairs.append(("noProxy", .array(noProxy.map(OrderedJSON.string)))) }
        }
        return .object(pairs)
    }
}

public enum NetworkSettingsError: Error, Equatable, CustomStringConvertible {
    case fileNotFound(String)
    case passphraseRequired(String)
    case pkcs12(String, OSStatus)
    case unsupportedClientCertificateFormat(String)
    case noCertificates(String)
    case identityNotFound(String)

    public var description: String {
        switch self {
        case .fileNotFound(let p): "Certificate file not found: \(p)"
        case .passphraseRequired(let p): "\(p) needs a passphrase — set it in Network Settings (stored in the Keychain)"
        case .pkcs12(let p, let status):
            status == errSecAuthFailed ? "Wrong passphrase for \(p)" : "Could not read PKCS#12 \(p) (OSStatus \(status))"
        case .unsupportedClientCertificateFormat(let p):
            "\(p): unsupported client certificate — use PKCS#12, or PEM / DER with clientCertificateKey "
                + "(`openssl pkcs12 -export -in cert.pem -inkey key.pem -out client.p12` converts any pair)"
        case .noCertificates(let p): "No certificates in \(p)"
        case .identityNotFound(let n): "No Keychain identity matching \"\(n)\""
        }
    }
}

/// Turns specs from env files into a `NetworkConfiguration` (reads certificate files, Keychain).
public enum NetworkSettingsLoader {
    public static func tlsSettings(_ spec: SSLConfigurationSpec, baseDirectory: URL?, passphrase: String?) -> (TLSSettings, [String]) {
        var tls = TLSSettings(verifyHostCertificate: spec.verifyHostCertificate)
        var errors: [String] = []
        func resolve(_ path: String) -> URL {
            let expanded = (path as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded) }
            return (baseDirectory ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
                .appendingPathComponent(expanded).standardizedFileURL
        }
        if let name = spec.clientIdentity {
            if let id = keychainIdentity(matching: name) { tls.clientIdentity = id } else {
                errors.append(NetworkSettingsError.identityNotFound(name).description)
            }
        } else if let cert = spec.clientCertificate {
            do {
                guard let data = try? Data(contentsOf: resolve(cert.path)) else { throw NetworkSettingsError.fileNotFound(cert.path) }
                if spec.hasCertificatePassphrase, passphrase == nil { throw NetworkSettingsError.passphraseRequired(cert.path) }
                if cert.effectiveFormat == .p12 {
                    tls.clientIdentity = try importPKCS12(data, passphrase: passphrase ?? "", name: cert.path)
                } else {
                    // PEM / DER certificate + key (JetBrains `clientCertificateKey`), combined in memory.
                    var keyData: Data?
                    if let key = spec.clientCertificateKey {
                        guard let d = try? Data(contentsOf: resolve(key.path)) else { throw NetworkSettingsError.fileNotFound(key.path) }
                        keyData = d
                    }
                    tls.clientIdentity = try PEMIdentity.identity(certificate: data, key: keyData, passphrase: passphrase, name: cert.path)
                }
            } catch {
                errors.append(String(describing: error))
            }
        }
        for ca in spec.caCertificates {
            guard let data = try? Data(contentsOf: resolve(ca.path)) else {
                errors.append(NetworkSettingsError.fileNotFound(ca.path).description)
                continue
            }
            let certs = certificates(from: data)
            if certs.isEmpty { errors.append(NetworkSettingsError.noCertificates(ca.path).description); continue }
            tls.customCAs.append(CustomCA(certificates: certs.map(CertificateBox.init), hosts: ca.hosts, source: ca.path))
        }
        return (tls, errors)
    }

    public static func importPKCS12(_ data: Data, passphrase: String, name: String = "PKCS#12") throws -> ClientIdentity {
        var items: CFArray?
        // In memory only: nothing is added to the (macOS) Keychain.
        let options: [String: Any] = [kSecImportExportPassphrase as String: passphrase, kSecImportToMemoryOnly as String: true]
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess, let list = items as? [[String: Any]], let first = list.first,
              let identityRef = first[kSecImportItemIdentity as String] else {
            throw NetworkSettingsError.pkcs12(name, status == errSecSuccess ? errSecItemNotFound : status)
        }
        let identity = identityRef as! SecIdentity // swiftlint:disable:this force_cast
        let chain = (first[kSecImportItemCertChain as String] as? [SecCertificate]) ?? []
        var cert: SecCertificate?
        SecIdentityCopyCertificate(identity, &cert)
        let subject = cert.flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? "identity"
        return ClientIdentity(identity: identity, certificates: Array(chain.dropFirst()), summary: "\(subject) (\(name))")
    }

    /// PEM (one or more `BEGIN CERTIFICATE` blocks) or a single DER certificate.
    public static func certificates(from data: Data) -> [SecCertificate] {
        if let text = String(data: data, encoding: .utf8), text.contains("-----BEGIN CERTIFICATE-----") {
            var out: [SecCertificate] = []
            for block in text.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst() {
                guard let end = block.range(of: "-----END CERTIFICATE-----") else { continue }
                let b64 = block[..<end.lowerBound].filter { !$0.isWhitespace }
                if let der = Data(base64Encoded: String(b64)), let c = SecCertificateCreateWithData(nil, der as CFData) { out.append(c) }
            }
            return out
        }
        return SecCertificateCreateWithData(nil, data as CFData).map { [$0] } ?? []
    }

    /// An identity from the user's Keychain whose label or subject contains `name`.
    public static func keychainIdentity(matching name: String) -> ClientIdentity? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecReturnRef as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let items = result as? [[String: Any]] else { return nil }
        for item in items {
            guard let ref = item[kSecValueRef as String] else { continue }
            let identity = ref as! SecIdentity // swiftlint:disable:this force_cast
            var cert: SecCertificate?
            SecIdentityCopyCertificate(identity, &cert)
            let subject = cert.flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? ""
            let label = item[kSecAttrLabel as String] as? String ?? ""
            if label.localizedCaseInsensitiveContains(name) || subject.localizedCaseInsensitiveContains(name) {
                return ClientIdentity(identity: identity, summary: "\(subject.isEmpty ? label : subject) (Keychain)")
            }
        }
        return nil
    }
}

extension EnvironmentStore {
    /// Keychain account of the client certificate passphrase of `env`.
    public func passphraseAccount(env: String) -> String { account(env: env, name: "SSLConfiguration.passphrase") }
    public func proxyPasswordAccount(env: String) -> String { account(env: env, name: "Proxy.password") }

    /// `SSLConfiguration` of `env` — read from the private file only (as JetBrains does),
    /// `$shared` merged under the environment.
    public func sslConfiguration(for env: String?) -> SSLConfigurationSpec? {
        guard let doc = privateDocument else { return nil }
        var merged: OrderedJSON?
        for scope in [EnvironmentSet.sharedKey, env].compactMap({ $0 }) {
            guard let v = doc.root[scope]?[SSLConfigurationSpec.key], let pairs = v.objectPairs else { continue }
            var base = merged ?? .object([])
            for (k, val) in pairs { base[k] = val }
            merged = base
        }
        return merged.map(SSLConfigurationSpec.parse)
    }

    /// `Proxy` of `env` (public or private file; private and the environment win).
    public func proxySettings(for env: String?) -> ProxySettings? {
        var found: OrderedJSON?
        for doc in documents {
            for scope in [EnvironmentSet.sharedKey, env].compactMap({ $0 }) {
                if let v = doc.root[scope]?[ProxySettings.key], v.objectPairs != nil { found = v }
            }
        }
        return found.map(ProxySettings.parse)
    }

    /// Network settings of `env` with certificates loaded; problems are returned as messages.
    public func networkConfiguration(for env: String?, secrets: SecretStore) -> (NetworkConfiguration, [String]) {
        var config = NetworkConfiguration()
        var errors: [String] = []
        if let proxy = proxySettings(for: env) {
            config.proxy = proxy
            if proxy.username != nil, let env { config.proxyPassword = try? secrets.read(account: proxyPasswordAccount(env: env)) }
        }
        if let spec = sslConfiguration(for: env) {
            let passphrase = env.flatMap { try? secrets.read(account: passphraseAccount(env: $0)) }
            let (tls, errs) = NetworkSettingsLoader.tlsSettings(spec, baseDirectory: directory, passphrase: passphrase)
            config.tls = tls
            errors += errs
        }
        return (config, errors)
    }

    /// Writes `SSLConfiguration` (private file) and `Proxy` (private file) of `env`.
    public mutating func setNetworkSettings(ssl: SSLConfigurationSpec?, proxy: ProxySettings?, env: String) {
        var doc = privateDocument ?? EnvironmentDocument(kind: .privateFile)
        if let ssl, !ssl.isEmpty { doc.set(ssl.json, name: SSLConfigurationSpec.key, in: env) } else { doc.remove(SSLConfigurationSpec.key, in: env) }
        if let proxy, proxy.mode != .system { doc.set(proxy.json, name: ProxySettings.key, in: env) } else { doc.remove(ProxySettings.key, in: env) }
        privateDocument = doc
    }
}
