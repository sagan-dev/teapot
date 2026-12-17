import Foundation

/// The DevTools-style tab bars of the request and response panes: which tabs show, in which
/// order, which are enabled, and which go into the trailing "»" menu. Pure functions, so the
/// rules are tested here and the views only measure and draw.
public enum TabBarModel {
    public enum Group: Sendable, Hashable {
        /// Pinned first in a fixed order (Body, Headers, Cookies): muscle memory.
        case core
        /// After the core tabs; those with content first, then the empty ones.
        case dynamic
    }

    /// A small trailing dot instead of a count.
    public enum Indicator: Sendable, Hashable {
        case red, amber, green
    }

    public struct Tab: Sendable, Hashable, Identifiable {
        public var id: String
        public var group: Group
        public var hasContent: Bool
        /// Editor-like tabs (Tests with its "Add test" bar, request-side Params / Headers / …)
        /// stay clickable while empty.
        public var enabledWhenEmpty: Bool
        /// JWT: not shown at all without a token.
        public var hiddenWhenEmpty: Bool
        public var indicator: Indicator?
        /// Shown on a disabled tab ("No cookies in this response").
        public var emptyHint: String?

        public init(id: String, group: Group, hasContent: Bool, enabledWhenEmpty: Bool = false,
                    hiddenWhenEmpty: Bool = false, indicator: Indicator? = nil, emptyHint: String? = nil) {
            self.id = id
            self.group = group
            self.hasContent = hasContent
            self.enabledWhenEmpty = enabledWhenEmpty
            self.hiddenWhenEmpty = hiddenWhenEmpty
            self.indicator = indicator
            self.emptyHint = emptyHint
        }

        public var isEnabled: Bool { hasContent || enabledWhenEmpty }
    }

    /// Tabs in display order, given in canonical order. Core tabs keep their order and slots
    /// (empty ones stay, disabled unless editors); only when every core tab is empty (a network
    /// error) do they move behind the dynamic tabs that have content. Dynamic tabs: content
    /// first, then empty; canonical order within each part. Hidden-when-empty tabs are dropped.
    public static func arrange(_ tabs: [Tab]) -> [Tab] {
        let shown = tabs.filter { $0.hasContent || !$0.hiddenWhenEmpty }
        let core = shown.filter { $0.group == .core }
        let dynamic = shown.filter { $0.group == .dynamic }
        let full = dynamic.filter(\.hasContent), empty = dynamic.filter { !$0.hasContent }
        if !core.isEmpty, !core.contains(where: \.hasContent), !full.isEmpty {
            return full + core + empty
        }
        return core + full + empty
    }

    public struct Split: Sendable, Equatable {
        public var visible: [String]
        /// Overflow menu: tabs with content first, then the empty ones (a separator between).
        public var overflowWithContent: [String]
        public var overflowEmpty: [String]
        /// The "»" button shows a dot: something with content is hidden in it.
        public var overflowHasContent: Bool { !overflowWithContent.isEmpty }
        public var hasOverflow: Bool { !overflowWithContent.isEmpty || !overflowEmpty.isEmpty }
    }

    /// As many tabs as fit in `available` points, in order; the rest go into the menu. The
    /// selected tab is always visible: when it would overflow, it takes the last visible slot.
    /// `spacing` separates tabs; `overflowWidth` is the "»" button, reserved only when needed.
    public static func split(_ ordered: [Tab], widths: [String: Double], available: Double,
                             spacing: Double = 0, overflowWidth: Double, selected: String?) -> Split {
        func width(_ ids: [String]) -> Double {
            ids.reduce(0) { $0 + (widths[$1] ?? 0) } + spacing * Double(max(0, ids.count - 1))
        }
        let ids = ordered.map(\.id)
        if width(ids) <= available {
            return Split(visible: ids, overflowWithContent: [], overflowEmpty: [])
        }
        let room = available - overflowWidth - spacing
        var visible: [String] = []
        for id in ids {
            if width(visible + [id]) <= room { visible.append(id) } else { break }
        }
        if let selected, ids.contains(selected), !visible.contains(selected) {
            // Make room for the selected tab at the end, dropping from the end.
            while !visible.isEmpty, width(visible + [selected]) > room { visible.removeLast() }
            visible.append(selected)
        }
        let hidden = ordered.filter { !visible.contains($0.id) }
        return Split(visible: visible,
                     overflowWithContent: hidden.filter(\.hasContent).map(\.id),
                     overflowEmpty: hidden.filter { !$0.hasContent }.map(\.id))
    }
}
