import Foundation

/// One changed path of `git status --porcelain=v2`.
public struct GitFileChange: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable { case tracked, renamed, untracked, conflicted, ignored }

    /// Path relative to the repository root (`/` separated).
    public var path: String
    /// The source of a rename or copy.
    public var originalPath: String?
    /// Index (staged) status: `M`, `A`, `D`, `R`, `C`, `T`, `U` or `.` (unchanged).
    public var index: Character
    /// Work-tree (unstaged) status, same letters.
    public var worktree: Character
    public var kind: Kind

    public var id: String { path }

    public init(path: String, originalPath: String? = nil, index: Character = ".", worktree: Character = ".", kind: Kind = .tracked) {
        self.path = path
        self.originalPath = originalPath
        self.index = index
        self.worktree = worktree
        self.kind = kind
    }

    public var fileName: String { path.split(separator: "/").last.map(String.init) ?? path }

    /// Something of this path is in the index (will be committed).
    public var isStaged: Bool { kind != .untracked && kind != .ignored && index != "." }
    /// The work tree differs from the index (including untracked files).
    public var hasUnstagedChanges: Bool { kind == .untracked || (kind != .ignored && worktree != ".") }

    /// Short label of the most relevant change, e.g. "Modified", "Added", "Untracked".
    public var summary: String {
        switch kind {
        case .untracked: return "Untracked"
        case .ignored: return "Ignored"
        case .conflicted: return "Conflict"
        case .renamed, .tracked:
            let letter = index != "." ? index : worktree
            return Self.describe(letter)
        }
    }

    /// One-letter badge (Xcode / VS Code style): M, A, D, R, ?, U.
    public var badge: String {
        switch kind {
        case .untracked: return "?"
        case .ignored: return "!"
        case .conflicted: return "U"
        case .renamed, .tracked: return String(index != "." ? index : worktree)
        }
    }

    static func describe(_ letter: Character) -> String {
        switch letter {
        case "M": "Modified"
        case "A": "Added"
        case "D": "Deleted"
        case "R": "Renamed"
        case "C": "Copied"
        case "T": "Type changed"
        case "U": "Conflict"
        default: "Changed"
        }
    }
}

/// Branch and changes of a repository (`git status --porcelain=v2 --branch -z`).
public struct GitStatus: Sendable, Hashable {
    /// Current branch, `nil` when detached.
    public var branch: String?
    /// HEAD commit, `nil` before the first commit.
    public var head: String?
    public var upstream: String?
    public var ahead = 0
    public var behind = 0
    public var changes: [GitFileChange] = []

    public init(branch: String? = nil, head: String? = nil, upstream: String? = nil, changes: [GitFileChange] = []) {
        self.branch = branch
        self.head = head
        self.upstream = upstream
        self.changes = changes
    }

    public var isInitialCommit: Bool { head == nil }
    public var staged: [GitFileChange] { changes.filter(\.isStaged) }
    public var unstaged: [GitFileChange] { changes.filter(\.hasUnstagedChanges) }

    /// Parses NUL-separated porcelain v2 output.
    public static func parse(_ output: String) -> GitStatus {
        var status = GitStatus()
        var fields = output.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)[...]
        while let record = fields.popFirst() {
            if record.hasPrefix("# ") {
                let parts = record.dropFirst(2).split(separator: " ", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                switch parts[0] {
                case "branch.oid": status.head = parts[1] == "(initial)" ? nil : parts[1]
                case "branch.head": status.branch = parts[1] == "(detached)" ? nil : parts[1]
                case "branch.upstream": status.upstream = parts[1]
                case "branch.ab":
                    for n in parts[1].split(separator: " ") {
                        if n.hasPrefix("+") { status.ahead = Int(n.dropFirst()) ?? 0 }
                        if n.hasPrefix("-") { status.behind = Int(n.dropFirst()) ?? 0 }
                    }
                default: break
                }
                continue
            }
            guard let type = record.first else { continue }
            switch type {
            case "1":
                // 1 XY sub mH mI mW hH hI path
                let p = record.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: false)
                guard p.count == 9, p[1].count == 2 else { continue }
                status.changes.append(GitFileChange(path: String(p[8]), index: p[1].first!, worktree: p[1].last!))
            case "2":
                // 2 XY sub mH mI mW hH hI Xscore path NUL origPath
                let p = record.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: false)
                guard p.count == 10, p[1].count == 2 else { continue }
                let original = fields.popFirst()
                status.changes.append(GitFileChange(path: String(p[9]), originalPath: original, index: p[1].first!,
                                                    worktree: p[1].last!, kind: .renamed))
            case "u":
                // u XY sub m1 m2 m3 mW h1 h2 h3 path
                let p = record.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: false)
                guard p.count == 11, p[1].count == 2 else { continue }
                status.changes.append(GitFileChange(path: String(p[10]), index: p[1].first!, worktree: p[1].last!, kind: .conflicted))
            case "?":
                status.changes.append(GitFileChange(path: String(record.dropFirst(2)), index: ".", worktree: "?", kind: .untracked))
            case "!":
                status.changes.append(GitFileChange(path: String(record.dropFirst(2)), index: ".", worktree: "!", kind: .ignored))
            default:
                continue
            }
        }
        return status
    }
}

/// Author of commits (`user.name` / `user.email`).
public struct GitIdentity: Sendable, Hashable, Codable {
    public var name: String
    public var email: String

    public init(name: String, email: String) {
        self.name = name
        self.email = email
    }

    public var isComplete: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && email.contains("@")
    }
}
