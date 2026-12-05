//
//  PlatformStyles.swift
//  CastSnip
//
//  SwiftUI styles and commands that exist only on the Mac, with the closest iPad equivalent.
//  On the Mac each one applies exactly the modifier the views used before.
//

import SwiftUI

extension View {
    /// `.buttonStyle(.link)` on the Mac; a borderless (tinted text) button on iPad.
    @ViewBuilder func linkButtonStyle() -> some View {
        #if os(macOS)
        buttonStyle(.link)
        #else
        buttonStyle(.borderless)
        #endif
    }

    /// `.toggleStyle(.checkbox)` on the Mac; a tappable check mark on iPad.
    @ViewBuilder func checkboxToggleStyle() -> some View {
        #if os(macOS)
        toggleStyle(.checkbox)
        #else
        toggleStyle(CheckmarkToggleStyle())
        #endif
    }

    /// `.menuStyle(.borderlessButton)` on the Mac; a plain borderless menu button on iPad.
    @ViewBuilder func borderlessMenuStyle() -> some View {
        #if os(macOS)
        menuStyle(.borderlessButton)
        #else
        menuStyle(.button).buttonStyle(.borderless)
        #endif
    }

    /// The Delete key / Edit › Delete (`onDeleteCommand`) on the Mac; the Delete key on a
    /// hardware keyboard on iPad.
    @ViewBuilder func platformDeleteCommand(perform action: @escaping () -> Void) -> some View {
        #if os(macOS)
        onDeleteCommand(perform: action)
        #else
        onKeyPress(.delete) { action(); return .handled }
        #endif
    }
}

/// Side-by-side panes: a resizable `HSplitView` on the Mac, an `HStack` with a divider on iPad.
struct PlatformHSplit<Leading: View, Trailing: View>: View {
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        #if os(macOS)
        HSplitView { leading; trailing }
        #else
        HStack(spacing: 0) { leading; Divider(); trailing }
        #endif
    }
}

#if os(iOS)
/// A check box for iPad lists: a check mark circle that toggles on tap.
struct CheckmarkToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: configuration.isOn ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(configuration.isOn ? Color.accentColor : .secondary)
                configuration.label
            }
        }
        .buttonStyle(.plain)
    }
}
#endif
