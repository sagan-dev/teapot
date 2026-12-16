import Foundation

/// JetBrains-style environment files:
/// `http-client.env.json` (shared, committed) and `http-client.private.env.json` (secrets, git-ignored).
///
/// ```json
/// { "$shared": { "apiVersion": "v1" },
///   "dev":  { "host": "http://localhost:8080" },
///   "prod": { "host": "https://api.example.com" } }
/// ```
/// Values may be strings, numbers or booleans; objects/arrays are kept as compact JSON.
public struct EnvironmentSet: Hashable, Sendable {
    public static let publicFileName = "http-client.env.json"
    public static let privateFileName = "http-client.private.env.json"
    public static let sharedKey = "$shared"

    /// Environment name → variables. Does not contain `$shared`.
    public private(set) var environments: [String: [String: String]]
    public private(set) var shared: [String: String]

    public init(environments: [String: [String: String]] = [:], shared: [String: String] = [:]) {
        self.environments = environments
        self.shared = shared
    }

    public var names: [String] { environments.keys.sorted() }

    /// Parses a single env file.
    public static func parse(_ data: Data) throws -> EnvironmentSet {
        let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        guard let root = object as? [String: Any] else { throw EnvironmentError.notAnObject }
        var envs: [String: [String: String]] = [:]
        var shared: [String: String] = [:]
        for (name, value) in root {
            guard let dict = value as? [String: Any] else { continue }
            // `Security` (OAuth configurations) and `{"keychain": true}` references are not values.
            let vars = dict.filter { key, value in
                guard let obj = value as? [String: Any] else { return true }
                return !EnvironmentDocument.configurationKeys.contains(key) && obj["keychain"] == nil
            }.compactMapValues(stringify)
            if name == sharedKey { shared = vars } else { envs[name] = vars }
        }
        return EnvironmentSet(environments: envs, shared: shared)
    }

    /// Merges `other` over `self` (per variable; `other` wins).
    public func merging(_ other: EnvironmentSet) -> EnvironmentSet {
        var envs = environments
        for (name, vars) in other.environments {
            envs[name, default: [:]].merge(vars) { _, new in new }
        }
        return EnvironmentSet(environments: envs, shared: shared.merging(other.shared) { _, new in new })
    }

    /// Public + private files from `directory`; the private file overrides the public one.
    /// Missing files are fine; malformed files throw.
    public static func load(from directory: URL) throws -> EnvironmentSet {
        var result = EnvironmentSet()
        for name in [publicFileName, privateFileName] {
            let url = directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let data = try Data(contentsOf: url)
            do {
                result = result.merging(try parse(data))
            } catch {
                throw EnvironmentError.invalidFile(name: name, underlying: String(describing: error))
            }
        }
        return result
    }

    /// Variables for `name`: `$shared` first, then the selected environment over it.
    public func variables(for name: String?) -> [String: String] {
        guard let name, let env = environments[name] else { return shared }
        return shared.merging(env) { _, new in new }
    }

    private static func stringify(_ value: Any) -> String? {
        switch value {
        case let s as String: return s
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
            return n.stringValue
        case is NSNull: return nil
        default:
            guard JSONSerialization.isValidJSONObject(value),
                  let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return nil }
            return String(data: data, encoding: .utf8)
        }
    }
}

public enum EnvironmentError: Error, Equatable, CustomStringConvertible {
    case notAnObject
    case invalidFile(name: String, underlying: String)

    public var description: String {
        switch self {
        case .notAnObject: "Environment file must contain a JSON object"
        case .invalidFile(let name, let underlying): "\(name): \(underlying)"
        }
    }
}
