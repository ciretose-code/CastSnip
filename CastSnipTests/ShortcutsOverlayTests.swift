//
//  ShortcutsOverlayTests.swift
//  CastSnipTests
//
//  ⌘K shows a card listing the editor's keys. The list must match what the keys do, ⌘K and Esc
//  close the card, and the filter narrows it.
//

import Foundation
import Testing
@_spi(Testing) import AutoEditKit
@testable import CastSnip

@MainActor
struct ShortcutsOverlayTests {
    private func stroke(_ key: EditorKeyStroke.Key? = nil, _ characters: String = "", cmd: Bool = false,
                        opt: Bool = false, shift: Bool = false) -> EditorKeyStroke {
        EditorKeyStroke(key: key, characters: characters, charactersIgnoringModifiers: characters,
                        command: cmd, option: opt, shift: shift)
    }

    @Test func everyRowDoesWhatTheCardSaysOrIsOwnedByAMenu() {
        for group in ShortcutCatalog.groups {
            for row in group.rows {
                #expect(row.check != nil || row.menuOnly, "\(group.title) · \(row.label) has no check and is not menu-only")
                guard let check = row.check else { continue }
                #expect(EditorKeyMap.action(for: check.stroke, overlayShowing: false, overlayWorking: false) == check.action,
                        "\(group.title) · \(row.label)")
            }
        }
    }

    @Test func helpWindowListsApplicableMultitrackKeys() throws {
        // The table has the shared rows and the rows with different Help applicability.
        let rows = ShortcutCatalog.groups.flatMap { $0.rows }
        try #require(rows.contains { $0.label == "Untangle" })
        try #require(rows.contains { $0.label == "Zoom in" && $0.keys == ["=", "⌘="] })
        try #require(rows.contains { $0.label == "Zoom out" && $0.keys == ["-", "⌘-"] })
        try #require(rows.contains { $0.label == "Previous / next chapter" && $0.menuOnly && $0.keys == ["⌘[", "⌘]"] })
        let text = KeyboardShortcutsHelp.text
        let start = try #require(text.range(of: "Multitrack editor: playback\n")?.lowerBound)
        // The hand-written single-track shortcuts precede the multitrack sections.
        #expect(text[..<start].contains("⌘=     Zoom in\n⌘-     Zoom out"))
        #expect(text[..<start].hasSuffix("⌘[     Previous chapter\n⌘]     Next chapter\n\n"))
        #expect(!text[..<start].contains("= / + / - zoom"))
        #expect(String(text[start...]) == """
        Multitrack editor: playback
        Space  Play / pause
        P      Play selection
        O      Play original
        K / ↑  Previous edit
        J / ↓  Next edit

        Multitrack editor: mark & cut
        [      Mark section start
        ]      Mark section end
        X      Cut from both tracks
        M      Mute selection
        F      Mark as filler
        G      Insert room
        U      Untangle

        Multitrack editor: review edits
        Y      Yes, it's a filler
        N      No, keep it
        ↩      Enable / skip edit
        ⌫      Delete selected
        Z      Reveal selected
        R      Restore tightened pause
        ⌘Z / ⇧⌘Z  Undo / redo

        Multitrack editor: view
        = / +  Zoom in
        -      Zoom out
        ⌘0     Zoom to fit
        ← / →  Pan
        T      Tightened pauses
        H      Show / hide mutes
        ⌥⌘I    Edit list
        ⌘K     This shortcuts card

        Multitrack editor: edit type
        ⌥F     Filler
        ⌥N     Noise
        ⌥C     Cough / sneeze
        ⌥P     Pop
        ⌥M     Other

        Multitrack editor: tracks
        1 / 2  Mute track A / B
        ⇧1 / ⇧2  Solo track A / B

        Multitrack editor: chapters
        ⌘N     Add at playhead
        ⌘↩     Accept suggested
        ⌥⌘⌫    Reject suggested
        ⌥⌘← / ⌥⌘→  Nudge 0.5 s
        ⌥⌘[ / ⌥⌘]  Previous / next, then play
        ⌥⌘A    Episode notes
        """)
    }

    @Test func rowsAreUniqueAndEveryRowShowsAKey() {
        let labels = ShortcutCatalog.groups.flatMap { $0.rows.map { "\($0.label)" } }
        #expect(Set(labels).count == labels.count)
        #expect(ShortcutCatalog.groups.allSatisfy { !$0.rows.isEmpty && $0.rows.allSatisfy { !$0.keys.isEmpty } })
    }

    @Test func everyRowExplainsItself() {
        for group in ShortcutCatalog.groups {
            for row in group.rows {
                #expect(row.detail.count > 20 && row.detail.hasSuffix("."), "\(group.title) · \(row.label)")
            }
        }
    }

    @Test func reviewKeysSayWhatHappensToTheAudio() throws {
        let rows = try #require(ShortcutCatalog.groups.first { $0.title == "Review edits" }).rows
        let yes = try #require(rows.first { $0.keys == ["Y"] }), no = try #require(rows.first { $0.keys == ["N"] })
        #expect(yes.label == "Mute or remove")
        #expect(no.label == "Keep the audio")
        #expect(yes.detail.contains("the audio stays the same"), "a new type alone does not change the audio")
    }

    @Test func commandKTogglesAndEscapeCloses() {
        #expect(EditorKeyMap.action(for: stroke(nil, "k", cmd: true), overlayShowing: false, overlayWorking: false) == .toggleShortcuts)
        // Plain K still steps to the previous edit; ⌥⌘K and ⇧⌘K are not the card.
        #expect(EditorKeyMap.action(for: stroke(nil, "k"), overlayShowing: false, overlayWorking: false) == .stepEdit(-1))
        #expect(EditorKeyMap.action(for: stroke(nil, "k", cmd: true, shift: true), overlayShowing: false, overlayWorking: false) != .toggleShortcuts)
        // With the card showing: ⌘K and Esc close it, other ⌘ keys reach the menus, the rest is swallowed.
        func showing(_ s: EditorKeyStroke) -> EditorKeyAction? {
            EditorKeyMap.action(for: s, overlayShowing: false, overlayWorking: false, shortcutsShowing: true)
        }
        #expect(showing(stroke(nil, "k", cmd: true)) == .toggleShortcuts)
        #expect(showing(stroke(.escape)) == .dismissShortcuts)
        #expect(showing(stroke(nil, "s", cmd: true)) == nil)
        #expect(showing(stroke(.space, " ")) == .swallow)
        #expect(showing(stroke(nil, "x")) == .swallow)
        // A results card's ⌘K is left to the menus.
        #expect(EditorKeyMap.action(for: stroke(nil, "k", cmd: true), overlayShowing: true, overlayWorking: false) == nil)
    }

    @Test func iPadKeysCloseTheCardEvenInItsFilterField() {
        #if os(iOS)
        func pad(_ s: EditorKeyStroke, typing: Bool) -> EditorKeyAction? {
            PadEditorKeys.action(for: s, overlayShowing: false, overlayWorking: false,
                                 textInputFocused: typing, shortcutsShowing: true)
        }
        #expect(pad(stroke(.escape), typing: true) == .dismissShortcuts)
        #expect(pad(stroke(nil, "k", cmd: true), typing: true) == .toggleShortcuts)
        #expect(pad(stroke(nil, "x"), typing: true) == nil)       // typing goes to the field
        #expect(pad(stroke(nil, "x"), typing: false) == .swallow) // editor keys do nothing behind the card
        #endif
    }

    @Test func performTogglesTheCard() {
        let m = MultitrackEditorModel(settings: .shared)
        #expect(!m.showsShortcuts)
        #expect(m.perform(.toggleShortcuts) && m.showsShortcuts)
        #expect(m.perform(.dismissShortcuts) && !m.showsShortcuts)
        #expect(m.perform(.toggleShortcuts)); #expect(m.perform(.toggleShortcuts) && !m.showsShortcuts)
    }

    @Test func filterMatchesLabelsKeysAndGroups() {
        let cut = ShortcutCatalog.filtered("cut").flatMap { $0.rows.map(\.label) }
        #expect(cut.contains("Cut from both tracks"))
        #expect(ShortcutCatalog.filtered("x").flatMap { $0.rows.map(\.label) }.contains("Cut from both tracks"))   // a key cap
        #expect(ShortcutCatalog.filtered("chapters").first?.title == "Chapters")                                   // a group name
        #expect(ShortcutCatalog.filtered("zzzz").isEmpty)
        #expect(ShortcutCatalog.filtered("  ") == ShortcutCatalog.groups)
    }

    @Test func columnsKeepEveryGroupInOrder() {
        let cols = ShortcutsOverlayCard.split(ShortcutCatalog.groups, into: 3)
        #expect(cols.count <= 3 && cols.count >= 2)
        #expect(cols.flatMap { $0 }.map(\.title) == ShortcutCatalog.groups.map(\.title))
    }
}
