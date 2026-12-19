import SwiftUI
import TeapotCore

/// Mock Server window (macOS) / sheet (iPad): port, start / stop, routes and the request log.
struct MockServerView: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        let mock = workspace.mock
        VStack(spacing: 0) {
            MockServerBar()
            Divider()
            SplitHStack {
                ScrollView { MockRoutesList() }
                    .frame(minWidth: Platform.macMin(380), idealWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
                ScrollView { MockRequestLog() }
                    .frame(minWidth: Platform.macMin(380), idealWidth: 560, maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            Text("Routes: `# @mock 200` with inline `# |` lines or a file, JetBrains `<> response.200.json` references, OpenAPI examples. Header `Prefer: code=404` or `example=name` picks a response.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
        .onAppear { if !mock.isRunning { mock.refreshRoutes(workspace) } }
    }
}

private struct MockServerBar: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        @Bindable var mock = workspace.mock
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Text("127.0.0.1:").foregroundStyle(.secondary)
                TextField("Port", value: $mock.port, format: .number.grouping(.never))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                    .disabled(mock.isRunning)
                    .help("1024–65535; 0 picks a free port")
            }
            .font(.system(.body, design: .monospaced))
            if mock.isRunning {
                Button("Stop", systemImage: "stop.fill") { mock.stop() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(".", modifiers: [.command, .option])
            } else {
                Button("Start", systemImage: "play.fill") { mock.start(workspace) }
                    .buttonStyle(.glassProminent)
                    .disabled(mock.isStarting || workspace.folderURL == nil)
                    .keyboardShortcut(.return, modifiers: [.command, .option])
            }
            if let base = mock.baseURL {
                HStack(spacing: 6) {
                    Circle().fill(.green).frame(width: 7, height: 7)
                    Text(base).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    Button("Copy", systemImage: "doc.on.doc") { Platform.copy(base) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Copy the base URL")
                }
            } else if let error = mock.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            } else {
                Text("Stopped · local only").foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Toggle(".http files", isOn: $mock.includeHTTPFiles)
                .onChange(of: mock.includeHTTPFiles) { mock.refreshRoutes(workspace) }
            Toggle("OpenAPI", isOn: $mock.includeCollections)
                .onChange(of: mock.includeCollections) { mock.refreshRoutes(workspace) }
            Button("Reload Routes", systemImage: "arrow.clockwise") { mock.refreshRoutes(workspace) }
                .labelStyle(.iconOnly)
                .help("Read the .http files and specs again")
        }
        .checkboxToggleStyle()
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

private struct MockRoutesList: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        let mock = workspace.mock
        let columns = [ZebraColumn(title: "Method", width: 64), ZebraColumn(title: "Path"), ZebraColumn(title: "Response", width: 190)]
        VStack(alignment: .leading, spacing: 10) {
            Text("Routes (\(mock.routes.count))").font(.headline)
            if mock.routes.isEmpty {
                ContentUnavailableView("No mocked requests", systemImage: "theatermasks",
                                       description: Text("Add `# @mock 200` above a request, keep JetBrains `<>` response files, or attach an OpenAPI spec to a folder."))
            }
            ForEach(mock.routesBySource, id: \.source) { group in
                Text(group.source).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                ZebraTable(columns: columns) {
                    ForEach(Array(group.routes.enumerated()), id: \.offset) { i, route in
                        ZebraRow(index: i, columns: columns) { column in
                            switch column.title {
                            case "Method": MethodBadge(method: route.method)
                            case "Path":
                                Text(route.pattern.template)
                                    .font(.system(size: 12, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(route.source.label)
                            default:
                                Text(route.summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }
            }
            ForEach(Array(mock.problems.enumerated()), id: \.offset) { _, p in
                Label("\(p.file):\(p.line) — \(p.message)", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MockRequestLog: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        let mock = workspace.mock
        let columns = [ZebraColumn(title: "Time", width: 82), ZebraColumn(title: "Method", width: 74), ZebraColumn(title: "Path"),
                       ZebraColumn(title: "Status", width: 58), ZebraColumn(title: "Answered by")]
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Request log (\(mock.log.count))").font(.headline)
                Spacer()
                Button("Clear") { mock.clearLog() }.disabled(mock.log.isEmpty)
            }
            if mock.log.isEmpty {
                ContentUnavailableView("No requests yet", systemImage: "list.bullet.rectangle",
                                       description: Text(mock.isRunning ? "Send a request to \(mock.baseURL ?? "")." : "Start the server, then send requests to it."))
            } else {
                ZebraTable(columns: columns) {
                    ForEach(Array(mock.log.enumerated()), id: \.element.id) { i, entry in
                        ZebraRow(index: i, columns: columns) { column in
                            switch column.title {
                            case "Time":
                                Text(entry.date, format: .dateTime.hour().minute().second())
                                    .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.secondary)
                            case "Method":
                                MethodBadge(method: entry.method)
                            case "Path":
                                Text(entry.target).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                            case "Status":
                                Text("\(entry.status)").font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Theme.statusColor(entry.status))
                            default:
                                Text(entry.route.map { _ in entry.note } ?? "no route")
                                    .font(.caption)
                                    .foregroundStyle(entry.route == nil ? .orange : .secondary)
                                    .lineLimit(1)
                                    .help(entry.source ?? "")
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
