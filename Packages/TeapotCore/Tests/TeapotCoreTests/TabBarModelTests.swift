import Testing
@testable import TeapotCore

@Suite("Tab bar order and overflow")
struct TabBarModelTests {
    typealias T = TabBarModel.Tab

    // Raw is not a tab: it is the pane's alternative view (Tabs | Raw).
    private func response(cookies: Bool = false, timeline: Bool = true, tests: Bool = false,
                          console: Bool = false, jwt: Bool = false, body: Bool = true, headers: Bool = true) -> [T] {
        [
            T(id: "Body", group: .core, hasContent: body),
            T(id: "Headers", group: .core, hasContent: headers),
            T(id: "Cookies", group: .core, hasContent: cookies, emptyHint: "No cookies in this response"),
            T(id: "Timeline", group: .dynamic, hasContent: timeline),
            T(id: "Tests", group: .dynamic, hasContent: tests, enabledWhenEmpty: true),
            T(id: "Console", group: .dynamic, hasContent: console),
            T(id: "JWT", group: .dynamic, hasContent: jwt, hiddenWhenEmpty: true),
        ]
    }

    @Test func corePinnedEvenWhenEmpty() {
        let order = TabBarModel.arrange(response(cookies: false))
        #expect(order.map(\.id) == ["Body", "Headers", "Cookies", "Timeline", "Tests", "Console"])
        let cookies = order.first { $0.id == "Cookies" }!
        #expect(!cookies.isEnabled)
        #expect(cookies.emptyHint == "No cookies in this response")
    }

    @Test func dynamicContentFirst() {
        let order = TabBarModel.arrange(response(timeline: true, tests: false, console: true, jwt: true))
        #expect(order.map(\.id) == ["Body", "Headers", "Cookies", "Timeline", "Console", "JWT", "Tests"])
        // Tests is an editor ("Add test"): enabled while empty, still sorted last.
        #expect(order.last!.isEnabled)
    }

    @Test func jwtHiddenWithoutToken() {
        #expect(!TabBarModel.arrange(response(jwt: false)).contains { $0.id == "JWT" })
    }

    @Test func allCoreEmptyMovesBehindContent() {
        let order = TabBarModel.arrange(response(cookies: false, timeline: true, console: true, body: false, headers: false))
        #expect(order.map(\.id) == ["Timeline", "Console", "Body", "Headers", "Cookies", "Tests"])
    }

    @Test func requestSideEditorsStayEnabled() {
        let tabs = [
            // The .http editor is the request pane's Raw view, not a tab.
            T(id: "Params", group: .core, hasContent: false, enabledWhenEmpty: true),
            T(id: "Headers", group: .core, hasContent: true, enabledWhenEmpty: true),
            T(id: "Scripts", group: .dynamic, hasContent: false, enabledWhenEmpty: true),
            T(id: "Data", group: .dynamic, hasContent: true, enabledWhenEmpty: true),
        ]
        let order = TabBarModel.arrange(tabs)
        #expect(order.map(\.id) == ["Params", "Headers", "Data", "Scripts"])
        #expect(order.allSatisfy { $0.isEnabled })
    }

    private let widths: [String: Double] = ["Body": 50, "Headers": 70, "Cookies": 70, "Timeline": 80, "Tests": 55, "Console": 75]

    @Test func everythingFits() {
        let order = TabBarModel.arrange(response())
        let s = TabBarModel.split(order, widths: widths, available: 1000, overflowWidth: 30, selected: "Body")
        #expect(s.visible == order.map(\.id))
        #expect(!s.hasOverflow)
    }

    @Test func overflowKeepsCoreAndOrdersMenu() {
        let order = TabBarModel.arrange(response(console: true))
        // Body Headers Cookies Timeline Console | Tests
        let s = TabBarModel.split(order, widths: widths, available: 260, overflowWidth: 30, selected: "Body")
        #expect(s.visible == ["Body", "Headers", "Cookies"])
        #expect(s.overflowWithContent == ["Timeline", "Console"])
        #expect(s.overflowEmpty == ["Tests"])
        #expect(s.overflowHasContent)
    }

    @Test func selectedTabSwapsIntoLastSlot() {
        let order = TabBarModel.arrange(response(console: true))
        let s = TabBarModel.split(order, widths: widths, available: 260, overflowWidth: 30, selected: "Console")
        #expect(s.visible == ["Body", "Headers", "Console"])
        #expect(s.overflowWithContent == ["Timeline"])
        #expect(s.overflowEmpty == ["Cookies", "Tests"])
    }

    @Test func spacingCounts() {
        let tabs = [T(id: "A", group: .core, hasContent: true), T(id: "B", group: .core, hasContent: true)]
        let w = ["A": 50.0, "B": 50.0]
        #expect(!TabBarModel.split(tabs, widths: w, available: 100, spacing: 0, overflowWidth: 20, selected: nil).hasOverflow)
        #expect(TabBarModel.split(tabs, widths: w, available: 100, spacing: 4, overflowWidth: 20, selected: nil).visible == ["A"])
    }
}
