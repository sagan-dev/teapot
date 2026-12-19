import SwiftUI
import TeapotCore

// A literal secret typed or pasted into an OAuth 1.0a / SigV4 secret field is not written into
// the .http file. The field offers "Move to secrets": the value goes to the selected
// environment's secrets (Keychain, else the private env file, M4) and the request gets
// `{{name}}`. Writing the literal into the file is a separate, explicit choice.

struct AuthSecretDraft: Identifiable, Hashable {
    var key: String
    var label: String
    var value: String
    var name: String
    var location: EnvironmentStore.Location
    /// With the private env file in a git folder that does not ignore it: add it to .gitignore
    /// first (as the New API wizard does).
    var addToGitignore = true
    var id: String { key }
}

extension Workspace {
    /// The environment that receives moved secrets: the selected one, else the shared values.
    var secretEnvironment: String { selectedEnvironment ?? EnvironmentSet.sharedKey }

    func authSecretDraft(_ field: AuthSecrets.Field, value: String) -> AuthSecretDraft {
        let env = secretEnvironment
        let existing = envStore(for: env).variables(for: env, secrets: secrets)
        return AuthSecretDraft(key: field.key, label: field.label, value: value,
                               name: AuthSecrets.uniqueName(field.suggestedName, value: value, existing: existing),
                               location: .keychain(synchronizable: false))
    }

    /// The folder is a git repository whose .gitignore does not list the private env file.
    var privateEnvFileNotIgnored: Bool {
        guard let folder = folderURL, FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git").path) else { return false }
        let text = (try? String(contentsOf: folder.appendingPathComponent(".gitignore"), encoding: .utf8)) ?? ""
        return !GitIgnore.covers(fileName: EnvironmentSet.privateFileName, in: text)
    }

    func ignorePrivateEnvFile() throws {
        guard let folder = folderURL else { return }
        let url = folder.appendingPathComponent(".gitignore")
        let current = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let updated = GitIgnore.appending([EnvironmentSet.privateFileName], to: current)
        if updated != current { try updated.write(to: url, atomically: true, encoding: .utf8) }
    }

    /// Moves the value into the secrets and points the field at `{{name}}`, as one transaction
    /// (`AuthSecrets.move`): the new text is made in memory, the secret stored, the env files
    /// and then the .http file saved. A failure anywhere puts everything back and is returned
    /// as the error message, so success is reported only once the file is written.
    /// Returns an error (nothing changed), or nil and a warning when the same value is still
    /// written as plain text somewhere (the name already held it there).
    func moveAuthSecret(_ draft: AuthSecretDraft, ref: RequestReference) -> (error: String?, warning: String?) {
        guard !isTemplates else { return ("Templates are read-only. Use in This Folder or Copy to Folder to change them.", nil) }
        guard let (file, request) = card(ref) else { return ("The request is no longer in the file.", nil) }
        let name = draft.name.trimmingCharacters(in: .whitespaces)
        let env = secretEnvironment
        if draft.location == .privateFile, draft.addToGitignore, privateEnvFileNotIgnored {
            do { try ignorePrivateEnvFile() } catch { return ("Could not add \(EnvironmentSet.privateFileName) to .gitignore: \(error.localizedDescription)", nil) }
        }
        var store = envStore(for: env)
        let oldText = file.text
        let moved: AuthSecrets.Moved
        do {
            moved = try AuthSecrets.move(value: draft.value, key: draft.key, name: name, env: env, location: draft.location,
                                     requestIndex: request.index, in: oldText, alsoDefined: file.parsed.variables,
                                     store: &store, secrets: secrets,
                                     saveStore: { try envScopes.save($0) },
                                     writeFile: { newText in
                                         file.text = newText
                                         do { try file.save() } catch { file.text = oldText; throw error }
                                     })
        } catch {
            rebuildEnvChain()
            refreshEnvironmentValues()
            return (String(describing: error), nil)
        }
        rebuildEnvChain()
        variablesError = nil
        refreshEnvironmentValues()
        configureAuth()
        guard !moved.stillPlainIn.isEmpty else { return (nil, nil) }
        return (nil, "The request now uses {{\(name)}}, but that value is still plain text in \(moved.stillPlainIn.joined(separator: " and ")). Move it to the Keychain in Variables.")
    }
}

/// The proposal under a secret field: name, where it is kept, Move (default) / Write into file / Cancel.
struct AuthSecretProposal: View {
    @Environment(Workspace.self) private var workspace
    @Binding var draft: AuthSecretDraft
    let move: () -> Void
    let keepInFile: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text("\(draft.label) is a secret written as plain text. Keep it in the secrets of \(environmentName) and put {{\(draft.name)}} in the .http file instead.")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "key.fill").foregroundStyle(.orange)
            }
            .font(.callout)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { nameField; locationPicker; Spacer(minLength: 0) }
                VStack(alignment: .leading, spacing: 8) { nameField; locationPicker }
            }
            if draft.location == .privateFile, workspace.privateEnvFileNotIgnored {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Add \(EnvironmentSet.privateFileName) to .gitignore", isOn: $draft.addToGitignore)
                        .font(.callout)
                    if !draft.addToGitignore {
                        Label("This folder is a git repository and the private env file is not ignored: the secret could be committed.",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack(spacing: 10) {
                Button("Move to secrets", action: move)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!AuthSecrets.isValidName(draft.name.trimmingCharacters(in: .whitespaces)))
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Spacer(minLength: 0)
                Button("Write into the .http file", action: keepInFile)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("The value is saved as plain text in the request and goes wherever the file goes (git).")
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.35)))
    }

    private var environmentName: String {
        workspace.selectedEnvironment.map { "“\($0)”" } ?? "the shared environment"
    }

    private var nameField: some View {
        HStack(spacing: 6) {
            Text("Name").font(.callout).foregroundStyle(.secondary)
            TextField("Variable name", text: $draft.name)
                .font(.system(.callout, design: .monospaced))
                .codeInput(ascii: true)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 140, maxWidth: 220)
                .labelsHidden()
        }
    }

    private var locationPicker: some View {
        Picker("Kept in", selection: $draft.location) {
            Text("Keychain").tag(EnvironmentStore.Location.keychain(synchronizable: false))
            Text("iCloud Keychain").tag(EnvironmentStore.Location.keychain(synchronizable: true))
            Text("Private env file").tag(EnvironmentStore.Location.privateFile)
        }
        .pickerStyle(.menu)
        .fixedSize()
    }
}

/// Under a secret field whose value is already plain text in the file.
struct AuthSecretInFileNote: View {
    let label: String
    let move: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text("\(label) is plain text in the .http file.").font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button("Move to secrets…", action: move).buttonStyle(.borderless).font(.caption)
        }
    }
}

/// A secret field: dots while typing, the value shown only while the eye is held. It commits on
/// Return or when it loses focus, never when it goes away (so Cancel does not bring the
/// proposal back, and a half-typed secret is not written when the tab closes).
struct SecretCommitField: View {
    let title: String
    let value: String
    let onCommit: (String) -> Void
    @State private var draft = ""
    @State private var revealing = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if revealing {
                    TextField(title, text: $draft)
                } else {
                    SecureField(title, text: $draft)
                }
            }
            .focused($focused)
            // Return commits and leaves the field, so the next Return reaches the proposal's
            // default button (Move to secrets) and Esc its Cancel.
            .onSubmit { commit(); focused = false }
            .font(.system(.callout, design: .monospaced))
            .codeInput(ascii: true)
            .labelsHidden()
            Image(systemName: revealing ? "eye" : "eye.slash")
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
                .onLongPressGesture(minimumDuration: 0, maximumDistance: 40, perform: {}, onPressingChanged: { revealing = $0 })
                .accessibilityLabel("Show \(title) while pressed")
                .help("Hold to show the value")
        }
        .onAppear { draft = value }
        .onChange(of: value) { _, v in if !focused { draft = v }; committed = nil }
        .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
        .onChange(of: draft) { _, _ in committed = nil }
    }

    /// The text last handed over: leaving the field right after Return does not commit it twice.
    @State private var committed: String?

    private func commit() {
        guard draft != value, draft != committed else { return }
        committed = draft
        onCommit(draft)
    }
}
