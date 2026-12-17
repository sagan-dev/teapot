import Foundation

/// JSON Schema validation for scripts (`jsonSchema.validate(data, schema)`, the translation of
/// Postman's `tv4` and `pm.response.to.have.jsonSchema`): the subset `SchemaValidator` knows —
/// `type`, `required`, `properties`, `additionalProperties`, `items`, `enum`, `const`,
/// `minimum` / `maximum` (+ exclusive), `multipleOf`, `minLength` / `maxLength`, `pattern`,
/// `format`, `minItems` / `maxItems`, `uniqueItems`, `min/maxProperties`, `allOf` / `anyOf` /
/// `oneOf` and local `$ref`s. Other keywords (`not`, `if` / `then`, `patternProperties`, …) are ignored.
public enum JSONSchemaCheck {
    public struct Problem: Hashable, Sendable {
        public var path: String
        public var message: String
    }

    public static func validate(instanceJSON: String, schemaJSON: String) -> [Problem] {
        let instance: SpecValue
        let schemaValue: SpecValue
        do {
            instance = try SpecValue.parseJSON(instanceJSON)
            schemaValue = try SpecValue.parseJSON(schemaJSON)
        } catch {
            return [Problem(path: "$", message: "not valid JSON: \(error)")]
        }
        return validate(instance, schema: schemaValue)
    }

    public static func validate(_ instance: SpecValue, schema: SpecValue) -> [Problem] {
        let schema = OpenAPIParser.jsonSchema(schema)
        return SchemaValidator(direction: .response).validate(instance, against: schema)
            .map { Problem(path: $0.jsonPath, message: $0.message) }
    }
}
