import Foundation

/// WebSocket sub-protocols for GraphQL subscriptions.
public enum GQLWSProtocol: String, Hashable, Sendable, CaseIterable {
    /// The `graphql-ws` library protocol (current; what JetBrains uses).
    case transportWS = "graphql-transport-ws"
    /// Legacy Apollo `subscriptions-transport-ws` (sub-protocol name `graphql-ws`).
    case legacy = "graphql-ws"
}

/// One frame of a subscription session, for the stream view.
public struct GQLStreamMessage: Hashable, Sendable, Identifiable {
    public enum Direction: String, Hashable, Sendable { case sent, received, info }
    public var id: Int
    public var date: Date
    public var direction: Direction
    /// Protocol message type (`connection_init`, `next`, `complete`, …) or an info label.
    public var type: String
    /// JSON text of the message (or info text).
    public var text: String
    /// For `next` / `data` messages: the execution result.
    public var response: GQLResponse?
}

/// Pure state machine of a single-operation subscription session (no I/O): feed it received
/// frames, send what it returns. Covers graphql-transport-ws and the legacy protocol.
public struct GQLWSSession: Sendable {
    public let wsProtocol: GQLWSProtocol
    public let operationID: String
    public let subscribePayload: SpecValue
    public let initPayload: SpecValue?
    public private(set) var acknowledged = false
    public private(set) var finished = false

    public init(protocol p: GQLWSProtocol, operationID: String = "1", subscribePayload: SpecValue, initPayload: SpecValue?) {
        wsProtocol = p
        self.operationID = operationID
        self.subscribePayload = subscribePayload
        self.initPayload = initPayload
    }

    public struct Step: Sendable {
        public var send: [SpecValue] = []
        /// A `next` / `data` result.
        public var result: GQLResponse?
        /// Operation or connection errors (`error`, `connection_error`).
        public var errors: [GQLError] = []
        public var finished = false
        /// The message type that was received.
        public var type = ""
        /// Unknown / malformed message (session continues, shown in the stream).
        public var problem: String?
    }

    static func message(_ type: String, id: String? = nil, payload: SpecValue? = nil) -> SpecValue {
        var m: [SpecMember] = []
        if let id { m.append(SpecMember("id", .string(id))) }
        m.append(SpecMember("type", .string(type)))
        if let payload { m.append(SpecMember("payload", payload)) }
        return .object(m)
    }

    /// `connection_init` (with the payload, e.g. auth headers).
    public func start() -> [SpecValue] {
        [Self.message("connection_init", payload: initPayload)]
    }

    public mutating func receive(_ text: String) -> Step {
        var step = Step()
        guard let value = try? SpecValue.parseJSON(text), let type = value["type"]?.string else {
            step.problem = "Not a protocol message"
            return step
        }
        step.type = type
        let id = value["id"]?.string
        switch (wsProtocol, type) {
        case (_, "connection_ack"):
            acknowledged = true
            step.send.append(Self.message(wsProtocol == .transportWS ? "subscribe" : "start", id: operationID, payload: subscribePayload))
        case (.transportWS, "ping"):
            step.send.append(Self.message("pong", payload: value["payload"]))
        case (.transportWS, "pong"), (.legacy, "ka"):
            break
        case (.transportWS, "next"), (.legacy, "data"):
            guard id == operationID else { step.problem = "Result for unknown operation id \(id ?? "nil")"; return step }
            if let payload = value["payload"], let r = GQLResponse(payload) { step.result = r } else { step.problem = "Result without data or errors" }
        case (_, "error"):
            // transport-ws: payload is an array of GraphQL errors; legacy: an error object.
            let payload = value["payload"]
            let list = payload?.array ?? payload.map { [$0] } ?? []
            step.errors = GQLResponse(.object([SpecMember("errors", .array(list))]))?.errors ?? []
            finished = true
            step.finished = true
        case (.legacy, "connection_error"):
            let payload = value["payload"]
            step.errors = GQLResponse(.object([SpecMember("errors", .array(payload.map { [$0] } ?? []))]))?.errors ?? []
            finished = true
            step.finished = true
        case (_, "complete"):
            guard id == operationID else { step.problem = "Complete for unknown operation id \(id ?? "nil")"; return step }
            finished = true
            step.finished = true
            if wsProtocol == .legacy { step.send.append(Self.message("connection_terminate")) }
        default:
            step.problem = "Unexpected message type \"\(type)\""
        }
        return step
    }

    /// Messages to send when the user stops the subscription.
    public mutating func stop() -> [SpecValue] {
        guard !finished else { return [] }
        finished = true
        guard acknowledged else { return [] }
        switch wsProtocol {
        case .transportWS: return [Self.message("complete", id: operationID)]
        case .legacy: return [Self.message("stop", id: operationID), Self.message("connection_terminate")]
        }
    }

    /// Request headers that become the `connection_init` payload (auth and custom headers;
    /// framing headers are left out).
    public static func connectionPayload(from headers: [HTTPHeader]) -> SpecValue? {
        let skip: Set<String> = ["content-type", "content-length", "user-agent", "accept", "connection", "upgrade", "host",
                                 "sec-websocket-protocol", "sec-websocket-key", "sec-websocket-version", "sec-websocket-extensions"]
        let members = headers.filter { !skip.contains($0.name.lowercased()) }.map { SpecMember($0.name, .string($0.value)) }
        return members.isEmpty ? nil : .object(members)
    }
}

/// The record of a finished (or stopped) subscription.
public struct GQLStreamLog: Hashable, Sendable {
    public var url: URL
    public var wsProtocol: GQLWSProtocol?
    public var messages: [GQLStreamMessage] = []
    public var startedAt: Date
    public var duration: TimeInterval = 0
    /// Connection / protocol failure, or the server's operation errors.
    public var error: String?
    public var stoppedByUser = false
    public var closeCode: Int?

    public var results: [GQLResponse] { messages.compactMap(\.response) }
}

/// Lets the UI stop a running subscription gracefully (sends `complete`, then closes).
public final class GQLSubscriptionControl: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?
    private var stopped = false

    public init() {}

    public var isStopped: Bool { lock.withLock { stopped } }

    public func stop() {
        let h: (@Sendable () -> Void)? = lock.withLock {
            stopped = true
            return handler
        }
        h?()
    }

    func onStop(_ h: @escaping @Sendable () -> Void) {
        let already = lock.withLock {
            handler = h
            return stopped
        }
        if already { h() }
    }
}

/// Runs a GraphQL subscription over `URLSessionWebSocketTask`.
public enum GQLWebSocketClient {
    public typealias EventHandler = @Sendable (GQLStreamMessage) async -> Void

    /// Connects, runs the session until `complete` / `error` / stop / close, and returns the log.
    /// - Parameter forcedProtocol: offer only this sub-protocol (`# @ws-protocol graphql-ws`).
    public static func run(_ request: PreparedRequest, control: GQLSubscriptionControl, timeout: TimeInterval = 30,
                           forcedProtocol: GQLWSProtocol? = nil, onEvent: @escaping EventHandler) async -> GQLStreamLog {
        var log = GQLStreamLog(url: request.url, startedAt: Date())
        let clock = ContinuousClock()
        let t0 = clock.now
        var counter = 0
        func record(_ direction: GQLStreamMessage.Direction, _ type: String, _ text: String, _ response: GQLResponse? = nil) async {
            counter += 1
            let m = GQLStreamMessage(id: counter, date: Date(), direction: direction, type: type, text: text, response: response)
            log.messages.append(m)
            await onEvent(m)
        }
        defer {}

        var urlRequest = URLRequest(url: request.url)
        urlRequest.timeoutInterval = timeout
        let offered = forcedProtocol.map { [$0] } ?? GQLWSProtocol.allCases
        urlRequest.setValue(offered.map(\.rawValue).joined(separator: ", "), forHTTPHeaderField: "Sec-WebSocket-Protocol")
        for h in request.headers where h.name.lowercased() != "content-type" {
            urlRequest.addValue(h.value, forHTTPHeaderField: h.name)
        }
        let delegate = WSDelegate()
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        let task = session.webSocketTask(with: urlRequest)
        defer { session.invalidateAndCancel() }

        await record(.info, "connecting", request.url.absoluteString)
        task.resume()
        let opened = await delegate.waitForOpen(timeout: timeout)
        guard case .opened(let negotiated) = opened else {
            if case .failed(let message) = opened { log.error = message } else { log.error = "Connection timed out" }
            await record(.info, "failed", log.error ?? "")
            log.duration = (clock.now - t0).seconds
            return log
        }
        let proto = negotiated.flatMap(GQLWSProtocol.init(rawValue:)) ?? forcedProtocol ?? .transportWS
        log.wsProtocol = proto
        await record(.info, "connected", "Sub-protocol: \(negotiated ?? "(none, assuming \(proto.rawValue))")")

        guard let body = request.body, let payload = try? SpecValue.parseJSON(String(decoding: body, as: UTF8.self)) else {
            log.error = "Missing subscription payload"
            return log
        }
        let state = SessionBox(GQLWSSession(protocol: proto, subscribePayload: payload,
                                            initPayload: GQLWSSession.connectionPayload(from: request.headers)))
        func send(_ values: [SpecValue]) async {
            for v in values {
                let text = v.json(pretty: false)
                try? await task.send(.string(text))
                await record(.sent, v["type"]?.string ?? "", text)
            }
        }
        await send(state.start())

        control.onStop {
            let messages = state.stop()
            Task {
                for v in messages { try? await task.send(.string(v.json(pretty: false))) }
                task.cancel(with: .normalClosure, reason: nil)
            }
        }

        while !state.finished {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await task.receive()
            } catch {
                if control.isStopped {
                    log.stoppedByUser = true
                    await record(.info, "stopped", "Stopped by user (sent \(proto == .transportWS ? "complete" : "stop"))")
                } else {
                    log.error = error.localizedDescription
                    log.closeCode = task.closeCode == .invalid ? nil : task.closeCode.rawValue
                    let reason = task.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? ""
                    await record(.info, "closed", "Connection closed\(log.closeCode.map { " (\($0))" } ?? "") \(reason)")
                }
                break
            }
            let text: String = switch message {
            case .string(let s): s
            case .data(let d): String(decoding: d, as: UTF8.self)
            @unknown default: ""
            }
            let step = state.receive(text)
            await record(.received, step.type.isEmpty ? "?" : step.type, text, step.result)
            if let problem = step.problem { await record(.info, "warning", problem) }
            if !step.errors.isEmpty { log.error = step.errors.map(\.message).joined(separator: "; ") }
            await send(step.send)
            if step.finished {
                task.cancel(with: .normalClosure, reason: nil)
                await record(.info, "closed", step.errors.isEmpty ? "Subscription completed by the server" : "Subscription failed")
            }
        }
        log.duration = (clock.now - t0).seconds
        return log
    }
}

/// Thread-safe wrapper so the stop handler and the receive loop share the session state.
private final class SessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var session: GQLWSSession
    init(_ s: GQLWSSession) { session = s }
    var finished: Bool { lock.withLock { session.finished } }
    func start() -> [SpecValue] { lock.withLock { session.start() } }
    func receive(_ text: String) -> GQLWSSession.Step { lock.withLock { session.receive(text) } }
    func stop() -> [SpecValue] { lock.withLock { session.stop() } }
}

private final class WSDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    enum OpenResult { case opened(String?), failed(String), timedOut }
    private let lock = NSLock()
    private var result: OpenResult?
    private var continuation: CheckedContinuation<OpenResult, Never>?

    private func finish(_ r: OpenResult) {
        let c: CheckedContinuation<OpenResult, Never>? = lock.withLock {
            guard result == nil else { return nil }
            result = r
            defer { continuation = nil }
            return continuation
        }
        c?.resume(returning: r)
    }

    func waitForOpen(timeout: TimeInterval) async -> OpenResult {
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            self?.finish(.timedOut)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { (c: CheckedContinuation<OpenResult, Never>) in
            let existing: OpenResult? = lock.withLock {
                if let result { return result }
                continuation = c
                return nil
            }
            if let existing { c.resume(returning: existing) }
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        finish(.opened(`protocol`))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let status = (task.response as? HTTPURLResponse)?.statusCode
        let message = status.map { "WebSocket handshake failed: HTTP \($0)" } ?? error?.localizedDescription ?? "Connection closed"
        finish(.failed(message))
    }
}

extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
