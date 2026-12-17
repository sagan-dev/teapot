import Foundation

/// How often a scheduled scenario runs (while the app is running).
public enum ScheduleFrequency: Hashable, Sendable, Codable {
    case everyMinutes(Int)
    /// Every hour at `minute`.
    case hourly(minute: Int)
    /// Every day at `hour:minute` (local time).
    case daily(hour: Int, minute: Int)

    public var label: String {
        switch self {
        case .everyMinutes(let n): n == 1 ? "every minute" : "every \(n) min"
        case .hourly(let m): String(format: "hourly at :%02d", m)
        case .daily(let h, let m): String(format: "daily at %02d:%02d", h, m)
        }
    }
}

/// A `.http` file + environment run as a scenario on a schedule.
public struct ScenarioSchedule: Hashable, Sendable, Codable, Identifiable {
    public var id = UUID()
    /// Path relative to the opened folder.
    public var file: String
    public var environment: String?
    public var frequency: ScheduleFrequency
    public var isEnabled = true
    /// A local notification when a run fails (authorization is asked when this is turned on).
    public var notifyOnFailure = false
    /// Each run starts with an empty in-memory cookie jar.
    public var freshCookieJar = true
    public var nextRunAt: Date?
    public var lastRunAt: Date?
    public var lastPassed: Bool?

    public init(file: String, environment: String?, frequency: ScheduleFrequency) {
        self.file = file
        self.environment = environment
        self.frequency = frequency
    }
}

/// A clock the scheduler reads (tests inject a manual one).
public protocol SchedulerClock: Sendable {
    func now() -> Date
}

public struct SystemClock: SchedulerClock {
    public init() {}
    public func now() -> Date { Date() }
}

public enum ScheduleTiming {
    /// The first run strictly after `date`.
    public static func nextRun(_ frequency: ScheduleFrequency, after date: Date, calendar: Calendar = .current) -> Date {
        switch frequency {
        case .everyMinutes(let n):
            return date.addingTimeInterval(TimeInterval(max(1, n) * 60))
        case .hourly(let minute):
            let c = DateComponents(minute: min(max(minute, 0), 59), second: 0)
            return calendar.nextDate(after: date, matching: c, matchingPolicy: .nextTime) ?? date.addingTimeInterval(3600)
        case .daily(let hour, let minute):
            let c = DateComponents(hour: min(max(hour, 0), 23), minute: min(max(minute, 0), 59), second: 0)
            return calendar.nextDate(after: date, matching: c, matchingPolicy: .nextTime, repeatedTimePolicy: .first, direction: .forward)
                ?? date.addingTimeInterval(86_400)
        }
    }

    /// After a run that was due at `due` and started at `now`: the next slot after `now`.
    /// Interval schedules stay on their grid (no drift); runs missed while the app was not
    /// running are not caught up one by one.
    public static func following(_ frequency: ScheduleFrequency, due: Date, now: Date, calendar: Calendar = .current) -> Date {
        switch frequency {
        case .everyMinutes(let n):
            let interval = TimeInterval(max(1, n) * 60)
            guard now >= due else { return due }
            let steps = floor(now.timeIntervalSince(due) / interval) + 1
            return due.addingTimeInterval(steps * interval)
        case .hourly, .daily:
            return nextRun(frequency, after: now, calendar: calendar)
        }
    }
}

/// The schedules of a folder and the decision which of them are due.
public struct Scheduler: Sendable {
    public var schedules: [ScenarioSchedule]
    public let clock: SchedulerClock
    public var calendar: Calendar

    public init(schedules: [ScenarioSchedule] = [], clock: SchedulerClock = SystemClock(), calendar: Calendar = .current) {
        self.schedules = schedules
        self.clock = clock
        self.calendar = calendar
    }

    /// Adds a schedule; its first run is one period from now.
    @discardableResult
    public mutating func add(_ schedule: ScenarioSchedule) -> ScenarioSchedule {
        var s = schedule
        s.nextRunAt = s.isEnabled ? ScheduleTiming.nextRun(s.frequency, after: clock.now(), calendar: calendar) : nil
        schedules.append(s)
        return s
    }

    /// Replaces a schedule; a changed frequency or re-enabling plans the next run from now.
    public mutating func update(_ schedule: ScenarioSchedule) {
        guard let i = schedules.firstIndex(where: { $0.id == schedule.id }) else { return }
        var s = schedule
        let old = schedules[i]
        if !s.isEnabled {
            s.nextRunAt = nil
        } else if !old.isEnabled || old.frequency != s.frequency || s.nextRunAt == nil {
            s.nextRunAt = ScheduleTiming.nextRun(s.frequency, after: clock.now(), calendar: calendar)
        }
        schedules[i] = s
    }

    public mutating func remove(_ id: UUID) {
        schedules.removeAll { $0.id == id }
    }

    /// Schedules due now (not in `running`); their next run is planned at once, so a slow
    /// run is never started twice and missed runs collapse into one.
    public mutating func tick(running: Set<UUID> = []) -> [ScenarioSchedule] {
        let now = clock.now()
        var due: [ScenarioSchedule] = []
        for i in schedules.indices {
            let s = schedules[i]
            guard s.isEnabled else { continue }
            guard let next = s.nextRunAt else {
                schedules[i].nextRunAt = ScheduleTiming.nextRun(s.frequency, after: now, calendar: calendar)
                continue
            }
            guard next <= now else { continue }
            schedules[i].nextRunAt = ScheduleTiming.following(s.frequency, due: next, now: now, calendar: calendar)
            if running.contains(s.id) { continue } // still busy: skip this slot
            schedules[i].lastRunAt = now
            due.append(schedules[i])
        }
        return due
    }

    /// Records the result of a run.
    public mutating func finished(_ id: UUID, passed: Bool) {
        guard let i = schedules.firstIndex(where: { $0.id == id }) else { return }
        schedules[i].lastPassed = passed
    }

    /// When the next schedule is due (to sleep until then).
    public func nextWake() -> Date? {
        schedules.filter(\.isEnabled).compactMap(\.nextRunAt).min()
    }

    // MARK: Persistence

    public static func load(from url: URL) -> [ScenarioSchedule] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONCoding.decoder.decode([ScenarioSchedule].self, from: data)) ?? []
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONCoding.encoder.encode(schedules).write(to: url, options: .atomic)
    }
}
