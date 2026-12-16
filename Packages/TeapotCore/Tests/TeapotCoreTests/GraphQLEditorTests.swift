import Foundation
import Testing
@testable import TeapotCore

@Suite("GraphQL completion")
struct GraphQLCompletionTests {
    /// `|` marks the caret.
    func complete(_ marked: String) -> GQLCompletionResult {
        let offset = (marked as NSString).range(of: "|").location
        let text = marked.replacingOccurrences(of: "|", with: "")
        return GQLCompletion.complete(text, offset: offset, schema: GraphQLSamples.teaShop)
    }

    func labels(_ marked: String) -> [String] { complete(marked).items.map(\.label) }

    @Test func topLevelKeywords() {
        #expect(labels("|") == ["query", "mutation", "subscription", "fragment"])
        #expect(labels("mu|") == ["mutation"])
    }

    @Test func fieldsWithTypesDescriptionsAndDeprecation() {
        let r = complete("query { teas { | } }")
        #expect(r.context == "field")
        let names = r.items.map(\.label)
        #expect(names.contains("name") && names.contains("brewGuide") && names.contains("__typename") && names.contains("..."))
        let price = r.items.first { $0.label == "priceCents" }
        #expect(price?.detail == ": Int!")
        #expect(price?.documentation == "Price per 100 g, in cents.")
        let steep = r.items.first { $0.label == "steepSeconds" }
        #expect(steep?.isDeprecated == true)
        #expect(steep?.deprecationReason == "Use brewGuide.steepSeconds.")
        #expect(r.items.first { $0.label == "reviews" }?.detail == "(first: Int): [Review!]!")
        // Root fields, including introspection.
        #expect(labels("{ |").contains("__schema"))
        #expect(labels("mutation { | }") == ["placeOrder", "cancelOrder", "__typename", "..."])
    }

    @Test func prefixFilteringReplacesThePartialWord() {
        let r = complete("{ teas { na| } }")
        #expect(r.items.first?.label == "name")
        #expect(r.replaceRange == GQLSpan(9, 11))
        // Subsequence matches, deprecated items last.
        #expect(labels("{ teas { st| } }") == ["inStock", "steepSeconds"])
        #expect(labels("{ teas { name or| } }").first == "origin")
        #expect(labels("{ teas { origin { | } } }").prefix(3) == ["country", "region", "elevationMeters"])
    }

    @Test func argumentsSkipThoseAlreadyGiven() {
        let r = complete("{ teas(first: 2, |) { id } }")
        #expect(r.context == "argument")
        #expect(r.items.map(\.label) == ["filter"])
        #expect(r.items[0].insertText == "filter: ")
        #expect(labels("{ tea(|") == ["by"])
    }

    @Test func enumValuesBooleansAndInputObjectFields() {
        #expect(labels("{ teas(filter: { kind: | }) { id } }") == ["GREEN", "BLACK", "OOLONG", "WHITE", "PUERH", "null", "HERBAL"])
        #expect(labels("{ teas(filter: { inStock: | }) { id } }") == ["true", "false", "null"])
        let fields = complete("{ teas(filter: { kind: GREEN, | }) { id } }")
        #expect(fields.context == "input field")
        #expect(fields.items.map(\.label) == ["maxPriceCents", "inStock"])
        #expect(labels("mutation { placeOrder(input: { items: [{ | }] }) { id } }") == ["teaId", "grams"])
        #expect(complete("mutation { placeOrder(input: { items: [{ grams: 1 }], | }) { id } }").items.first { $0.label == "customerEmail" }?.isDeprecated == true)
    }

    @Test func variablesOfTheCurrentOperation() {
        #expect(labels("query Q($k: TeaKind, $n: Int) { teas(filter: { kind: $| }) { id } }") == ["k"])
        #expect(labels("query Q($k: TeaKind, $n: Int) { teas(first: |) { id } }") == ["null", "$n"])
        #expect(labels("query Q($id: ID!) { a: tea(by: {id: $id}) { id } } query R { order(id: $|) { id } }").isEmpty)
    }

    @Test func variableDefinitionTypes() {
        let r = labels("query Q($kind: |")
        #expect(r.contains("TeaKind") && r.contains("TeaFilter") && r.contains("Int"))
        #expect(!r.contains("Tea"))
        #expect(labels("query Q($kind: [Tea|") == ["TeaKind", "TeaFilter", "TeaLookup"])
    }

    @Test func fragmentsAndTypeConditions() {
        let text = "{ search(text: \"x\") { ... | } }\nfragment TeaBits on Tea { id }\nfragment OrderBits on Order { id }"
        let spread = labels(text)
        #expect(spread.contains("on") && spread.contains("TeaBits"))
        #expect(!spread.contains("OrderBits"))
        #expect(labels("{ search(text: \"x\") { ... on | } }") == ["SearchResult", "Tea", "Accessory"])
        #expect(labels("{ node(id: \"1\") { ... on | } }") == ["Node", "Tea", "Accessory", "Order"])
        #expect(labels("fragment F on |").contains("SearchResult"))
        #expect(labels("{ search(text: \"x\") { ... on Accessory { | } } }").contains("priceCents"))
    }

    @Test func directivesByLocation() {
        let field = labels("{ teas @| { id } }")
        #expect(field == ["include", "skip"])
        #expect(complete("{ teas @| { id } }").items.first?.detail == "(if: Boolean!)")
        #expect(labels("query Q @|").isEmpty)
        #expect(labels("{ teas { ...F @| } }") == ["include", "skip"])
    }

    @Test func noSuggestionsInsideComments() {
        #expect(labels("{ teas { # na|").isEmpty)
    }

    @Test func variablesBlockKeys() {
        let op = GQLParser.parse("query Q($id: ID!, $first: Int) { a: teas { id } }").document.operations[0]
        let items = GQLCompletion.variableKeys(for: op, existing: #"{ "id": "t-1" }"#)
        #expect(items.map(\.label) == ["first"])
        #expect(items[0].insertText == "\"first\": ")
    }
}

@Suite("GraphQL formatter and highlighting")
struct GraphQLFormatterTests {
    @Test func prettifyKeepsCommentsAndTemplates() {
        let input = """
        query Teas($kind:TeaKind,$first:Int=3) @cached { teas(filter:{kind:$kind,inStock:true},first:$first){ id,name # the name
        origin{country}  ...on Tea{ rating } ...TeaBits reviews(first: {{limit}}) @include(if: true) { stars } } }
        # a fragment
        fragment TeaBits on Tea { kind tags: brewGuide { grams } }
        """
        let expected = """
        query Teas($kind: TeaKind, $first: Int = 3) @cached {
          teas(filter: { kind: $kind, inStock: true }, first: $first) {
            id
            name # the name
            origin {
              country
            }
            ... on Tea {
              rating
            }
            ...TeaBits
            reviews(first: {{limit}}) @include(if: true) {
              stars
            }
          }
        }

        # a fragment
        fragment TeaBits on Tea {
          kind
          tags: brewGuide {
            grams
          }
        }
        """
        let out = GQLFormatter.format(input)
        #expect(out == expected)
        #expect(GQLFormatter.format(out) == expected) // idempotent
        // Formatting never changes the document.
        #expect(GQLParser.parse(out).document.operations.count == 1)
    }

    @Test func prettifyRequestBodyKeepsVariableOrder() {
        let body = "mutation($i:PlaceOrderInput!){placeOrder(input:$i){id}}\n{\"i\":{\"items\":[{\"teaId\":\"t-1\"}],\"note\":\"x\"}}"
        #expect(GQLFormatter.formatRequestBody(body) == """
        mutation($i: PlaceOrderInput!) {
          placeOrder(input: $i) {
            id
          }
        }

        {
          "i": {
            "items": [
              {
                "teaId": "t-1"
              }
            ],
            "note": "x"
          }
        }
        """)
    }

    @Test func highlightingInsideGraphQLRequests() {
        let text = """
        ### Teas
        GRAPHQL {{gql}}

        query Teas($k: TeaKind) { teas(filter: {kind: $k}) @include(if: true) { name } }

        { "k": "GREEN" }
        """
        let tokens = SyntaxHighlighter.tokens(for: text)
        func kinds(of word: String) -> [SyntaxToken.Kind] {
            let r = (text as NSString).range(of: word)
            return tokens.filter { $0.range.location == r.location && $0.range.length == r.length }.map(\.kind)
        }
        #expect(kinds(of: "query") == [.gqlKeyword])
        #expect(kinds(of: "TeaKind") == [.gqlType])
        #expect(kinds(of: "$k:") .isEmpty)
        #expect(tokens.contains { $0.kind == .gqlVariable && (text as NSString).substring(with: $0.range) == "$k" })
        #expect(tokens.contains { $0.kind == .gqlDirective && (text as NSString).substring(with: $0.range) == "@include" })
        #expect(kinds(of: "filter") == [.gqlArgument])
        #expect(kinds(of: "name") == [.gqlField])
        #expect(kinds(of: "\"k\"") == [.jsonKey])
        #expect(kinds(of: "\"GREEN\"") == [.jsonString])
        #expect(kinds(of: "{{gql}}").contains(.variable))
    }
}

@Suite("GraphQL editor analysis")
struct GraphQLAnalysisTests {
    @Test func diagnosticsAreMappedToFileOffsets() {
        let text = """
        GRAPHQL http://127.0.0.1/graphql

        query Q($id: ID!) {
          tea(by: { id: $id }) { nme }
        }

        { "id": "t-1", "extra": 1 }
        """
        let file = HTTPFileParser().parse(text)
        let a = GQLRequestAnalysis.analyze(file.requests[0], fileText: text, schema: GraphQLSamples.teaShop)!
        let messages = a.diagnostics.map { "\($0.message) @\((text as NSString).substring(with: $0.span.nsRange))" }
        #expect(messages.contains(#"Cannot query field "nme" on type "Tea". Did you mean "name"? @nme"#))
        #expect(messages.contains(#"Variable "extra" is not defined by operation "Q". @"extra""#))
        #expect(a.queryRange?.location == (text as NSString).range(of: "query Q").location)
        #expect(a.operation(atFileOffset: (text as NSString).range(of: "nme").location)?.name?.value == "Q")
    }

    @Test func missingVariablesAndInvalidJSON() {
        let noBlock = "GRAPHQL http://h/graphql\n\nquery Q($id: ID!) { order(id: $id) { id } }"
        let a = GQLRequestAnalysis.analyze(HTTPFileParser().parse(noBlock).requests[0], fileText: noBlock, schema: GraphQLSamples.teaShop)!
        #expect(a.diagnostics.map(\.message) == [#"Variable "$id" is required but there is no variables block."#])

        let bad = "GRAPHQL http://h/graphql\n\nquery Q($id: ID!) { order(id: $id) { id } }\n\n{ \"id\": }"
        let b = GQLRequestAnalysis.analyze(HTTPFileParser().parse(bad).requests[0], fileText: bad, schema: GraphQLSamples.teaShop)!
        #expect(b.diagnostics.map(\.message) == ["The variables block is not valid JSON."])

        let templated = "GRAPHQL http://h/graphql\n\nquery Q($first: Int!) { teas(first: $first) { id } }\n\n{ \"first\": {{limit}} }"
        let c = GQLRequestAnalysis.analyze(HTTPFileParser().parse(templated).requests[0], fileText: templated, schema: GraphQLSamples.teaShop)!
        #expect(c.diagnostics.isEmpty)

        let nullRequired = "GRAPHQL http://h/graphql\n\nquery Q($first: Int!) { teas(first: $first) { id } }\n\n{ \"first\": null }"
        let d = GQLRequestAnalysis.analyze(HTTPFileParser().parse(nullRequired).requests[0], fileText: nullRequired, schema: GraphQLSamples.teaShop)!
        #expect(d.diagnostics.map(\.message) == [#"Variable "$first" of non-null type "Int!" must not be null."#])
    }

    @Test func syntaxErrorsWithoutSchema() {
        let text = "GRAPHQL http://h/graphql\n\nquery { teas { id }"
        let a = GQLRequestAnalysis.analyze(HTTPFileParser().parse(text).requests[0], fileText: text, schema: nil)!
        #expect(a.diagnostics.first?.message.hasPrefix("Expected \"}\"") == true)
        #expect((text as NSString).substring(with: a.diagnostics[0].span.nsRange) == "{")
    }
}
