import Foundation
import Testing
@testable import TeapotCore

enum GraphQLSamples {
    /// `samples/graphql` of the repository.
    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("samples/graphql")

    static func text(_ name: String) -> String {
        (try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)) ?? ""
    }

    static let teaShop: GQLSchema = GQLSchemaBuilder.build(sdl: text("teashop.graphqls")).schema
}

/// Substring of `text` covered by a diagnostic / token span.
func covered(_ text: String, _ span: GQLSpan) -> String { GQLSource(text).substring(span) }

@Suite("GraphQL lexer")
struct GraphQLLexerTests {
    @Test func punctuatorsNamesNumbersAndIgnoredTokens() {
        let (tokens, diagnostics) = GQLLexer.tokenize("\u{FEFF}query Q($n: Int = -12, $f: Float = 1.5e3) { a ... on T { b } }")
        #expect(diagnostics.isEmpty)
        let kinds = tokens.map(\.kind)
        #expect(kinds.prefix(6) == [.name, .name, .parenL, .dollar, .name, .colon])
        #expect(tokens.contains { $0.kind == .int && $0.value == "-12" })
        #expect(tokens.contains { $0.kind == .float && $0.value == "1.5e3" })
        #expect(tokens.contains { $0.kind == .spread })
        #expect(kinds.last == .eof)
        // Commas are insignificant.
        #expect(!tokens.contains { $0.value == "," })
    }

    @Test func stringEscapesIncludingUnicode() {
        let src = #""tab\tquote\" slash\/ é \u{1F375} 🍵""#
        let (tokens, diagnostics) = GQLLexer.tokenize(src)
        #expect(diagnostics.isEmpty)
        #expect(tokens[0].kind == .string)
        #expect(tokens[0].value == "tab\tquote\" slash/ é 🍵 🍵")
        #expect(tokens[0].span == GQLSpan(0, src.utf16.count))
    }

    @Test func invalidEscapesAreReportedWithRanges() {
        let (_, d1) = GQLLexer.tokenize(#""bad \x escape""#)
        #expect(d1.first?.message == #"Invalid character escape sequence: "\x""#)
        let (_, d2) = GQLLexer.tokenize(#""lone \uD83C surrogate""#)
        #expect(d2.first?.message.contains("lone leading surrogate") == true)
        let (_, d3) = GQLLexer.tokenize("\"unterminated\nquery")
        #expect(d3.first?.message == "Unterminated string")
        let (_, d4) = GQLLexer.tokenize("{ a(x: 0123) }")
        #expect(d4.first?.message == "Invalid number, unexpected digit after 0")
        let (_, d5) = GQLLexer.tokenize("{ a(x: 1.) }")
        #expect(d5.first?.message.contains("expected digit after '.'") == true)
        let (_, d6) = GQLLexer.tokenize("{ a(x: 12abc) }")
        #expect(d6.first?.message.contains("Invalid number") == true)
        let (_, d7) = GQLLexer.tokenize("{ a ? }")
        #expect(d7.first?.message == #"Unexpected character "?""#)
        #expect(d7.first?.span == GQLSpan(4, 5))
    }

    @Test func blockStringsAreDedented() {
        let src = "\"\"\"\n    Hello,\n      World!\n\n    Yours,\n      GraphQL. \\\"\"\"\n  \"\"\""
        let (tokens, diagnostics) = GQLLexer.tokenize(src)
        #expect(diagnostics.isEmpty)
        #expect(tokens[0].kind == .blockString)
        #expect(tokens[0].value == "Hello,\n  World!\n\nYours,\n  GraphQL. \"\"\"")
        #expect(GQLLexer.blockStringValue("  first line kept\n    a\n    b") == "  first line kept\na\nb")
        #expect(GQLLexer.blockStringValue("\n\n  only\n\n") == "only")
    }

    @Test func templatesFromHTTPFilesAreTokens() {
        let (tokens, _) = GQLLexer.tokenize("{ tea(id: {{teaId}}) { name } }")
        let template = tokens.first { $0.kind == .template }
        #expect(template?.value == "teaId")
        #expect(template?.span == GQLSpan(10, 19))
    }

    @Test func sourceLocations() {
        let source = GQLSource("query {\r\n  a\n  b\n}")
        #expect(source.location(of: 0) == GQLLocation(line: 1, column: 1))
        #expect(source.location(of: 11) == GQLLocation(line: 2, column: 3))
        #expect(source.offset(of: GQLLocation(line: 3, column: 3)) == 15)
        #expect(source.substring(GQLSpan(11, 12)) == "a")
    }
}

@Suite("GraphQL parser")
struct GraphQLParserTests {
    @Test func executableDocument() {
        let text = """
        query TeaCard($id: ID!, $first: Int = 3) @cached {
          tea(by: { id: $id }) {
            ...TeaSummary
            reviews(first: $first) @include(if: true) { stars }
            ... on Tea { inStock }
            ... @skip(if: false) { kind }
            alias: name
          }
        }
        fragment TeaSummary on Tea { id name }
        """
        let result = GQLParser.parse(text)
        #expect(result.diagnostics.isEmpty)
        let doc = result.document
        #expect(doc.operations.count == 1)
        #expect(doc.fragments.map(\.name.value) == ["TeaSummary"])
        let op = doc.operations[0]
        #expect(op.name?.value == "TeaCard")
        #expect(op.variableDefinitions.map(\.variable.value) == ["id", "first"])
        #expect(op.variableDefinitions[0].type.type == .nonNull(.named("ID")))
        #expect(op.variableDefinitions[1].defaultValue?.printed == "3")
        #expect(op.directives.map(\.name.value) == ["cached"])
        guard case .field(let tea) = op.selectionSet.selections[0] else { Issue.record("no field"); return }
        #expect(tea.arguments[0].value.printed == "{id: $id}")
        #expect(covered(text, tea.name.span) == "tea")
        let kinds = tea.selectionSet!.selections.map { sel -> String in
            switch sel {
            case .field(let f): "field:\(f.responseName)"
            case .fragmentSpread(let s): "spread:\(s.name.value)"
            case .inlineFragment(let i): "inline:\(i.typeCondition?.value ?? "-")"
            }
        }
        #expect(kinds == ["spread:TeaSummary", "field:reviews", "inline:Tea", "inline:-", "field:alias"])
        #expect(doc.operation(named: nil)?.name?.value == "TeaCard")
        #expect(doc.operation(at: (text as NSString).range(of: "inStock").location)?.name?.value == "TeaCard")
    }

    @Test func shorthandAndMultipleOperations() {
        let doc = GQLParser.parse("{ a }\nquery B { b }\nmutation C { c }").document
        #expect(doc.operations.count == 3)
        #expect(doc.operations[0].isShorthand)
        #expect(doc.operations[2].operation == .mutation)
        #expect(doc.operation(named: nil) == nil) // ambiguous
        #expect(doc.operation(named: "C")?.operation == .mutation)
    }

    @Test func valuesOfEveryKind() {
        let doc = GQLParser.parse(#"{ f(a: 1, b: -2.5, c: "s", d: """block""", e: true, g: null, h: ENUM, i: [1, [2]], j: {k: {l: $v}}, t: {{tpl}}) }"#).document
        guard case .field(let f)? = doc.operations.first?.selectionSet.selections.first else { Issue.record(); return }
        #expect(f.arguments.map(\.value.printed) == ["1", "-2.5", "\"s\"", "\"\"\"block\"\"\"", "true", "null", "ENUM", "[1, [2]]", "{k: {l: $v}}", "{{tpl}}"])
        #expect(f.arguments[8].value.containsVariables)
    }

    @Test func typeSystemDefinitionsAndExtensions() {
        let text = #"""
        """The schema"""
        schema @link(url: "x") { query: Root }
        "Root type"
        type Root implements A & B @key(fields: "id") {
          "the id" id: ID!
          list(first: Int = 10 @deprecated, "desc" after: String): [Item!]! @deprecated(reason: "old")
        }
        interface A { id: ID! }
        interface B implements A { id: ID! }
        union U = | Root | Item
        enum E { ONE @deprecated TWO }
        input In @oneOf { a: Int, b: String = "x" }
        scalar Date @specifiedBy(url: "https://example.com/date")
        directive @key(fields: String!) repeatable on OBJECT | INTERFACE
        extend type Root { extra: Int }
        extend schema { mutation: M }
        type Item { name: String }
        type M { do: Int }
        """#
        let result = GQLParser.parse(text)
        #expect(result.diagnostics.isEmpty)
        #expect(result.document.definitions.count == 13)
        guard case .type(let root) = result.document.definitions[1] else { Issue.record(); return }
        #expect(root.description == "Root type")
        #expect(root.interfaces.map(\.value) == ["A", "B"])
        #expect(root.fields[1].arguments[1].description == "desc")
        #expect(root.fields[1].type.type.description == "[Item!]!")
        guard case .directive(let d) = result.document.definitions[8] else { Issue.record(); return }
        #expect(d.isRepeatable)
        #expect(d.locations.map(\.value) == ["OBJECT", "INTERFACE"])
        guard case .type(let ext) = result.document.definitions[9] else { Issue.record(); return }
        #expect(ext.isExtension)
    }

    @Test func errorRecoveryKeepsTheRestOfTheDocument() {
        let text = "query A { tea( { name }\nquery B { teas { id } }"
        let result = GQLParser.parse(text)
        #expect(!result.diagnostics.isEmpty)
        #expect(result.document.operations.contains { $0.name?.value == "B" })

        let missingBrace = GQLParser.parse("query A {\n  teas {\n    id\n")
        #expect(missingBrace.document.operations.count == 1)
        #expect(missingBrace.diagnostics.contains { $0.message.hasPrefix("Expected \"}\"") })

        let unexpected = GQLParser.parse("query { a } }")
        #expect(unexpected.diagnostics.first?.message == "Expected a definition, found \"}\"")
        #expect(unexpected.diagnostics.first?.span == GQLSpan(12, 13))

        let emptySet = GQLParser.parse("query { }")
        #expect(emptySet.diagnostics.first?.message == "Expected Name, found \"}\"")
    }

    @Test func halfTypedQueriesStillParseForTheEditor() {
        let result = GQLParser.parse("query {\n  teas(first: 2) {\n    na")
        let op = result.document.operations.first
        guard case .field(let teas)? = op?.selectionSet.selections.first else { Issue.record(); return }
        #expect(teas.name.value == "teas")
        guard case .field(let partial)? = teas.selectionSet?.selections.first else { Issue.record(); return }
        #expect(partial.name.value == "na")
    }
}
