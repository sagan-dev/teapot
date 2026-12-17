import Foundation
import Testing
@testable import TeapotCore

/// Compatibility corpus: public Postman collections are downloaded at test time, imported and run
/// live against their public APIs. Opt-in (network, slow):
///
///     TEAPOT_CORPUS_CACHE=/path/to/cache swift test --filter PostmanCorpus
///
/// The cache folder keeps the downloads and `results.md`; nothing of it is committed
/// (see docs/postman-compatibility.md for the latest results).
@Suite("Postman compatibility corpus", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["TEAPOT_CORPUS_CACHE"] != nil))
struct PostmanCorpusTests {
    struct Source {
        var name: String
        var file: String
        var url: String
        /// Values the collection expects from a Postman environment that is not published with it.
        var environment: [String: String] = [:]
    }

    static let sources: [Source] = [
        Source(name: "Postman Echo", file: "postman-echo.json",
               url: "https://raw.githubusercontent.com/postmanlabs/newman/HEAD/test/integration/echo-v2.postman_collection.json"),
        Source(name: "JSONPlaceholder", file: "jsonplaceholder.json",
               url: "https://raw.githubusercontent.com/eviltester/automating-rest-api/HEAD/api-frontends/postman/collections/jsonplaceholder.typicode.com.postman_collection.json"),
        Source(name: "PokeAPI", file: "pokeapi.json",
               url: "https://raw.githubusercontent.com/automateyournetwork/PythonPostmanPokemon/HEAD/postman/PokeAPI.postman_collection.json"),
        Source(name: "Rick and Morty", file: "rick-and-morty.json",
               url: "https://raw.githubusercontent.com/loopDelicious/rick-and-morty-postman/HEAD/Rick%20and%20Morty%20API.postman_collection.json"),
        Source(name: "Countries GraphQL", file: "countries-graphql.json",
               url: "https://raw.githubusercontent.com/dsolisp/PostmanProject/HEAD/collections/04-expert/Module-07-GraphQL-Advanced.postman_collection.json"),
        Source(name: "Restful Booker", file: "restful-booker.json",
               url: "https://raw.githubusercontent.com/evenevanlinden/restful-booker-api-test-collection/HEAD/Restful%20Booker%20Test%20Collection.postman_collection.json",
               environment: ["baseUrl": "https://restful-booker.herokuapp.com"]),
        Source(name: "ReqRes", file: "reqres.json",
               url: "https://raw.githubusercontent.com/MILIND-SINGHAL/Reqres-API-Automated-Testing-Suite/HEAD/Reqres_API_Automated_Testing_Suite.postman_collection.json"),
    ]

    struct Row {
        var name = ""
        var imported = 0
        var scripts = 0
        var scriptsTranslated = 0
        var todoLines = 0
        var sent = 0
        var skipped = 0
        var succeeded = 0
        var clientErrors = 0
        var throttled = 0
        var failed = 0
        var testsPassed = 0
        var tests = 0
        var warnings = 0
        var notes: [String] = []

        var markdown: String {
            "| \(name) | \(imported) | \(scriptsTranslated)/\(scripts) | \(todoLines) | \(sent) | \(skipped) | \(succeeded) | \(clientErrors) | \(throttled) | \(failed) | \(testsPassed)/\(tests) |"
        }
    }

    static let header = """
    | Collection | Requests imported | Scripts fully translated | TODO lines | Sent | Skipped | 2xx/3xx | Other 4xx | 429/5xx | Errors | Tests passed |
    |---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
    """

    @Test func importAndRunPublicCollections() async throws {
        let cache = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TEAPOT_CORPUS_CACHE"]!)
        let only = ProcessInfo.processInfo.environment["TEAPOT_CORPUS_ONLY"]
        let downloads = cache.appendingPathComponent("downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        var rows: [Row] = []
        var log: [String] = []
        for source in Self.sources where only == nil || source.name == only {
            let local = downloads.appendingPathComponent(source.file)
            if !FileManager.default.fileExists(atPath: local.path) {
                let (data, response) = try await URLSession.shared.data(from: URL(string: source.url)!)
                try #require((response as? HTTPURLResponse)?.statusCode == 200, "\(source.name): download failed")
                try data.write(to: local)
            }
            let (row, lines) = try await run(source, data: Data(contentsOf: local),
                                             work: cache.appendingPathComponent("work/\(source.file.replacingOccurrences(of: ".json", with: ""))"))
            rows.append(row)
            log += ["## \(source.name)"] + lines + [""]
        }
        let table = ([Self.header] + rows.map(\.markdown)).joined(separator: "\n")
        try (table + "\n").write(to: cache.appendingPathComponent("results.md"), atomically: true, encoding: .utf8)
        try log.joined(separator: "\n").write(to: cache.appendingPathComponent("details.md"), atomically: true, encoding: .utf8)
        print(table)
        for row in rows { #expect(row.imported > 0, "\(row.name) imported nothing") }
    }

    /// Imports one collection into `work` and runs its requests in order: sequential, a short pause
    /// between requests, `DELETE` skipped. 429 and 5xx are counted apart from importer problems.
    func run(_ source: Source, data: Data, work: URL) async throws -> (Row, [String]) {
        try? FileManager.default.removeItem(at: work)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let result = try PostmanImporter.importCollection(data)
        try result.apply(to: work)
        var row = Row(name: source.name)
        row.imported = result.report.requests
        row.scripts = result.report.scripts
        row.scriptsTranslated = result.report.scriptsFullyTranslated
        row.todoLines = result.report.todoLines
        row.warnings = result.report.warnings.count
        var lines = result.report.warnings.map { "- warning: \($0.request.map { "\($0): " } ?? "")\($0.message)" }

        let store = try EnvironmentStore.load(from: work)
        let env = store.environmentNames.contains("dev") ? "dev" : store.environmentNames.first
        let variables = source.environment.merging(store.variables(for: env, secrets: InMemorySecretStore())) { _, imported in imported }
        let globals = GlobalVariableStore()
        let runner = RequestRunner(globals: globals)
        let jar = CookieJar()
        for imported in result.files {
            let url = work.appendingPathComponent(imported.path)
            let file = HTTPFileParser().parse(imported.contents)
            for d in file.diagnostics { lines.append("- parse \(imported.path):\(d.line): \(d.message)") }
            for def in file.requests {
                if def.method == "DELETE" {
                    row.skipped += 1
                    continue
                }
                var context = RunContext(file: file, fileName: url.lastPathComponent, baseDirectory: url.deletingLastPathComponent(),
                                         environment: variables, settings: ExecutionSettings(timeout: 20))
                context.cookieJar = jar
                let results = await runner.run(def, context: context)
                for r in results {
                    row.sent += 1
                    let status = r.response?.statusCode
                    switch status {
                    case .some(429), .some(500...599): row.throttled += 1
                    case .some(200..<400): row.succeeded += 1
                    case .some(400..<500): row.clientErrors += 1
                    default: row.failed += 1
                    }
                    row.tests += r.tests.count
                    row.testsPassed += r.tests.filter(\.passed).count
                    let name = r.requestName
                    if let e = r.error { lines.append("- \(name): error: \(e)") }
                    if let e = r.scriptError { lines.append("- \(name): script error: \(e)") }
                    if let s = status, !(200..<400).contains(s) { lines.append("- \(name): HTTP \(s)") }
                    for t in r.tests where !t.passed { lines.append("- \(name): test failed: \(t.name) \(t.message ?? "")") }
                }
                try await Task.sleep(for: .milliseconds(400))
            }
        }
        return (row, lines)
    }
}
