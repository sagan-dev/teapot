import Foundation
import Observation
import TeapotCore

/// Source control of the opened folder: status, diffs, staging and commits through the system
/// `git` (see `GitClient` for how it runs inside the App Sandbox). Commit only — no push / pull.
@Observable
@MainActor
final class GitModel {
    enum State: Equatable {
        case idle
        case loading
        /// No git executable could run (message explains why).
        case unavailable(String)
        case notARepository
        case ready
    }

    struct Selection: Hashable {
        var path: String
        var staged: Bool
    }

    private(set) var state: State = .idle
    private(set) var status: GitStatus?
    private(set) var repository: GitRepository?
    private(set) var identity: GitIdentity?
    private(set) var diff: GitFileDiff?
    private(set) var isBusy = false
    var selection: Selection?
    var message = ""
    var error: String?
    /// Shown after a successful commit (short hash + subject).
    var lastCommit: String?
    /// Possible secrets in the staged changes; a commit then needs a confirmation.
    var findings: [GitSafety.Finding] = []
    var authorName = UserDefaults.standard.string(forKey: "gitAuthorName") ?? ""
    var authorEmail = UserDefaults.standard.string(forKey: "gitAuthorEmail") ?? ""
    var saveIdentityInRepository = false

    @ObservationIgnored private var client: GitClient?
    @ObservationIgnored private(set) var folder: URL?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    func reset(folder: URL?) {
        self.folder = folder
        client = nil
        status = nil
        repository = nil
        identity = nil
        diff = nil
        selection = nil
        error = nil
        lastCommit = nil
        findings = []
        state = .idle
        refreshSoon(delay: 0)
    }

    // MARK: Derived

    var changes: [GitFileChange] { status?.changes.filter { $0.kind != .ignored } ?? [] }

    func isSensitive(_ change: GitFileChange) -> Bool { GitSafety.sensitivity(of: change.path) != nil }

    /// Staged entries (sorted: requests, environments, Teapot files, data, other).
    var staged: [GitFileChange] { sorted(changes.filter(\.isStaged)) }
    /// Unstaged entries that are safe to commit.
    var unstaged: [GitFileChange] { sorted(changes.filter { $0.hasUnstagedChanges && !isSensitive($0) }) }
    /// Secret files with changes that are not staged — never staged by "Stage All".
    var excluded: [GitFileChange] { sorted(changes.filter { $0.hasUnstagedChanges && isSensitive($0) && !$0.isStaged }) }
    /// Secret files in the index: the commit is refused until they are unstaged.
    var stagedSecrets: [GitFileChange] { staged.filter(isSensitive) }

    var badgeCount: Int { changes.filter { !isSensitive($0) || $0.isStaged }.count }

    var canCommit: Bool {
        state == .ready && !isBusy && !staged.isEmpty && stagedSecrets.isEmpty
            && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (identity != nil || GitIdentity(name: authorName, email: authorEmail).isComplete)
    }

    private func sorted(_ list: [GitFileChange]) -> [GitFileChange] {
        list.sorted { a, b in
            let ka = GitSafety.kind(of: a.path), kb = GitSafety.kind(of: b.path)
            return ka != kb ? ka < kb : a.path.localizedStandardCompare(b.path) == .orderedAscending
        }
    }

    /// Path relative to the opened folder (status paths are relative to the repository root).
    func displayPath(_ path: String) -> String {
        guard let prefix = repository?.prefix, !prefix.isEmpty, path.hasPrefix(prefix) else { return path }
        return String(path.dropFirst(prefix.count))
    }

    // MARK: Refresh

    func refreshSoon(delay: Double = 0.4) {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }

    func refresh() async {
        guard let folder else { state = .idle; return }
        if state == .idle { state = .loading }
        do {
            let client: GitClient
            if let existing = self.client {
                client = existing
            } else {
                client = try await GitClient.make(directory: folder)
                self.client = client
            }
            if repository == nil { repository = try await client.repository() }
            status = try await client.status()
            identity = await client.identity()
            state = .ready
            await loadDiff()
        } catch GitError.notARepository {
            state = .notARepository
            status = nil
        } catch GitError.gitUnavailable(let detail) {
            state = .unavailable(detail)
        } catch {
            if state != .ready { state = .unavailable(String(describing: error)) } else { self.error = String(describing: error) }
        }
    }

    // MARK: Diff

    func select(_ change: GitFileChange, staged: Bool) {
        selection = Selection(path: change.path, staged: staged)
        Task { await loadDiff() }
    }

    private func loadDiff() async {
        guard let selection, let client, let change = changes.first(where: { $0.path == selection.path }) else {
            diff = nil
            return
        }
        do {
            if change.kind == .untracked, let root = repository?.root {
                let data = (try? Data(contentsOf: root.appendingPathComponent(change.path))) ?? Data()
                diff = GitDiffParser.addition(path: change.path, contents: data)
            } else {
                var loaded = try await client.diff(path: change.path, staged: selection.staged)
                if loaded == nil { loaded = try await client.diff(path: change.path, staged: !selection.staged) }
                diff = loaded
            }
        } catch {
            diff = nil
            self.error = String(describing: error)
        }
    }

    // MARK: Staging

    private func perform(_ work: @escaping (GitClient) async throws -> Void) {
        guard let client, !isBusy else { return }
        isBusy = true
        error = nil
        Task {
            do {
                try await work(client)
            } catch {
                self.error = String(describing: error)
            }
            findings = []
            isBusy = false
            await refresh()
        }
    }

    private func paths(_ list: [GitFileChange]) -> [String] {
        list.flatMap { [$0.path] + ($0.originalPath.map { [$0] } ?? []) }
    }

    func stage(_ list: [GitFileChange]) {
        let safe = list.filter { !isSensitive($0) }
        guard !safe.isEmpty else { return }
        perform { try await $0.stage(self.paths(safe)) }
    }

    /// Stages a secret file after an explicit confirmation in the UI (the commit still refuses it).
    func stageSecret(_ change: GitFileChange) {
        perform { try await $0.stage([change.path]) }
    }

    func unstage(_ list: [GitFileChange]) {
        let initial = status?.isInitialCommit ?? false
        perform { try await $0.unstage(self.paths(list), initialCommit: initial) }
    }

    func stopTracking(_ change: GitFileChange) {
        perform { try await $0.stopTracking([change.path]) }
    }

    /// Adds the secret files' patterns to the opened folder's `.gitignore`.
    func ignore(_ list: [GitFileChange]) {
        guard let folder else { return }
        let patterns = list.compactMap { GitSafety.sensitivity(of: $0.path)?.ignorePattern }
        let url = folder.appendingPathComponent(".gitignore")
        let existing = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        do {
            try GitIgnore.appending(patterns, to: existing).write(to: url, atomically: true, encoding: .utf8)
        } catch {
            self.error = "Could not write .gitignore: \(error.localizedDescription)"
        }
        refreshSoon(delay: 0)
    }

    // MARK: Commit

    /// Scans the staged changes; with findings the UI asks before `commit(confirmed: true)`.
    func commit(confirmed: Bool = false) {
        guard let client, canCommit else { return }
        isBusy = true
        error = nil
        let message = message
        let author: GitIdentity? = identity == nil ? GitIdentity(name: authorName.trimmingCharacters(in: .whitespaces),
                                                                 email: authorEmail.trimmingCharacters(in: .whitespaces)) : nil
        let saveIdentity = saveIdentityInRepository
        Task {
            defer { isBusy = false }
            do {
                if !confirmed {
                    let diffs = try await client.stagedDiffs()
                    let found = diffs.flatMap { GitSafety.findings(in: $0.addedText, path: $0.path) }
                    if !found.isEmpty {
                        findings = found
                        return
                    }
                }
                if let author {
                    UserDefaults.standard.set(author.name, forKey: "gitAuthorName")
                    UserDefaults.standard.set(author.email, forKey: "gitAuthorEmail")
                    if saveIdentity { try await client.setLocalIdentity(author) }
                }
                let hash = try await client.commit(message: message, author: author)
                let subject = message.split(separator: "\n").first.map(String.init) ?? ""
                lastCommit = "\(hash.prefix(7)) \(subject)"
                self.message = ""
                findings = []
                selection = nil
            } catch {
                self.error = String(describing: error)
            }
            await refresh()
        }
    }
}
