import SwiftUI
import TeapotCore

/// Run history from the folder's `.teapot/runs/` (read-only): scheduled runs written by the Mac,
/// Run All on `# @scenario` files, and Run Now from here. Schedules themselves are Mac-only.
struct RunHistoryView: View {
    @Environment(Workspace.self) private var workspace
    /// A file relative to the folder, or nil for every file.
    let file: String?
    @State private var records: [ScenarioRunRecord] = []

    var body: some View {
        List {
            if records.isEmpty {
                ContentUnavailableView("No runs yet", systemImage: "clock.arrow.circlepath",
                                       description: Text("Scheduled runs from the Mac appear here when the folder syncs through iCloud Drive. Run Now, or Run All on a # @scenario file, adds runs too."))
            }
            ForEach(records, id: \.id) { record in
                NavigationLink(value: CompactRoute.runRecord(record.file, record.id)) {
                    RunRow(record: record, showsFile: file == nil)
                }
            }
        }
        .compactListDensity()
        .restoresScroll(key: "history-\(file ?? "*")")
        .navigationTitle(file.map { ($0 as NSString).lastPathComponent } ?? "Run History")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let file {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Run Now", systemImage: "play.fill") {
                        if workspace.runNow(file: file, environment: workspace.selectedEnvironment) {
                            workspace.compactPath.append(.results)
                        }
                    }
                    .disabled(workspace.isRunning)
                }
            }
        }
        .onAppear(perform: load)
        .onChange(of: workspace.isRunning) { _, running in if !running { load() } }
        .refreshable {
            workspace.schedules.reloadRuns()
            load()
        }
    }

    private func load() {
        records = workspace.historyRecords(file: file)
    }
}

struct RunRow: View {
    let record: ScenarioRunRecord
    var showsFile = true

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: record.passed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .foregroundStyle(record.passed ? .green : .red)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(showsFile ? record.file : record.startedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.body.weight(.medium)).lineLimit(1)
                Text([showsFile ? record.startedAt.formatted(date: .abbreviated, time: .shortened) : nil,
                      record.environment ?? "no env",
                      "\(record.passedSteps)/\(record.steps) steps",
                      Format.duration(record.duration),
                      RunRow.trigger(record.trigger)].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                if !record.passed, let step = record.failedStep {
                    Text(step + (record.status.map { " · \($0)" } ?? "")).font(.caption).foregroundStyle(.red).lineLimit(1)
                }
            }
        }
    }

    static func trigger(_ t: ScenarioRunRecord.Trigger) -> String {
        switch t {
        case .schedule: "scheduled"
        case .manual: "run now"
        case .runAll: "run all"
        }
    }
}

/// One run: its summary and every step with status, time, failed tests and a masked excerpt.
struct RunRecordView: View {
    @Environment(Workspace.self) private var workspace
    let file: String
    let id: UUID

    var body: some View {
        if let record = workspace.historyRecords(file: file).first(where: { $0.id == id }) {
            List {
                Section {
                    RunRow(record: record, showsFile: true)
                    if let message = record.message {
                        Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    if let excerpt = record.excerpt {
                        Text(excerpt).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                }
                Section("Steps") {
                    ForEach(Array(record.stepResults.enumerated()), id: \.offset) { _, step in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Image(systemName: step.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .foregroundStyle(step.passed ? .green : .red)
                                MethodBadge(method: step.method)
                                Text(step.name + (step.iteration.map { " #\($0 + 1)" } ?? "")).lineLimit(2)
                                Spacer(minLength: 0)
                                if let status = step.status {
                                    Text("\(status)").font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(Theme.statusColor(status))
                                }
                            }
                            ForEach(step.failedTests, id: \.self) { t in
                                Text("✗ " + t).font(.caption).foregroundStyle(.red)
                            }
                            if let error = step.error { Text(error).font(.caption).foregroundStyle(.red) }
                            if let excerpt = step.excerpt, !excerpt.isEmpty {
                                Text(excerpt).font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary).lineLimit(3)
                            }
                        }
                    }
                }
            }
            .navigationTitle(record.startedAt.formatted(date: .abbreviated, time: .shortened))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Run Now", systemImage: "play.fill") {
                        if workspace.runNow(file: record.file, environment: record.environment) {
                            workspace.compactPath.append(.results)
                        }
                    }
                    .disabled(workspace.isRunning)
                }
            }
        } else {
            ContentUnavailableView("Run not found", systemImage: "clock.badge.questionmark")
        }
    }
}
