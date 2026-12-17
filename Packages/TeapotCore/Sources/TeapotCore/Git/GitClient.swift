#if os(macOS)
import Foundation

public enum GitError: Error, Equatable, CustomStringConvertible {
    /// No usable `git` executable was found (or the sandbox does not allow running it).
    case gitUnavailable(String)
    case notARepository
    /// `git` exited with an error.
    case failed(command: String, code: Int32, message: String)
    /// A sensitive file is staged and the commit was not explicitly allowed to include it.
    case sensitiveFilesStaged([String])
    case emptyMessage
    case nothingStaged
    case missingIdentity

    public var description: String {
        switch self {
        case .gitUnavailable(let detail): "Git is not available: \(detail)"
        case .notARepository: "The folder is not inside a git repository."
        case .failed(let command, let code, let message):
            "git \(command) failed (\(code)): \(message.trimmingCharacters(in: .whitespacesAndNewlines))"
        case .sensitiveFilesStaged(let paths): "Refusing to commit secrets: \(paths.joined(separator: ", ")) — unstage them first."
        case .emptyMessage: "Enter a commit message."
        case .nothingStaged: "Nothing is staged."
        case .missingIdentity: "Set an author name and email for commits."
        }
    }
}

/// Where the opened folder lives in its repository.
public struct GitRepository: Sendable, Hashable {
    /// The work tree root.
    public var root: URL
    /// The opened folder relative to `root` (`""` when it is the root, else `api/` with a slash).
    public var prefix: String
}

public struct GitOutput: Sendable {
    public var status: Int32
    public var stdout: String
    public var stderr: String
}

/// Runs the system `git` (no libgit2) in the opened folder.
///
/// Inside the App Sandbox `/usr/bin/git` is an `xcrun` shim that may refuse to run; the client
/// then falls back to the developer directory's real binary (Xcode or the Command Line Tools)
/// and Homebrew. Child processes inherit the sandbox, so git can only touch the opened folder
/// (the repository must be inside it) and sees no `~/.gitconfig`; the commit author therefore
/// comes from the repository's own config or is passed explicitly.
public struct GitClient: Sendable {
    public let directory: URL
    public let executable: URL
    /// Extra environment for every git call (tests isolate from the user's global config).
    public var environment: [String: String] = [:]

    public static let candidates = [
        "/usr/bin/git",
        "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
        "/Library/Developer/CommandLineTools/usr/bin/git",
        "/opt/homebrew/bin/git",
        "/usr/local/bin/git",
    ]

    public init(directory: URL, executable: URL) {
        self.directory = directory
        self.executable = executable
    }

    /// A client with the first executable that answers `git --version`.
    public static func make(directory: URL, candidates: [String] = GitClient.candidates,
                            environment: [String: String] = [:]) async throws -> GitClient {
        var problems: [String] = []
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            var client = GitClient(directory: directory, executable: URL(fileURLWithPath: path))
            client.environment = environment
            do {
                let out = try await client.run(["--version"])
                if out.status == 0, out.stdout.hasPrefix("git version") { return client }
                problems.append("\(path): \(out.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
            } catch {
                problems.append("\(path): \(error)")
            }
        }
        throw GitError.gitUnavailable(problems.isEmpty ? "no git executable found (install the Xcode Command Line Tools)" : problems.joined(separator: "; "))
    }

    // MARK: Process

    /// Runs `git <arguments>` in `directory`; never throws for a non-zero exit (see `checked`).
    public func run(_ arguments: [String], input: Data? = nil) async throws -> GitOutput {
        let executable = executable
        let directory = directory
        let extra = environment
        return try await Task.detached {
            try Self.runBlocking(executable: executable, directory: directory, arguments: arguments, input: input, extra: extra)
        }.value
    }

    private static func runBlocking(executable: URL, directory: URL, arguments: [String], input: Data?,
                                    extra: [String: String]) throws -> GitOutput {
        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = directory
        // Stable, non-interactive output.
        process.arguments = ["-c", "core.quotepath=off", "-c", "color.ui=never", "-c", "core.pager=cat",
                             "-c", "advice.statusHints=false"] + arguments
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_EDITOR"] = "true"
        env["GIT_PAGER"] = "cat"
        env["LC_ALL"] = "C"
        env["LANG"] = "C"
        env.merge(extra) { _, new in new }
        process.environment = env
        let out = Pipe(), err = Pipe(), inPipe = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = input == nil ? FileHandle.nullDevice : inPipe
        try process.run()
        if let input {
            inPipe.fileHandleForWriting.write(input)
            try? inPipe.fileHandleForWriting.close()
        }
        // Read both pipes concurrently so a full stderr buffer cannot block stdout.
        nonisolated(unsafe) var errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errData = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        return GitOutput(status: process.terminationStatus,
                         stdout: String(decoding: outData, as: UTF8.self),
                         stderr: String(decoding: errData, as: UTF8.self))
    }

    @discardableResult
    func checked(_ arguments: [String], input: Data? = nil) async throws -> String {
        let out = try await run(arguments, input: input)
        guard out.status == 0 else {
            if out.stderr.contains("not a git repository") { throw GitError.notARepository }
            throw GitError.failed(command: Self.subcommand(arguments), code: out.status,
                                  message: out.stderr.isEmpty ? out.stdout : out.stderr)
        }
        return out.stdout
    }

    static func subcommand(_ arguments: [String]) -> String {
        var i = 0
        while i < arguments.count {
            if arguments[i] == "-c" { i += 2; continue }
            if arguments[i].hasPrefix("-") { i += 1; continue }
            return arguments[i]
        }
        return ""
    }

    /// `:(top,literal)path` — a repository-relative path taken literally (no globbing).
    static func pathspec(_ path: String) -> String { ":(top,literal)\(path)" }

    // MARK: Queries

    public func repository() async throws -> GitRepository {
        let top = try await checked(["rev-parse", "--show-toplevel"]).trimmingCharacters(in: .newlines)
        let prefix = try await checked(["rev-parse", "--show-prefix"]).trimmingCharacters(in: .newlines)
        return GitRepository(root: URL(fileURLWithPath: top, isDirectory: true), prefix: prefix)
    }

    /// Changes inside the opened folder (untracked files listed one by one).
    public func status() async throws -> GitStatus {
        GitStatus.parse(try await checked(["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all", "--", "."]))
    }

    /// Diff of a tracked path: index vs HEAD (`staged`) or work tree vs index.
    public func diff(path: String, staged: Bool) async throws -> GitFileDiff? {
        var args = ["diff", "--no-ext-diff", "--no-color", "-M"]
        if staged { args.append("--cached") }
        args += ["--", Self.pathspec(path)]
        return GitDiffParser.parse(try await checked(args)).first
    }

    /// Every staged change of the repository (secret scanning before a commit).
    public func stagedDiffs() async throws -> [GitFileDiff] {
        GitDiffParser.parse(try await checked(["diff", "--cached", "--no-ext-diff", "--no-color", "-M"]))
    }

    /// `user.name` / `user.email` as git sees them (repository or system config; `nil` when unset).
    public func identity() async -> GitIdentity? {
        let name = (try? await checked(["config", "user.name"]))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let email = (try? await checked(["config", "user.email"]))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let identity = GitIdentity(name: name, email: email)
        return identity.isComplete ? identity : nil
    }

    // MARK: Changes

    public func stage(_ paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        try await checked(["add", "-A", "--"] + paths.map(Self.pathspec))
    }

    public func unstage(_ paths: [String], initialCommit: Bool) async throws {
        guard !paths.isEmpty else { return }
        if initialCommit {
            try await checked(["rm", "--cached", "-r", "-q", "--"] + paths.map(Self.pathspec))
        } else {
            try await checked(["restore", "--staged", "--"] + paths.map(Self.pathspec))
        }
    }

    /// Removes tracked files from the index but keeps them on disk (`git rm --cached`).
    public func stopTracking(_ paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        try await checked(["rm", "--cached", "-q", "--"] + paths.map(Self.pathspec))
    }

    /// Writes the repository-local author (`git config user.name/email`).
    public func setLocalIdentity(_ identity: GitIdentity) async throws {
        try await checked(["config", "user.name", identity.name])
        try await checked(["config", "user.email", identity.email])
    }

    /// Commits the index. Refuses when a sensitive file is staged unless `allowSensitive`.
    /// - Returns: the new commit hash.
    @discardableResult
    public func commit(message: String, author: GitIdentity? = nil, allowSensitive: Bool = false) async throws -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw GitError.emptyMessage }
        // The whole index counts here, not only the opened folder.
        let staged = try await checked(["diff", "--cached", "--name-only", "-z"])
            .split(separator: "\0").map(String.init)
        guard !staged.isEmpty else { throw GitError.nothingStaged }
        let secrets = staged.filter { GitSafety.sensitivity(of: $0) != nil }
        if !secrets.isEmpty && !allowSensitive { throw GitError.sensitiveFilesStaged(secrets) }
        var args: [String] = []
        if let author {
            guard author.isComplete else { throw GitError.missingIdentity }
            args += ["-c", "user.name=\(author.name)", "-c", "user.email=\(author.email)"]
        } else if await identity() == nil {
            // Never let git guess an identity from the host name.
            throw GitError.missingIdentity
        }
        args += ["commit", "--quiet", "--file=-", "--cleanup=strip"]
        do {
            try await checked(args, input: Data((trimmed + "\n").utf8))
        } catch GitError.failed(_, _, let message) where message.contains("Please tell me who you are") || message.contains("empty ident") {
            throw GitError.missingIdentity
        }
        return try await checked(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
#endif
