import SwiftUI

/// Column of a `ZebraTable`: fixed width, or flexible (`width == nil`, shares the rest).
struct ZebraColumn: Identifiable {
    let title: String
    var width: CGFloat?
    var alignment: Alignment = .leading
    var id: String { title }

    static let enabled = ZebraColumn(title: "", width: 34, alignment: .center)
}

/// The one table style of the app (Params, Headers, response headers): a header row, zebra
/// rows (subtle alternate background) and vertical cell separators.
struct ZebraTable<Content: View>: View {
    let columns: [ZebraColumn]
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            ZebraRow(index: -1, columns: columns) { column in
                Text(column.title.uppercased())
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .background(.background.secondary)
            Rectangle().fill(.separator).frame(height: 0.5)
            content
        }
        .clipShape(.rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator, lineWidth: 0.5))
    }
}

/// One row: cells laid out per column with a hairline between them; odd rows are tinted.
struct ZebraRow<Cell: View>: View {
    let index: Int
    let columns: [ZebraColumn]
    var dimmed = false
    @ViewBuilder var cell: (ZebraColumn) -> Cell

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(columns.enumerated()), id: \.offset) { i, column in
                Group {
                    if let width = column.width {
                        cell(column).frame(width: width - 16, alignment: column.alignment)
                    } else {
                        cell(column).frame(maxWidth: .infinity, alignment: column.alignment)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                if i < columns.count - 1 {
                    Rectangle().fill(.separator).frame(width: 0.5).frame(maxHeight: .infinity)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: 28)
        .opacity(dimmed ? 0.55 : 1)
        .background(index >= 0 && index % 2 == 1 ? Color.primary.opacity(0.045) : .clear)
    }
}

/// A borderless text field that fits table cells.
struct CellTextField: View {
    let placeholder: String
    @Binding var text: String
    var monospaced = true

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(monospaced ? .system(size: 12, design: .monospaced) : .callout)
    }
}
