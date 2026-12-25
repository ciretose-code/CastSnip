//
//  EditRowSwipeTests.swift
//  CastSnipTests
//
//  Horizontal swipes and Pencil double-taps give the same verdicts as the editor keys.
//  Each verdict is one undo step.
//

import CoreGraphics
import Foundation
import Testing
#if os(iOS)
import UIKit
#endif
@_spi(Testing) import AutoEditKit
@testable import CastSnip

@MainActor
struct EditRowSwipeTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("edit-swipe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func freshDefaults() throws -> UserDefaults {
        let name = "EditRowSwipeTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// Loads two 20-second tone tracks with review saving, transcription and playback disabled.
    private func loadedModel(_ dir: URL, settings: AutoEditSettingsStore, listDefaults: UserDefaults?) async throws -> MultitrackEditorModel {
        let rate = 8000.0
        let tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        let model = MultitrackEditorModel(settings: settings, listDefaults: listDefaults)
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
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

    /// A half-second proposal on track A, unchecked and undecided.
    private func proposed(_ model: MultitrackEditorModel, at start: Double) -> ReviewEdit {
        let end = start + 0.5
        return ReviewEdit(FillerProposal(track: 0, score: 0.9, detectedStartSec: start, detectedEndSec: end,
                                         coreStartSec: start, coreEndSec: end, startSec: start, endSec: end,
                                         startFrame: model.frame(start), endFrame: model.frame(end), fadeFrames: 0,
                                         sampleRate: model.rate, context: "isolated", role: "speaker",
                                         otherSpeechFraction: 0, flags: [], tier: .review, isEnabled: false))
    }

    private func listed(_ model: MultitrackEditorModel, at start: Double) -> ReviewEdit {
        ReviewEdit(kind: .filler, scope: .track(0), startFrame: model.frame(start),
                   endFrame: model.frame(start + 0.5), fadeFrames: 0, isEnabled: true)
    }

    private func label(_ model: MultitrackEditorModel, _ id: UUID) -> String? {
        model.plan.flatMap { ReviewLog(plan: $0, app: "test", exported: false).records.first { $0.id == id }?.label }
    }

    /// Starts with a fresh undo stack and leaves the next edit unauditioned after a verdict.
    private func editor(_ dir: URL, listDefaults: UserDefaults? = nil, _ make: (MultitrackEditorModel) -> [ReviewEdit]) async throws
        -> (MultitrackEditorModel, UndoManager, [ReviewEdit]) {
        let settings = AutoEditSettingsStore(defaults: try freshDefaults())
        settings.autoPlayOnJump = false
        let model = try await loadedModel(dir, settings: settings, listDefaults: listDefaults)
        var plan = try #require(model.plan)
        let edits = make(model)
        plan.edits = edits
        model.editsChanged(plan, actionName: "Add Edits")
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        return (model, undo, edits)
    }

    /// Runs one action that registers undo as one undo step. An empty group still counts for
    /// `canUndo`, so calls expected to do nothing run outside it.
    private func step(_ undo: UndoManager, _ action: () -> Void) {
        undo.beginUndoGrouping()
        action()
        undo.endUndoGrouping()
    }

    @Test func dragReadsAsASwipeOnlyWhenClearlyHorizontal() {
        let fast = CGSize(width: 300, height: 0)
        #expect(EditRowSwipe.read(.init(width: 10, height: 0), velocity: fast) == .swipe)
        #expect(EditRowSwipe.read(.init(width: -10, height: 0), velocity: .init(width: -300, height: 0)) == .swipe)
        #expect(EditRowSwipe.read(.init(width: 0, height: 10), velocity: .init(width: 0, height: 300)) == .scroll)
        #expect(EditRowSwipe.read(.init(width: 0, height: -40), velocity: .init(width: 0, height: -300)) == .scroll)
        #expect(EditRowSwipe.read(.init(width: 20, height: 10), velocity: fast) == .scroll) // Exactly twice is still a scroll.
        #expect(EditRowSwipe.read(.init(width: 21, height: 10), velocity: .init(width: 300, height: 100)) == .swipe)
        #expect(EditRowSwipe.read(.init(width: 8.5, height: 8.5), velocity: fast) == .scroll)
        // A drag that starts across and turns up or down scrolls the list.
        #expect(EditRowSwipe.read(.init(width: 30, height: 0), velocity: .init(width: 100, height: 400)) == .scroll)
        // A finger that paused after moving across still swipes. No movement scrolls.
        #expect(EditRowSwipe.read(.init(width: 30, height: 0), velocity: .zero) == .swipe)
        #expect(EditRowSwipe.read(.zero, velocity: .zero) == .scroll)
    }

    @Test func releasedSwipeGivesYesRightAndNoLeftPastTheThreshold() throws {
        let swipe = EditRowSwipe.read(.init(width: 12, height: 0), velocity: .zero)
        try #require(swipe == .swipe)
        #expect(swipe.verdict(.init(width: 120, height: 0)) == true)
        #expect(swipe.verdict(.init(width: -120, height: 0)) == false)
        #expect(swipe.verdict(.init(width: 119.9, height: 0)) == nil)
        #expect(swipe.verdict(.init(width: -119.9, height: 0)) == nil)
        // Drift that stays more across than down keeps the verdict.
        #expect(swipe.verdict(.init(width: 120, height: 60)) == true)
        // A drag that ended more up or down than across springs back.
        #expect(swipe.verdict(.init(width: 150, height: 160)) == nil)
        #expect(swipe.verdict(.init(width: -150, height: -151)) == nil)
        #expect(swipe.verdict(.init(width: 150, height: 150)) == nil)
        #expect(swipe.verdict(.init(width: 150, height: 149)) == true)
        #expect(EditRowSwipe.scroll.verdict(.init(width: 200, height: 0)) == nil)
    }

    @Test func swipeHintUsesThePanelButtonVerbs() throws {
        let cases: [(ReviewEdit.Kind, String, String)] = [
            (.filler, "Filler", "Not a Filler"),
            (.flaggedWord, "Mute", "Fine"),
            (.falseStart, "Remove", "Keep"),
            (.repeatPhrase, "Remove", "Keep"),
            (.restart, "Remove", "Keep"),
            (.editCue, "Remove", "Keep"),
            (.contentTrim, "Remove", "Keep"),
            (.pop, "Filler", "Not a Filler"),
        ]
        for (kind, yes, no) in cases {
            let edit = ReviewEdit(kind: kind, scope: .track(0), startFrame: 100, endFrame: 200, fadeFrames: 0, isEnabled: true)
            try #require(!edit.isDetectedClick)
            let verbs = EditRowSwipe.verbs(for: edit)
            #expect(verbs.yes == yes)
            #expect(verbs.no == no)
        }

        var click = proposed(MultitrackEditorModel(), at: 1)
        click.kind = .pop
        click.proposal?.kind = ReviewEdit.Kind.pop.rawValue
        click.proposal?.modelID = ClickDetector.modelID
        try #require(click.isDetectedClick)
        let verbs = EditRowSwipe.verbs(for: click)
        #expect(verbs.yes == "Mute Click")
        #expect(verbs.no == "Keep Audio")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func swipeJudgesTheRowLikeTheKeyAsOneUndoStep(isFiller: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, undo, edits) = try await editor(dir) { [proposed($0, at: 1), proposed($0, at: 5)] }
        let first = edits[0], second = edits[1]
        model.selectedEditID = nil
        let before = try #require(model.plan)
        try #require(label(model, first.id) == "unreviewed")
        try #require(model.visibleEdits.map { $0.id } == [first.id, second.id])
        try #require(!undo.canUndo)

        step(undo) {
            let translation = CGSize(width: isFiller ? 150 : -150, height: 4)
            #expect(EditRowSwipe.swipe.commit(translation, edit: first.id, in: model) == isFiller)
        }
        let judged = try #require(model.plan?.edits.first { $0.id == first.id })
        #expect(judged.decision == (isFiller ? .accepted : .rejected))
        #expect(judged.isEnabled == isFiller)
        #expect(label(model, first.id) == (isFiller ? "positive" : "negative"))
        #expect(undo.undoActionName == (isFiller ? "Mark Filler" : "Mark Not a Filler"))
        #expect(model.selectedEditID == second.id) // Advances as Y and N do.

        undo.undo()
        #expect(model.plan?.edits == before.edits)
        #expect(label(model, first.id) == "unreviewed")
        #expect(!undo.canUndo) // One verdict took one undo step.
    }

    @Test(.timeLimit(.minutes(1))) func swipeOnAnUnselectedRowMovesOnAsTheKeyDoesWithItSelected() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "edit-swipe-hide-reviewed-\(UUID().uuidString)"
        let listDefaults = try #require(UserDefaults(suiteName: suite))
        defer { listDefaults.removePersistentDomain(forName: suite) }
        let (model, undo, edits) = try await editor(dir, listDefaults: listDefaults) {
            [listed($0, at: 1), listed($0, at: 5), listed($0, at: 7), listed($0, at: 15)]
        }
        let a = edits[0], c = edits[1], f = edits[2], g = edits[3]
        model.hideReviewed = true
        model.select(a.id, audition: false)
        model.playhead = 14
        try #require(model.hideReviewed)
        try #require(model.selectedEditID == a.id)
        try #require(model.visibleEdits.map { $0.id } == [a.id, c.id, f.id, g.id])
        try #require(model.neighbour(of: nil, offset: 1) == g.id)

        step(undo) {
            #expect(EditRowSwipe.swipe.commit(.init(width: 150, height: 0), edit: c.id, in: model) == true)
        }
        let judged = try #require(model.plan?.edits.first { $0.id == c.id })
        #expect(judged.decision == .accepted)
        // Judging an unselected row would hide it and advance from the playhead to the last row.
        #expect(model.selectedEditID == f.id)
        #expect(model.visibleEdits.map { $0.id } == [a.id, f.id, g.id])
    }

    @Test(.timeLimit(.minutes(1))) func swipeDoesNothingWhileBusyShortOrNotHorizontal() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, undo, edits) = try await editor(dir) { [proposed($0, at: 1), proposed($0, at: 5)] }
        undo.groupsByEvent = true
        let first = edits[0]
        model.select(first.id, audition: false)
        let before = try #require(model.plan)
        try #require(label(model, first.id) == "unreviewed")
        try #require(model.selectedEditID == first.id)
        try #require(!undo.canUndo)

        model.status = .busy("Testing")
        try #require(model.isBusy)
        #expect(EditRowSwipe.swipe.commit(.init(width: 200, height: 0), edit: first.id, in: model) == nil)
        #expect(model.plan?.edits == before.edits)
        #expect(model.selectedEditID == first.id)
        #expect(!undo.canUndo)

        model.status = .ready
        try #require(model.acceptsTouchVerdict)
        #expect(EditRowSwipe.swipe.commit(.init(width: 119, height: 0), edit: first.id, in: model) == nil)
        #expect(EditRowSwipe.scroll.commit(.init(width: 200, height: 0), edit: first.id, in: model) == nil)
        #expect(EditRowSwipe.swipe.commit(.init(width: 200, height: 210), edit: first.id, in: model) == nil)
        #expect(model.plan?.edits == before.edits)
        #expect(model.selectedEditID == first.id)
        #expect(!undo.canUndo)
    }

    @Test(.timeLimit(.minutes(1))) func touchVerdictsWaitWhileACardIsUp() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, undo, edits) = try await editor(dir) { [proposed($0, at: 1), proposed($0, at: 5)] }
        undo.groupsByEvent = true
        let first = edits[0]
        let translation = CGSize(width: 200, height: 0)
        model.select(first.id, audition: false)
        let before = try #require(model.plan)
        try #require(model.acceptsTouchVerdict)
        try #require(model.selectedEdit?.id == first.id)
        try #require(EditRowSwipe.swipe.verdict(translation) == true)
        try #require(!undo.canUndo)
        #expect(!MultitrackEditorModel().acceptsTouchVerdict) // No plan.

        model.showsShortcuts = true
        #expect(!model.acceptsTouchVerdict)
        #expect(EditRowSwipe.swipe.commit(translation, edit: first.id, in: model) == nil)
        #expect(!model.pencilDoubleTapped())
        model.showsShortcuts = false

        struct Stopped: Error {}
        model.run("Finding chapters…", actionName: "Find Chapters", chapterFind: true) { _, _ in throw Stopped() }
        for _ in 0..<200 where model.isBusy { try await Task.sleep(nanoseconds: 50_000_000) }
        try #require(!model.isBusy)
        try #require(model.chapterFindRun != nil) // The failed card is still up.
        #expect(!model.acceptsTouchVerdict)
        #expect(EditRowSwipe.swipe.commit(translation, edit: first.id, in: model) == nil)
        #expect(!model.pencilDoubleTapped())
        #expect(model.plan?.edits == before.edits)
        #expect(model.selectedEditID == first.id)
        #expect(!undo.canUndo)

        model.dismissChapterFindOverlay()
        #expect(model.acceptsTouchVerdict)
        step(undo) { #expect(EditRowSwipe.swipe.commit(translation, edit: first.id, in: model) == true) }
        #expect(model.plan?.edits.first { $0.id == first.id }?.decision == .accepted)
    }

    @Test(.timeLimit(.minutes(1))) func touchVerdictsWaitForALaneDragToEnd() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, undo, edits) = try await editor(dir) { [proposed($0, at: 1), proposed($0, at: 5)] }
        undo.groupsByEvent = true
        let first = edits[0]
        let translation = CGSize(width: 200, height: 0)
        model.select(first.id, audition: false)
        let before = try #require(model.plan)
        try #require(!undo.canUndo)
        try #require(model.acceptsTouchVerdict)
        try #require(model.selectedEdit?.id == first.id)
        try #require(EditRowSwipe.swipe.verdict(translation) == true)

        try #require(model.beginDrag())
        try #require(model.isDragInProgress)
        #expect(!model.acceptsTouchVerdict)
        #expect(EditRowSwipe.swipe.commit(translation, edit: first.id, in: model) == nil)
        #expect(!model.pencilDoubleTapped())
        #expect(model.plan?.edits == before.edits)
        #expect(model.selectedEditID == first.id)
        #expect(!undo.canUndo)

        model.cancelDrag()
        #expect(!model.isDragInProgress)
        step(undo) { #expect(model.pencilDoubleTapped()) }
        let judged = try #require(model.plan?.edits.first { $0.id == first.id })
        #expect(judged.decision == .accepted)
    }

    @Test(.timeLimit(.minutes(1))) func pencilDoubleTapSaysYesToTheSelectedEditAsY() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, undo, edits) = try await editor(dir) { [proposed($0, at: 1), proposed($0, at: 5)] }
        let first = edits[0], second = edits[1]
        model.select(first.id, audition: false)
        let before = try #require(model.plan)
        try #require(label(model, first.id) == "unreviewed")
        try #require(model.selectedEditID == first.id)
        try #require(!undo.canUndo)

        step(undo) { #expect(model.pencilDoubleTapped()) }
        let judged = try #require(model.plan?.edits.first { $0.id == first.id })
        #expect(judged.decision == .accepted)
        #expect(judged.isEnabled)
        #expect(label(model, first.id) == "positive")
        #expect(undo.undoActionName == "Mark Filler")
        #expect(model.selectedEditID == second.id)

        undo.undo()
        #expect(model.plan?.edits == before.edits)
        #expect(!undo.canUndo)
    }

    @Test(.timeLimit(.minutes(1))) func pencilDoubleTapDoesNothingWithoutASelectionOrWhileBusy() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, undo, edits) = try await editor(dir) { [proposed($0, at: 1), proposed($0, at: 5)] }
        let first = edits[0]
        let before = try #require(model.plan)
        try #require(label(model, first.id) == "unreviewed")
        try #require(!undo.canUndo)

        model.selectedEditID = nil
        #expect(!model.pencilDoubleTapped())
        model.selectedEditID = UUID()
        try #require(model.selectedEdit == nil)
        #expect(!model.pencilDoubleTapped())

        model.select(first.id, audition: false)
        try #require(model.selectedEdit?.id == first.id)
        model.status = .busy("Testing")
        try #require(model.isBusy)
        #expect(!model.pencilDoubleTapped())

        model.status = .ready
        model.showsShortcuts = true
        #expect(!model.pencilDoubleTapped())
        #expect(model.plan?.edits == before.edits)
        #expect(model.selectedEditID == first.id)
        #expect(!undo.canUndo)
    }

    #if os(iOS)
    @Test func swipeHintShowsInFullByTheCommitDistance() throws {
        let traits = UITraitCollection(preferredContentSizeCategory: .large)
        let size = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits).pointSize
        let font = UIFont.systemFont(ofSize: size, weight: .semibold)
        let symbol = UIImage.SymbolConfiguration(font: font)
        let iconWidths = ["checkmark", "xmark"].compactMap { UIImage(systemName: $0, withConfiguration: symbol)?.size.width }
        let icon = try #require(iconWidths.max())
        let widths = ["Filler", "Not a Filler", "Mute", "Fine", "Remove", "Keep", "Mute Click", "Keep Audio"].map { verb in
            let text = ceil((verb as NSString).size(withAttributes: [.font: font]).width)
            return (verb: verb, width: icon + EditRowSwipe.hintSpacing + text + 2 * EditRowSwipe.hintPadding)
        }
        try #require(widths.contains { $0.width > 80 })
        for (verb, width) in widths {
            #expect(width <= EditRowSwipe.commitDistance, "\(verb)")
        }
    }

    @Test(.timeLimit(.minutes(1))) func pencilDoubleTapFollowsTheSystemSetting() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, undo, edits) = try await editor(dir) { [proposed($0, at: 1), proposed($0, at: 5)] }
        let first = edits[0]
        model.select(first.id, audition: false)
        let before = try #require(model.plan)
        try #require(label(model, first.id) == "unreviewed")
        try #require(model.selectedEdit?.id == first.id)

        let view = PencilDoubleTapView()
        view.model = model
        view.doubleTapped(preferred: .ignore)
        #expect(model.plan?.edits == before.edits)
        #expect(model.selectedEditID == first.id)
        #expect(!undo.canUndo)

        step(undo) { view.doubleTapped(preferred: .switchEraser) }
        let judged = try #require(model.plan?.edits.first { $0.id == first.id })
        #expect(judged.decision == .accepted)
    }
    #endif
}
