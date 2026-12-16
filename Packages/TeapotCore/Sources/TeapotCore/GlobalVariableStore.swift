import Foundation

/// `client.global` storage: variables (and global headers) shared by every request of a
/// workspace and kept across runs and app launches. Persisted as JSON at `fileURL`
/// (the app puts it in Application Support, never into the user's folder or repo).
public final class GlobalVariableStore: @unchecked Sendable {
    private struct Snapshot: Codable {
        var variables: [String: JSONValue] = [:]
        var headers: [String: String] = [:]
    }

    public let fileURL: URL?
    private let lock = NSLock()
    private var state = Snapshot()
    private var dirty = false

    /// - Parameter fileURL: where to persist; `nil` keeps values in memory only.
    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let snap = try? JSONDecoder().decode(Snapshot.self, from: data) {
            state = snap
        }
    }

    public var variables: [String: JSONValue] { lock.withLock { state.variables } }
    public var headers: [String: String] { lock.withLock { state.headers } }
    public var isEmpty: Bool { lock.withLock { state.variables.isEmpty } }

    public func get(_ name: String) -> JSONValue? { lock.withLock { state.variables[name] } }

    public func set(_ name: String, _ value: JSONValue) {
        lock.withLock { state.variables[name] = value; dirty = true }
    }

    public func clear(_ name: String) {
        lock.withLock { if state.variables.removeValue(forKey: name) != nil { dirty = true } }
    }

    public func clearAll() {
        lock.withLock { state.variables.removeAll(); state.headers.removeAll(); dirty = true }
    }

    public func setHeader(_ name: String, _ value: String) {
        lock.withLock { state.headers[name] = value; dirty = true }
    }

    public func clearHeader(_ name: String) {
        lock.withLock {
            for key in state.headers.keys where key.caseInsensitiveCompare(name) == .orderedSame {
                state.headers.removeValue(forKey: key)
                dirty = true
            }
        }
    }

    /// String values for `{{name}}` substitution.
    public var stringValues: [String: String] { variables.mapValues(\.stringValue) }

    /// Writes pending changes to disk (no-op for in-memory stores).
    public func save() {
        let (snap, needsSave): (Snapshot, Bool) = lock.withLock {
            defer { dirty = false }
            return (state, dirty)
        }
        guard needsSave, let fileURL else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(snap).write(to: fileURL, options: .atomic)
        } catch {
            NSLog("Teapot: could not save globals: \(error)")
        }
    }
}
