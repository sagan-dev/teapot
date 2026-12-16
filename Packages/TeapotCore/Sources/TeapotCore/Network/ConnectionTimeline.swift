import Foundation
import Security

/// One phase of a request on the wire (DNS, TCP connect, TLS, …), relative to the start of its hop.
public struct TimelinePhase: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case queued = "Queued"
        case dns = "DNS lookup"
        case connect = "TCP connect"
        case tls = "TLS handshake"
        case send = "Request sent"
        case wait = "Waiting (TTFB)"
        case download = "Content download"
    }

    public var kind: Kind
    public var start: TimeInterval
    public var duration: TimeInterval
    public var id: Kind { kind }
}

public struct TLSDetails: Hashable, Sendable {
    public var protocolVersion: String?
    public var cipherSuite: String?
    /// Leaf first.
    public var certificates: [CertificateSummary]
}

/// One request/response exchange of a fetch: the original request or a redirect hop.
public struct TimelineHop: Hashable, Sendable, Identifiable {
    public var id: Int
    public var url: URL?
    public var method: String?
    public var statusCode: Int?
    /// `Location` of a 3xx response.
    public var location: String?
    /// e.g. `http/1.1`, `h2`, `h3`.
    public var protocolName: String?
    public var reusedConnection: Bool
    public var proxyConnection: Bool
    public var remoteAddress: String?
    public var remotePort: Int?
    /// Offset of this hop from the start of the whole fetch.
    public var start: TimeInterval
    public var total: TimeInterval
    public var phases: [TimelinePhase]
    public var requestHeaderBytes: Int64?
    public var requestBodyBytes: Int64?
    public var responseHeaderBytes: Int64?
    public var responseBodyBytes: Int64?
    public var tls: TLSDetails?
    /// `network`, `local cache`, `server push`.
    public var fetchType: String?

    public var httpVersion: String {
        switch protocolName?.lowercased() {
        case "h2": "HTTP/2"
        case "h3": "HTTP/3"
        case "http/1.0": "HTTP/1.0"
        case "http/1.1": "HTTP/1.1"
        case let p?: p.uppercased()
        case nil: "—"
        }
    }

    public func phase(_ kind: TimelinePhase.Kind) -> TimelinePhase? { phases.first { $0.kind == kind } }
}

/// DNS / connect / TLS / TTFB / download of a request and its redirect chain
/// (from `URLSessionTaskMetrics`).
public struct ConnectionTimeline: Hashable, Sendable {
    public var hops: [TimelineHop]
    public var total: TimeInterval
    /// TLS notes (custom CA used, verification disabled).
    public var notes: [String] = []

    public init(hops: [TimelineHop], total: TimeInterval, notes: [String] = []) {
        self.hops = hops
        self.total = total
        self.notes = notes
    }

    public var redirectCount: Int { max(0, hops.count - 1) }
}

/// The timestamps of one transaction (mirrors `URLSessionTaskTransactionMetrics`, so the mapping
/// can be tested without a real network).
public struct TransactionTimes: Sendable {
    public var fetchStart: Date?
    public var domainLookupStart: Date?
    public var domainLookupEnd: Date?
    public var connectStart: Date?
    public var secureConnectionStart: Date?
    public var secureConnectionEnd: Date?
    public var connectEnd: Date?
    public var requestStart: Date?
    public var requestEnd: Date?
    public var responseStart: Date?
    public var responseEnd: Date?

    public init(fetchStart: Date? = nil, domainLookupStart: Date? = nil, domainLookupEnd: Date? = nil, connectStart: Date? = nil,
                secureConnectionStart: Date? = nil, secureConnectionEnd: Date? = nil, connectEnd: Date? = nil,
                requestStart: Date? = nil, requestEnd: Date? = nil, responseStart: Date? = nil, responseEnd: Date? = nil) {
        self.fetchStart = fetchStart
        self.domainLookupStart = domainLookupStart
        self.domainLookupEnd = domainLookupEnd
        self.connectStart = connectStart
        self.secureConnectionStart = secureConnectionStart
        self.secureConnectionEnd = secureConnectionEnd
        self.connectEnd = connectEnd
        self.requestStart = requestStart
        self.requestEnd = requestEnd
        self.responseStart = responseStart
        self.responseEnd = responseEnd
    }

    public init(_ m: URLSessionTaskTransactionMetrics) {
        self.init(fetchStart: m.fetchStartDate, domainLookupStart: m.domainLookupStartDate, domainLookupEnd: m.domainLookupEndDate,
                  connectStart: m.connectStartDate, secureConnectionStart: m.secureConnectionStartDate,
                  secureConnectionEnd: m.secureConnectionEndDate, connectEnd: m.connectEndDate,
                  requestStart: m.requestStartDate, requestEnd: m.requestEndDate,
                  responseStart: m.responseStartDate, responseEnd: m.responseEndDate)
    }

    var begin: Date? { fetchStart ?? domainLookupStart ?? connectStart ?? requestStart }
    var end: Date? { responseEnd ?? responseStart ?? requestEnd }

    /// Phases relative to `fetchStart`. Missing timestamps (reused connection, cache) skip phases.
    public var phases: [TimelinePhase] {
        guard let origin = begin else { return [] }
        var out: [TimelinePhase] = []
        func add(_ kind: TimelinePhase.Kind, _ a: Date?, _ b: Date?) {
            guard let a, let b, b >= a else { return }
            out.append(TimelinePhase(kind: kind, start: a.timeIntervalSince(origin), duration: b.timeIntervalSince(a)))
        }
        let firstNetwork = domainLookupStart ?? connectStart ?? requestStart
        if let fetchStart, let firstNetwork, firstNetwork.timeIntervalSince(fetchStart) > 0.0005 {
            add(.queued, fetchStart, firstNetwork)
        }
        add(.dns, domainLookupStart, domainLookupEnd)
        add(.connect, connectStart, secureConnectionStart ?? connectEnd)
        add(.tls, secureConnectionStart, secureConnectionEnd ?? connectEnd)
        add(.send, requestStart, requestEnd)
        add(.wait, requestEnd, responseStart)
        add(.download, responseStart, responseEnd)
        return out
    }
}

public enum TimelineBuilder {
    /// Maps task metrics to a timeline; `chains` holds server certificate chains by host.
    public static func build(_ metrics: URLSessionTaskMetrics, chains: [String: [CertificateSummary]] = [:],
                             notes: [String] = []) -> ConnectionTimeline {
        let transactions = metrics.transactionMetrics
        let origin = transactions.first.flatMap { TransactionTimes($0).begin } ?? metrics.taskInterval.start
        var hops: [TimelineHop] = []
        for (i, t) in transactions.enumerated() {
            let times = TransactionTimes(t)
            let http = t.response as? HTTPURLResponse
            var tls: TLSDetails?
            if let v = t.negotiatedTLSProtocolVersion {
                let host = t.request.url?.host?.lowercased() ?? ""
                tls = TLSDetails(protocolVersion: tlsVersionName(v.rawValue),
                                 cipherSuite: t.negotiatedTLSCipherSuite.map { cipherSuiteName($0.rawValue) },
                                 certificates: chains[host] ?? [])
            }
            let fetchType: String = switch t.resourceFetchType {
            case .localCache: "local cache"
            case .serverPush: "server push"
            case .networkLoad: "network"
            default: "unknown"
            }
            hops.append(TimelineHop(
                id: i, url: t.request.url, method: t.request.httpMethod, statusCode: http?.statusCode,
                location: http?.value(forHTTPHeaderField: "Location"), protocolName: t.networkProtocolName,
                reusedConnection: t.isReusedConnection, proxyConnection: t.isProxyConnection,
                remoteAddress: t.remoteAddress, remotePort: t.remotePort,
                start: times.begin.map { $0.timeIntervalSince(origin) } ?? 0,
                total: zip2(times.begin, times.end).map { $1.timeIntervalSince($0) } ?? 0,
                phases: times.phases,
                requestHeaderBytes: t.countOfRequestHeaderBytesSent, requestBodyBytes: t.countOfRequestBodyBytesSent,
                responseHeaderBytes: t.countOfResponseHeaderBytesReceived, responseBodyBytes: t.countOfResponseBodyBytesReceived,
                tls: tls, fetchType: fetchType
            ))
        }
        return ConnectionTimeline(hops: hops, total: metrics.taskInterval.duration, notes: notes)
    }

    private static func zip2<A, B>(_ a: A?, _ b: B?) -> (A, B)? {
        guard let a, let b else { return nil }
        return (a, b)
    }

    public static func tlsVersionName(_ raw: UInt16) -> String {
        switch raw {
        case 0x0301: "TLS 1.0"
        case 0x0302: "TLS 1.1"
        case 0x0303: "TLS 1.2"
        case 0x0304: "TLS 1.3"
        case 0xFEFF: "DTLS 1.0"
        case 0xFEFD: "DTLS 1.2"
        default: String(format: "0x%04X", raw)
        }
    }

    public static func cipherSuiteName(_ raw: UInt16) -> String {
        let names: [UInt16: String] = [
            0x1301: "TLS_AES_128_GCM_SHA256",
            0x1302: "TLS_AES_256_GCM_SHA384",
            0x1303: "TLS_CHACHA20_POLY1305_SHA256",
            0xC02B: "TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256",
            0xC02C: "TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384",
            0xC02F: "TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256",
            0xC030: "TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384",
            0xCCA8: "TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256",
            0xCCA9: "TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256",
            0xC009: "TLS_ECDHE_ECDSA_WITH_AES_128_CBC_SHA",
            0xC00A: "TLS_ECDHE_ECDSA_WITH_AES_256_CBC_SHA",
            0xC013: "TLS_ECDHE_RSA_WITH_AES_128_CBC_SHA",
            0xC014: "TLS_ECDHE_RSA_WITH_AES_256_CBC_SHA",
            0x009C: "TLS_RSA_WITH_AES_128_GCM_SHA256",
            0x009D: "TLS_RSA_WITH_AES_256_GCM_SHA384",
        ]
        return names[raw] ?? String(format: "0x%04X", raw)
    }
}
