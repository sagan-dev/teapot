import Foundation
import Testing
@testable import TeapotCore
import TeapotGraphQLDemo

@Suite("GraphQL federation")
struct GraphQLFederationTests {
    let catalog = GQLSchemaBuilder.build(sdl: [GraphQLSamples.text("catalog.subgraph.graphqls")], federation: nil)
    let reviews = GQLSchemaBuilder.build(sdl: [GraphQLSamples.text("reviews.subgraph.graphqls")], federation: nil)

    @Test func subgraphSDLBuildsWithoutDeclaringFederationDefinitions() {
        #expect(catalog.diagnostics.isEmpty, "\(catalog.diagnostics.map(\.message))")
        #expect(reviews.diagnostics.isEmpty, "\(reviews.diagnostics.map(\.message))")
        let s = catalog.schema
        #expect(s.directives["key"]?.isRepeatable == true)
        #expect(s.directives["link"] != nil)
        #expect(s["_Any"]?.kind == .scalar && s["FieldSet"]?.kind == .scalar && s["link__Import"]?.kind == .scalar)
        #expect(s["_Service"]?.field("sdl") != nil)
        #expect(s.field("_entities", on: "Query")?.type.description == "[_Entity]!")
        #expect(s.field("_service", on: "Query")?.type.description == "_Service!")
        // Interfaces are not union members; only resolvable object entities are.
        #expect(s["_Entity"]?.unionMembers == ["Tea", "Video", "Article"])
        #expect(GQLFederation.version(of: s) == "Federation 2.5")
    }

    @Test func linkImportsRenamesAndNamespaces() {
        let links = GQLFederation.links(in: reviews.schema)
        #expect(links.count == 1)
        #expect(links[0].version == "2.5")
        #expect(links[0].namespace == "federation")
        let map = GQLFederation.directiveMap(for: reviews.schema)
        #expect(map["tag"] == "label")
        #expect(map["key"] == "key")
        #expect(map["inaccessible"] == "federation__inaccessible") // not imported → namespaced
        #expect(reviews.schema.directives["label"] != nil)
        #expect(reviews.schema.directives["tag"] == nil)
        // An unknown, un-imported @tag would be a validation error; the renamed one is fine.
        let bad = GQLSchemaBuilder.build(sdl: [GraphQLSamples.text("reviews.subgraph.graphqls") + "\ntype Extra { a: Int @tag(name: \"x\") }"], federation: nil)
        #expect(bad.diagnostics.contains { $0.message == #"Unknown directive "@tag"."# })
    }

    @Test func entitiesKeysAndAnnotations() {
        let catalogEntities = GQLFederation.entityInfo(catalog.schema)
        #expect(catalogEntities.map(\.typeName) == ["Tea", "Media", "Video", "Article"])
        let tea = catalogEntities[0]
        #expect(tea.keys == [GQLFederation.Key(fields: "id", resolvable: true), GQLFederation.Key(fields: "sku", resolvable: false)])
        #expect(tea.annotations.map(\.field) == ["name", "priceCents", "supplierCode"])
        #expect(catalogEntities[1].kind == .interface)

        let reviewEntities = GQLFederation.entityInfo(reviews.schema)
        let rTea = reviewEntities.first { $0.typeName == "Tea" }!
        #expect(rTea.annotations.map(\.directives) == [["@external"], ["@external"], [#"@override(from: "catalog")"#], [#"@requires(fields: "name priceCents")"#]])
        #expect(reviewEntities.first { $0.typeName == "Media" }?.isInterfaceObject == true)
        let review = reviews.schema["Review"]!
        #expect(GQLFederation.annotations(of: review.field("author")!, in: reviews.schema) == [#"@provides(fields: "displayName")"#])
        #expect(GQLFederation.annotations(of: review.field("text")!, in: reviews.schema) == [#"@label(name: "public")"#])
    }

    @Test func keyFieldSetsParseNestedSelections() {
        let fields = GQLFederation.KeyField.parse("id organization { id region { code } }")
        #expect(fields.map(\.name) == ["id", "organization"])
        #expect(fields[1].children.map(\.name) == ["id", "region"])
        #expect(fields[1].children[1].children.map(\.name) == ["code"])
    }

    @Test func entitiesQueryBuilder() {
        let entity = GQLFederation.entityInfo(reviews.schema).first { $0.typeName == "Tea" }!
        let (query, variables) = GQLFederation.entitiesQuery(for: entity, key: entity.keys[0], schema: reviews.schema)
        #expect(query == """
        query TeaEntities($representations: [_Any!]!) {
          _entities(representations: $representations) {
            __typename
            ... on Tea {
              id
              rating
              blurb
            }
          }
        }
        """)
        #expect(variables == """
        {
          "representations": [
            {
              "__typename": "Tea",
              "id": "1"
            }
          ]
        }
        """)
        // The built query is valid against the subgraph schema.
        #expect(GQLValidator.validate(GQLParser.parse(query).document, schema: reviews.schema).isEmpty)

        let nested = GQLSchemaBuilder.build(sdl: [#"""
        extend schema @link(url: "https://specs.apollo.dev/federation/v2.3", import: ["@key"])
        type Query { a: Int }
        type Org { id: ID! tier: Tier! }
        enum Tier { FREE PRO }
        type Seat @key(fields: "number org { id tier }") { number: Int! org: Org! label: String }
        """#], federation: nil)
        let seat = GQLFederation.entityInfo(nested.schema)[0]
        let built = GQLFederation.entitiesQuery(for: seat, key: seat.keys[0], schema: nested.schema, count: 2)
        #expect(built.query.contains("      org {\n        id\n        tier\n      }\n      label"))
        let reps = try? SpecValue.parseJSON(built.variables)["representations"]
        #expect(reps?.array?.count == 2)
        #expect(reps?.array?.first?.json(pretty: false) == #"{"__typename":"Seat","number":1,"org":{"id":"1","tier":"FREE"}}"#)
        #expect(GQLValidator.validate(GQLParser.parse(built.query).document, schema: nested.schema).isEmpty)
    }

    @Test func federationOneStyleExtensions() {
        let fed1 = GQLSchemaBuilder.build(sdl: ["""
        type Query { me: User }
        extend type Product @key(fields: "upc") {
          upc: String! @external
          inStock: Boolean
        }
        type User @key(fields: "id") { id: ID! }
        """], federation: nil)
        #expect(fed1.diagnostics.isEmpty, "\(fed1.diagnostics.map(\.message))")
        #expect(GQLFederation.version(of: fed1.schema) == "Federation 1")
        #expect(fed1.schema["_FieldSet"] != nil)
        #expect(fed1.schema["_Entity"]?.unionMembers == ["User", "Product"])
        #expect(GQLFederation.looksLikeSubgraph(GQLParser.parse("type A @key(fields: \"id\") { id: ID }").document))
        #expect(!GQLFederation.looksLikeSubgraph(GQLParser.parse("type A { id: ID }").document))
    }

    @Test func subgraphServerResolvesEntities() throws {
        let sdl = GraphQLSamples.text("reviews.subgraph.graphqls")
        let schema = GQLSchemaBuilder.build(sdl: [sdl], federation: true).schema
        let exec = GQLExecutor(schema: schema, resolver: TeaShopData().reviewsResolver(sdl: sdl))
        let service = exec.execute(query: GQLFederation.sdlQuery)
        #expect(service["data"]?["_service"]?["sdl"]?.string == sdl)
        let result = exec.execute(query: """
        query ($r: [_Any!]!) { _entities(representations: $r) { __typename ... on Tea { id rating blurb reviews { stars } } } }
        """, variables: try SpecValue.parseJSON(#"{"r":[{"__typename":"Tea","id":"t-1","name":"Morning Mist Sencha","priceCents":1450}]}"#))
        #expect(result["errors"] == nil, "\(result.json())")
        let tea = result["data"]?["_entities"]?.array?.first
        #expect(tea?["__typename"]?.string == "Tea")
        #expect(tea?["blurb"]?.string?.contains("Morning Mist Sencha") == true)
        #expect((tea?["reviews"]?.array?.count ?? 0) > 0)
    }
}
