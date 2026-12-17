#if DEBUG
import Foundation
import TeapotCore

/// Debug builds only: `-TeapotDemoRepo YES` builds a throwaway git repository with fictional
/// content in the app container's tmp folder and opens it (screenshots of the Source Control
/// window, and a check that git runs inside the App Sandbox).
@MainActor
enum DebugDemoRepo {
    static func openIfRequested(_ workspace: Workspace) async {
        guard UserDefaults.standard.bool(forKey: "TeapotDemoRepo"),
              let samples = Bundle.main.url(forResource: "samples", withExtension: nil) else { return }
        let fm = FileManager.default
        let repo = URL.temporaryDirectory.appendingPathComponent("tea-shop-api", isDirectory: true)
        try? fm.removeItem(at: repo)
        try? fm.createDirectory(at: repo, withIntermediateDirectories: true)
        for name in ["data.http", "data", "essentials.http", "http-client.env.json"] {
            try? fm.copyItem(at: samples.appendingPathComponent(name), to: repo.appendingPathComponent(name))
        }
        // Diagnostics: does the xcrun shim run inside the sandbox?
        do {
            _ = try await GitClient.make(directory: repo, candidates: ["/usr/bin/git"])
            NSLog("Teapot demo repo: /usr/bin/git works in the sandbox")
        } catch {
            NSLog("Teapot demo repo: /usr/bin/git unusable: \(error)")
        }
        do {
            let git = try await GitClient.make(directory: repo)
            NSLog("Teapot demo repo: git at \(git.executable.path)")
            _ = try await git.run(["init", "-q", "-b", "main"])
            try await git.setLocalIdentity(GitIdentity(name: "Tea Tester", email: "tester@example.com"))
            try await git.stage(["data.http", "data/orders.csv", "essentials.http", "http-client.env.json"])
            try await git.commit(message: "Add Tea Shop requests")
            // Working-tree changes: an edited request, a new file, a private env file.
            let data = repo.appendingPathComponent("data.http")
            var text = try String(contentsOf: data, encoding: .utf8)
            text = text.replacingOccurrences(of: "@shopHost = 127.0.0.1:4000", with: "@shopHost = 127.0.0.1:4000\n@apiVersion = v2")
            text = text.replacingOccurrences(of: "Content-Type: application/json\n\n{ \"tea\": \"{{tea}}\", \"quantity\": {{quantity}}, \"email\": \"{{email}}\" }",
                                             with: "Content-Type: application/json\nX-Api-Version: {{apiVersion}}\n\n{ \"tea\": \"{{tea}}\", \"quantity\": {{quantity}}, \"email\": \"{{email}}\" }")
            try text.write(to: data, atomically: true, encoding: .utf8)
            try "### Teas\nGET http://127.0.0.1:4000/teas\n".write(to: repo.appendingPathComponent("teas.http"), atomically: true, encoding: .utf8)
            try "{\n  \"local\": {\n    \"token\": \"demo-only-not-a-secret\"\n  }\n}\n"
                .write(to: repo.appendingPathComponent("http-client.private.env.json"), atomically: true, encoding: .utf8)
            try await git.stage(["data.http"])
        } catch {
            NSLog("Teapot demo repo failed: \(error)")
        }
        workspace.open(folder: repo, saveBookmark: false)
        workspace.git.message = "Send the API version with every order"
        if let file = workspace.files.first(where: { $0.name == "data.http" }) {
            workspace.selectedFileURL = file.url
        }
        await workspace.git.refresh()
        if let change = workspace.git.staged.first { workspace.git.select(change, staged: true) }
    }
}
#endif
