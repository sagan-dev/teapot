import Foundation
import Testing
@testable import TeapotCore

@Suite("Focused request")
struct RequestFocusTests {
    private let file = """
    @host = https://kettle.example
    # File notes

    ### List kettles
    GET {{host}}/kettles
    Accept: application/json

    > {% client.test("ok", () => client.assert(response.status === 200)) %}

    ### Boil
    < {% request.variables.set("t", "95") %}
    POST {{host}}/kettles/1/boil
    Content-Type: application/json

    {"target": {{t}}}

    <> 2026-01-01T120000.200.json

    ### Last
    GET {{host}}/last
    """

    @Test func blocksCoverTheirLines() throws {
        let parsed = HTTPFileParser().parse(file)
        #expect(parsed.requests.count == 3)
        let first = RequestFocus.block(of: parsed.requests[0], in: file)
        // File-level `@var`s and notes before the first `###` are not part of any request.
        #expect(first.firstLine == 4)
        #expect(RequestFocus.text(of: first, in: file).hasPrefix("### List kettles"))
        #expect(RequestFocus.text(of: first, in: file).hasSuffix("%}\n\n"))

        let boil = RequestFocus.block(of: parsed.requests[1], in: file)
        let boilText = RequestFocus.text(of: boil, in: file)
        #expect(boilText.hasPrefix("### Boil\n< {% request.variables.set"))
        #expect(boilText.contains("<> 2026-01-01T120000.200.json"))
        #expect(!boilText.contains("### Last"))
        #expect(boil.firstLine == 10)
        #expect(boil.local(12) == 3)
        #expect(boil.fileLine(3) == 12)
        #expect(boil.local(9) == nil)

        let last = RequestFocus.block(of: parsed.requests[2], in: file)
        #expect(RequestFocus.text(of: last, in: file) == "### Last\nGET {{host}}/last")
    }

    @Test func spliceKeepsEverythingElse() throws {
        for newline in ["\n", "\r\n"] {
            let text = file.replacingOccurrences(of: "\n", with: newline)
            let parsed = HTTPFileParser().parse(text)
            let block = RequestFocus.block(of: parsed.requests[1], in: text)
            let edited = RequestFocus.text(of: block, in: text).replacingOccurrences(of: "\"95\"", with: "\"100\"")
            let out = RequestFocus.splice(text, block: block, replacement: edited)
            let ns = text as NSString, o = out as NSString
            #expect(o.substring(to: block.range.location) == ns.substring(to: block.range.location))
            #expect(o.substring(from: block.range.location + (edited as NSString).length) == ns.substring(from: NSMaxRange(block.range)))
            #expect(out.contains("\"100\""))
            // Unchanged text round-trips byte for byte.
            #expect(RequestFocus.splice(text, block: block, replacement: RequestFocus.text(of: block, in: text)) == text)
        }
    }

    @Test func renamingAndSplitting() throws {
        let parsed = HTTPFileParser().parse(file)
        let block = RequestFocus.block(of: parsed.requests[1], in: file)
        let renamed = RequestFocus.splice(file, block: block,
                                          replacement: RequestFocus.text(of: block, in: file).replacingOccurrences(of: "### Boil", with: "### Boil fast"))
        #expect(HTTPFileParser().parse(renamed).requests[1].name == "Boil fast")
        // A new ### inside the block splits it: the focused index keeps the first part.
        let split = RequestFocus.splice(file, block: block, replacement: "### Boil\nPOST /a\n\n### New\nGET /b\n\n")
        let after = HTTPFileParser().parse(split)
        #expect(after.requests.count == 4)
        #expect(after.requests[1].name == "Boil")
    }

    @Test func neighbours() {
        #expect(RequestFocus.neighbour(of: 0, step: 1, count: 3) == 1)
        #expect(RequestFocus.neighbour(of: 2, step: 1, count: 3) == nil)
        #expect(RequestFocus.neighbour(of: 0, step: -1, count: 3) == nil)
    }
}
