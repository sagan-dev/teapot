import Foundation
import Testing
@testable import TeapotCore
import TeapotGraphQLDemo

// MARK: - Scenario runs

@Suite("Recording: scenario runs against the demo shop", .serialized)
struct ScenarioRunTests {
    @Test func importedFileCarriesTheDirective() throws {
        let text = try RecordingFixture.importSession().build().httpText
        #expect(ScenarioDirective.parse(text) == ScenarioDirective(stopOnFailure: true, freshCookies: true))
    }

    @Test func directive() {
        #expect(ScenarioDirective.parse("GET x") == nil)
        #expect(ScenarioDirective.parse("# @scenario\nGET x") == ScenarioDirective(stopOnFailure: true, freshCookies: false))
        #expect(ScenarioDirective.parse("// @scenario continue-on-failure fresh-cookies") == ScenarioDirective(stopOnFailure: false, freshCookies: true))
        #expect(ScenarioDirective.parse("# @scenarios") == nil)
        #expect(ScenarioDirective.parse("GET x\n### y\n  # @scenario keep-cookies") == ScenarioDirective())
    }

    /// Import the HAR → correlated `.http` → run it: every step passes with fresh values.
    @Test func importedRecordingRunsWithFreshValues() async throws {
        let server = try GraphQLDemoServer.teaShop(samples: GraphQLSamples.directory)
        let port = try await server.start()
        defer { server.stop() }
        let session = try RecordingFixture.importSession()
        let built = session.build()
        var env = ["baseUrl": "http://127.0.0.1:\(port)"]
        for k in session.analysis.constants { env[k.name] = k.value }
        let globals = GlobalVariableStore()
        let before = server.shop.orderCount
        let result = await ScenarioRunner.run(text: built.httpText, fileName: "shop.http", baseDirectory: nil, environment: env,
                                              settings: ExecutionSettings(timeout: 10), cookieJar: CookieJar(), globals: globals)
        for r in result.exchanges where !r.isSuccess {
            Issue.record("\(r.requestName): \(r.error ?? "") \(r.scriptError?.message ?? "") \(r.tests.filter { !$0.passed }.map(\.name)) \(r.response?.bodyText ?? "")")
        }
        #expect(result.passed)
        #expect(result.exchanges.count == 9)
        #expect(result.exchanges.flatMap(\.tests).count == 9)
        #expect(server.shop.orderCount == before + 1)
        // Fresh values, not the recorded ones.
        for name in ["token", "csrfToken", "checkoutRef", "cartId", "orderId"] {
            let recorded = try #require(session.analysis.correlations.first { $0.name == name }?.value)
            let fresh = try #require(globals.get(name)?.stringValue)
            #expect(fresh != recorded, "\(name)")
            #expect(!fresh.isEmpty)
        }
        #expect(globals.get("orderId")?.stringValue.hasPrefix("ORD-") == true)
        let record = result.record(file: "shop.http", environment: "shop", scheduleID: nil, trigger: .manual)
        #expect(record.passed && record.steps == 9 && record.passedSteps == 9 && record.failedStep == nil)
        #expect(record.stepResults.map(\.status) == [200, 200, 200, 200, 201, 200, 200, 201, 200])
        #expect(record.stepResults.filter { !$0.passed }.isEmpty)
        // The login response's token never reaches the run file.
        let login = try #require(record.stepResults.first { $0.name.contains("login") })
        #expect(login.excerpt?.contains("\"token\":\"\(Redactor.mask)\"") == true)
        #expect(login.excerpt?.contains("eyJ") == false)
    }

    /// Without correlation the recorded (stale) values fail, and the scenario stops there.
    @Test func replayWithoutCorrelationStopsAtTheFirstFailure() async throws {
        let server = try GraphQLDemoServer.teaShop(samples: GraphQLSamples.directory)
        let port = try await server.start()
        defer { server.stop() }
        var session = try RecordingFixture.importSession()
        for c in session.analysis.correlations { session.setAccepted(c.id, false) }
        let built = session.build()
        var env = ["baseUrl": "http://127.0.0.1:\(port)"]
        for k in session.analysis.constants { env[k.name] = k.value }
        let result = await ScenarioRunner.run(text: built.httpText, fileName: "shop.http", baseDirectory: nil, environment: env,
                                              settings: ExecutionSettings(timeout: 10), cookieJar: CookieJar(), globals: GlobalVariableStore())
        #expect(!result.passed)
        #expect(result.exchanges.count == 5) // stopped at "POST /shop/api/carts"
        #expect(result.failed?.response?.statusCode == 401)
        let redactor = Redactor(secrets: [ShopDemo.password])
        let record = result.record(file: "shop.http", environment: "shop", scheduleID: UUID(), trigger: .schedule, redactor: redactor)
        #expect(!record.passed)
        #expect(record.failedStep == "5. POST /shop/api/carts")
        #expect(record.failedStepIndex == 4)
        #expect(record.status == 401)
        #expect(record.message?.contains("Status 2xx (recorded 201)") == true)
        #expect(record.excerpt?.contains("unknown or expired token") == true)
        // Without stop-on-failure every request is sent.
        let all = await ScenarioRunner.run(text: built.httpText, fileName: "shop.http", baseDirectory: nil, environment: env,
                                           settings: ExecutionSettings(timeout: 10), cookieJar: CookieJar(), globals: GlobalVariableStore(),
                                           stopOnFailure: false)
        #expect(all.exchanges.count == 9)
    }

    @Test func runAllStopOption() async throws {
        let server = try GraphQLDemoServer.teaShop(samples: GraphQLSamples.directory)
        let port = try await server.start()
        defer { server.stop() }
        let text = """
        ### one
        GET http://127.0.0.1:\(port)/shop/api/products

        ### two
        GET http://127.0.0.1:\(port)/shop/api/orders/ORD-NOPE

        ### three
        GET http://127.0.0.1:\(port)/shop/api/products
        """
        let file = HTTPFileParser().parse(text)
        let context = RunContext(file: file, settings: ExecutionSettings(timeout: 10))
        let runner = RequestRunner(globals: GlobalVariableStore())
        #expect(await runner.runAll(context: context).count == 3)
        #expect(await runner.runAll(context: context, stopOnFailure: true).count == 2)
    }

    @Test func committedSampleMatchesTheImporter() throws {
        let sample = try String(contentsOf: RecordingFixture.repositoryRoot.appendingPathComponent("samples/shop.http"), encoding: .utf8)
        #expect(sample == (try RecordingFixture.importSession()).build().httpText)
    }
}

// MARK: - Scheduler

final class ManualClock: SchedulerClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ date: Date) { current = date }
    func now() -> Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
    func set(_ date: Date) { lock.withLock { current = date } }
}

@Suite("Recording: scheduler timing")
struct SchedulerTests {
    var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Warsaw")!
        return c
    }

    func date(_ s: String) -> Date {
        let f = ISO8601DateFormatter()
        return f.date(from: s)!
    }

    @Test func everyNMinutesStaysOnItsGrid() {
        let clock = ManualClock(date("2026-12-17T10:00:00Z"))
        var scheduler = Scheduler(clock: clock, calendar: calendar)
        let s = scheduler.add(ScenarioSchedule(file: "shop.http", environment: "shop", frequency: .everyMinutes(15)))
        #expect(s.nextRunAt == date("2026-12-17T10:15:00Z"))
        clock.advance(14 * 60)
        #expect(scheduler.tick().isEmpty)
        clock.advance(70) // 10:15:10 — a late tick
        let due = scheduler.tick()
        #expect(due.map(\.id) == [s.id])
        #expect(scheduler.schedules[0].nextRunAt == date("2026-12-17T10:30:00Z"))
        #expect(scheduler.schedules[0].lastRunAt == date("2026-12-17T10:15:10Z"))
        #expect(scheduler.tick().isEmpty) // not twice
        // The app was not running for an hour: one run, then back on the grid.
        clock.set(date("2026-12-17T11:22:00Z"))
        #expect(scheduler.tick().count == 1)
        #expect(scheduler.schedules[0].nextRunAt == date("2026-12-17T11:30:00Z"))
        #expect(scheduler.nextWake() == date("2026-12-17T11:30:00Z"))
    }

    @Test func runningSchedulesSkipASlot() {
        let clock = ManualClock(date("2026-12-17T10:00:00Z"))
        var scheduler = Scheduler(clock: clock, calendar: calendar)
        let s = scheduler.add(ScenarioSchedule(file: "a.http", environment: nil, frequency: .everyMinutes(1)))
        clock.advance(61)
        #expect(scheduler.tick(running: [s.id]).isEmpty)
        #expect(scheduler.schedules[0].nextRunAt == date("2026-12-17T10:02:00Z"))
        clock.advance(60)
        #expect(scheduler.tick().count == 1)
    }

    @Test func hourlyAndDaily() {
        let cal = calendar
        // 10:20 UTC = 11:20 in Warsaw (CET).
        let now = date("2026-12-17T10:20:00Z")
        #expect(ScheduleTiming.nextRun(.hourly(minute: 5), after: now, calendar: cal) == date("2026-12-17T11:05:00Z"))
        #expect(ScheduleTiming.nextRun(.hourly(minute: 30), after: now, calendar: cal) == date("2026-12-17T10:30:00Z"))
        #expect(ScheduleTiming.nextRun(.daily(hour: 7, minute: 0), after: now, calendar: cal) == date("2026-12-18T06:00:00Z"))
        #expect(ScheduleTiming.nextRun(.daily(hour: 23, minute: 45), after: now, calendar: cal) == date("2026-12-17T22:45:00Z"))
        // Spring forward in Warsaw (2027-03-28, 02:00 → 03:00): a 02:30 schedule still runs that day.
        let dst = ScheduleTiming.nextRun(.daily(hour: 2, minute: 30), after: date("2027-03-27T23:00:00Z"), calendar: cal)
        #expect(dst > date("2027-03-27T23:00:00Z"))
        #expect(dst < date("2027-03-28T03:00:00Z"))
        #expect(ScheduleTiming.nextRun(.everyMinutes(0), after: now, calendar: cal) == now.addingTimeInterval(60))
        #expect(ScheduleFrequency.daily(hour: 7, minute: 5).label == "daily at 07:05")
        #expect(ScheduleFrequency.hourly(minute: 0).label == "hourly at :00")
        #expect(ScheduleFrequency.everyMinutes(30).label == "every 30 min")
    }

    @Test func disablingEnablingAndEditing() {
        let clock = ManualClock(date("2026-12-17T10:00:00Z"))
        var scheduler = Scheduler(clock: clock, calendar: calendar)
        var s = scheduler.add(ScenarioSchedule(file: "a.http", environment: nil, frequency: .everyMinutes(10)))
        s.isEnabled = false
        scheduler.update(s)
        #expect(scheduler.schedules[0].nextRunAt == nil)
        clock.advance(3600)
        #expect(scheduler.tick().isEmpty)
        #expect(scheduler.nextWake() == nil)
        s = scheduler.schedules[0]
        s.isEnabled = true
        scheduler.update(s)
        #expect(scheduler.schedules[0].nextRunAt == date("2026-12-17T11:10:00Z"))
        s = scheduler.schedules[0]
        s.frequency = .hourly(minute: 0)
        scheduler.update(s)
        #expect(scheduler.schedules[0].nextRunAt == date("2026-12-17T12:00:00Z")) // 13:00 Warsaw
        s = scheduler.schedules[0]
        s.notifyOnFailure = true
        scheduler.update(s) // same frequency: the plan stays
        #expect(scheduler.schedules[0].nextRunAt == date("2026-12-17T12:00:00Z"))
        scheduler.finished(s.id, passed: false)
        #expect(scheduler.schedules[0].lastPassed == false)
        scheduler.remove(s.id)
        #expect(scheduler.schedules.isEmpty)
    }

    @Test func persistence() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sched-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = ManualClock(date("2026-12-17T10:00:00Z"))
        var scheduler = Scheduler(clock: clock, calendar: calendar)
        scheduler.add(ScenarioSchedule(file: "shop.http", environment: "shop", frequency: .daily(hour: 6, minute: 30)))
        let url = dir.appendingPathComponent("schedules.json")
        try scheduler.save(to: url)
        let loaded = Scheduler.load(from: url)
        #expect(loaded == scheduler.schedules)
        #expect(Scheduler.load(from: dir.appendingPathComponent("missing.json")).isEmpty)

        var history = RunHistory()
        let id = UUID()
        for i in 0..<(RunHistory.maxPerSchedule + 5) {
            history.append(ScenarioRunRecord(scheduleID: id, file: "shop.http", environment: "shop",
                                             startedAt: Date(timeIntervalSince1970: TimeInterval(i)), duration: 0.2,
                                             passed: i % 2 == 0, steps: 9, passedSteps: 9, trigger: .schedule))
        }
        history.append(ScenarioRunRecord(scheduleID: nil, file: "x.http", environment: nil, startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 1,
                                         passed: true, steps: 1, passedSteps: 1, trigger: .manual))
        #expect(history.records(for: id).count == RunHistory.maxPerSchedule)
        #expect(history.records(for: id).first?.startedAt == Date(timeIntervalSince1970: TimeInterval(RunHistory.maxPerSchedule + 4)))
        #expect(history.records(for: nil).count == 1)
        let hurl = dir.appendingPathComponent("history.json")
        try history.save(to: hurl)
        #expect(RunHistory.load(from: hurl) == history)
        history.removeAll(for: id)
        #expect(history.records.count == 1)
    }
}

// MARK: - Run log (.teapot/runs)

@Suite("Recording: run log in the folder")
struct RunLogTests {
    private func tempFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("runlog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func record(_ file: String, at seconds: TimeInterval, env: String? = "staging", passed: Bool = true) -> ScenarioRunRecord {
        var r = ScenarioRunRecord(scheduleID: nil, file: file, environment: env, startedAt: Date(timeIntervalSince1970: 1_800_000_000 + seconds),
                                  duration: 1.25, passed: passed, steps: 2, passedSteps: passed ? 2 : 1, trigger: .schedule)
        var step = ScenarioRunRecord.Step(index: 0, name: "1. GET /a", method: "GET", passed: true)
        step.status = 200
        r.stepResults = [step]
        return r
    }

    @Test func namesAreStableAndSafe() {
        #expect(RunLog.stem(for: "api/shop.http") == "api--shop")
        #expect(RunLog.stem(for: "./My Flows/check out.rest") == "My_Flows--check_out")
        let r = record("shop.http", at: 0.5, env: "shop eu")
        #expect(RunLog.fileName(for: r) == "20270115T080000.500Z-shop_eu.json")
        #expect(RunLog.fileName(for: record("shop.http", at: 0, env: nil)) == "20270115T080000.000Z-no-env.json")
    }

    @Test func writesOneFilePerRunAndReadsThemBack() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = RunLog(folder: folder)
        let first = try log.write(record("api/shop.http", at: 0))
        try log.write(record("api/shop.http", at: 60, passed: false))
        try log.write(record("other.http", at: 30))
        #expect(first.path.hasSuffix(".teapot/runs/api--shop/20270115T080000.000Z-staging.json"))
        let runs = log.records(forFile: "api/shop.http")
        #expect(runs.count == 2)
        #expect(runs.first?.passed == false) // newest first
        #expect(runs.first?.stepResults.first?.status == 200)
        #expect(log.latest(limit: 2).map(\.file) == ["api/shop.http", "other.http"])
        // Stable, documented format.
        let json = try String(contentsOf: first, encoding: .utf8)
        #expect(json.contains("\"formatVersion\" : 1"))
        #expect(json.contains("\"startedAt\" : \"2027-01-15T08:00:00Z\""))
        // Two runs in the same millisecond do not overwrite each other.
        try log.write(record("other.http", at: 30))
        #expect(log.records(forFile: "other.http").count == 2)
        try log.removeAll(forFile: "other.http")
        #expect(log.records(forFile: "other.http").isEmpty)
    }

    @Test func keepsTheNewestRunsPerFile() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = RunLog(folder: folder, limit: 3)
        for i in 0..<5 { try log.write(record("shop.http", at: TimeInterval(i * 60))) }
        try log.write(record("other.http", at: 0))
        let runs = log.records(forFile: "shop.http")
        #expect(runs.count == 3)
        #expect(runs.map(\.startedAt.timeIntervalSince1970) == [1_800_000_240, 1_800_000_180, 1_800_000_120])
        #expect(log.records(forFile: "other.http").count == 1)
        #expect(RunLog.defaultLimit == 200)
    }

    @Test func excerptsAreMasked() {
        let redactor = Redactor(secrets: ["oolong-demo-pass"])
        let body = #"{"token":"eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjMifQ.c2lnbmF0dXJl","refresh_token":"r-123456789","password":"oolong-demo-pass","pin":1234,"orderId":"ORD-123"}"#
        let masked = RunLogMasking.excerpt(Data(body.utf8), redactor: redactor) ?? ""
        #expect(!masked.contains("eyJ"))
        #expect(!masked.contains("r-123456789"))
        #expect(!masked.contains("oolong-demo-pass"))
        #expect(masked.contains("\"orderId\":\"ORD-123\""))
        #expect(masked.contains("\"token\":\"\(Redactor.mask)\""))
        // Known secrets anywhere, Bearer values, cookies, JWTs in plain text.
        let text = "Authorization: Bearer abcdefghijkl123\nSet-Cookie: sid=s3cr3tvalue; Path=/\nuse oolong-demo-pass or eyJabcd.eyJefgh.sig"
        let m = RunLogMasking.mask(text, redactor: redactor)
        #expect(m == "Authorization: Bearer \(Redactor.mask)\nSet-Cookie: sid=\(Redactor.mask); Path=/\nuse \(Redactor.mask) or \(Redactor.mask)")
        // CSRF tokens and secret hidden inputs in HTML.
        let html = #"<meta name="csrf-token" content="24o3ve88o5xm"><input type="hidden" name="checkout_ref" value="chk_1"><input name="api_token" value="t-998877">"#
        #expect(RunLogMasking.mask(html, redactor: redactor)
                == #"<meta name="csrf-token" content="••••••"><input type="hidden" name="checkout_ref" value="chk_1"><input name="api_token" value="••••••">"#)
        // Short, trimmed excerpts.
        let long = RunLogMasking.excerpt(Data(String(repeating: "a", count: 1000).utf8), redactor: redactor, length: 10)
        #expect(long == "aaaaaaaaaa…")
        #expect(RunLogMasking.excerpt(Data(), redactor: redactor) == nil)
    }

    @Test func runFilesAreNeverCommitted() {
        let info = GitSafety.sensitivity(of: ".teapot/runs/shop/20270115T080000.000Z-staging.json")
        #expect(info?.ignorePattern == ".teapot/runs/")
        #expect(GitSafety.sensitivity(of: "api/.teapot/runs/x/y.json") != nil)
        #expect(GitSafety.sensitivity(of: ".teapot/mock-routes.json") == nil)
        #expect(GitIgnore.appending([".teapot/runs/", ".teapot/runs/"], to: "x\n").hasSuffix(".teapot/runs/\n"))
    }
}
