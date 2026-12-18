//
//  AppearanceModeTests.swift
//  CastSnipTests
//
//  Settings → Appearance: System, Light or Dark, saved in UserDefaults.
//

import Foundation
import Testing
#if os(macOS)
import AppKit
#endif
@testable import CastSnip

@MainActor
struct AppearanceModeTests {
    @Test func missingOrUnknownValuesFollowTheSystem() {
        #expect(AppearanceMode.resolved(nil) == .system)
        #expect(AppearanceMode.resolved("") == .system)
        #expect(AppearanceMode.resolved("sepia") == .system)
        #expect(AppearanceMode.resolved("light") == .light)
        #expect(AppearanceMode.resolved("dark") == .dark)
    }

    @Test func storedModeComesFromDefaults() {
        let name = "AppearanceModeTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(AppearanceMode.stored(in: defaults) == .system)
        defaults.set("dark", forKey: AppearanceMode.defaultsKey)
        #expect(AppearanceMode.stored(in: defaults) == .dark)
    }

    @Test func everyModeHasATitleAndIsOffered() {
        #expect(AppearanceMode.allCases == [.system, .light, .dark])
        #expect(AppearanceMode.allCases.map(\.menuTitle) == ["System", "Light", "Dark"])
    }

    #if os(macOS)
    @Test func systemClearsTheOverrideAndLightDarkSetOne() {
        #expect(AppearanceMode.system.nsAppearance == nil)
        #expect(AppearanceMode.light.nsAppearance?.name == .aqua)
        #expect(AppearanceMode.dark.nsAppearance?.name == .darkAqua)
    }
    #endif
}
