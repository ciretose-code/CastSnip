//
//  EditorKeyMapTests.swift
//  CastSnipTests
//
//  The multitrack editor maps each stroke to one action. Results cards take keys and leave
//  ⌘ shortcuts to the menus. Chapter actions that require a selection leave the key available
//  when no chapter is selected. On the Mac, key-down events become strokes by key code.
//

#if os(macOS)
import AppKit
#endif
import Foundation
import Testing
@_spi(Testing) import AutoEditKit
@testable import CastSnip

@MainActor
struct EditorKeyMapTests {
    private func stroke(_ key: EditorKeyStroke.Key? = nil, _ characters: String = "", ignoring: String? = nil,
                        cmd: Bool = false, opt: Bool = false, ctrl: Bool = false, shift: Bool = false) -> EditorKeyStroke {
        EditorKeyStroke(key: key, characters: characters, charactersIgnoringModifiers: ignoring ?? characters,
                        command: cmd, option: opt, control: ctrl, shift: shift)
    }

    private func action(_ s: EditorKeyStroke, overlay: Bool = false, working: Bool = false) -> EditorKeyAction? {
        EditorKeyMap.action(for: s, overlayShowing: overlay, overlayWorking: working)
    }

    @Test func everyDocumentedKeyMapsToItsAction() {
        let rows: [(String, EditorKeyStroke, EditorKeyAction?)] = [
            ("Space", stroke(.space, " "), .togglePlay),
            ("↓", stroke(.down), .stepEdit(1)),
            ("↑", stroke(.up), .stepEdit(-1)),
            ("J", stroke(nil, "j"), .stepEdit(1)),
            ("K", stroke(nil, "k"), .stepEdit(-1)),
            ("Y", stroke(nil, "y"), .judge(isFiller: true)),
            ("N", stroke(nil, "n"), .judge(isFiller: false)),
            ("Return", stroke(.return, "\r"), .toggleSelectedEdit),
            ("⌫", stroke(.delete, "\u{7F}"), .deleteSelected),
            ("P", stroke(nil, "p"), .playSelected),
            ("O", stroke(nil, "o"), .playOriginal),
            ("F", stroke(nil, "f"), .markFiller),
            ("M", stroke(nil, "m"), .mute),
            ("⌥F", stroke(nil, "ƒ", ignoring: "f", opt: true), .typeSelection(.filler)),
            ("⌥N (dead key, no characters)", stroke(nil, "", ignoring: "n", opt: true), .typeSelection(.noise)),
            ("⌥C", stroke(nil, "ç", ignoring: "c", opt: true), .typeSelection(.cough)),
            ("⌥P", stroke(nil, "π", ignoring: "p", opt: true), .typeSelection(.pop)),
            ("⌥M", stroke(nil, "µ", ignoring: "m", opt: true), .typeSelection(.manual)),
            ("X", stroke(nil, "x"), .cut),
            ("U", stroke(nil, "u"), .untangle),
            ("G", stroke(nil, "g"), .insertRoom),
            ("T", stroke(nil, "t"), .toggleShowTightened),
            ("R", stroke(nil, "r"), .restoreTightenCut),
            ("1", stroke(nil, "1"), .toggleMute(track: 0)),
            ("2", stroke(nil, "2"), .toggleMute(track: 1)),
            ("⇧1", stroke(nil, "!", shift: true), .toggleSolo(track: 0)),
            ("⇧2", stroke(nil, "@", shift: true), .toggleSolo(track: 1)),
            ("Z", stroke(nil, "z"), .revealSelected),
            ("⌘0", stroke(nil, "0", cmd: true), .zoomToFit),
            ("⌘+ (View menu)", stroke(nil, "=", cmd: true), nil),
            ("⌘− (View menu)", stroke(nil, "-", cmd: true), nil),
            ("⌥⌘]", stroke(nil, "‘", ignoring: "]", cmd: true, opt: true), .stepChapter(1)),
            ("⌥⌘[", stroke(nil, "“", ignoring: "[", cmd: true, opt: true), .stepChapter(-1)),
            ("⌘↩", stroke(.return, "\r", cmd: true), .acceptChapter),
            ("⌥⌘⌫", stroke(.delete, "\u{7F}", cmd: true, opt: true), .rejectChapter),
            ("⌥⌘←", stroke(.left, cmd: true, opt: true), .nudgeChapter(-0.5)),
            ("⌥⌘→", stroke(.right, cmd: true, opt: true), .nudgeChapter(0.5)),
            ("⌘N", stroke(nil, "n", cmd: true), .addChapter),
            ("⌥⌘A (File menu)", stroke(nil, "å", ignoring: "a", cmd: true, opt: true), nil),
            ("=", stroke(nil, "="), .zoom(2)),
            ("+", stroke(nil, "+", shift: true), .zoom(2)),
            ("-", stroke(nil, "-"), .zoom(0.5)),
            ("←", stroke(.left), .pan(-0.25)),
            ("→", stroke(.right), .pan(0.25)),
        ]
        for (label, s, expected) in rows {
            #expect(action(s) == expected, "\(label)")
        }
    }

    @Test func shiftAndOtherModifiersBehaveAsBefore() {
        let rows: [(String, EditorKeyStroke, EditorKeyAction?)] = [
            ("⇧J", stroke(nil, "J", shift: true), .stepEdit(1)),
            ("⌥⇧F", stroke(nil, "Ï", ignoring: "F", opt: true, shift: true), .typeSelection(.filler)),
            ("⇧Space", stroke(.space, " ", shift: true), .togglePlay),
            ("⇧⌘0 with a zero character", stroke(nil, "0", cmd: true, shift: true), .zoomToFit),
            ("Escape (no card)", stroke(.escape, "\u{1B}"), nil),
            ("Q", stroke(nil, "q"), nil),
            ("⌘S", stroke(nil, "s", cmd: true), nil),
            ("⌘Z", stroke(nil, "z", cmd: true), nil),
            ("⌘J", stroke(nil, "j", cmd: true), nil),
            ("⌘↓", stroke(.down, cmd: true), nil),
            ("⌃J", stroke(nil, "j", ctrl: true), nil),
            ("⌃Space", stroke(.space, " ", ctrl: true), nil),
            ("⌥X (no type)", stroke(nil, "≈", ignoring: "x", opt: true), nil),
            ("⌥Space", stroke(.space, " ", opt: true), nil),
            ("⌥⌘J", stroke(nil, "∆", ignoring: "j", cmd: true, opt: true), nil),
            ("⇧⌘↩", stroke(.return, "\r", cmd: true, shift: true), nil),
            ("⌃⌘↩", stroke(.return, "\r", cmd: true, ctrl: true), nil),
        ]
        for (label, s, expected) in rows {
            #expect(action(s) == expected, "\(label)")
        }
    }

    @Test func aResultsCardTakesTheKeysButLeavesCommandShortcuts() {
        // Escape and Return close a finished card. The card consumes other keys without acting on them.
        #expect(action(stroke(.escape, "\u{1B}"), overlay: true) == .dismissOverlay)
        #expect(action(stroke(.return, "\r"), overlay: true) == .dismissOverlay)
        #expect(action(stroke(.space, " "), overlay: true) == .swallow)
        #expect(action(stroke(nil, "j"), overlay: true) == .swallow)
        #expect(action(stroke(nil, "ƒ", ignoring: "f", opt: true), overlay: true) == .swallow)
        // A working card consumes Escape and Return.
        #expect(action(stroke(.escape, "\u{1B}"), overlay: true, working: true) == .swallow)
        #expect(action(stroke(.return, "\r"), overlay: true, working: true) == .swallow)
        // ⌘ shortcuts reach the menus either way, ⌘↩ and ⌘0 included.
        for working in [false, true] {
            #expect(action(stroke(nil, "s", cmd: true), overlay: true, working: working) == nil)
            #expect(action(stroke(.return, "\r", cmd: true), overlay: true, working: working) == nil)
            #expect(action(stroke(nil, "0", cmd: true), overlay: true, working: working) == nil)
        }
    }

    @Test func chapterKeysWithNoChapterSelectedAreNotConsumed() {
        let model = MultitrackEditorModel()
        model.savesReviews = false
        model.playsAudio = false
        model.transcribesInBackground = false
        let chapterActions: [EditorKeyAction] = [.acceptChapter, .rejectChapter, .nudgeChapter(-0.5), .nudgeChapter(0.5)]
        for action in chapterActions {
            #expect(!model.perform(action), "\(action)")
        }
        // These actions consume the key even with an empty selection.
        let consumedActions: [EditorKeyAction] = [.swallow, .dismissOverlay, .toggleSelectedEdit, .deleteSelected,
                                                  .judge(isFiller: true), .judge(isFiller: false), .revealSelected]
        for action in consumedActions {
            #expect(model.perform(action), "\(action)")
        }
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("editor-key-map-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// An editor with two 20 s tone tracks loaded (nothing saved, no audio played).
    private func loadedModel(_ dir: URL) async throws -> MultitrackEditorModel {
        let rate = 8000.0
        let tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        let model = MultitrackEditorModel()
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        model.undoManager = nil
        model.importTracks([a, b], restore: false)
        for _ in 0..<200 where model.status != .ready {
            if case .failed(let message) = model.status {
                Issue.record("import failed: \(message)")
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
        return model
    }

    @Test(.timeLimit(.minutes(1))) func chapterAndTrackKeysActOnTheEditor() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)

        #expect(model.perform(.addChapter))
        let id = try #require(model.selectedChapterID)
        let before = try #require(model.selectedChapter)
        #expect(model.perform(.nudgeChapter(0.5)))
        let after = try #require(model.plan?.chapters.first { $0.id == id })
        #expect(after.anchorFrame > before.anchorFrame)

        #expect(model.perform(.toggleMute(track: 1)))
        #expect(model.muteB && !model.muteA)
        #expect(model.perform(.toggleSolo(track: 0)))
        #expect(model.soloA && !model.soloB)
    }

    #if os(macOS)
    @Test func keyDownEventsBecomeStrokesByKeyCode() throws {
        _ = NSApplication.shared
        func event(_ code: UInt16, _ characters: String, ignoring: String? = nil,
                   flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                          windowNumber: 0, context: nil, characters: characters,
                                          charactersIgnoringModifiers: ignoring ?? characters, isARepeat: false, keyCode: code))
        }
        let named: [(UInt16, String, EditorKeyStroke.Key)] = [
            (49, " ", .space), (125, "\u{F701}", .down), (126, "\u{F700}", .up), (123, "\u{F702}", .left),
            (124, "\u{F703}", .right), (36, "\r", .return), (76, "\u{3}", .return), (51, "\u{7F}", .delete),
            (117, "\u{F728}", .delete), (53, "\u{1B}", .escape),
        ]
        for (code, chars, key) in named {
            let s = MultitrackEditorView.keyStroke(try event(code, chars))
            #expect(s == EditorKeyStroke(key: key, characters: chars, charactersIgnoringModifiers: chars), "key code \(code)")
        }
        // Other key codes leave just the character fields.
        let letter = MultitrackEditorView.keyStroke(try event(38, "j"))
        #expect(letter == EditorKeyStroke(characters: "j", charactersIgnoringModifiers: "j"))
        // The four editor modifier flags come through. Function and numeric pad are dropped.
        let nudge = MultitrackEditorView.keyStroke(try event(124, "\u{F703}", flags: [.command, .option, .function, .numericPad]))
        #expect(nudge == EditorKeyStroke(key: .right, characters: "\u{F703}", charactersIgnoringModifiers: "\u{F703}",
                                         command: true, option: true))
        let solo = MultitrackEditorView.keyStroke(try event(18, "!", ignoring: "!", flags: [.shift, .control]))
        #expect(solo.shift && solo.control && !solo.command && !solo.option && solo.characters == "!")
        // ⌥P types Pop from its unmodified letter. ⌘Enter accepts like ⌘Return.
        let optionP = MultitrackEditorView.keyStroke(try event(35, "π", ignoring: "p", flags: .option))
        #expect(action(optionP) == .typeSelection(.pop))
        let commandEnter = MultitrackEditorView.keyStroke(try event(76, "\u{3}", flags: .command))
        #expect(action(commandEnter) == .acceptChapter)
    }
    #endif
}
