import SwiftUI
import TeapotCore

struct SidebarView: View {
    @Environment(Workspace.self) private var workspace
    @State private var filter = ""

    var body: some View {
        @Bindable var workspace = workspace
        List(selection: Binding(get: { workspace.sidebarSelection }, set: { workspace.select($0) })) {
            if workspace.folderURL != nil {
                Section {
                    ForEach(workspace.files) { file in
                        fileRow(file)
                    }
                    if workspace.files.isEmpty {
                        Text("No .http files in this folder")
                            .foregroundStyle(.secondary)
                            .font(.callout)
                    }
                } header: {
                    HStack {
                        Text("HTTP Files")
                        Spacer()
                        Text("\(workspace.files.count)").monospacedDigit()
                    }
                }

                if !workspace.history.isEmpty {
                    Section("History") {
                        ForEach(workspace.history) { entry in
                            HStack(spacing: 6) {
                                MethodBadge(method: entry.method)
                                Text(entry.title).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 4)
                                Text(entry.status.map(String.init) ?? "ERR")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(entry.status.map { Theme.statusColor($0) } ?? .red)
                            }
                            .font(.callout)
                            .tag(SidebarItem.request(entry.fileURL, entry.requestIndex))
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .searchable(text: $filter, placement: .sidebar, prompt: "Filter requests")
        .safeAreaInset(edge: .bottom) {
            if let folder = workspace.folderURL {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                    Text(folder.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button {
                        workspace.reload()
                    } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help("Reload files and environments")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
    }

    private func matches(_ req: HTTPRequestDefinition) -> Bool {
        guard !filter.isEmpty else { return true }
        return req.displayName.localizedCaseInsensitiveContains(filter)
            || req.url.localizedCaseInsensitiveContains(filter)
            || req.method.localizedCaseInsensitiveContains(filter)
    }

    @ViewBuilder
    private func fileRow(_ file: HTTPFileDocument) -> some View {
        let requests = file.parsed.requests.filter(matches)
        if filter.isEmpty || !requests.isEmpty || file.name.localizedCaseInsensitiveContains(filter) {
            DisclosureGroup(isExpanded: Binding(
                get: { !filter.isEmpty || workspace.expandedFiles.contains(file.url) },
                set: { open in
                    if open { workspace.expandedFiles.insert(file.url) } else { workspace.expandedFiles.remove(file.url) }
                }
            )) {
                ForEach(requests) { req in
                    HStack(spacing: 6) {
                        MethodBadge(method: req.method)
                        Text(req.displayName)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .font(.callout)
                    .tag(SidebarItem.request(file.url, req.index))
                    .help("\(req.method) \(req.url)")
                }
            } label: {
                HStack(spacing: 6) {
                    Text("{ }")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.tint)
                    Text(file.relativePath).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    if file.isDirty { Circle().fill(.secondary).frame(width: 6, height: 6) }
                    Text(file.parsed.requests.count == 1 ? "1 request" : "\(file.parsed.requests.count) requests")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .tag(SidebarItem.file(file.url))
            }
        }
    }
}
