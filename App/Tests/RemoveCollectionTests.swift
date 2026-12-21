import Foundation
import Testing
import TeapotCore

/// Removing a top-level API folder or its spec while one of its operations is open: the
/// selection, the operation sessions and a pending API folder must not outlive the spec.
@MainActor
@Suite(.serialized)
struct RemoveCollectionTests {
    static let spec = """
    openapi: 3.0.3
    info: {title: Kettle Fleet API, version: "1.0"}
    servers: [{url: "http://localhost:8418"}]
    paths:
      /kettles:
        get: {operationId: listKettles, responses: {"200": {description: OK}}}
      /kettles/{id}/boil:
        post:
          operationId: boilKettle
          parameters: [{name: id, in: path, required: true, schema: {type: integer}}]
          responses: {"204": {description: Boiled}}
    """

    /// A folder with a top-level API folder (`Kettle Fleet/`) holding the spec, opened in a workspace.
    private func openFolder() async throws -> (Workspace, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("remove-top-\(UUID().uuidString)", isDirectory: true)
        let api = root.appendingPathComponent("Kettle Fleet", isDirectory: true)
        try FileManager.default.createDirectory(at: api, withIntermediateDirectories: true)
        try Self.spec.write(to: api.appendingPathComponent("kettle.openapi.yaml"), atomically: true, encoding: .utf8)
        try "### Health\nGET http://localhost:8418/health\n".write(to: root.appendingPathComponent("health.http"), atomically: true, encoding: .utf8)
        let workspace = Workspace()
        workspace.open(folder: root, saveBookmark: false)
        try await loaded(workspace)
        return (workspace, root)
    }

    private func loaded(_ workspace: Workspace) async throws {
        for _ in 0..<200 where workspace.collections.contains(where: { $0.document == nil && $0.error == nil }) || workspace.collections.contains(where: \.isLoading) {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The folder's per-folder state outside it (globals, cookies, snapshots, schedules).
    private func cleanUp(_ root: URL) {
        let fm = FileManager.default
        for url in [Workspace.globalsURL(for: root), Workspace.cookiesDirectory(for: root),
                    Workspace.specSnapshotsURL(for: root), ScheduleModel.directory(for: root), root] {
            try? fm.removeItem(at: url)
        }
    }

    /// Opens the first operation of the spec (selected, its session created) with a pending API folder.
    private func openOperation(of spec: APICollection, in workspace: Workspace) throws -> OperationSession {
        let op = try #require(spec.document?.operations.first)
        workspace.select(.operation(spec.id, op.id))
        let session = try #require(workspace.activeSession)
        #expect(session.collection === spec)
        workspace.pendingAPIFolders[spec.id] = ""
        return session
    }

    @Test func deletingTopLevelAPIFolderForgetsItsSpec() async throws {
        let (workspace, root) = try await openFolder()
        defer { cleanUp(root) }
        let spec = try #require(workspace.collections.first { $0.id == "Kettle Fleet/kettle.openapi.yaml" })
        _ = try openOperation(of: spec, in: workspace)

        // The folder goes (Files, or Move Folder to Trash) and the workspace reloads.
        try FileManager.default.removeItem(at: root.appendingPathComponent("Kettle Fleet", isDirectory: true))
        workspace.reload()
        workspace.reloadCollections()

        #expect(workspace.collection(id: spec.id) == nil)
        #expect(workspace.sidebarSelection == nil)
        #expect(workspace.sessions.isEmpty)
        #expect(workspace.activeSession == nil)
        #expect(workspace.pendingAPIFolders.isEmpty)
        #expect(workspace.session(collectionID: spec.id, operationID: "GET /kettles") == nil)

        // Its load finishing late changes nothing (no API folder, no selection).
        workspace.collectionDidLoad(spec)
        #expect(workspace.sidebarSelection == nil)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Kettle Fleet API").path))
    }

    @Test func removeCollectionThenUndoStartsANewSession() async throws {
        let (workspace, root) = try await openFolder()
        defer { cleanUp(root) }
        let spec = try #require(workspace.collections.first { $0.id == "Kettle Fleet/kettle.openapi.yaml" })
        let old = try openOperation(of: spec, in: workspace)
        let other = URL(fileURLWithPath: root.appendingPathComponent("health.http").path)

        workspace.removeCollectionWithUndo(spec)
        #expect(workspace.collection(id: spec.id) == nil)
        #expect(workspace.sidebarSelection == nil)
        #expect(workspace.sessions.isEmpty)
        #expect(workspace.pendingAPIFolders.isEmpty)
        workspace.collectionDidLoad(spec)
        #expect(workspace.sidebarSelection == nil)

        // A selection elsewhere is kept by the reload.
        workspace.select(.file(other))
        workspace.reloadCollections()
        #expect(workspace.sidebarSelection == .file(other))

        workspace.performUndo()
        try await loaded(workspace)
        let back = try #require(workspace.collection(id: spec.id))
        #expect(back !== spec)
        // A session left from the removed instance (e.g. kept by a view) is not handed out again.
        workspace.sessions[old.key] = old
        let fresh = try #require(workspace.session(collectionID: back.id, operationID: old.operation.id))
        #expect(fresh !== old)
        #expect(fresh.collection === back)
    }
}
