import SwiftUI
import Foundation
import TeapotCore
import UniformTypeIdentifiers

/// The request pane: `.request` is the Raw view (the `.http` editor); the others are the tabs of
/// the Tabs view (M13), named like `RequestTabs.Tab`.
enum EditorTab: String, CaseIterable, Identifiable {
    case request = "Request"
    case params = "Params", headers = "Headers", body = "Body", auth = "Auth", cookies = "Cookies"
    case jwt = "JWT", scripts = "Scripts", data = "Data", tests = "Tests"
    var id: String { rawValue }

    var isRaw: Bool { self == .request }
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
                                 environment: environmentVariables(for: selectedEnvironment, file: file.url), settings: settings,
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
        // Numbers documents can be picked so the Data tab can explain how to export them.
        let numbers = UTType(filenameExtension: "numbers").map { [$0] } ?? []
        pickFile(types: [.commaSeparatedText, .tabSeparatedText, .plainText] + numbers, directory: file.url.deletingLastPathComponent(),
                 message: "Choose a CSV file: the header row names the variables, every row is one iteration.", prompt: "Bind") { [weak self] picked in
            // A Numbers document is bound too: the Data tab then explains the CSV export.
            self?.bindDataFile(picked, to: request, in: file)
        }
    }

    func bindDataFile(_ picked: URL, to request: HTTPRequestDefinition, in file: HTTPFileDocument) {
        let directory = file.url.deletingLastPathComponent()
        var url = picked
        if let folderURL, !FolderPath.contains(picked, in: folderURL) {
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

    /// Adds or removes `# @pre-request-per-row` (Teapot): the pre-request scripts run before every row.
    func setPreRequestPerRow(_ on: Bool, for request: HTTPRequestDefinition, in file: HTTPFileDocument) {
        file.text = DataDirective.settingTag(DataDirective.perRowTag, to: on ? "" : nil, for: request, in: file.text)
        file.saveNow()
        dataRevision += 1
    }

    /// `orders.csv` next to a bound `orders.numbers` (the export the Data tab asks for), if it exists.
    func exportedCSV(for request: HTTPRequestDefinition, in file: HTTPFileDocument) -> URL? {
        guard let url = dataFileURL(request, in: file), DataBinding.isNumbersDocument(url) else { return nil }
        let csv = url.deletingLastPathComponent().appendingPathComponent(DataBinding.csvExportName(for: url))
        return FileManager.default.fileExists(atPath: csv.path) ? csv : nil
    }

    func openDataFile(_ request: HTTPRequestDefinition, in file: HTTPFileDocument) {
        guard let url = dataFileURL(request, in: file) else { return }
        Platform.open(url)
    }

    func revealDataFile(_ request: HTTPRequestDefinition, in file: HTTPFileDocument) {
        guard let url = dataFileURL(request, in: file) else { return }
        Platform.reveal([url])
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

// MARK: Tests tab

extension Workspace {
    /// Adds a check to the request's response handler (or a new `> {% %}` after it), as a patch.
    func addTest(_ snippet: String, to request: HTTPRequestDefinition, in file: HTTPFileDocument) {
        file.text = TestAuthoring.insert(snippet, into: request, fileText: file.text)
        file.saveNow()
    }

    /// The tests a request declares: inline handlers, then `> ./handler.js` files next to it.
    func declaredTests(of request: HTTPRequestDefinition, in file: HTTPFileDocument) -> [TestAuthoring.DeclaredTest] {
        var tests = TestAuthoring.declaredTests(of: request)
        for script in request.responseHandlers {
            guard case .file(let path) = script.source else { continue }
            let url = file.url.deletingLastPathComponent().appendingPathComponent(path)
            guard let code = try? String(contentsOf: url, encoding: .utf8) else { continue }
            tests += TestAuthoring.testNames(in: code).map { TestAuthoring.DeclaredTest(name: $0.name, line: nil, isPrefix: $0.isPrefix) }
        }
        return tests
    }

    /// The `.http` request a result came from (right-click "Add test" on a response).
    func source(of result: ExchangeResult) -> (file: HTTPFileDocument, request: HTTPRequestDefinition)? {
        for (key, run) in lastRuns where run.id == result.id {
            if let file = files.first(where: { $0.url == key.url }), let request = file.parsed.requests[safeIndex: key.index] {
                return (file, request)
            }
        }
        guard let file = selectedFile, let request = file.parsed.requests[safeIndex: result.requestIndex],
              results.contains(where: { $0.id == result.id }) else { return nil }
        return (file, request)
    }
}
