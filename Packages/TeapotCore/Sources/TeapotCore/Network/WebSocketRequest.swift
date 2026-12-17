import Foundation

/// The scripted part of a JetBrains `WEBSOCKET` request: messages separated by `===`,
/// `=== wait-for-server` waits for a server message before the next one is sent.
///
/// ```http
/// WEBSOCKET ws://localhost:8080/ws
/// Content-Type: application/json
///
/// ===
/// { "message": "Hello" }
/// === wait-for-server
/// { "message": "after the first reply" }
/// === binary
/// AAECAw==
/// ```
/// `=== binary` (Teapot extension) sends the next message as a binary frame: base64 text, or the
/// raw bytes of a `< ./file` reference.
public enum WebSocketStep: Hashable, Sendable {
    case send(String)
    case sendBinary(Data)
    /// Wait for the next server message (repeat the line to wait for several).
    case waitForServer
}

public enum WebSocketScript {
    public static func parse(_ body: String) -> [WebSocketStep] {
        var steps: [WebSocketStep] = []
        var current: [String] = []
        var binary = false
        func flush() {
            var lines = current
            while let f = lines.first, f.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeFirst() }
            while let l = lines.last, l.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
            if !lines.isEmpty {
                let text = lines.joined(separator: "\n")
                if binary, let data = Data(base64Encoded: text.filter { !$0.isWhitespace }) {
                    steps.append(.sendBinary(data))
                } else {
                    steps.append(.send(text))
                }
            }
            current = []
        }
        for line in body.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("===") {
                flush()
                let option = t.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased()
                binary = option == "binary"
                if option == "wait-for-server" {
                    steps.append(.waitForServer)
                }
            } else {
                current.append(line)
            }
        }
        flush()
        return steps
    }
}

/// One WebSocket frame or connection event, for the message log.
public struct WebSocketMessage: Hashable, Sendable, Identifiable {
    public enum Direction: String, Hashable, Sendable { case sent, received, info, error }
    public var id: Int
    public var date: Date
    public var direction: Direction
    public var text: String
    public var isBinary = false
    /// The bytes of a binary frame.
    public var data: Data?

    /// Binary frames: UTF-8 text when it is printable, otherwise `N bytes · base64`.
    public static func describe(_ data: Data) -> String {
        if let s = String(data: data, encoding: .utf8), !s.unicodeScalars.contains(where: { $0.value < 0x20 && $0 != "\n" && $0 != "\r" && $0 != "\t" }) {
            return s
        }
        return "\(data.count) bytes · base64 \(data.base64EncodedString())"
    }

    public var isJSON: Bool {
        guard direction == .sent || direction == .received else { return false }
        return JSONFormatter.looksLikeJSON(Data(text.utf8))
    }
}

public struct WebSocketLog: Sendable {
    public var url: URL
    public var startedAt: Date
    public var messages: [WebSocketMessage] = []
    public var error: String?
    public var closeCode: Int?
    public var closeReason: String?
    public var stoppedByUser = false
    public var negotiatedProtocol: String?
    public var duration: TimeInterval = 0

    public var sentCount: Int { messages.filter { $0.direction == .sent }.count }
    public var receivedCount: Int { messages.filter { $0.direction == .received }.count }
    /// The connection was established (`101 Switching Protocols`).
    public var connected: Bool { messages.contains { $0.direction == .info && $0.text.hasPrefix("Connected") } }

    /// The frames for response handler scripts: `[{type, text, data, binary, base64, time}]` as JSON
    /// (`data` is the parsed JSON of a text frame, when it is JSON).
    public var scriptMessagesJSON: String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let items: [[String: Any]] = messages.filter { $0.direction == .sent || $0.direction == .received }.map { m in
            var o: [String: Any] = ["type": m.direction.rawValue, "text": m.text, "binary": m.isBinary, "time": iso.string(from: m.date)]
            if let d = m.data { o["base64"] = d.base64EncodedString() }
            if !m.isBinary, let parsed = try? JSONSerialization.jsonObject(with: Data(m.text.utf8), options: [.fragmentsAllowed]) {
                o["data"] = parsed
            } else {
                o["data"] = m.text
            }
            return o
        }
        let data = (try? JSONSerialization.data(withJSONObject: items, options: [])) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

/// Runs a `WEBSOCKET` request: connect, play the scripted steps, then (interactive) keep the
/// connection open for the send box until Stop or the server closes it.
public enum WebSocketClient {
    public typealias EventHandler = @Sendable (WebSocketMessage) async -> Void

    /// - Parameters:
    ///   - keepOpen: interactive runs stay connected after the script; otherwise the
    ///     connection closes once the script is done and `linger` seconds passed without traffic.
    public static func run(url: URL, headers: [HTTPHeader], steps: [WebSocketStep], control: StreamControl,
                           timeout: TimeInterval, keepOpen: Bool, linger: TimeInterval = 1,
                           network: NetworkConfiguration = .default, onEvent: @escaping EventHandler = { _ in }) async -> WebSocketLog {
        let box = LogBox(WebSocketLog(url: url, startedAt: Date()), onEvent: onEvent)
        let clock = ContinuousClock()
        let t0 = clock.now

        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        for h in headers where h.name.lowercased() != "content-type" {
            request.addValue(h.value, forHTTPHeaderField: h.name)
        }
        let challenges = ChallengeHandler(configuration: network)
        let delegate = OpenDelegate(challenges: challenges)
        let session = URLSession(configuration: HTTPExecutor.configuration(proxy: network.proxy), delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.webSocketTask(with: request)

        await box.record(.info, "Connecting to \(url.absoluteString)")
        task.resume()
        switch await delegate.waitForOpen(timeout: timeout) {
        case .opened(let proto):
            box.update { $0.negotiatedProtocol = proto }
            await box.record(.info, "Connected" + (proto.map { " (sub-protocol \($0))" } ?? ""))
        case .failed(let message):
            box.update { $0.error = message }
            await box.record(.error, message)
            return box.finish(duration: (clock.now - t0).seconds)
        case .timedOut:
            box.update { $0.error = "Connection timed out" }
            await box.record(.error, "Connection timed out")
            return box.finish(duration: (clock.now - t0).seconds)
        }

        control.onStop { task.cancel(with: .normalClosure, reason: nil) }
        control.onSend { text in
            Task {
                await box.record(.sent, text)
                do {
                    try await task.send(.string(text))
                } catch {
                    await box.record(.error, "Send failed: \(error.localizedDescription)")
                }
            }
        }
        control.onSendData { data in
            Task {
                await box.record(.sent, WebSocketMessage.describe(data), binary: true, data: data)
                do {
                    try await task.send(.data(data))
                } catch {
                    await box.record(.error, "Send failed: \(error.localizedDescription)")
                }
            }
        }

        // Receive loop.
        let received = Counter()
        let receiver = Task {
            while true {
                let message: URLSessionWebSocketTask.Message
                do {
                    message = try await task.receive()
                } catch {
                    if control.isStopped {
                        box.update { $0.stoppedByUser = true }
                        await box.record(.info, "Closed by user")
                    } else if task.closeCode != .invalid {
                        let reason = task.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? ""
                        box.update { $0.closeCode = task.closeCode.rawValue; $0.closeReason = reason }
                        await box.record(.info, "Closed by the server (\(task.closeCode.rawValue))" + (reason.isEmpty ? "" : ": \(reason)"))
                    } else if !box.closing {
                        box.update { $0.error = error.localizedDescription }
                        await box.record(.error, error.localizedDescription)
                    } else {
                        await box.record(.info, "Closed")
                    }
                    received.close()
                    return
                }
                switch message {
                case .string(let s): await box.record(.received, s)
                case .data(let d): await box.record(.received, WebSocketMessage.describe(d), binary: true, data: d)
                @unknown default: break
                }
                received.increment()
            }
        }

        // Scripted steps.
        var waited = 0
        for step in steps {
            if control.isStopped || received.isClosed { break }
            switch step {
            case .send(let text):
                await box.record(.sent, text)
                do {
                    try await task.send(.string(text))
                } catch {
                    await box.record(.error, "Send failed: \(error.localizedDescription)")
                }
            case .sendBinary(let data):
                await box.record(.sent, WebSocketMessage.describe(data), binary: true, data: data)
                do {
                    try await task.send(.data(data))
                } catch {
                    await box.record(.error, "Send failed: \(error.localizedDescription)")
                }
            case .waitForServer:
                waited += 1
                let ok = await received.wait(atLeast: waited, timeout: timeout)
                if !ok, !received.isClosed {
                    await box.record(.error, "No server message within \(Int(timeout)) s (wait-for-server)")
                    waited = received.value
                }
            }
        }

        if keepOpen {
            await received.waitUntilClosed()
        } else if !received.isClosed, !control.isStopped {
            // Let late replies arrive, then close.
            var last = received.value
            while true {
                try? await Task.sleep(for: .seconds(linger))
                if received.isClosed || received.value == last { break }
                last = received.value
            }
            box.closing = true
            task.cancel(with: .normalClosure, reason: nil)
            await received.waitUntilClosed()
        }
        receiver.cancel()
        return box.finish(duration: (clock.now - t0).seconds)
    }
}

private final class LogBox: @unchecked Sendable { // guarded by `lock`
    private let lock = NSLock()
    private var log: WebSocketLog
    private var counter = 0
    private let onEvent: WebSocketClient.EventHandler
    private var _closing = false

    init(_ log: WebSocketLog, onEvent: @escaping WebSocketClient.EventHandler) {
        self.log = log
        self.onEvent = onEvent
    }

    var closing: Bool {
        get { lock.withLock { _closing } }
        set { lock.withLock { _closing = newValue } }
    }

    func update(_ body: (inout WebSocketLog) -> Void) { lock.withLock { body(&log) } }

    func record(_ direction: WebSocketMessage.Direction, _ text: String, binary: Bool = false, data: Data? = nil) async {
        let m: WebSocketMessage = lock.withLock {
            counter += 1
            let m = WebSocketMessage(id: counter, date: Date(), direction: direction, text: text, isBinary: binary, data: data)
            log.messages.append(m)
            return m
        }
        await onEvent(m)
    }

    func finish(duration: TimeInterval) -> WebSocketLog {
        lock.withLock {
            log.duration = duration
            return log
        }
    }
}

/// Counts received messages; waiters resume when a count is reached or the socket closes.
private final class Counter: @unchecked Sendable { // guarded by `lock`
    private let lock = NSLock()
    private var count = 0
    private var closed = false
    private var waiters: [(Int, CheckedContinuation<Bool, Never>)] = []

    var value: Int { lock.withLock { count } }
    var isClosed: Bool { lock.withLock { closed } }

    func increment() {
        let ready: [CheckedContinuation<Bool, Never>] = lock.withLock {
            count += 1
            let r = waiters.filter { $0.0 <= count }.map(\.1)
            waiters.removeAll { $0.0 <= count }
            return r
        }
        ready.forEach { $0.resume(returning: true) }
    }

    func close() {
        let all: [CheckedContinuation<Bool, Never>] = lock.withLock {
            closed = true
            defer { waiters = [] }
            return waiters.map(\.1)
        }
        all.forEach { $0.resume(returning: false) }
    }

    func wait(atLeast n: Int, timeout: TimeInterval) async -> Bool {
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            self?.expire(n)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            let immediate: Bool? = lock.withLock {
                if count >= n { return true }
                if closed { return false }
                waiters.append((n, c))
                return nil
            }
            if let immediate { c.resume(returning: immediate) }
        }
    }

    private func expire(_ n: Int) {
        let timedOut: [CheckedContinuation<Bool, Never>] = lock.withLock {
            let r = waiters.filter { $0.0 == n }.map(\.1)
            waiters.removeAll { $0.0 == n }
            return r
        }
        timedOut.forEach { $0.resume(returning: false) }
    }

    func waitUntilClosed() async {
        while !isClosed {
            _ = await wait(atLeast: Int.max, timeout: 3600)
        }
    }
}

private final class OpenDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    enum OpenResult { case opened(String?), failed(String), timedOut }
    private let lock = NSLock()
    private var result: OpenResult?
    private var continuation: CheckedContinuation<OpenResult, Never>?
    private let challenges: ChallengeHandler

    init(challenges: ChallengeHandler) { self.challenges = challenges }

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

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        challenges.handle(challenge)
    }
}
