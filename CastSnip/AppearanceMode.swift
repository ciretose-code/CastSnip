//
//  AppearanceMode.swift
//  CastSnip
//
//  Settings → Appearance: follow the system, or always light or dark. Stored in UserDefaults
//  and applied app-wide on macOS (every window, sheet and panel) through `NSApp.appearance`.
//

import Foundation
#if os(macOS)
import AppKit
#endif

enum AppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system, light, dark

    static let defaultsKey = "appearanceMode"

    var id: String { rawValue }

    var menuTitle: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    /// The saved mode; anything missing or unrecognized follows the system.
    static func resolved(_ raw: String?) -> AppearanceMode {
        raw.flatMap(AppearanceMode.init(rawValue:)) ?? .system
    }

    static func stored(in defaults: UserDefaults = .standard) -> AppearanceMode {
        resolved(defaults.string(forKey: defaultsKey))
    }

    #if os(macOS)
    /// Nil follows the system setting.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    /// Make every window use this mode.
    @MainActor func apply() {
        NSApp?.appearance = nsAppearance
    }

    /// Apply the saved mode (at launch).
    @MainActor static func applyStored() {
        stored().apply()
    }
    #endif
}
