import Foundation

// M14 "One tree": an OpenAPI spec is optional and attached to a folder. It describes how to send
// the requests of that folder (and its subfolders); a `.http` request IS the request. Requests
// link to operations by method and path template only, so `.http` files stay plain JetBrains
// files with no new syntax.

// MARK: - Folder paths

/// Folder-relative directory paths: `""` is the opened folder, `"api/v2"` a subfolder.
public enum TreeFolder {
    /// The directory of a folder-relative file path (`api/teas.http` → `api`, `teas.http` → `""`).
    public static func of(file relativePath: String) -> String {
        guard let slash = relativePath.lastIndex(of: "/") else { return "" }
        return String(relativePath[..<slash])
    }

    /// The parent directory; nil for the opened folder.
    public static func parent(of folder: String) -> String? {
        guard !folder.isEmpty else { return nil }
        return of(file: folder)
    }

    /// `folder`, its parent, …, `""`.
    public static func chain(_ folder: String) -> [String] {
        var out = [folder]
        var current = folder
        while let p = parent(of: current) { out.append(p); current = p }
        return out
    }

    /// Whether `folder` is `ancestor` or inside it.
    public static func isInside(_ folder: String, _ ancestor: String) -> Bool {
        ancestor.isEmpty || folder == ancestor || folder.hasPrefix(ancestor + "/")
    }

    /// The deepest folder that contains all of `folders`.
    public static func commonAncestor(_ folders: [String]) -> String {
        guard var common = folders.first else { return "" }
        for f in folders.dropFirst() {
            while !isInside(f, common) { common = parent(of: common) ?? "" }
        }
        return common
    }

    /// The last path component (`api/v2` → `v2`).
    public static func name(_ folder: String) -> String {
        folder.split(separator: "/").last.map(String.init) ?? folder
    }

    /// The name of a new folder for an imported API, from its title (`info.title`): characters
    /// file systems reject (`/ \ : * ? " < > |`, control characters) become spaces, spaces
    /// collapse, leading dots go, at most 60 characters, "API" when nothing is left. A name that
    /// `existing` has (case-insensitive) gets " 2", " 3", …
    public static func newName(for title: String, existing: Set<String>) -> String {
        let rejected = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let cleaned = String(String.UnicodeScalarView(title.unicodeScalars.map { rejected.contains($0) ? " " : $0 }))
        var name = cleaned.split(separator: " ").joined(separator: " ")
        while name.hasPrefix(".") || name.hasPrefix(" ") { name.removeFirst() }
        name = String(name.prefix(60)).trimmingCharacters(in: .whitespaces)
        if name.isEmpty { name = "API" }
        let taken = Set(existing.map { $0.lowercased() })
        var candidate = name
        var n = 2
        while taken.contains(candidate.lowercased()) { candidate = "\(name) \(n)"; n += 1 }
        return candidate
    }
}

// MARK: - Specs and requests

/// A spec attached to a folder, as far as linking cares.
public struct FolderSpec: Sendable {
    /// The spec's key (its folder-relative path or URL, as in `.teapot/collections.json`).
    public var id: String
    /// The folder it is attached to (`""` = the opened folder).
    public var folder: String
    /// nil while it loads or when it failed: such a spec links nothing and flags nothing.
    public var operations: [OpenAPIOperation]?
    /// `METHOD /path` of operations that were in an earlier copy of the spec and are gone now.
    public var removed: Set<String>
    /// Server URLs of the spec as written (`https://{region}.shop.example/v1`, `/api`): their
    /// `scheme://host` counts as the API's base, their path as the base path before operation paths.
    public var servers: [String]

    public init(id: String, folder: String, operations: [OpenAPIOperation]?, removed: Set<String> = [], servers: [String] = []) {
        self.id = id
        self.folder = folder
        self.operations = operations
        self.removed = removed
        self.servers = servers
    }
}

/// One request of a `.http` file, as far as linking cares.
public struct TreeRequest: Hashable, Sendable {
    /// Folder-relative path of the file.
    public var file: String
    public var index: Int
    public var method: String
    public var url: String
    public var name: String

    public init(file: String, index: Int, method: String, url: String, name: String = "") {
        self.file = file
        self.index = index
        self.method = method
        self.url = url
        self.name = name
    }

    public var key: TreeRequestKey { TreeRequestKey(file: file, index: index) }
    public var folder: String { TreeFolder.of(file: file) }
}

public struct TreeRequestKey: Hashable, Sendable {
    public var file: String
    public var index: Int
    public init(file: String, index: Int) { self.file = file; self.index = index }
}

/// How a request relates to the spec of its folder.
public enum SpecLink: Hashable, Sendable {
    /// No spec applies (no spec for the folder, the spec is loading, or the request goes to
    /// another API than the spec describes).
    case none
    /// The operation the request sends (method + path template).
    case linked(specID: String, operationID: String)
    /// The request sends an operation that was in the spec and was removed from it: a warning.
    case removed(specID: String, operation: String)
    /// The request goes to the API of the spec, but the spec has no such operation.
    case undocumented(specID: String)

    public var specID: String? {
        switch self {
        case .none: nil
        case .linked(let id, _), .removed(let id, _), .undocumented(let id): id
        }
    }

    public var isDrift: Bool {
        switch self {
        case .removed, .undocumented: true
        case .none, .linked: false
        }
    }
}

// MARK: - Linking

/// Links the requests of a folder tree to the operations of the specs attached to its folders.
public struct SpecLinker: Sendable {
    public var specs: [FolderSpec]

    public init(specs: [FolderSpec]) { self.specs = specs }

    /// The specs that apply to a folder: those attached to it, then to its parent, … (nearest first).
    public func specs(for folder: String) -> [FolderSpec] {
        TreeFolder.chain(folder).flatMap { f in specs.filter { $0.folder == f } }
    }

    static let methods: Set<String> = Set(HTTPMethodName.all.map { $0.uppercased() })

    /// `scheme://host[:port]` or the leading `{{variable}}` of a URL: which API a request goes to.
    public static func base(of url: String) -> String? {
        let s = url.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("{{"), let close = s.range(of: "}}") {
            return String(s[..<close.upperBound]).replacingOccurrences(of: " ", with: "")
        }
        guard let scheme = s.range(of: "://") else { return nil }
        let rest = s[scheme.upperBound...]
        let host = rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        return (s[..<scheme.upperBound] + host).lowercased()
    }

    /// The best operation over the specs of the request's folder: the most literal segments,
    /// then the nearest folder.
    public func operation(for request: TreeRequest) -> (spec: FolderSpec, operation: OpenAPIOperation)? {
        guard Self.methods.contains(request.method.uppercased()) else { return nil }
        var best: (spec: FolderSpec, operation: OpenAPIOperation, score: Int)?
        for spec in specs(for: request.folder) {
            guard let ops = spec.operations,
                  let m = Self.match(method: request.method, url: request.url, in: ops, basePaths: Self.basePaths(spec.servers)) else { continue }
            if best == nil || m.score > best!.score { best = (spec, m.operation, m.score) }
        }
        return best.map { ($0.spec, $0.operation) }
    }

    /// The path segments of the servers (`https://x.example/api/v1` → `[api, v1]`, `/v1` → `[v1]`).
    public static func basePaths(_ servers: [String]) -> [[String]] {
        servers.map { server in
            var path = Substring(server)
            if let r = path.range(of: "://") {
                path = path[r.upperBound...]
                path = path.firstIndex(of: "/").map { path[$0...] } ?? ""
            }
            return path.split(separator: "/").map(String.init)
        }
    }

    /// Method + path template, where the segments before the template must be nothing (the base
    /// is in a variable such as `{{baseUrl}}`) or one of the servers' base paths: so
    /// `{{shop}}/shop/api/orders/1` does not link to `GET /orders/{id}` of a spec served at `/v1`.
    public static func match(method: String, url: String, in operations: [OpenAPIOperation], basePaths: [[String]]) -> (operation: OpenAPIOperation, score: Int)? {
        let segments = OperationMatcher.pathSegments(url)
        var best: (operation: OpenAPIOperation, score: Int)?
        for op in operations where op.method.caseInsensitiveCompare(method) == .orderedSame {
            let count = op.path.split(separator: "/").count
            guard let literals = OperationMatcher.score(template: op.path, segments: segments), literals > 0 || count == 0 else { continue }
            let prefix = Array(segments.prefix(segments.count - count))
            guard prefix.isEmpty || basePaths.contains(where: { basePathMatches($0, prefix) }) else { continue }
            let s = literals * 100 - prefix.count
            if best == nil || s > best!.score { best = (op, s) }
        }
        return best
    }

    static func basePathMatches(_ base: [String], _ prefix: [String]) -> Bool {
        guard base.count == prefix.count else { return false }
        return zip(base, prefix).allSatisfy { b, p in
            b == p || p.contains("{{") || (b.hasPrefix("{") && b.hasSuffix("}"))
        }
    }

    /// Links every request. A request that matches no operation is `removed` when it matches an
    /// operation the spec lost, `undocumented` when it goes to the API the spec describes, else
    /// `none` (another API). A base (`{{baseUrl}}`, `https://host`) is the spec's API when it is
    /// the host of one of its servers, or when at least half of the requests in the spec's folder
    /// that go to it send one of its operations (a `{{baseUrl}}` shared with other APIs is not).
    public func links(for requests: [TreeRequest]) -> [TreeRequestKey: SpecLink] {
        var out: [TreeRequestKey: SpecLink] = [:]
        var linkedPerBase: [String: [String: Int]] = [:]
        var unlinked: [TreeRequest] = []
        for r in requests {
            if let m = operation(for: r) {
                out[r.key] = .linked(specID: m.spec.id, operationID: m.operation.id)
                if let b = Self.base(of: r.url) { linkedPerBase[m.spec.id, default: [:]][b, default: 0] += 1 }
            } else {
                unlinked.append(r)
            }
        }
        var bases: [String: Set<String>] = [:]
        for spec in specs {
            var set = Set(spec.servers.filter { !$0.contains("{") }.compactMap(Self.base(of:)))
            for (base, linked) in linkedPerBase[spec.id] ?? [:] {
                let total = requests.filter {
                    TreeFolder.isInside($0.folder, spec.folder) && Self.methods.contains($0.method.uppercased()) && Self.base(of: $0.url) == base
                }.count
                if linked * 2 >= total { set.insert(base) }
            }
            bases[spec.id] = set
        }
        for r in unlinked {
            out[r.key] = link(unlinked: r, bases: bases)
        }
        return out
    }

    private func link(unlinked r: TreeRequest, bases: [String: Set<String>]) -> SpecLink {
        guard Self.methods.contains(r.method.uppercased()) else { return .none }
        let applicable = specs(for: r.folder).filter { $0.operations != nil }
        for spec in applicable where !spec.removed.isEmpty {
            let gone = spec.removed.compactMap(SpecOperationKey.operation(from:))
            if let m = Self.match(method: r.method, url: r.url, in: gone, basePaths: Self.basePaths(spec.servers)) {
                return .removed(specID: spec.id, operation: m.operation.id)
            }
        }
        guard let base = Self.base(of: r.url) else { return .none }
        if let spec = applicable.first(where: { bases[$0.id]?.contains(base) == true }) {
            return .undocumented(specID: spec.id)
        }
        return .none
    }

    /// Operations of a spec that no request links to, in spec order.
    public func unusedOperations(of specID: String, links: [TreeRequestKey: SpecLink]) -> [OpenAPIOperation] {
        guard let spec = specs.first(where: { $0.id == specID }), let ops = spec.operations else { return [] }
        var used = Set<String>()
        for case .linked(let id, let op) in links.values where id == specID { used.insert(op) }
        return ops.filter { !used.contains($0.id) }
    }
}

/// `GET /teas/{teaId}`: the identity of an operation across reloads of its spec.
public enum SpecOperationKey {
    public static func key(_ op: OpenAPIOperation) -> String { op.method.uppercased() + " " + op.path }

    /// A bare operation for a key (for matching removed operations).
    public static func operation(from key: String) -> OpenAPIOperation? {
        let parts = key.split(separator: " ", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        return OpenAPIOperation(method: String(parts[0]), path: String(parts[1]))
    }
}

// MARK: - Removed operations across launches

/// What the app remembers of a spec between loads (in Application Support, never in the user's
/// folder): the operations it had, and those it lost (until they come back).
public struct SpecSnapshot: Codable, Hashable, Sendable {
    public var known: [String]
    public var removed: [String]

    public init(known: [String] = [], removed: [String] = []) {
        self.known = known
        self.removed = removed
    }

    /// After a load with `current` operations: what was known and is gone joins `removed`;
    /// what is back leaves it.
    public mutating func update(current: [String]) {
        let now = Set(current)
        let lost = Set(known).subtracting(now)
        removed = Array(Set(removed).union(lost).subtracting(now)).sorted()
        known = Array(now).sorted()
    }

    /// A removed operation the user no longer wants flagged (the request was deleted or fixed).
    public mutating func forget(_ key: String) {
        removed.removeAll { $0 == key }
    }
}

/// Snapshots of every spec of one opened folder, in one JSON file.
public struct SpecSnapshotStore: Sendable {
    public let fileURL: URL
    public private(set) var snapshots: [String: SpecSnapshot]

    public init(fileURL: URL) {
        self.fileURL = fileURL
        snapshots = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([String: SpecSnapshot].self, from: $0) } ?? [:]
    }

    /// Records a load; returns the removed operations of the spec.
    @discardableResult
    public mutating func record(specID: String, operations: [OpenAPIOperation]) -> Set<String> {
        var s = snapshots[specID] ?? SpecSnapshot()
        s.update(current: operations.map(SpecOperationKey.key))
        if snapshots[specID] != s {
            snapshots[specID] = s
            save()
        }
        return Set(s.removed)
    }

    public func removed(specID: String) -> Set<String> { Set(snapshots[specID]?.removed ?? []) }

    public mutating func forget(specID: String, operation: String) {
        snapshots[specID]?.forget(operation)
        save()
    }

    func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(snapshots) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}

// MARK: - Attaching specs to folders (and migrating 1.x collections)

public enum SpecAttachment {
    /// A spec of the folder before M14 (a collection) or a discovered spec file.
    public struct Candidate: Sendable {
        public var id: String
        /// The folder of the spec file when it lives in the opened folder (not in `.teapot/`);
        /// nil for specs added by URL or copied into `.teapot/specs/`.
        public var fileFolder: String?
        /// The folder set by the user (`settings.folder` in `.teapot/collections.json`).
        public var configured: String?
        public var operations: [OpenAPIOperation]?
        /// Server URLs as written (base paths before operation paths).
        public var servers: [String]

        public init(id: String, fileFolder: String?, configured: String?, operations: [OpenAPIOperation]?, servers: [String] = []) {
            self.servers = servers
            self.id = id
            self.fileFolder = fileFolder
            self.configured = configured
            self.operations = operations
        }
    }

    /// The folder of a spec file path relative to the opened folder; nil when the file is in
    /// `.teapot/` (copied there) or outside the folder.
    public static func fileFolder(of relativePath: String?) -> String? {
        guard let p = relativePath, !p.hasPrefix("/"), !p.contains("://") else { return nil }
        if p == CollectionsConfig.directoryName || p.hasPrefix(CollectionsConfig.directoryName + "/") { return nil }
        return TreeFolder.of(file: p)
    }

    /// Where each spec is attached:
    /// 1. the folder the user chose, when it still exists;
    /// 2. else the deepest folder holding every request that sends one of its operations, within
    ///    the spec file's own folder (a spec added by URL or copied into `.teapot/`: anywhere);
    /// 3. else the spec file's folder, or the opened folder.
    /// Nothing is written: the result is kept in memory until the user changes something.
    public static func resolve(_ candidates: [Candidate], requests: [TreeRequest], folders: Set<String>) -> [String: String] {
        var out: [String: String] = [:]
        for c in candidates {
            if let configured = c.configured, configured.isEmpty || folders.contains(configured) {
                out[c.id] = configured
                continue
            }
            let scope = c.fileFolder ?? ""
            guard let ops = c.operations, !ops.isEmpty else { out[c.id] = scope; continue }
            let matching = requests.filter { r in
                TreeFolder.isInside(r.folder, scope)
                    && SpecLinker.methods.contains(r.method.uppercased())
                    && SpecLinker.match(method: r.method, url: r.url, in: ops, basePaths: SpecLinker.basePaths(c.servers)) != nil
            }
            out[c.id] = matching.isEmpty ? scope : TreeFolder.commonAncestor(matching.map(\.folder))
        }
        return out
    }
}

/// Specs attached to the same folder with the same content, e.g. one spec saved twice as
/// `x.openapi.json` and `x-2.openapi.json` (builds before 13 did that). The same source is
/// already one spec (`CollectionsConfig.Entry.source`); this catches two sources, one text.
public enum SpecDuplicates {
    /// Specs whose `(folder, content)` another one has → the id of the one that stays: the
    /// shortest id (`x.openapi.json` before `x-2.openapi.json`, whatever the listing order), then
    /// the first listed. `content` is the spec's text or its hash; nil (not loaded) is never a duplicate.
    public static func originals(_ specs: [(id: String, folder: String, content: String?)]) -> [String: String] {
        var groups: [String: [String]] = [:]
        var order: [String] = []
        for s in specs {
            guard let content = s.content else { continue }
            let key = s.folder + "\u{0}" + content
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(s.id)
        }
        var out: [String: String] = [:]
        for key in order {
            guard let ids = groups[key], ids.count > 1, let original = ids.min(by: { $0.count < $1.count }) else { continue }
            for id in ids where id != original { out[id] = original }
        }
        return out
    }
}

// MARK: - Path groups

/// Where an operation's request lives in a collection: every static segment of its path is a
/// level, `{parameters}` are none. The last static segment is the request file (the group of
/// the path: GET, POST, PUT, DELETE of `/devices` and `/devices/{id}` are named requests of
/// `devices.http`); the segments before it are folders. `/access-srv/device/{id}` →
/// `access-srv/device.http`, `/access-srv/device/register` → `access-srv/device/register.http`.
/// A path without a static segment (`/`, `/{id}`) has no group: it goes to the spec's own file.
public enum OperationGroup {
    /// The static segments of `path`, made safe for file names (`:` `\` → `-`).
    public static func segments(of path: String) -> [String] {
        let path = path.split(separator: "?").first.map(String.init) ?? path
        return path.split(separator: "/").map(String.init)
            .filter { !$0.isEmpty && !$0.contains("{") && $0 != "." && $0 != ".." }
            .map { $0.replacingOccurrences(of: ":", with: "-").replacingOccurrences(of: "\\", with: "-") }
    }

    /// The request file of `path` relative to the spec's folder (`access-srv/device.http`), nil
    /// without a static segment.
    public static func file(of path: String) -> String? {
        let s = segments(of: path)
        return s.isEmpty ? nil : s.joined(separator: "/") + ".http"
    }

    /// The tree key of an operation's group: its request file without `.http` is not enough
    /// (`device.http` and the folder `device/` can both exist), so the file keeps its extension.
    public static func key(of path: String) -> String { file(of: path) ?? "" }
}

// MARK: - The tree

/// A row of the one sidebar tree.
public enum RequestTreeItem: Hashable, Sendable {
    case folder(String)
    /// A spec attached to the opened folder (folders show theirs in their own row).
    case spec(String)
    case file(String)
    case request(file: String, index: Int)
    /// Unused operations of a spec under one path group: a folder (`access-srv`) or a request
    /// file (`access-srv/device.http`) of `OperationGroup`, relative to the spec's folder.
    case tag(specID: String, tag: String)
    /// An unused operation (greyed).
    case operation(specID: String, operationID: String)

    public var rowID: SidebarRowID {
        switch self {
        case .folder(let f): .folder(f)
        case .spec(let id): .collection(id)
        case .file(let f): .file(f)
        case .request(let f, let i): .request(f, index: i)
        case .tag(let s, let t): .tag(s, t)
        case .operation(let s, let o): .operation(s, o)
        }
    }
}

public struct RequestTreeOptions: Hashable, Sendable {
    /// Unused operations of the specs, greyed, grouped by path (`OperationGroup`; default: hidden,
    /// counted; a spec that no request uses yet shows them anyway).
    public var showUnused = false
    /// Only requests with drift (removed operation, undocumented), and their files and folders.
    public var onlyDrift = false
    /// Sidebar filter text (name, URL, method).
    public var filter = ""

    public init(showUnused: Bool = false, onlyDrift: Bool = false, filter: String = "") {
        self.showUnused = showUnused
        self.onlyDrift = onlyDrift
        self.filter = filter
    }
}

public enum RequestTree {
    public struct File: Sendable {
        public var path: String
        public var name: String
        public var requests: [TreeRequest]

        public init(path: String, name: String? = nil, requests: [TreeRequest]) {
            self.path = path
            self.name = name ?? (path.split(separator: "/").last.map(String.init) ?? path)
            self.requests = requests
        }
    }

    /// Folders (sorted), then files (sorted), then the unused operations of the folder's specs by
    /// tag. The opened folder's own specs come first as `.spec` rows. Folders without requests
    /// and without a spec are left out; with a filter or "only drift", so are rows that do not match.
    public static func build(files: [File], linker: SpecLinker, links: [TreeRequestKey: SpecLink],
                             options: RequestTreeOptions = RequestTreeOptions()) -> [OutlineNode<RequestTreeItem>] {
        let filter = options.filter.trimmingCharacters(in: .whitespaces)
        func keep(_ r: TreeRequest, in file: File) -> Bool {
            if options.onlyDrift, links[r.key]?.isDrift != true { return false }
            guard !filter.isEmpty else { return true }
            return r.name.localizedCaseInsensitiveContains(filter) || r.url.localizedCaseInsensitiveContains(filter)
                || r.method.localizedCaseInsensitiveContains(filter) || file.name.localizedCaseInsensitiveContains(filter)
        }
        let narrowed = options.onlyDrift || !filter.isEmpty
        var folderSet = Set<String>()
        for f in files { folderSet.formUnion(TreeFolder.chain(TreeFolder.of(file: f.path))) }
        for s in linker.specs { folderSet.formUnion(TreeFolder.chain(s.folder)) }

        func fileNodes(in folder: String) -> [OutlineNode<RequestTreeItem>] {
            files.filter { TreeFolder.of(file: $0.path) == folder }
                .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                .compactMap { f in
                    let requests = f.requests.filter { keep($0, in: f) }
                    if narrowed, requests.isEmpty { return nil }
                    return OutlineNode(id: RequestTreeItem.file(f.path).rowID, payload: .file(f.path),
                                       children: requests.map { OutlineNode(id: RequestTreeItem.request(file: f.path, index: $0.index).rowID,
                                                                            payload: .request(file: f.path, index: $0.index)) },
                                       isExpandable: !f.requests.isEmpty)
                }
        }

        // A spec no request uses yet shows its operations anyway (by tag, the tags collapsed):
        // otherwise a newly attached spec is only a badge and a count.
        func unusedNodes(in folder: String) -> [OutlineNode<RequestTreeItem>] {
            unusedNodes(of: linker.specs.filter { $0.folder == folder })
        }
        func unusedNodes(of specs: [FolderSpec]) -> [OutlineNode<RequestTreeItem>] {
            guard !narrowed else { return [] }
            return specs.flatMap { spec -> [OutlineNode<RequestTreeItem>] in
                let unused = Set(linker.unusedOperations(of: spec.id, links: links).map(\.id))
                guard !unused.isEmpty, let ops = spec.operations, options.showUnused || unused.count == ops.count else { return [] }
                return pathNodes(spec: spec.id, operations: ops.filter { unused.contains($0.id) })
            }
        }

        // Operations by path: folders, then request files, then operations without a group.
        func pathNodes(spec: String, operations: [OpenAPIOperation], under prefix: [String] = []) -> [OutlineNode<RequestTreeItem>] {
            func node(_ group: String, _ ops: [OpenAPIOperation]) -> OutlineNode<RequestTreeItem> {
                OutlineNode(id: RequestTreeItem.tag(specID: spec, tag: group).rowID, payload: .tag(specID: spec, tag: group),
                            children: ops.map {
                                OutlineNode(id: RequestTreeItem.operation(specID: spec, operationID: $0.id).rowID,
                                            payload: .operation(specID: spec, operationID: $0.id))
                            })
            }
            var files: [String: [OpenAPIOperation]] = [:], folders: [String: [OpenAPIOperation]] = [:], loose: [OpenAPIOperation] = []
            for op in operations {
                let s = OperationGroup.segments(of: op.path)
                guard s.count > prefix.count else { loose.append(op); continue }
                let next = s[prefix.count]
                if s.count == prefix.count + 1 { files[next, default: []].append(op) } else { folders[next, default: []].append(op) }
            }
            let sorted = { (keys: Dictionary<String, [OpenAPIOperation]>.Keys) in keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
            let folderNodes = sorted(folders.keys).map { name -> OutlineNode<RequestTreeItem> in
                let path = prefix + [name]
                let group = path.joined(separator: "/")
                return OutlineNode(id: RequestTreeItem.tag(specID: spec, tag: group).rowID, payload: .tag(specID: spec, tag: group),
                                   children: pathNodes(spec: spec, operations: folders[name]!, under: path), isExpandable: true)
            }
            let fileNodes = sorted(files.keys).map { node((prefix + [$0]).joined(separator: "/") + ".http", files[$0]!) }
            let looseNodes = prefix.isEmpty ? loose.map {
                OutlineNode(id: RequestTreeItem.operation(specID: spec, operationID: $0.id).rowID, payload: RequestTreeItem.operation(specID: spec, operationID: $0.id))
            } : []
            return compacted(folderNodes) + fileNodes + looseNodes
        }

        func children(of folder: String) -> [OutlineNode<RequestTreeItem>] {
            let subfolders = folderSet.filter { !$0.isEmpty && TreeFolder.parent(of: $0) == folder }
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                .compactMap { sub -> OutlineNode<RequestTreeItem>? in
                    let kids = children(of: sub)
                    let hasSpec = linker.specs.contains { $0.folder == sub }
                    if kids.isEmpty, narrowed || !hasSpec { return nil }
                    return OutlineNode(id: RequestTreeItem.folder(sub).rowID, payload: .folder(sub), children: kids, isExpandable: true)
                }
            let compactSubfolders = compacted(subfolders) { sub in !linker.specs.contains { $0.folder == sub } }
            // The opened folder's specs hold their own unused operations (below).
            return compactSubfolders + fileNodes(in: folder) + (folder.isEmpty ? [] : unusedNodes(in: folder))
        }

        // A spec of the opened folder has no folder row to collapse: its row is the node, its
        // unused operations (by tag) its children, so the whole API folds away in one click.
        let rootSpecs: [OutlineNode<RequestTreeItem>] = narrowed ? [] : linker.specs.filter { $0.folder.isEmpty }.map {
            OutlineNode(id: RequestTreeItem.spec($0.id).rowID, payload: .spec($0.id), children: unusedNodes(of: [$0]))
        }
        return rootSpecs + children(of: "")
    }

    /// Compact folders (VS Code): a folder without requests of its own and with exactly one
    /// subfolder is shown merged with it, `a/b/c`, so one click opens the level that has requests.
    /// A folder with requests, a spec, or two subfolders ends the chain. A path group of an
    /// OpenAPI spec merges the same way, and also into its only request file (`graph` holding only
    /// `graph/device-categories.http` is one `graph/device-categories` row): the merged row is the
    /// deepest node, with its id, expansion and actions. Folders on disk never merge into a file
    /// (as in VS Code: the folder row keeps its menu and counts). Only the display: the folders on
    /// disk stay as they are.
    static func compacted(_ nodes: [OutlineNode<RequestTreeItem>],
                          canMerge: (String) -> Bool = { _ in true }) -> [OutlineNode<RequestTreeItem>] {
        nodes.map { node in
            var node = node
            while node.children.count == 1, let child = node.children.first, mergeable(node, child, canMerge) {
                node = child
            }
            return node
        }
    }

    private static func mergeable(_ parent: OutlineNode<RequestTreeItem>, _ child: OutlineNode<RequestTreeItem>,
                                  _ canMerge: (String) -> Bool) -> Bool {
        switch (parent.payload, child.payload) {
        case (.folder(let p), .folder): canMerge(p)
        case (.tag(_, let p), .tag): !p.hasSuffix(".http")
        default: false
        }
    }

    /// Row titles of folders and path groups: the path below the parent row, `a/b/c` for a
    /// compacted chain (`.http` dropped from request-file groups).
    public static func titles(_ nodes: [OutlineNode<RequestTreeItem>]) -> [SidebarRowID: String] {
        var out: [SidebarRowID: String] = [:]
        func walk(_ nodes: [OutlineNode<RequestTreeItem>], folderBase: String, groupBase: String) {
            for n in nodes {
                switch n.payload {
                case .folder(let f):
                    out[n.id] = title(f, below: folderBase)
                    walk(n.children, folderBase: f, groupBase: "")
                case .tag(_, let g):
                    let path = g.hasSuffix(".http") ? String(g.dropLast(5)) : g
                    out[n.id] = title(path, below: groupBase)
                    walk(n.children, folderBase: folderBase, groupBase: path)
                default:
                    walk(n.children, folderBase: folderBase, groupBase: groupBase)
                }
            }
        }
        walk(nodes, folderBase: "", groupBase: "")
        return out
    }

    static func title(_ path: String, below base: String) -> String {
        let rest = !base.isEmpty && path.hasPrefix(base + "/") ? String(path.dropFirst(base.count + 1)) : path
        return rest.split(separator: "/").joined(separator: "/")
    }

    /// Visible rows; with a filter or "only drift" everything is expanded.
    public static func rows(_ nodes: [OutlineNode<RequestTreeItem>], options: RequestTreeOptions,
                            isExpanded: (RequestTreeItem) -> Bool) -> [OutlineRow<RequestTreeItem>] {
        let all = options.onlyDrift || !options.filter.trimmingCharacters(in: .whitespaces).isEmpty
        var map: [SidebarRowID: RequestTreeItem] = [:]
        func index(_ ns: [OutlineNode<RequestTreeItem>]) { for n in ns { map[n.id] = n.payload; index(n.children) } }
        index(nodes)
        return Outline.flatten(nodes) { id in all || map[id].map(isExpanded) == true }
    }

    /// Counts for a folder row: its requests (subtree) and the unused operations of its own specs.
    public static func counts(folder: String, files: [File], linker: SpecLinker,
                              links: [TreeRequestKey: SpecLink]) -> (requests: Int, unused: Int, drift: Int) {
        let inside = files.filter { TreeFolder.isInside(TreeFolder.of(file: $0.path), folder) }.flatMap(\.requests)
        let unused = linker.specs.filter { $0.folder == folder }.reduce(0) { $0 + linker.unusedOperations(of: $1.id, links: links).count }
        return (inside.count, unused, inside.filter { links[$0.key]?.isDrift == true }.count)
    }
}
