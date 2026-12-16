import Foundation

/// One Server-Sent Event (`text/event-stream`).
public struct SSEEvent: Hashable, Sendable, Identifiable {
    public var id: Int
    /// `event:` field; `message` when absent.
    public var event: String
    public var data: String
    /// `id:` field (the last event ID in effect when the event was dispatched).
    public var lastEventID: String?
    /// `retry:` reconnection time in milliseconds, when sent with this event.
    public var retry: Int?
    public var date: Date

    public init(id: Int, event: String = "message", data: String, lastEventID: String? = nil, retry: Int? = nil, date: Date = Date()) {
        self.id = id
        self.event = event
        self.data = data
        self.lastEventID = lastEventID
        self.retry = retry
        self.date = date
    }
}

/// Incremental parser for the HTML Living Standard event stream format (§9.2.6):
/// UTF-8, optional BOM, CR / LF / CRLF line endings, `:` comments, `event` / `data` /
/// `id` / `retry` fields, dispatch on a blank line. Feed chunks as they arrive.
public struct SSEParser: Sendable {
    private var buffer = Data()
    private var started = false
    private var pendingCR = false
    private var eventType = ""
    private var dataBuffer = ""
    private var hasData = false
    private var retry: Int?
    public private(set) var lastEventID: String?
    public private(set) var comments = 0
    private var counter = 0

    public init() {}

    public static func isEventStream(contentType: String?) -> Bool {
        (contentType ?? "").lowercased().split(separator: ";").first?.trimmingCharacters(in: .whitespaces) == "text/event-stream"
    }

    /// Returns the events completed by `chunk`.
    public mutating func feed(_ chunk: Data, now: Date = Date()) -> [SSEEvent] {
        var bytes = chunk[...]
        if !started {
            buffer.append(contentsOf: bytes)
            guard buffer.count >= 3 || !buffer.starts(with: Data([0xEF, 0xBB, 0xBF]).prefix(buffer.count)) else { return [] }
            started = true
            if buffer.starts(with: [0xEF, 0xBB, 0xBF]) { buffer.removeFirst(3) }
            bytes = buffer[...]
            buffer = Data()
        }
        var events: [SSEEvent] = []
        for b in bytes {
            if pendingCR {
                pendingCR = false
                if b == 0x0A { continue } // CRLF
            }
            if b == 0x0D || b == 0x0A {
                if b == 0x0D { pendingCR = true }
                let line = String(decoding: buffer, as: UTF8.self)
                buffer.removeAll(keepingCapacity: true)
                if let e = process(line, now: now) { events.append(e) }
            } else {
                buffer.append(b)
            }
        }
        return events
    }

    /// End of stream: an incomplete event (no trailing blank line) is discarded, as the spec says.
    public mutating func finish() -> [SSEEvent] {
        buffer.removeAll()
        dataBuffer = ""
        hasData = false
        eventType = ""
        return []
    }

    private mutating func process(_ line: String, now: Date) -> SSEEvent? {
        if line.isEmpty { return dispatch(now: now) }
        if line.hasPrefix(":") { comments += 1; return nil }
        let field: String
        var value: String
        if let colon = line.firstIndex(of: ":") {
            field = String(line[..<colon])
            value = String(line[line.index(after: colon)...])
            if value.hasPrefix(" ") { value.removeFirst() }
        } else {
            field = line
            value = ""
        }
        switch field {
        case "event": eventType = value
        case "data":
            dataBuffer += value + "\n"
            hasData = true
        case "id":
            if !value.contains("\0") { lastEventID = value }
        case "retry":
            if !value.isEmpty, value.allSatisfy(\.isASCII), value.allSatisfy(\.isNumber) { retry = Int(value) }
        default: break
        }
        return nil
    }

    private mutating func dispatch(now: Date) -> SSEEvent? {
        defer {
            dataBuffer = ""
            hasData = false
            eventType = ""
            retry = nil
        }
        guard hasData else { return nil }
        var data = dataBuffer
        if data.hasSuffix("\n") { data.removeLast() }
        counter += 1
        return SSEEvent(id: counter, event: eventType.isEmpty ? "message" : eventType, data: data,
                        lastEventID: lastEventID, retry: retry, date: now)
    }
}
