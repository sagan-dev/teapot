import Foundation
import Testing
@testable import TeapotCore

@Suite("import and run")
struct RunDirectiveTests {
    @Test func parsesImportAndRunLines() {
        let file = HTTPFileParser().parse("""
        import ./access-srv/device.http
        import new-requests.http

        ### Register and read back
        run #GET request to example server
        run #Register a device (@name=kettle-1, @count = 2)
        run ./health.http

        ### Plain
        GET https://example.com/
        """)
        #expect(file.imports == ["./access-srv/device.http", "new-requests.http"])
        #expect(file.requests.map(\.method) == ["RUN", "RUN", "RUN", "GET"])
        #expect(file.requests[0].name == "Register and read back")
        #expect(file.requests[1].name == nil)
        #expect(file.requests.map(\.index) == [0, 1, 2, 3])
        #expect(file.requests[1].requestLineRange.startLine == 6)
        #expect(file.isScenario)
        #expect(file.diagnostics.isEmpty)

        #expect(RunDirective.parse(file.requests[0].url) == RunDirective(target: .request("GET request to example server"), variables: [:]))
        #expect(RunDirective.parse(file.requests[1].url) == RunDirective(target: .request("Register a device"), variables: ["name": "kettle-1", "count": "2"]))
        #expect(RunDirective.parse(file.requests[2].url) == RunDirective(target: .file("./health.http"), variables: [:]))
        #expect(RunDirective.parse("#") == nil)
        // A request is not mistaken for a directive.
        #expect(!HTTPFileParser().parse("GET https://example.com/run").isScenario)
    }

    @Test func namesFromTitlesAndNameTags() {
        let device = HTTPFileParser().parse("""
        ### Get a device
        GET {{baseUrl}}/device/1

        ###
        # @name removeDevice
        DELETE {{baseUrl}}/device/1
        """)
        #expect(RunDirective.matches(device.requests[0], name: "Get a device"))
        #expect(RunDirective.matches(device.requests[1], name: "removeDevice"))
        let scenario = HTTPFileParser().parse("import device.http\nrun #Get a device\n")
        #expect(RunDirective.runnableNames(in: scenario, imported: [device]) == ["Get a device", "removeDevice"])
    }

    @Test func completesNamesAndFiles() throws {
        let text = "import ./device.http\n\nrun #dev"
        let result = try #require(RunCompletion.complete(text: text, offset: (text as NSString).length,
                                                          names: ["Get a device", "List teas"], files: ["./device.http"]))
        #expect(result.items.map(\.label) == ["#Get a device"])
        #expect((text as NSString).substring(with: result.replaceRange) == "#dev")
        let empty = "run "
        let all = try #require(RunCompletion.complete(text: empty, offset: 4, names: ["A"], files: ["./b.http"]))
        #expect(all.items.map(\.label) == ["#A", "./b.http"])
        let imp = "import "
        #expect(RunCompletion.complete(text: imp, offset: 7, names: ["A"], files: ["./b.http"])?.items.map(\.label) == ["./b.http"])
        #expect(RunCompletion.complete(text: "GET x", offset: 5, names: ["A"], files: []) == nil)
    }

    private func folder(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("run-\(UUID().uuidString)", isDirectory: true)
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        return root
    }

    /// Requests are prepared but not sent (invalid scheme): the resolved URL shows what ran.
    @Test func runsNamedRequestsOfImportedFilesWithOverrides() async throws {
        let root = try folder([
            "api/device.http": """
            @id = 1
            ### Get a device
            GET nohttp://example.invalid/device/{{id}}

            ### Remove a device
            DELETE nohttp://example.invalid/device/{{id}}
            """,
            "scenario.http": """
            import ./api/device.http

            ### Read twice
            run #Get a device
            run #Get a device (@id=42)
            run ./api/device.http
            run #Missing one
            """,
        ])
        let scenario = HTTPFileParser().parse(try String(contentsOf: root.appendingPathComponent("scenario.http"), encoding: .utf8))
        let runner = RequestRunner(globals: GlobalVariableStore())
        let results = await runner.runAll(context: RunContext(file: scenario, fileName: "scenario.http", baseDirectory: root))
        let urls = results.map { $0.prepared?.url.absoluteString }
        #expect(urls == ["nohttp://example.invalid/device/1", "nohttp://example.invalid/device/42",
                         "nohttp://example.invalid/device/1", "nohttp://example.invalid/device/1", nil])
        #expect(results.map(\.requestIndex) == [0, 1, 2, 2, 3])
        #expect(results.map(\.method) == ["GET", "GET", "GET", "DELETE", "RUN"])
        #expect(results.last?.error?.contains("Missing one") == true)
    }

    @Test func filesRunningEachOtherStop() async throws {
        let root = try folder(["a.http": "run ./b.http\n", "b.http": "run ./a.http\n"])
        let a = HTTPFileParser().parse("run ./b.http\n")
        let results = await RequestRunner(globals: GlobalVariableStore()).runAll(context: RunContext(file: a, baseDirectory: root))
        #expect(results.count == 1)
        #expect(results[0].error?.contains("nested") == true)
    }
}
