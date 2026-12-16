import AppKit
import SwiftUI
import TeapotCore

struct ResponseView: View {
    @Environment(Workspace.self) private var workspace

    enum Tab: String, CaseIterable, Identifiable {
        case body = "Body", headers = "Headers", raw = "Raw"
        var id: String { rawValue }
    }

    @State private var tab: Tab = .body
    @State private var pretty = true

    var body: some View {
        VStack(spacing: 0) {
            if let response = workspace.response {
                summary(response)
                Divider()
                content(response)
            } else if let error = workspace.runError {
                ContentUnavailableView {
                    Label("Request failed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error).textSelection(.enabled)
                }
            } else if workspace.isRunning {
                ProgressView("Brewing…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "No response yet",
                    systemImage: "cup.and.saucer",
                    description: Text("Run a request with ⌘↩ or the ▶ marker in the gutter.")
                )
            }
        }
        .frame(minWidth: 320)
        .overlay(alignment: .top) {
            if workspace.isRunning && workspace.response != nil {
                ProgressView().progressViewStyle(.linear).frame(height: 2)
            }
        }
    }

    private func summary(_ r: HTTPResponseRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Text("\(r.statusCode) \(r.reasonPhrase)")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.statusColor(r.statusCode))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .glassEffect(.regular.tint(Theme.statusColor(r.statusCode).opacity(0.25)), in: .capsule)
                Label(Format.duration(r.duration), systemImage: "clock")
                    .help("Total time")
                Label(Format.size(r.totalSize), systemImage: "arrow.down.circle")
                    .help("Body \(Format.size(r.bodySize)) + headers \(Format.size(r.headersSize))")
                if !r.redirects.isEmpty {
                    Label("\(r.redirects.count)", systemImage: "arrow.triangle.turn.up.right.diamond")
                        .help("Redirects:\n" + r.redirects.map(\.absoluteString).joined(separator: "\n"))
                }
                Spacer()
                Button("Copy as cURL") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(r.request.curlCommand, forType: .string)
                }
                .buttonStyle(.link)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .labelStyle(.titleAndIcon)

            HStack {
                Picker("Response view", selection: $tab) {
                    ForEach(Tab.allCases) { t in
                        Text(t == .headers ? "Headers \(r.headers.count)" : t.rawValue).tag(t)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                if tab == .body, r.isJSON {
                    Toggle("Pretty", isOn: $pretty)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
            }
            if !r.request.unresolvedVariables.isEmpty {
                Label("Unresolved: " + r.request.unresolvedVariables.joined(separator: ", "), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func content(_ r: HTTPResponseRecord) -> some View {
        switch tab {
        case .body:
            if r.isJSON, pretty, let formatted = JSONFormatter.prettyPrint(r.body) {
                CodeEditor(text: .constant(formatted), mode: .json, isEditable: false)
            } else if r.body.isEmpty {
                ContentUnavailableView("Empty body", systemImage: "doc")
            } else {
                CodeEditor(text: .constant(r.bodyText), mode: r.isJSON ? .json : .plain, isEditable: false)
            }
        case .headers:
            Table(r.headers.enumerated().map { IndexedHeader(id: $0.offset, header: $0.element) }) {
                TableColumn("Name") { Text($0.header.name).foregroundStyle(Color(nsColor: Theme.headerName)) }
                    .width(min: 100, ideal: 160)
                TableColumn("Value") { Text($0.header.value).textSelection(.enabled) }
            }
            .font(.system(size: 12, design: .monospaced))
        case .raw:
            CodeEditor(text: .constant(r.rawText), mode: .plain, isEditable: false)
        }
    }
}

private struct IndexedHeader: Identifiable {
    let id: Int
    let header: HTTPHeader
}
