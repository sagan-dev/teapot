import SwiftUI
import TeapotCore

// M13: the request's Auth tab (Figma "Request – Auth"): the type, the scheme in effect with its
// session and what is sent (masked), and the security of the OpenAPI operation the request
// matches. Every change is a minimal edit of the request's text (`RequestAuth.edits`).

/// The OpenAPI operation a `.http` request matches (method and path), in a loaded collection.
struct RequestOperationMatch {
    let collection: APICollection
    let document: OpenAPIDocument
    let operation: OpenAPIOperation
}

extension Workspace {
    /// M14: the operation the request sends in its folder's spec; else (a URL that only matches
    /// once resolved) the best match over the specs that apply to the file's folder.
    func operationMatch(for request: HTTPRequestDefinition, in file: HTTPFileDocument? = nil) -> RequestOperationMatch? {
        if let file, let linked = linkedOperation(request, in: file) {
            return RequestOperationMatch(collection: linked.collection, document: linked.document, operation: linked.operation)
        }
        let url = resolver.resolve(request.url).text
        let applicable = file.map { f in Set(TreeFolder.chain(treeFolder(of: f)).flatMap { specs(attachedTo: $0).map(\.id) }) }
        var best: (match: RequestOperationMatch, score: Int)?
        for c in collections where applicable?.contains(c.id) ?? true {
            guard let doc = c.document, let m = OperationMatcher.match(method: request.method, url: url, in: doc.operations) else { continue }
            if best == nil || m.score > best!.score {
                best = (RequestOperationMatch(collection: c, document: doc, operation: m.operation), m.score)
            }
        }
        return best?.match
    }

    /// What the request sends, for the operation's security requirements.
    func securityCredential(_ auth: RequestAuth, request: HTTPRequestDefinition, file: HTTPFileDocument,
                            match: RequestOperationMatch) -> SecurityCredential {
        let collectionProfile = settings(for: match.collection).authProfile
        switch auth {
        case .profile(let id):
            let status = authStatuses.first { $0.id == id }
            let token = status?.token?.accessToken ?? status?.config.mockToken
            let schemes = ProfileSchemeMatcher.schemes(in: match.document, profileID: id, config: status?.config,
                                                       accessToken: token, collectionProfile: collectionProfile)
            let summary = status.map { AuthSessionSummary(state: $0.state, config: $0.config, token: $0.token, environment: nil) }
            let known = status?.token != nil || status?.state == .mock
            return SecurityCredential(auth, oauthSchemes: schemes.union(collectionProfile == id ? [id] : []),
                                      grantedScopes: known ? Set(summary?.grantedScopes ?? []) : nil)
        case .bearer(let value):
            // A typed token: its issuer and scopes when it is a JWT.
            let token = resolver.resolve(knownAuthTokens(in: value)).text
            let jwt = try? JWT(token)
            let schemes = jwt == nil ? [] : ProfileSchemeMatcher.schemes(in: match.document, profileID: nil, config: nil,
                                                                         accessToken: token, collectionProfile: nil)
            return SecurityCredential(auth, oauthSchemes: schemes,
                                      grantedScopes: jwt.map { _ in Set(AuthSessionSummary.scopes(scope: nil, accessToken: token)) })
        default:
            return SecurityCredential(auth)
        }
    }
}

struct AuthTab: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.openTool) private var openTool
    let file: HTTPFileDocument
    let request: HTTPRequestDefinition
    let ref: RequestReference
    @State private var error: String?
    /// A literal typed into a secret field, waiting for "Move to secrets" (not yet in the file).
    @State private var secretDraft: AuthSecretDraft?
    /// Bumped on Cancel so the field shows the file's value again.
    @State private var fieldReset = 0

    var body: some View {
        let headers = RequestForm(text: file.text, requestIndex: request.index)?.headers ?? []
        let auth = RequestAuth(headers: headers, tags: request.tags)
        let match = workspace.operationMatch(for: request, in: file)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
                }
                typeRow(auth, headers, match: match)
                #if DEBUG
                    .onChange(of: secretDraft, initial: true) { _, d in DebugProbe.secretProposal = d?.key }
                #endif
                schemeCard(auth, headers, match: match)
                if let match {
                    OperationSecuritySection(match: match, auth: auth,
                                             credential: workspace.securityCredential(auth, request: request, file: file, match: match),
                                             use: { use($0, headers) })
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Type

    private func typeRow(_ auth: RequestAuth, _ headers: [RequestForm.Field], match: RequestOperationMatch?) -> some View {
        HStack(spacing: 10) {
            Text("Type").font(.callout).foregroundStyle(.secondary)
            if case .readOnly(let what) = auth {
                Text(what).font(.callout)
            } else {
                Picker("Type", selection: Binding(get: { auth.kind ?? RequestAuth.Kind.none }, set: { set(switching(auth, to: $0), headers) })) {
                    ForEach(RequestAuth.Kind.allCases) { kind in
                        Text(label(kind, match: match)).tag(kind)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }
            Spacer(minLength: 12)
            ViewThatFits(in: .horizontal) {
                Text("No auth · Bearer · API key · Basic · Digest · OAuth 1.0a · OAuth 2.0 · OpenID Connect · AWS SigV4")
                Text("No auth · Bearer · API key · Basic · OAuth 2.0 · OpenID Connect")
                Text("")
            }
            .font(.caption)
            .foregroundStyle(.tertiary)
            .lineLimit(1)
        }
    }

    private func label(_ kind: RequestAuth.Kind, match: RequestOperationMatch?) -> String {
        guard kind == .none else { return kind.rawValue }
        return match == nil ? "Inherit from folder/profile" : "Inherit from folder spec"
    }

    /// The new auth of another type, keeping what carries over (a token stays a token).
    private func switching(_ current: RequestAuth, to kind: RequestAuth.Kind) -> RequestAuth {
        switch kind {
        case .none: return .none
        case .disabled: return .disabled
        case .bearer:
            if case .bearer = current { return current }
            return .bearer(token: "{{token}}")
        case .basic: return .basic(username: "{{username}}", password: "{{password}}")
        case .digest: return .digest(username: "{{username}}", password: "{{password}}")
        case .apiKey: return .apiKey(header: "X-API-Key", value: "{{apiKey}}")
        case .profile:
            if case .profile = current { return current }
            return .profile(id: workspace.authStatuses.first?.id ?? "default")
        case .oauth1:
            if case .oauth1 = current { return current }
            return RequestAuth.oauth1Template
        case .awsSigV4:
            if case .awsSigV4 = current { return current }
            return RequestAuth.sigV4Template
        }
    }

    // MARK: Scheme card

    @ViewBuilder
    private func schemeCard(_ auth: RequestAuth, _ headers: [RequestForm.Field], match: RequestOperationMatch?) -> some View {
        switch auth {
        case .profile(let id):
            ActiveProfileCard(id: id, auth: auth, select: { set(.profile(id: $0), headers) }, openProfiles: { openTool(id: "auth") })
        case .none:
            AuthCard {
                Text("Nothing is added when this request is sent: a .http request sends only the auth written in it (as in JetBrains).")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let match, let profile = workspace.settings(for: match.collection).authProfile {
                    HStack(spacing: 8) {
                        Text("\(match.collection.name) uses").font(.callout).foregroundStyle(.secondary)
                        Text(profile).font(.system(.callout, design: .monospaced).weight(.bold)).foregroundStyle(AuthStyle.schemeName)
                        Spacer()
                        Button("Use \(profile)") { set(.profile(id: profile), headers) }
                            .buttonStyle(.borderless).foregroundStyle(.tint)
                    }
                }
                SentAs(auth: auth)
            }
        case .disabled:
            AuthCard {
                Text("No auth: the request has # @no-auth (a comment to JetBrains) and sends no Authorization.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        case .readOnly(let what):
            AuthCard {
                Text("Set up with \(what), which this tab does not rewrite.").font(.callout).foregroundStyle(.secondary)
                EditInHTTPButton(line: request.requestLineRange.startLine)
            }
        case .bearer(let token):
            AuthCard(title: "Bearer token") {
                field("Token", token) { set(.bearer(token: $0), headers) }
                SentAs(auth: auth)
            }
        case .basic(let u, let p):
            AuthCard(title: "Basic", subtitle: "Written as Authorization: Basic user password; encoded when sent.") {
                field("Username", u) { set(.basic(username: $0, password: p), headers) }
                field("Password", p) { set(.basic(username: u, password: $0), headers) }
                SentAs(auth: auth)
            }
        case .digest(let u, let p):
            AuthCard(title: "Digest", subtitle: "The first 401 challenge is answered when sent.") {
                field("Username", u) { set(.digest(username: $0, password: p), headers) }
                field("Password", p) { set(.digest(username: u, password: $0), headers) }
                SentAs(auth: auth)
            }
        case .apiKey(let h, let v):
            AuthCard(title: "API key") {
                field("Header", h) { set(.apiKey(header: $0, value: v), headers) }
                field("Value", v) { set(.apiKey(header: h, value: $0), headers) }
                SentAs(auth: auth)
            }
        case .oauth1(let p):
            AuthCard(title: "OAuth 1.0a", subtitle: "# @oauth1 (Teapot): signed when sent. JetBrains sends the request unsigned.") {
                let make = { (q: [AuthTagPair]) in RequestAuth.oauth1(q) }
                tagField("Consumer key", "consumerKey", p, make, headers)
                tagField("Consumer secret", "consumerSecret", p, make, headers)
                tagField("Token", "token", p, make, headers, optional: true)
                tagField("Token secret", "tokenSecret", p, make, headers, optional: true)
                tagPicker("Signature", "signatureMethod", OAuth1Signer.supportedMethods, default: "HMAC-SHA1", p, make, headers)
                tagPicker("Add to", "in", ["header", "query", "body"], default: "header", p, make, headers)
                tagField("Realm", "realm", p, make, headers, optional: true)
                SentAs(auth: auth)
            }
        case .awsSigV4(let p):
            AuthCard(title: "AWS Signature V4", subtitle: "# @aws-sigv4 (Teapot): signed when sent. JetBrains sends the request unsigned.") {
                let make = { (q: [AuthTagPair]) in RequestAuth.awsSigV4(q) }
                tagField("Access key", "accessKey", p, make, headers)
                tagField("Secret key", "secretKey", p, make, headers)
                tagField("Region", "region", p, make, headers)
                tagField("Service", "service", p, make, headers)
                tagField("Session token", "sessionToken", p, make, headers, optional: true)
                SentAs(auth: auth)
            }
        }
    }

    /// A `key=value` of a signing directive; an optional key goes away when emptied.
    /// A secret key never takes a literal silently: it opens the "Move to secrets" proposal.
    @ViewBuilder
    private func tagField(_ title: String, _ key: String, _ pairs: [AuthTagPair], _ make: @escaping ([AuthTagPair]) -> RequestAuth,
                          _ headers: [RequestForm.Field], optional: Bool = false) -> some View {
        let auth = make(pairs)
        let write = { (v: String) in set(make(pairs.setting(key, v, removeWhenEmpty: optional)), headers) }
        if let secret = AuthSecrets.field(key, of: auth) {
            let current = pairs.value(key) ?? ""
            secretField(title, current) { v in
                if AuthSecrets.isLiteral(v), v != current {
                    secretDraft = workspace.authSecretDraft(secret, value: v)
                } else {
                    write(v)
                }
            }
            .id("\(key)-\(fieldReset)")
            if let draft = secretDraft, draft.key == key {
                AuthSecretProposal(draft: Binding(get: { secretDraft ?? draft }, set: { secretDraft = $0 }),
                                   move: {
                                       let outcome = workspace.moveAuthSecret(secretDraft ?? draft, ref: ref)
                                       error = outcome.error ?? outcome.warning
                                       if outcome.error == nil { secretDraft = nil }
                                   },
                                   keepInFile: { secretDraft = nil; write(draft.value) },
                                   cancel: { secretDraft = nil; fieldReset += 1 })
                .padding(.leading, 118)
            } else if AuthSecrets.isLiteral(current) {
                AuthSecretInFileNote(label: title) { secretDraft = workspace.authSecretDraft(secret, value: current) }
                    .padding(.leading, 118)
                #if DEBUG
                    .task {
                        // `-TeapotM13Demo secret`: the proposal open (screenshots).
                        if UserDefaults.standard.string(forKey: "TeapotM13Demo") == "secret" {
                            secretDraft = workspace.authSecretDraft(secret, value: current)
                        }
                    }
                #endif
            }
        } else {
            field(title, pairs.value(key) ?? "") { write($0) }
        }
    }

    private func tagPicker(_ title: String, _ key: String, _ options: [String], default fallback: String, _ pairs: [AuthTagPair],
                           _ make: @escaping ([AuthTagPair]) -> RequestAuth, _ headers: [RequestForm.Field]) -> some View {
        let current = pairs.value(key) ?? fallback
        return HStack(spacing: 10) {
            Text(title).font(.callout).foregroundStyle(.secondary).frame(width: 108, alignment: .leading)
            Picker(title, selection: Binding(get: { options.first { $0.caseInsensitiveCompare(current) == .orderedSame } ?? current },
                                             set: { set(make(pairs.setting(key, $0 == fallback && pairs.value(key) == nil ? "" : $0,
                                                                           removeWhenEmpty: true)), headers) })) {
                ForEach(Array(Set(options + [current])).sorted { (options.firstIndex(of: $0) ?? 99) < (options.firstIndex(of: $1) ?? 99) },
                        id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            Spacer()
        }
    }

    private func secretField(_ title: String, _ value: String, commit: @escaping (String) -> Void) -> some View {
        HStack(spacing: 10) {
            Text(title).font(.callout).foregroundStyle(.secondary).frame(width: 108, alignment: .leading)
            SecretCommitField(title: title, value: value, onCommit: commit)
        }
    }

    private func field(_ title: String, _ value: String, commit: @escaping (String) -> Void) -> some View {
        HStack(spacing: 10) {
            Text(title).font(.callout).foregroundStyle(.secondary).frame(width: 108, alignment: .leading)
            CommitTextField(title: title, value: value, completes: title != "Header", onCommit: commit)
        }
    }

    // MARK: Edits

    /// "Use this instead": the request sends `target`; an OAuth scheme without a profile gets one
    /// (from the spec, in the selected environment).
    private func use(_ target: OperationSecuritySection.Target, _ headers: [RequestForm.Field]) {
        switch target {
        case .profile(let id):
            set(.profile(id: id), headers)
        case .scheme(let scheme, let match):
            if case .oauth2 = scheme.kind { return useOAuth(scheme, match, headers) }
            if case .openIdConnect = scheme.kind { return useOAuth(scheme, match, headers) }
            if let auth = SecurityEvaluator.requestAuth(for: scheme) { set(auth, headers) }
        }
    }

    private func useOAuth(_ scheme: OpenAPISecurityScheme, _ match: RequestOperationMatch, _ headers: [RequestForm.Field]) {
        let ids = workspace.authProfileIDs
        let collectionProfile = workspace.settings(for: match.collection).authProfile
        let id: String?
        if ids.contains(scheme.name) {
            id = scheme.name
        } else if let p = collectionProfile, ids.contains(p),
                  ProfileSchemeMatcher.schemes(in: match.document, profileID: p, config: workspace.authStatuses.first { $0.id == p }?.config,
                                               accessToken: nil, collectionProfile: p).contains(scheme.name) {
            id = p
        } else {
            id = workspace.createAuthProfile(from: scheme, collection: match.collection)
        }
        guard let id else {
            error = workspace.variablesError ?? "Could not create a profile for \(scheme.name)."
            return
        }
        set(.profile(id: id), headers)
    }

    private func set(_ auth: RequestAuth, _ headers: [RequestForm.Field]) {
        let edits = auth.edits(from: headers, tags: request.tags)
        guard !edits.isEmpty else { return }
        error = workspace.applyForm(edits, to: ref)
    }
}

// MARK: - Style

/// The Figma tokens mapped onto system colours (light and dark).
enum AuthStyle {
    /// `kod/klucz`: the profile / scheme name.
    static var schemeName: Color { Color(nsColor: Theme.jsonKey) }
    static var ok: Color { Theme.statusColor(200) }
    static var warning: Color { Color(nsColor: Theme.diagnosticWarning) }
    static var error: Color { Theme.statusColor(500) }
    static var monoSmall: Font { .system(size: 11.5, design: .monospaced) }
}

/// The grey card (`tło/pasek-boczny`, radius 10).
private struct AuthCard<Content: View>: View {
    var title: String?
    var subtitle: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title).font(.system(size: 14, weight: .bold, design: .monospaced)).foregroundStyle(AuthStyle.schemeName)
                    if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                }
            }
            content
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.quaternary, in: .rect(cornerRadius: 10))
    }
}

/// A scope chip (`tło/zaznaczenie`, accent text).
struct ScopeChip: View {
    let scope: String
    var missing = false

    var body: some View {
        Text(scope)
            .font(AuthStyle.monoSmall)
            .foregroundStyle(missing ? AuthStyle.warning : Color.accentColor)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background((missing ? AuthStyle.warning : Color.accentColor).opacity(0.14), in: .rect(cornerRadius: 5))
            .help(missing ? "Not granted" : scope)
    }
}

/// "Sent as Authorization: Bearer ••••••••".
private struct SentAs: View {
    let auth: RequestAuth

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("Sent as").font(.caption).foregroundStyle(.secondary)
            if let header = auth.maskedHeader {
                Text(header).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
            } else {
                Text("nothing").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Active scheme (auth profile)

private struct ActiveProfileCard: View {
    @Environment(Workspace.self) private var workspace
    let id: String
    let auth: RequestAuth
    let select: (String) -> Void
    let openProfiles: () -> Void

    var body: some View {
        let status = workspace.authStatuses.first { $0.id == id }
        AuthCard {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                profileMenu
                if let status {
                    Text(status.config.schemeDescription).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Button(action: openProfiles) { Text("Edit profile ↗") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.tint)
                    .font(.caption)
            }
            if let status {
                session(status, AuthSessionSummary(state: status.state, config: status.config, token: status.token,
                                                   environment: workspace.selectedEnvironment, lastError: workspace.authErrors[id] ?? status.lastError))
            } else {
                Label("Profile \"\(id)\" is not defined in \(workspace.selectedEnvironment ?? "this environment").", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(AuthStyle.warning)
            }
            SentAs(auth: auth)
        }
    }

    /// The profile name; a menu to pick another one.
    private var profileMenu: some View {
        Menu {
            ForEach(Array(Set(workspace.authProfileIDs + [id])).sorted(), id: \.self) { p in
                Button(p) { select(p) }
            }
        } label: {
            Text(id).font(.system(size: 14, weight: .bold, design: .monospaced)).foregroundStyle(AuthStyle.schemeName)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Auth profile (Security.Auth in the environment)")
    }

    @ViewBuilder
    private func session(_ status: AuthProfileStatus, _ s: AuthSessionSummary) -> some View {
        let busy = workspace.authBusy.contains(id)
        HStack(spacing: 10) {
            Circle().fill(color(s.signal)).frame(width: 9, height: 9)
                .accessibilityLabel(accessibility(s.signal))
            VStack(alignment: .leading, spacing: 2) {
                Text(s.headline).font(.callout.weight(.medium)).lineLimit(1)
                Text(s.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if busy { ProgressView().controlSize(.small) }
            Button("Inspect JWT") { workspace.editorTab = .jwt }
                .disabled(status.token == nil && status.config.mockToken == nil)
            if s.canSignOut {
                Button("Sign out") { workspace.perform(.signOut, profile: id) }.disabled(busy)
            } else if s.canSignIn {
                Button("Sign in") { workspace.perform(.signIn, profile: id) }.disabled(busy)
            }
        }
        .buttonStyle(.bordered)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.background, in: .rect(cornerRadius: 8))
        if !s.grantedScopes.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("Granted").font(.caption).foregroundStyle(.secondary)
                FlowLayout(spacing: 6) {
                    ForEach(s.grantedScopes, id: \.self) { ScopeChip(scope: $0) }
                }
            }
        }
    }

    private func color(_ signal: AuthSessionSummary.Signal) -> Color {
        switch signal {
        case .signedIn: AuthStyle.ok
        case .expiringSoon: AuthStyle.warning
        case .expired, .signedOut: AuthStyle.error
        }
    }

    private func accessibility(_ signal: AuthSessionSummary.Signal) -> String {
        switch signal {
        case .signedIn: "Valid"
        case .expiringSoon: "Expires soon"
        case .expired: "Expired"
        case .signedOut: "Signed out"
        }
    }
}

// MARK: - Operation security

struct OperationSecuritySection: View {
    enum Target {
        case profile(String)
        case scheme(OpenAPISecurityScheme, RequestOperationMatch)
    }

    @Environment(Workspace.self) private var workspace
    let match: RequestOperationMatch
    let auth: RequestAuth
    let credential: SecurityCredential
    let use: (Target) -> Void

    var body: some View {
        let collectionProfile = workspace.settings(for: match.collection).authProfile
        let e = SecurityEvaluator.evaluate(operation: match.operation, in: match.document, credential: credential,
                                           collectionProfile: collectionProfile)
        VStack(alignment: .leading, spacing: 14) {
            Text("OPERATION SECURITY · \(e.operationName)")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .help("\(match.operation.method.uppercased()) \(match.operation.path) in \(match.collection.name)")
            if e.source == .collectionDefault {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("!").font(.caption.weight(.semibold)).foregroundStyle(AuthStyle.warning)
                    Text("\(match.collection.fileName) declares no securitySchemes, so requirements below come from the folder spec's default profile. Add them in the backend to get per-operation scopes.")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AuthStyle.warning.opacity(0.1), in: .rect(cornerRadius: 8))
            }
            VStack(alignment: .leading, spacing: 10) {
                if e.isPublic {
                    Text("The spec marks this operation as public: no auth needed.").font(.callout).foregroundStyle(.secondary)
                } else if e.alternatives.isEmpty {
                    Text("The folder spec has no default auth profile. Pick one in the spec's Auth settings (its badge ▸ Auth & Server…).")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(Array(e.alternatives.enumerated()), id: \.offset) { i, alternative in
                    if i > 0 {
                        Text("OR").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                    }
                    row(alternative)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.fill.quaternary, in: .rect(cornerRadius: 10))
        }
    }

    private func row(_ alternative: SecurityEvaluation.Alternative) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(alternative.isSatisfied ? "✓" : "○")
                .font(.caption.weight(.semibold))
                .foregroundStyle(alternative.isSatisfied ? AuthStyle.ok : Color.secondary)
                .accessibilityLabel(alternative.isSatisfied ? "Satisfied" : "Not satisfied")
            if alternative.isAnonymous {
                Text("no auth").font(.callout).foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                ForEach(Array(alternative.entries.enumerated()), id: \.offset) { i, entry in
                    HStack(spacing: 6) {
                        if i > 0 { Text("+").font(.caption).foregroundStyle(.tertiary) }
                        Text(entry.name)
                            .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(entry.isSatisfied ? AuthStyle.schemeName : Color.secondary)
                            .help(match.document.securityScheme(named: entry.name)?.summary ?? "The collection's auth profile")
                        ForEach(entry.scopes, id: \.self) { scope in
                            ScopeChip(scope: scope, missing: Self.missing(entry).contains(scope))
                        }
                    }
                }
            }
            Spacer(minLength: 8)
            trailing(alternative)
        }
    }

    @ViewBuilder
    private func trailing(_ alternative: SecurityEvaluation.Alternative) -> some View {
        if alternative.isSatisfied {
            Text("satisfied").font(.caption).foregroundStyle(AuthStyle.ok)
        } else if let entry = alternative.entries.first, alternative.entries.count == 1 {
            if case .missingScopes(let scopes) = entry.state {
                Text("missing \(scopes.joined(separator: ", "))").font(.caption).foregroundStyle(AuthStyle.warning)
            } else if case .scopesUnknown = entry.state {
                Text("sign in to check scopes").font(.caption).foregroundStyle(.secondary)
            } else if let target = target(entry) {
                Button("Use this instead") { use(target) }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.tint)
                    .font(.caption)
            } else {
                Text("edit in .http").font(.caption).foregroundStyle(.secondary)
                    .help("This scheme is not sent in a header (query, cookie or mutual TLS)")
            }
        } else if !alternative.isAnonymous {
            Text("needs all of them").font(.caption).foregroundStyle(.secondary)
                .help("Several schemes together: add their headers in the .http text")
        }
    }

    private static func missing(_ entry: SecurityEvaluation.Entry) -> [String] {
        if case .missingScopes(let s) = entry.state { return s }
        return []
    }

    private func target(_ entry: SecurityEvaluation.Entry) -> Target? {
        guard let scheme = match.document.securityScheme(named: entry.name) else { return .profile(entry.name) }
        switch scheme.kind {
        case .oauth2, .openIdConnect: return .scheme(scheme, match)
        default: return SecurityEvaluator.requestAuth(for: scheme) == nil ? nil : .scheme(scheme, match)
        }
    }
}
