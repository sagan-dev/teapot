import AppKit
import SwiftUI
import TeapotCore

/// Source Control window: changed files (staged / changes / secrets), the diff of the selected
/// file and the commit box. Commit only — pushing is left to your usual git tool.
struct GitView: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        let git = workspace.git
        Group {
            switch git.state {
            case .idle, .loading:
                if workspace.folderURL == nil {
                    ContentUnavailableView("No folder", systemImage: "folder", description: Text("Open a folder first."))
                } else {
                    ProgressView("Reading the repository…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .notARepository:
                ContentUnavailableView {
                    Label("Not a git repository", systemImage: "arrow.triangle.branch")
                } description: {
                    Text("The opened folder is not inside a git repository. Run `git init` in Terminal to start one; Teapot only commits, it does not create, clone or push repositories.")
                }
            case .unavailable(let detail):
                ContentUnavailableView {
                    Label("Git is not available", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(detail).textSelection(.enabled)
                    Text("Install the Xcode Command Line Tools (`xcode-select --install`).")
                }
            case .ready:
                HSplitView {
                    ChangesColumn()
                        .frame(minWidth: 300, idealWidth: 360, maxWidth: 520)
                    DiffColumn()
                        .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(minWidth: 820, minHeight: 480)
        .navigationTitle("Source Control")
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItem {
                Button("Refresh", systemImage: "arrow.clockwise") { git.refreshSoon(delay: 0) }
                    .help("Read git status again")
            }
        }
        .task { git.refreshSoon(delay: 0) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            git.refreshSoon(delay: 0)
        }
    }

    private var subtitle: String {
        let git = workspace.git
        guard let status = git.status else { return workspace.folderURL?.lastPathComponent ?? "" }
        var parts = [status.branch ?? "detached HEAD"]
        if status.ahead > 0 { parts.append("↑\(status.ahead)") }
        if status.behind > 0 { parts.append("↓\(status.behind)") }
        if status.isInitialCommit { parts.append("no commits yet") }
        return parts.joined(separator: " ")
    }
}

// MARK: - Changes and commit

private struct ChangesColumn: View {
    @Environment(Workspace.self) private var workspace
    @State private var confirmSecret: GitFileChange?

    var body: some View {
        let git = workspace.git
        VStack(spacing: 0) {
            List(selection: Binding(get: { git.selection }, set: { sel in
                if let sel, let change = git.changes.first(where: { $0.path == sel.path }) { git.select(change, staged: sel.staged) }
            })) {
                if !git.stagedSecrets.isEmpty {
                    Section {
                        Label("Secret files are staged — the commit is refused until they are unstaged.", systemImage: "lock.trianglebadge.exclamationmark")
                            .foregroundStyle(.red)
                            .font(.callout)
                        Button("Unstage Secret Files") { git.unstage(git.stagedSecrets) }
                    }
                }
                Section {
                    ForEach(git.staged) { change in
                        row(change, staged: true)
                    }
                } header: {
                    sectionHeader("Staged Changes", count: git.staged.count) {
                        Button("Unstage All") { git.unstage(git.staged) }.disabled(git.staged.isEmpty)
                    }
                }
                Section {
                    ForEach(git.unstaged) { change in
                        row(change, staged: false)
                    }
                    if git.unstaged.isEmpty {
                        Text("No other changes").foregroundStyle(.tertiary)
                    }
                } header: {
                    sectionHeader("Changes", count: git.unstaged.count) {
                        Button("Stage All") { git.stage(git.unstaged) }.disabled(git.unstaged.isEmpty)
                    }
                }
                if !git.excluded.isEmpty {
                    Section {
                        ForEach(git.excluded) { change in
                            secretRow(change)
                        }
                        Button("Add All to .gitignore") { git.ignore(git.excluded.filter { $0.kind == .untracked }) }
                            .disabled(!git.excluded.contains { $0.kind == .untracked })
                    } header: {
                        sectionHeader("Excluded — Secrets", count: git.excluded.count) { EmptyView() }
                    } footer: {
                        Text("Private env files, cookies and keys are never staged by Stage All and a commit containing them is refused.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.sidebar)
            Divider()
            CommitBox()
        }
        .alert("Stage a secret file?", isPresented: Binding(get: { confirmSecret != nil }, set: { if !$0 { confirmSecret = nil } }),
               presenting: confirmSecret) { change in
            Button("Stage Anyway", role: .destructive) { git.stageSecret(change) }
            Button("Cancel", role: .cancel) {}
        } message: { change in
            Text("\(git.displayPath(change.path)) looks like it contains secrets. Teapot will still refuse to commit it; use git in Terminal if you really mean to.")
        }
    }

    private func sectionHeader<Actions: View>(_ title: String, count: Int, @ViewBuilder actions: () -> Actions) -> some View {
        HStack {
            Text(title)
            Text("\(count)").foregroundStyle(.tertiary).monospacedDigit()
            Spacer()
            actions()
                .buttonStyle(.borderless)
                .font(.caption)
        }
    }

    private func row(_ change: GitFileChange, staged: Bool) -> some View {
        let git = workspace.git
        return HStack(spacing: 8) {
            Image(systemName: icon(for: change))
                .foregroundStyle(.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(change.fileName).lineLimit(1)
                let dir = (git.displayPath(change.path) as NSString).deletingLastPathComponent
                if !dir.isEmpty || change.originalPath != nil {
                    Text(change.originalPath.map { "← " + git.displayPath($0) } ?? dir)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
            }
            Spacer(minLength: 4)
            if git.isSensitive(change) {
                Image(systemName: "lock.fill").foregroundStyle(.red).help(GitSafety.sensitivity(of: change.path)?.reason ?? "")
            }
            Text(staged ? String(change.index) : change.badge)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(badgeColor(staged ? String(change.index) : change.badge))
                .help(change.summary)
            Button {
                staged ? git.unstage([change]) : git.stage([change])
            } label: {
                Image(systemName: staged ? "minus.circle" : "plus.circle")
            }
            .buttonStyle(.borderless)
            .help(staged ? "Unstage" : "Stage")
        }
        .tag(GitModel.Selection(path: change.path, staged: staged))
        .contextMenu {
            Button(staged ? "Unstage" : "Stage") { staged ? git.unstage([change]) : git.stage([change]) }
            if let folder = git.repository?.root {
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder.appendingPathComponent(change.path)]) }
            }
        }
    }

    private func secretRow(_ change: GitFileChange) -> some View {
        let git = workspace.git
        let info = GitSafety.sensitivity(of: change.path)
        return HStack(spacing: 8) {
            Image(systemName: "lock.fill").foregroundStyle(.red).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(git.displayPath(change.path)).lineLimit(1)
                Text(change.kind == .untracked ? (info?.reason ?? "") + " · not tracked" : (info?.reason ?? "") + " · TRACKED by git")
                    .font(.caption)
                    .foregroundStyle(change.kind == .untracked ? Color.secondary : Color.red)
            }
            Spacer(minLength: 4)
            if change.kind == .untracked {
                Button("Ignore") { git.ignore([change]) }
                    .controlSize(.small)
                    .help("Add \(info?.ignorePattern ?? "") to .gitignore")
            } else {
                Button("Stop Tracking") { git.stopTracking(change) }
                    .controlSize(.small)
                    .help("git rm --cached: keep the file on disk, remove it from the next commit; then add it to .gitignore")
            }
        }
        .tag(GitModel.Selection(path: change.path, staged: false))
        .contextMenu {
            Button("Stage Anyway…") { confirmSecret = change }
        }
    }

    private func icon(for change: GitFileChange) -> String {
        switch GitSafety.kind(of: change.path) {
        case .request: "doc.text"
        case .environment: "curlybraces.square"
        case .teapot: "cup.and.saucer"
        case .data: "tablecells"
        case .other: "doc"
        }
    }

    private func badgeColor(_ badge: String) -> Color {
        switch badge {
        case "A", "?": Theme.statusColor(200)
        case "D": Theme.statusColor(500)
        case "U": .orange
        default: Color(nsColor: Theme.variable)
        }
    }
}

private struct CommitBox: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        @Bindable var git = workspace.git
        VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: $git.message)
                .font(.system(size: 12.5))
                .frame(height: 74)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(.background.secondary, in: .rect(cornerRadius: 6))
                .overlay(alignment: .topLeading) {
                    if git.message.isEmpty {
                        Text("Commit message").foregroundStyle(.tertiary).padding(.horizontal, 9).padding(.vertical, 4)
                            .allowsHitTesting(false)
                    }
                }
            if let identity = git.identity {
                Label("\(identity.name) <\(identity.email)>", systemImage: "person.crop.circle")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .help("Author from the repository's git config")
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Author (the sandboxed app cannot read ~/.gitconfig)").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        TextField("Name", text: $git.authorName)
                        TextField("Email", text: $git.authorEmail)
                    }
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    Toggle("Save in this repository (git config user.name / user.email)", isOn: $git.saveIdentityInRepository)
                        .toggleStyle(.checkbox).controlSize(.small)
                }
            }
            if !git.findings.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Label("Possible secrets in the staged changes", systemImage: "exclamationmark.shield.fill")
                        .foregroundStyle(.orange).font(.callout.weight(.semibold))
                    ForEach(git.findings, id: \.self) { f in
                        Text("\(f.kind) in \(git.displayPath(f.path)): \(f.preview)").font(.caption.monospaced())
                    }
                    HStack {
                        Button("Commit Anyway", role: .destructive) { git.commit(confirmed: true) }
                        Button("Cancel") { git.findings = [] }
                    }
                    .controlSize(.small)
                }
            }
            if let error = git.error {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled).lineLimit(4)
            }
            HStack {
                if let last = git.lastCommit {
                    Label(last, systemImage: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(Theme.statusColor(200)).lineLimit(1)
                }
                Spacer()
                if git.isBusy { ProgressView().controlSize(.small) }
                Button("Commit \(git.staged.count) File\(git.staged.count == 1 ? "" : "s")") { git.commit() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!git.canCommit)
                    .help("Commit the staged changes (⌘↩). Nothing is pushed.")
            }
        }
        .padding(12)
    }
}

// MARK: - Diff

private struct DiffColumn: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        let git = workspace.git
        if let diff = git.diff {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text(git.displayPath(diff.path)).font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                    if let from = diff.renamedFrom { Text("← \(git.displayPath(from))").foregroundStyle(.secondary) }
                    if diff.isNew { Text("new file").foregroundStyle(Theme.statusColor(200)) }
                    if diff.isDeleted { Text("deleted").foregroundStyle(Theme.statusColor(500)) }
                    Spacer()
                    Text("+\(diff.additions)").foregroundStyle(Theme.statusColor(200)).monospacedDigit()
                    Text("−\(diff.deletions)").foregroundStyle(Theme.statusColor(500)).monospacedDigit()
                    if let sel = git.selection { Text(sel.staged ? "Staged" : "Working tree").foregroundStyle(.secondary) }
                }
                .font(.callout)
                .padding(.horizontal, 14)
                .frame(height: 36)
                Divider()
                if diff.isBinary {
                    ContentUnavailableView("Binary file", systemImage: "doc.zipper")
                } else if diff.hunks.isEmpty {
                    ContentUnavailableView("No text changes", systemImage: "doc", description: Text("Only the file mode or name changed."))
                } else {
                    DiffLines(diff: diff)
                }
            }
        } else {
            ContentUnavailableView("Select a file", systemImage: "plusminus", description: Text("Its changes appear here."))
        }
    }
}

private struct DiffLines: View {
    let diff: GitFileDiff

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(diff.hunks.enumerated()), id: \.offset) { _, hunk in
                    Text(hunk.header)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 3)
                        .padding(.leading, 96)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: Theme.variable).opacity(0.08))
                    ForEach(Array(hunk.lines.enumerated()), id: \.offset) { _, line in
                        lineView(line)
                    }
                }
            }
            .font(.system(size: 12, design: .monospaced))
            .textSelection(.enabled)
            .frame(minWidth: 600, alignment: .leading)
        }
    }

    private func lineView(_ line: GitDiffLine) -> some View {
        let (marker, tint): (String, Color?) = switch line.kind {
        case .added: ("+", Theme.statusColor(200))
        case .removed: ("−", Theme.statusColor(500))
        case .context: (" ", nil)
        case .noNewline: ("\\", nil)
        }
        return HStack(spacing: 0) {
            Text(line.oldLine.map(String.init) ?? "").frame(width: 40, alignment: .trailing).foregroundStyle(.tertiary)
            Text(line.newLine.map(String.init) ?? "").frame(width: 40, alignment: .trailing).foregroundStyle(.tertiary)
            Text(marker).frame(width: 16).foregroundStyle(tint ?? .secondary)
            Text(line.text.isEmpty ? " " : line.text)
                .foregroundStyle(line.kind == .noNewline ? Color.secondary : Color.primary)
                .italic(line.kind == .noNewline)
                .fixedSize()
            Spacer(minLength: 0)
        }
        .padding(.vertical, 1)
        .background((tint ?? .clear).opacity(0.12))
    }
}
