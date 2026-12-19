import Foundation

/// `{{variable}}` completion in the value fields of the request tabs (M13): what is being typed
/// after an open `{{`, the names that fit, and the text after one is picked.
///
/// Offsets are UTF-16 (as text fields report their selection).
public enum VariableCompletion {
    public struct Item: Hashable, Sendable, Identifiable {
        public enum Kind: String, Hashable, Sendable {
            /// An environment file (public / private / Keychain) or `$shared`.
            case environment
            /// `@name = value` in the `.http` file.
            case file
            /// `client.global` (set by a response handler, now or when the file runs).
            case global
            /// `request.variables.set(…)` in the request's pre-request script.
            case request
            /// `$uuid`, `$timestamp`, `$random.*`.
            case dynamic
            /// `$auth.token("profile")`.
            case auth
        }

        /// What goes between the braces.
        public var name: String
        public var kind: Kind
        /// A value preview (masked for secrets) or where the name comes from.
        public var detail: String
        public var id: String { name }

        public init(name: String, kind: Kind, detail: String) {
            self.name = name
            self.kind = kind
            self.detail = detail
        }
    }

    /// The open `{{` before the caret, with the text typed after it.
    public struct Context: Hashable, Sendable {
        /// Offset of the first `{`.
        public var start: Int
        /// The caret.
        public var end: Int
        public var prefix: String
    }

    /// The `{{` the caret is in, if no `}}` closes it before the caret and the typed text can
    /// still be a variable name (no spaces, quotes or braces, except inside `$…( )`).
    public static func context(in text: String, caret: Int) -> Context? {
        let units = Array(text.utf16)
        guard caret >= 2, caret <= units.count else { return nil }
        var i = caret - 2
        while i >= 0 {
            if units[i] == 0x7D, units[i + 1] == 0x7D { return nil } // `}}` before the caret
            if units[i] == 0x7B, units[i + 1] == 0x7B {
                // In `{{{`, the open braces are the last two.
                let start = i
                let typed = String(utf16CodeUnits: Array(units[(i + 2)..<caret]), count: caret - i - 2)
                let name = typed.trimmingCharacters(in: .whitespaces)
                if name.hasPrefix("$") {
                    if name.contains("}") { return nil }
                } else if name.contains(where: { $0 == " " || $0 == "\"" || $0 == "'" || $0 == "{" || $0 == "}" }) {
                    return nil
                }
                return Context(start: start, end: caret, prefix: name)
            }
            i -= 1
        }
        return nil
    }

    /// Names that start with `prefix` first, then those that contain it (case-insensitive),
    /// each group in the given order; an exact match alone is no suggestion.
    public static func matches(_ items: [Item], prefix: String, limit: Int = 8) -> [Item] {
        let p = prefix.lowercased()
        if p.isEmpty { return Array(items.prefix(limit)) }
        let starts = items.filter { $0.name.lowercased().hasPrefix(p) }
        let contains = items.filter { !$0.name.lowercased().hasPrefix(p) && $0.name.lowercased().contains(p) }
        let all = starts + contains
        if all.count == 1, all[0].name == prefix { return [] }
        return Array(all.prefix(limit))
    }

    /// `text` with the open `{{prefix` replaced by `{{name}}` (a `}}` right after the caret is
    /// reused) and the caret after the closing braces.
    public static func insert(_ name: String, into text: String, context: Context) -> (text: String, caret: Int) {
        var units = Array(text.utf16)
        var end = context.end
        // Reuse the closing braces (and anything typed before them) when they are already there.
        var j = end
        while j < units.count, units[j] != 0x7D, units[j] != 0x20, units[j] != 0x7B { j += 1 }
        if j + 1 < units.count, units[j] == 0x7D, units[j + 1] == 0x7D { end = j + 2 }
        let replacement = Array("{{\(name)}}".utf16)
        units.replaceSubrange(context.start..<end, with: replacement)
        return (String(utf16CodeUnits: units, count: units.count), context.start + replacement.count)
    }

    /// Dynamic variables with sample arguments (inserted as written here).
    public static let dynamicNames: [(String, String)] = [
        ("$uuid", "a random UUID"), ("$timestamp", "Unix time in seconds"), ("$isoTimestamp", "ISO 8601 time"),
        ("$randomInt", "0…999"), ("$random.integer(0, 100)", "a random integer"), ("$random.float(0, 1)", "a random number"),
        ("$random.alphabetic(10)", "random letters"), ("$random.alphanumeric(10)", "random letters and digits"),
        ("$random.hexadecimal(16)", "random hex digits"), ("$random.email", "a random e-mail address"),
        ("$random.uuid", "a random UUID"),
    ]

    /// Every name a request can use, without duplicates, in this order: request variables of its
    /// pre-request script, file variables, environment (the winning layer), globals, names a
    /// response handler of the file sets, auth profiles, dynamic variables.
    public static func items(catalog: VariableCatalog, requestScriptNames: Set<String> = [], handlerNames: Set<String> = [],
                             authProfiles: [String] = []) -> [Item] {
        var out: [Item] = []
        var seen = Set<String>()
        func add(_ item: Item) { if seen.insert(item.name).inserted { out.append(item) } }
        for name in requestScriptNames.sorted() { add(Item(name: name, kind: .request, detail: "request.variables (pre-request script)")) }
        let rank: (VariableCatalog.Row) -> Int = { row in
            switch row.winner.source {
            case .script: 0
            case .fileVariable: 1
            case .global: 3
            default: 2
            }
        }
        for row in catalog.rows.sorted(by: { (rank($0), $0.name.lowercased()) < (rank($1), $1.name.lowercased()) }) {
            let w = row.winner
            let kind: Item.Kind = switch w.source {
            case .fileVariable: .file
            case .global: .global
            case .script: .request
            default: .environment
            }
            add(Item(name: row.name, kind: kind, detail: detail(w, secret: row.isSecret || VariableCatalog.looksSecret(row.name))))
        }
        for name in handlerNames.sorted() { add(Item(name: name, kind: .global, detail: "set by a response handler")) }
        for id in authProfiles.sorted() {
            add(Item(name: "$auth.token(\"\(id)\")", kind: .auth, detail: "access token of the \(id) profile"))
        }
        for (name, what) in dynamicNames { add(Item(name: name, kind: .dynamic, detail: what)) }
        return out
    }

    static func detail(_ c: VariableCatalog.Candidate, secret: Bool) -> String {
        let place = c.source == .global ? "global" : c.scope
        guard let value = c.value else { return place }
        if secret || c.source == .keychain || c.source == .privateEnv { return "•••••• · \(place)" }
        let short = value.count > 40 ? String(value.prefix(39)) + "…" : value
        return "\(short) · \(place)"
    }
}
