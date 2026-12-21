import Foundation
import Testing
@testable import TeapotCore

/// M14 "One tree": requests link to the operations of their folder's spec by method and path,
/// drift both ways, unused operations, attaching (migrating) specs to folders.
@Suite("One tree: linking, drift, migration")
struct SpecTreeTests {
    static func op(_ method: String, _ path: String, tag: String = "kettles") -> OpenAPIOperation {
        OpenAPIOperation(method: method, path: path, operationId: nil, summary: nil, tags: [tag])
    }

    static let fleetOps = [op("GET", "/kettles"), op("GET", "/kettles/{id}"), op("POST", "/kettles/{id}/boil"), op("PUT", "/firmware", tag: "firmware")]

    static func r(_ file: String, _ index: Int, _ method: String, _ url: String) -> TreeRequest {
        TreeRequest(file: file, index: index, method: method, url: url, name: "\(method) \(url)")
    }

    // MARK: Folders

    @Test func folderPaths() {
        #expect(TreeFolder.of(file: "api/v2/teas.http") == "api/v2")
        #expect(TreeFolder.of(file: "teas.http") == "")
        #expect(TreeFolder.chain("api/v2") == ["api/v2", "api", ""])
        #expect(TreeFolder.isInside("api/v2", "api"))
        #expect(!TreeFolder.isInside("apis", "api"))
        #expect(TreeFolder.isInside("anything", ""))
        #expect(TreeFolder.commonAncestor(["api/v2", "api/v1"]) == "api")
        #expect(TreeFolder.commonAncestor(["api/v2", "shop"]) == "")
        #expect(TreeFolder.commonAncestor(["Kettle Fleet"]) == "Kettle Fleet")
        #expect(TreeFolder.name("api/v2") == "v2")
    }

    // MARK: Linking

    @Test func methodAndPathTemplateLinkARequest() {
        let linker = SpecLinker(specs: [FolderSpec(id: "fleet.openapi.json", folder: "Kettle Fleet", operations: Self.fleetOps,
                                                   servers: ["https://{env}.fleet.example/api"])])
        let get = Self.r("Kettle Fleet/fleet.http", 0, "GET", "{{baseUrl}}/kettles/42")
        let boil = Self.r("Kettle Fleet/fleet.http", 1, "POST", "https://fleet.example/api/kettles/7/boil?now=1")
        let links = linker.links(for: [get, boil])
        #expect(links[get.key] == .linked(specID: "fleet.openapi.json", operationID: "GET /kettles/{id}"))
        #expect(links[boil.key] == .linked(specID: "fleet.openapi.json", operationID: "POST /kettles/{id}/boil"))
    }

    @Test func onlyTheServersBasePathMayComeBeforeTheTemplate() {
        let linker = SpecLinker(specs: [FolderSpec(id: "s", folder: "", operations: [Self.op("GET", "/orders/{id}")], servers: ["https://shop.example/{basePath}"])])
        let base = Self.r("a.http", 0, "GET", "{{baseUrl}}/orders/7")
        let version = Self.r("a.http", 1, "GET", "https://shop.example/v1/orders/7")
        let otherAPI = Self.r("a.http", 2, "GET", "{{baseUrl}}/shop/api/orders/7")
        let links = linker.links(for: [base, version, otherAPI])
        #expect(links[base.key] == .linked(specID: "s", operationID: "GET /orders/{id}"))
        #expect(links[version.key] == .linked(specID: "s", operationID: "GET /orders/{id}"))
        #expect(links[otherAPI.key] == .undocumented(specID: "s"))  // same {{baseUrl}}, no such path
        #expect(SpecLinker.basePaths(["https://x.example/api/v1", "/v2", "https://x.example"]) == [["api", "v1"], ["v2"], []])
    }

    @Test func aSpecAppliesToSubfoldersButNotToSiblings() {
        let linker = SpecLinker(specs: [FolderSpec(id: "s", folder: "fleet", operations: Self.fleetOps)])
        let inside = Self.r("fleet/v2/a.http", 0, "GET", "{{baseUrl}}/kettles")
        let sibling = Self.r("shop/a.http", 0, "GET", "{{baseUrl}}/kettles")
        let links = linker.links(for: [inside, sibling])
        #expect(links[inside.key] == .linked(specID: "s", operationID: "GET /kettles"))
        #expect(links[sibling.key] == SpecLink.none)
    }

    @Test func theNearestFolderSpecWinsATie() {
        let linker = SpecLinker(specs: [FolderSpec(id: "root", folder: "", operations: [Self.op("GET", "/kettles")]),
                                        FolderSpec(id: "near", folder: "fleet", operations: [Self.op("GET", "/kettles")])])
        let req = Self.r("fleet/a.http", 0, "GET", "{{baseUrl}}/kettles")
        #expect(linker.links(for: [req])[req.key] == .linked(specID: "near", operationID: "GET /kettles"))
    }

    @Test func undocumentedOnlyForTheSameAPIBase() {
        let linker = SpecLinker(specs: [FolderSpec(id: "s", folder: "", operations: Self.fleetOps, servers: ["https://fleet.example/api"])])
        let linked = Self.r("a.http", 0, "GET", "{{fleetUrl}}/kettles")
        let sameBase = Self.r("a.http", 1, "DELETE", "{{fleetUrl}}/kettles/1")
        let server = Self.r("a.http", 2, "GET", "https://fleet.example/api/descalers")
        let otherAPI = Self.r("b.http", 0, "GET", "https://httpbin.example/get")
        let graphQL = Self.r("b.http", 1, "GRAPHQL", "{{fleetUrl}}/graphql")
        let links = linker.links(for: [linked, sameBase, server, otherAPI, graphQL])
        #expect(links[sameBase.key] == .undocumented(specID: "s"))
        #expect(links[server.key] == .undocumented(specID: "s"))
        #expect(links[otherAPI.key] == SpecLink.none)
        #expect(links[graphQL.key] == SpecLink.none)
        #expect(links[sameBase.key]?.isDrift == true)
    }

    @Test func aBaseSharedWithOtherAPIsFlagsNothing() {
        let linker = SpecLinker(specs: [FolderSpec(id: "s", folder: "", operations: Self.fleetOps)])
        let one = Self.r("a.http", 0, "GET", "{{baseUrl}}/kettles")
        let others = (1...3).map { Self.r("a.http", $0, "GET", "{{baseUrl}}/anything/\($0)") }
        let links = linker.links(for: [one] + others)
        #expect(links[one.key] == .linked(specID: "s", operationID: "GET /kettles"))
        #expect(others.allSatisfy { links[$0.key] == SpecLink.none })
        // Half of them send the spec's operations: the rest are undocumented.
        let half = linker.links(for: [one, others[0]])
        #expect(half[others[0].key] == .undocumented(specID: "s"))
    }

    @Test func aRemovedOperationIsAWarningNotUndocumented() {
        let linker = SpecLinker(specs: [FolderSpec(id: "s", folder: "", operations: [Self.op("GET", "/kettles")],
                                                   removed: ["POST /kettles/{id}/boil"])])
        let boil = Self.r("a.http", 0, "POST", "{{baseUrl}}/kettles/3/boil")
        #expect(linker.links(for: [boil])[boil.key] == .removed(specID: "s", operation: "POST /kettles/{id}/boil"))
    }

    @Test func aSpecThatIsLoadingFlagsNothing() {
        let linker = SpecLinker(specs: [FolderSpec(id: "s", folder: "", operations: nil, removed: ["GET /kettles"], servers: ["https://fleet.example"])])
        let req = Self.r("a.http", 0, "GET", "https://fleet.example/kettles")
        #expect(linker.links(for: [req])[req.key] == SpecLink.none)
    }

    @Test func unusedOperationsAreThoseNoRequestLinksTo() {
        let linker = SpecLinker(specs: [FolderSpec(id: "s", folder: "", operations: Self.fleetOps)])
        let links = linker.links(for: [Self.r("a.http", 0, "GET", "{{u}}/kettles"), Self.r("a.http", 1, "GET", "{{u}}/kettles/1")])
        #expect(linker.unusedOperations(of: "s", links: links).map(\.id) == ["POST /kettles/{id}/boil", "PUT /firmware"])
    }

    @Test func baseOfAURL() {
        #expect(SpecLinker.base(of: "{{ baseUrl }}/teas") == "{{baseUrl}}")
        #expect(SpecLinker.base(of: "HTTPS://Fleet.example:8443/api?x") == "https://fleet.example:8443")
        #expect(SpecLinker.base(of: "/relative") == nil)
    }

    // MARK: Removed operations across launches

    @Test func snapshotsRememberRemovedOperationsUntilTheyComeBack() throws {
        var s = SpecSnapshot()
        s.update(current: ["GET /a", "POST /b"])
        #expect(s.removed.isEmpty)
        s.update(current: ["GET /a"])
        #expect(s.removed == ["POST /b"])
        s.update(current: ["GET /a"])
        #expect(s.removed == ["POST /b"])  // still flagged on the next load
        s.update(current: ["GET /a", "POST /b"])
        #expect(s.removed.isEmpty)
        s.update(current: [])
        s.forget("GET /a")
        #expect(s.removed == ["POST /b"])
    }

    @Test func snapshotStorePersists() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("spec-snap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("s.json")
        var store = SpecSnapshotStore(fileURL: url)
        store.record(specID: "s", operations: Self.fleetOps)
        let removed = store.record(specID: "s", operations: Array(Self.fleetOps.prefix(2)))
        #expect(removed == ["POST /kettles/{id}/boil", "PUT /firmware"])
        let reopened = SpecSnapshotStore(fileURL: url)
        #expect(reopened.removed(specID: "s") == removed)
    }

    // MARK: Migration (collections → folder specs)

    @Test func migrationAttachesToTheMatchingFolderOrTheRoot() {
        let requests = [Self.r("Kettle Fleet/fleet.http", 0, "GET", "{{fleetUrl}}/kettles"),
                        Self.r("Kettle Fleet/old/boil.http", 0, "POST", "{{fleetUrl}}/kettles/1/boil"),
                        Self.r("mock.http", 0, "GET", "{{mockHost}}/teas")]
        let folders: Set<String> = ["", "Kettle Fleet", "Kettle Fleet/old", "shop"]
        let tea = [Self.op("GET", "/teas", tag: "teas")]
        let result = SpecAttachment.resolve([
            // Added by URL: the folder whose requests use it.
            .init(id: "https://fleet.example/openapi.json", fileFolder: nil, configured: nil, operations: Self.fleetOps),
            // A spec file at the root used only by the root: the root.
            .init(id: "teashop.openapi.yaml", fileFolder: "", configured: nil, operations: tea),
            // Unused: its own folder.
            .init(id: "shop/shop.openapi.yaml", fileFolder: "shop", configured: nil, operations: [Self.op("GET", "/carts")]),
            // Copied into .teapot/specs and unused: the root.
            .init(id: ".teapot/specs/x.yaml", fileFolder: nil, configured: nil, operations: [Self.op("GET", "/x")]),
            // Chosen by the user: kept; a folder that is gone: worked out again.
            .init(id: "chosen", fileFolder: "", configured: "shop", operations: tea),
            .init(id: "gone", fileFolder: "", configured: "deleted", operations: tea),
            // Still loading: its file's folder.
            .init(id: "loading", fileFolder: "shop", configured: nil, operations: nil),
        ], requests: requests, folders: folders)
        #expect(result["https://fleet.example/openapi.json"] == "Kettle Fleet")
        #expect(result["teashop.openapi.yaml"] == "")
        #expect(result["shop/shop.openapi.yaml"] == "shop")
        #expect(result[".teapot/specs/x.yaml"] == "")
        #expect(result["chosen"] == "shop")
        #expect(result["gone"] == "")
        #expect(result["loading"] == "shop")
    }

    @Test func aSpecFileOnlyAttachesWithinItsOwnFolder() {
        let requests = [Self.r("other/a.http", 0, "GET", "{{u}}/kettles")]
        let result = SpecAttachment.resolve([.init(id: "fleet/fleet.openapi.json", fileFolder: "fleet", configured: nil, operations: Self.fleetOps)],
                                            requests: requests, folders: ["", "fleet", "other"])
        #expect(result["fleet/fleet.openapi.json"] == "fleet")
    }

    @Test func fileFolderOfASpecPath() {
        #expect(SpecAttachment.fileFolder(of: "specs/a.openapi.yaml") == "specs")
        #expect(SpecAttachment.fileFolder(of: "a.openapi.yaml") == "")
        #expect(SpecAttachment.fileFolder(of: ".teapot/specs/a.yaml") == nil)
        #expect(SpecAttachment.fileFolder(of: "https://x.example/openapi.json") == nil)
        #expect(SpecAttachment.fileFolder(of: nil) == nil)
    }

    @Test func folderSettingRoundTripsInCollectionsJSON() throws {
        var config = CollectionsConfig()
        config.settings["kettle.openapi.json"] = .init(folder: "Kettle Fleet")
        let decoded = try JSONDecoder().decode(CollectionsConfig.self, from: config.encoded())
        #expect(decoded.settings["kettle.openapi.json"]?.folder == "Kettle Fleet")
        // 1.x files without the key still decode.
        let old = try JSONDecoder().decode(CollectionsConfig.self, from: Data(#"{"settings":{"a.yaml":{"server":0}}}"#.utf8))
        #expect(old.settings["a.yaml"]?.folder == nil)
    }

    // MARK: Adding a spec once

    @Test func attachingTheSameSourceTwiceKeepsOneSpec() throws {
        var config = CollectionsConfig()
        #expect(config.add(.init(url: "https://catalog.example/specs/cidaas.json"), attachTo: "") == "https://catalog.example/specs/cidaas.json")
        // The same URL written differently, attached again: the first entry, now in the new folder.
        #expect(config.add(.init(url: "HTTPS://Catalog.example:443/specs/cidaas.json#top"), attachTo: "Auth") == "https://catalog.example/specs/cidaas.json")
        config.add(.init(path: "specs/cidaas.openapi.json"))
        config.add(.init(path: "./specs//cidaas.openapi.json"), attachTo: "")
        #expect(config.collections.map(\.key) == ["https://catalog.example/specs/cidaas.json", "specs/cidaas.openapi.json"])
        #expect(config.settings["https://catalog.example/specs/cidaas.json"]?.folder == "Auth")
        #expect(config.settings["specs/cidaas.openapi.json"]?.folder == "")
        // A spec file the user hid is shown again, not listed twice.
        var hidden = CollectionsConfig(collections: [.init(path: "kettle.openapi.json", hidden: true)])
        hidden.add(.init(path: "kettle.openapi.json"))
        #expect(hidden.collections == [.init(path: "kettle.openapi.json")])
        // Other sources stay apart.
        config.add(.init(url: "https://catalog.example/specs/cidaas.json?v=2"))
        config.add(.init(url: "http://catalog.example/specs/cidaas.json"))
        #expect(config.collections.count == 4)
    }

    @Test func aCollectionsFileListingASpecTwiceLoadsItOnce() throws {
        let json = #"""
        {"collections":[{"url":"https://x.example/openapi.json"},{"url":"https://x.example/openapi.json/"},
                        {"path":"a.openapi.yaml","hidden":true},{"path":"./a.openapi.yaml"}],
         "settings":{"https://x.example/openapi.json/":{"folder":"api"}}}
        """#
        let config = try JSONDecoder().decode(CollectionsConfig.self, from: Data(json.utf8))
        #expect(config.collections == [.init(url: "https://x.example/openapi.json"), .init(path: "a.openapi.yaml")])
        #expect(config.settings["https://x.example/openapi.json"]?.folder == "api")
        let again = try JSONDecoder().decode(CollectionsConfig.self, from: config.encoded())
        #expect(again.collections.count == 2)
    }

    @Test func savingTheSameFoundSpecTwiceReusesItsFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("save-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let spec = DiscoveredSpec(url: URL(string: "https://x.example/openapi.json")!, title: "Kettle Fleet", version: "1", openAPIVersion: "3.1.0",
                                  operationCount: 1, convertedFromSwagger2: false, source: "catalog", contentHash: "h",
                                  text: #"{"openapi":"3.1.0"}"#, isYAML: false)
        let first = spec.saveTarget(in: folder)
        #expect(first.url.lastPathComponent == "kettle-fleet.openapi.json" && !first.exists)
        try spec.text.write(to: first.url, atomically: true, encoding: .utf8)
        #expect(spec.saveTarget(in: folder) == (first.url, true))
        // A different file of that name is kept: the spec goes next to it.
        var other = spec
        other.text = #"{"openapi":"3.0.3"}"#
        #expect(other.saveTarget(in: folder).url.lastPathComponent == "kettle-fleet-2.openapi.json")
    }

    @Test func serverSuggestionsForABaseURLVariable() {
        let servers = [
            OpenAPIServer(url: "https://{tenant}.cidaas.example/", variables: [.init(name: "tenant", defaultValue: "demo", enumValues: ["demo", "acme"])]),
            OpenAPIServer(url: "/v1"),
            OpenAPIServer(url: "https://demo.cidaas.example"),
            OpenAPIServer(url: "http://localhost:{port}", variables: [.init(name: "port", defaultValue: "8080", enumValues: [])]),
        ]
        #expect(OpenAPIServer.suggestions(servers) == ["https://demo.cidaas.example", "https://acme.cidaas.example", "http://localhost:8080"])
        #expect(OpenAPIServer.suggestions([]).isEmpty)
    }

    @Test func aSpecNoRequestUsesShowsItsOperationsByPath() {
        let linker = SpecLinker(specs: [FolderSpec(id: "new", folder: "auth", operations: Self.fleetOps)])
        let nodes = RequestTree.build(files: Self.files, linker: linker, links: linker.links(for: Self.files.flatMap(\.requests)))
        let auth = try? #require(nodes.first { $0.payload == .folder("auth") })
        // A folder per static path segment, a request file per path group (`/kettles`, `/kettles/{id}`);
        // the folder `kettles` holds only `kettles/boil.http`: one `kettles/boil` row.
        #expect(auth?.children.map(\.payload) == [.tag(specID: "new", tag: "kettles/boil.http"), .tag(specID: "new", tag: "firmware.http"),
                                                  .tag(specID: "new", tag: "kettles.http")])
        #expect(auth.map { RequestTree.titles([$0])[$0.children[0].id] } == "kettles/boil")
        #expect(auth?.children[2].children.count == 2)
        // Collapsed to the groups until one is opened.
        let rows = RequestTree.rows(nodes, options: .init()) { $0 == .folder("auth") }
        #expect(!rows.contains { if case .operation = $0.payload { true } else { false } })
        // Once a request uses one operation, the others are counted, not listed (Show Unused Operations lists them).
        let used = [RequestTree.File(path: "auth/a.http", requests: [Self.r("auth/a.http", 0, "GET", "{{u}}/kettles")])]
        let usedNodes = RequestTree.build(files: used, linker: linker, links: linker.links(for: used.flatMap(\.requests)))
        #expect(usedNodes.first?.children.map(\.payload) == [.file("auth/a.http")])
    }

    // MARK: The tree

    static let files = [
        RequestTree.File(path: "Kettle Fleet/fleet.http", requests: [r("Kettle Fleet/fleet.http", 0, "GET", "{{u}}/kettles"),
                                                                    r("Kettle Fleet/fleet.http", 1, "DELETE", "{{u}}/kettles/1")]),
        RequestTree.File(path: "mock.http", requests: [r("mock.http", 0, "GET", "https://httpbin.example/get")]),
        RequestTree.File(path: "a/b/deep.http", requests: [r("a/b/deep.http", 0, "GET", "https://x.example")]),
    ]

    @Test func oneTreeOfFoldersFilesRequestsAndUnusedOperations() {
        let linker = SpecLinker(specs: [FolderSpec(id: "fleet", folder: "Kettle Fleet", operations: Self.fleetOps),
                                        FolderSpec(id: "root", folder: "", operations: [Self.op("GET", "/teas", tag: "teas")])])
        let requests = Self.files.flatMap(\.requests)
        let links = linker.links(for: requests)
        let hidden = RequestTree.build(files: Self.files, linker: linker, links: links)
        // "root" is used by no request: its operations show anyway, by tag, under its own row (one
        // node to collapse the whole API).
        // `a` holds only `a/b`: one compacted row.
        #expect(hidden.map(\.payload) == [.spec("root"), .folder("a/b"), .folder("Kettle Fleet"), .file("mock.http")])
        #expect(hidden[0].isExpandable && hidden[0].children.map(\.payload) == [.tag(specID: "root", tag: "teas.http")])
        let collapsed = RequestTree.rows(hidden, options: .init()) { _ in false }
        #expect(!collapsed.contains { if case .tag = $0.payload { true } else { false } })
        let open = RequestTree.rows(hidden, options: .init()) { $0 == .spec("root") }
        #expect(open[1].payload == .tag(specID: "root", tag: "teas.http") && open[1].depth == 1)
        #expect(hidden[2].children.map(\.payload) == [.file("Kettle Fleet/fleet.http")])
        #expect(hidden[1].children.map(\.payload) == [.file("a/b/deep.http")])
        #expect(RequestTree.titles(hidden)[hidden[1].id] == "a/b")

        let shown = RequestTree.build(files: Self.files, linker: linker, links: links, options: .init(showUnused: true))
        let fleet = shown[2].children
        #expect(fleet.map(\.payload) == [.file("Kettle Fleet/fleet.http"), .tag(specID: "fleet", tag: "kettles/boil.http"),
                                         .tag(specID: "fleet", tag: "firmware.http"), .tag(specID: "fleet", tag: "kettles.http")])
        #expect(fleet[1].children.map(\.payload) == [.operation(specID: "fleet", operationID: "POST /kettles/{id}/boil")])
        #expect(fleet[3].children.map(\.payload) == [.operation(specID: "fleet", operationID: "GET /kettles/{id}")])
        #expect(shown[0].children.map(\.payload) == [.tag(specID: "root", tag: "teas.http")])
        let ids = Outline.allIDs(shown)
        #expect(Set(ids).count == ids.count)

        let counts = RequestTree.counts(folder: "Kettle Fleet", files: Self.files, linker: linker, links: links)
        #expect(counts.requests == 2 && counts.unused == 3 && counts.drift == 1)
    }

    @Test func onlyDriftKeepsDriftingRequestsAndTheirParents() {
        let linker = SpecLinker(specs: [FolderSpec(id: "fleet", folder: "Kettle Fleet", operations: Self.fleetOps)])
        let links = linker.links(for: Self.files.flatMap(\.requests))
        let options = RequestTreeOptions(showUnused: true, onlyDrift: true)
        let nodes = RequestTree.build(files: Self.files, linker: linker, links: links, options: options)
        #expect(nodes.map(\.payload) == [.folder("Kettle Fleet")])
        #expect(nodes[0].children[0].children.map(\.payload) == [.request(file: "Kettle Fleet/fleet.http", index: 1)])
        let rows = RequestTree.rows(nodes, options: options) { _ in false }
        #expect(rows.count == 3)  // everything expanded
    }

    @Test func filterNarrowsByNameURLOrMethod() {
        let linker = SpecLinker(specs: [])
        let options = RequestTreeOptions(filter: "httpbin")
        let nodes = RequestTree.build(files: Self.files, linker: linker, links: [:], options: options)
        #expect(nodes.map(\.payload) == [.file("mock.http")])
    }

    @Test func collapsedFoldersHideTheirRows() {
        let linker = SpecLinker(specs: [])
        let nodes = RequestTree.build(files: Self.files, linker: linker, links: [:])
        let rows = RequestTree.rows(nodes, options: .init()) { item in
            if case .folder("Kettle Fleet") = item { return true }
            return false
        }
        #expect(rows.map(\.payload) == [.folder("a/b"), .folder("Kettle Fleet"), .file("Kettle Fleet/fleet.http"), .file("mock.http")])
        #expect(rows[2].depth == 1)
    }

    @Test func theSamplesLinkWithoutChangingAFile() throws {
        let samples = SampleSpecs.samples
        let tea = try SampleSpecs.teaShop()
        let kettle = try OpenAPIParser().parse(fileAt: SampleSpecs.kettleURL)
        var files: [RequestTree.File] = []
        for name in ["mock.http", "shop.http", "Kettle Fleet/fleet.http"] {
            let parsed = HTTPFileParser().parse(try String(contentsOf: samples.appendingPathComponent(name), encoding: .utf8))
            files.append(.init(path: name, requests: parsed.requests.map { TreeRequest(file: name, index: $0.index, method: $0.method, url: $0.url, name: $0.displayName) }))
        }
        let requests = files.flatMap(\.requests)
        let attached = SpecAttachment.resolve([.init(id: "kettle.openapi.json", fileFolder: "", configured: nil, operations: kettle.operations),
                                               .init(id: "teashop.openapi.yaml", fileFolder: "", configured: nil, operations: tea.operations)],
                                              requests: requests, folders: ["", "Kettle Fleet"])
        #expect(attached["kettle.openapi.json"] == "Kettle Fleet")
        #expect(attached["teashop.openapi.yaml"] == "")
        let linker = SpecLinker(specs: [FolderSpec(id: "kettle.openapi.json", folder: "Kettle Fleet", operations: kettle.operations),
                                        FolderSpec(id: "teashop.openapi.yaml", folder: "", operations: tea.operations)])
        let links = linker.links(for: requests)
        let mock = files[0].requests
        #expect(links[mock[0].key] == .linked(specID: "teashop.openapi.yaml", operationID: "GET /teas"))
        // "Not documented anywhere": the mock answers 404.
        let kombucha = try #require(mock.first { $0.url.hasSuffix("/kombucha") })
        #expect(links[kombucha.key] == .undocumented(specID: "teashop.openapi.yaml"))
        #expect(links[files[2].requests[0].key] == .linked(specID: "kettle.openapi.json", operationID: "GET /kettles"))
    }

    /// A folder for an imported API, named after its title.
    @Test func newFolderNameIsSafeAndFree() {
        #expect(TreeFolder.newName(for: "Kettle Fleet API", existing: []) == "Kettle Fleet API")
        #expect(TreeFolder.newName(for: "Pet/Store: v2?", existing: []) == "Pet Store v2")
        #expect(TreeFolder.newName(for: "  ..hidden  API\n", existing: []) == "hidden API")
        #expect(TreeFolder.newName(for: "<|>", existing: []) == "API")
        #expect(TreeFolder.newName(for: String(repeating: "x", count: 100), existing: []).count == 60)
        #expect(TreeFolder.newName(for: "Kettle Fleet API", existing: ["kettle fleet api", "Kettle Fleet API 2", "mock.http"]) == "Kettle Fleet API 3")
    }

    /// One spec saved twice (`cidaas.openapi.json`, `cidaas-2.openapi.json`) in the same folder:
    /// the "-2" one is the duplicate. Another folder, other text or a spec not loaded yet is not.
    @Test func sameContentInTheSameFolderIsADuplicate() {
        let originals = SpecDuplicates.originals([
            ("cidaas-2.openapi.json", "", "h1"),  // listed first (it sorts first), still the copy
            ("cidaas.openapi.json", "", "h1"),
            ("cidaas-3.openapi.json", "", "h1"),
            ("api/cidaas.openapi.json", "api", "h1"),
            ("other.openapi.json", "", "h2"),
            ("loading.openapi.json", "", nil),
            ("loading-2.openapi.json", "", nil),
        ])
        #expect(originals == ["cidaas-2.openapi.json": "cidaas.openapi.json", "cidaas-3.openapi.json": "cidaas.openapi.json"])
    }
}

@Suite("One tree: spec check and completion")
struct SpecCheckTests {
    static func tea() throws -> OpenAPIDocument { try SampleSpecs.teaShop() }

    @Test func missingRequiredFieldHeaderAndQuery() throws {
        let doc = try Self.tea()
        let order = try #require(doc.operation(id: "POST /orders"))
        let issues = SpecCheck.request(method: "POST", url: "{{baseUrl}}/orders?debug=1", headers: [("Content-Type", "application/json")],
                                       body: #"{"customer": {"name": "Ada"}, "items": [], "payment": {"method": "card", "last4": "4242"}}"#,
                                       operation: order)
        let messages = issues.map(\.message)
        #expect(messages.contains("Missing required header `Idempotency-Key`"))
        #expect(messages.contains("Missing required field `customer.email`"))
        #expect(messages.contains("Query parameter `debug` is not in the spec"))
    }

    @Test func variablesInTheBodyCountAsValues() throws {
        let doc = try Self.tea()
        let create = try #require(doc.operation(id: "POST /teas"))
        let body = #"{"name": "{{name}}", "category": "green", "origin": "Japan", "pricePerGram": {{price}}}"#
        let issues = SpecCheck.request(method: "POST", url: "{{baseUrl}}/teas", headers: [("Content-Type", "application/json")], body: body, operation: create)
        #expect(!issues.contains { $0.field?.hasPrefix("body") == true }, "\(issues.map(\.message))")
        let missing = SpecCheck.request(method: "POST", url: "{{baseUrl}}/teas", headers: [], body: nil, operation: create)
        #expect(missing.map(\.message) == ["Missing required request body"])
    }

    @Test func undocumentedStatusAndSchemaOfTheResponse() throws {
        let doc = try Self.tea()
        let list = try #require(doc.operation(id: "GET /teas"))
        let teapot = SpecCheck.response(status: 418, contentType: "text/plain", body: "I'm a teapot", operation: list)
        #expect(teapot.first?.message.hasPrefix("Status 418 is not described in the spec") == true)
        let bad = SpecCheck.response(status: 200, contentType: "application/json", body: #"{"nextCursor": null}"#, operation: list)
        #expect(bad.map(\.message) == ["Missing required field `items`"])
        let good = SpecCheck.response(status: 200, contentType: "application/json", body: #"{"items": []}"#, operation: list)
        #expect(good.isEmpty)
    }

    @Test func queryNamesIncludingContinuations() {
        #expect(SpecCheck.queryNames("{{u}}/teas?limit=10&tags=a&tags=b&flag") == ["limit", "tags", "tags", "flag"])
        #expect(SpecCheck.queryNames("{{u}}/teas") == [])
    }

    @Test func quotingPlaceholdersKeepsStrings() {
        #expect(SpecCheck.quotingPlaceholders(#"{"a": {{n}}, "b": "{{s}}"}"#) == "{\"a\": \"\u{E000}{{n}}\", \"b\": \"{{s}}\"}")
    }

    // MARK: Completion

    static func complete(_ text: String) throws -> SpecCompletion.Result? {
        let ops = try tea().operations
        return SpecCompletion.complete(text: text, offset: (text as NSString).length, operations: ops)
    }

    @Test func completesPathsAfterTheBase() throws {
        let result = try #require(try Self.complete("### x\nGET {{baseUrl}}/te"))
        #expect(result.items.map(\.label).contains("/teas"))
        #expect(result.items.map(\.label).contains("/teas/{teaId}"))
        #expect(!result.items.map(\.label).contains("/orders"))
        let item = try #require(result.items.first { $0.label == "/teas/{teaId}" })
        #expect(item.insertText == "/teas/{{teaId}}")
        #expect(result.replaceRange == NSRange(location: 6 + 4 + 11, length: 3))
    }

    @Test func completesQueryParametersOfTheMatchedOperation() throws {
        let result = try #require(try Self.complete("GET {{baseUrl}}/teas?limit=5&ca"))
        #expect(result.items.map(\.label) == ["category"])
        #expect(result.items.first?.insertText == "category=")
    }

    @Test func completesHeadersAndContentType() throws {
        let headers = try #require(try Self.complete("POST {{baseUrl}}/orders\nIdem"))
        #expect(headers.items.map(\.label) == ["Idempotency-Key"])
        #expect(headers.items.first?.detail?.hasPrefix("required") == true)
        let all = try #require(try Self.complete("POST {{baseUrl}}/orders\nContent-Type: application/json\n"))
        #expect(all.items.map(\.label).contains("Idempotency-Key"))
        #expect(!all.items.map(\.label).contains("Content-Type"))
        let value = try #require(try Self.complete("POST {{baseUrl}}/orders\nContent-Type: app"))
        #expect(value.items.map(\.label) == ["application/json"])
    }

    @Test func completesBodyFieldsAtTheirNesting() throws {
        let top = try #require(try Self.complete("POST {{baseUrl}}/orders\nContent-Type: application/json\n\n{\n  \"customer\": {},\n  \""))
        let labels = top.items.map(\.label)
        #expect(labels.contains("items") && labels.contains("payment"))
        #expect(!labels.contains("customer"))
        #expect(!labels.contains("id"))  // readOnly
        let nested = try #require(try Self.complete("POST {{baseUrl}}/orders\n\n{\"customer\": {\"name\": \"Ada\", em"))
        #expect(nested.items.map(\.label) == ["email"])
        #expect(nested.items.first?.insertText == "\"email\": ")
        #expect(nested.replaceRange.length == 2)
        let inArray = try #require(try Self.complete("POST {{baseUrl}}/orders\n\n{\"items\": [{\"gr"))
        #expect(inArray.items.map(\.label) == ["grams"])
        // In a value: nothing.
        #expect(try Self.complete("POST {{baseUrl}}/orders\n\n{\"customer\": \"x") == nil)
    }

    @Test func noCompletionOutsideASpecRequest() throws {
        #expect(try Self.complete("GET https://httpbin.example/anything\nX-") == nil)
        #expect(try Self.complete("# a comment") == nil)
    }

    // MARK: Path groups and compact folders

    @Test func operationGroupsFollowStaticPathSegments() {
        #expect(OperationGroup.file(of: "/access-srv/device/{id}") == "access-srv/device.http")
        #expect(OperationGroup.file(of: "/access-srv/device") == "access-srv/device.http")
        #expect(OperationGroup.file(of: "/access-srv/device/register") == "access-srv/device/register.http")
        #expect(OperationGroup.file(of: "/users/{id}/orders/{orderId}") == "users/orders.http")
        #expect(OperationGroup.file(of: "/{tenant}") == nil)
        #expect(OperationGroup.file(of: "/") == nil)
        #expect(OperationGroup.file(of: "/a:b/c?x=1") == "a-b/c.http")
    }

    @Test func pathGroupsNestAndCompact() {
        let ops = [SpecTreeTests.op("POST", "/access-srv/device/v1/register"), SpecTreeTests.op("GET", "/access-srv/device/v1/register/{id}"),
                   SpecTreeTests.op("DELETE", "/access-srv/device/v1/{id}"),
                   SpecTreeTests.op("GET", "/consent-srv/v2/consents"), SpecTreeTests.op("POST", "/consent-srv/v2/consents"),
                   SpecTreeTests.op("GET", "/consent-srv/v2/purposes"), SpecTreeTests.op("GET", "/{tenant}")]
        let linker = SpecLinker(specs: [FolderSpec(id: "api", folder: "api", operations: ops)])
        let nodes = RequestTree.build(files: [], linker: linker, links: [:])
        let api = nodes[0]
        #expect(api.payload == .folder("api"))
        // `access-srv` holds nothing but `device`: one row. `device` holds the folder `v1` and the
        // request file `v1.http` (`/access-srv/device/v1/{id}`): the chain ends there.
        #expect(api.children.map(\.payload) == [.tag(specID: "api", tag: "access-srv/device"), .tag(specID: "api", tag: "consent-srv/v2"),
                                                .operation(specID: "api", operationID: "GET /{tenant}")])
        let titles = RequestTree.titles(nodes)
        #expect(titles[api.children[0].id] == "access-srv/device")
        #expect(titles[api.children[1].id] == "consent-srv/v2")
        let device = api.children[0].children
        // The folder `v1` holds only the request file `register.http`: one `v1/register` row, the file's.
        #expect(device.map(\.payload) == [.tag(specID: "api", tag: "access-srv/device/v1/register.http"),
                                           .tag(specID: "api", tag: "access-srv/device/v1.http")])
        #expect(titles[device[0].id] == "v1/register" && titles[device[1].id] == "v1")
        #expect(device[0].children.count == 2)
        // Two request files end the chain.
        let consent = api.children[1].children
        #expect(consent.map(\.payload) == [.tag(specID: "api", tag: "consent-srv/v2/consents.http"), .tag(specID: "api", tag: "consent-srv/v2/purposes.http")])
        #expect(titles[consent[0].id] == "consents")
        let ids = Outline.allIDs(nodes)
        #expect(Set(ids).count == ids.count)
    }

    @Test func pathGroupsMergeIntoTheirOnlyRequestFile() {
        // The cidaas case: `graph` holds only `graph/device-categories.http`.
        let ops = [SpecTreeTests.op("POST", "/access-control-srv/graph/device-categories"),
                   SpecTreeTests.op("GET", "/access-control-srv/device-categories"),
                   SpecTreeTests.op("GET", "/access-control-srv/device-categories/{id}"),
                   SpecTreeTests.op("GET", "/audit/a/b/c/events"), SpecTreeTests.op("DELETE", "/audit/a/b/c/events/{id}")]
        let linker = SpecLinker(specs: [FolderSpec(id: "cidaas", folder: "", operations: ops)])
        let nodes = RequestTree.build(files: [], linker: linker, links: [:])
        let titles = RequestTree.titles(nodes)
        let groups = nodes[0].children
        #expect(nodes[0].payload == .spec("cidaas"))
        #expect(groups.map(\.payload) == [.tag(specID: "cidaas", tag: "access-control-srv"),
                                           .tag(specID: "cidaas", tag: "audit/a/b/c/events.http")])
        // A whole chain of folders ending in one request file: one row, `audit/a/b/c/events`.
        #expect(titles[groups[1].id] == "audit/a/b/c/events")
        #expect(groups[1].children.map(\.payload) == [.operation(specID: "cidaas", operationID: "GET /audit/a/b/c/events"),
                                                      .operation(specID: "cidaas", operationID: "DELETE /audit/a/b/c/events/{id}")])
        let acs = groups[0].children
        #expect(acs.map(\.payload) == [.tag(specID: "cidaas", tag: "access-control-srv/graph/device-categories.http"),
                                        .tag(specID: "cidaas", tag: "access-control-srv/device-categories.http")])
        #expect(titles[acs[0].id] == "graph/device-categories" && titles[acs[1].id] == "device-categories")
        #expect(acs[0].children.map(\.payload) == [.operation(specID: "cidaas", operationID: "POST /access-control-srv/graph/device-categories")])
        // The merged row is the request file's node: the key the app expands and counts by.
        #expect(acs[0].id == RequestTreeItem.tag(specID: "cidaas", tag: OperationGroup.key(of: "/access-control-srv/graph/device-categories")).rowID)
        // Expanding it shows its operation right below it.
        let rows = RequestTree.rows(nodes, options: .init(showUnused: true)) { item in
            item == .spec("cidaas") || item == .tag(specID: "cidaas", tag: "access-control-srv")
                || item == .tag(specID: "cidaas", tag: "access-control-srv/graph/device-categories.http")
        }
        #expect(rows.map(\.payload).prefix(4) == [.spec("cidaas"), .tag(specID: "cidaas", tag: "access-control-srv"),
                                                    .tag(specID: "cidaas", tag: "access-control-srv/graph/device-categories.http"),
                                                    .operation(specID: "cidaas", operationID: "POST /access-control-srv/graph/device-categories")])
        #expect(rows[2].depth == 2 && rows[3].depth == 3)
    }

    @Test func folderOnDiskDoesNotMergeIntoItsOnlyFile() {
        let files = [RequestTree.File(path: "a/b/c/only.http", requests: [SpecTreeTests.r("a/b/c/only.http", 0, "GET", "https://x")])]
        let nodes = RequestTree.build(files: files, linker: SpecLinker(specs: []), links: [:])
        // `a`, `a/b`, `a/b/c`: one `a/b/c` folder row, the file stays its own row below it.
        #expect(nodes.map(\.payload) == [.folder("a/b/c")])
        #expect(RequestTree.titles(nodes)[nodes[0].id] == "a/b/c")
        #expect(nodes[0].children.map(\.payload) == [.file("a/b/c/only.http")])
    }

    @Test func foldersWithASpecOrRequestsEndACompactChain() {
        let files = [RequestTree.File(path: "x/y/z/a.http", requests: [SpecTreeTests.r("x/y/z/a.http", 0, "GET", "https://x")]),
                     RequestTree.File(path: "p/q.http", requests: [SpecTreeTests.r("p/q.http", 0, "GET", "https://x")]),
                     RequestTree.File(path: "p/r/s.http", requests: [SpecTreeTests.r("p/r/s.http", 0, "GET", "https://x")])]
        let linker = SpecLinker(specs: [FolderSpec(id: "s", folder: "x/y", operations: [])])
        let nodes = RequestTree.build(files: files, linker: linker, links: [:])
        // `x` holds only `x/y`, which has a spec: `x / y`, then `z` below it.
        #expect(nodes.map(\.payload) == [.folder("p"), .folder("x/y")])
        let titles = RequestTree.titles(nodes)
        #expect(titles[nodes[1].id] == "x/y")
        #expect(nodes[1].children.map(\.payload) == [.folder("x/y/z")])
        #expect(titles[nodes[1].children[0].id] == "z")
        // `p` has a request file: not merged.
        #expect(nodes[0].children.map(\.payload) == [.folder("p/r"), .file("p/q.http")])
    }
}
