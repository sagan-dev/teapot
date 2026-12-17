import Foundation
import Testing
@testable import TeapotCore

@Suite("git status / diff parsing and secret checks")
struct GitParsingTests {
    @Test func porcelainV2() {
        let out = [
            "# branch.oid 1234567890abcdef1234567890abcdef12345678",
            "# branch.head main",
            "# branch.upstream origin/main",
            "# branch.ab +2 -1",
            "1 .M N... 100644 100644 100644 aaaa bbbb api/orders.http",
            "1 A. N... 000000 100644 100644 0000 cccc api/new file.http",
            "1 MM N... 100644 100644 100644 aaaa bbbb http-client.env.json",
            "2 R. N... 100644 100644 100644 aaaa aaaa R100 api/renamed.http", "api/old.http",
            "u UU N... 100644 100644 100644 100644 a b c conflict.http",
            "? http-client.private.env.json",
            "! ignored.log",
        ].joined(separator: "\0") + "\0"
        let s = GitStatus.parse(out)
        #expect(s.branch == "main")
        #expect(s.head == "1234567890abcdef1234567890abcdef12345678")
        #expect(s.upstream == "origin/main")
        #expect(s.ahead == 2 && s.behind == 1)
        #expect(s.changes.count == 7)
        #expect(s.changes[0].path == "api/orders.http" && !s.changes[0].isStaged && s.changes[0].hasUnstagedChanges)
        #expect(s.changes[1].path == "api/new file.http" && s.changes[1].isStaged && s.changes[1].summary == "Added")
        #expect(s.changes[2].isStaged && s.changes[2].hasUnstagedChanges)
        #expect(s.changes[3].kind == .renamed && s.changes[3].originalPath == "api/old.http" && s.changes[3].badge == "R")
        #expect(s.changes[4].kind == .conflicted && s.changes[4].badge == "U")
        #expect(s.changes[5].kind == .untracked && s.changes[5].badge == "?" && !s.changes[5].isStaged)
        #expect(s.changes[6].kind == .ignored && !s.changes[6].hasUnstagedChanges)
        #expect(s.staged.map(\.path) == ["api/new file.http", "http-client.env.json", "api/renamed.http", "conflict.http"])
        #expect(!s.isInitialCommit)
    }

    @Test func initialAndDetached() {
        let s = GitStatus.parse("# branch.oid (initial)\0# branch.head (detached)\0")
        #expect(s.isInitialCommit)
        #expect(s.branch == nil)
        #expect(s.changes.isEmpty)
    }

    @Test func unifiedDiff() {
        let text = """
        diff --git a/api/orders.http b/api/orders.http
        index 83db48f..bf269f4 100644
        --- a/api/orders.http
        +++ b/api/orders.http
        @@ -1,4 +1,5 @@ ### Orders
         ### Orders
        +# @data ./orders.csv
         POST {{host}}/orders
        -Content-Type: text/plain
        +Content-Type: application/json

        @@ -10 +11 @@
        -old
        \\ No newline at end of file
        +new
        diff --git a/gone.http b/gone.http
        deleted file mode 100644
        index 83db48f..0000000
        --- a/gone.http
        +++ /dev/null
        @@ -1 +0,0 @@
        -GET /x
        diff --git a/logo.png b/logo.png
        new file mode 100644
        index 0000000..1111111
        Binary files /dev/null and b/logo.png differ
        diff --git a/a.http b/b.http
        similarity index 90%
        rename from a.http
        rename to b.http
        """
        let files = GitDiffParser.parse(text)
        #expect(files.count == 4)
        let f = files[0]
        #expect(f.path == "api/orders.http")
        #expect(f.hunks.count == 2)
        #expect(f.hunks[0].oldStart == 1 && f.hunks[0].oldCount == 4 && f.hunks[0].newStart == 1 && f.hunks[0].newCount == 5)
        #expect(f.hunks[0].lines.map(\.kind) == [.context, .added, .context, .removed, .added, .context])
        #expect(f.hunks[0].lines[1].newLine == 2 && f.hunks[0].lines[1].oldLine == nil)
        #expect(f.hunks[0].lines[3].oldLine == 3)
        #expect(f.hunks[0].lines[4].newLine == 4)
        #expect(f.hunks[1].oldCount == 1 && f.hunks[1].newStart == 11)
        #expect(f.hunks[1].lines.map(\.kind) == [.removed, .noNewline, .added])
        #expect(f.additions == 3 && f.deletions == 2)
        #expect(f.addedText.contains("# @data ./orders.csv"))
        #expect(files[1].isDeleted && files[1].path == "gone.http" && files[1].deletions == 1)
        #expect(files[2].isBinary && files[2].isNew && files[2].path == "logo.png")
        #expect(files[3].renamedFrom == "a.http" && files[3].path == "b.http")
    }

    @Test func quotedPaths() {
        #expect(GitDiffParser.unquote("\"tab\\there\"") == "tab\there")
        #expect(GitDiffParser.unquote("\"caf\\303\\251.http\"") == "café.http")
        let (a, b) = GitDiffParser.splitGitPaths("\"a/my file.http\" \"b/my file.http\"")
        #expect(a == "my file.http" && b == "my file.http")
        let (c, d) = GitDiffParser.splitGitPaths("a/dir b/x.http b/dir b/x.http")
        #expect(c == "dir b/x.http" && d == "dir b/x.http")
    }

    @Test func untrackedFileAsAddition() {
        let d = GitDiffParser.addition(path: "new.http", contents: Data("GET /a\r\nGET /b".utf8))
        #expect(d.isNew)
        #expect(d.hunks[0].lines.map(\.text) == ["GET /a", "GET /b", "No newline at end of file"])
        #expect(d.hunks[0].lines[1].newLine == 2)
        #expect(GitDiffParser.addition(path: "x.bin", contents: Data([0x89, 0x00, 0x01])).isBinary)
        #expect(GitDiffParser.addition(path: "empty", contents: Data()).hunks.isEmpty)
    }

    @Test func sensitiveFiles() {
        #expect(GitSafety.sensitivity(of: "http-client.private.env.json")?.reason.contains("Private environment") == true)
        #expect(GitSafety.sensitivity(of: "api/staging.private.env.json") != nil)
        #expect(GitSafety.sensitivity(of: "http-client.env.json") == nil)
        #expect(GitSafety.sensitivity(of: "certs/client.p12")?.ignorePattern == "client.p12")
        #expect(GitSafety.sensitivity(of: ".env") != nil)
        #expect(GitSafety.sensitivity(of: ".env.local") != nil)
        #expect(GitSafety.sensitivity(of: ".env.example") == nil)
        #expect(GitSafety.sensitivity(of: "http-client.cookies") != nil)
        #expect(GitSafety.sensitivity(of: "keys/id_ed25519") != nil)
        #expect(GitSafety.sensitivity(of: "orders.http") == nil)
        #expect(GitSafety.kind(of: "api/orders.http") == .request)
        #expect(GitSafety.kind(of: "http-client.env.json") == .environment)
        #expect(GitSafety.kind(of: ".teapot/collections.json") == .teapot)
        #expect(GitSafety.kind(of: "data/orders.csv") == .data)
        #expect(GitSafety.kind(of: "README.md") == .other)
    }

    @Test func secretFindingsInAddedText() {
        let text = """
        Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJkZW1vIn0.c2lnbmF0dXJlLXZhbHVl
        X-Api-Key: AKIAABCDEFGHIJKLMNOP
        -----BEGIN RSA PRIVATE KEY-----
        Authorization: Bearer {{token}}
        """
        let found = GitSafety.findings(in: text, path: "a.http")
        #expect(Set(found.map(\.kind)) == ["JSON Web Token", "AWS access key", "Private key"])
        #expect(found.allSatisfy { $0.preview.hasSuffix("…") && $0.preview.count == 7 })
        #expect(GitSafety.findings(in: "GET {{host}}/teas\nAuthorization: Bearer {{token}}", path: "b.http").isEmpty)
    }

    @Test func gitignoreAppend() {
        #expect(GitIgnore.appending(["http-client.private.env.json"], to: "") == GitIgnore.header + "\nhttp-client.private.env.json\n")
        let existing = "node_modules\n.DS_Store"
        let out = GitIgnore.appending(["http-client.private.env.json", "client.p12", "client.p12"], to: existing)
        #expect(out == "node_modules\n.DS_Store\n\n" + GitIgnore.header + "\nhttp-client.private.env.json\nclient.p12\n")
        #expect(GitIgnore.appending(["client.p12"], to: out) == out)
        #expect(GitIgnore.appending(["a.json"], to: "/a.json\n") == "/a.json\n")
    }
}

/// Runs the real `git` in throwaway repositories (skipped when git is missing).
@Suite("git client against a temporary repository", .serialized)
struct GitClientTests {
    /// Isolated from the user's global and system config (no signing, no hooks from templates).
    static let env = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_TEMPLATE_DIR": ""]
    static let author = GitIdentity(name: "Tea Tester", email: "tester@example.com")

    func withRepo(_ body: (GitClient, URL) async throws -> Void) async throws {
        let dir = try scratch("git-client")
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let client = try? await GitClient.make(directory: dir, environment: Self.env) else { return }
        _ = try await client.checked(["init", "-q", "-b", "main"])
        try await body(client, dir)
    }

    func write(_ text: String, _ path: String, in dir: URL) throws {
        let url = dir.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    @Test func stageCommitAndDiff() async throws {
        try await withRepo { git, dir in
            try write("### Teas\nGET http://127.0.0.1:4000/teas\n", "api/teas.http", in: dir)
            try write("{\"dev\": {\"host\": \"127.0.0.1\"}}\n", "http-client.env.json", in: dir)
            try write("{\"dev\": {\"token\": \"s3cr3t\"}}\n", "http-client.private.env.json", in: dir)

            var status = try await git.status()
            #expect(status.isInitialCommit)
            #expect(status.branch == "main")
            #expect(Set(status.changes.map(\.path)) == ["api/teas.http", "http-client.env.json", "http-client.private.env.json"])
            #expect(status.changes.allSatisfy { $0.kind == .untracked })
            #expect(await git.identity() == nil)

            // Staging everything and committing is refused because of the private env file.
            try await git.stage(status.changes.map(\.path))
            await #expect(throws: GitError.sensitiveFilesStaged(["http-client.private.env.json"])) {
                try await git.commit(message: "Add requests", author: Self.author)
            }
            try await git.unstage(["http-client.private.env.json"], initialCommit: true)
            status = try await git.status()
            #expect(status.staged.map(\.path).sorted() == ["api/teas.http", "http-client.env.json"])

            await #expect(throws: GitError.emptyMessage) { try await git.commit(message: "  \n", author: Self.author) }
            await #expect(throws: GitError.missingIdentity) { try await git.commit(message: "Add requests") }
            let hash = try await git.commit(message: "Add requests\n\nTea Shop samples", author: Self.author)
            #expect(hash.count == 40)
            let log = try await git.checked(["log", "-1", "--format=%an <%ae>|%s|%b"])
            #expect(log.hasPrefix("Tea Tester <tester@example.com>|Add requests|Tea Shop samples"))

            // Modify, check unstaged and staged diffs, unstage after the first commit.
            try write("### Teas\n# @data ./teas.csv\nGET http://127.0.0.1:4000/teas/{{id}}\n", "api/teas.http", in: dir)
            status = try await git.status()
            #expect(!status.isInitialCommit)
            #expect(status.changes.map(\.path) == ["api/teas.http", "http-client.private.env.json"])
            let unstaged = try await git.diff(path: "api/teas.http", staged: false)
            #expect(unstaged?.additions == 2 && unstaged?.deletions == 1)
            #expect(try await git.diff(path: "api/teas.http", staged: true) == nil)
            try await git.stage(["api/teas.http"])
            #expect(try await git.diff(path: "api/teas.http", staged: true)?.additions == 2)
            #expect(try await git.stagedDiffs().map(\.path) == ["api/teas.http"])
            try await git.unstage(["api/teas.http"], initialCommit: false)
            #expect(try await git.status().staged.isEmpty)
            await #expect(throws: GitError.nothingStaged) { try await git.commit(message: "x", author: Self.author) }

            // Repository-local identity is then used without passing an author.
            try await git.setLocalIdentity(Self.author)
            #expect(await git.identity() == Self.author)
            try await git.stage(["api/teas.http"])
            try await git.commit(message: "Bind teas.csv")
            #expect(try await git.status().changes.map(\.path) == ["http-client.private.env.json"])
        }
    }

    @Test func stopTrackingAndDeletionsAndSubfolders() async throws {
        try await withRepo { git, dir in
            try write("{\"dev\": {\"token\": \"x\"}}\n", "http-client.private.env.json", in: dir)
            try write("GET http://127.0.0.1/a\n", "api/a.http", in: dir)
            try write("GET http://127.0.0.1/b\n", "other/b.http", in: dir)
            try await git.stage(["http-client.private.env.json", "api/a.http", "other/b.http"])
            try await git.commit(message: "Oops, secrets", author: Self.author, allowSensitive: true)

            // Stop tracking the private file (kept on disk).
            try await git.stopTracking(["http-client.private.env.json"])
            var status = try await git.status()
            let entry = status.changes.first { $0.path == "http-client.private.env.json" }
            #expect(entry?.index == "D")
            #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("http-client.private.env.json").path))

            // A deleted file is staged with `add -A`.
            try FileManager.default.removeItem(at: dir.appendingPathComponent("api/a.http"))
            try await git.stage(["api/a.http"])
            status = try await git.status()
            #expect(status.changes.first { $0.path == "api/a.http" }?.index == "D")

            // A client in a subfolder sees only its own changes (paths stay repository-relative).
            try write("GET http://127.0.0.1/c\n", "other/c.http", in: dir)
            var sub = GitClient(directory: dir.appendingPathComponent("other"), executable: git.executable)
            sub.environment = Self.env
            let repo = try await sub.repository()
            #expect(repo.prefix == "other/")
            #expect(repo.root.resolvingSymlinksInPath().path == dir.resolvingSymlinksInPath().path)
            #expect(try await sub.status().changes.map(\.path) == ["other/c.http"])
        }
    }

    @Test func notARepository() async throws {
        let dir = try scratch("git-none")
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let git = try? await GitClient.make(directory: dir, environment: Self.env.merging(["GIT_CEILING_DIRECTORIES": dir.deletingLastPathComponent().path]) { $1 }) else { return }
        await #expect(throws: GitError.notARepository) { try await git.status() }
    }

    @Test func unavailableExecutable() async {
        await #expect(throws: (any Error).self) {
            try await GitClient.make(directory: URL(fileURLWithPath: "/"), candidates: ["/nonexistent/git"])
        }
    }
}
