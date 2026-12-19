import SwiftUI
import Foundation
import TeapotCore

/// A screen of the compact layout's navigation stack (iPhone, folded iPhone Duo, narrow Split View).
enum CompactRoute: Hashable {
    /// The requests of an `.http` file (Run All / Run File as Scenario / history).
    case file(URL)
    /// A request card: method + URL, environment, Send, response, Form, Data, `.http`.
    case request(RequestReference)
    /// An OpenAPI operation run through its form.
    case operation(String, String)
    /// Run history from `.teapot/runs/` (nil: every file).
    case history(String?)
    /// One run record of the history.
    case runRecord(String, UUID)
    /// The exchanges of the last Run All / scenario.
    case results
    /// A request pasted as a single cURL command.
    case quick
}

/// Sections of the request card.
enum CardTab: String, CaseIterable, Identifiable {
    case response = "Response", form = "Form", data = "Data", code = ".http"
    var id: String { rawValue }
}

/// A request pasted as one cURL command: run it right away, add it to a file if it is useful.
struct QuickRequest: Equatable {
    var text: String
    var warnings: [String]

    var request: HTTPRequestDefinition? { HTTPFileParser().parse(text).requests.first }
}

/// iPhone and iPhone Duo (M11): the compact layout's state and actions. Everything lives in the
/// workspace, so folding / unfolding (a size-class change, not a new scene) keeps the selected
/// request, the last response, a running scenario and the navigation stack.
extension Workspace {
    // MARK: Request cards

    /// The file and the current version of a remembered request.
    func card(_ ref: RequestReference) -> (file: HTTPFileDocument, request: HTTPRequestDefinition)? {
        guard let file = files.first(where: { $0.url == ref.fileURL }), let request = ref.resolve(in: file.parsed) else { return nil }
        return (file, request)
    }

    /// Makes a card's request the current one (Send, Copy as cURL, the Data tab and the
    /// regular layout's caret all follow it).
    func focus(_ ref: RequestReference) {
        guard let found = card(ref) else { return }
        let (file, request) = found
        let sameFile = selectedFileURL == file.url
        selectedFileURL = file.url
        sidebarSelection = .request(file.url, request.index)
        if !sameFile || !request.range.contains(line: cursorLine) {
            cursorLine = request.requestLineRange.startLine
        }
    }

    func send(_ ref: RequestReference) {
        guard let found = card(ref) else { return }
        let (file, request) = found
        focus(ref)
        run(request, in: file)
    }

    /// Writes Form edits into the request's text (minimal patches, see `RequestFormEditor`) and saves.
    @discardableResult
    func applyForm(_ edits: [RequestFormEdit], to ref: RequestReference) -> String? {
        guard let found = card(ref) else { return "The request is no longer in the file." }
        guard !isTemplates else { return "Templates are read-only. Use in This Folder or Copy to Folder to change them." }
        let (file, request) = found
        do {
            let text = try RequestFormEditor.apply(edits, toRequest: request.index, in: file.text)
            guard text != file.text else { return nil }
            let previous = file.text
            file.text = text
            file.saveNow()
            registerTextUndo(file, previous: previous)
            return nil
        } catch {
            return String(describing: error)
        }
    }

    /// Edit ▸ Undo for a change of `file`'s text made outside the editor (Form edits); Redo
    /// puts it back.
    func registerTextUndo(_ file: HTTPFileDocument, previous: String, actionName: String = "Form Edit") {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: file) { [weak self] f in
            MainActor.assumeIsolated {
                let current = f.text
                f.text = previous
                f.saveNow()
                self?.registerTextUndo(f, previous: current, actionName: actionName)
            }
        }
        undoManager.setActionName(actionName)
    }

    // MARK: Layout changes (iPhone Duo fold / unfold, Split View resizing)

    /// Regular → compact: save the files and land on the card of the request under the caret
    /// (or the open operation).
    func enterCompactLayout() {
        for f in files { f.saveNow() }
        if case .operation(let cid, let oid) = sidebarSelection {
            compactPath = [.operation(cid, oid)]
        } else if let file = selectedFile, let request = file.parsed.request(nearLine: cursorLine) {
            compactPath = [.file(file.url), .request(RequestReference(fileURL: file.url, request: request))]
        } else if let file = selectedFile {
            compactPath = [.file(file.url)]
        }
    }

    /// Compact → regular: the request on top of the stack is opened in the editor at its line.
    func enterRegularLayout() {
        for route in compactPath.reversed() {
            switch route {
            case .request(let ref):
                guard let found = card(ref) else { continue }
                let (file, request) = found
                selectedFileURL = file.url
                sidebarSelection = .request(file.url, request.index)
                if !request.range.contains(line: cursorLine) { reveal(line: request.requestLineRange.startLine) }
                return
            case .operation(let cid, let oid):
                select(.operation(cid, oid))
                return
            case .file(let url):
                selectedFileURL = url
                sidebarSelection = .file(url)
                return
            default:
                continue
            }
        }
    }

    // MARK: Run history (read-only on iPhone; schedules are Mac-only)

    /// Every run file of the folder, newest first.
    func historyRecords(file: String?) -> [ScenarioRunRecord] {
        guard let folderURL else { return [] }
        let log = RunLog(folder: folderURL)
        if let file { return schedules.records(forFile: file) }
        return log.latest(limit: 200)
    }

    /// Runs a file again as a scenario with the environment of a history entry. The run is
    /// written to `.teapot/runs/` like the Mac's scheduled runs (trigger `runAll`).
    func runNow(file relativePath: String, environment: String?) -> Bool {
        guard let file = files.first(where: { $0.relativePath == relativePath }) else {
            runError = "\(relativePath) is not in the opened folder."
            return false
        }
        if let environment, environments.names.contains(environment) { selectedEnvironment = environment }
        selectedFileURL = file.url
        sidebarSelection = .file(file.url)
        runAllInFile(asScenario: true)
        return true
    }

    // MARK: Quick request from one cURL command

    /// Reads one cURL command (several commands are a HAR-style import, which compact hides).
    func quickRequest(fromCurl text: String) -> Result<QuickRequest, QuickRequestError> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CurlImporter.looksLikeCurl(trimmed) else { return .failure(.notCurl) }
        let commands = MultiCurlParser.split(trimmed)
        guard commands.count == 1 else { return .failure(.several(commands.count)) }
        do {
            let result = try CurlImporter.parse(commands[0])
            return .success(QuickRequest(text: result.httpText, warnings: result.warnings))
        } catch {
            return .failure(.invalid(String(describing: error)))
        }
    }

    func runQuickRequest() {
        guard let quick = quickRequest else { return }
        let parsed = HTTPFileParser().parse(quick.text)
        guard let request = parsed.requests.first else {
            runError = "The pasted command has no request."
            return
        }
        startDetached(title: "\(request.method) \(request.displayName)", file: parsed, fileName: "Quick request.http",
                      baseDirectory: folderURL) { runner, context, onResult in
            await runner.run(request, context: context, onResult: onResult)
        }
    }

    /// Appends the quick request to a file (as a new `###` block) and returns its card.
    func addQuickRequest(to file: HTTPFileDocument) -> RequestReference? {
        guard let quick = quickRequest else { return nil }
        var text = file.text
        if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
        if !text.isEmpty { text += "\n" }
        text += "### Quick request\n" + quick.text
        file.text = text
        file.saveNow()
        guard let request = file.parsed.requests.last else { return nil }
        quickRequest = nil
        return RequestReference(fileURL: file.url, request: request)
    }

    // MARK: Data table (CSV rows)

    /// The bound CSV file of a request, opened for editing.
    func csvDocument(for request: HTTPRequestDefinition, in file: HTTPFileDocument) -> Result<CSVDocument, Error>? {
        guard let url = dataFileURL(request, in: file) else { return nil }
        return Result {
            let data = try Data(contentsOf: url)
            return try CSVDocument(data: data, delimiter: url.pathExtension.lowercased() == "tsv" ? "\t" : nil)
        }
    }

    func saveCSV(_ document: CSVDocument, for request: HTTPRequestDefinition, in file: HTTPFileDocument) -> String? {
        guard let url = dataFileURL(request, in: file) else { return "The request has no data file." }
        do {
            try document.data().write(to: url, options: .atomic)
            rowResults[RowKey(url: file.url, index: request.index)] = nil
            dataRevision += 1
            return nil
        } catch {
            return "Could not save \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }
}

enum QuickRequestError: Error, Equatable, CustomStringConvertible {
    case notCurl
    case several(Int)
    case invalid(String)

    var description: String {
        switch self {
        case .notCurl: "The pasteboard does not hold a cURL command."
        case .several(let n): "The pasteboard holds \(n) cURL commands. Importing several commands (a recorded flow) is on the Mac and iPad: File ▸ Import…"
        case .invalid(let message): "The cURL command could not be read: \(message)"
        }
    }
}
