import Foundation

/// The Data tab's "Variables used by this request": every `{{name}}` of the request's block
/// (URL, headers, body, scripts) with where its value comes from.
public struct RequestVariableUsage: Hashable, Sendable, Identifiable {
    public enum Origin: Hashable, Sendable {
        /// An environment file, the Keychain, `@var` of the file or `client.global` (catalog row).
        case defined(VariableCatalog.Candidate)
        /// `client.global.set("name", …)` in a response handler of an earlier request.
        case setByHandler(request: String)
        /// `request.variables.set("name", …)` in this request's pre-request script.
        case preRequestScript
        /// `$uuid`, `$timestamp`, `$random.*`…
        case dynamic
        /// `$auth.token("profile")` / `$auth.idToken("profile")`.
        case authProfile(String)
        /// `user.name`, `ids[0]`: a path into a structured value, resolved when the request runs.
        case path
        case unresolved
    }

    public var name: String
    public var origin: Origin
    public var id: String { name }

    public var value: String? {
        if case .defined(let c) = origin { c.value } else { nil }
    }

    public var isSecret: Bool {
        if case .defined(let c) = origin { c.source == .keychain || c.source == .privateEnv } else { false }
    }

    /// In order of first use within the block, each name once.
    public static func usage(of request: HTTPRequestDefinition, in file: HTTPFile, fileText: String,
                             catalog: VariableCatalog) -> [RequestVariableUsage] {
        let block = RequestFocus.text(of: RequestFocus.block(of: request, in: fileText), in: fileText)
        var seen = Set<String>()
        let names = VariableResolver.variableNames(in: block).filter { seen.insert($0).inserted }
        let ownScripts = request.preRequestScripts.compactMap(\.inlineCode).joined(separator: "\n")
        let preAssigned = VariableCatalog.scriptAssignedNames(in: ownScripts)
        return names.map { name in
            RequestVariableUsage(name: name, origin: origin(of: name, request: request, file: file, catalog: catalog, preAssigned: preAssigned))
        }
    }

    private static func origin(of name: String, request: HTTPRequestDefinition, file: HTTPFile,
                               catalog: VariableCatalog, preAssigned: Set<String>) -> Origin {
        if name.hasPrefix("$auth.") {
            let profile = name.split(separator: "\"").dropFirst().first.map(String.init)
                ?? name.split(separator: "'").dropFirst().first.map(String.init) ?? name
            return .authProfile(profile)
        }
        if name.hasPrefix("$") { return .dynamic }
        if preAssigned.contains(name) { return .preRequestScript }
        if let row = catalog.row(name) { return .defined(row.winner) }
        // Set by a response handler of an earlier request of the file.
        for other in file.requests where other.index < request.index {
            let code = other.responseHandlers.compactMap(\.inlineCode).joined(separator: "\n")
            if VariableCatalog.scriptAssignedNames(in: code).contains(name) {
                return .setByHandler(request: other.name ?? "\(other.method) \(other.url)")
            }
        }
        if name.contains(".") || name.contains("[") { return .path }
        return .unresolved
    }
}

extension RequestScript {
    /// The script's text when it is written in the file (nil for `> ./handler.js`).
    public var inlineCode: String? {
        if case .inline(let code) = source { code } else { nil }
    }
}
