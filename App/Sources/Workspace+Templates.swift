import SwiftUI
import TeapotCore
import UniformTypeIdentifiers

/// Templates (they replace Open Samples): runnable examples shipped with the app. They are
/// read-only: the folder the app runs them from is a private copy, refreshed from the app bundle
/// whenever it opens, and "Use Template…" / "Copy to Folder…" put a copy where it can be edited.
extension Workspace {
    static let showTemplatesKey = "TeapotShowTemplates"
    static let samplesMigrationKey = "TeapotSamplesMigrated"

    static var bundledTemplates: URL? { Bundle.main.url(forResource: "samples", withExtension: nil) }
    static var templatesFolder: URL { URL.applicationSupportDirectory.appendingPathComponent("Templates", isDirectory: true) }
    /// The editable copy Open Samples made before Templates.
    static var legacySamplesFolder: URL { URL.applicationSupportDirectory.appendingPathComponent("Samples", isDirectory: true) }

    var isTemplates: Bool {
        folderURL?.standardizedFileURL.path == Self.templatesFolder.standardizedFileURL.path
    }

    /// The templates, listed from the app bundle (no copy needed to show them).
    var templates: [TemplateInfo] {
        if let cached = templateCatalog { return cached }
        let list = Self.bundledTemplates.map(TemplateCatalog.scan) ?? []
        templateCatalog = list
        return list
    }

    /// Opens the templates (read-only; the private copy is refreshed first), optionally with one
    /// template selected.
    func openTemplates(select relativePath: String? = nil) {
        guard let bundled = Self.bundledTemplates else { return }
        let fm = FileManager.default
        let target = Self.templatesFolder
        try? fm.removeItem(at: target)
        try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try fm.copyItem(at: bundled, to: target)
        } catch {
            runError = "Could not prepare the templates: \(error.localizedDescription)"
            return
        }
        open(folder: target, saveBookmark: true)
        prepareSampleMockEnvironment()
        if let relativePath, let file = files.first(where: { $0.relativePath == relativePath }) {
            expandedFiles.insert(file.url)
            select(.file(file.url))
        }
    }

    func showTemplatePreview(_ info: TemplateInfo) {
        guard let bundled = Self.bundledTemplates,
              let text = try? String(contentsOf: bundled.appendingPathComponent(info.relativePath), encoding: .utf8) else { return }
        startSheet = .template(TemplatePreviewModel(info: info, text: text))
    }

    /// The folder Use Template copies into: the opened folder (not the templates themselves).
    var templateDestination: URL? { isTemplates ? nil : folderURL }

    /// Use Template… (into the opened folder) or Copy to Folder… (a picked one): the request file,
    /// the files it references, and the environments it needs (public file only, nothing secret).
    func useTemplate(_ info: TemplateInfo, into folder: URL? = nil) {
        if let folder = folder ?? templateDestination {
            install(info, into: folder)
            return
        }
        pickFile(types: [.folder], message: "Choose a folder for \(info.fileName)", prompt: "Copy Here") { [weak self] url in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            self?.install(info, into: url)
        }
    }

    func copyTemplateToFolder(_ info: TemplateInfo) {
        pickFile(types: [.folder], message: "Choose a folder for \(info.fileName)", prompt: "Copy Here") { [weak self] url in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            self?.install(info, into: url)
        }
    }

    private func install(_ info: TemplateInfo, into folder: URL) {
        guard let bundled = Self.bundledTemplates,
              let text = try? String(contentsOf: bundled.appendingPathComponent(info.relativePath), encoding: .utf8) else { return }
        let fm = FileManager.default
        let plan = TemplateInstaller.plan(template: info.relativePath, text: text, sameContents: { source, destination in
            let dest = folder.appendingPathComponent(destination)
            guard fm.fileExists(atPath: dest.path) else { return nil }
            return fm.contentsEqual(atPath: bundled.appendingPathComponent(source).path, andPath: dest.path)
        }, exists: { fm.fileExists(atPath: folder.appendingPathComponent($0).path) })

        var created: [URL] = []
        do {
            for copy in plan.copies {
                let source = bundled.appendingPathComponent(copy.source)
                guard fm.fileExists(atPath: source.path) else { continue }
                let dest = folder.appendingPathComponent(copy.destination)
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: source, to: dest)
                created.append(dest)
            }
        } catch {
            for url in created { try? fm.removeItem(at: url) }
            runError = "Could not copy \(info.fileName): \(error.localizedDescription)"
            return
        }

        // Environments the template uses, merged into the folder's public env file.
        let envURL = folder.appendingPathComponent("http-client.env.json")
        let oldEnv = try? String(contentsOf: envURL, encoding: .utf8)
        var addedEnvs: [String] = []
        if let templateEnv = try? String(contentsOf: bundled.appendingPathComponent("http-client.env.json"), encoding: .utf8),
           let template = try? EnvironmentDocument(kind: .publicFile, text: templateEnv) {
            let target = oldEnv.flatMap { try? EnvironmentDocument(kind: .publicFile, text: $0) }
            if oldEnv == nil || target != nil {
                let (merged, added) = TemplateInstaller.mergeEnvironments(template, into: target)
                if !added.isEmpty {
                    do {
                        try merged.text.write(to: envURL, atomically: true, encoding: .utf8)
                        addedEnvs = added
                    } catch {
                        runError = "Copied \(plan.requestFile); the environments could not be added: \(error.localizedDescription)"
                    }
                }
            }
        }

        let isOpenFolder = folderURL?.standardizedFileURL.path == folder.standardizedFileURL.path
        if isOpenFolder {
            reload()
            if let file = files.first(where: { $0.relativePath == plan.requestFile }) {
                expandedFiles.insert(file.url)
                select(.file(file.url))
            }
        }
        var message = isOpenFolder ? "Added \(plan.requestFile)" : "Copied \(plan.requestFile) to \(folder.lastPathComponent)"
        if !addedEnvs.isEmpty { message += " and \(addedEnvs.count == 1 ? "1 environment entry" : "\(addedEnvs.count) environment entries")" }
        if !plan.keptExisting.isEmpty { message += "; kept your \(plan.keptExisting.joined(separator: ", "))" }
        showUndo(message) { [weak self] in
            for url in created { try? fm.removeItem(at: url) }
            if !addedEnvs.isEmpty {
                if let oldEnv { try? oldEnv.write(to: envURL, atomically: true, encoding: .utf8) } else { try? fm.removeItem(at: envURL) }
            }
            if isOpenFolder { self?.reload() }
        }
    }

    // MARK: Samples of 1.0

    /// Edited files of the Samples copy 1.0 made (once per install; an unedited copy is removed).
    func checkSamplesMigration() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.samplesMigrationKey), let bundled = Self.bundledTemplates else { return }
        #if DEBUG
        // Screenshot / regression runs share the container with an installed app: never touch it.
        if defaults.string(forKey: "TeapotRegression") != nil { return }
        #endif
        let legacy = Self.legacySamplesFolder
        guard FileManager.default.fileExists(atPath: legacy.path) else {
            defaults.set(true, forKey: Self.samplesMigrationKey)
            return
        }
        let edited = SamplesMigration.editedFiles(copy: legacy, bundled: bundled)
        if edited.isEmpty {
            if folderURL?.standardizedFileURL.path == legacy.standardizedFileURL.path { openTemplates() }
            try? FileManager.default.removeItem(at: legacy)
            defaults.set(true, forKey: Self.samplesMigrationKey)
        } else {
            editedSamples = edited
        }
    }

    /// "Save your edited samples to a folder…": the whole old copy goes there as "Samples" and opens.
    func saveEditedSamples() {
        pickFile(types: [.folder], message: "Choose where to keep your edited samples", prompt: "Save Here") { [weak self] url in
            guard let self else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let fm = FileManager.default
            let name = TemplateInstaller.uniqueName("Samples", exists: { fm.fileExists(atPath: url.appendingPathComponent($0).path) })
            let dest = url.appendingPathComponent(name, isDirectory: true)
            do {
                try fm.copyItem(at: Self.legacySamplesFolder, to: dest)
            } catch {
                self.runError = "Could not save the samples: \(error.localizedDescription)"
                return
            }
            try? fm.removeItem(at: Self.legacySamplesFolder)
            UserDefaults.standard.set(true, forKey: Self.samplesMigrationKey)
            self.editedSamples = []
            #if os(macOS)
            self.open(folder: dest, saveBookmark: true)
            #endif
        }
    }

    func dismissSamplesMigration() {
        UserDefaults.standard.set(true, forKey: Self.samplesMigrationKey)
        editedSamples = []
    }
}

/// A template shown before it is used.
@Observable
@MainActor
final class TemplatePreviewModel {
    let info: TemplateInfo
    let text: String
    init(info: TemplateInfo, text: String) {
        self.info = info
        self.text = text
    }
}

struct TemplatePreviewSheet: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    let model: TemplatePreviewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.info.relativePath).font(.headline.monospaced())
                if let s = model.info.summary { Text(s).font(.callout).foregroundStyle(.secondary) }
                Text("\(model.info.requestCount) request\(model.info.requestCount == 1 ? "" : "s") · \(model.info.methods.joined(separator: ", "))")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            .padding(16)
            Divider()
            CodeEditor(text: .constant(model.text), mode: .http, isEditable: false)
                .frame(minHeight: 280)
            Divider()
            HStack {
                Button("Run in Templates") { dismiss(); workspace.openTemplates(select: model.info.relativePath) }
                Button("Copy to Folder…") { dismiss(); workspace.copyTemplateToFolder(model.info) }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(workspace.templateDestination == nil ? "Use Template…" : "Use in This Folder") {
                    dismiss()
                    workspace.useTemplate(model.info)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(12)
        }
        .onMac { $0.frame(width: 640, height: 540) }
        .navigationTitle("Template")
    }
}

/// "You edited the samples. Save your edited samples to a folder…" (once, after the update).
struct SamplesMigrationBanner: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        if !workspace.editedSamples.isEmpty {
            HStack(spacing: 10) {
                Image(systemName: "tray.and.arrow.down.fill").foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Samples are now read-only Templates").font(.callout.weight(.semibold))
                    Text("You changed \(workspace.editedSamples.count) sample file\(workspace.editedSamples.count == 1 ? "" : "s"). Keep them in a folder of yours.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Save Edited Samples…") { workspace.saveEditedSamples() }
                    .buttonStyle(.glassProminent)
                Button("Not Now") { workspace.dismissSamplesMigration() }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: .rect(cornerRadius: 14))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
            .frame(maxWidth: 640)
            .padding(.bottom, 70)
        }
    }
}

/// Sidebar: the Templates section (read-only rows; a click shows the template).
struct TemplatesSection: View {
    @Environment(Workspace.self) private var workspace
    /// View ▸ Show Templates / Settings; the section's × hides it.
    @AppStorage(Workspace.showTemplatesKey) private var showsTemplates = true

    var body: some View {
        if showsTemplates, !workspace.isTemplates, !workspace.templates.isEmpty {
            Section(isExpanded: workspace.isSectionExpanded("templates")) {
                ForEach(workspace.templates) { info in
                    Button {
                        workspace.showTemplatePreview(info)
                    } label: {
                        HStack {
                            Image(systemName: "doc.text").foregroundStyle(.secondary)
                            Text(info.relativePath).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text("\(info.requestCount)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(info.summary ?? info.title)
                    .contextMenu {
                        Button("Show Template") { workspace.showTemplatePreview(info) }
                        Button(workspace.templateDestination == nil ? "Use Template…" : "Use in This Folder") { workspace.useTemplate(info) }
                        Button("Copy to Folder…") { workspace.copyTemplateToFolder(info) }
                        Button("Run in Templates") { workspace.openTemplates(select: info.relativePath) }
                        Divider()
                        Button("Hide Templates") { showsTemplates = false }
                    }
                }
            } header: {
                HStack {
                    Text("Templates")
                    Spacer()
                    Button {
                        showsTemplates = false
                    } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .help("Hide Templates (View ▸ Show Templates brings them back)")
                        .accessibilityLabel("Hide Templates")
                }
            }
        }
    }
}

/// Above the editor while the templates are open.
struct TemplatesReadOnlyBar: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        if workspace.isTemplates {
            HStack(spacing: 8) {
                Image(systemName: "lock.fill").foregroundStyle(.secondary)
                Text("Templates are read-only. Run them here, or copy one into a folder of yours.")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                if let file = workspace.selectedFile, let info = workspace.templates.first(where: { $0.relativePath == file.relativePath }) {
                    Button("Copy to Folder…") { workspace.copyTemplateToFolder(info) }
                        .controlSize(.small)
                }
                Button("Open Folder…") { workspace.chooseFolder() }
                    .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)
        }
    }
}

/// View ▸ Show Templates.
struct TemplatesCommands: Commands {
    @AppStorage(Workspace.showTemplatesKey) private var showTemplates = true

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Toggle("Show Templates", isOn: $showTemplates)
        }
    }
}
