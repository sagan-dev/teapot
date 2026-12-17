import SwiftUI
import TeapotCore

/// DevTools-style tabs: as many as fit, in `TabBarModel.arrange` order, the rest in a trailing
/// "»" menu. The selected tab is always visible. Label widths are measured once from a hidden copy
/// of the labels (they do not depend on the selection, so switching tabs never re-flows the bar),
/// and the available width comes from the bar's own frame.
struct OverflowTabBar: View {
    /// In display order (`TabBarModel.arrange`).
    let tabs: [TabBarModel.Tab]
    @Binding var selection: String
    /// Optional VoiceOver detail per tab ("14 headers"): counts live here, not in the labels.
    var accessibilityDetail: (String) -> String? = { _ in nil }

    @State private var widths: [String: Double] = [:]
    @State private var available: Double = 0
    private static let spacing: Double = 2
    private static let overflowWidth: Double = 30

    var body: some View {
        let split = TabBarModel.split(tabs, widths: widths, available: available, spacing: Self.spacing,
                                      overflowWidth: Self.overflowWidth, selected: selection)
        let byID = Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, $0) })
        HStack(spacing: Self.spacing) {
            ForEach(split.visible, id: \.self) { id in
                if let tab = byID[id] { button(tab) }
            }
            if split.hasOverflow { overflowMenu(split, byID: byID) }
        }
        .padding(2)
        .background(.quaternary.opacity(0.6), in: .capsule)
        .opacity(widths.isEmpty || available == 0 ? 0 : 1)
        .animation(.snappy(duration: 0.2), value: tabs.map(\.id))
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Double.self) { Double($0.size.width) - 4 } action: { available = $0 }
        .background(alignment: .leading) {
            // Measures every label once at its ideal width, invisibly.
            HStack(spacing: 0) {
                ForEach(tabs) { tab in
                    label(tab, selected: false)
                        .fixedSize()
                        .onGeometryChange(for: Double.self) { Double($0.size.width) } action: { widths[tab.id] = $0 }
                }
            }
            .hidden()
            .accessibilityHidden(true)
        }
    }

    private func label(_ tab: TabBarModel.Tab, selected: Bool) -> some View {
        HStack(spacing: 4) {
            Text(tab.id)
            if let indicator = tab.indicator {
                Circle().fill(color(indicator)).frame(width: 6, height: 6)
            }
        }
        .font(.callout.weight(selected ? .semibold : .regular))
        .lineLimit(1)
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
    }

    private func button(_ tab: TabBarModel.Tab) -> some View {
        let selected = tab.id == selection
        return Button {
            selection = tab.id
        } label: {
            label(tab, selected: selected)
                .foregroundStyle(tab.isEnabled || selected ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                .background {
                    if selected {
                        Capsule().fill(.background).shadow(color: .black.opacity(0.12), radius: 1, y: 0.5)
                    }
                }
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .disabled(!tab.isEnabled && !selected)
        .help(tab.isEnabled ? "" : (tab.emptyHint ?? ""))
        .accessibilityLabel([tab.id, accessibilityDetail(tab.id)].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func overflowMenu(_ split: TabBarModel.Split, byID: [String: TabBarModel.Tab]) -> some View {
        Menu {
            ForEach(split.overflowWithContent, id: \.self) { id in
                Button(id) { selection = id }
            }
            if !split.overflowWithContent.isEmpty, !split.overflowEmpty.isEmpty { Divider() }
            ForEach(split.overflowEmpty, id: \.self) { id in
                Button(id) { selection = id }
                    .disabled(!(byID[id]?.isEnabled ?? false))
            }
        } label: {
            HStack(spacing: 2) {
                Image(systemName: "chevron.right.2")
                if split.overflowHasContent {
                    Circle().fill(.secondary).frame(width: 5, height: 5)
                }
            }
            .font(.caption.weight(.semibold))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: Self.overflowWidth - 4)
        .help("More tabs")
        .accessibilityLabel("More tabs")
    }

    private func color(_ indicator: TabBarModel.Indicator) -> Color {
        switch indicator {
        case .red: .red
        case .amber: .orange
        case .green: .green
        }
    }
}
