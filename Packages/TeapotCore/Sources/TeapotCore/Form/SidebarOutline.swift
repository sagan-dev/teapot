import Foundation

/// A globally unique, stable identity for a sidebar row. Every kind is namespaced, and ids of
/// children include their parent (a request index alone is not unique across files; a tag name
/// is not unique across collections), so the outline never hands two rows the same identity.
public struct SidebarRowID: Hashable, Sendable, CustomStringConvertible {
    public let raw: String
    public var description: String { raw }

    private init(_ raw: String) { self.raw = raw }

    private static let sep = "\u{1F}"

    public static func file(_ path: String) -> Self { .init("file:" + path) }
    public static func request(_ path: String, index: Int) -> Self { .init("request:" + path + sep + String(index)) }
    /// A folder of the opened folder (M14 one tree), by its folder-relative path.
    public static func folder(_ path: String) -> Self { .init("folder:" + path) }
    public static func collection(_ id: String) -> Self { .init("collection:" + id) }
    public static func tag(_ collectionID: String, _ tag: String) -> Self { .init("tag:" + collectionID + sep + tag) }
    public static func operation(_ collectionID: String, _ operationID: String) -> Self { .init("operation:" + collectionID + sep + operationID) }
    public static func scratch(_ index: Int) -> Self { .init("scratch:" + String(index)) }
    public static func history(_ id: String) -> Self { .init("history:" + id) }
    /// A message row (empty state, error, progress) of a parent or section.
    public static func note(_ owner: String, _ name: String) -> Self { .init("note:" + owner + sep + name) }
}

/// A tree of sidebar rows, flattened into the visible rows by the expansion state. The app
/// draws the flat list itself (own disclosure chevrons and indentation) instead of nesting
/// `DisclosureGroup`s, whose row reuse in the macOS outline mixed up parents and children.
public struct OutlineNode<Payload> {
    public var id: SidebarRowID
    public var payload: Payload
    public var children: [OutlineNode<Payload>]
    /// Shows a chevron even without children (a collection that is still loading).
    public var isExpandable: Bool

    public init(id: SidebarRowID, payload: Payload, children: [OutlineNode<Payload>] = [], isExpandable: Bool? = nil) {
        self.id = id
        self.payload = payload
        self.children = children
        self.isExpandable = isExpandable ?? !children.isEmpty
    }
}

public struct OutlineRow<Payload>: Identifiable {
    public var id: SidebarRowID
    public var payload: Payload
    public var depth: Int
    public var isExpandable: Bool
    public var isExpanded: Bool
}

public enum Outline {
    /// Visible rows in display order: a parent, then (when expanded) its children one level deeper.
    public static func flatten<P>(_ nodes: [OutlineNode<P>], depth: Int = 0, isExpanded: (SidebarRowID) -> Bool) -> [OutlineRow<P>] {
        var out: [OutlineRow<P>] = []
        for node in nodes {
            let expanded = node.isExpandable && isExpanded(node.id)
            out.append(OutlineRow(id: node.id, payload: node.payload, depth: depth, isExpandable: node.isExpandable, isExpanded: expanded))
            if expanded { out += flatten(node.children, depth: depth + 1, isExpanded: isExpanded) }
        }
        return out
    }

    /// Every id of the tree (for uniqueness checks).
    public static func allIDs<P>(_ nodes: [OutlineNode<P>]) -> [SidebarRowID] {
        nodes.flatMap { [$0.id] + allIDs($0.children) }
    }
}
