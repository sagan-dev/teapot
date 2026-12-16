import Foundation
import Testing
@testable import TeapotCore

@Suite("GraphQL schema: SDL and introspection")
struct GraphQLSchemaTests {
    @Test func teaShopSDL() {
        let result = GQLSchemaBuilder.build(sdl: GraphQLSamples.text("teashop.graphqls"))
        #expect(result.diagnostics.isEmpty)
        let s = result.schema
        #expect(s.queryType == "Query")
        #expect(s.mutationType == "Mutation")
        #expect(s.subscriptionType == "Subscription")
        #expect(s.description?.hasPrefix("Tea Shop") == true)
        #expect(s["DateTime"]?.specifiedByURL == "https://scalars.graphql.org/andimarek/date-time")
        #expect(s["TeaLookup"]?.isOneOf == true)
        #expect(s["TeaKind"]?.enumValue("HERBAL")?.isDeprecated == true)
        #expect(s["Tea"]?.field("steepSeconds")?.deprecationReason == "Use brewGuide.steepSeconds.")
        #expect(s["PlaceOrderInput"]?.inputField("customerEmail")?.isDeprecated == true)
        #expect(s["OrderItemInput"]?.inputField("grams")?.defaultValue == "100")
        #expect(Set(s.possibleTypes(of: "Node")) == ["Tea", "Accessory", "Order"])
        #expect(s.possibleTypes(of: "SearchResult") == ["Tea", "Accessory"])
        #expect(s.directives["cacheControl"]?.locations == ["FIELD_DEFINITION", "OBJECT"])
        #expect(s.field("__typename", on: "Tea")?.type == .nonNull(.named("String")))
        #expect(s.field("__schema", on: "Query") != nil)
        #expect(s.field("__schema", on: "Tea") == nil)
        #expect(s.isSubType(.nonNull(.named("Tea")), of: .named("Node")))
        #expect(!s.isSubType(.named("Tea"), of: .nonNull(.named("Node"))))
    }

    @Test func extensionsMergeAndErrorsAreReported() {
        let result = GQLSchemaBuilder.build(sdl: [
            "type Query { a: Int }\nenum E { A }",
            "extend type Query { b: String }\nextend enum E { B }\ntype Query { c: Int }\ntype Broken { x: Missing }",
        ])
        #expect(result.schema["Query"]?.fields.map(\.name) == ["a", "b"])
        #expect(result.schema["E"]?.enumValues.map(\.name) == ["A", "B"])
        #expect(result.diagnostics.contains { $0.message == "There can be only one type named \"Query\"." })
        #expect(result.diagnostics.contains { $0.message == "Unknown type \"Missing\"." })
    }

    @Test func introspectionQueryAsksForTheCurrentSpec() {
        let q = GQLSchemaBuilder.introspectionQuery()
        #expect(q.contains("isRepeatable"))
        #expect(q.contains("specifiedByURL"))
        #expect(q.contains("args(includeDeprecated: true)"))
        #expect(q.contains("inputFields(includeDeprecated: true)"))
        #expect(!q.contains("isOneOf"))
        #expect(GQLSchemaBuilder.introspectionQuery(oneOf: true).contains("isOneOf"))
        let legacy = GQLSchemaBuilder.introspectionQuery(specifiedByURL: false, directiveIsRepeatable: false, schemaDescription: false, inputValueDeprecation: false)
        #expect(!legacy.contains("isRepeatable") && !legacy.contains("specifiedByURL") && !legacy.contains("includeDeprecated: true) { ...InputValue"))
        // The query itself is valid against the introspection types.
        let doc = GQLParser.parse(GQLSchemaBuilder.introspectionQuery(oneOf: true)).document
        #expect(GQLValidator.validate(doc, schema: GraphQLSamples.teaShop).isEmpty)
    }

    @Test func introspectionRoundTripPreservesTheSchema() throws {
        let original = GraphQLSamples.teaShop
        let json = SpecValue.object([SpecMember("data", .object([SpecMember("__schema", GQLSchemaBuilder.introspectionJSON(original))]))])
        let rebuilt = try GQLSchemaBuilder.build(introspection: try SpecValue.parseJSON(json.json()))
        #expect(rebuilt.queryType == "Query")
        #expect(rebuilt["TeaLookup"]?.isOneOf == true)
        #expect(rebuilt["DateTime"]?.specifiedByURL != nil)
        #expect(rebuilt["Tea"]?.field("reviews")?.argument("first")?.defaultValue == "5")
        #expect(rebuilt["PlaceOrderInput"]?.inputField("customerEmail")?.isDeprecated == true)
        // Applied directives (not visible in introspection) aside, the printed SDL is identical.
        let stripped = GQLSchemaBuilder.printSDL(original).replacingOccurrences(of: " @cacheControl(maxAge: 60)", with: "")
        #expect(GQLSchemaBuilder.printSDL(rebuilt) == stripped)
    }

    @Test func introspectionErrorsAreExplained() {
        #expect(throws: GQLSchemaError.self) {
            try GQLSchemaBuilder.build(introspection: try SpecValue.parseJSON(#"{"errors":[{"message":"Introspection is disabled"}]}"#))
        }
        do {
            _ = try GQLSchemaBuilder.build(introspection: try SpecValue.parseJSON(#"{"errors":[{"message":"Introspection is disabled"}]}"#))
        } catch {
            #expect(String(describing: error) == "Introspection failed: Introspection is disabled")
        }
    }

    @Test func printedSDLReparses() {
        let sdl = GQLSchemaBuilder.printSDL(GraphQLSamples.teaShop)
        #expect(sdl.contains("input TeaLookup @oneOf {"))
        #expect(sdl.contains("scalar DateTime @specifiedBy(url: \"https://scalars.graphql.org/andimarek/date-time\")"))
        #expect(sdl.contains("HERBAL @deprecated(reason: \"Herbal infusions moved to the tisane catalogue.\")"))
        #expect(sdl.contains("type Tea implements Node @cacheControl(maxAge: 60) {"))
        #expect(sdl.contains("directive @cacheControl(maxAge: Int) on FIELD_DEFINITION | OBJECT"))
        let again = GQLSchemaBuilder.build(sdl: sdl)
        #expect(again.diagnostics.isEmpty)
        #expect(GQLSchemaBuilder.printSDL(again.schema) == sdl)
    }

    @Test func cacheFileNames() {
        #expect(GQLSchemaStore.cacheFileName(for: URL(string: "https://api.teashop.example/graphql")!) == "api.teashop.example.graphql")
        #expect(GQLSchemaStore.cacheFileName(for: URL(string: "http://127.0.0.1:4000/graphql")!) == "127.0.0.1-4000.graphql")
        #expect(GQLSchemaStore.cacheFileName(for: URL(string: "ws://127.0.0.1:4000/graphql")!) == "127.0.0.1-4000.graphql")
        #expect(GQLSchemaStore.cacheFileName(for: URL(string: "http://127.0.0.1:4000/subgraphs/reviews")!) == "127.0.0.1-4000_subgraphs_reviews.graphql")
        #expect(GQLSchemaStore.httpEndpoint(URL(string: "wss://h.example/graphql")!).absoluteString == "https://h.example/graphql")
    }
}
