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
}
