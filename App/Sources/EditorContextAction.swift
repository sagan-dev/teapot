import Foundation

/// An extra context-menu item of a read-only editor at a text offset (e.g. "Add Test: Equals This Value").
struct EditorContextAction {
    var title: String
    var systemImage: String
    var action: () -> Void
}
