//
//  KeyboardShortcutsHelp.swift
//  CastSnip
//

import Foundation
import AutoEditKit

enum KeyboardShortcutsHelp {
    static let text = """
    File
    ⌘O     Open
           Open Recent
           New Window
    ⌘S     Save
    ⌘⇧S    Save As
           Include ID3 tags
    ⌘W     Close window
           Close Episode

    View
    ⌘=     Zoom in
    ⌘-     Zoom out
    ⌘0     Zoom to fit
           Pinch or ⌘-scroll to zoom around the cursor
           ← / →  Pan the waveform by a quarter of the window (click it first)
           Multitrack editor: = / + / - zoom, ⌘0 fit, ← / → pan
    ⌥⌘I    Show / hide inspector (edit list in the multitrack editor)
    ⌘K     Multitrack editor: show every key in a card (Esc or ⌘K closes it)

    Playback
    Space  Play / Pause

    Chapters
    ⌘N     Add chapter at playhead
    ⌘T     Set start to playhead
    Delete Delete selected chapter
    ⌘[     Previous chapter
    ⌘]     Next chapter

    Multitrack editor: chapters
    ⌥⌘]    Next chapter (plays around it)
    ⌥⌘[    Previous chapter
    ⌘↩     Accept suggested chapter
    ⌥⌘⌫    Reject suggested chapter
    ⌥⌘←/→  Nudge chapter 0.5 s
    ⌘N     Add chapter at playhead
    ⌥⌘A    Attach (or replace) the episode notes

    Multitrack editor: view
    T      Show / hide tightened pauses
    H      Show / hide mutes (leaves only the audible waveform)

    Multitrack editor: mark a section while playing
    [      Mark the start of a section at the playhead
    ]      Mark the end: selects the section on both tracks
    X      Cut the selection (or the selected mute) from both tracks

    Multitrack editor: edit type (mutes a dragged selection, or retypes the selected edit)
    ⌥F     Filler
    ⌥N     Noise
    ⌥C     Cough/sneeze
    ⌥P     Pop
    ⌥M     Other
    """
}

// MARK: - Multitrack editor keys

/// One key press in the multitrack editor, apart from the platform's event type.
struct EditorKeyStroke: Equatable {
    enum Key: Equatable { case space, up, down, left, right, `return`, delete, escape }
    /// The keys the editor knows by position. Return and Enter are both `.return`. Delete and
    /// Forward Delete are both `.delete`. Nil for any other key.
    var key: Key?
    var characters = ""
    var charactersIgnoringModifiers = ""
    var command = false, option = false, control = false, shift = false
}

/// An editor key's action, chosen by `EditorKeyMap` and run by `MultitrackEditorModel.perform(_:)`.
enum EditorKeyAction: Equatable {
    /// A results card consumes the key without acting on it.
    case swallow
    case dismissOverlay
    /// ⌘K opens the shortcuts card; ⌘K or Esc closes it.
    case toggleShortcuts, dismissShortcuts
    case acceptChapter, rejectChapter, addChapter
    case nudgeChapter(Double), stepChapter(Int)
    case typeSelection(ReviewEdit.Kind)
    case togglePlay, stepEdit(Int), toggleSelectedEdit, deleteSelected
    /// Pan by this fraction of the visible duration.
    case pan(Double)
    case zoomToFit, zoom(Double), revealSelected
    case playSelected, playOriginal, untangle, insertRoom
    case judge(isFiller: Bool), markFiller, mute, cut
    case markSectionStart, markSectionEnd
    case restoreTightenCut, toggleShowTightened, toggleShowMutes
    case toggleMute(track: Int), toggleSolo(track: Int)
}

/// The multitrack editor's keys. Nil leaves the key to the menus or the focused control.
@MainActor
enum EditorKeyMap {
    static func action(for s: EditorKeyStroke, overlayShowing: Bool, overlayWorking: Bool,
                       shortcutsShowing: Bool = false) -> EditorKeyAction? {
        let isCommandK = s.command && !s.option && !s.control && !s.shift && s.charactersIgnoringModifiers.lowercased() == "k"
        if shortcutsShowing {
            // The card is a lightweight layer: ⌘K or Esc closes it, other ⌘ shortcuts still reach
            // the menus, and every other key is consumed (typing goes to its filter field).
            if isCommandK { return .toggleShortcuts }
            if s.key == .escape { return .dismissShortcuts }
            return s.command ? nil : .swallow
        }
        if overlayShowing {
            // ⌘ shortcuts (Close, Quit, Save, Settings) still reach the menus. A card whose pass
            // has finished closes on Escape or Return. The card consumes other keys.
            if s.command { return nil }
            if !overlayWorking, s.key == .escape || s.key == .return { return .dismissOverlay }
            return .swallow
        }
        if isCommandK { return .toggleShortcuts }
        if let chapter = chapterAction(for: s) { return chapter }
        // Shift does not count from here on.
        if s.option || s.control {
            // Layouts that type brackets with Option (⌥5 / ⌥6 on a German keyboard) still mark a
            // section. On a US layout ⌥[ and ⌥] type other characters, so nothing changes there.
            if s.option, !s.control, !s.command {
                if s.characters == "[" { return .markSectionStart }
                if s.characters == "]" { return .markSectionEnd }
            }
            guard s.option, !s.control, !s.command,
                  let kind = MultitrackEditorModel.muteAsKind(forKey: s.charactersIgnoringModifiers) else { return nil }
            return .typeSelection(kind)
        }
        if !s.command {
            switch s.key {
            case .space: return .togglePlay
            case .down: return .stepEdit(1)
            case .up: return .stepEdit(-1)
            case .return: return .toggleSelectedEdit
            case .delete: return .deleteSelected
            case .left: return .pan(-0.25)
            case .right: return .pan(0.25)
            case .escape, nil: break
            }
        }
        let chars = s.characters.lowercased()
        // The editor handles ⌘0 and leaves other ⌘ shortcuts to the menus (⌘S, ⌘Z, ⌘=, …).
        if s.command { return chars == "0" ? .zoomToFit : nil }
        switch chars {
        case "j": return .stepEdit(1)
        case "k": return .stepEdit(-1)
        case "p": return .playSelected
        case "u": return .untangle
        case "g": return .insertRoom
        case "o": return .playOriginal
        case "y": return .judge(isFiller: true)
        case "n": return .judge(isFiller: false)
        case "f": return .markFiller
        case "m": return .mute
        case "x": return .cut
        case "[": return .markSectionStart
        case "]": return .markSectionEnd
        case "z": return .revealSelected
        case "r": return .restoreTightenCut
        case "t": return .toggleShowTightened
        case "h": return .toggleShowMutes
        case "1": return .toggleMute(track: 0)
        case "2": return .toggleMute(track: 1)
        case "!": return .toggleSolo(track: 0)
        case "@": return .toggleSolo(track: 1)
        case "=", "+": return .zoom(2)
        case "-": return .zoom(0.5)
        default: return nil
        }
    }

    /// Chapter keys (⌘↩, ⌥⌘⌫, ⌥⌘[ / ], ⌥⌘← / →, ⌘N) are handled before the menus when the editor
    /// has focus outside a text field. The main menu has no item with these keys while the editor is open.
    private static func chapterAction(for s: EditorKeyStroke) -> EditorKeyAction? {
        guard s.command, !s.control, !s.shift else { return nil }
        if !s.option {
            if s.key == .return { return .acceptChapter }
            return s.charactersIgnoringModifiers == "n" ? .addChapter : nil
        }
        switch s.key {
        case .delete: return .rejectChapter
        case .left: return .nudgeChapter(-0.5)
        case .right: return .nudgeChapter(0.5)
        default: break
        }
        switch s.charactersIgnoringModifiers {
        case "[": return .stepChapter(-1)
        case "]": return .stepChapter(1)
        default: return nil
        }
    }
}

extension MultitrackEditorModel {
    /// Runs an editor key's action and reports whether it consumed the key. Chapter actions that
    /// require a selection leave the key available when no chapter is selected.
    func perform(_ action: EditorKeyAction) -> Bool {
        switch action {
        case .swallow: break
        case .toggleShortcuts: showsShortcuts.toggle()
        case .dismissShortcuts: showsShortcuts = false
        case .dismissOverlay:
            dismissAutoEditOverlay()
            dismissChapterFindOverlay()
        case .acceptChapter:
            guard let id = selectedChapterID else { return false }
            acceptChapter(id)
        case .rejectChapter:
            guard let id = selectedChapterID else { return false }
            rejectChapter(id)
        case .nudgeChapter(let seconds):
            guard let id = selectedChapterID else { return false }
            nudgeChapter(id, by: seconds)
        case .addChapter: addChapterAtPlayhead()
        case .stepChapter(let offset): stepChapter(offset)
        case .typeSelection(let kind): typeSelection(as: kind)
        case .togglePlay: togglePlay()
        case .stepEdit(let offset): step(offset)
        case .toggleSelectedEdit: if let id = selectedEditID { toggle(id) }
        case .deleteSelected:
            if let id = selectedTightenOverrideID { removeTightenOverride(id) }
            else if selectedTightenCut != nil { restoreSelectedTightenCut() }
            else if let id = selectedMoveID { deleteMove(id) }
            else if let id = selectedGapID { deleteGap(id) }
            else if let id = selectedEditID { delete(id) }
            else if let id = selectedChapterID { deleteChapter(id) }
        case .pan(let fraction): pan(by: viewDuration * fraction)
        case .zoomToFit: zoomToFit()
        case .zoom(let factor): zoom(by: factor)
        case .revealSelected:
            if let e = selectedEdit { reveal(e) } else if let c = selectedChapter { revealChapter(c) }
        case .playSelected:
            if let m = selectedMove { auditionMove(m) }
            else if let id = selectedChapterID { hearChapter(id) }
            else { auditionSelected(original: false) }
        case .playOriginal: auditionSelected(original: true)
        case .untangle: untangleSelection()
        case .insertRoom: insertGap()
        case .judge(let isFiller): if let id = selectedEditID { judge(id, isFiller: isFiller) }
        case .markFiller: addManual(cut: false, kind: .filler)
        case .mute: addManual(cut: false)
        case .cut: cutSelection()
        case .markSectionStart: markSectionStart()
        case .markSectionEnd: markSectionEnd()
        case .restoreTightenCut: restoreSelectedTightenCut()
        case .toggleShowTightened: showTightened.toggle()
        case .toggleShowMutes: showMutes.toggle()
        case .toggleMute(let track):
            if track == 0 { muteA.toggle() } else { muteB.toggle() }
            updateSolo()
        case .toggleSolo(let track):
            if track == 0 { soloA.toggle() } else { soloB.toggle() }
            updateSolo()
        }
        return true
    }
}

extension MultitrackEditorModel {
    /// A row swipe or Pencil double-tap can give a verdict when a plan is open, no card is up,
    /// the editor is idle, and no lane drag holds an undo snapshot that could overwrite the verdict.
    var acceptsTouchVerdict: Bool {
        plan != nil && autoEditRun == nil && chapterFindRun == nil && !showsShortcuts && !isBusy && !isDragInProgress
    }

    /// Gives the selected edit the same Yes verdict as Y when the editor can accept it.
    @discardableResult
    func pencilDoubleTapped() -> Bool {
        guard acceptsTouchVerdict, selectedEdit != nil else { return false }
        return perform(.judge(isFiller: true))
    }
}
