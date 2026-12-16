import Foundation

/// Builds a plausible example value from a schema (used when a spec has no example).
/// Priority: `example` / `examples` / `default` / `const` / first `enum` value, then a value
/// per type and format. Recursive schemas are cut at `maxDepth`.
public enum SchemaSampler {
    public static func sample(_ schema: Schema, direction: SchemaValidator.Direction = .response, maxDepth: Int = 6) -> SpecValue {
        make(schema, direction: direction, depth: 0, maxDepth: maxDepth)
    }

    private static func make(_ s: Schema, direction: SchemaValidator.Direction, depth: Int, maxDepth: Int) -> SpecValue {
        if let e = s.example ?? s.examples.first ?? s.defaultValue ?? s.constValue ?? s.enumValues?.first { return e }
        if s.hasAlternatives, let first = s.alternatives.indices.first {
            return make(s.merged(withAlternative: first), direction: direction, depth: depth + 1, maxDepth: maxDepth)
        }
        guard depth < maxDepth else { return .null }
        switch s.primaryType {
        case "object":
            var members: [SpecMember] = []
            for p in s.properties {
                if direction == .request, p.schema.readOnly { continue }
                if direction == .response, p.schema.writeOnly { continue }
                members.append(SpecMember(p.name, make(p.schema, direction: direction, depth: depth + 1, maxDepth: maxDepth)))
            }
            return .object(members)
        case "array":
            guard let items = s.items else { return .array([]) }
            return .array([make(items, direction: direction, depth: depth + 1, maxDepth: maxDepth)])
        case "integer":
            return .int(Int(s.minimum ?? s.exclusiveMinimum.map { $0 + 1 } ?? 0))
        case "number":
            return .double(s.minimum ?? s.exclusiveMinimum.map { $0 + 0.5 } ?? 0)
        case "boolean":
            return .bool(true)
        case "string":
            switch s.format {
            case "date-time": return .string("2026-01-01T12:00:00Z")
            case "date": return .string("2026-01-01")
            case "uuid": return .string("00000000-0000-4000-8000-000000000000")
            case "email": return .string("user@example.com")
            case "uri", "url": return .string("https://example.com")
            case "binary", "byte": return .string("")
            default: return .string("string")
            }
        default:
            return .null
        }
    }
}
