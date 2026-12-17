import Foundation
import Testing
@testable import TeapotCore

@Suite struct TemplatesTests {
    let fleet = """
    # Kettle Fleet: list kettles and boil one.
    # Runs against the built-in mock server.

    ### List kettles
    GET {{baseUrl}}/kettles

    ### Boil
    POST {{baseUrl}}/kettles/1/boil
    Content-Type: application/json

    < ./boil.json

    > ../shared/check.js

    ### Inline handler
    GET {{baseUrl}}/kettles
    > {% client.test("ok", () => true) %}
    <> 2026-01-01T000000.200.json
    """

    @Test func catalogInfo() {
        let info = TemplateCatalog.info(text: fleet, relativePath: "Kettle Fleet/fleet.http")
        #expect(info.title == "Fleet")
        #expect(info.summary == "Kettle Fleet: list kettles and boil one. Runs against the built-in mock server.")
        #expect(info.requestCount == 3)
        #expect(info.methods == ["GET", "POST"])
        #expect(TemplateCatalog.references(in: fleet) == ["./boil.json", "../shared/check.js", "2026-01-01T000000.200.json"])
    }

    @Test func scanSkipsHiddenFolders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tpl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Kettle Fleet"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".teapot"), withIntermediateDirectories: true)
        try fleet.write(to: root.appendingPathComponent("Kettle Fleet/fleet.http"), atomically: true, encoding: .utf8)
        try "GET http://127.0.0.1/a".write(to: root.appendingPathComponent("auth.http"), atomically: true, encoding: .utf8)
        try "GET http://127.0.0.1/s".write(to: root.appendingPathComponent(".teapot/scratch.http"), atomically: true, encoding: .utf8)
        #expect(TemplateCatalog.scan(root).map(\.relativePath) == ["auth.http", "Kettle Fleet/fleet.http"])
    }

    @Test func copyPlanRenamesAndKeepsReferences() {
        let taken: Set<String> = ["fleet.http", "fleet 2.http", "boil.json"]
        let plan = TemplateInstaller.plan(template: "Kettle Fleet/fleet.http", text: fleet,
                                          sameContents: { _, dest in
                                              dest == "boil.json" ? false : nil
                                          }, exists: { taken.contains($0) })
        #expect(plan.requestFile == "fleet 3.http")
        // ../shared/check.js resolves to shared/check.js in the templates and leaves the destination: skipped.
        #expect(plan.copies.map(\.source) == ["Kettle Fleet/fleet.http", "Kettle Fleet/2026-01-01T000000.200.json"])
        #expect(plan.copies.map(\.destination) == ["fleet 3.http", "2026-01-01T000000.200.json"])
        #expect(plan.keptExisting == ["boil.json"])
        #expect(TemplateInstaller.uniqueName("a/b.http", exists: { $0 == "a/b.http" }) == "a/b 2.http")
    }

    @Test func environmentMergeAddsOnlyWhatIsMissing() throws {
        let template = try EnvironmentDocument(kind: .publicFile, text: """
        {
          "mock": {"baseUrl": "http://127.0.0.1:4180", "token": {"keychain": true},
                   "Security": {"Auth": {"kettle": {"Type": "Mock", "Token": "fictional"}}}},
          "dev": {"baseUrl": "https://dev.kettle.example"}
        }
        """)
        let targetText = """
        {
          "dev": {
            "baseUrl": "https://mine.example",
            "user": "earl"
          }
        }

        """
        let target = try EnvironmentDocument(kind: .publicFile, text: targetText)
        let (merged, added) = TemplateInstaller.mergeEnvironments(template, into: target)
        #expect(added == ["mock"])
        #expect(merged.entry("baseUrl", in: "dev") == .value("https://mine.example"))
        #expect(merged.entry("baseUrl", in: "mock") == .value("http://127.0.0.1:4180"))
        #expect(merged.entry("token", in: "mock") == nil)            // secret references are not copied
        #expect(merged.authEntries(in: "mock").map(\.0) == ["kettle"])
        // The user's lines are untouched.
        #expect(merged.text.hasPrefix("{\n  \"dev\": {\n    \"baseUrl\": \"https://mine.example\",\n    \"user\": \"earl\"\n  }"))
    }

    @Test func editedSamples() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("smp-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        let bundled = base.appendingPathComponent("bundled"), copy = base.appendingPathComponent("copy")
        for d in [bundled, copy, copy.appendingPathComponent(".teapot")] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        try "GET http://127.0.0.1/a".write(to: bundled.appendingPathComponent("a.http"), atomically: true, encoding: .utf8)
        try "GET http://127.0.0.1/b".write(to: bundled.appendingPathComponent("b.http"), atomically: true, encoding: .utf8)
        try "GET http://127.0.0.1/a".write(to: copy.appendingPathComponent("a.http"), atomically: true, encoding: .utf8)
        try "GET http://127.0.0.1/b?x".write(to: copy.appendingPathComponent("b.http"), atomically: true, encoding: .utf8)
        try "GET http://127.0.0.1/mine".write(to: copy.appendingPathComponent("mine.http"), atomically: true, encoding: .utf8)
        try "{}".write(to: copy.appendingPathComponent(".teapot/collections.json"), atomically: true, encoding: .utf8)
        #expect(SamplesMigration.editedFiles(copy: copy, bundled: bundled) == ["b.http", "mine.http"])
    }
}
