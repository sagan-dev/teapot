import SwiftUI
import TeapotCore

struct EditorPane: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument

    var body: some View {
        @Bindable var file = file
        VStack(spacing: 0) {
            RequestBar(file: file)
            Divider()
            CodeEditor(
                text: $file.text,
                mode: .http,
                requestLines: file.parsed.requests.map(\.requestLineRange.startLine),
                revealLine: workspace.revealRequest,
                onCursorLine: { line in
                    if workspace.cursorLine != line { workspace.cursorLine = line }
                },
                onRunLine: { line in
                    if let req = file.parsed.request(atLine: line) {
                        workspace.cursorLine = line
                        workspace.run(req, in: file)
                    }
                }
            )
            .id(file.url)
            Divider()
            StatusBar(file: file)
        }
    }
}

/// Figma: method + URL field with highlighted `{{variables}}` and a Send button.
private struct RequestBar: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument

    var body: some View {
        let request = workspace.currentRequest
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                if let request {
                    MethodBadge(method: request.method)
                    Text(Self.highlighted(request.url))
                        .font(.system(size: 12.5, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(resolvedPreview(request))
                } else {
                    Text("Place the cursor in a request — ⌘↩ runs it")
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(.background.secondary, in: .rect(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator, lineWidth: 0.5))

            if workspace.isRunning {
                Button("Stop", systemImage: "stop.fill") { workspace.cancelRun() }
                    .buttonStyle(.glass)
                    .controlSize(.large)
            } else {
                Button {
                    workspace.runAtCursor()
                } label: {
                    Label("Send", systemImage: "paperplane.fill")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(request == nil)
                .help("Run request under cursor (⌘↩)")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func resolvedPreview(_ request: HTTPRequestDefinition) -> String {
        let r = workspace.resolver.resolve(request.url)
        return r.unresolved.isEmpty ? r.text : r.text + "\nUnresolved: " + r.unresolved.joined(separator: ", ")
    }

    static func highlighted(_ url: String) -> AttributedString {
        var out = AttributedString()
        var rest = url[...]
        while let open = rest.range(of: "{{"), let close = rest[open.upperBound...].range(of: "}}") {
            out += AttributedString(String(rest[..<open.lowerBound]))
            var v = AttributedString(String(rest[open.lowerBound..<close.upperBound]))
            v.foregroundColor = Color(nsColor: Theme.variable)
            out += v
            rest = rest[close.upperBound...]
        }
        out += AttributedString(String(rest))
        return out
    }
}

private struct StatusBar: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument

    var body: some View {
        HStack(spacing: 10) {
            Text(file.relativePath)
            Text("Ln \(workspace.cursorLine)").monospacedDigit()
            if let r = workspace.currentRequest {
                Text(r.displayName).lineLimit(1)
                if !r.preRequestScripts.isEmpty || !r.responseHandlers.isEmpty {
                    Label(Self.scriptSummary(r), systemImage: "curlybraces")
                        .help("Scripts run in JavaScriptCore: pre-request before sending, response handlers after every response.")
                }
            }
            if let d = file.parsed.diagnostics.first {
                Label("Line \(d.line): \(d.message)", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }
            Spacer()
            Text("JetBrains .http compatible").foregroundStyle(.tertiary)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 24)
    }

    static func scriptSummary(_ r: HTTPRequestDefinition) -> String {
        var parts: [String] = []
        if !r.preRequestScripts.isEmpty { parts.append("pre-request") }
        if !r.responseHandlers.isEmpty { parts.append(r.responseHandlers.count == 1 ? "handler" : "\(r.responseHandlers.count) handlers") }
        return parts.joined(separator: " + ")
    }
}
