import AppKit
import SwiftUI
import TeapotCore

/// Schema completion list under the caret: kind icon, label, type / signature, and the
/// description (or deprecation reason) of the selected item. A child panel of the editor window
/// that never takes focus — the text view keeps typing and forwards ↑ ↓ ↩ ⇥ ⎋.
@MainActor
final class CompletionPopup {
    @Observable
    @MainActor
    final class Model {
        var items: [GQLCompletionItem] = []
        var selected = 0
        var onAccept: ((GQLCompletionItem) -> Void)?
    }

    private let model = Model()
    private var panel: NSPanel?

    var isVisible: Bool { panel?.isVisible == true }
    var selectedItem: GQLCompletionItem? { model.items[safeIndex: model.selected] }

    func show(items: [GQLCompletionItem], at anchor: NSRect, parent: NSWindow?, onAccept: @escaping (GQLCompletionItem) -> Void) {
        guard let parent else { return }
        let previous = selectedItem?.id
        model.items = items
        model.selected = items.firstIndex { $0.id == previous } ?? 0
        model.onAccept = onAccept
        let panel = self.panel ?? makePanel()
        let rows = CGFloat(min(items.count, 9))
        let size = NSSize(width: 460, height: rows * 24 + 12 + 64)
        // Below the line; above it when there is no room.
        var origin = NSPoint(x: anchor.minX - 28, y: anchor.minY - size.height - 2)
        if let screen = parent.screen?.visibleFrame, origin.y < screen.minY {
            origin.y = anchor.maxY + 2
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        if panel.parent == nil { parent.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    func hide() {
        guard let panel, panel.isVisible else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    func move(_ delta: Int) {
        guard !model.items.isEmpty else { return }
        model.selected = max(0, min(model.items.count - 1, model.selected + delta))
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.becomesKeyOnlyIfNeeded = true
        let host = NSHostingView(rootView: CompletionList(model: model))
        host.sizingOptions = []
        panel.contentView = host
        self.panel = panel
        return panel
    }
}

private struct CompletionList: View {
    @Bindable var model: CompletionPopup.Model

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(model.items.enumerated()), id: \.element.id) { i, item in
                            row(item, selected: i == model.selected)
                                .id(i)
                                .contentShape(.rect)
                                .onTapGesture(count: 2) { model.onAccept?(item) }
                                .onTapGesture { model.selected = i }
                        }
                    }
                    .padding(6)
                }
                .onChange(of: model.selected) { _, new in proxy.scrollTo(new) }
            }
            Divider()
            details
                .frame(maxWidth: .infinity, minHeight: 56, maxHeight: 56, alignment: .topLeading)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
        }
        .background(.regularMaterial, in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator, lineWidth: 0.5))
    }

    private func row(_ item: GQLCompletionItem, selected: Bool) -> some View {
        HStack(spacing: 7) {
            Text(Self.badge(item.kind))
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
                .frame(width: 18, height: 16)
                .background(Self.color(item.kind), in: .rect(cornerRadius: 4))
            Text(item.label)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .strikethrough(item.isDeprecated)
                .foregroundStyle(item.isDeprecated ? .secondary : .primary)
                .lineLimit(1)
            Spacer(minLength: 8)
            if let detail = item.detail {
                Text(detail)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(selected ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 24)
        .background(selected ? Color.accentColor.opacity(0.22) : .clear, in: .rect(cornerRadius: 5))
    }

    @ViewBuilder
    private var details: some View {
        if let item = model.items[safeIndex: model.selected] {
            VStack(alignment: .leading, spacing: 3) {
                if item.isDeprecated {
                    Label("Deprecated" + (item.deprecationReason.map { ": \($0)" } ?? ""), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
                Text(item.documentation ?? Self.fallback(item))
                    .foregroundStyle(item.documentation == nil ? .tertiary : .secondary)
                    .lineLimit(item.isDeprecated ? 2 : 3)
            }
            .font(.system(size: 11.5))
        }
    }

    static func fallback(_ item: GQLCompletionItem) -> String {
        switch item.kind {
        case .keyword: "Keyword"
        case .variable: "Variable of this operation"
        case .fragment: "Fragment"
        default: "No description in the schema"
        }
    }

    static func badge(_ kind: GQLCompletionItem.Kind) -> String {
        switch kind {
        case .field: "F"
        case .argument: "A"
        case .enumValue: "E"
        case .inputField: "I"
        case .variable: "$"
        case .fragment: "…"
        case .directive: "@"
        case .type: "T"
        case .keyword: "K"
        case .value: "V"
        }
    }

    static func color(_ kind: GQLCompletionItem.Kind) -> Color {
        switch kind {
        case .field: Color(nsColor: Theme.graphQLPink)
        case .argument, .inputField: .purple
        case .enumValue, .value: .orange
        case .variable: Color(nsColor: Theme.methodColor("POST"))
        case .fragment, .keyword: .gray
        case .directive: .teal
        case .type: .blue
        }
    }
}
