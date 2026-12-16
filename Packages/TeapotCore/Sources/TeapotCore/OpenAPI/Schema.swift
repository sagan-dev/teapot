import Foundation

/// A resolved JSON Schema (the OpenAPI subset). `allOf` is merged at parse time; `oneOf` /
/// `anyOf` stay as alternatives. Recursive `$ref`s produce a cyclic graph (the same instance
/// is reused), so walkers must limit their depth.
///
/// Instances are built by `OpenAPIParser` and not mutated afterwards.
public final class Schema: Hashable, @unchecked Sendable {
    public enum Additional: Sendable {
        case allowed
        case forbidden
        case schema(Schema)
    }

    public struct Property: Sendable {
        public var name: String
        public var schema: Schema
    }

    public struct Discriminator: Hashable, Sendable {
        public var propertyName: String
        /// value → schema name (`#/components/schemas/Cat` reduced to `Cat`).
        public var mapping: [String: String]
    }

    /// Non-null JSON types (`object`, `array`, `string`, `integer`, `number`, `boolean`);
    /// empty = any type.
    public var types: [String] = []
    /// `nullable: true` (3.0) or `"null"` in `type` (3.1).
    public var nullable = false
    /// `Order` for `#/components/schemas/Order`.
    public var refName: String?
    public var title: String?
    public var description: String?
    public var format: String?
    public var pattern: String?
    public var enumValues: [SpecValue]?
    /// From `x-enum-descriptions` / `x-enumDescriptions` (array or map) or `x-enumNames`.
    public var enumDescriptions: [String?] = []
    public var constValue: SpecValue?
    public var defaultValue: SpecValue?
    public var example: SpecValue?
    public var examples: [SpecValue] = []
    public var minimum: Double?
    public var maximum: Double?
    public var exclusiveMinimum: Double?
    public var exclusiveMaximum: Double?
    public var multipleOf: Double?
    public var minLength: Int?
    public var maxLength: Int?
    public var minItems: Int?
    public var maxItems: Int?
    public var uniqueItems = false
    public var minProperties: Int?
    public var maxProperties: Int?
    public var properties: [Property] = []
    public var required: [String] = []
    public var additionalProperties: Additional = .allowed
    public var items: Schema?
    public var oneOf: [Schema] = []
    public var anyOf: [Schema] = []
    public var discriminator: Discriminator?
    public var readOnly = false
    public var writeOnly = false
    public var deprecated = false

    public init() {}

    public static func == (lhs: Schema, rhs: Schema) -> Bool { lhs === rhs }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    // MARK: Convenience

    /// The main type: the single declared type, else inferred from keywords.
    public var primaryType: String? {
        if let t = types.first { return t }
        if !properties.isEmpty { return "object" }
        if items != nil { return "array" }
        if let e = enumValues?.first(where: { !$0.isNull }) { return e.typeName == "integer" && e.number != nil ? "integer" : e.typeName }
        if let c = constValue { return c.typeName }
        return nil
    }

    public var alternatives: [Schema] { oneOf.isEmpty ? anyOf : oneOf }
    public var hasAlternatives: Bool { !oneOf.isEmpty || !anyOf.isEmpty }

    public func property(_ name: String) -> Schema? { properties.first { $0.name == name }?.schema }
    public func isRequired(_ name: String) -> Bool { required.contains(name) }

    /// `string · uuid`, `integer`, `array<Order>`, `Order`, `string | null`.
    public var typeLabel: String {
        var base: String
        if let refName, primaryType == "object" || primaryType == nil { base = refName } else {
            switch primaryType {
            case "array": base = "array<\(items?.refName ?? items?.primaryType ?? "any")>"
            case let t?: base = t
            case nil: base = hasAlternatives ? alternatives.map { $0.refName ?? $0.title ?? $0.primaryType ?? "any" }.joined(separator: " | ") : "any"
            }
            if enumValues != nil, primaryType != nil { base = "enum" }
            if let format { base += " · \(format)" }
        }
        return nullable ? base + "?" : base
    }

    /// Human label for one `oneOf`/`anyOf` alternative.
    public func alternativeLabel(_ index: Int) -> String {
        let alt = alternatives[index]
        if let d = discriminator, let value = d.mapping.first(where: { $0.value == alt.refName })?.key { return value }
        return alt.title ?? alt.refName ?? alt.primaryType.map { $0.capitalized } ?? "Option \(index + 1)"
    }

    /// Description for an enum value (from `x-enum-descriptions` / `x-enumNames`).
    public func enumDescription(at index: Int) -> String? {
        enumDescriptions.indices.contains(index) ? enumDescriptions[index] : nil
    }

    /// The alternative merged with the parent's own properties (`type: object` + `oneOf`).
    public func merged(withAlternative index: Int) -> Schema {
        let alt = alternatives[index]
        guard !properties.isEmpty || !types.isEmpty else { return alt }
        let base = copy()
        base.oneOf = []
        base.anyOf = []
        base.mergeIn(alt)
        return base
    }


    // MARK: Building

    func copy() -> Schema {
        let s = Schema()
        s.types = types; s.nullable = nullable; s.refName = refName; s.title = title; s.description = description
        s.format = format; s.pattern = pattern; s.enumValues = enumValues; s.enumDescriptions = enumDescriptions
        s.constValue = constValue; s.defaultValue = defaultValue; s.example = example; s.examples = examples
        s.minimum = minimum; s.maximum = maximum; s.exclusiveMinimum = exclusiveMinimum; s.exclusiveMaximum = exclusiveMaximum
        s.multipleOf = multipleOf; s.minLength = minLength; s.maxLength = maxLength; s.minItems = minItems; s.maxItems = maxItems
        s.uniqueItems = uniqueItems; s.minProperties = minProperties; s.maxProperties = maxProperties
        s.properties = properties; s.required = required; s.additionalProperties = additionalProperties; s.items = items
        s.oneOf = oneOf; s.anyOf = anyOf; s.discriminator = discriminator
        s.readOnly = readOnly; s.writeOnly = writeOnly; s.deprecated = deprecated
        return s
    }

    /// `allOf` semantics: `other`'s constraints are added to this schema. Values already set
    /// here (the schema's own keywords) win for annotations; constraints are combined.
    func mergeIn(_ other: Schema, otherPropertiesFirst: Bool = false) {
        if types.isEmpty { types = other.types } else if !other.types.isEmpty {
            let common = types.filter(other.types.contains)
            types = common.isEmpty ? types : common
        }
        nullable = nullable && (other.nullable || other.types.isEmpty)
        title = title ?? other.title
        description = description ?? other.description
        format = format ?? other.format
        pattern = pattern ?? other.pattern
        enumValues = enumValues ?? other.enumValues
        if enumDescriptions.isEmpty { enumDescriptions = other.enumDescriptions }
        constValue = constValue ?? other.constValue
        defaultValue = defaultValue ?? other.defaultValue
        example = example ?? other.example
        if examples.isEmpty { examples = other.examples }
        minimum = [minimum, other.minimum].compactMap { $0 }.max()
        maximum = [maximum, other.maximum].compactMap { $0 }.min()
        exclusiveMinimum = [exclusiveMinimum, other.exclusiveMinimum].compactMap { $0 }.max()
        exclusiveMaximum = [exclusiveMaximum, other.exclusiveMaximum].compactMap { $0 }.min()
        multipleOf = multipleOf ?? other.multipleOf
        minLength = [minLength, other.minLength].compactMap { $0 }.max()
        maxLength = [maxLength, other.maxLength].compactMap { $0 }.min()
        minItems = [minItems, other.minItems].compactMap { $0 }.max()
        maxItems = [maxItems, other.maxItems].compactMap { $0 }.min()
        uniqueItems = uniqueItems || other.uniqueItems
        minProperties = [minProperties, other.minProperties].compactMap { $0 }.max()
        maxProperties = [maxProperties, other.maxProperties].compactMap { $0 }.min()
        // Properties keep declaration order; for the same name our definition wins.
        let (first, second) = otherPropertiesFirst ? (other.properties, properties) : (properties, other.properties)
        var merged = first
        for p in second {
            if let i = merged.firstIndex(where: { $0.name == p.name }) {
                if otherPropertiesFirst { merged[i] = p }
            } else {
                merged.append(p)
            }
        }
        properties = merged
        for r in other.required where !required.contains(r) { required.append(r) }
        if case .allowed = additionalProperties { additionalProperties = other.additionalProperties }
        items = items ?? other.items
        if oneOf.isEmpty { oneOf = other.oneOf }
        if anyOf.isEmpty { anyOf = other.anyOf }
        discriminator = discriminator ?? other.discriminator
        readOnly = readOnly || other.readOnly
        writeOnly = writeOnly || other.writeOnly
        deprecated = deprecated || other.deprecated
    }
}
