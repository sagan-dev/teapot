import SwiftUI
import TeapotCore

/// JWT tool window: paste a token, inspect and verify it.
struct JWTToolView: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        @Bindable var workspace = workspace
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Token").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                TextEditor(text: $workspace.jwtInput)
                    .font(.system(size: 12, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(height: 74)
                    .background(.background.secondary, in: .rect(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator, lineWidth: 0.5))
            }
            .padding(14)
            Divider()
            let token = workspace.jwtInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if token.isEmpty {
                ContentUnavailableView("Paste a JWT", systemImage: "key.viewfinder",
                                       description: Text("Decoded and verified locally — tokens are never sent anywhere (except a JWKS download from the token's issuer when you ask for it)."))
            } else {
                JWTInspectorView(token: token)
            }
        }
        .toolWindowFrame(minWidth: 760, minHeight: 560)
    }
}

/// Decoded header / payload, claims table and validation verdicts for one token.
struct JWTInspectorView: View {
    @Environment(Workspace.self) private var workspace
    let token: String
    @State private var keyText = UserDefaults.standard.string(forKey: "TeapotJWTKey") ?? ""
    @State private var fetchedKeys: [JWTVerificationKey] = []
    @State private var fetchStatus: String?
    @State private var fetching = false
    @State private var showJSON = false
    @Environment(\.compactLayout) private var compact

    var body: some View {
        switch Result(catching: { try JWT(token) }) {
        case .failure(let error):
            let encrypted = (error as? JWT.DecodeError) == .encrypted
            ContentUnavailableView(encrypted ? "Encrypted token, cannot be decoded" : "Not a valid JWT",
                                   systemImage: encrypted ? "lock.doc" : "exclamationmark.triangle",
                                   description: Text(encrypted ? "This is a JWE (five parts). Only the recipient's private key can decrypt it; Teapot inspects signed tokens (JWS) only." : String(describing: error)))
        case .success(let jwt):
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    TokenText(raw: jwt.raw)
                    verdicts(jwt)
                    keyInput(jwt)
                    claims(jwt)
                }
                .padding(16)
            }
            .onChange(of: token) { _, _ in
                fetchedKeys = []
                fetchStatus = nil
            }
        }
    }

    // MARK: Verdicts

    private func keys() -> (keys: [JWTVerificationKey], error: String?) {
        let t = keyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return (fetchedKeys, nil) }
        if t.hasPrefix("{") || t.contains("-----BEGIN") {
            do { return (try JWTVerificationKey.parse(t), nil) } catch { return ([], String(describing: error)) }
        }
        return ([.secret(t)], nil)
    }

    private func verdicts(_ jwt: JWT) -> some View {
        let (keys, keyError) = keys()
        let signature = JWTVerifier.verify(jwt, keys: keys)
        let now = Date()
        return VStack(alignment: .leading, spacing: 6) {
            Text("VALIDATION").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            switch signature {
            case .valid(let d): VerdictRow(kind: .ok, title: "Signature", detail: "valid · \(d)")
            case .invalid(let d): VerdictRow(kind: .bad, title: "Signature", detail: "invalid · \(d)")
            case .unverified(let d): VerdictRow(kind: .neutral, title: "Signature", detail: "unverified · \(keyError ?? d)")
            case .algNone: VerdictRow(kind: .bad, title: "Signature", detail: "alg none — \(signature.detail)")
            }
            let alg = jwt.algorithm ?? "?"
            if alg.lowercased() == "none" {
                VerdictRow(kind: .bad, title: "Algorithm", detail: "none — unsigned token")
            } else if alg.hasPrefix("HS") {
                VerdictRow(kind: .warn, title: "Algorithm", detail: "\(alg) — symmetric: anyone who can verify can also mint tokens")
            } else {
                VerdictRow(kind: .ok, title: "Algorithm", detail: "\(alg)" + (jwt.keyID.map { " · kid \($0)" } ?? ""))
            }
            switch jwt.timeValidity(now: now) {
            case .valid:
                VerdictRow(kind: .ok, title: "Expiry", detail: "exp \(Self.time(jwt.expiresAt!)) · expires \(JWT.relative(jwt.expiresAt!, now: now))")
            case .expired(let d):
                VerdictRow(kind: .bad, title: "Expired", detail: "exp \(Self.time(d)) · \(JWT.relative(d, now: now))")
            case .notYetValid(let d):
                VerdictRow(kind: .bad, title: "Not yet valid", detail: "nbf \(Self.time(d)) · valid \(JWT.relative(d, now: now))")
            case .noExpiry:
                VerdictRow(kind: .warn, title: "Expiry", detail: "no exp claim — the token never expires")
            }
            if let iat = jwt.issuedAt {
                VerdictRow(kind: iat > now.addingTimeInterval(30) ? .warn : .ok, title: "Issued", detail: "iat \(Self.time(iat)) · \(JWT.relative(iat, now: now)) · clock skew ±30 s")
            }
            if let iss = jwt.issuer {
                VerdictRow(kind: .neutral, title: "Issuer", detail: iss)
            }
        }
    }

    private func keyInput(_ jwt: JWT) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("VERIFICATION KEY").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                if let iss = jwt.issuer, iss.hasPrefix("http"), jwt.algorithm?.hasPrefix("HS") == false {
                    Button(fetching ? "Fetching…" : "Fetch JWKS from issuer", systemImage: "arrow.down.circle") {
                        fetchJWKS(issuer: iss)
                    }
                    .linkButtonStyle()
                    .disabled(fetching)
                    .help("\(iss)/.well-known/openid-configuration → jwks_uri")
                }
            }
            TextEditor(text: $keyText)
                .font(.system(size: 11.5, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(4)
                .frame(height: 54)
                .background(.background.secondary, in: .rect(cornerRadius: 6))
                .overlay(alignment: .topLeading) {
                    if keyText.isEmpty {
                        Text(jwt.algorithm?.hasPrefix("HS") == true ? "Shared secret" : "PEM public key / certificate, JWK or JWKS")
                            .font(.system(size: 11.5)).foregroundStyle(.tertiary).padding(8).allowsHitTesting(false)
                    }
                }
            if let fetchStatus {
                Text(fetchStatus).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func fetchJWKS(issuer: String) {
        fetching = true
        let client = workspace.authManager.client
        Task {
            do {
                fetchedKeys = try await JWTVerifier.fetchJWKS(issuer: issuer, client: client)
                fetchStatus = "\(fetchedKeys.count) key\(fetchedKeys.count == 1 ? "" : "s") from the issuer's JWKS"
            } catch {
                fetchStatus = "JWKS: \(error)"
            }
            fetching = false
        }
    }

    // MARK: Claims

    private func claims(_ jwt: JWT) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("HEADER & PAYLOAD").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Picker("View", selection: $showJSON) {
                    Text("Claims").tag(false)
                    Text("JSON").tag(true)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                Button("Copy Payload") {
                    Platform.copy(jwt.payloadText)
                }
                .linkButtonStyle()
            }
            if showJSON {
                let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
                layout {
                    jsonBox("Header", jwt.headerText)
                    jsonBox("Payload", jwt.payloadText)
                }
            } else {
                let columns = compact ? [ZebraColumn(title: "Claim", width: 110), ZebraColumn(title: "Value")]
                    : [ZebraColumn(title: "Claim", width: 170), ZebraColumn(title: "Value"), ZebraColumn(title: "Meaning", width: 210)]
                ZebraTable(columns: columns) {
                    let rows = (jwt.header.objectPairs ?? []).map { ("header", $0.0, $0.1) } + (jwt.payload.objectPairs ?? []).map { ("payload", $0.0, $0.1) }
                    ForEach(Array(rows.enumerated()), id: \.offset) { i, r in
                        ZebraRow(index: i, columns: columns) { column in
                            switch column.title {
                            case "Claim":
                                HStack(spacing: 4) {
                                    Circle().fill(r.0 == "header" ? Color.red.opacity(0.7) : Color.purple.opacity(0.7)).frame(width: 6, height: 6)
                                    Text(r.1).foregroundStyle(Color(nsColor: Theme.jsonKey))
                                }
                            case "Value":
                                Text(r.2.scalarText ?? "null").foregroundStyle(Color(nsColor: Theme.jsonString)).textSelection(.enabled).lineLimit(3)
                            default:
                                Text(Self.meaning(r.1, r.2)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }
                }
                .font(.system(size: 12, design: .monospaced))
            }
        }
    }

    private func jsonBox(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(text)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(8)
                .background(.background.secondary, in: .rect(cornerRadius: 6))
        }
    }

    static func time(_ d: Date) -> String {
        d.formatted(date: .abbreviated, time: .standard)
    }

    static let timeClaims: Set<String> = ["exp", "iat", "nbf", "auth_time", "updated_at"]
    static let names: [String: String] = [
        "alg": "signature algorithm", "typ": "token type", "kid": "key id", "cty": "content type",
        "iss": "issuer", "sub": "subject", "aud": "audience", "jti": "token id", "azp": "authorized party",
        "scope": "granted scopes", "nonce": "replay protection", "sid": "session id", "client_id": "client",
    ]

    static func meaning(_ claim: String, _ value: OrderedJSON) -> String {
        if timeClaims.contains(claim), case .number(let n) = value, let t = Double(n) {
            let d = Date(timeIntervalSince1970: t)
            return "\(d.formatted(date: .numeric, time: .shortened)) · \(JWT.relative(d))"
        }
        return names[claim] ?? ""
    }
}

private struct VerdictRow: View {
    enum Kind { case ok, warn, bad, neutral }
    let kind: Kind
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon).foregroundStyle(color)
            Text(title).fontWeight(.semibold)
            Text(detail).foregroundStyle(.secondary).textSelection(.enabled)
        }
        .font(.callout)
    }

    private var icon: String {
        switch kind {
        case .ok: "checkmark.circle.fill"
        case .warn: "exclamationmark.triangle.fill"
        case .bad: "xmark.octagon.fill"
        case .neutral: "circle.dashed"
        }
    }

    private var color: Color {
        switch kind {
        case .ok: Theme.statusColor(200)
        case .warn: .orange
        case .bad: Theme.statusColor(500)
        case .neutral: .secondary
        }
    }
}

/// The raw token with header / payload / signature in three colours.
private struct TokenText: View {
    let raw: String

    var body: some View {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        var text = AttributedString()
        let colors: [Color] = [.red, .purple, .teal]
        for (i, p) in parts.enumerated() {
            var a = AttributedString(p)
            a.foregroundColor = colors[min(i, 2)]
            text += a
            if i < parts.count - 1 { text += AttributedString(".") }
        }
        return Text(text)
            .font(.system(size: 11.5, design: .monospaced))
            .lineLimit(4)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: .rect(cornerRadius: 6))
    }
}

/// JWT tab of the response viewer: tokens found in the body and headers.
struct ResponseJWTView: View {
    let tokens: [String]
    @State private var index = 0

    var body: some View {
        VStack(spacing: 0) {
            if tokens.count > 1 {
                Picker("Token", selection: $index) {
                    ForEach(Array(tokens.enumerated()), id: \.offset) { i, t in
                        Text("#\(i + 1) · \(t.prefix(18))…").tag(i)
                    }
                }
                .fixedSize()
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            JWTInspectorView(token: tokens[min(index, tokens.count - 1)])
                .id(tokens[min(index, tokens.count - 1)])
        }
    }
}

extension HTTPResponseRecord {
    /// JWT-looking strings in the body and the headers.
    var jwtCandidates: [String] {
        var seen = Set<String>()
        let all = JWT.candidates(in: bodyText.count < 2_000_000 ? bodyText : "") + headers.flatMap { JWT.candidates(in: $0.value) }
        return all.filter { seen.insert($0).inserted }
    }
}
