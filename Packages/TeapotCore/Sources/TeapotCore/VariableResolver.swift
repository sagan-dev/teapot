import Foundation

/// Substitutes `{{name}}` placeholders.
///
/// Lookup order (first match wins):
/// 1. dynamic variables (`$uuid`, `$timestamp`, …),
/// 2. `layers`, in the given order — by default request-scoped variables (M2),
///    in-place `@var` declarations of the file, then the selected environment
///    (private file merged over public, over `$shared`).
///
/// Variable values may themselves contain `{{…}}` and are resolved recursively
/// (bounded depth, so cycles cannot loop forever). Unknown variables are left
/// untouched and reported in `unresolved`.
public struct VariableResolver: Sendable {
    public var layers: [[String: String]]
    public var dynamic: DynamicVariables
    public var maxDepth = 8
    /// Values for `$auth.token("id")` / `$auth.idToken("id")`, keyed by `AuthCall.key`
    /// (fetched asynchronously before the request is built).
    public var authValues: [String: String] = [:]

    public init(layers: [[String: String]], dynamic: DynamicVariables = DynamicVariables()) {
        self.layers = layers
        self.dynamic = dynamic
    }

    /// Convenience: in-place file variables override the environment.
    public init(fileVariables: [String: String], environment: [String: String], dynamic: DynamicVariables = DynamicVariables()) {
        self.init(layers: [fileVariables, environment], dynamic: dynamic)
    }

    public struct Result: Sendable, Equatable {
        public var text: String
        public var unresolved: [String]
    }

    public func resolve(_ text: String) -> Result {
        var unresolved: [String] = []
        let out = substitute(text, depth: 0, unresolved: &unresolved)
        var seen = Set<String>()
        return Result(text: out, unresolved: unresolved.filter { seen.insert($0).inserted })
    }

    public func lookup(_ name: String) -> String? {
        if name.hasPrefix("$auth.") { return AuthCall(variable: name).flatMap { authValues[$0.key] } }
        if name.hasPrefix("$") { return dynamic.value(for: name) }
        for layer in layers { if let v = layer[name] { return v } }
        return nil
    }

    private func substitute(_ text: String, depth: Int, unresolved: inout [String]) -> String {
        guard text.contains("{{") else { return text }
        var result = ""
        var rest = text[...]
        while let open = rest.range(of: "{{") {
            result += rest[..<open.lowerBound]
            let afterOpen = rest[open.upperBound...]
            guard let close = afterOpen.range(of: "}}") else {
                result += rest[open.lowerBound...]
                return result
            }
            let raw = afterOpen[..<close.lowerBound]
            let name = raw.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, let value = lookup(name) {
                if depth < maxDepth {
                    result += substitute(value, depth: depth + 1, unresolved: &unresolved)
                } else {
                    result += value
                }
            } else {
                if !name.isEmpty { unresolved.append(name) }
                result += rest[open.lowerBound..<close.upperBound]
            }
            rest = afterOpen[close.upperBound...]
        }
        result += rest
        return result
    }

    /// Every `{{name}}` occurrence (trimmed names) in `text`, in order.
    public static func variableNames(in text: String) -> [String] {
        var names: [String] = []
        var rest = text[...]
        while let open = rest.range(of: "{{") {
            let after = rest[open.upperBound...]
            guard let close = after.range(of: "}}") else { break }
            let n = after[..<close.lowerBound].trimmingCharacters(in: .whitespaces)
            if !n.isEmpty { names.append(n) }
            rest = after[close.upperBound...]
        }
        return names
    }
}

/// JetBrains dynamic variables. Injectable clock/random sources keep tests deterministic.
public struct DynamicVariables: Sendable {
    public var now: @Sendable () -> Date
    public var uuid: @Sendable () -> UUID
    public var randomInt: @Sendable (ClosedRange<Int>) -> Int
    public var processEnvironment: @Sendable () -> [String: String]

    public init(
        now: @escaping @Sendable () -> Date = { Date() },
        uuid: @escaping @Sendable () -> UUID = { UUID() },
        randomInt: @escaping @Sendable (ClosedRange<Int>) -> Int = { Int.random(in: $0) },
        processEnvironment: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }
    ) {
        self.now = now
        self.uuid = uuid
        self.randomInt = randomInt
        self.processEnvironment = processEnvironment
    }

    public static let names = [
        "$uuid", "$random.uuid", "$timestamp", "$isoTimestamp", "$randomInt",
        "$random.integer(from, to)", "$random.float(from, to)", "$random.alphabetic(length)",
        "$random.alphanumeric(length)", "$random.hexadecimal(length)", "$random.email", "$env.NAME",
    ]

    // swiftlint:disable:next cyclomatic_complexity
    public func value(for name: String) -> String? {
        switch name {
        case "$uuid", "$random.uuid": return uuid().uuidString.lowercased()
        case "$timestamp": return String(Int(now().timeIntervalSince1970))
        case "$isoTimestamp":
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f.string(from: now())
        case "$randomInt": return String(randomInt(0...999))
        case "$random.email":
            return "\(randomString(8, alphabet: Self.lower))@example.com"
        default: break
        }
        if name.hasPrefix("$env.") { return processEnvironment()[String(name.dropFirst(5))] }
        guard let (fn, args) = Self.call(name) else { return nil }
        switch fn {
        case "$random.integer":
            let a = args.count > 0 ? Int(args[0]) ?? 0 : 0
            let b = args.count > 1 ? Int(args[1]) ?? 1000 : 1000
            guard a < b else { return String(a) }
            return String(randomInt(a...(b - 1)))
        case "$random.float":
            let a = args.count > 0 ? Double(args[0]) ?? 0 : 0
            let b = args.count > 1 ? Double(args[1]) ?? 1 : 1
            let r = Double(randomInt(0...1_000_000)) / 1_000_000
            return String(a + (b - a) * r)
        case "$random.alphabetic":
            return randomString(Int(args.first ?? "") ?? 8, alphabet: Self.lower + Self.lower.uppercased())
        case "$random.alphanumeric":
            return randomString(Int(args.first ?? "") ?? 8, alphabet: Self.lower + Self.lower.uppercased() + "0123456789_")
        case "$random.hexadecimal":
            return randomString(Int(args.first ?? "") ?? 8, alphabet: "0123456789abcdef")
        default: return nil
        }
    }

    private static let lower = "abcdefghijklmnopqrstuvwxyz"

    private func randomString(_ length: Int, alphabet: String) -> String {
        let chars = Array(alphabet)
        return String((0..<max(0, min(length, 4096))).map { _ in chars[randomInt(0...(chars.count - 1))] })
    }

    /// `"$random.integer(1, 10)"` → (`"$random.integer"`, ["1", "10"])
    static func call(_ name: String) -> (String, [String])? {
        guard let open = name.firstIndex(of: "("), name.hasSuffix(")") else { return nil }
        let fn = String(name[..<open])
        let inner = name[name.index(after: open)..<name.index(before: name.endIndex)]
        let args = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        return (fn, args)
    }
}
