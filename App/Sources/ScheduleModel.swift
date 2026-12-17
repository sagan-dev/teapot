import CryptoKit
import Foundation
import Observation
import TeapotCore
import UserNotifications

/// Scheduled scenario runs of the opened folder: an in-app timer (no launchd agents, no
/// background daemons), so schedules run only while the app is running — on iPad only while it
/// is in the foreground. Schedules live in Application Support; run history is written to the
/// folder's `.teapot/runs/` (`RunLog`, readable by other devices through iCloud Drive), or to
/// Application Support when the folder cannot be written.
@Observable
@MainActor
final class ScheduleModel {
    private(set) var scheduler = Scheduler()
    /// Fallback history (Application Support) for runs that could not be written to the folder.
    private(set) var fallbackHistory = RunHistory()
    /// Runs per `.http` file, newest first, read from `.teapot/runs/` (cached; refreshed after each run).
    private(set) var runs: [String: [ScenarioRunRecord]] = [:]
    /// Schedules with a run in progress.
    private(set) var running: Set<UUID> = []
    /// Shown when notifications were turned on but not allowed.
    var notificationProblem: String?
    var selectedID: UUID?
    /// False while the iPad app is in the background (timers are paused there).
    private(set) var isActive = true

    @ObservationIgnored private weak var workspace: Workspace?
    @ObservationIgnored private var directory: URL?
    @ObservationIgnored private(set) var runLog: RunLog?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private let presenter = NotificationPresenter()

    var schedules: [ScenarioSchedule] { scheduler.schedules }
    var selected: ScenarioSchedule? { schedules.first { $0.id == selectedID } }

    /// Schedules of a folder are kept per folder, outside the folder itself (like globals).
    static func directory(for folder: URL) -> URL {
        let key = SHA256.hash(data: Data(folder.standardizedFileURL.path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return URL.applicationSupportDirectory
            .appendingPathComponent("Schedules", isDirectory: true)
            .appendingPathComponent("\(folder.lastPathComponent)-\(key)", isDirectory: true)
    }

    private var schedulesURL: URL? { directory?.appendingPathComponent("schedules.json") }
    private var historyURL: URL? { directory?.appendingPathComponent("history.json") }

    func reset(folder: URL, workspace: Workspace) {
        self.workspace = workspace
        loop?.cancel()
        running = []
        directory = Self.directory(for: folder)
        scheduler = Scheduler(schedules: schedulesURL.map(Scheduler.load(from:)) ?? [])
        fallbackHistory = historyURL.map(RunHistory.load(from:)) ?? RunHistory()
        runLog = RunLog(folder: folder)
        runs = [:]
        selectedID = scheduler.schedules.first?.id
        startLoop()
    }

    // MARK: Editing

    @discardableResult
    func add(file: String, environment: String?, frequency: ScheduleFrequency = .everyMinutes(15)) -> ScenarioSchedule {
        let s = scheduler.add(ScenarioSchedule(file: file, environment: environment, frequency: frequency))
        selectedID = s.id
        save()
        wake()
        return s
    }

    func update(_ schedule: ScenarioSchedule) {
        let old = schedules.first { $0.id == schedule.id }
        scheduler.update(schedule)
        save()
        wake()
        if schedule.notifyOnFailure, old?.notifyOnFailure == false { requestNotifications() }
    }

    func remove(_ id: UUID) {
        scheduler.remove(id)
        fallbackHistory.removeAll(for: id)
        if selectedID == id { selectedID = schedules.first?.id }
        save()
    }

    /// Runs of a file: `.teapot/runs/` merged with any fallback records, newest first.
    func records(forFile file: String) -> [ScenarioRunRecord] {
        if runs[file] == nil { loadRuns(file) }
        let fallback = fallbackHistory.records.filter { $0.file == file }
        return ((runs[file] ?? []) + fallback).sorted { $0.startedAt > $1.startedAt }
    }

    private func loadRuns(_ file: String) {
        runs[file] = runLog?.records(forFile: file) ?? []
    }

    /// Re-reads the run files (another device may have written runs).
    func reloadRuns() {
        for file in runs.keys { loadRuns(file) }
    }

    func clearHistory(file: String) {
        try? runLog?.removeAll(forFile: file)
        fallbackHistory.records.removeAll { $0.file == file }
        runs[file] = []
        save()
    }

    /// Records a run that did not come from a schedule (Run All on a `# @scenario` file).
    func log(_ record: ScenarioRunRecord) {
        store(record)
    }

    func runNow(_ id: UUID) {
        guard let s = schedules.first(where: { $0.id == id }), !running.contains(id) else { return }
        run(s, trigger: .manual)
    }

    // MARK: Foreground / background (iPad)

    func pause() {
        isActive = false
        loop?.cancel()
        loop = nil
    }

    func resume() {
        guard !isActive || loop == nil else { return }
        isActive = true
        startLoop()
    }

    // MARK: Timer

    private func startLoop() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.tick()
                // Sleep until the next schedule is due (at most 30 s, so edits and clock changes are seen).
                let wait = self.scheduler.nextWake().map { max(1, min(30, $0.timeIntervalSinceNow)) } ?? 30
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    /// Re-plans the sleep after an edit.
    private func wake() {
        if isActive { startLoop() }
    }

    /// The schedule model that runs a folder's timer when several windows (scenes) opened it.
    private static var timerOwners: [String: () -> ScheduleModel?] = [:]

    /// Only one window runs a folder's schedules (the first active one), so a run is never started twice.
    private func ownsTimer() -> Bool {
        guard let key = directory?.path else { return false }
        if let owner = Self.timerOwners[key]?(), owner !== self, owner.isActive, owner.directory?.path == key { return false }
        Self.timerOwners[key] = { [weak self] in self }
        return true
    }

    private func tick() {
        guard isActive, workspace?.folderURL != nil, ownsTimer() else { return }
        let due = scheduler.tick(running: running)
        if !due.isEmpty { save() }
        for s in due { run(s, trigger: .schedule) }
    }

    // MARK: Running

    private func run(_ schedule: ScenarioSchedule, trigger: ScenarioRunRecord.Trigger) {
        guard let workspace, let folder = workspace.folderURL else { return }
        let url = folder.appendingPathComponent(schedule.file)
        // The open document (with unsaved edits) wins over the file on disk.
        let text = workspace.files.first { $0.url.standardizedFileURL == url.standardizedFileURL }?.text
            ?? (try? String(contentsOf: url, encoding: .utf8))
        guard let text else {
            var r = ScenarioRunRecord(scheduleID: schedule.id, file: schedule.file, environment: schedule.environment, startedAt: Date(),
                                      duration: 0, passed: false, steps: 0, passedSteps: 0, trigger: trigger)
            r.message = "File not found: \(schedule.file)"
            finish(schedule, record: r)
            return
        }
        running.insert(schedule.id)
        // The env files of the scheduled file's own directory chain, not the selected file's.
        let environment = workspace.environmentVariables(for: schedule.environment, file: url)
        let base = workspace.settings
        let network = workspace.envScopes.chain(for: url).store(for: schedule.environment)
            .networkConfiguration(for: schedule.environment, secrets: workspace.secrets).0
        let settings = ExecutionSettings(followRedirects: base.followRedirects, timeout: base.timeout, network: network)
        // Own globals (seeded from the folder's) so a scheduled run never races an interactive one.
        let globals = GlobalVariableStore()
        for (name, value) in workspace.globals.variables { globals.set(name, value) }
        let jar = schedule.freshCookieJar ? CookieJar() : workspace.cookieJar(for: schedule.environment)
        let redactor = workspace.redactor
        let auth = workspace.authManager
        let fileName = url.lastPathComponent
        let baseDirectory = url.deletingLastPathComponent()
        Task { [weak self] in
            let result = await ScenarioRunner.run(text: text, fileName: fileName, baseDirectory: baseDirectory, environment: environment,
                                                  settings: settings, auth: auth, redactor: redactor, cookieJar: jar, globals: globals)
            guard let self else { return }
            let record = result.record(file: schedule.file, environment: schedule.environment, scheduleID: schedule.id,
                                       trigger: trigger, redactor: redactor)
            if !schedule.freshCookieJar { workspace.cookieStore?.saveAll() }
            self.finish(schedule, record: record)
        }
    }

    /// Writes the run to `.teapot/runs/`, or to the Application Support history when that fails.
    private func store(_ record: ScenarioRunRecord) {
        do {
            guard let runLog else { throw CocoaError(.fileNoSuchFile) }
            try runLog.write(record)
            loadRuns(record.file)
        } catch {
            fallbackHistory.append(record)
            save()
        }
    }

    private func finish(_ schedule: ScenarioSchedule, record: ScenarioRunRecord) {
        running.remove(schedule.id)
        store(record)
        scheduler.finished(schedule.id, passed: record.passed)
        save()
        if !record.passed, schedules.first(where: { $0.id == schedule.id })?.notifyOnFailure == true {
            notifyFailure(record)
        }
    }

    private func save() {
        guard let schedulesURL, let historyURL else { return }
        do {
            try scheduler.save(to: schedulesURL)
            try fallbackHistory.save(to: historyURL)
        } catch {
            NSLog("Teapot: saving schedules failed: \(error)")
        }
    }

    // MARK: Notifications

    /// Asked only when the user turns on notifications for a schedule.
    func requestNotifications() {
        let center = UNUserNotificationCenter.current()
        center.delegate = presenter
        Task { [weak self] in
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            self?.notificationProblem = granted ? nil
                : "Notifications are not allowed for 418 Teapot — turn them on in System Settings ▸ Notifications."
        }
    }

    private func notifyFailure(_ record: ScenarioRunRecord) {
        let center = UNUserNotificationCenter.current()
        center.delegate = presenter
        let content = UNMutableNotificationContent()
        content.title = "Scenario failed: \(record.file)"
        var body = [record.failedStep, record.status.map { "HTTP \($0)" }, record.environment.map { "env \($0)" }].compactMap { $0 }
        if body.isEmpty, let message = record.message { body = [message] }
        content.body = body.joined(separator: " · ")
        content.sound = .default
        center.add(UNNotificationRequest(identifier: record.id.uuidString, content: content, trigger: nil)) { _ in }
    }
}

/// Shows failure notifications while the app is in front too.
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate, Sendable {
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
