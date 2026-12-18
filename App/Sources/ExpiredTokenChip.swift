import SwiftUI
import TeapotCore

// M13: "expired token" chip next to the request, before it is sent: a JWT of the request is
// past its `exp`, or the last answer to it was 401. Re-run gets a fresh token (the request whose
// response handler sets it, or a refresh of the auth profile) and sends the request again.

extension Workspace {
    func expiredToken(_ request: HTTPRequestDefinition, in file: HTTPFileDocument) -> ExpiredToken.Finding? {
        let last = lastRuns[RowKey(url: file.url, index: request.index)]?.response?.statusCode
        return ExpiredToken.check(request: request, in: file.parsed, tokens: outgoingJWTs(request, in: file), lastStatus: last)
    }

    /// Gets a fresh token as `fix` says, then sends `request` (both exchanges in the results).
    func rerunWithFreshToken(_ request: HTTPRequestDefinition, in file: HTTPFileDocument, fix: ExpiredToken.Fix) {
        file.saveNow()
        lastOperationKey = nil
        let fileURL = file.url
        let parsed = file.parsed
        let manager = authManager
        let producer: HTTPRequestDefinition?
        let profile: String?
        let title: String
        switch fix {
        case .rerun(let index, let name, _):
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
                    _ = try? await manager.signIn(profile)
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

    var body: some View {
        SwiftUI.TimelineView(.periodic(from: .now, by: 30)) { context in
            if let finding = workspace.expiredToken(request, in: file) {
                HStack(spacing: 8) {
                    Image(systemName: "clock.badge.exclamationmark.fill").foregroundStyle(.red)
                    Text(finding.title(now: context.date)).lineLimit(1)
                    if let v = finding.variable {
                        Text("{{\(v)}}").font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if let fix = finding.fix {
                        Button {
                            workspace.rerunWithFreshToken(request, in: file, fix: fix)
                        } label: {
                            Label(Self.buttonTitle(fix), systemImage: "arrow.clockwise")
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
        }
    }

    static func buttonTitle(_ fix: ExpiredToken.Fix) -> String {
        switch fix {
        case .rerun(_, let name, _): "Re-run \(name)"
        case .refreshProfile: "Refresh & Re-run"
        }
    }

    static func help(_ fix: ExpiredToken.Fix) -> String {
        switch fix {
        case .rerun(_, let name, let v): "Runs \"\(name)\" (its response handler sets {{\(v)}}), then sends this request again"
        case .refreshProfile(let id): "Refreshes the \(id) token (or signs in), then sends this request again"
        }
    }
}
