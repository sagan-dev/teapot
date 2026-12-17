import Foundation
import Observation
import TeapotCore

/// The built-in mock server (M8): routes from `# @mock` / `<>` responses of the `.http` files
/// and from the OpenAPI collections, served on `127.0.0.1:<port>` with a request log.
@Observable
@MainActor
final class MockServerModel {
    var port: Int = UserDefaults.standard.object(forKey: Keys.port) as? Int ?? 4180 {
        didSet { UserDefaults.standard.set(port, forKey: Keys.port) }
    }
    var includeHTTPFiles = UserDefaults.standard.object(forKey: Keys.http) as? Bool ?? true {
        didSet { UserDefaults.standard.set(includeHTTPFiles, forKey: Keys.http) }
    }
    var includeCollections = UserDefaults.standard.object(forKey: Keys.openAPI) as? Bool ?? true {
        didSet { UserDefaults.standard.set(includeCollections, forKey: Keys.openAPI) }
    }

    private(set) var routes: [MockRoute] = []
    private(set) var problems: [MockRouteBuilder.Problem] = []
    private(set) var log: [MockLogEntry] = []
    private(set) var boundPort: UInt16?
    private(set) var isStarting = false
    var error: String?
    var selectedLogID: MockLogEntry.ID?

    @ObservationIgnored private var server: MockServer?

    private enum Keys {
        static let port = "mockPort"
        static let http = "mockHTTPFiles"
        static let openAPI = "mockCollections"
    }

    static let maxLogEntries = 500

    var isRunning: Bool { boundPort != nil }
    var baseURL: String? { boundPort.map { "http://127.0.0.1:\($0)" } }

    /// Rebuilds the routes from the opened folder (and hands them to the running server).
    func refreshRoutes(_ workspace: Workspace) {
        var problems: [MockRouteBuilder.Problem] = []
        var routes: [MockRoute] = []
        if includeHTTPFiles {
            let variables = workspace.environments.variables(for: workspace.selectedEnvironment)
            let idea = workspace.folderURL.map { [$0.appendingPathComponent(".idea/httpRequests", isDirectory: true)] } ?? []
            for file in workspace.files {
                routes += MockRouteBuilder.routes(
                    file: file.parsed, text: file.text, relativePath: file.relativePath,
                    baseDirectory: file.url.deletingLastPathComponent(), variables: variables,
                    extraDirectories: idea, problems: &problems)
            }
        }
        if includeCollections {
            for collection in workspace.collections {
                if let doc = collection.document { routes += MockRouteBuilder.routes(openAPI: doc, collection: collection.name) }
            }
        }
        self.routes = routes
        self.problems = problems
        server?.update(routes: routes)
    }

    func start(_ workspace: Workspace) {
        guard server == nil, !isStarting else { return }
        refreshRoutes(workspace)
        error = nil
        do {
            let server = try MockServer(port: port, routes: routes) { [weak self] entry in
                Task { @MainActor in self?.append(entry) }
            }
            self.server = server
            isStarting = true
            Task {
                do {
                    let bound = try await server.start()
                    guard self.server === server else { return }
                    boundPort = bound
                } catch {
                    server.stop()
                    if self.server === server { self.server = nil }
                    self.error = String(describing: error)
                }
                isStarting = false
            }
        } catch {
            self.error = String(describing: error)
        }
    }

    func stop() {
        server?.stop()
        server = nil
        boundPort = nil
        isStarting = false
    }

    func clearLog() {
        log = []
        selectedLogID = nil
    }

    private func append(_ entry: MockLogEntry) {
        guard server != nil else { return }
        log.insert(entry, at: 0)
        if log.count > Self.maxLogEntries { log.removeLast(log.count - Self.maxLogEntries) }
    }

    /// A route grouped by where it comes from (for the route list).
    var routesBySource: [(source: String, routes: [MockRoute])] {
        var order: [String] = []
        var groups: [String: [MockRoute]] = [:]
        for r in routes {
            let key: String
            switch r.source {
            case .http(let file, _, _): key = file
            case .openAPI(let collection, _): key = collection
            }
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(r)
        }
        return order.map { ($0, groups[$0] ?? []) }
    }
}
