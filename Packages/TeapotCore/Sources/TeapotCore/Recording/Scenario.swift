import Foundation

/// `# @scenario stop-on-failure fresh-cookies` (Teapot extension, a comment for other clients):
/// Run All treats the file as a scenario.
public struct ScenarioDirective: Hashable, Sendable {
    /// Stop at the first failing request (default for `# @scenario`).
    public var stopOnFailure = true
    /// Run with an empty in-memory cookie jar instead of the environment's jar.
    public var freshCookies = false

    public init(stopOnFailure: Bool = true, freshCookies: Bool = false) {
        self.stopOnFailure = stopOnFailure
        self.freshCookies = freshCookies
    }

    /// The first `@scenario` comment line of the file (`#` or `//`), if any.
    public static func parse(_ text: String) -> ScenarioDirective? {
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") { line.removeFirst() } else if line.hasPrefix("//") { line.removeFirst(2) } else { continue }
            line = line.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("@scenario") else { continue }
            let rest = line.dropFirst("@scenario".count)
            guard rest.isEmpty || rest.first?.isWhitespace == true else { continue }
            var d = ScenarioDirective()
            for word in rest.split(whereSeparator: \.isWhitespace).map({ $0.lowercased() }) {
                switch word {
                case "stop-on-failure": d.stopOnFailure = true
                case "continue-on-failure": d.stopOnFailure = false
                case "fresh-cookies": d.freshCookies = true
                case "keep-cookies": d.freshCookies = false
                default: break
                }
            }
            return d
        }
        return nil
    }
}

/// The outcome of running a whole `.http` file as a scenario.
public struct ScenarioRunResult: Sendable {
    public var startedAt: Date
    public var duration: TimeInterval
    public var exchanges: [ExchangeResult]
    /// Runnable requests in the file.
    public var requestCount: Int

    public var failed: ExchangeResult? { exchanges.first { !$0.isSuccess } }
    public var passed: Bool { !exchanges.isEmpty && failed == nil && Set(exchanges.map(\.requestIndex)).count == requestCount }
    public var passedSteps: Int { Set(exchanges.filter(\.isSuccess).map(\.requestIndex)).count }

    public init(startedAt: Date, duration: TimeInterval, exchanges: [ExchangeResult], requestCount: Int) {
        self.startedAt = startedAt
        self.duration = duration
        self.exchanges = exchanges
        self.requestCount = requestCount
    }

    /// A history record (secrets masked by `redactor` and `RunLogMasking`).
    public func record(file: String, environment: String?, scheduleID: UUID?, trigger: ScenarioRunRecord.Trigger,
                       redactor: Redactor = Redactor()) -> ScenarioRunRecord {
        var r = ScenarioRunRecord(scheduleID: scheduleID, file: file, environment: environment, startedAt: startedAt,
                                  duration: duration, passed: passed, steps: requestCount, passedSteps: passedSteps, trigger: trigger)
        r.stepResults = exchanges.map { e in
            var s = ScenarioRunRecord.Step(index: e.requestIndex, name: RunLogMasking.mask(e.requestName, redactor: redactor),
                                           method: e.method, passed: e.isSuccess)
            s.status = e.response?.statusCode
            s.duration = e.response?.duration
            s.iteration = e.iterationCount > 1 ? e.iteration : nil
            s.failedTests = e.tests.filter { !$0.passed }.map { RunLogMasking.mask($0.name, redactor: redactor) }
            s.error = (e.error ?? e.scriptError.map { "Script: \($0.message)" }).map { RunLogMasking.mask($0, redactor: redactor) }
            s.excerpt = RunLogMasking.excerpt(e.response?.body, redactor: redactor, length: e.isSuccess ? 160 : RunLogMasking.excerptLength)
            return s
        }
        if let f = failed {
            r.failedStepIndex = f.requestIndex
            r.status = f.response?.statusCode
            var message: [String] = []
            if let e = f.error { message.append(e) }
            if let s = f.scriptError { message.append("Script: \(s.message)") }
            message += f.tests.filter { !$0.passed }.map { "Test failed: \($0.name)" + ($0.message.map { " — \($0)" } ?? "") }
            if message.isEmpty, let status = f.response?.statusCode { message.append("HTTP \(status)") }
            r.failedStep = RunLogMasking.mask(f.requestName, redactor: redactor)
            r.message = RunLogMasking.mask(message.joined(separator: "\n"), redactor: redactor)
            r.excerpt = RunLogMasking.excerpt(f.response?.body, redactor: redactor)
        } else if !passed, exchanges.count < requestCount {
            r.message = "Stopped after \(exchanges.count) of \(requestCount) requests"
        }
        return r
    }
}

/// Runs a `.http` file as a scenario: every request in order, sharing `globals`, optionally
/// stopping at the first failure. Used by scheduled runs and tests.
public enum ScenarioRunner {
    public static func run(text: String, fileName: String, baseDirectory: URL?, environment: [String: String],
                           settings: ExecutionSettings = .init(), auth: AuthTokenProviding? = nil, redactor: Redactor = Redactor(),
                           cookieJar: CookieJar?, globals: GlobalVariableStore, stopOnFailure: Bool? = nil,
                           clock: @Sendable () -> Date = { Date() },
                           onResult: @escaping RequestRunner.ResultHandler = { _ in }) async -> ScenarioRunResult {
        let file = HTTPFileParser().parse(text)
        let directive = ScenarioDirective.parse(text)
        var context = RunContext(file: file, fileName: fileName, baseDirectory: baseDirectory, environment: environment,
                                 settings: settings, auth: auth, redactor: redactor)
        context.cookieJar = cookieJar
        let runner = RequestRunner(globals: globals)
        let start = clock()
        let began = Date()
        let results = await runner.runAll(context: context, stopOnFailure: stopOnFailure ?? directive?.stopOnFailure ?? true,
                                          onResult: onResult)
        return ScenarioRunResult(startedAt: start, duration: Date().timeIntervalSince(began), exchanges: results,
                                 requestCount: file.requests.filter { $0.method != "GRPC" }.count)
    }
}

/// One scenario run: a file of `.teapot/runs/` (`RunLog`, format version 1), or a record of
/// the Application Support fallback history. Excerpts and messages are masked.
public struct ScenarioRunRecord: Codable, Hashable, Sendable, Identifiable {
    /// `schedule`: the scheduler; `manual`: Run Now in Schedules; `runAll`: Run All on a `# @scenario` file.
    public enum Trigger: String, Codable, Sendable { case schedule, manual, runAll }

    /// One request of the run (one entry per iteration of a looped request).
    public struct Step: Codable, Hashable, Sendable {
        /// 0-based request index in the file.
        public var index: Int
        /// The request title as written (`### 5. POST /shop/api/carts`).
        public var name: String
        public var method: String
        public var status: Int?
        public var passed: Bool
        /// Seconds (response time).
        public var duration: TimeInterval?
        public var iteration: Int?
        public var failedTests: [String] = []
        public var error: String?
        /// The start of the response body, masked.
        public var excerpt: String?

        public init(index: Int, name: String, method: String, passed: Bool) {
            self.index = index
            self.name = name
            self.method = method
            self.passed = passed
        }
    }

    public static let currentFormatVersion = 1

    public var formatVersion = ScenarioRunRecord.currentFormatVersion
    public var id = UUID()
    public var scheduleID: UUID?
    public var file: String
    public var environment: String?
    public var startedAt: Date
    public var duration: TimeInterval
    public var passed: Bool
    /// Requests in the file / requests that passed.
    public var steps: Int
    public var passedSteps: Int
    public var trigger: Trigger
    public var failedStep: String?
    public var failedStepIndex: Int?
    public var status: Int?
    public var message: String?
    /// The start of the failing response body (masked).
    public var excerpt: String?
    /// Every request that ran, in order.
    public var stepResults: [Step] = []

    public init(scheduleID: UUID?, file: String, environment: String?, startedAt: Date, duration: TimeInterval, passed: Bool,
                steps: Int, passedSteps: Int, trigger: Trigger) {
        self.scheduleID = scheduleID
        self.file = file
        self.environment = environment
        self.startedAt = startedAt
        self.duration = duration
        self.passed = passed
        self.steps = steps
        self.passedSteps = passedSteps
        self.trigger = trigger
    }
}

/// Run history, newest first, capped per schedule.
public struct RunHistory: Codable, Hashable, Sendable {
    public var records: [ScenarioRunRecord] = []
    public static let maxPerSchedule = 50

    public init(records: [ScenarioRunRecord] = []) { self.records = records }

    public mutating func append(_ record: ScenarioRunRecord) {
        records.insert(record, at: 0)
        let key = record.scheduleID
        let same = records.indices.filter { records[$0].scheduleID == key }
        if same.count > Self.maxPerSchedule {
            for i in same.dropFirst(Self.maxPerSchedule).reversed() { records.remove(at: i) }
        }
    }

    public func records(for scheduleID: UUID?) -> [ScenarioRunRecord] {
        records.filter { $0.scheduleID == scheduleID }
    }

    public mutating func removeAll(for scheduleID: UUID?) {
        records.removeAll { $0.scheduleID == scheduleID }
    }

    public static func load(from url: URL) -> RunHistory {
        guard let data = try? Data(contentsOf: url) else { return RunHistory() }
        return (try? JSONCoding.decoder.decode(RunHistory.self, from: data)) ?? RunHistory()
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONCoding.encoder.encode(self).write(to: url, options: .atomic)
    }
}

enum JSONCoding {
    static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
