//
//  PlatformColor.swift
//  CastSnip
//
//  NSColor/UIColor and NSFont/UIFont, and the system colors the editor draws with.
//

import SwiftUI
#if os(macOS)
import AppKit
typealias PlatformColor = NSColor
typealias PlatformFont = NSFont
#else
import UIKit
typealias PlatformColor = UIColor
typealias PlatformFont = UIFont
#endif

extension PlatformColor {
    /// sRGB from 0xRRGGBB.
    static func srgb(_ hex: UInt32) -> PlatformColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255, g = CGFloat((hex >> 8) & 0xFF) / 255, b = CGFloat(hex & 0xFF) / 255
        #if os(macOS)
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
        #else
        return UIColor(red: r, green: g, blue: b, alpha: 1)
        #endif
    }

    /// A color that follows light and dark appearance.
    static func dynamic(light: PlatformColor, dark: PlatformColor) -> PlatformColor {
        #if os(macOS)
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
        #else
        UIColor { traits in traits.userInterfaceStyle == .dark ? dark : light }
        #endif
    }

    /// Primary text color (`labelColor` / `label`).
    static var platformLabel: PlatformColor {
        #if os(macOS)
        .labelColor
        #else
        .label
        #endif
    }

    /// The editor's lane fill (`controlBackgroundColor` / `secondarySystemBackground`).
    static var platformControlBackground: PlatformColor {
        #if os(macOS)
        .controlBackgroundColor
        #else
        .secondarySystemBackground
        #endif
    }

    /// The editor's ruler fill (`windowBackgroundColor` / `systemBackground`).
    static var platformWindowBackground: PlatformColor {
        #if os(macOS)
        .windowBackgroundColor
        #else
        .systemBackground
        #endif
    }

    /// The background behind text (`textBackgroundColor` / `systemBackground`).
    static var platformTextBackground: PlatformColor {
        #if os(macOS)
        .textBackgroundColor
        #else
        .systemBackground
        #endif
    }

    /// Divider lines (`separatorColor` / `separator`).
    static var platformSeparator: PlatformColor {
        #if os(macOS)
        .separatorColor
        #else
        .separator
        #endif
    }
}

extension Color {
    init(platformColor: PlatformColor) {
        #if os(macOS)
        self.init(nsColor: platformColor)
        #else
        self.init(uiColor: platformColor)
        #endif
    }
}
