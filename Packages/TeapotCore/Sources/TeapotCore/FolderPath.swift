import Foundation

/// Paths of files relative to the opened folder.
///
/// On iOS the same folder is reached as `/private/var/…` and `/var/…` (`/var` is a symlink), and
/// directory enumerators return the resolved form, so plain prefix checks fail and leak absolute
/// paths into the UI ("/private…/kettle.openapi.json"). Both sides are standardized and resolved,
/// and a leading `/private` is compared without it.
public enum FolderPath {
    /// `url` relative to `folder` (`api/shop.http`), or nil when it is not inside the folder.
    public static func relative(_ url: URL, to folder: URL) -> String? {
        let file = components(url)
        let root = components(folder)
        guard file.count > root.count, Array(file.prefix(root.count)) == root else { return nil }
        return file.dropFirst(root.count).joined(separator: "/")
    }

    /// `relative(_:to:)`, or the file name for a file outside the folder.
    public static func display(_ url: URL, in folder: URL?) -> String {
        folder.flatMap { relative(url, to: $0) } ?? url.lastPathComponent
    }

    public static func contains(_ url: URL, in folder: URL) -> Bool { relative(url, to: folder) != nil }

    static func components(_ url: URL) -> [String] {
        var parts = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents.filter { $0 != "/" }
        if parts.first == "private", parts.count > 1, ["var", "tmp", "etc"].contains(parts[1]) { parts.removeFirst() }
        return parts
    }
}
