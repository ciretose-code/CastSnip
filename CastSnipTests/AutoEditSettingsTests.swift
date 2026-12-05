//
//  AutoEditSettingsTests.swift
//  CastSnipTests
//

import Foundation
import Testing
import AutoEditKit
@testable import CastSnip

struct AutoEditSettingsTests {
    private func freshDefaults() -> UserDefaults {
        let name = "AutoEditSettingsTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    @Test func defaultsFollowFerriteProcedure() {
        let store = AutoEditSettingsStore(defaults: freshDefaults())
        #expect(store.settings.minimumSilenceSeconds == 0.57)
        #expect(store.settings.silenceFadeSeconds == 0.11)
        #expect(store.settings.keptPauseSeconds == 0.40)
        #expect(store.settings.removeFillers)
    }

    @Test func settingsPersist() {
        let defaults = freshDefaults()
        let store = AutoEditSettingsStore(defaults: defaults)
        store.settings.tighten = false
        store.settings.keptPauseSeconds = 0.5
        let reloaded = AutoEditSettingsStore(defaults: defaults)
        #expect(reloaded.settings.tighten == false)
        #expect(reloaded.settings.keptPauseSeconds == 0.5)
    }

    @Test func tightenOnExportDefaultsOnAndPersists() {
        let defaults = freshDefaults()
        let store = AutoEditSettingsStore(defaults: defaults)
        #expect(store.tightenOnExport, "on by default")
        store.tightenOnExport = false
        #expect(AutoEditSettingsStore(defaults: defaults).tightenOnExport == false)
        store.reset()
        #expect(store.tightenOnExport)
        #expect(AutoEditSettingsStore(defaults: defaults).tightenOnExport)
    }

}
