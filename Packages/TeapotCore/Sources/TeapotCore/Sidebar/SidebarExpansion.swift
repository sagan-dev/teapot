import Foundation

/// Expansion of sidebar rows across reloads. Rows are keyed by stable ids (a collection's path
/// or URL, a file's URL), so a reload after remove / hide / refresh / add / rename keeps what the
/// user expanded or collapsed. Only the first load of a folder expands the first few rows; a row
/// that appears later stays collapsed unless the action that added it expands it itself.
public struct SidebarExpansion<ID: Hashable>: Sendable where ID: Sendable {
    public private(set) var expanded: Set<ID>
    /// Whether the folder's first load already seeded the defaults.
    public private(set) var seeded: Bool

    public init(expanded: Set<ID> = [], seeded: Bool = false) {
        self.expanded = expanded
        self.seeded = seeded
    }

    /// After a (re)load listing `ids` in sidebar order.
    public mutating func reloaded(_ ids: [ID], defaultExpanded count: Int) {
        if !seeded {
            expanded.formUnion(ids.prefix(count))
            seeded = true
        }
        // Rows that are gone keep their state (Undo brings them back as they were).
    }

    /// A new folder: forget everything.
    public mutating func reset() {
        expanded = []
        seeded = false
    }

    public static func reloaded(_ expanded: Set<ID>, seeded: inout Bool, ids: [ID], defaultExpanded count: Int) -> Set<ID> {
        var s = SidebarExpansion(expanded: expanded, seeded: seeded)
        s.reloaded(ids, defaultExpanded: count)
        seeded = s.seeded
        return s.expanded
    }
}
