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

    /// `-TeapotRunAll YES` runs every request of the file selected by `-TeapotAutoRun`.
    static func runAllIfRequested(_ workspace: Workspace) {
        guard UserDefaults.standard.bool(forKey: "TeapotRunAll") else { return }
        workspace.runAllInFile()
    }
}
#endif
