import SwiftUI
import TeapotCore

// M13: "expired token" chip next to the request, before it is sent: a JWT of the request is
// past its `exp`, or the last answer to it was 401. Re-run gets a fresh token (the request whose
// response handler sets it, or a refresh of the auth profile) and sends the request again.

extension Workspace {
    func expiredToken(_ request: HTTPRequestDefinition, in file: HTTPFileDocument) -> ExpiredToken.Finding? {
        let _ = obtainedTokens  // globals are not observable; their edits nudge this
        let env = selectedEnvironment ?? ""
        let key = RowKey(url: file.url, index: request.index)
        // A 401 counts only in the environment it was answered in.
        let last = lastRunEnvironments[key] == env ? lastRuns[key]?.response?.statusCode : nil
        var resolver = resolver
        resolver.layers.insert(file.parsed.variables, at: 0)
        let r = resolver
        guard let finding = ExpiredToken.check(request: request, in: file.parsed, tokens: outgoingJWTs(request, in: file), lastStatus: last,
                                               resolve: { name in
                                                   let v = r.resolve("{{\(name)}}").text
                                                   return v == "{{\(name)}}" ? nil : v
                                               }) else { return nil }
        // A token produced in another environment: no chip (re-running its login here could hit prod).
        if case .rerun(let index, _, _, _, _)? = finding.fix, let producedIn = lastRunEnvironments[RowKey(url: file.url, index: index)],
           producedIn != env {
            return nil
        }
        return finding
    }

    /// Gets a fresh token as `fix` says, then sends `request` (both exchanges in the results).
    func rerunWithFreshToken(_ request: HTTPRequestDefinition, in file: HTTPFileDocument, fix: ExpiredToken.Fix) {
        file.saveNow()
        tokenRerunError = nil
        lastOperationKey = nil
        let fileURL = file.url
        let parsed = file.parsed
        let manager = authManager
        let producer: HTTPRequestDefinition?
        let profile: String?
        let title: String
        switch fix {
        case .rerun(let index, let name, _, _, _):
            producer = parsed.requests[safeIndex: index]
            profile = nil
            title = "\(name) → \(request.displayName)"
        case .refreshProfile(let id):
            producer = nil
            profile = id
            title = "\(request.method) \(request.displayName) · fresh \(id) token"
        }
        startDetached(title: title, runAll: true, file: parsed, fileName: file.name, baseDirectory: fileURL.deletingLastPathComponent(),
                      item: { .request(fileURL, $0.requestIndex) }) { [weak self] runner, context, onResult in
            if let profile {
                do {
                    _ = try await manager.refresh(profile)
                } catch {
                    do {
                        _ = try await manager.signIn(profile)
                    } catch {
                        let message = "Could not get a fresh \(profile) token: \(error.localizedDescription)"
                        await MainActor.run { self?.tokenRerunError = message }
                        await self?.refreshAuthStatuses()
                        return []
                    }
                }
                await self?.refreshAuthStatuses()
            }
            var results: [ExchangeResult] = []
            if let producer {
                results += await runner.run(producer, context: context, onResult: onResult)
                guard results.allSatisfy(\.isSuccess) else { return results }
            }
            return results + (await runner.run(request, context: context, onResult: onResult))
        }
    }
}

/// The chip: "Token expired 12 min ago · Re-run Sign in".
struct ExpiredTokenChip: View {
    @Environment(Workspace.self) private var workspace
    let file: HTTPFileDocument
    let request: HTTPRequestDefinition
    @State private var confirming: ExpiredToken.Fix?

    var body: some View {
        SwiftUI.TimelineView(.periodic(from: .now, by: 30)) { context in
            if let finding = workspace.expiredToken(request, in: file) {
                VStack(alignment: .leading, spacing: 4) {
                    chip(finding, now: context.date)
                    if let error = workspace.tokenRerunError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .confirmationDialog(confirming.map(Self.confirmTitle) ?? "", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible) {
            Button("Run Both") {
                if let fix = confirming { workspace.rerunWithFreshToken(request, in: file, fix: fix) }
                confirming = nil
            }
            Button("Cancel", role: .cancel) { confirming = nil }
        } message: {
            Text("It is not a GET or a sign-in, so it may change data on the server (\(workspace.selectedEnvironment ?? "no environment")).")
        }
    }

    private func chip(_ finding: ExpiredToken.Finding, now: Date) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "clock.badge.exclamationmark.fill").foregroundStyle(.red)
            Text(finding.title(now: now)).lineLimit(1)
            if let v = finding.variable {
                Text("{{\(v)}}").font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if let fix = finding.fix {
                Button {
                    if fix.needsConfirmation { confirming = fix } else { workspace.rerunWithFreshToken(request, in: file, fix: fix) }
                } label: {
                    Label(Self.buttonTitle(fix), systemImage: "arrow.clockwise").lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.borderless)
                .fontWeight(.semibold)
                .disabled(workspace.isRunning)
                .help(Self.help(fix))
            } else {
                Text("Update it in the environment").font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.red.opacity(0.09), in: .capsule)
        .accessibilityElement(children: .contain)
    }

    /// "Re-run POST {{host}}/login": the request that runs first, by method and URL.
    static func buttonTitle(_ fix: ExpiredToken.Fix) -> String {
        switch fix {
        case .rerun(_, _, _, let method, let url): "Re-run \(method) \(url)"
        case .refreshProfile: "Refresh & Re-run"
        }
    }

    static func confirmTitle(_ fix: ExpiredToken.Fix) -> String {
        guard case .rerun(_, let name, _, let method, let url) = fix else { return "" }
        return "Run “\(name)” (\(method) \(url)) first?"
    }

    static func help(_ fix: ExpiredToken.Fix) -> String {
        switch fix {
        case .rerun(_, let name, let v, _, _): "Runs \"\(name)\" (its response handler sets {{\(v)}}), then sends this request again"
        case .refreshProfile(let id): "Refreshes the \(id) token (or signs in), then sends this request again"
        }
    }
}
