import AppKit
import Observation
import SwiftUI
import TeapotCore
import UniformTypeIdentifiers

/// File ▸ Import…: a Postman collection / environment or a cURL command, previewed before
/// anything is written into the opened folder.
@Observable
@MainActor
final class ImportModel: Identifiable {
    enum Source: String, CaseIterable, Identifiable {
        case postman = "Postman", curl = "cURL"
        var id: String { rawValue }
    }

    let id = UUID()
    @ObservationIgnored private weak var workspace: Workspace?
    var source: Source = .postman
    var data: Data?
    var sourceName = ""
    var curlText = ""
    var layout: PostmanImporter.Layout = .filePerFolder
    /// Sub-folder of the opened folder for the `.http` files ("" = the folder itself).
    var targetFolder = ""
    /// cURL: the file the request is appended to.
    var curlFileName = "Imported.http"
    var result: ImportResult?
    var curlResult: CurlImporter.Result?
    var error: String?
    var selectedPreview: String?
    var finished: String?

    init(workspace: Workspace) {
        self.workspace = workspace
    }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = "Choose a Postman collection (v2.0 / v2.1) or environment export"
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
        load(data: data, name: url.lastPathComponent)
    }

    func load(data: Data, name: String) {
        source = .postman
        self.data = data
        sourceName = name
        refresh()
    }

    func refresh() {
        error = nil
        result = nil
        curlResult = nil
        guard let workspace else { return }
        switch source {
        case .postman:
            guard let data else { return }
            do {
                let store = workspace.envStore
                if PostmanImporter.detect(data) == .collection {
                    result = try PostmanImporter.importCollection(data, layout: layout, publicEnvironment: store.publicDocument,
                                                                  privateEnvironment: store.privateDocument)
                } else {
                    result = try PostmanImporter.importEnvironment(data, publicEnvironment: store.publicDocument,
                                                                   privateEnvironment: store.privateDocument)
                }
                selectedPreview = result?.files.first?.path ?? result?.publicEnvironment?.fileName
            } catch {
                self.error = String(describing: error)
            }
        case .curl:
            let text = curlText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            do {
                curlResult = try CurlImporter.parse(text)
            } catch {
                self.error = String(describing: error)
            }
        }
    }

    var previewNames: [String] {
        guard let result else { return [] }
        return result.files.map(\.path) + [result.publicEnvironment, result.privateEnvironment].compactMap { $0?.fileName }
    }

    func previewText(_ name: String?) -> String {
        if source == .curl { return curlResult?.httpText ?? "" }
        guard let result, let name else { return "" }
        if let f = result.files.first(where: { $0.path == name }) { return f.contents }
        for doc in [result.publicEnvironment, result.privateEnvironment].compactMap({ $0 }) where doc.fileName == name {
            return Redactor.maskJSONValues(doc.text, masked: doc.kind == .privateFile)
        }
        return ""
    }

    var canImport: Bool { source == .postman ? result != nil : curlResult != nil }

    func perform() {
        guard let workspace, let folder = workspace.folderURL else { return }
        let target = targetFolder.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).isEmpty
            ? folder : folder.appendingPathComponent(targetFolder.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")), isDirectory: true)
        do {
            switch source {
            case .postman:
                guard let result else { return }
                // `.http` files into the target folder, env files next to the others in the root.
                try ImportResult(files: result.files).apply(to: target)
                try ImportResult(publicEnvironment: result.publicEnvironment, privateEnvironment: result.privateEnvironment).apply(to: folder)
                finished = "Imported \(result.report.summary)."
            case .curl:
                guard let curlResult else { return }
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                let name = curlFileName.hasSuffix(".http") ? curlFileName : curlFileName + ".http"
                let url = target.appendingPathComponent(name)
                var text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                if !text.isEmpty, !text.hasSuffix("\n\n") { text += text.hasSuffix("\n") ? "\n" : "\n\n" }
                text += curlResult.httpText + "\n"
                try text.write(to: url, atomically: true, encoding: .utf8)
                finished = "Added the request to \(name)."
            }
            workspace.reload()
            if let first = workspace.files.first(where: { $0.url.path.hasPrefix(target.path) && $0.url.lastPathComponent != "" }) {
                workspace.selectedFileURL = first.url
            }
            workspace.importModel = nil
        } catch {
            self.error = String(describing: error)
        }
    }
}

extension Redactor {
    /// Env file preview: values of the private file are masked.
    static func maskJSONValues(_ text: String, masked: Bool) -> String {
        guard masked else { return text }
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            guard let colon = line.firstIndex(of: ":"), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).hasPrefix("\"") else {
                return String(line)
            }
            let comma = line.hasSuffix(",") ? "," : ""
            return String(line[...colon]) + " \"\(Redactor.mask)\"" + comma
        }.joined(separator: "\n")
    }
}

struct ImportView: View {
    @Environment(Workspace.self) private var workspace
    @Bindable var model: ImportModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            HSplitView {
                options
                    .frame(minWidth: 300, idealWidth: 330, maxWidth: 380)
                preview
                    .frame(minWidth: 420)
            }
            Divider()
            footer
        }
        .frame(minWidth: 940, idealWidth: 1040, minHeight: 600, idealHeight: 680)
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Import").font(.title2.weight(.semibold))
                Text("Postman collections (v2.0 / v2.1) and environments, or a cURL command — written as JetBrains .http files")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("Source", selection: $model.source) {
                ForEach(ImportModel.Source.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .onChange(of: model.source) { model.refresh() }
        }
        .padding(16)
    }

    @ViewBuilder
    private var options: some View {
        Form {
            switch model.source {
            case .postman:
                Section("Source") {
                    HStack {
                        Text(model.sourceName.isEmpty ? "No file chosen" : model.sourceName)
                            .foregroundStyle(model.sourceName.isEmpty ? .secondary : .primary)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Choose…") { model.chooseFile() }
                    }
                    Text("Or drop a Postman JSON file on the sidebar.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Layout") {
                    Picker("Files", selection: $model.layout) {
                        Text("One file per top-level folder").tag(PostmanImporter.Layout.filePerFolder)
                        Text("Everything in one file").tag(PostmanImporter.Layout.singleFile)
                    }
                    .onChange(of: model.layout) { model.refresh() }
                    TextField("Target folder", text: $model.targetFolder, prompt: Text("(the opened folder)"))
                }
            case .curl:
                Section("Command") {
                    TextEditor(text: $model.curlText)
                        .font(.system(size: 11.5, design: .monospaced))
                        .frame(minHeight: 160)
                        .onChange(of: model.curlText) { model.refresh() }
                    Text("bash/zsh and Windows cmd quoting; -X -H -d --data-* --json -F -u -b -A -e -G -I -k -m --url …")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Target") {
                    TextField("Folder", text: $model.targetFolder, prompt: Text("(the opened folder)"))
                    TextField("File", text: $model.curlFileName)
                }
            }
            if let report = model.result?.report, model.source == .postman {
                Section("Report") {
                    Text(report.summary).font(.callout)
                    if report.todoLines > 0 {
                        Label("\(report.todoLines) script line\(report.todoLines == 1 ? "" : "s") marked // TODO(postman):",
                              systemImage: "exclamationmark.bubble")
                            .foregroundStyle(.orange)
                    }
                    ForEach(Array(report.warnings.prefix(60).enumerated()), id: \.offset) { _, w in
                        VStack(alignment: .leading, spacing: 1) {
                            if let r = w.request { Text(r).font(.caption.weight(.semibold)) }
                            Text(w.message).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if report.warnings.count > 60 {
                        Text("… and \(report.warnings.count - 60) more").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if let warnings = model.curlResult?.warnings, !warnings.isEmpty, model.source == .curl {
                Section("Notes") {
                    ForEach(warnings, id: \.self) { Text($0).font(.caption) }
                }
            }
            if let error = model.error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.source == .postman, !model.previewNames.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(model.previewNames, id: \.self) { name in
                            Button {
                                model.selectedPreview = name
                            } label: {
                                Label(name, systemImage: name.hasSuffix(".json") ? "curlybraces" : "doc.text")
                                    .font(.caption)
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(model.selectedPreview == name ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05),
                                                in: .capsule)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                }
                Divider()
            }
            let text = model.previewText(model.selectedPreview)
            if text.isEmpty {
                ContentUnavailableView("Nothing to preview", systemImage: "square.and.arrow.down",
                                       description: Text(model.source == .postman ? "Choose a Postman file." : "Paste a cURL command."))
            } else {
                CodeEditor(text: .constant(text), mode: (model.selectedPreview ?? "").hasSuffix(".json") ? .json : .http, isEditable: false,
                           showsGutter: false)
            }
        }
    }

    private var footer: some View {
        HStack {
            if let folder = workspace.folderURL {
                Label("Into \(folder.lastPathComponent)\(model.targetFolder.isEmpty ? "" : "/" + model.targetFolder)", systemImage: "folder")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Label("Open a folder first", systemImage: "folder.badge.questionmark").foregroundStyle(.orange)
            }
            Spacer()
            Button("Cancel") { workspace.importModel = nil }
                .keyboardShortcut(.cancelAction)
            Button("Import") { model.perform() }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canImport || workspace.folderURL == nil)
        }
        .padding(14)
    }
}
