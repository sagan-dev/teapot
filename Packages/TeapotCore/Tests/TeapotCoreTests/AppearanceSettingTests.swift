import Testing
@testable import TeapotCore

@Suite("Appearance setting")
struct AppearanceSettingTests {
    @Test func storedValues() {
        #expect(AppearanceSetting(stored: nil) == .system)
        #expect(AppearanceSetting(stored: "") == .system)
        #expect(AppearanceSetting(stored: "sepia") == .system)
        #expect(AppearanceSetting(stored: "dark") == .dark)
        #expect(AppearanceSetting(stored: "light") == .light)
        #expect(AppearanceSetting.allCases.map(\.title) == ["System", "Light", "Dark"])
    }

    @Test func override() {
        #expect(AppearanceSetting.system.forcesDark == nil)
        #expect(AppearanceSetting.light.forcesDark == false)
        #expect(AppearanceSetting.dark.forcesDark == true)
    }
}
