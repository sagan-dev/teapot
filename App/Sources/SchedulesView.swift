import SwiftUI
import TeapotCore

/// Schedules window (macOS) / sheet (iPad): `.http` files run as scenarios every N minutes,
/// hourly or daily while the app is running, with their run history.
struct SchedulesView: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        let model = workspace.schedules
        VStack(spacing: 0) {
            SplitHStack {
                ScheduleList()
                    .frame(minWidth: Platform.macMin(280) ?? 240, idealWidth: 320, maxWidth: 420, maxHeight: .infinity)
                Group {
                    if let s = model.selected {
                        ScheduleDetail(schedule: s).id(s.id)
                    } else {
                        ContentUnavailableView("No schedule", systemImage: "calendar.badge.clock",
                                               description: Text("Add a schedule to run an .http file as a scenario every few minutes, hourly or daily."))
                    }
                }
                .frame(minWidth: Platform.macMin(520), maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            Text(footnote)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
    }

    private var footnote: String {
        #if os(macOS)
        let when = "while 418 Teapot is running"
        #else
        let when = "while 418 Teapot is in the foreground"
        #endif
        return "Schedules run \(when) (no background agents). Every run repeats the flow's side effects — a scheduled \"place order\" creates real orders: use staging and test payments, or end the file with a cleanup request."
    }
}

private struct ScheduleList: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        @Bindable var model = workspace.schedules
        VStack(spacing: 0) {
            List(selection: $model.selectedID) {
                ForEach(model.schedules) { s in
                    ScheduleRow(schedule: s, running: model.running.contains(s.id))
                        .tag(s.id)
                }
            }
            .listStyle(.sidebar)
            Divider()
            HStack {
                Menu("Add Schedule", systemImage: "plus") {
                    ForEach(workspace.files) { file in
                        Button(file.relativePath) {
                            model.add(file: file.relativePath, environment: workspace.selectedEnvironment)
                        }
                    }
                }
                .disabled(workspace.files.isEmpty)
                .fixedSize()
                Spacer()
            }
            .padding(10)
        }
    }
}

private struct ScheduleRow: View {
    let schedule: ScenarioSchedule
    let running: Bool

    var body: some View {
        HStack(spacing: 10) {
            statusIcon
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(schedule.file).font(.body.weight(.medium)).lineLimit(1)
                Text([schedule.environment.map { "env \($0)" }, schedule.frequency.label].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                if schedule.isEnabled, let next = schedule.nextRunAt {
                    Text("next \(next.formatted(date: .omitted, time: .shortened))").font(.caption2).foregroundStyle(.secondary)
                } else if !schedule.isEnabled {
                    Text("paused").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private var statusIcon: some View {
        if running {
            ProgressView().controlSize(.small)
        } else if let passed = schedule.lastPassed {
            Image(systemName: passed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .foregroundStyle(passed ? Color.green : Color.red)
        } else {
            Image(systemName: "clock").foregroundStyle(.secondary)
        }
    }
}

private struct ScheduleDetail: View {
    @Environment(Workspace.self) private var workspace
    @State var schedule: ScenarioSchedule

    private enum Kind: String, CaseIterable, Identifiable {
        case minutes = "Every N minutes", hourly = "Hourly", daily = "Daily"
        var id: String { rawValue }
    }

    init(schedule: ScenarioSchedule) {
        _schedule = State(initialValue: schedule)
    }

    var body: some View {
        let model = workspace.schedules
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    Picker("File", selection: $schedule.file) {
                        ForEach(workspace.files) { Text($0.relativePath).tag($0.relativePath) }
                        if !workspace.files.contains(where: { $0.relativePath == schedule.file }) {
                            Text(schedule.file + " (missing)").tag(schedule.file)
                        }
                    }
                    Picker("Environment", selection: $schedule.environment) {
                        Text("No environment").tag(String?.none)
                        ForEach(workspace.envStore.environmentNames, id: \.self) { Text($0).tag(Optional($0)) }
                    }
                    Picker("Repeat", selection: kind) {
                        ForEach(Kind.allCases) { Text($0.rawValue).tag($0) }
                    }
                    frequencyEditor
                    Toggle("Enabled", isOn: $schedule.isEnabled)
                    Toggle("Fresh cookie jar per run", isOn: $schedule.freshCookieJar)
                    Toggle("Notify when a run fails", isOn: $schedule.notifyOnFailure)
                    if let problem = model.notificationProblem {
                        Label(problem, systemImage: "bell.slash").font(.caption).foregroundStyle(.orange)
                    }
                } header: {
                    HStack {
                        Text(schedule.isEnabled ? (schedule.nextRunAt.map { "Next run \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "Scheduled")
                             : "Paused")
                        Spacer()
                        Button("Run Now", systemImage: "play.fill") { model.runNow(schedule.id) }
                            .disabled(model.running.contains(schedule.id))
                        Button("Delete", systemImage: "trash", role: .destructive) { model.remove(schedule.id) }
                            .labelStyle(.iconOnly)
                    }
                }
            }
            .formStyle(.grouped)
            .frame(height: 360)
            .onChange(of: schedule) { _, new in
                var s = new
                s.nextRunAt = model.schedules.first { $0.id == new.id }?.nextRunAt
                model.update(s)
            }
            .onChange(of: model.schedules.first { $0.id == schedule.id }) { _, stored in
                // Keep the run times shown in sync (the timer changes them).
                if let stored, stored.nextRunAt != schedule.nextRunAt || stored.lastPassed != schedule.lastPassed {
                    schedule.nextRunAt = stored.nextRunAt
                    schedule.lastRunAt = stored.lastRunAt
                    schedule.lastPassed = stored.lastPassed
                }
            }
            Divider()
            HistoryList(file: schedule.file, records: model.records(forFile: schedule.file),
                        clear: { model.clearHistory(file: schedule.file) })
        }
    }

    private var kind: Binding<Kind> {
        Binding(get: {
            switch schedule.frequency {
            case .everyMinutes: .minutes
            case .hourly: .hourly
            case .daily: .daily
            }
        }, set: { k in
            switch k {
            case .minutes: schedule.frequency = .everyMinutes(15)
            case .hourly: schedule.frequency = .hourly(minute: 0)
            case .daily: schedule.frequency = .daily(hour: 7, minute: 0)
            }
        })
    }

    @ViewBuilder
    private var frequencyEditor: some View {
        switch schedule.frequency {
        case .everyMinutes(let n):
            Stepper("Every \(n) min", value: Binding(get: { n }, set: { schedule.frequency = .everyMinutes(max(1, $0)) }),
                    in: 1...720, step: n < 5 ? 1 : 5)
        case .hourly(let m):
            Stepper(String(format: "At minute :%02d", m), value: Binding(get: { m }, set: { schedule.frequency = .hourly(minute: $0) }),
                    in: 0...59)
        case .daily(let h, let m):
            DatePicker("At", selection: Binding(get: {
                Calendar.current.date(from: DateComponents(hour: h, minute: m)) ?? Date()
            }, set: { date in
                let c = Calendar.current.dateComponents([.hour, .minute], from: date)
                schedule.frequency = .daily(hour: c.hour ?? 7, minute: c.minute ?? 0)
            }), displayedComponents: .hourAndMinute)
        }
    }
}

private struct HistoryList: View {
    @Environment(Workspace.self) private var workspace
    let file: String
    let records: [ScenarioRunRecord]
    let clear: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("History").font(.headline)
                let failed = records.filter { !$0.passed }.count
                if !records.isEmpty {
                    Text("\(records.count - failed) passed · \(failed) failed").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reload", systemImage: "arrow.clockwise") { workspace.schedules.reloadRuns() }
                    .labelStyle(.iconOnly)
                    .help("Re-read \(RunLog.directoryPath)/ (runs written on another device)")
                Button("Clear", action: clear).disabled(records.isEmpty)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            Text("Runs of \(file) are kept in \(RunLog.directoryPath)/\(RunLog.stem(for: file))/ inside the folder (newest \(RunLog.defaultLimit), excerpts masked). Keep that directory out of git.")
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.bottom, 6)
            if records.isEmpty {
                ContentUnavailableView("No runs yet", systemImage: "clock.arrow.circlepath",
                                       description: Text("Runs appear here with their duration, the failing step and a response excerpt."))
            } else {
                List(records) { r in HistoryRow(record: r) }
                    .listStyle(.plain)
            }
        }
    }
}

private struct HistoryRow: View {
    let record: ScenarioRunRecord

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: record.passed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .foregroundStyle(record.passed ? Color.green : Color.red)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(record.startedAt.formatted(date: .abbreviated, time: .standard)).font(.callout.monospacedDigit())
                    Text(Format.duration(record.duration)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    Text("\(record.passedSteps)/\(record.steps) steps").font(.callout).foregroundStyle(.secondary)
                    if let env = record.environment { Text(env).font(.caption).foregroundStyle(.secondary) }
                    switch record.trigger {
                    case .manual: Text("run now").font(.caption).foregroundStyle(.secondary)
                    case .runAll: Text("Run All").font(.caption).foregroundStyle(.secondary)
                    case .schedule: EmptyView()
                    }
                    if let status = record.status {
                        Text("\(status)").font(.callout.monospacedDigit().weight(.semibold)).foregroundStyle(Theme.statusColor(status))
                    }
                }
                if let step = record.failedStep {
                    Text(step).font(.callout.weight(.medium)).lineLimit(1)
                }
                if let message = record.message, !record.passed {
                    Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                if let excerpt = record.excerpt, !record.passed {
                    Text(excerpt)
                        .font(.caption.monospaced())
                        .lineLimit(3)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.05), in: .rect(cornerRadius: 6))
                }
            }
        }
        .padding(.vertical, 3)
    }
}
