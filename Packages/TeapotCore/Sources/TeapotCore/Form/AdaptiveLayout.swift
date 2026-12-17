import Foundation

/// Which layout the app shows for a window's size classes (iPhone, iPhone Duo folded / unfolded,
/// iPad Split View). The decision lives here so it is unit-tested with plain values.
public enum AdaptiveLayout: String, Sendable, Hashable, Codable {
    /// Running requests: collections → files → request card (iPhone, folded Duo, narrow Split View).
    case compact
    /// The full iPad UI with the code editor (iPad, unfolded Duo).
    case regular

    /// `regular` only when both size classes are regular. A landscape iPhone (regular width but
    /// compact height) keeps the compact layout: there is no room for an editor and a response.
    public static func resolve(horizontalCompact: Bool, verticalCompact: Bool) -> AdaptiveLayout {
        horizontalCompact || verticalCompact ? .compact : .regular
    }
}

/// A request of a file, remembered across edits and layout changes: by index, checked against
/// the request's name and method, so it survives requests being added above it.
public struct RequestReference: Sendable, Hashable, Codable {
    public var fileURL: URL
    public var index: Int
    public var name: String?
    public var method: String
    public var url: String

    public init(fileURL: URL, request: HTTPRequestDefinition) {
        self.fileURL = fileURL
        index = request.index
        name = request.name
        method = request.method
        url = request.url
    }

    /// The same request in a (re-parsed) file: the one at the same index when it still has the
    /// same name and method, else the first with the same name, else the same method and URL,
    /// else the request now at that index, else the last request.
    public func resolve(in file: HTTPFile) -> HTTPRequestDefinition? {
        let requests = file.requests
        if let r = requests[safeIndex: index], r.name == name, r.method == method { return r }
        if let name, let r = requests.first(where: { $0.name == name }) { return r }
        if let r = requests.first(where: { $0.method == method && $0.url == url }) { return r }
        return requests[safeIndex: index] ?? requests.last
    }
}

extension HTTPFile {
    /// The request a caret on `line` belongs to: the block containing the line, else the nearest
    /// request above it (comments between requests), else the first request.
    public func request(nearLine line: Int) -> HTTPRequestDefinition? {
        if let r = request(atLine: line) { return r }
        return requests.last { $0.range.startLine <= line } ?? requests.first
    }
}
