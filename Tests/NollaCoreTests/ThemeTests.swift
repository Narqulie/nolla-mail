import Foundation
import Testing
@testable import Nolla

@MainActor @Suite struct ThemeTests {
    @Test func theChoiceSurvivesARestart() throws {
        let name = UUID().uuidString, defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(ThemeStore(defaults).theme == Theme())
        ThemeStore(defaults).theme = Theme(scheme: .synthwave, milkiness: 0.8)
        #expect(ThemeStore(defaults).theme == Theme(scheme: .synthwave, milkiness: 0.8))
        // A scheme that a later version adds, or a damaged number, must not break an older one.
        defaults.set("neon", forKey: "themeScheme")
        defaults.set(7.0, forKey: "themeMilkiness")
        #expect(ThemeStore(defaults).theme == Theme(milkiness: 1))
    }

    @Test func theSettingsOfTheSystemComeFirst() {
        let own = Theme(scheme: .synthwave, milkiness: 0.1)
        #expect(own.shown(opaque: false, highContrast: false) == own)
        #expect(own.shown(opaque: true, highContrast: false) == Theme(scheme: .synthwave))
        #expect(own.shown(opaque: false, highContrast: true) == Theme())
    }

    /// Untouched, a surface is the plain system material.
    @Test func theStandardLookAddsNothing() { #expect(Theme().frost == 1 && Theme().milk == 0) }
}
