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

    /// Stores the value, then points the field at `{{name}}`. Returns an error message; on an
    /// error nothing is written into the .http file.
    func moveAuthSecret(_ draft: AuthSecretDraft, auth: RequestAuth, headers: [RequestForm.Field],
                        request: HTTPRequestDefinition, ref: RequestReference) -> String? {
        let name = draft.name.trimmingCharacters(in: .whitespaces)
        guard AuthSecrets.isValidName(name) else { return "“\(name)” is not a variable name" }
        guard draft.location != .publicFile else { return "Secrets do not go into the shared env file" }
        let env = secretEnvironment
        mutateEnvironments(env: env) { try $0.set(draft.value, name: name, env: env, location: draft.location, secrets: secrets) }
        if let variablesError { return variablesError }
        let target = AuthSecrets.referencing(auth, key: draft.key, name: name)
        return applyForm(target.edits(from: headers, tags: request.tags), to: ref)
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
