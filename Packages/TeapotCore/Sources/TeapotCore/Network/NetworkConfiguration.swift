import Foundation
import Security

/// Proxy used by requests of one environment. `system` (the default) follows macOS settings.
public struct ProxySettings: Hashable, Sendable, Codable {
    public enum Mode: String, Hashable, Sendable, Codable, CaseIterable { case system, none, manual }
    public enum Kind: String, Hashable, Sendable, Codable, CaseIterable { case http, https, socks }

    public var mode: Mode
    public var kind: Kind
    public var host: String
    public var port: Int
    /// Proxy authentication (the password lives in the Keychain, see `NetworkSettingsDocument`).
    public var username: String?
    /// Hosts that bypass the proxy (`*.local`, `localhost`, `10.0.0.0/8`, …).
    public var noProxy: [String]

    public init(mode: Mode = .system, kind: Kind = .http, host: String = "", port: Int = 8080,
                username: String? = nil, noProxy: [String] = []) {
        self.mode = mode
        self.kind = kind
        self.host = host
        self.port = port
        self.username = username
        self.noProxy = noProxy
    }

    public static let system = ProxySettings()

    /// `URLSessionConfiguration.connectionProxyDictionary` (`nil` = system settings).
    public var connectionProxyDictionary: [AnyHashable: Any]? {
        switch mode {
        case .system: return nil
        case .none: return [:]
        case .manual:
            guard !host.isEmpty else { return nil }
            var d: [AnyHashable: Any] = [:]
            switch kind {
            case .http, .https:
                // An HTTP(S) proxy carries both plain requests and HTTPS (CONNECT tunnels).
                d["HTTPEnable"] = 1; d["HTTPProxy"] = host; d["HTTPPort"] = port
                d["HTTPSEnable"] = 1; d["HTTPSProxy"] = host; d["HTTPSPort"] = port
            case .socks:
                d["SOCKSEnable"] = 1; d["SOCKSProxy"] = host; d["SOCKSPort"] = port
            }
            if !noProxy.isEmpty { d["ExceptionsList"] = noProxy }
            return d
        }
    }

    /// Whether `host` bypasses the proxy (`noProxy` patterns: exact, `*.suffix`, `.suffix`).
    public func bypasses(_ host: String) -> Bool {
        let h = host.lowercased()
        return noProxy.contains { raw in
            var p = raw.trimmingCharacters(in: .whitespaces).lowercased()
            if p == "*" { return true }
            if p.hasPrefix("*.") { p.removeFirst() }
            if p.hasPrefix(".") { return h.hasSuffix(p) || h == String(p.dropFirst()) }
            return h == p
        }
    }
}

/// A client identity (certificate + private key) for mutual TLS.
public final class ClientIdentity: @unchecked Sendable, Hashable { // immutable Security objects
    public let identity: SecIdentity
    public let certificates: [SecCertificate]
    /// e.g. "Tea Shop Client (PKCS#12 ./certs/client.p12)".
    public let summary: String

    public init(identity: SecIdentity, certificates: [SecCertificate] = [], summary: String) {
        self.identity = identity
        self.certificates = certificates
        self.summary = summary
    }

    public var credential: URLCredential {
        URLCredential(identity: identity, certificates: certificates.isEmpty ? nil : certificates, persistence: .forSession)
    }

    public static func == (a: ClientIdentity, b: ClientIdentity) -> Bool { a === b }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// Extra trusted root/intermediate certificates for some hosts.
public struct CustomCA: Hashable, Sendable {
    public var certificates: [CertificateBox]
    /// Host patterns (`api.internal.example`, `*.example.test`); empty = every host.
    public var hosts: [String]
    public var source: String

    public init(certificates: [CertificateBox], hosts: [String] = [], source: String = "") {
        self.certificates = certificates
        self.hosts = hosts
        self.source = source
    }

    public func applies(to host: String) -> Bool {
        guard !hosts.isEmpty else { return true }
        let h = host.lowercased()
        return hosts.contains { p in
            let p = p.lowercased()
            if p.hasPrefix("*.") { return h.hasSuffix(String(p.dropFirst())) }
            return h == p
        }
    }
}

public final class CertificateBox: @unchecked Sendable, Hashable { // immutable
    public let certificate: SecCertificate
    public init(_ c: SecCertificate) { certificate = c }
    public var subject: String { SecCertificateCopySubjectSummary(certificate) as String? ?? "?" }
    public static func == (a: CertificateBox, b: CertificateBox) -> Bool {
        SecCertificateCopyData(a.certificate) as Data == SecCertificateCopyData(b.certificate) as Data
    }
    public func hash(into hasher: inout Hasher) { hasher.combine(SecCertificateCopyData(certificate) as Data) }
}

/// TLS behaviour of one environment.
public struct TLSSettings: Hashable, Sendable {
    /// JetBrains `verifyHostCertificate`; `false` accepts any server certificate (never the default).
    public var verifyHostCertificate: Bool
    public var clientIdentity: ClientIdentity?
    public var customCAs: [CustomCA]

    public init(verifyHostCertificate: Bool = true, clientIdentity: ClientIdentity? = nil, customCAs: [CustomCA] = []) {
        self.verifyHostCertificate = verifyHostCertificate
        self.clientIdentity = clientIdentity
        self.customCAs = customCAs
    }

    public var isDefault: Bool { verifyHostCertificate && clientIdentity == nil && customCAs.isEmpty }
}

/// Everything network-related an environment can change.
public struct NetworkConfiguration: Hashable, Sendable {
    public var proxy: ProxySettings
    public var proxyPassword: String?
    public var tls: TLSSettings

    public init(proxy: ProxySettings = .system, proxyPassword: String? = nil, tls: TLSSettings = .init()) {
        self.proxy = proxy
        self.proxyPassword = proxyPassword
        self.tls = tls
    }

    public static let `default` = NetworkConfiguration()
}

// MARK: - TLS challenges

/// Answers server-trust, client-certificate and proxy-auth challenges for a `TLSSettings`,
/// and records the server certificate chain (connection timeline).
public final class ChallengeHandler: @unchecked Sendable { // guarded by `lock`
    public let configuration: NetworkConfiguration
    private let lock = NSLock()
    private var chains: [String: [CertificateSummary]] = [:]
    private var notes: [String] = []

    public init(configuration: NetworkConfiguration) { self.configuration = configuration }

    /// Certificate chain per host (leaf first).
    public var certificateChains: [String: [CertificateSummary]] { lock.withLock { chains } }
    /// e.g. "TLS verification disabled for this environment".
    public var tlsNotes: [String] { lock.withLock { notes } }

    public func handle(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = space.serverTrust else { return (.performDefaultHandling, nil) }
            let host = space.host.lowercased()
            if let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate] {
                let summaries = chain.map(CertificateSummary.init)
                lock.withLock { chains[host] = summaries }
            }
            let tls = configuration.tls
            if !tls.verifyHostCertificate {
                lock.withLock { notes.append("Certificate of \(host) was not verified (verifyHostCertificate = false)") }
                return (.useCredential, URLCredential(trust: trust))
            }
            let anchors = tls.customCAs.filter { $0.applies(to: host) }.flatMap { $0.certificates.map(\.certificate) }
            if !anchors.isEmpty {
                SecTrustSetAnchorCertificates(trust, anchors as CFArray)
                SecTrustSetAnchorCertificatesOnly(trust, false)
                var error: CFError?
                if SecTrustEvaluateWithError(trust, &error) {
                    lock.withLock { notes.append("Certificate of \(host) trusted with a custom CA") }
                    return (.useCredential, URLCredential(trust: trust))
                }
                lock.withLock { notes.append("Custom CA did not validate \(host): \(error.map { String(describing: $0) } ?? "unknown")") }
                return (.cancelAuthenticationChallenge, nil)
            }
            return (.performDefaultHandling, nil)
        case NSURLAuthenticationMethodClientCertificate:
            if let identity = configuration.tls.clientIdentity { return (.useCredential, identity.credential) }
            return (.performDefaultHandling, nil)
        default:
            if space.isProxy(), let user = configuration.proxy.username, let password = configuration.proxyPassword,
               challenge.previousFailureCount == 0 {
                return (.useCredential, URLCredential(user: user, password: password, persistence: .forSession))
            }
            return (.performDefaultHandling, nil)
        }
    }
}

/// One certificate of a server chain (connection timeline).
public struct CertificateSummary: Hashable, Sendable {
    public var subject: String
    public var issuer: String?
    public var notValidAfter: Date?

    public init(subject: String, issuer: String? = nil, notValidAfter: Date? = nil) {
        self.subject = subject
        self.issuer = issuer
        self.notValidAfter = notValidAfter
    }

    init(_ cert: SecCertificate) {
        subject = SecCertificateCopySubjectSummary(cert) as String? ?? "?"
        #if os(macOS)
        let keys = [kSecOIDX509V1IssuerName, kSecOIDX509V1ValidityNotAfter] as CFArray
        if let values = SecCertificateCopyValues(cert, keys, nil) as? [String: Any] {
            if let issuer = values[kSecOIDX509V1IssuerName as String] as? [String: Any],
               let list = issuer[kSecPropertyKeyValue as String] as? [[String: Any]] {
                let cn = list.first { ($0[kSecPropertyKeyLabel as String] as? String) == (kSecOIDCommonName as String) }
                self.issuer = cn?[kSecPropertyKeyValue as String] as? String
            }
            if let na = values[kSecOIDX509V1ValidityNotAfter as String] as? [String: Any],
               let n = na[kSecPropertyKeyValue as String] as? NSNumber {
                notValidAfter = Date(timeIntervalSinceReferenceDate: n.doubleValue)
            }
        }
        #endif
    }
}
