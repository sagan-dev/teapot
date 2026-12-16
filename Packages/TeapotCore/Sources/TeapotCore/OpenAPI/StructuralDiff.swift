import Foundation

/// A structural difference between an expected example and an actual response body.
public struct StructuralDifference: Hashable, Sendable, CustomStringConvertible {
    public enum Kind: Hashable, Sendable {
        /// In the example, not in the actual response.
        case missing
        /// In the actual response, not in the example.
        case extra
        case typeMismatch(expected: String, actual: String)
    }

    public var path: String
    public var kind: Kind

    public var description: String {
        switch kind {
        case .missing: "\(path): missing"
        case .extra: "\(path): extra field"
        case .typeMismatch(let e, let a): "\(path): expected \(e), got \(a)"
        }
    }
}

/// Compares shapes, not values: missing / extra object keys and type mismatches. Arrays are
/// compared by their first element (each actual element against the example's first one).
public enum StructuralDiff {
    public static func compare(expected: SpecValue, actual: SpecValue, maxDifferences: Int = 200) -> [StructuralDifference] {
        var out: [StructuralDifference] = []
        walk(expected, actual, path: "$", into: &out, limit: maxDifferences)
        return out
    }

    static func kind(_ v: SpecValue) -> String {
        switch v {
        case .int, .double: "number"
        default: v.typeName
        }
    }

    private static func walk(_ e: SpecValue, _ a: SpecValue, path: String, into out: inout [StructuralDifference], limit: Int) {
        guard out.count < limit else { return }
        // null on either side is compatible with anything (nullable fields).
        if e == .null || a == .null { return }
        guard kind(e) == kind(a) else {
            out.append(StructuralDifference(path: path, kind: .typeMismatch(expected: kind(e), actual: kind(a))))
            return
        }
        switch (e, a) {
        case (.object(let em), .object(let am)):
            for m in em {
                if let av = am.first(where: { $0.key == m.key })?.value {
                    walk(m.value, av, path: path + "." + m.key, into: &out, limit: limit)
                } else {
                    out.append(StructuralDifference(path: path + "." + m.key, kind: .missing))
                }
            }
            for m in am where !em.contains(where: { $0.key == m.key }) {
                out.append(StructuralDifference(path: path + "." + m.key, kind: .extra))
            }
        case (.array(let ea), .array(let aa)):
            guard let template = ea.first else { return }
            for (i, item) in aa.enumerated().prefix(50) {
                walk(template, item, path: "\(path)[\(i)]", into: &out, limit: limit)
            }
        default:
            break
        }
    }
}
