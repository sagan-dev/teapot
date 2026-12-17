import Foundation
import Testing
@testable import TeapotCore

@Suite("CSV parsing (RFC 4180)")
struct CSVTests {
    @Test func headerBecomesColumnsAndRowsFollow() throws {
        let t = try CSVParser.parse("tea,quantity\r\nSencha,2\r\nEarl Grey,1\r\n")
        #expect(t.columns == ["tea", "quantity"])
        #expect(t.rows == [["Sencha", "2"], ["Earl Grey", "1"]])
        #expect(t.delimiter == ",")
        #expect(t.warnings.isEmpty)
        #expect(t.values(of: "quantity") == ["2", "1"])
    }

    @Test func quotedFieldsWithDelimitersQuotesAndNewlines() throws {
        let t = try CSVParser.parse("name,note\n\"Doe, Jane\",\"said \"\"hi\"\"\"\n\"multi\nline\",x\n")
        #expect(t.rows == [["Doe, Jane", "said \"hi\""], ["multi\nline", "x"]])
    }

    @Test func crlfInsideQuotesIsKept() throws {
        let t = try CSVParser.parse("a,b\r\n\"1\r\n2\",3\r\n")
        #expect(t.rows == [["1\r\n2", "3"]])
    }

    @Test func utf8BOMIsSkipped() throws {
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data("email;name\nann@example.com;Ann\n".utf8))
        let t = try CSVParser.parse(data: data)
        #expect(t.columns == ["email", "name"])
        #expect(t.delimiter == ";")
        #expect(t.rows == [["ann@example.com", "Ann"]])
    }

    @Test func utf16WithBOMDecodes() throws {
        let data = "id,tea\n1,Gyokuro\n".data(using: .utf16)! // includes a BOM
        let t = try CSVParser.parse(data: data)
        #expect(t.rows == [["1", "Gyokuro"]])
    }

    @Test func windows1252Fallback() throws {
        let data = Data([0x74, 0x65, 0x61, 0x0A, 0x43, 0x61, 0x66, 0xE9, 0x0A]) // "tea\nCafé" in CP1252
        let t = try CSVParser.parse(data: data)
        #expect(t.rows == [["Café"]])
    }

    @Test func semicolonDetectedWhenCommasAreInsideQuotes() throws {
        #expect(CSVParser.detectDelimiter("\"a,b\";c;d\n1;2;3") == ";")
        #expect(CSVParser.detectDelimiter("a,b;c,d") == ",")
        #expect(CSVParser.detectDelimiter("a\tb\tc") == "\t")
        #expect(CSVParser.detectDelimiter("single") == ",")
        // Decimal commas in data rows do not matter: only the header row counts.
        let t = try CSVParser.parse("price;qty\n1,50;2\n")
        #expect(t.rows == [["1,50", "2"]])
    }

    @Test func forcedDelimiter() throws {
        let t = try CSVParser.parse("a,b|c\n1,2|3", delimiter: "|")
        #expect(t.columns == ["a,b", "c"])
    }

    @Test func emptyLinesAreSkippedButQuotedEmptyFieldsAreRows() throws {
        let t = try CSVParser.parse("a\n\n1\n\"\"\n\n")
        #expect(t.rows == [["1"], [""]])
    }

    @Test func raggedRowsArePaddedAndTruncatedWithAWarning() throws {
        let t = try CSVParser.parse("a,b,c\n1,2\n1,2,3,4\n")
        #expect(t.rows == [["1", "2", ""], ["1", "2", "3"]])
        #expect(t.warnings.count == 1)
        #expect(t.warnings[0].contains("line 2, 3"))
    }

    @Test func headerNamesAreTrimmedAndFixed() throws {
        let t = try CSVParser.parse(" id ,,id,user email\n1,2,3,4\n")
        #expect(t.columns == ["id", "column2", "id_2", "user email"])
        #expect(t.warnings.contains { $0.contains("no name") })
        #expect(t.warnings.contains { $0.contains("Duplicate") })
        #expect(t.warnings.contains { $0.contains("not a plain variable name") })
    }

    @Test func lastLineWithoutNewline() throws {
        let t = try CSVParser.parse("a,b\n1,\"x\"")
        #expect(t.rows == [["1", "x"]])
    }

    @Test func errors() {
        #expect(throws: CSVError.empty) { try CSVParser.parse("") }
        #expect(throws: CSVError.empty) { try CSVParser.parse("\n\n") }
        #expect(throws: CSVError.unterminatedQuote(line: 2)) { try CSVParser.parse("a\n\"open\nstill open") }
    }

    @Test func writeRoundTrips() throws {
        let rows = [["Doe, Jane", "say \"hi\""], ["multi\nline", " padded "]]
        let text = CSVParser.write(columns: ["name", "note"], rows: rows)
        let t = try CSVParser.parse(text)
        #expect(t.rows == rows)
        #expect(CSVParser.write(columns: ["a"], rows: [["1"]], delimiter: ";") == "a\r\n1\r\n")
    }
}

@Suite("Data binding (# @data)")
struct DataBindingTests {
    @Test func tagIsParsedAndUnquoted() {
        let file = HTTPFileParser().parse("""
        ### Orders
        # @data ./data/orders.csv
        POST {{host}}/orders

        ### Spaces
        # @data "./my data/orders.csv"
        GET {{host}}/x

        ### None
        GET {{host}}/y
        """)
        #expect(DataBinding(file.requests[0])?.path == "./data/orders.csv")
        #expect(DataBinding(file.requests[1])?.path == "./my data/orders.csv")
        #expect(DataBinding(file.requests[2]) == nil)
        #expect(file.requests[0].name == "Orders")
    }

    @Test func relativePaths() {
        let dir = URL(fileURLWithPath: "/tmp/ws/api")
        #expect(DataBinding.relativePath(of: URL(fileURLWithPath: "/tmp/ws/api/orders.csv"), from: dir) == "./orders.csv")
        #expect(DataBinding.relativePath(of: URL(fileURLWithPath: "/tmp/ws/api/data/o.csv"), from: dir) == "./data/o.csv")
        #expect(DataBinding.relativePath(of: URL(fileURLWithPath: "/tmp/ws/shared/o.csv"), from: dir) == "../shared/o.csv")
        #expect(DataBinding.directiveValue(for: "./a b.csv") == "\"./a b.csv\"")
        #expect(DataBinding.directiveValue(for: "./ab.csv") == "./ab.csv")
    }

    @Test func directiveIsInsertedAfterTheSeparator() {
        let text = """
        @host = http://127.0.0.1

        ### First
        GET {{host}}/a

        ### Second
        < {%
          request.variables.set("x", "1")
        %}
        POST {{host}}/b
        """
        let file = HTTPFileParser().parse(text)
        let added = DataDirective.setting("./orders.csv", for: file.requests[1], in: text)
        #expect(added.contains("### Second\n# @data ./orders.csv\n< {%"))
        let reparsed = HTTPFileParser().parse(added)
        #expect(DataBinding(reparsed.requests[1])?.path == "./orders.csv")
        #expect(DataBinding(reparsed.requests[0]) == nil)
        #expect(reparsed.requests[1].preRequestScripts.count == 1)

        // Replace in place, then remove.
        let replaced = DataDirective.setting("./other.csv", for: reparsed.requests[1], in: added)
        #expect(replaced.contains("# @data ./other.csv"))
        #expect(!replaced.contains("orders.csv"))
        let removed = DataDirective.setting(nil, for: HTTPFileParser().parse(replaced).requests[1], in: replaced)
        #expect(removed == text)
    }

    @Test func directiveInFirstBlockWithoutSeparator() {
        let text = "GET http://127.0.0.1/a\n"
        let out = DataDirective.setting("./d.csv", for: HTTPFileParser().parse(text).requests[0], in: text)
        #expect(out == "# @data ./d.csv\nGET http://127.0.0.1/a\n")
        #expect(DataBinding(HTTPFileParser().parse(out).requests[0])?.path == "./d.csv")
    }

    @Test func dataLineDetection() {
        #expect(DataDirective.isDataLine("# @data ./x.csv"))
        #expect(DataDirective.isDataLine("  // @data x.csv"))
        #expect(DataDirective.isDataLine("#@data"))
        #expect(!DataDirective.isDataLine("# @database x"))
        #expect(!DataDirective.isDataLine("GET /data"))
    }

    @Test func loadingErrors() throws {
        let dir = try scratch("data-load")
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: DataSourceError.unreadable("./missing.csv")) { try DataBinding(path: "./missing.csv").load(relativeTo: dir) }
        #expect(throws: DataSourceError.numbersDocument("sheet.numbers")) { try DataBinding(path: "./sheet.numbers").load(relativeTo: dir) }
        try "a\n\"open".write(to: dir.appendingPathComponent("bad.csv"), atomically: true, encoding: .utf8)
        #expect(throws: DataSourceError.invalid("bad.csv", .unterminatedQuote(line: 2))) { try DataBinding(path: "bad.csv").load(relativeTo: dir) }
        try "a,b\tc\n1,2\t3\n".write(to: dir.appendingPathComponent("t.tsv"), atomically: true, encoding: .utf8)
        #expect(try DataBinding(path: "t.tsv").load(relativeTo: dir).columns == ["a,b", "c"])
    }
}

@Suite("Loop planning with data files")
struct DataPlanTests {
    let table = CSVTable(columns: ["tea", "quantity", "expected"], rows: [["Sencha", "2", "201"], ["Nope", "0", "422"], ["Matcha", "1", "201"]])

    func plan(_ text: String, vars: [String: JSONValue] = [:], env: [String: String] = [:], data: CSVTable?) -> LoopPlan {
        let file = HTTPFileParser().parse(text)
        return LoopPlanner.plan(for: file.requests[0], requestVariables: vars, globals: [:], stringLayers: [file.variables, env],
                                data: data, dataFile: "./orders.csv")
    }

    @Test func everyColumnIsAnAxisAndRowsAreIterations() {
        let p = plan("POST {{host}}/orders\n\n{\"tea\":\"{{tea}}\",\"quantity\":{{quantity}}}", env: ["host": "h"], data: table)
        #expect(p.count == 3)
        #expect(p.dataFile == "./orders.csv")
        #expect(p.axes.map(\.expression) == ["tea", "quantity", "expected"])
        #expect(p.axes.map(\.isReferenced) == [true, true, false])
        #expect(p.layer(for: 1) == ["tea": "Nope", "quantity": "0", "expected": "422"])
        // templateValue(n) only counts expressions used by the request.
        #expect(p.templateValues(for: 2) == [.string("Matcha"), .string("1")])
        #expect(p.dataValues(for: 0)["expected"] == .string("201"))
        #expect(p.cell(row: 1, column: 2) == "422")
        #expect(p.summary(for: 0) == ["tea = Sencha", "quantity = 2", "expected = 201"])
        #expect(p.warnings.isEmpty)
    }

    @Test func dataBeatsFileVariablesAndEnvironment() {
        let p = plan("@tea = Oolong\nGET {{host}}/t/{{tea}}", env: ["tea": "Rooibos"], data: table)
        #expect(p.layer(for: 0)["tea"] == "Sencha")
    }

    @Test func inlineArraysZipWithRows() {
        let p = plan("GET {{host}}/{{tea}}?c={{coupon}}", vars: ["coupon": .array([.string("A"), .string("B")])], data: table)
        #expect(p.count == 2)
        #expect(p.layer(for: 1)["coupon"] == "B")
        #expect(p.warnings.count == 1)
        #expect(p.warnings[0].contains("coupon: 2"))
        #expect(p.warnings[0].contains("./orders.csv: 3 rows"))
    }

    @Test func scriptVariableShadowsColumn() {
        let p = plan("GET {{host}}/{{tea}}", vars: ["tea": .string("Gyokuro")], data: table)
        #expect(p.count == 3)
        #expect(p.layer(for: 0)["tea"] == nil)
        #expect(p.axes.first { $0.expression == "tea" }?.isShadowed == true)
        #expect(p.warnings.contains { $0.contains("overrides the data column") })
    }

    @Test func headerOnlyFileRunsNothing() {
        let p = plan("GET {{host}}/{{tea}}", data: CSVTable(columns: ["tea"], rows: []))
        #expect(p.count == 0)
        #expect(p.warnings.contains { $0.contains("no data rows") })
    }
}

@Suite("Data-driven runs against a local server", .serialized)
struct DataRunTests {
    static func route(_ req: TestServer.Request) -> TestServer.Response {
        let obj = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]) ?? [:]
        let qty = Int(obj["quantity"] as? String ?? "") ?? (obj["quantity"] as? Int) ?? 0
        let ok = qty > 0
        return .init(status: ok ? 201 : 422, headers: ["Content-Type": "application/json"],
                     body: try! JSONSerialization.data(withJSONObject: ["tea": obj["tea"] ?? "", "ok": ok], options: [.sortedKeys]))
    }

    static let http = """
    ### Order teas
    # @data ./orders.csv
    POST {{host}}/orders
    Content-Type: application/json

    { "tea": "{{tea}}", "quantity": "{{quantity}}" }

    > {%
      client.test("status is " + request.variables.get("expected"), () => {
        client.assert(String(response.status) === request.variables.get("expected"), "got " + response.status);
      });
      client.log(request.iteration(), request.templateValue(0), request.variables.get("note"));
    %}
    """

    func withSetup(_ csv: String, _ body: (RunContext) async throws -> Void) async throws {
        let dir = try scratch("data-run")
        defer { try? FileManager.default.removeItem(at: dir) }
        try csv.write(to: dir.appendingPathComponent("orders.csv"), atomically: true, encoding: .utf8)
        let server = try TestServer(handler: Self.route)
        let port = try await server.start()
        defer { server.stop() }
        let ctx = RunContext(file: HTTPFileParser().parse(Self.http), fileName: "data.http", baseDirectory: dir,
                             environment: ["host": "http://127.0.0.1:\(port)"], settings: .init(timeout: 5))
        try await body(ctx)
    }

    static let csv = "tea;quantity;expected;note\nSencha;2;201;first\nNope;0;201;\"bad; on purpose\"\nMatcha;1;201;third\n"

    @Test func everyRowIsSentWithItsValuesAndHandlersSeeTheRow() async throws {
        try await withSetup(Self.csv) { ctx in
            let runner = RequestRunner(globals: GlobalVariableStore())
            let results = await runner.run(ctx.file.requests[0], context: ctx)
            #expect(results.count == 3)
            #expect(results.map(\.iteration) == [0, 1, 2])
            #expect(results.map { $0.response?.statusCode } == [201, 422, 201])
            #expect(results.map(\.isSuccess) == [true, false, true])
            #expect(results[1].failedTests == 1) // expected 201 in the CSV, the server says 422
            #expect(results[1].tests.first?.passed == false)
            #expect(results[0].loopValues.contains("tea = Sencha"))
            #expect(results[1].console.contains { $0.text.contains("1 Nope bad; on purpose") })
            #expect(results[0].prepared?.body.map { String(decoding: $0, as: UTF8.self) }?.contains("\"Sencha\"") == true)
        }
    }

    /// JetBrains semantics: the pre-request script runs once; `# @pre-request-per-row` runs it per row.
    @Test func preRequestOncePerRequestOrPerRow() async throws {
        for perRow in [false, true] {
            let http = """
            ### Order teas
            # @data ./orders.csv
            \(perRow ? "# @pre-request-per-row" : "")
            < {%
              client.global.set("runs", (client.global.get("runs") || 0) + 1);
              request.variables.set("quantity", String(Number(request.variables.get("quantity") || 0) + 1));
              request.headers.set("X-Row", String(request.iteration()) + "-" + request.variables.get("tea"));
            %}
            POST {{host}}/orders
            Content-Type: application/json

            { "tea": "{{tea}}", "quantity": "{{quantity}}" }
            """
            try await withSetup(Self.csv) { ctx in
                var ctx = ctx
                ctx.file = HTTPFileParser().parse(http)
                let globals = GlobalVariableStore()
                let results = await RequestRunner(globals: globals).run(ctx.file.requests[0], context: ctx)
                #expect(results.count == 3)
                #expect(globals.get("runs") == .number(perRow ? 3 : 1))
                let rowHeaders = results.map { $0.prepared?.headers.first { $0.name == "X-Row" }?.value }
                if perRow {
                    // Every row sees its own data and iteration; quantity "0" + 1 makes row 1 succeed.
                    #expect(rowHeaders == ["0-Sencha", "1-Nope", "2-Matcha"])
                    #expect(results.map { $0.response?.statusCode } == [201, 201, 201])
                } else {
                    // One run before the loop: no row values yet; its `quantity` shadows the column.
                    #expect(rowHeaders == ["0-null", "0-null", "0-null"])
                    #expect(results.map { $0.prepared?.body.map { String(decoding: $0, as: UTF8.self) }?.contains(#""quantity": "1""#) } == [true, true, true])
                }
            }
        }
    }

    @Test func stopRunEndsRunAll() async throws {
        let http = """
        ### First
        POST {{host}}/orders
        Content-Type: application/json

        { "tea": "a", "quantity": "0" }

        > {% if (response.status !== 201) { client.stopRun(); } %}

        ### Second
        POST {{host}}/orders
        """
        try await withSetup(Self.csv) { ctx in
            var ctx = ctx
            ctx.file = HTTPFileParser().parse(http)
            let results = await RequestRunner(globals: GlobalVariableStore()).runAll(context: ctx)
            #expect(results.count == 1)
            #expect(results[0].stopsRun)
        }
    }

    @Test func passingTestsMakeAnExpectedErrorStatusASuccess() async throws {
        try await withSetup("tea,quantity,expected,note\nNope,0,422,expected failure\n") { ctx in
            let results = await RequestRunner(globals: GlobalVariableStore()).run(ctx.file.requests[0], context: ctx)
            #expect(results.count == 1)
            #expect(results[0].response?.statusCode == 422)
            #expect(results[0].failedTests == 0 && !results[0].tests.isEmpty)
            #expect(results[0].isSuccess)
        }
    }

    @Test func singleRowAndSelectedRows() async throws {
        try await withSetup(Self.csv) { ctx in
            var ctx = ctx
            let runner = RequestRunner(globals: GlobalVariableStore())
            ctx.iterations = [1]
            let one = await runner.run(ctx.file.requests[0], context: ctx)
            #expect(one.count == 1)
            #expect(one[0].iteration == 1)
            #expect(one[0].iterationCount == 3)
            #expect(one[0].response?.statusCode == 422)
            ctx.iterations = [0, 2]
            let two = await runner.run(ctx.file.requests[0], context: ctx)
            #expect(two.map(\.iteration) == [0, 2])
            ctx.iterations = [7]
            let none = await runner.run(ctx.file.requests[0], context: ctx)
            #expect(none.count == 1)
            #expect(none[0].error?.contains("not part of this run") == true)
            #expect(none[0].response == nil)
        }
    }

    @Test func missingDataFileIsAnError() async throws {
        let ctx = RunContext(file: HTTPFileParser().parse(Self.http), baseDirectory: try scratch("data-missing"),
                             environment: ["host": "http://127.0.0.1:9"])
        let results = await RequestRunner(globals: GlobalVariableStore()).run(ctx.file.requests[0], context: ctx)
        #expect(results.count == 1)
        #expect(results[0].error?.contains("not found") == true)
    }

    @Test func previewShowsInlineArraysWithoutSendingOrPersisting() async throws {
        let text = """
        ### Invite
        < {%
          request.variables.set("firstName", ["Alice", "Bruno"]);
          request.variables.set("team", ["design", "backend", "data"]);
          client.global.set("touched", "yes");
        %}
        POST http://127.0.0.1:9/invites

        {"n": "{{firstName}}", "t": "{{team}}"}
        """
        let globals = GlobalVariableStore()
        let runner = RequestRunner(globals: globals)
        let ctx = RunContext(file: HTTPFileParser().parse(text))
        let preview = await runner.preview(ctx.file.requests[0], context: ctx)
        #expect(preview.error == nil)
        #expect(preview.count == 2)
        #expect(preview.plan?.axes.map(\.expression) == ["firstName", "team"])
        #expect(preview.plan?.cell(row: 1, column: 0) == "Bruno")
        #expect(preview.plan?.warnings.count == 1)
        #expect(globals.get("touched") == nil)
    }

    @Test func previewOfDataFileAndScriptErrors() async throws {
        try await withSetup(Self.csv) { ctx in
            let runner = RequestRunner(globals: GlobalVariableStore())
            let preview = await runner.preview(ctx.file.requests[0], context: ctx)
            #expect(preview.dataFile == "./orders.csv")
            #expect(preview.count == 3)
            #expect(preview.plan?.axes.map(\.source) == [.data, .data, .data, .data])
        }
        let broken = RunContext(file: HTTPFileParser().parse("< {%\n  throw new Error('nope')\n%}\nGET http://127.0.0.1:9/"))
        let preview = await RequestRunner(globals: GlobalVariableStore()).preview(broken.file.requests[0], context: broken)
        #expect(preview.error?.contains("Pre-request script failed") == true)
    }
}

/// A fresh directory under the system temporary directory.
func scratch(_ name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Suite("Numbers documents")
struct NumbersDocumentTests {
    @Test func numbersDocumentsAreDetectedWithExportAdvice() {
        let url = URL(fileURLWithPath: "/tmp/data/Orders.numbers")
        #expect(DataBinding.isNumbersDocument(url))
        #expect(!DataBinding.isNumbersDocument(URL(fileURLWithPath: "/tmp/orders.csv")))
        #expect(DataBinding.csvExportName(for: url) == "Orders.csv")
        let message = DataSourceError.numbersDocument("Orders.numbers").description
        #expect(message.contains("File ▸ Export To ▸ CSV"))
        #expect(message.hasPrefix("Orders.numbers is an Apple Numbers document"))
    }

    @Test func numbersPackageIsRefusedEvenWhenItExists() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("numbers-\(UUID().uuidString)")
        let package = dir.appendingPathComponent("Orders.numbers", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: DataSourceError.numbersDocument("Orders.numbers")) { try DataBinding(path: "./Orders.numbers").load(relativeTo: dir) }
    }
}

@Suite("Per-row directive")
struct PerRowDirectiveTests {
    @Test func addAndRemove() {
        let text = "### Order\n# @data ./o.csv\nPOST http://h.test/o\n"
        let def = HTTPFileParser().parse(text).requests[0]
        let on = DataDirective.settingTag(DataDirective.perRowTag, to: "", for: def, in: text)
        #expect(on == "### Order\n# @pre-request-per-row\n# @data ./o.csv\nPOST http://h.test/o\n")
        #expect(HTTPFileParser().parse(on).requests[0].tags["pre-request-per-row"] == "")
        let off = DataDirective.settingTag(DataDirective.perRowTag, to: nil, for: HTTPFileParser().parse(on).requests[0], in: on)
        #expect(off == text)
    }
}
