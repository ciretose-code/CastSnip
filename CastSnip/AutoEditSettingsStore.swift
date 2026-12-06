//
//  AutoEditSettingsStore.swift
//  CastSnip
//
//  Persists AutoEditKit settings (strip silence, filler removal, tighten).
//  Defaults follow the show's manual Ferrite procedure.
//

import Foundation
import Observation
import AutoEditKit

@Observable
final class AutoEditSettingsStore {
    static let shared = AutoEditSettingsStore()
    static let key = "autoEditSettings"

    private let defaults: UserDefaults
    var settings: AutoEditSettings {
        didSet {
            if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: Self.key) }
        }
    }

    static let auditionKey = "autoEditAuditionSeconds"
    static let autoPlayKey = "autoEditAutoPlayOnJump"
    static let tightenOnExportKey = "autoEditTightenOnExport"

    /// Seconds of context played before and after an edit.
    var auditionSeconds: Double {
        didSet { defaults.set(auditionSeconds, forKey: Self.auditionKey) }
    }
    /// Play the edit (with context) when jumping to it.
    var autoPlayOnJump: Bool {
        didSet { defaults.set(autoPlayOnJump, forKey: Self.autoPlayKey) }
    }
    /// Mix & Finish and Export Tracks run one Tighten pass on the final edit before rendering.
    var tightenOnExport: Bool {
        didSet { defaults.set(tightenOnExport, forKey: Self.tightenOnExportKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        auditionSeconds = defaults.object(forKey: Self.auditionKey) == nil ? 3 : defaults.double(forKey: Self.auditionKey)
        autoPlayOnJump = defaults.object(forKey: Self.autoPlayKey) == nil ? true : defaults.bool(forKey: Self.autoPlayKey)
        tightenOnExport = defaults.object(forKey: Self.tightenOnExportKey) == nil ? true : defaults.bool(forKey: Self.tightenOnExportKey)
        if let data = defaults.data(forKey: Self.key),
           var saved = try? JSONDecoder().decode(AutoEditSettings.self, from: data) {
            // settings saved before leveling existed: turn it on (the app default)
            let keys = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?.keys
            if keys?.contains("levelTracks") != true { saved.levelTracks = true }
            settings = saved
        } else {
            settings = Self.appDefaults
        }
    }

    /// Library defaults plus what the app wants on: track leveling.
    static var appDefaults: AutoEditSettings { var s = AutoEditSettings(); s.levelTracks = true; return s }

    func reset() {
        settings = Self.appDefaults
        auditionSeconds = 3
        autoPlayOnJump = true
        tightenOnExport = true
    }
}
