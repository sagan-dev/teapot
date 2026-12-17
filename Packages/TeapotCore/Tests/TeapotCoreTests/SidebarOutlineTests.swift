import Foundation
import Testing
@testable import TeapotCore

/// The 1.0 (2) Mac sidebar mixed up parents and children (a file's last request drew the file's
/// chevron). Rows now come from one flat outline with namespaced ids.
@Suite("Sidebar outline")
struct SidebarOutlineTests {
    enum Row: Equatable { case file(String), request(String, Int), collection(String), tag(String), operation(String) }

    static func samplesTree() throws -> [OutlineNode<Row>] {
        let fm = FileManager.default
        let files = try fm.contentsOfDirectory(at: SampleSpecs.samples, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "http" }.sorted { $0.path < $1.path }
        var nodes: [OutlineNode<Row>] = []
        for spec in [SampleSpecs.kettleURL, SampleSpecs.teaShopURL] {
            let doc = try OpenAPIParser().parse(fileAt: spec)
            let cid = spec.lastPathComponent
            nodes.append(OutlineNode(id: .collection(cid), payload: .collection(cid), children: doc.operationsByTag.map { g in
                OutlineNode(id: .tag(cid, g.tag), payload: .tag(g.tag), children: g.operations.map {
                    OutlineNode(id: .operation(cid, $0.id), payload: .operation($0.id))
                })
            }))
        }
        for url in files {
            let parsed = HTTPFileParser().parse(try String(contentsOf: url, encoding: .utf8))
            nodes.append(OutlineNode(id: .file(url.path), payload: .file(url.lastPathComponent), children: parsed.requests.map {
                OutlineNode(id: .request(url.path, index: $0.index), payload: .request(url.lastPathComponent, $0.index))
            }))
        }
        return nodes
    }

    @Test func everyRowOfTheSamplesHasAUniqueID() throws {
        let ids = Outline.allIDs(try Self.samplesTree())
        #expect(ids.count > 60)
        #expect(Set(ids).count == ids.count)
    }

    @Test func requestIndexesAndTagNamesDoNotCollideAcrossParents() {
        #expect(SidebarRowID.request("/a.http", index: 0) != SidebarRowID.request("/b.http", index: 0))
        #expect(SidebarRowID.tag("kettle.json", "default") != SidebarRowID.tag("teashop.yaml", "default"))
        #expect(SidebarRowID.file("/a.http") != SidebarRowID.request("/a.http", index: 0))
        // A path that contains the separator text of another kind still differs.
        #expect(SidebarRowID.operation("x", "GET /a") != SidebarRowID.tag("x", "GET /a"))
    }

    @Test func childrenFollowTheirParentOneLevelDeeperOnlyWhenExpanded() throws {
        let tree = try Self.samplesTree()
        let expanded = Set(Outline.allIDs(tree))
        let all = Outline.flatten(tree) { expanded.contains($0) }
        #expect(all.count == expanded.count)
        for (i, row) in all.enumerated() {
            if case .request(let file, _) = row.payload {
                // The nearest shallower row above a request is its own file.
                let parent = all[..<i].last { $0.depth < row.depth }
                #expect(parent?.payload == .file(file))
                #expect(row.depth == 1 && !row.isExpandable)
            }
            if case .file = row.payload { #expect(row.depth == 0 && row.isExpanded) }
            if case .operation = row.payload { #expect(row.depth == 2) }
        }
        let collapsed = Outline.flatten(tree) { _ in false }
        #expect(collapsed.count == tree.count)
        #expect(collapsed.allSatisfy { $0.depth == 0 && !$0.isExpanded })
    }
}
