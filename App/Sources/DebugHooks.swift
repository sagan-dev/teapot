#if DEBUG
import Foundation

/// Debug builds only: launch arguments for screenshots and demos that are not in Release.
@MainActor
enum DebugHooks {
    /// `-TeapotStartMock YES` starts the mock server (on the saved port) before
    /// `-TeapotAutoRun` sends a request, so the request can be answered by it.
    static func startMockIfRequested(_ workspace: Workspace) async {
        guard UserDefaults.standard.bool(forKey: "TeapotStartMock"), workspace.folderURL != nil else { return }
        workspace.mock.start(workspace)
        for _ in 0..<40 where !workspace.mock.isRunning && workspace.mock.error == nil {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// `-TeapotDemoSchedules YES` (with the demo server on 127.0.0.1:4000): opens a fresh copy of
    /// the bundled samples in the container's tmp folder, schedules `shop.http` against `shop` and
    /// `shop-staging` (nothing listens there, so it fails) and runs them, for the Schedules screenshot.
    static func demoSchedulesIfRequested(_ workspace: Workspace) async {
        guard UserDefaults.standard.bool(forKey: "TeapotDemoSchedules"),
              let bundled = Bundle.main.url(forResource: "samples", withExtension: nil) else { return }
        // After the last folder is restored, which would replace the demo folder.
        for _ in 0..<30 where workspace.folderURL == nil { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .milliseconds(300))
        let fm = FileManager.default
        let parent = URL.temporaryDirectory.appendingPathComponent("schedules-demo", isDirectory: true)
        let folder = parent.appendingPathComponent("Samples", isDirectory: true)
        try? fm.removeItem(at: parent)
        try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
        guard (try? fm.copyItem(at: bundled, to: folder)) != nil else { return }
        workspace.open(folder: folder, saveBookmark: false)
        if let file = workspace.files.first(where: { $0.relativePath == "shop.http" }) {
            workspace.selectedFileURL = file.url
            workspace.sidebarSelection = .file(file.url)
        }
        let model = workspace.schedules
        for s in model.schedules { model.remove(s.id) }
        if let dir = model.runLog?.directory { try? FileManager.default.removeItem(at: dir) }
        var staging = model.add(file: "shop.http", environment: "shop-staging", frequency: .hourly(minute: 30))
        staging.notifyOnFailure = false
        model.update(staging)
        var shop = model.add(file: "shop.http", environment: "shop", frequency: .everyMinutes(15))
        shop.notifyOnFailure = false
        model.update(shop)
        for id in [shop.id, staging.id, shop.id, shop.id] {
            model.runNow(id)
            for _ in 0..<100 where model.running.contains(id) { try? await Task.sleep(for: .milliseconds(100)) }
        }
        model.selectedID = shop.id
    }

    /// `-TeapotRunAll YES` runs every request of the file selected by `-TeapotAutoRun`.
    static func runAllIfRequested(_ workspace: Workspace) {
        guard UserDefaults.standard.bool(forKey: "TeapotRunAll") else { return }
        workspace.runAllInFile()
    }
}
#endif
