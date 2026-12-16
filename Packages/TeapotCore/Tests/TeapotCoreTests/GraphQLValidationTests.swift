import Foundation
import Testing
@testable import TeapotCore

@Suite("GraphQL validation")
struct GraphQLValidationTests {
    struct Found: Equatable, CustomStringConvertible {
        var rule: String
        var message: String
        var at: String
        var warning: Bool
        var description: String { "\(rule) | \(message) | @\(at)\(warning ? " (warning)" : "")" }
    }

    func validate(_ text: String) -> [Found] {
        let parsed = GQLParser.parse(text)
        #expect(parsed.diagnostics.isEmpty, "syntax: \(parsed.diagnostics)")
        return GQLValidator.validate(parsed.document, schema: GraphQLSamples.teaShop).map {
            Found(rule: $0.rule, message: $0.message, at: covered(text, $0.span), warning: $0.severity == .warning)
        }
    }

    @Test func validDocumentHasNoDiagnostics() {
        let found = validate("""
        query Teas($kind: TeaKind, $first: Int = 3, $withReviews: Boolean!) {
          teas(filter: { kind: $kind, inStock: true }, first: $first) {
            ...TeaSummary
            reviews(first: 2) @include(if: $withReviews) { stars author }
          }
          search(text: "kettle") {
            __typename
            ... on Tea { name }
            ... on Accessory { name priceCents }
          }
          node(id: "t-1") { id ... on Order { status } }
          tea(by: { name: "Morning Mist Sencha" }) { id }
        }
        fragment TeaSummary on Tea { id name kind origin { country } }
        mutation Place($teaId: ID!) {
          placeOrder(input: { items: [{ teaId: $teaId }, { teaId: "t-2", grams: 50 }] }) { id totalCents }
        }
        subscription Watch($id: ID!) { orderStatusChanged(orderId: $id) { status } }
        """)
        #expect(found.isEmpty, "\(found)")
    }

    @Test func fieldsOnCorrectTypeWithSuggestions() {
        let found = validate("{ teas { nme origin { contry } } search(text: \"x\") { name } }")
        #expect(found.contains(Found(rule: "FieldsOnCorrectType", message: #"Cannot query field "nme" on type "Tea". Did you mean "name"?"#, at: "nme", warning: false)))
        #expect(found.contains(Found(rule: "FieldsOnCorrectType", message: #"Cannot query field "contry" on type "Origin". Did you mean "country"?"#, at: "contry", warning: false)))
        #expect(found.contains(Found(rule: "FieldsOnCorrectType",
                                     message: #"Cannot query field "name" on type "SearchResult". Did you mean to use an inline fragment on "Tea", "Accessory"?"#,
                                     at: "name", warning: false)))
    }

    @Test func argumentsKnownRequiredAndTyped() {
        let found = validate(#"{ tea { id } teas(frist: 2, first: "two") { id } order(id: 1, id: 2) { id } }"#)
        #expect(found.contains(Found(rule: "ProvidedRequiredArguments", message: #"Field "Query.tea" argument "by" of type "TeaLookup!" is required, but it was not provided."#, at: "tea", warning: false)))
        #expect(found.contains(Found(rule: "KnownArgumentNames", message: #"Unknown argument "frist" on field "Query.teas". Did you mean "first"?"#, at: "frist", warning: false)))
        #expect(found.contains(Found(rule: "ValuesOfCorrectType", message: #"Int cannot represent non-integer value: "two""#, at: "\"two\"", warning: false)))
        #expect(found.contains(Found(rule: "UniqueArgumentNames", message: #"There can be only one argument named "id"."#, at: "id", warning: false)))
    }

    @Test func inputObjectsEnumsAndOneOf() {
        let found = validate(#"""
        mutation {
          placeOrder(input: { items: [{ grams: 10 }], extra: 1 }) { id }
          cancelOrder(id: "o-1", reason: null) { status }
        }
        query { teas(filter: { kind: "GREEN" }) { id } a: teas(filter: { kind: BLUE }) { id } tea(by: { id: "1", name: "x" }) { id } b: tea(by: { id: null }) { id } }
        """#)
        #expect(found.contains(Found(rule: "ValuesOfCorrectType", message: #"Field "OrderItemInput.teaId" of required type "ID!" was not provided."#, at: "{ grams: 10 }", warning: false)))
        #expect(found.contains(Found(rule: "ValuesOfCorrectType", message: #"Field "extra" is not defined by type "PlaceOrderInput"."#, at: "extra", warning: false)))
        #expect(found.contains(Found(rule: "ValuesOfCorrectType", message: #"Enum "TeaKind" cannot represent non-enum value: "GREEN". Did you mean the enum value "GREEN"?"#, at: "\"GREEN\"", warning: false)))
        #expect(found.contains(Found(rule: "ValuesOfCorrectType", message: #"Value "BLUE" does not exist in "TeaKind" enum."#, at: "BLUE", warning: false)))
        #expect(found.contains(Found(rule: "ValuesOfCorrectType", message: #"OneOf Input Object "TeaLookup" must specify exactly one key."#, at: #"{ id: "1", name: "x" }"#, warning: false)))
        #expect(found.contains(Found(rule: "ValuesOfCorrectType", message: #"Field "TeaLookup.id" must be non-null."#, at: "null", warning: false)))
        #expect(found.contains { $0.rule == "LoneAnonymousOperation" })
    }

    @Test func scalarLeafs() {
        let found = validate("{ teas { name { x } origin } }")
        #expect(found.contains(Found(rule: "ScalarLeafs", message: #"Field "name" must not have a selection since type "String!" has no subfields."#, at: "{ x }", warning: false)))
        #expect(found.contains(Found(rule: "ScalarLeafs", message: #"Field "origin" of type "Origin" must have a selection of subfields. Did you mean "origin { ... }"?"#, at: "origin", warning: false)))
    }

    @Test func variablesDefinedUsedAndInAllowedPositions() {
        let found = validate("""
        query Q($unused: Int, $kind: String, $first: Int, $id: ID, $in: Tea, $dup: Int, $dup: Int) {
          teas(filter: { kind: $kind }, first: $first) { id }
          order(id: $id) { id }
          node(id: $missing) { id }
          x: teas(first: $dup) { id }
        }
        """)
        #expect(found.contains(Found(rule: "NoUnusedVariables", message: #"Variable "$unused" is never used in operation "Q"."#, at: "$unused: Int", warning: false)))
        #expect(found.contains(Found(rule: "VariablesInAllowedPosition", message: #"Variable "$kind" of type "String" used in position expecting type "TeaKind"."#, at: "$kind", warning: false)))
        #expect(found.contains(Found(rule: "VariablesInAllowedPosition", message: #"Variable "$id" of type "ID" used in position expecting type "ID!"."#, at: "$id", warning: false)))
        #expect(found.contains(Found(rule: "NoUndefinedVariables", message: #"Variable "$missing" is not defined by operation "Q"."#, at: "$missing", warning: false)))
        #expect(found.contains(Found(rule: "VariablesAreInputTypes", message: #"Variable "$in" cannot be non-input type "Tea"."#, at: "Tea", warning: false)))
        #expect(found.contains(Found(rule: "UniqueVariableNames", message: #"There can be only one variable named "$dup"."#, at: "$dup: Int", warning: false)))
        #expect(!found.contains { $0.message.contains("$first") })
    }

    @Test func variablesUsedInsideFragmentsCount() {
        let found = validate("""
        query Q($first: Int!) { teas { ...WithReviews } }
        fragment WithReviews on Tea { reviews(first: $first) { stars } }
        query R { teas { ...WithReviews } }
        """)
        #expect(found == [Found(rule: "NoUndefinedVariables", message: #"Variable "$first" is not defined by operation "R"."#, at: "$first", warning: false)])
    }

    @Test func fragmentsKnownUsedPossibleAndAcyclic() {
        let found = validate("""
        query { teas { ...Missing ...OnAccessory ...A } order(id: "1") { ... on Tea { id } } }
        fragment OnAccessory on Accessory { id }
        fragment A on Tea { ...B }
        fragment B on Tea { ...A }
        fragment Unused on Tea { id }
        fragment OnScalar on String { x }
        fragment OnUnknown on Coffee { x }
        """)
        #expect(found.contains(Found(rule: "KnownFragmentNames", message: #"Unknown fragment "Missing"."#, at: "Missing", warning: false)))
        #expect(found.contains(Found(rule: "PossibleFragmentSpreads",
                                     message: #"Fragment "OnAccessory" cannot be spread here as objects of type "Tea" can never be of type "Accessory"."#,
                                     at: "...OnAccessory", warning: false)))
        #expect(found.contains(Found(rule: "PossibleFragmentSpreads",
                                     message: #"Fragment cannot be spread here as objects of type "Order" can never be of type "Tea"."#,
                                     at: "... on Tea { id }", warning: false)))
        #expect(found.contains(Found(rule: "NoFragmentCycles", message: #"Cannot spread fragment "A" within itself via "B"."#, at: "A", warning: false)))
        #expect(found.contains(Found(rule: "NoUnusedFragments", message: #"Fragment "Unused" is never used."#, at: "Unused", warning: false)))
        #expect(found.contains(Found(rule: "FragmentsOnCompositeTypes", message: #"Fragment "OnScalar" cannot condition on non composite type "String"."#, at: "String", warning: false)))
        #expect(found.contains(Found(rule: "KnownTypeNames", message: #"Unknown type "Coffee"."#, at: "Coffee", warning: false)))
    }

    @Test func directivesKnownLocatedAndUnique() {
        let found = validate("query @include(if: true) { teas @skip(if: true) @skip(if: false) @cache { id @include } }")
        #expect(found.contains(Found(rule: "KnownDirectives", message: #"Directive "@include" may not be used on QUERY."#, at: "@include(if: true)", warning: false)))
        #expect(found.contains(Found(rule: "UniqueDirectivesPerLocation", message: #"The directive "@skip" can only be used once at this location."#, at: "@skip(if: false)", warning: false)))
        #expect(found.contains(Found(rule: "KnownDirectives", message: #"Unknown directive "@cache"."#, at: "@cache", warning: false)))
        #expect(found.contains(Found(rule: "ProvidedRequiredArguments", message: #"Directive "@include" argument "if" of type "Boolean!" is required, but it was not provided."#, at: "include", warning: false)))
    }

    @Test func operationsAndSubscriptions() {
        let found = validate("""
        query A { teas { id } }
        query A { teas { id } }
        subscription S { orderStatusChanged(orderId: "1") { id } __typename }
        """)
        #expect(found.contains(Found(rule: "UniqueOperationNames", message: #"There can be only one operation named "A"."#, at: "A", warning: false)))
        #expect(found.contains(Found(rule: "SingleFieldSubscriptions", message: #"Subscription "S" must select only one top level field."#, at: "__typename", warning: false)))
        #expect(found.contains(Found(rule: "SingleFieldSubscriptions", message: #"Subscription "S" must not select an introspection top level field."#, at: "__typename", warning: false)))
        let typeDefs = validate("type Extra { a: Int }\n{ teas { id } }")
        #expect(typeDefs.first?.rule == "ExecutableDefinitions")
    }

    @Test func deprecatedUsageIsAWarning() {
        let found = validate(#"""
        mutation { placeOrder(input: { items: [], customerEmail: "a@b.example" }) { id } }
        query { teas(filter: { kind: HERBAL }) { steepSeconds } }
        """#)
        #expect(found.contains(Found(rule: "NoDeprecated", message: "The field Tea.steepSeconds is deprecated. Use brewGuide.steepSeconds.", at: "steepSeconds", warning: true)))
        #expect(found.contains(Found(rule: "NoDeprecated", message: #"The enum value "TeaKind.HERBAL" is deprecated. Herbal infusions moved to the tisane catalogue."#, at: "HERBAL", warning: true)))
        #expect(found.contains(Found(rule: "NoDeprecated", message: "The input field PlaceOrderInput.customerEmail is deprecated. The signed-in customer is used.", at: "customerEmail", warning: true)))
    }

    @Test func overlappingFieldsCanBeMerged() {
        let found = validate("""
        query {
          teas { id: name id }
          a: teas(first: 1) { id }
          a: teas(first: 2) { id }
          search(text: "x") { ... on Tea { price: priceCents } ... on Accessory { price: name } }
          node(id: "1") { ... on Tea { n: name } ... on Order { n: status } }
          b: tea(by: {id: "1"}) { origin { c: country } }
          b: tea(by: {id: "1"}) { origin { c: region } }
        }
        """)
        #expect(found.contains(Found(rule: "OverlappingFieldsCanBeMerged",
                                     message: #"Fields "id" conflict because "name" and "id" are different fields. Use different aliases on the fields to fetch both if this was intentional."#,
                                     at: "id", warning: false)))
        #expect(found.contains { $0.message.hasPrefix(#"Fields "a" conflict because they have differing arguments."#) })
        #expect(found.contains { $0.message.hasPrefix(#"Fields "price" conflict because they return conflicting types "Int!" and "String!"."#) })
        // Different object types: same response name with different fields is fine…
        #expect(!found.contains { $0.message.hasPrefix(#"Fields "n" conflict because "name""#) })
        // …but leaf types must still agree.
        #expect(found.contains { $0.message.hasPrefix(#"Fields "n" conflict because they return conflicting types "String!" and "OrderStatus!""#) })
        #expect(found.contains { $0.message.hasPrefix(#"Fields "b" conflict because subfields "origin" conflict because subfields "c" conflict because "country" and "region" are different fields."#) })
    }

    @Test func templatesAreAcceptedAsValues() {
        #expect(validate("{ tea(by: { id: {{teaId}} }) { name } teas(first: {{limit}}) { id } }").isEmpty)
    }

    @Test func suggestionsUseEditDistance() {
        #expect(GQLValidator.suggestions("nme", ["name", "kind", "id"]) == ["name"])
        #expect(GQLValidator.didYouMean("prise", ["price", "priceCents", "rating"]) == #" Did you mean "price"?"#)
        #expect(GQLValidator.didYouMean("zzz", ["name"]) == "")
    }
}
