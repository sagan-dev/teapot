import SwiftUI
import TeapotCore

/// The Data table of a request card: the rows of the bound CSV file (`# @data ./file.csv`) —
/// edit values, add and delete rows, run one row or all of them. Only changed rows are rewritten
/// (`CSVDocument`); the file keeps its encoding, delimiter and line endings.
struct CompactDataView: View {
    @Environment(Workspace.self) private var workspace
    let ref: RequestReference
    @State private var document: CSVDocument?
    @State private var error: String?
    @State private var editingRow: EditedRow?

    private struct EditedRow: Identifiable {
        var index: Int
        var values: [String]
        var isNew: Bool
        var id: Int { index }
    }

    var body: some View {
        if let found = workspace.card(ref) {
            let (file, request) = found
            if let binding = DataBinding(request) {
                table(file, request, binding: binding)
                    .task(id: "\(binding.path)-\(workspace.dataRevision)") { load(file, request) }
            } else {
                ContentUnavailableView {
                    Label("No data file", systemImage: "tablecells")
                } description: {
                    Text("Bind a CSV file: every column becomes a variable and every row one run of the request (adds # @data ./file.csv).")
                } actions: {
                    Button("Bind CSV…") { workspace.chooseDataFile(for: request, in: file) }
                }
            }
        }
    }

    private func table(_ file: HTTPFileDocument, _ request: HTTPRequestDefinition, binding: DataBinding) -> some View {
        let results = workspace.rowResults(for: request, in: file)
        return List {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
            }
            if let document {
                Section {
                    ForEach(Array(document.rows.enumerated()), id: \.offset) { i, row in
                        HStack(spacing: 10) {
                            status(results[i])
                            Button {
                                editingRow = EditedRow(index: i, values: row, isNew: false)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Row \(i + 1)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    Text(zip(document.columns, row).prefix(3).map { "\($0)=\($1)" }.joined(separator: "  "))
                                        .font(.system(.callout, design: .monospaced))
                                        .lineLimit(2)
                                        .foregroundStyle(.primary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                            Button("Run Row", systemImage: "play.fill") {
                                workspace.focus(ref)
                                workspace.run(request, in: file, rows: [i])
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .disabled(workspace.isRunning)
                        }
                    }
                    .onDelete { offsets in
                        guard var doc = self.document else { return }
                        for i in offsets.sorted(by: >) { doc.deleteRow(i) }
                        save(doc, request, file)
                    }
                } header: {
                    Text("\(binding.path) · \(document.columns.count) columns · \(document.rows.count) rows")
                } footer: {
                    Text("Tap a row to edit it, swipe to delete. Rows run in order with Run All Rows; ▶ runs one row.")
                }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Button("Add Row", systemImage: "plus") {
                    guard let document else { return }
                    editingRow = EditedRow(index: document.rows.count, values: Array(repeating: "", count: document.columns.count), isNew: true)
                }
                .disabled(document == nil)
                Spacer()
                Button("Run All Rows", systemImage: "forward.fill") {
                    workspace.focus(ref)
                    workspace.run(request, in: file)
                    workspace.cardTab = .response
                }
                .disabled(workspace.isRunning || document?.rows.isEmpty != false)
            }
        }
        .sheet(item: $editingRow) { row in
            RowEditor(columns: document?.columns ?? [], row: row.index, isNew: row.isNew, values: row.values) { values in
                guard var doc = self.document else { return }
                let index = row.isNew ? doc.addRow(values) : row.index
                if !row.isNew {
                    for (c, v) in values.enumerated() { doc.setValue(v, row: index, column: c) }
                }
                save(doc, request, file)
            }
        }
    }

    @ViewBuilder
    private func status(_ result: ExchangeResult?) -> some View {
        if let result {
            Image(systemName: result.isSuccess ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(result.isSuccess ? .green : .red)
                .accessibilityLabel(result.isSuccess ? "Passed" : "Failed")
        } else {
            Image(systemName: "circle").foregroundStyle(.tertiary)
        }
    }

    private func load(_ file: HTTPFileDocument, _ request: HTTPRequestDefinition) {
        switch workspace.csvDocument(for: request, in: file) {
        case .success(let doc)?:
            document = doc
            error = nil
        case .failure(let e)?:
            document = nil
            error = (e as? CustomStringConvertible)?.description ?? e.localizedDescription
        case nil:
            document = nil
        }
    }

    private func save(_ doc: CSVDocument, _ request: HTTPRequestDefinition, _ file: HTTPFileDocument) {
        document = doc
        error = workspace.saveCSV(doc, for: request, in: file)
    }
}

/// Edits the values of one row (one field per column).
private struct RowEditor: View {
    let columns: [String]
    let row: Int
    let isNew: Bool
    @State var values: [String]
    let onSave: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss

    init(columns: [String], row: Int, isNew: Bool, values: [String], onSave: @escaping ([String]) -> Void) {
        self.columns = columns
        self.row = row
        self.isNew = isNew
        _values = State(initialValue: values)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                ForEach(Array(columns.enumerated()), id: \.offset) { i, column in
                    LabeledContent {
                        TextField(column, text: $values[i])
                            .font(.system(.body, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                    } label: {
                        Text(column).font(.callout.monospaced())
                    }
                }
            }
            .navigationTitle(isNew ? "New Row" : "Row \(row + 1)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? "Add" : "Save") {
                        onSave(values)
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
