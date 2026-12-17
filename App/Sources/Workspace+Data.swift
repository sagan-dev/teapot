import AppKit
import Foundation
import TeapotCore
import UniformTypeIdentifiers

enum EditorTab: String, CaseIterable, Identifiable {
    case request = "Request", data = "Data"
    var id: String { rawValue }
}

/// A request of an `.http` file (results per loop row are kept per request).
struct RowKey: Hashable {
    let url: URL
    let index: Int
}

/// Data tab: iteration previews, `# @data` binding, running rows (M7).
extension Workspace {
    /// The iterations `request` would run: pre-request scripts run against a copy of the
    /// globals, the `# @data` file is read; nothing is sent.
    func previewIterations(_ request: HTTPRequestDefinition, in file: HTTPFileDocument) async -> IterationPreview {
        var context = RunContext(file: file.parsed, fileName: file.name, baseDirectory: file.url.deletingLastPathComponent(),
                                 environment: environments.variables(for: selectedEnvironment), settings: settings,
                                 auth: nil, redactor: redactor)
        context.keepWebSocketsOpen = false
        return await runner.preview(request, context: context)
    }

    func rowResults(for request: HTTPRequestDefinition, in file: HTTPFileDocument) -> [Int: ExchangeResult] {
        rowResults[RowKey(url: file.url, index: request.index)] ?? [:]
    }

    /// The bound data file of a request, if any.
    func dataFileURL(_ request: HTTPRequestDefinition, in file: HTTPFileDocument) -> URL? {
        DataBinding(request)?.url(relativeTo: file.url.deletingLastPathComponent())
    }

    /// Picks a CSV file and writes `# @data ./file.csv` into the request. Files outside the
    /// opened folder are copied next to the `.http` file (the folder must stay self-contained).
    func chooseDataFile(for request: HTTPRequestDefinition, in file: HTTPFileDocument) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.commaSeparatedText, .tabSeparatedText, .plainText]
        panel.directoryURL = file.url.deletingLastPathComponent()
        panel.prompt = "Bind"
        panel.message = "Choose a CSV file: the header row names the variables, every row is one iteration."
        guard panel.runModal() == .OK, let picked = panel.url else { return }
        bindDataFile(picked, to: request, in: file)
    }

    func bindDataFile(_ picked: URL, to request: HTTPRequestDefinition, in file: HTTPFileDocument) {
        let directory = file.url.deletingLastPathComponent()
        var url = picked
        if let folderURL, !picked.standardizedFileURL.path.hasPrefix(folderURL.standardizedFileURL.path + "/") {
            var target = directory.appendingPathComponent(picked.lastPathComponent)
            var n = 2
            while FileManager.default.fileExists(atPath: target.path) {
                target = directory.appendingPathComponent("\(picked.deletingPathExtension().lastPathComponent)-\(n).\(picked.pathExtension)")
                n += 1
            }
            do {
                try FileManager.default.copyItem(at: picked, to: target)
                url = target
            } catch {
                runError = "Could not copy \(picked.lastPathComponent) into the folder: \(error.localizedDescription)"
                return
            }
        }
        setDataBinding(DataBinding.relativePath(of: url, from: directory), for: request, in: file)
    }

    func setDataBinding(_ path: String?, for request: HTTPRequestDefinition, in file: HTTPFileDocument) {
        file.text = DataDirective.setting(path, for: request, in: file.text)
        file.saveNow()
        rowResults[RowKey(url: file.url, index: request.index)] = nil
        dataRevision += 1
    }

    func openDataFile(_ request: HTTPRequestDefinition, in file: HTTPFileDocument) {
        guard let url = dataFileURL(request, in: file) else { return }
        NSWorkspace.shared.open(url)
    }

    func revealDataFile(_ request: HTTPRequestDefinition, in file: HTTPFileDocument) {
        guard let url = dataFileURL(request, in: file) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Selects the response of a row in the response panel (when it is part of the shown run).
    func showRowResult(_ result: ExchangeResult, rows: [Int: ExchangeResult]) {
        if results.contains(where: { $0.id == result.id }) {
            selectedResultID = result.id
        } else {
            let list = rows.keys.sorted().compactMap { rows[$0] }
            showResults(list, select: result.id, title: "\(result.method) \(result.requestName)")
        }
    }
}
