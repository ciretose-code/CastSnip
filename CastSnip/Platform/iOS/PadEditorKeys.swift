//
//  PadEditorKeys.swift
//  CastSnip (iPad)
//
//  The multitrack editor takes keyboard focus and routes hardware-keyboard shortcuts
//  through EditorKeyMap. Space, menu shortcuts, and keys for focused text inputs pass through.
//

#if os(iOS)
import SwiftUI
import UIKit

extension View {
    func padEditorKeys(_ model: MultitrackEditorModel) -> some View {
        modifier(PadEditorKeys(model: model))
    }
}

@MainActor
struct PadEditorKeys: ViewModifier {
    let model: MultitrackEditorModel
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .focusable(interactions: .edit)
            .focusEffectDisabled()
            .focused($focused)
            .onKeyPress(phases: .down) { press in handle(press) }
            .onAppear { focused = true }
            .simultaneousGesture(TapGesture().onEnded { refocus() })
            .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidEndEditingNotification)) { _ in refocus() }
            .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidEndEditingNotification)) { _ in refocus() }
    }

    private func refocus() {
        Task { @MainActor in
            if !Self.textInputIsFocused { focused = true }
        }
    }

    private func handle(_ press: KeyPress) -> KeyPress.Result {
        guard model.plan != nil else { return .ignored }
        let overlayShowing = model.autoEditRun != nil || model.chapterFindRun != nil
        guard let action = Self.action(for: Self.stroke(press), overlayShowing: overlayShowing,
                                       overlayWorking: overlayWorking, textInputFocused: Self.textInputIsFocused,
                                       shortcutsShowing: model.showsShortcuts)
        else { return .ignored }
        return model.perform(action) ? .handled : .ignored
    }

    /// A results card is showing a pass that has not finished. Escape and Return do not dismiss it.
    private var overlayWorking: Bool {
        if let run = model.autoEditRun, case .working = run.phase { return true }
        if let run = model.chapterFindRun, case .working = run.phase { return true }
        return false
    }

    // MARK: Strokes

    static func stroke(_ press: KeyPress) -> EditorKeyStroke {
        stroke(key: press.key, characters: press.characters, modifiers: press.modifiers)
    }

    /// Space, the arrows, Return/Enter, Delete/Forward Delete and Escape are known by key
    /// equivalent. The key equivalent provides the character without modifiers.
    static func stroke(key: KeyEquivalent, characters: String, modifiers: EventModifiers) -> EditorKeyStroke {
        let named: EditorKeyStroke.Key?
        switch key {
        case .space: named = .space
        case .upArrow: named = .up
        case .downArrow: named = .down
        case .leftArrow: named = .left
        case .rightArrow: named = .right
        case .return, KeyEquivalent("\u{3}"): named = .return
        case .delete, .deleteForward: named = .delete
        case .escape: named = .escape
        default: named = nil
        }
        let shift = modifiers.contains(.shift)
        // Restore the shifted symbols when KeyPress supplies unmodified characters.
        let mappedCharacters = switch (shift, characters) {
        case (true, "1"): "!"
        case (true, "2"): "@"
        case (true, "-"): "_"
        default: characters
        }
        return EditorKeyStroke(key: named, characters: mappedCharacters, charactersIgnoringModifiers: String(key.character),
                               command: modifiers.contains(.command), option: modifiers.contains(.option),
                               control: modifiers.contains(.control), shift: shift)
    }

    /// ⌘ strokes the menus own: Add Chapter (⌘N), Zoom In and Out (⌘=, ⌘−), Save (⌘S),
    /// Close (⌘W), Show/Hide Inspector (⌥⌘I), Attach Episode Notes (⌥⌘A), New Multitrack Edit (⇧⌘N)
    /// and Back to Multitrack Edit (⇧⌘E). EditorKeyMap handles ⌘0 because the multitrack
    /// editor leaves the Zoom to Fit menu item disabled.
    private static let menuStrokes: [(character: String, option: Bool, shift: Bool)] = [
        ("n", false, false), ("=", false, false), ("-", false, false),
        ("s", false, false), ("w", false, false), ("i", true, false), ("a", true, false),
        ("n", false, true), ("e", false, true),
    ]

    static func menuOwns(_ s: EditorKeyStroke) -> Bool {
        guard s.command, !s.control else { return false }
        let character = s.charactersIgnoringModifiers.lowercased()
        return menuStrokes.contains { $0.character == character && $0.option == s.option && $0.shift == s.shift }
    }

    /// Nil leaves the stroke available for text input, a playback shortcut, or the menus.
    static func action(for s: EditorKeyStroke, overlayShowing: Bool, overlayWorking: Bool,
                       textInputFocused: Bool, shortcutsShowing: Bool = false) -> EditorKeyAction? {
        let mapped = { EditorKeyMap.action(for: s, overlayShowing: overlayShowing, overlayWorking: overlayWorking,
                                           shortcutsShowing: shortcutsShowing) }
        // The card's filter field takes typing, but the map still closes the card on ⌘K and Esc.
        if textInputFocused {
            guard shortcutsShowing, let a = mapped(), a == .toggleShortcuts || a == .dismissShortcuts else { return nil }
            return a
        }
        guard s.key != .space || shortcutsShowing, !menuOwns(s) else { return nil }
        return mapped()
    }

    // MARK: Text input

    /// A text field or text view is the first responder, so typing goes to it.
    static var textInputIsFocused: Bool {
        UIResponder.padFirstResponder = nil
        UIApplication.shared.sendAction(#selector(UIResponder.padNoteFirstResponder), to: nil, from: nil, for: nil)
        let responder = UIResponder.padFirstResponder
        UIResponder.padFirstResponder = nil
        return responder is UITextField || responder is UITextView
    }
}

private extension UIResponder {
    static var padFirstResponder: UIResponder?
    @objc func padNoteFirstResponder() { UIResponder.padFirstResponder = self }
}
#endif
