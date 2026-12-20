import SwiftUI
import TeapotCore

/// "Removed … – Undo" (and ⌘Z while it shows).
struct UndoToast: Identifiable {
    let id = UUID()
    let message: String
    let undo: @MainActor () -> Void
}

extension Workspace {
    func showUndo(_ message: String, undo: @escaping @MainActor () -> Void) {
        let toast = UndoToast(message: message, undo: undo)
        undoToast = toast
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if self?.undoToast?.id == toast.id { self?.undoToast = nil }
        }
    }

    func performUndo() {
        guard let toast = undoToast else { return }
        undoToast = nil
        toast.undo()
    }

    func isSectionExpanded(_ key: String) -> Binding<Bool> {
        Binding(get: { !self.collapsedSections.contains(key) },
                set: { expanded in if expanded { self.collapsedSections.remove(key) } else { self.collapsedSections.insert(key) } })
    }

    // MARK: Requests and files

    /// Delete Request: its block leaves the file (every other byte stays); Undo puts the text back.
    func deleteRequest(_ index: Int, in file: HTTPFileDocument) {
        let before = file.text
        guard let request = file.parsed.requests[safeIndex: index] else { return }
        do {
            file.text = try RequestInserter.removing(index, from: before)
        } catch {
            runError = String(describing: error)
            return
        }
        file.saveNow()
        if case .request(let url, let i)? = sidebarSelection, url == file.url, i >= index { sidebarSelection = .file(file.url) }
        let removedText = file.text
        showUndo("Deleted “\(request.displayName)”") { [weak self, weak file] in
            guard let file, file.text == removedText else { self?.runError = "The file changed since; the request was not restored."; return }
            file.text = before
            file.saveNow()
        }
    }

    func deleteHistoryEntry(_ id: HistoryEntry.ID) {
        guard let (entry, index) = removeHistoryEntry(id) else { return }
        showUndo("Removed “\(entry.title)” from History") { [weak self] in self?.restoreHistoryEntry(entry, at: index) }
    }

    /// Move to Trash (after a confirmation); Undo writes the file back.
    func moveFileToTrash(_ file: HTTPFileDocument) {
        file.saveNow()
        let text = file.text, url = file.url
        do {
            #if os(macOS)
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            #else
            do { try FileManager.default.trashItem(at: url, resultingItemURL: nil) } catch { try FileManager.default.removeItem(at: url) }
            #endif
        } catch {
            runError = "Could not move \(file.name) to the Trash: \(error.localizedDescription)"
            return
        }
        if selectedFileURL == url { selectedFileURL = nil; sidebarSelection = nil }
        reload()
        showUndo("Moved \(file.name) to the Trash") { [weak self] in
            do { try text.write(to: url, atomically: true, encoding: .utf8) } catch { self?.runError = error.localizedDescription }
            self?.reload()
        }
    }

    /// Move Folder to Trash… (after a confirmation): the folder with its .http files and specs, and the
    /// URL specs attached to it or below; Undo moves the folder back and restores those entries.
    func moveFolderToTrash(_ path: String) {
        guard !path.isEmpty, let url = url(ofTreeFolder: path) else { return }
        let fm = FileManager.default
        let before = collectionsConfig
        var moved: URL?
        do {
            var result: NSURL?
            do {
                try fm.trashItem(at: url, resultingItemURL: &result)
                moved = result as URL?
            } catch {
                #if os(macOS)
                throw error
                #else
                // iOS without a Trash for this location: park it in the app's temporary folder, so Undo still works.
                let parked = fm.temporaryDirectory.appendingPathComponent("Trash/\(UUID().uuidString)", isDirectory: true)
                try fm.createDirectory(at: parked, withIntermediateDirectories: true)
                let target = parked.appendingPathComponent(url.lastPathComponent, isDirectory: true)
                try fm.moveItem(at: url, to: target)
                moved = target
                #endif
            }
        } catch {
            runError = "Could not move \(TreeFolder.name(path)) to the Trash: \(error.localizedDescription)"
            return
        }
        let attached = collections.filter { $0.isExplicit && TreeFolder.chain(specFolder($0)).contains(path) }
        for spec in attached { removeCollection(spec) }
        if let selected = selectedFileURL, selected.path.hasPrefix(url.path + "/") { selectedFileURL = nil; sidebarSelection = nil }
        if case .folder(let p)? = sidebarSelection, TreeFolder.chain(p).contains(path) { sidebarSelection = nil }
        reload()
        reloadCollections()
        showUndo("Moved \(TreeFolder.name(path)) to the Trash") { [weak self] in
            guard let self else { return }
            if let moved {
                do { try fm.moveItem(at: moved, to: url) } catch { self.runError = error.localizedDescription; return }
            }
            self.collectionsConfig = before
            self.saveCollectionsConfig()
            self.reload()
            self.reloadCollections()
        }
    }

    // MARK: Collections

    /// URL collection / explicit entry: Remove Collection; a discovered spec: Hide from Sidebar.
    /// Both only edit `.teapot/collections.json`; Undo restores it.
    func removeCollectionWithUndo(_ collection: APICollection) {
        let before = collectionsConfig
        removeCollection(collection)
        let verb = collection.isExplicit ? "Removed" : "Hid"
        showUndo("\(verb) \(collection.name)") { [weak self] in
            self?.collectionsConfig = before
            self?.saveCollectionsConfig()
            self?.reloadCollections()
        }
    }

    /// Move Spec File to Trash… (after a confirmation): the file and its entries; Undo restores both.
    func moveSpecToTrash(_ collection: APICollection) {
        guard case .file(let url) = collection.source, let data = try? Data(contentsOf: url) else { return }
        let before = collectionsConfig
        do {
            #if os(macOS)
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            #else
            do { try FileManager.default.trashItem(at: url, resultingItemURL: nil) } catch { try FileManager.default.removeItem(at: url) }
            #endif
        } catch {
            collectionsError = "Could not move \(url.lastPathComponent) to the Trash: \(error.localizedDescription)"
            return
        }
        collectionsConfig.collections.removeAll { $0.key == collection.id }
        collectionsConfig.settings[collection.id] = nil
        saveCollectionsConfig()
        reloadCollections()
        showUndo("Moved \(url.lastPathComponent) to the Trash") { [weak self] in
            try? data.write(to: url, options: .atomic)
            self?.collectionsConfig = before
            self?.saveCollectionsConfig()
            self?.reloadCollections()
        }
    }
}

/// The toast itself (bottom of the main window).
struct UndoToastView: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        if let toast = workspace.undoToast {
            HStack(spacing: 12) {
                Text(toast.message).lineLimit(1)
                Button("Undo") { workspace.performUndo() }
                    .keyboardShortcut("z", modifiers: .command)
                    .fontWeight(.semibold)
                Button {
                    workspace.undoToast = nil
                } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss")
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.regularMaterial, in: .capsule)
            .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
            .padding(.bottom, 18)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .id(toast.id)
        }
    }
}
