import SwiftUI
import TeapotCore

// M13: the headers added when the request is sent, greyed under the request's own headers
// (read-only; Override writes one into the request, which then wins).

extension Workspace {
    /// What goes out without being written in the request, for the selected environment.
    func automaticHeaders(_ request: HTTPRequestDefinition, in file: HTTPFileDocument) -> [AutomaticHeaders.Item] {
        let r = resolver
        var builder = RequestBuilder(resolver: r, baseDirectory: file.url.deletingLastPathComponent())
        builder.failOnUnresolvedURLVariables = false
        let prepared = request.method == "WEBSOCKET" ? nil : try? builder.build(request)
        let declared = request.headers.map { (name: r.resolve($0.name).text, value: r.resolve($0.value).text) }
        let cookies = request.tags["no-cookie-jar"] != nil ? [] : outgoingCookies(request).map { "\($0.name)=\($0.value)" }
        return AutomaticHeaders.items(declared: declared, prepared: prepared, url: URL(string: r.resolve(request.url).text),
                                      method: request.method, hasBody: request.body != nil, cookies: cookies, tags: request.tags)
    }
}

/// "Added when sent": the automatic headers, greyed, each with Override when it can be set.
struct AutomaticHeadersSection: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument
    let request: HTTPRequestDefinition
    let override: (String, String) -> Void

    var body: some View {
        let items = workspace.automaticHeaders(request, in: file)
        if !items.isEmpty {
            Section {
                ForEach(items) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "lock")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .frame(width: 16)
                            .accessibilityHidden(true)
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(item.name).frame(width: 190, alignment: .leading)
                                Text(item.value).frame(maxWidth: .infinity, alignment: .leading).truncationMode(.middle)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name)
                                Text(item.value).truncationMode(.middle)
                            }
                        }
                        .font(.system(.callout, design: .monospaced))
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                        Text(item.source).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                        if item.canOverride {
                            Button("Override") { override(item.name, item.value) }
                                .buttonStyle(.borderless)
                                .font(.caption)
                                .help("Write \(item.name) into the request: its value then wins")
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(item.name): \(item.value), added by \(item.source)")
                }
            } header: {
                Text("Added when sent")
            } footer: {
                Text("Read-only: the client adds these unless the request sets them. Override copies one into the request to change it.")
            }
        }
    }
}
