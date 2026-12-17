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

    /// A history record (secrets masked by `redactor`).
    public func record(file: String, environment: String?, scheduleID: UUID?, trigger: ScenarioRunRecord.Trigger,
                       redactor: Redactor = Redactor()) -> ScenarioRunRecord {
        var r = ScenarioRunRecord(scheduleID: scheduleID, file: file, environment: environment, startedAt: startedAt,
                                  duration: duration, passed: passed, steps: requestCount, passedSteps: passedSteps, trigger: trigger)
        if let f = failed {
            r.failedStep = "\(f.requestIndex + 1). \(f.method) \(f.requestName)"
            r.failedStepIndex = f.requestIndex
            r.status = f.response?.statusCode
            var message: [String] = []
            if let e = f.error { message.append(e) }
            if let s = f.scriptError { message.append("Script: \(s.message)") }
            message += f.tests.filter { !$0.passed }.map { "Test failed: \($0.name)" + ($0.message.map { " — \($0)" } ?? "") }
            if message.isEmpty, let status = f.response?.statusCode { message.append("HTTP \(status)") }
            r.message = redactor.redact(message.joined(separator: "\n"))
            if let body = f.response?.body, let text = String(data: body.prefix(2000), encoding: .utf8) {
                r.excerpt = String(redactor.redact(text).prefix(400))
            }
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

/// One scenario run in the history (Application Support, never in the folder).
public struct ScenarioRunRecord: Codable, Hashable, Sendable, Identifiable {
    public enum Trigger: String, Codable, Sendable { case schedule, manual }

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
