import SwiftUI
import TeapotCore

// MARK: - Response ▸ Cookies

/// `Set-Cookie` headers of the response (stored / rejected) and the cookies that were sent.
struct ResponseCookiesView: View {
    let response: HTTPResponseRecord
    let redactor: Redactor
    @AppStorage("maskCookieValues") private var maskValues = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if response.cookies.isEmpty && response.sentCookies.isEmpty {
                    ContentUnavailableView("No cookies", systemImage: "birthday.cake",
                                           description: Text("The response set no cookies and none were sent."))
                }
                if !response.cookies.isEmpty {
                    Text("Received (Set-Cookie)").font(.headline)
                    let columns = [ZebraColumn(title: "Name", width: 110), ZebraColumn(title: "Value"),
                                   ZebraColumn(title: "Scope", width: 140), ZebraColumn(title: "Status", width: 170)]
                    ZebraTable(columns: columns) {
                        ForEach(Array(response.cookies.enumerated()), id: \.offset) { i, entry in
                            ZebraRow(index: i, columns: columns, dimmed: entry.rejection != nil) { column in
                                cell(column.title, entry)
                            }
                        }
                    }
                }
                if !response.sentCookies.isEmpty {
                    Text("Sent (Cookie header)").font(.headline).padding(.top, 4)
                    let columns = [ZebraColumn(title: "Name", width: 180), ZebraColumn(title: "Value")]
                    ZebraTable(columns: columns) {
                        ForEach(Array(response.sentCookies.enumerated()), id: \.offset) { i, pair in
                            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
                            ZebraRow(index: i, columns: columns) { column in
                                if column.title == "Name" {
                                    Text(parts.first ?? "").foregroundStyle(Color(nsColor: Theme.headerName))
                                } else {
                                    Text(display(parts.count > 1 ? parts[1] : "")).textSelection(.enabled)
                                }
                            }
                        }
                    }
                }
            }
            .font(.system(size: 12, design: .monospaced))
            .padding(12)
        }
    }

    private func display(_ value: String) -> String {
        maskValues ? redactor.redact(value) : value
    }

    @ViewBuilder
    private func cell(_ column: String, _ entry: SetCookieEntry) -> some View {
        let c = entry.cookie
        switch column {
        case "Name": Text(c?.name ?? entry.raw.split(separator: "=").first.map(String.init) ?? "").foregroundStyle(Color(nsColor: Theme.headerName))
        case "Value": Text(display(c?.value ?? "")).textSelection(.enabled).lineLimit(2)
        case "Scope": Text(c.map { ($0.hostOnly ? "" : ".") + $0.domain + $0.path } ?? "").lineLimit(2)
        default:
            if let rejection = entry.rejection {
                Label(rejection, systemImage: "xmark.circle").foregroundStyle(.orange).help(entry.raw)
            } else if let c, c.expires.map({ $0 < Date() }) == true {
                Label("Deleted", systemImage: "trash").foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Label(CookieFormat.flags(c), systemImage: "checkmark.circle").foregroundStyle(Theme.statusColor(200))
                    Text(CookieFormat.expires(c)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

enum CookieFormat {
    static let date: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    static func expires(_ c: Cookie?) -> String {
        guard let c else { return "" }
        guard let e = c.expires else { return "Session" }
        if e < Date() { return "Expired" }
        return e.formatted(date: .abbreviated, time: .shortened)
    }

    static func flags(_ c: Cookie?) -> String {
        guard let c else { return "Stored" }
        var f: [String] = []
        if c.secure { f.append("Secure") }
        if c.httpOnly { f.append("HttpOnly") }
        if let s = c.sameSite { f.append("SameSite=\(s)") }
        return f.isEmpty ? "Stored" : f.joined(separator: " ")
    }
}

// MARK: - Response ▸ Timeline

/// DNS / connect / TLS / TTFB / download per hop, with HTTP version, reuse and TLS details.
struct TimelineView: View {
    let timeline: ConnectionTimeline

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    Label(Format.duration(timeline.total), systemImage: "stopwatch").font(.headline)
                    if timeline.redirectCount > 0 {
                        Label("\(timeline.redirectCount) redirect\(timeline.redirectCount == 1 ? "" : "s")", systemImage: "arrow.triangle.turn.up.right.diamond")
                    }
                    Spacer()
                }
                ForEach(timeline.hops) { hop in
                    HopView(hop: hop, total: max(timeline.total, 0.001), isLast: hop.id == timeline.hops.last?.id)
                }
                ForEach(timeline.notes, id: \.self) { note in
                    Label(note, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(14)
        }
    }
}

private struct HopView: View {
    let hop: TimelineHop
    let total: TimeInterval
    let isLast: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(hop.method ?? "GET").font(.system(size: 11, weight: .bold, design: .monospaced))
                Text(hop.url?.absoluteString ?? "").font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                Spacer()
                if let status = hop.statusCode {
                    Text("\(status)").font(.system(size: 12, weight: .semibold, design: .monospaced)).foregroundStyle(Theme.statusColor(status))
                }
            }
            HStack(spacing: 6) {
                Chip(text: hop.httpVersion, systemImage: "network")
                Chip(text: hop.reusedConnection ? "Reused connection" : "New connection",
                     systemImage: hop.reusedConnection ? "arrow.triangle.2.circlepath" : "link")
                if let address = hop.remoteAddress {
                    Chip(text: address + (hop.remotePort.map { ":\($0)" } ?? ""), systemImage: "server.rack")
                }
                if hop.proxyConnection { Chip(text: "Proxy", systemImage: "arrow.left.arrow.right") }
                if let fetch = hop.fetchType, !["network", "Network Load", "unknown"].contains(fetch) { Chip(text: fetch, systemImage: "tray") }
            }
            VStack(spacing: 5) {
                ForEach(TimelinePhase.Kind.allCases, id: \.self) { kind in
                    if let phase = hop.phase(kind) {
                        PhaseRow(phase: phase, total: total)
                    }
                }
            }
            if let location = hop.location, !isLast {
                Label("Redirect → \(location)", systemImage: "arrow.turn.down.right").font(.caption).foregroundStyle(.secondary)
            }
            if let tls = hop.tls {
                TLSView(tls: tls)
            }
            HStack(spacing: 16) {
                if let b = hop.requestHeaderBytes { Text("Request \(Format.size(Int(b + (hop.requestBodyBytes ?? 0))))") }
                if let b = hop.responseHeaderBytes { Text("Response \(Format.size(Int(b + (hop.responseBodyBytes ?? 0))))") }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .background(.background.secondary, in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator, lineWidth: 0.5))
    }
}

private struct PhaseRow: View {
    let phase: TimelinePhase
    let total: TimeInterval

    var color: Color {
        switch phase.kind {
        case .queued: .gray
        case .dns: .teal
        case .connect: .orange
        case .tls: .purple
        case .send: .blue
        case .wait: .green
        case .download: .cyan
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(phase.kind.rawValue).font(.caption).frame(width: 120, alignment: .leading)
            GeometryReader { geo in
                let x = geo.size.width * CGFloat(max(0, phase.start) / total)
                let w = max(2, geo.size.width * CGFloat(phase.duration / total))
                RoundedRectangle(cornerRadius: 3).fill(color.gradient)
                    .frame(width: min(w, geo.size.width - min(x, geo.size.width - 2)), height: 10)
                    .offset(x: min(x, geo.size.width - 2))
                    .frame(maxHeight: .infinity)
            }
            .frame(height: 14)
            Text(Format.duration(phase.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 70, alignment: .trailing)
        }
    }
}

private struct TLSView: View {
    let tls: TLSDetails

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "lock.fill").foregroundStyle(.green)
                Text([tls.protocolVersion, tls.cipherSuite].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11.5, design: .monospaced))
            }
            ForEach(Array(tls.certificates.enumerated()), id: \.offset) { i, cert in
                HStack(spacing: 6) {
                    Image(systemName: i == 0 ? "doc.badge.ellipsis" : "checkmark.seal").foregroundStyle(.secondary)
                    Text(cert.subject).font(.system(size: 11.5, design: .monospaced))
                    if let issuer = cert.issuer { Text("issued by \(issuer)").font(.caption).foregroundStyle(.secondary) }
                    if let date = cert.notValidAfter {
                        Text("until \(date.formatted(date: .abbreviated, time: .omitted))").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, CGFloat(i) * 14)
            }
        }
    }
}

private struct Chip: View {
    let text: String
    let systemImage: String

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.caption)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Color.primary.opacity(0.06), in: .capsule)
    }
}

// MARK: - Server-Sent Events

struct ServerEventsView: View {
    let events: [SSEEvent]
    var isLive = false
    var stopped = false
    var onStop: (() -> Void)?
    @State private var selection: SSEEvent.ID?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if isLive {
                    ProgressView().controlSize(.small)
                    Text("Streaming events…").font(.headline)
                } else {
                    Image(systemName: "dot.radiowaves.left.and.right")
                    Text("Server-Sent Events").font(.headline)
                }
                Text("\(events.count)").foregroundStyle(.secondary).monospacedDigit()
                if stopped { Text("stopped").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if let onStop, isLive {
                    Button("Stop", systemImage: "stop.fill", action: onStop).keyboardShortcut(".", modifiers: .command)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            if events.isEmpty {
                ContentUnavailableView("Waiting for events", systemImage: "hourglass")
            } else {
                ScrollViewReader { proxy in
                    List(selection: $selection) {
                        ForEach(events) { event in
                            MessageRow(date: event.date, badge: event.event, badgeColor: .teal, text: event.data,
                                       detail: event.lastEventID.map { "id \($0)" })
                                .tag(event.id)
                                .id(event.id)
                        }
                    }
                    .listStyle(.plain)
                    .onChange(of: events.count) { if isLive, let last = events.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }
        }
    }
}

/// One timestamped message (SSE event or WebSocket frame); JSON is shown pretty.
private struct MessageRow: View {
    let date: Date
    let badge: String
    let badgeColor: Color
    let text: String
    var detail: String?

    static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Self.time.string(from: date)).font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
            Text(badge)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(badgeColor)
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(badgeColor.opacity(0.12), in: .capsule)
            VStack(alignment: .leading, spacing: 2) {
                Text(JSONFormatter.prettyPrint(text) ?? text)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - WebSocket

struct WebSocketView: View {
    let messages: [WebSocketMessage]
    var log: WebSocketLog?
    var isLive = false
    var onSend: ((String) -> Void)?
    /// A binary frame (base64 typed in the send box).
    var onSendData: ((Data) -> Void)?
    /// Picks a file and sends its bytes as one binary frame.
    var onSendFile: (() -> Void)?
    var onStop: (() -> Void)?
    @State private var draft = ""
    @State private var binary = false

    private var draftData: Data? { Data(base64Encoded: draft.filter { !$0.isWhitespace }) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if isLive {
                    Circle().fill(.green).frame(width: 8, height: 8)
                    Text("Connected").font(.headline)
                } else {
                    Image(systemName: "bolt.horizontal")
                    Text("WebSocket").font(.headline)
                }
                Text("↑\(messages.filter { $0.direction == .sent }.count) ↓\(messages.filter { $0.direction == .received }.count)")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                if let log, let code = log.closeCode {
                    Text("closed \(code)\(log.closeReason.map { " \($0)" } ?? "")").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let onStop, isLive {
                    Button("Close", systemImage: "xmark.circle", action: onStop).keyboardShortcut(".", modifiers: .command)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            if let error = log?.error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout)
                    .padding(.horizontal, 14).padding(.bottom, 8)
            }
            Divider()
            ScrollViewReader { proxy in
                List {
                    ForEach(messages) { m in
                        MessageRow(date: m.date, badge: badge(m), badgeColor: color(m), text: m.text)
                            .id(m.id)
                    }
                }
                .listStyle(.plain)
                .onChange(of: messages.count) { if let last = messages.last { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
            if let onSend, isLive {
                Divider()
                HStack(alignment: .bottom, spacing: 8) {
                    if onSendData != nil {
                        Picker("Frame", selection: $binary) {
                            Text("Text").tag(false)
                            Text("Binary").tag(true)
                        }
                        .labelsHidden()
                        .fixedSize()
                        .help("Binary: type base64; the decoded bytes are sent as one binary frame")
                    }
                    TextField(binary ? "Base64 (⌘↩ sends a binary frame)" : "Message (⌘↩ sends)", text: $draft, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(1...6)
                    if let onSendFile {
                        Button("File…", systemImage: "doc.badge.arrow.up", action: onSendFile)
                            .labelStyle(.iconOnly)
                            .help("Send a file's bytes as one binary frame")
                    }
                    Button("Send", systemImage: "paperplane.fill") {
                        let text = draft
                        guard !text.isEmpty else { return }
                        if binary {
                            guard let data = draftData else { return }
                            onSendData?(data)
                        } else {
                            onSend(text)
                        }
                        draft = ""
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(draft.isEmpty || (binary && draftData == nil))
                }
                .padding(10)
            }
        }
    }

    private func badge(_ m: WebSocketMessage) -> String {
        switch m.direction {
        case .sent: m.isBinary ? "↑ sent · binary" : "↑ sent"
        case .received: m.isBinary ? "↓ received · binary" : "↓ received"
        case .info: "info"
        case .error: "error"
        }
    }

    private func color(_ m: WebSocketMessage) -> Color {
        switch m.direction {
        case .sent: .blue
        case .received: .green
        case .info: .secondary
        case .error: .red
        }
    }
}
