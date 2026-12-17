import Foundation
import Testing
@testable import TeapotCore

@Suite struct SidebarExpansionTests {
    @Test func removingACollectionKeepsTheOthersAsTheyWere() {
        var seeded = false
        var expanded = SidebarExpansion<String>.reloaded([], seeded: &seeded,
                                                         ids: ["kettle.openapi.json", "teashop.openapi.yaml", "https://api.kettle.example/openapi.json"],
                                                         defaultExpanded: 2)
        #expect(expanded == ["kettle.openapi.json", "teashop.openapi.yaml"])
        // The user collapses the second and expands the third.
        expanded.remove("teashop.openapi.yaml")
        expanded.insert("https://api.kettle.example/openapi.json")
        let before = expanded
        // Remove the first one: the reload lists two; nothing else changes.
        expanded = SidebarExpansion.reloaded(expanded, seeded: &seeded,
                                             ids: ["teashop.openapi.yaml", "https://api.kettle.example/openapi.json"], defaultExpanded: 2)
        #expect(!expanded.contains("teashop.openapi.yaml"))
        #expect(expanded.contains("https://api.kettle.example/openapi.json"))
        // Undo (it comes back as it was) and a new collection (collapsed).
        expanded = SidebarExpansion.reloaded(expanded, seeded: &seeded,
                                             ids: ["kettle.openapi.json", "teashop.openapi.yaml", "https://api.kettle.example/openapi.json", "new.yaml"],
                                             defaultExpanded: 2)
        #expect(expanded == before)
    }

    @Test func filesKeepTheirStateWhenOneIsDeletedRenamedOrCreated() {
        let a = URL(fileURLWithPath: "/w/a.http"), b = URL(fileURLWithPath: "/w/b.http"),
            c = URL(fileURLWithPath: "/w/c.http"), d = URL(fileURLWithPath: "/w/d.http")
        var s = SidebarExpansion<URL>()
        s.reloaded([a, b, c, d], defaultExpanded: 3)
        #expect(s.expanded == [a, b, c])
        s.reloaded([b, c, d], defaultExpanded: 3)            // a deleted
        #expect(!s.expanded.contains(d))
        let renamed = URL(fileURLWithPath: "/w/b2.http")
        s.reloaded([renamed, c, d], defaultExpanded: 3)      // b renamed
        #expect(!s.expanded.contains(renamed))
        #expect(s.expanded.contains(c) && !s.expanded.contains(d))
        s.reset()
        s.reloaded([d], defaultExpanded: 3)                  // another folder
        #expect(s.expanded == [d])
    }
}
