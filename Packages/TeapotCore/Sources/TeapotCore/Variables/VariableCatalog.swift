import Foundation

/// The Variables screen model: every variable visible to a request in the selected
/// environment, all places that define it and which one wins.
///
/// Resolution order (highest first), as implemented by `RequestRunner`:
/// 1. `request.variables` set by scripts (runtime only),
/// 2. in-place `@name = value` of the current `.http` file,
/// 3. private env (`http-client.private.env.json`, incl. Keychain references) for the environment,
/// 4. public env (`http-client.env.json`) for the environment,
/// 5. private `$shared`, 6. public `$shared`,
/// 7. `client.global` values.
public struct VariableCatalog: Sendable {
    public struct Candidate: Hashable, Sendable, Identifiable {
        public var name: String
        public var value: String?
        public var source: VariableSource
        /// `$shared`, an environment name, the `.http` file name, `global` or `request`.
        public var scope: String
        public var synchronizable = false
        public var error: String?
        public var id: String { "\(source.rawValue)|\(scope)|\(name)" }
        public var isSecret: Bool { source == .keychain }
    }

    public struct Row: Hashable, Sendable, Identifiable {
        public var name: String
        /// Highest priority first; `candidates[0]` is the value requests use.
        public var candidates: [Candidate]
        public var id: String { name }
        public var winner: Candidate { candidates[0] }
        public var isSecret: Bool { candidates.contains(where: \.isSecret) }
    }

    public var rows: [Row]

    public init(rows: [Row]) { self.rows = rows }

    public static func build(
        environment env: String?,
        store: EnvironmentStore,
        secrets: SecretStore,
        fileVariables: [String: String] = [:],
        fileName: String? = nil,
        globals: [String: JSONValue] = [:],
        requestVariables: [String: JSONValue] = [:]
    ) -> VariableCatalog {
        var byName: [String: [Candidate]] = [:]
        var order: [String] = []
        func add(_ c: Candidate) {
            if byName[c.name] == nil { order.append(c.name) }
            byName[c.name, default: []].append(c)
        }
        for (k, v) in requestVariables.sorted(by: { $0.key < $1.key }) {
            add(Candidate(name: k, value: v.stringValue, source: .script, scope: "request"))
        }
        for (k, v) in fileVariables.sorted(by: { $0.key < $1.key }) {
            add(Candidate(name: k, value: v, source: .fileVariable, scope: fileName ?? "file"))
        }
        for d in store.definitions(for: env, secrets: secrets) {
            add(Candidate(name: d.name, value: d.value, source: d.source, scope: d.env, synchronizable: d.synchronizable, error: d.error))
        }
        for (k, v) in globals.sorted(by: { $0.key < $1.key }) {
            add(Candidate(name: k, value: v.stringValue, source: .global, scope: "global"))
        }
        let rows = order.map { name -> Row in
            // A Keychain reference without a readable value cannot win.
            var c = byName[name]!
            if let i = c.firstIndex(where: { $0.value != nil }), i > 0 {
                let w = c.remove(at: i)
                c.insert(w, at: 0)
            }
            return Row(name: name, candidates: c)
        }
        return VariableCatalog(rows: rows.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
    }

    public func row(_ name: String) -> Row? { rows.first { $0.name == name } }

    /// `{{names}}` used in `text` that no layer and no dynamic variable provides
    /// (in order of first use). `$auth.*` and other `$` built-ins are not reported.
    public static func unresolved(in text: String, resolver: VariableResolver) -> [String] {
        var seen = Set<String>()
        return VariableResolver.variableNames(in: text).filter { name in
            guard !name.hasPrefix("$"), seen.insert(name).inserted else { return false }
            if resolver.lookup(name) != nil { return false }
            // Paths into structured values (`user.name`, `ids[0]`) resolve at run time.
            if name.contains(".") || name.contains("[") { return false }
            return true
        }
    }

    /// The unresolved `{{variables}}` of one request (its block of the file: comments, request
    /// line, headers, body and scripts), not of the whole file or environment. Names a script of
    /// the file assigns (`client.global.set("x", …)`, `request.variables.set("x", …)`) are left
    /// out: they get a value when the file runs.
    public static func unresolved(in request: HTTPRequestDefinition, fileText: String, resolver: VariableResolver) -> [String] {
        let lines = fileText.components(separatedBy: "\n")
        let start = max(request.range.startLine, 1) - 1
        let end = min(max(request.range.endLine, request.range.startLine), lines.count)
        guard start < end else { return [] }
        let block = lines[start..<end].joined(separator: "\n")
        let assigned = scriptAssignedNames(in: fileText)
        return unresolved(in: block, resolver: resolver).filter { !assigned.contains($0) }
    }

    /// Names set by `client.global.set("name"` or `request.variables.set("name"` in `text`.
    public static func scriptAssignedNames(in text: String) -> Set<String> {
        var names = Set<String>()
        for prefix in ["client.global.set(", "request.variables.set("] {
            var rest = text[...]
            while let r = rest.range(of: prefix) {
                rest = rest[r.upperBound...]
                let trimmed = rest.drop { $0 == " " }
                guard let quote = trimmed.first, quote == "\"" || quote == "'" else { continue }
                let body = trimmed.dropFirst()
                if let close = body.firstIndex(of: quote) { names.insert(String(body[..<close])) }
            }
        }
        return names
    }

    /// Where a new value of `name` goes by default: a secret-looking name (password, token, key…)
    /// never into the committed file.
    public static func suggestedLocation(for name: String, keychainAvailable: Bool = true) -> EnvironmentStore.Location {
        guard CorrelationEngine.isSecretKey(name) else { return .publicFile }
        return keychainAvailable ? .keychain(synchronizable: false) : .privateFile
    }

    public static func looksSecret(_ name: String) -> Bool { CorrelationEngine.isSecretKey(name) }
}
