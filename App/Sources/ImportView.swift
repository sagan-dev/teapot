import Observation
import SwiftUI
import TeapotCore
import UniformTypeIdentifiers

/// File ▸ Import…: a Postman collection / environment, a cURL command or a recorded browser
/// flow (HAR, several cURL commands), previewed before anything is written into the opened folder.
@Observable
@MainActor
final class ImportModel: Identifiable {
    enum Source: String, CaseIterable, Identifiable {
        case postman = "Postman", curl = "cURL", har = "HAR"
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
    /// A recorded flow (HAR file, or several cURL commands) and its scenario.
    var recording: RecordingImport?
    var recordingBuild: ScenarioBuildResult?
    /// Secrets of a recording go to the Keychain instead of the private env file.
    var secretsToKeychain = true

    init(workspace: Workspace) {
        self.workspace = workspace
    }

    func chooseFile() {
        if source == .har {
            let types = [UTType(filenameExtension: "har"), .json, .plainText].compactMap { $0 }
            workspace?.pickFile(types: types, message: "Choose a HAR recording (DevTools ▸ Network ▸ Save all as HAR) or a text file with cURL commands") { [weak self] url in
                guard let data = try? Data(contentsOf: url) else { return }
                self?.load(data: data, name: url.lastPathComponent)
            }
            return
        }
        workspace?.pickFile(types: [.json], message: "Choose a Postman collection (v2.0 / v2.1) or environment export") { [weak self] url in
            guard let data = try? Data(contentsOf: url) else { return }
            self?.load(data: data, name: url.lastPathComponent)
        }
    }

    func load(data: Data, name: String) {
        self.data = data
        sourceName = name
        if HARParser.looksLikeHAR(data) || (PostmanImporter.detect(data) == nil && String(data: data, encoding: .utf8).map(CurlImporter.looksLikeCurl) == true) {
            source = .har
            do {
                recording = try RecordingImport.load(data: data, name: name)
                refreshRecording()
            } catch {
                recording = nil
                self.error = String(describing: error)
            }
            return
        }
        source = .postman
        refresh()
    }

    /// Re-filters, re-correlates and rebuilds the scenario preview.
    func refreshRecording() {
        guard var recording, let workspace else { recordingBuild = nil; return }
        let store = workspace.envStore
        recording.refresh(publicEnvironment: store.publicDocument, privateEnvironment: store.privateDocument)
        self.recording = recording
        recordingBuild = recording.build(publicEnvironment: store.publicDocument, privateEnvironment: store.privateDocument)
        if let selected = selectedPreview, previewNames.contains(selected) { return }
        selectedPreview = recordingBuild?.importResult.files.first?.path
    }

    /// Changes the recording (filter, options, accepted correlations) and refreshes.
    func updateRecording(_ change: (inout RecordingImport) -> Void) {
        guard var r = recording else { return }
        change(&r)
        recording = r
        refreshRecording()
    }

    var isRecording: Bool { (source == .har || source == .curl) && recording != nil }

    func refresh() {
        error = nil
        result = nil
        curlResult = nil
        guard let workspace else { return }
        switch source {
        case .postman:
            guard let data, PostmanImporter.detect(data) != nil || !HARParser.looksLikeHAR(data) else { return }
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
            // "Copy all as cURL": several commands become a recorded flow.
            if MultiCurlParser.isMultiple(text) {
                let previous = recording
                var r = RecordingImport.load(curlText: text, name: "cURL commands")
                if let previous, previous.kind == .curl { r.options = previous.options }
                recording = r
                refreshRecording()
                return
            }
            recording = nil
            recordingBuild = nil
            do {
                curlResult = try CurlImporter.parse(text)
            } catch {
                self.error = String(describing: error)
            }
        case .har:
            if recording?.kind == .curl { recording = nil; recordingBuild = nil }
            refreshRecording()
        }
    }

    var previewNames: [String] {
        guard let result = isRecording ? recordingBuild?.importResult : (source == .postman ? result : nil) else { return [] }
        return result.files.map(\.path) + [result.publicEnvironment, result.privateEnvironment].compactMap { $0?.fileName }
    }

    func previewText(_ name: String?) -> String {
        if source == .curl, !isRecording { return curlResult?.httpText ?? "" }
        guard let result = isRecording ? recordingBuild?.importResult : result, let name else { return "" }
        if let f = result.files.first(where: { $0.path == name }) { return f.contents }
        for doc in [result.publicEnvironment, result.privateEnvironment].compactMap({ $0 }) where doc.fileName == name {
            return Redactor.maskJSONValues(doc.text, masked: doc.kind == .privateFile)
        }
        return ""
    }

    var canImport: Bool {
        if isRecording { return !(recording?.steps.isEmpty ?? true) }
        return source == .postman ? result != nil : (source == .curl && curlResult != nil)
    }

    func perform() {
        guard let workspace, let folder = workspace.folderURL else { return }
        let target = targetFolder.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).isEmpty
            ? folder : folder.appendingPathComponent(targetFolder.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")), isDirectory: true)
        do {
            if isRecording, let built = recordingBuild, let recording {
                try ImportResult(files: built.importResult.files).apply(to: target)
                try ImportResult(publicEnvironment: built.importResult.publicEnvironment,
                                 privateEnvironment: built.importResult.privateEnvironment).apply(to: folder)
                workspace.reload()
                if secretsToKeychain {
                    for v in built.variables where v.isSecret {
                        workspace.moveToKeychain(v.name, env: recording.options.environment, synchronizable: false)
                    }
                }
                let fileURL = target.appendingPathComponent(built.importResult.files[0].path)
                if workspace.envStore.environmentNames.contains(recording.options.environment) {
                    workspace.selectedEnvironment = recording.options.environment
                }
                workspace.selectedFileURL = fileURL
                workspace.sidebarSelection = .file(fileURL)
                workspace.importModel = nil
                return
            }
            switch source {
            case .har:
                return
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
            SplitHStack {
                options
                    .frame(minWidth: model.isRecording ? 400 : 300, idealWidth: model.isRecording ? 470 : 330,
                           maxWidth: model.isRecording ? 560 : 380)
                preview
                    .frame(minWidth: Platform.macMin(420))
            }
            Divider()
            footer
        }
        .onMac { $0.frame(minWidth: 940, idealWidth: model.isRecording ? 1240 : 1040, minHeight: 600, idealHeight: model.isRecording ? 780 : 680) }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Import").font(.title2.weight(.semibold))
                Text(model.source == .har
                     ? "A recorded browser flow (HAR or several cURL commands) → a re-runnable .http scenario"
                     : "Postman collections (v2.0 / v2.1) and environments, or a cURL command — written as JetBrains .http files")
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
                    Text("bash/zsh and Windows cmd quoting; -X -H -d --data-* --json -F -u -b -A -e -G -I -k -m --url …  Several commands (DevTools ▸ Copy all as cURL) become a recorded scenario.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !model.isRecording {
                    Section("Target") {
                        TextField("Folder", text: $model.targetFolder, prompt: Text("(the opened folder)"))
                        TextField("File", text: $model.curlFileName)
                    }
                }
            case .har:
                Section("Recording") {
                    HStack {
                        Text(model.recording?.sourceName ?? "No file chosen")
                            .foregroundStyle(model.recording == nil ? .secondary : .primary)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Choose…") { model.chooseFile() }
                    }
                    Text("Chrome / Edge / Firefox / Safari: DevTools ▸ Network ▸ Save all as HAR. Or drop the .har file on the sidebar.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if model.isRecording, let recording = model.recording {
                RecordingOptions(model: model, recording: recording)
            }
            if let report = model.result?.report, model.source == .postman {
                Section("Report") {
                    Text(report.summary).font(.callout)
                    if report.todoLines > 0 {
                        Label("\(report.todoLines) script line\(report.todoLines == 1 ? "" : "s") marked // TODO(postman):",
                              systemImage: "exclamationmark.bubble")
                            .foregroundStyle(.orange)
                    }
                    warnings(report.warnings)
                }
            }
            if let warnings = model.curlResult?.warnings, !warnings.isEmpty, model.source == .curl, !model.isRecording {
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

    @ViewBuilder
    private func warnings(_ list: [ImportReport.Warning]) -> some View {
        ForEach(Array(list.prefix(60).enumerated()), id: \.offset) { _, w in
            VStack(alignment: .leading, spacing: 1) {
                if let r = w.request { Text(r).font(.caption.weight(.semibold)) }
                Text(w.message).font(.caption).foregroundStyle(.secondary)
            }
        }
        if list.count > 60 {
            Text("… and \(list.count - 60) more").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !model.previewNames.isEmpty {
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
                                       description: Text(placeholder))
            } else {
                CodeEditor(text: .constant(text), mode: (model.selectedPreview ?? "").hasSuffix(".json") ? .json : .http, isEditable: false,
                           showsGutter: false)
            }
        }
    }

    private var placeholder: String {
        switch model.source {
        case .postman: "Choose a Postman file."
        case .curl: "Paste a cURL command."
        case .har: "Choose a HAR recording."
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
            if model.isRecording, let summary = model.recordingBuild?.summary {
                Text("·").foregroundStyle(.secondary)
                Text(summary).font(.callout).foregroundStyle(.secondary)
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

/// Filter, hosts, scenario options and the correlation review of a recording.
private struct RecordingOptions: View {
    @Bindable var model: ImportModel
    let recording: RecordingImport

    private func binding<T>(_ keyPath: WritableKeyPath<RecordingImport, T>) -> Binding<T> {
        Binding(get: { (model.recording ?? recording)[keyPath: keyPath] },
                set: { value in model.updateRecording { $0[keyPath: keyPath] = value } })
    }

    var body: some View {
        let droppedCounts = Dictionary(grouping: recording.dropped, by: \.reason).mapValues(\.count)
        Section {
            if recording.analysis.correlations.isEmpty {
                Text(recording.kind == .curl ? "cURL commands have no responses: nothing to correlate." : "No values to correlate.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(recording.analysis.correlations) { c in
                Toggle(isOn: Binding(get: { recording.isAccepted(c) },
                                     set: { on in model.updateRecording { $0.setAccepted(c.id, on) } })) {
                    CorrelationRow(correlation: c, steps: recording.steps)
                }
            }
        } header: {
            Text("Correlations")
        } footer: {
            Text("Values a response created and a later request sent: read with client.global.set and sent as {{name}}. Turn one off to keep the recorded value.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if !recording.analysis.constants.isEmpty {
            Section("Environment variables") {
                ForEach(recording.analysis.constants) { k in
                    HStack(alignment: .firstTextBaseline) {
                        Image(systemName: k.isSecret ? "lock.fill" : "curlybraces")
                            .foregroundStyle(k.isSecret ? .orange : .secondary)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text("{{\(k.name)}}").font(.system(.callout, design: .monospaced).weight(.medium))
                                Text(k.maskedValue).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                            Text(k.reason + (k.isSecret ? " → private env" + (model.secretsToKeychain ? " / Keychain" : "") : " → env \"\(recording.options.environment)\""))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        Section {
            Toggle(isOn: binding(\.filter.dropStaticAssets)) {
                countLabel("Drop static assets", "images, fonts, CSS, JS, media", droppedCounts[.staticAsset])
            }
            Toggle(isOn: binding(\.filter.dropTrackers)) {
                countLabel("Drop analytics and tracking", "Google Analytics, Tag Manager, Segment, Sentry, …", droppedCounts[.tracker])
            }
            Toggle(isOn: binding(\.filter.dropBrowserInternals)) {
                let n = [RecordingFilter.Reason.preflight, .nonHTTP, .webSocket, .serviceWorker, .cached, .failed].compactMap { droppedCounts[$0] }.reduce(0, +)
                countLabel("Drop browser internals", "CORS preflights, data: / blob: / extension URLs, WebSockets, service worker, cache", n)
            }
        } header: {
            Text("\(recording.all.count) entries → \(recording.steps.count) requests")
        }
        if !recording.hostSummaries.isEmpty {
            Section("Hosts") {
                ForEach(recording.hostSummaries) { host in
                    Toggle(isOn: Binding(get: { recording.filter.hosts?.contains(host.host) ?? true },
                                         set: { on in model.updateRecording { r in
                                             var set = r.filter.hosts ?? Set(r.hostSummaries.map(\.host))
                                             if on { set.insert(host.host) } else { set.remove(host.host) }
                                             r.filter.hosts = set
                                         } })) {
                        HStack {
                            Text(host.host).font(.system(.body, design: .monospaced)).lineLimit(1)
                            if host.looksLikeAPI { Badge(text: "API", color: .teal) }
                            Spacer()
                            Text("\(host.count)").foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
            }
        }
        Section("Scenario") {
            TextField("File", text: binding(\.options.fileName), prompt: Text("recorded-flow"))
            TextField("Environment", text: binding(\.options.environment), prompt: Text("recorded"))
            Picker("Goal", selection: binding(\.options.goal)) {
                Text("None").tag(ScenarioOptions.Goal.none)
                Text("Last request").tag(ScenarioOptions.Goal.lastStep)
                ForEach(Array(recording.steps.enumerated()), id: \.offset) { i, e in
                    Text("\(i + 1). \(e.method) \(URLComponents(string: e.url)?.path ?? e.url)").tag(ScenarioOptions.Goal.step(i))
                }
            }
            Toggle("Status test per step (recorded status class)", isOn: binding(\.options.addStatusTests))
            Toggle("Stop at the first failing step", isOn: binding(\.options.stopOnFailure))
            Toggle("Fresh cookie jar per run", isOn: binding(\.options.freshCookieJar))
            Toggle("Keep User-Agent", isOn: binding(\.options.keepUserAgent))
            Toggle("Save responses as <> examples", isOn: binding(\.options.saveResponseExamples))
            Toggle("Secrets to the Keychain", isOn: $model.secretsToKeychain)
        }
        if let report = model.recordingBuild?.report, !report.warnings.isEmpty {
            Section("Notes") {
                ForEach(Array(report.warnings.prefix(30).enumerated()), id: \.offset) { _, w in
                    VStack(alignment: .leading, spacing: 1) {
                        if let r = w.request { Text(r).font(.caption.weight(.semibold)) }
                        Text(w.message).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func countLabel(_ title: String, _ detail: String, _ count: Int?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack {
                Text(title)
                if let count, count > 0 { Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
            }
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// `{{cartId}}  ca…91 (14)` · source → uses.
private struct CorrelationRow: View {
    let correlation: Correlation
    let steps: [RecordedExchange]

    var body: some View {
        let c = correlation
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text("{{\(c.name)}}").font(.system(.callout, design: .monospaced).weight(.medium))
                Badge(text: c.kind.rawValue, color: c.kind == .timestamp ? .orange : .indigo)
                Text(c.maskedValue).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
            }
            Text("\(c.producerStep + 1). \(step(c.producerStep)) · \(c.source.label)")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Text("→ " + uses).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
    }

    private func step(_ i: Int) -> String {
        guard steps.indices.contains(i) else { return "" }
        let e = steps[i]
        return "\(e.method) \(URLComponents(string: e.url)?.path ?? e.url)"
    }

    private var uses: String {
        // "5, 6, 7 · Authorization Bearer; 8 · form field cart_id"
        var order: [String] = []
        var steps: [String: [Int]] = [:]
        for use in correlation.uses {
            let label = use.location.label
            if steps[label] == nil { order.append(label) }
            steps[label, default: []].append(use.step + 1)
        }
        return order.map { label in (steps[label] ?? []).map(String.init).joined(separator: ", ") + " · " + label }
            .joined(separator: "; ")
    }
}

private struct Badge: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .padding(.horizontal, 5).padding(.vertical, 1.5)
            .background(color.opacity(0.16), in: .capsule)
            .foregroundStyle(color)
    }
}
