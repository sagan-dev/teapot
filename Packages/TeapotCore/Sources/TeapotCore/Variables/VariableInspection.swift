import Foundation

/// The `{{variable}}` under the pointer / finger in an editor line.
public enum VariableToken {
    /// The name and the UTF-16 range of `{{name}}` containing `offset`, nil elsewhere.
    public static func at(_ offset: Int, in text: String) -> (name: String, range: NSRange)? {
        let ns = text as NSString
        guard ns.length > 0, offset >= 0, offset <= ns.length else { return nil }
        let line = ns.lineRange(for: NSRange(location: min(offset, ns.length - 1), length: 0))
        var from = line.location
        while from < NSMaxRange(line) {
            let open = ns.range(of: "{{", range: NSRange(location: from, length: NSMaxRange(line) - from))
            guard open.location != NSNotFound else { return nil }
            let afterOpen = NSMaxRange(open)
            let close = ns.range(of: "}}", range: NSRange(location: afterOpen, length: NSMaxRange(line) - afterOpen))
            guard close.location != NSNotFound else { return nil }
            let token = NSRange(location: open.location, length: NSMaxRange(close) - open.location)
            if NSLocationInRange(offset, token) {
                let name = ns.substring(with: NSRange(location: afterOpen, length: close.location - afterOpen))
                    .trimmingCharacters(in: .whitespaces)
                return name.isEmpty ? nil : (name, token)
            }
            from = NSMaxRange(close)
        }
        return nil
    }
}

/// What the variable popover shows for one `{{name}}`: its value in the selected environment,
/// where it comes from, its value in every other environment of the scope, and a JWT's expiry.
public struct VariableInspection: Sendable {
    public struct EnvironmentValue: Hashable, Sendable, Identifiable {
        public var environment: String
        public var value: String?
        public var isSecret: Bool
        public var isSelected: Bool
        public var id: String { environment }
    }

    public var name: String
    public var origin: RequestVariableUsage.Origin
    public var value: String?
    public var isSecret: Bool
    public var otherEnvironments: [EnvironmentValue]
    public var jwtExpiry: Date?

    /// The value can be changed in place: env files, the Keychain, or `client.global` (session).
    public var isEditable: Bool {
        guard case .defined(let c) = origin else { return false }
        return [.publicEnv, .privateEnv, .keychain, .global].contains(c.source)
    }

    /// - Parameters:
    ///   - catalog: the selected environment's catalog.
    ///   - environments: every environment of the file's scope with its catalog (for comparison).
    public static func inspect(name: String, request: HTTPRequestDefinition?, file: HTTPFile?,
                               catalog: VariableCatalog, selected: String?,
                               environments: [(name: String, catalog: VariableCatalog)]) -> VariableInspection {
        let origin: RequestVariableUsage.Origin
        if let request, let file {
            let own = request.preRequestScripts.compactMap(\.inlineCode).joined(separator: "\n")
            origin = RequestVariableUsage.origin(of: name, request: request, file: file, catalog: catalog,
                                                 preAssigned: VariableCatalog.scriptAssignedNames(in: own))
        } else if name.hasPrefix("$") {
            origin = name.hasPrefix("$auth.") ? .authProfile(String(name.split(separator: "\"").dropFirst().first ?? "")) : .dynamic
        } else if let row = catalog.row(name) {
            origin = .defined(row.winner)
        } else {
            origin = .unresolved
        }
        let usage = RequestVariableUsage(name: name, origin: origin)
        var others: [EnvironmentValue] = []
        if case .defined(let c) = origin, [.publicEnv, .privateEnv, .keychain].contains(c.source) || c.scope == EnvironmentSet.sharedKey {
            others = environments.map { env in
                let candidate = env.catalog.row(name)?.winner
                return EnvironmentValue(environment: env.name, value: candidate?.value,
                                        isSecret: candidate.map { $0.source == .keychain || $0.source == .privateEnv } ?? false,
                                        isSelected: env.name == selected)
            }
        } else if origin == .unresolved {
            others = environments.compactMap { env in
                guard let candidate = env.catalog.row(name)?.winner else { return nil }
                return EnvironmentValue(environment: env.name, value: candidate.value,
                                        isSecret: candidate.source == .keychain || candidate.source == .privateEnv, isSelected: false)
            }
        }
        let expiry = usage.value.flatMap { JWT.candidates(in: $0).first }.flatMap { try? JWT($0) }?.expiresAt
        return VariableInspection(name: name, origin: origin, value: usage.value, isSecret: usage.isSecret,
                                  otherEnvironments: others, jwtExpiry: expiry)
    }
}
