//
//  MuteSelectionGuidanceTests.swift
//  CastSnipTests
//
//  A drag selects both tracks only while it ends on the other lane.
//  Filler and Mute on that selection add the same filter to A and B as one undo step.
//  A cut is still one shared edit. Nothing is written to the review folder and no audio plays.
//  Option + a type letter mutes the selection as that type, or retypes the selected edit.
//  Find ▸ Clicks mutes each click on its own track as one undo step.
//

#if os(macOS)
import AppKit
#endif
import Foundation
import os
import Testing
@_spi(Testing) import AutoEditKit
@testable import CastSnip

@MainActor
struct MuteSelectionGuidanceTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mute-guidance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func freshDefaults() -> UserDefaults {
        let name = "MuteSelectionGuidanceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// An editor with two 20 s tone tracks loaded, optionally with a quiet span on B.
    private func loadedModel(_ dir: URL,
                             settings: AutoEditSettingsStore = .shared,
                             silenceOnB: Range<Double>? = nil) async throws -> (MultitrackEditorModel, UndoManager) {
        let rate = 8000.0
        let tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        let trackB = tone.enumerated().map { index, sample in
            silenceOnB?.contains(Double(index) / rate) == true ? Float(0) : sample * 0.5
        }
        try AutoEditSession.writeWAV(trackB, rate: rate, to: b)
        let model = MultitrackEditorModel(settings: settings)
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        model.importTracks([a, b], restore: false)
        for _ in 0..<200 where model.status != .ready {
            if case .failed(let m) = model.status { Issue.record("import failed: \(m)"); break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
        return (model, undo)
    }

    private func step(_ undo: UndoManager, _ action: () -> Void) {
        undo.beginUndoGrouping(); action(); undo.endUndoGrouping()
    }

    @Test func bothTracksOnlyWhileThePointerIsOnTheOtherLane() {
        let sel = MultitrackEditorModel.RangeSelection.self
        #expect(sel.draggingTrack(from: 0, pointerLane: 0) == 0)
        #expect(sel.draggingTrack(from: 1, pointerLane: 1) == 1)
        #expect(sel.draggingTrack(from: 0, pointerLane: 1) == nil)
        #expect(sel.draggingTrack(from: 1, pointerLane: 0) == nil)
        // Back on the lane the drag started on: that track only.
        #expect(sel.draggingTrack(from: 0, pointerLane: 0) == 0)
        // The ruler and the space outside the lanes are not the other track.
        #expect(sel.draggingTrack(from: 0, pointerLane: nil) == 0)
        // Option-drag and ruler-drag already span both, and stay both.
        #expect(sel.draggingTrack(from: nil, pointerLane: 0) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func bothTrackFilterMatchesOnAAndBAndUndoesAsOneStep() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, undo) = try await loadedModel(dir)
        let before = model.plan?.edits.count ?? 0

        model.rangeSelection = .init(track: nil, start: 2, end: 4)
        step(undo) { model.addManual(cut: false, kind: .filler) }

        let added = (model.plan?.edits ?? []).filter { $0.note == "added by you" }
        #expect(model.plan?.edits.count == before + 2)
        #expect(added.count == 2)
        #expect(added.allSatisfy { $0.kind == .filler && $0.isEnabled })
        #expect(Set(added.map(\.scope)) == [.track(0), .track(1)])
        #expect(added[0].startFrame == added[1].startFrame)
        #expect(added[0].endFrame == added[1].endFrame)
        #expect(added[0].fadeFrames == added[1].fadeFrames)
        #expect(model.rangeSelection == nil)
        #expect(!model.summary.contains("Drag on one track to mute"))

        let log = ReviewLog(plan: try #require(model.plan), app: "CastSnip", exported: false)
        let labels = log.records.filter { added.map(\.id).contains($0.id) }
        #expect(labels.map(\.label) == ["user_mute", "user_mute"])
        #expect(Set(labels.compactMap(\.track)) == [0, 1])
        #expect(labels.allSatisfy { $0.kind == "filler" && $0.muteBoth == nil })

        undo.undo()
        #expect(model.plan?.edits.count == before)

        model.rangeSelection = .init(track: 1, start: 6, end: 7)
        step(undo) { model.addManual(cut: false) }
        let one = (model.plan?.edits ?? []).filter { $0.note == "added by you" }
        #expect(one.map(\.scope) == [.track(1)])
        #expect(one.map(\.kind) == [.manual])

        model.rangeSelection = .init(track: nil, start: 8, end: 9)
        step(undo) { model.addManual(cut: true) }
        let cut = (model.plan?.edits ?? []).filter { $0.note == "added by you" && $0.kind == .manual && $0.startFrame != one[0].startFrame }
        #expect(cut.map(\.scope) == [.both])
    }

    @Test func typeKeysCoverTheMuteAsKindsOnce() {
        let keys = MultitrackEditorModel.muteAsKeys
        #expect(Set(keys.keys) == Set(MultitrackEditorModel.muteAsKinds))
        #expect(Set(keys.values).count == keys.count)
        #expect(MultitrackEditorModel.muteAsKind(forKey: "f") == .filler)
        #expect(MultitrackEditorModel.muteAsKind(forKey: "n") == .noise)
        #expect(MultitrackEditorModel.muteAsKind(forKey: "c") == .cough)
        #expect(MultitrackEditorModel.muteAsKind(forKey: "p") == .pop)
        #expect(MultitrackEditorModel.muteAsKind(forKey: "P") == .pop)
        #expect(MultitrackEditorModel.muteAsKind(forKey: "m") == .manual)
        #expect(MultitrackEditorModel.muteAsKind(forKey: "x") == nil)
        #expect(MultitrackEditorModel.muteAsKind(forKey: "") == nil)
    }

    @Test func typeKeysAreDocumented() throws {
        let text = KeyboardShortcutsHelp.text
        let rows = ShortcutCatalog.groups.flatMap(\.rows)
        for (kind, key) in MultitrackEditorModel.muteAsKeys {
            let row = try #require(rows.first { $0.check?.action == .typeSelection(kind) })
            #expect(row.label.replacingOccurrences(of: " / ", with: "/") == kind.title)
            #expect(text.contains("⌥\(key.uppercased())     \(row.label)"))
        }
    }

    #if os(macOS)
    @Test func optionPOnlyDispatchesFromTheEditorWindow() throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 100, height: 100)
        let editor = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let settings = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let monitor = MultitrackEditorView.KeyMonitor.MonitorView()
        editor.contentView = monitor
        defer { editor.contentView = nil }

        var dispatchCount = 0
        monitor.handleKey = { _ in
            dispatchCount += 1
            return true
        }

        let optionP = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .option, timestamp: 0,
            windowNumber: 0, context: nil, characters: "π",
            charactersIgnoringModifiers: "p", isARepeat: false, keyCode: 35))

        #expect(!monitor.dispatch(optionP, from: settings))
        #expect(!monitor.dispatch(optionP, from: nil))
        #expect(dispatchCount == 0)

        #expect(monitor.dispatch(optionP, from: editor))
        #expect(dispatchCount == 1)
    }
    #endif

    @Test(.timeLimit(.minutes(1))) func typeKeyMutesTheSelectionOrRetypesTheSelectedEdit() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        model.undoManager = nil   // these actions are not wrapped in undo groups
        let before = model.plan?.edits.count ?? 0

        // ⌥P on a dragged range creates and selects a pop mute on that track.
        model.rangeSelection = .init(track: 1, start: 2, end: 2.3)
        model.typeSelection(as: .pop)
        let pop = try #require(model.selectedEdit)
        #expect(pop.kind == .pop)
        #expect(pop.scope == .track(1))
        #expect(pop.isEnabled)
        #expect(model.rangeSelection == nil)
        #expect(model.plan?.edits.count == before + 1)

        // F then ⌥C changes the filler to a cough while keeping its identity and bounds.
        model.rangeSelection = .init(track: 0, start: 5, end: 5.4)
        model.addManual(cut: false, kind: .filler)
        let filler = try #require(model.selectedEdit)
        model.typeSelection(as: .cough)
        let cough = try #require(model.selectedEdit)
        #expect(cough.id == filler.id)
        #expect(cough.kind == .cough)
        #expect(cough.scope == filler.scope)
        #expect(cough.startFrame == filler.startFrame && cough.endFrame == filler.endFrame)
        #expect(cough.isEnabled == filler.isEnabled)
        #expect(model.visibleEdits.contains { $0.id == cough.id })
        #expect(model.plan?.edits.count == before + 2)

        // A range takes priority over the selected edit, as in the side panel.
        model.rangeSelection = .init(track: 0, start: 8, end: 8.5)
        model.typeSelection(as: .noise)
        #expect(model.plan?.edits.first { $0.id == filler.id }?.kind == .cough)
        #expect(model.selectedEdit?.kind == .noise)
        #expect(model.plan?.edits.count == before + 3)

        // A range across both tracks mutes A and B as that type, like F or M.
        model.rangeSelection = .init(track: nil, start: 10, end: 11)
        model.typeSelection(as: .pop)
        let pops = (model.plan?.edits ?? []).filter { $0.kind == .pop && $0.startFrame == model.frame(10) }
        #expect(Set(pops.map(\.scope)) == [.track(0), .track(1)])
        #expect(model.plan?.edits.count == before + 5)

        // With nothing selected, the edits stay the same.
        model.rangeSelection = nil
        model.selectedEditID = nil
        let unchanged = model.plan?.edits
        model.typeSelection(as: .pop)
        #expect(model.plan?.edits == unchanged)
    }

    @Test(.timeLimit(.minutes(1))) func addingOrRetypingAnEditLeavesHiddenTypesHidden() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        model.undoManager = nil   // these actions are not wrapped in undo groups
        model.kindFilter.remove(.filler)
        model.kindFilter.remove(.cough)
        model.showDisabled = false
        let chips = model.kindFilter

        // F with Fillers hidden: the chip stays off and the new filler is listed while selected.
        model.rangeSelection = .init(track: 0, start: 5, end: 5.4)
        model.addManual(cut: false, kind: .filler)
        let filler = try #require(model.selectedEdit)
        #expect(filler.kind == .filler)
        #expect(model.kindFilter == chips)
        #expect(model.visibleEdits.contains { $0.id == filler.id })
        #expect(model.showsEdit(filler))

        // ⌥C retypes it with Coughs hidden: neither chip turns on, and it stays listed while selected.
        model.typeSelection(as: .cough)
        let cough = try #require(model.selectedEdit)
        #expect(cough.id == filler.id && cough.kind == .cough)
        #expect(cough.isEnabled)
        #expect(model.kindFilter == chips)
        #expect(!model.kindFilter.contains(.filler) && !model.kindFilter.contains(.cough))
        #expect(model.visibleEdits.contains { $0.id == cough.id })

        // The hidden type removes the cough from the list when deselected, even while it is applied.
        model.selectedEditID = nil
        #expect(model.plan?.edits.first { $0.id == cough.id }?.isEnabled == true)
        #expect(!model.visibleEdits.contains { $0.id == cough.id })
        #expect(!model.showsEdit(cough))

        // Selecting it again lists it again. Skipped, it stays listed while selected.
        model.select(cough.id, audition: false)
        #expect(model.visibleEdits.contains { $0.id == cough.id })
        model.toggle(cough.id)
        #expect(model.selectedEdit?.id == cough.id)
        #expect(model.selectedEdit?.isEnabled == false)
        #expect(model.visibleEdits.contains { $0.id == cough.id })

        // A chip that was on stays on, and moving the selection to another edit hides the skipped cough.
        model.rangeSelection = .init(track: 1, start: 8, end: 8.5)
        model.addManual(cut: false, kind: .pop)
        let pop = try #require(model.selectedEdit)
        #expect(model.kindFilter == chips)
        #expect(model.kindFilter.contains(.pop))
        #expect(model.visibleEdits.contains { $0.id == pop.id })
        #expect(!model.visibleEdits.contains { $0.id == cough.id })
        #expect(!model.showsEdit(cough))

        // Clearing the selection keeps it hidden.
        model.selectedEditID = nil
        #expect(!model.visibleEdits.contains { $0.id == cough.id })
        #expect(model.visibleEdits.contains { $0.id == pop.id })
    }

    @Test(.timeLimit(.minutes(1))) func rejectingAHiddenTypeEditMovesOnWithoutReplayingIt() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.autoPlayOnJump = true
        let (model, _) = try await loadedModel(dir, settings: settings)
        model.undoManager = nil   // these actions are not wrapped in undo groups
        model.kindFilter.remove(.cough)
        let chips = model.kindFilter
        func auditioned(_ id: UUID) -> Bool { model.plan?.edits.first { $0.id == id }?.auditioned == true }

        model.rangeSelection = .init(track: 0, start: 4, end: 4.5)
        model.addManual(cut: false, kind: .pop)
        let pop = try #require(model.selectedEditID)
        model.rangeSelection = .init(track: 0, start: 10, end: 10.5)
        model.addManual(cut: false, kind: .cough)
        let cough = try #require(model.selectedEditID)
        try #require(model.visibleEdits.last?.id == cough, "the hidden cough is listed last only because it is selected")

        // With no eligible edit ahead, N clears the selection without starting an audition.
        model.judge(cough, isFiller: false)
        #expect(model.plan?.edits.first { $0.id == cough }?.isEnabled == false)
        #expect(model.selectedEditID == nil)
        #expect(!auditioned(cough), "the rejected edit is not played again")
        #expect(!auditioned(pop), "the selection does not move back to an earlier edit")
        #expect(!model.visibleEdits.contains { $0.id == cough })
        #expect(model.kindFilter == chips)

        // With an eligible edit ahead, N selects and auditions it.
        model.rangeSelection = .init(track: 1, start: 15, end: 15.5)
        model.addManual(cut: false, kind: .pop)
        let later = try #require(model.selectedEditID)
        model.select(cough, audition: false)
        model.judge(cough, isFiller: false)
        #expect(model.selectedEditID == later)
        #expect(auditioned(later))
        #expect(!auditioned(cough))
        #expect(model.kindFilter == chips)
    }

    @Test(.timeLimit(.minutes(1))) func rejectingTheLastVisibleEditClearsSelectionWithShowSkippedOn() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.autoPlayOnJump = true
        let (model, _) = try await loadedModel(dir, settings: settings)
        model.undoManager = nil
        model.showDisabled = true

        model.rangeSelection = .init(track: 0, start: 4, end: 4.5)
        model.addManual(cut: false, kind: .pop)
        let id = try #require(model.selectedEditID)
        try #require(model.kindFilter.contains(.pop))
        try #require(model.visibleEdits.map { $0.id } == [id])

        model.judge(id, isFiller: false)

        #expect(model.selectedEditID == nil)
        let skipped = try #require(model.visibleEdits.first { $0.id == id })
        #expect(!skipped.isEnabled)
        #expect(!skipped.auditioned)
    }

    @Test(.timeLimit(.minutes(1))) func rejectingAHiddenContentEditCancelsItsPendingPreview() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.autoPlayOnJump = true
        let (model, _) = try await loadedModel(dir, settings: settings)
        model.undoManager = nil
        model.showDisabled = true
        model.kindFilter.remove(.restart)
        model.rangeSelection = .init(track: 0, start: 4, end: 5)
        model.addManual(cut: true, kind: .restart)
        let id = try #require(model.selectedEditID)
        try #require(model.visibleEdits.map { $0.id } == [id])

        let player = try #require(model.player)
        let installedPlans = OSAllocatedUnfairLock(initialState: [EditPlan]())
        player.setPlanUpdateObserver { plan in installedPlans.withLock { $0.append(plan) } }

        model.auditionSelected(original: false)
        let pending = try #require(model.acrossCutTask)
        // The preview completes on the main actor, so the verdict runs first.
        model.judge(id, isFiller: false)

        #expect(model.selectedEditID == nil)
        #expect(pending.isCancelled)
        #expect(model.acrossCutTask == nil)
        await pending.value

        let plans = installedPlans.withLock { $0 }
        try #require(plans.count == 1, "only the verdict's plan was installed")
        #expect(plans.first?.edits.first { $0.id == id }?.isEnabled == false)
    }

    @Test(.timeLimit(.minutes(1))) func selectedDetectionStaysListedWhenAlreadySilentEditsAreHidden() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        model.undoManager = nil
        var plan = try #require(model.plan)
        let detection = ReviewEdit(FillerProposal(track: 0, score: 0.9, detectedStartSec: 1, detectedEndSec: 2,
                                                  coreStartSec: 1, coreEndSec: 2, startSec: 1, endSec: 2,
                                                  startFrame: model.frame(1), endFrame: model.frame(2), fadeFrames: 0,
                                                  sampleRate: model.rate, context: "isolated", role: "speaker",
                                                  otherSpeechFraction: 0, flags: [], tier: .review, isEnabled: true))
        plan.edits = [detection]
        plan.silenceMutes = [Mute(track: 0, startFrame: detection.startFrame, endFrame: detection.endFrame,
                                  fadeFrames: 0, kind: "silence")]
        model.editsChanged(plan, actionName: "Add Detection")
        #expect(model.isAlreadySilent(detection))

        model.showAlreadySilent = true
        #expect(model.visibleEdits.contains { $0.id == detection.id })
        model.selectedEditID = detection.id
        model.showAlreadySilent = false
        #expect(model.visibleEdits.contains { $0.id == detection.id })

        model.selectedEditID = nil
        #expect(!model.visibleEdits.contains { $0.id == detection.id })
    }

    /// A one-second filler suggestion on track A, as the detector makes it.
    private func suggestedFiller(_ model: MultitrackEditorModel, at start: Double, enabled: Bool) -> ReviewEdit {
        ReviewEdit(FillerProposal(track: 0, score: 0.9, detectedStartSec: start, detectedEndSec: start + 1,
                                  coreStartSec: start, coreEndSec: start + 1, startSec: start, endSec: start + 1,
                                  startFrame: model.frame(start), endFrame: model.frame(start + 1), fadeFrames: 80,
                                  sampleRate: model.rate, context: "isolated", role: "speaker",
                                  otherSpeechFraction: 0, flags: [], tier: enabled ? .auto : .review, isEnabled: enabled))
    }

    @Test(.timeLimit(.minutes(1))) func suggestedMuteReviewsReachTheExportAndTheSavedReview() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.tightenOnExport = false
        settings.autoPlayOnJump = false
        let (model, undo) = try await loadedModel(dir, settings: settings)
        let accepted = suggestedFiller(model, at: 2, enabled: false)
        let dismissed = suggestedFiller(model, at: 5, enabled: true)
        let relabeled = suggestedFiller(model, at: 8, enabled: true)
        let untouched = suggestedFiller(model, at: 11, enabled: false)
        var plan = try #require(model.plan)
        plan.edits = [accepted, dismissed, relabeled, untouched]
        step(undo) { model.editsChanged(plan, actionName: "Add Suggestions") }
        try #require(model.plan?.edits.map { $0.isEnabled } == [false, true, true, false])
        try #require(model.plan?.edits.allSatisfy { $0.proposal != nil && $0.kind == .filler && $0.scope == .track(0) && $0.decision == nil } == true)
        #expect(!model.acceptingSuggestedMuteWouldCut(accepted))

        step(undo) { model.judge(accepted.id, isFiller: true) }
        #expect(undo.undoActionName == "Mute Audio")
        step(undo) { model.judge(dismissed.id, isFiller: false) }
        #expect(undo.undoActionName == "Keep Audio")

        // A new label alone leaves the mute, its range and the suggestion as they were.
        step(undo) { model.setKind(relabeled.id, .cough) }
        var cough = relabeled
        cough.kind = .cough
        #expect(model.plan?.edits.first { $0.id == relabeled.id } == cough)
        step(undo) { model.judge(relabeled.id, isFiller: true) }
        #expect(undo.undoActionName == "Mute Audio")

        let out = dir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var report: AutoEditSession.RenderReport?
        model.export(.twoTracks(directory: out)) { report = $0 }
        for _ in 0..<200 where model.status != .ready { try await Task.sleep(nanoseconds: 50_000_000) }
        try #require(model.status == .ready)
        let rendered = try #require(report)
        let trackA = try #require(rendered.files.first)
        let samples = try AudioIO.decodeMono(URL(fileURLWithPath: trackA)).samples
        try #require(samples.count == Int(plan.totalFrames))
        func peak(_ e: ReviewEdit) -> Float {
            samples[Int(e.startFrame + e.fadeFrames)..<Int(e.endFrame - e.fadeFrames)].map(abs).max() ?? 0
        }
        #expect(peak(accepted) == 0)
        #expect(peak(dismissed) > 0.01)
        #expect(peak(relabeled) == 0)
        #expect(peak(untouched) > 0.01)

        let log = try ReviewLog.read(out.appendingPathComponent(ReviewLog.fileName(for: plan.sources)))
        func record(_ e: ReviewEdit) throws -> ReviewLog.Record { try #require(log.records.first { $0.id == e.id }) }
        let yes = try record(accepted), no = try record(dismissed), other = try record(relabeled), open = try record(untouched)
        #expect(yes.label == "positive" && yes.kind == "filler" && yes.decision == "accepted" && yes.finalEnabled)
        #expect(no.label == "negative" && no.kind == "filler" && no.decision == "rejected" && !no.finalEnabled)
        #expect(other.label == "retagged" && other.kind == "cough" && other.decision == "accepted" && other.finalEnabled)
        #expect(open.label == "unreviewed" && open.kind == "filler" && open.decision == nil && !open.finalEnabled)
        #expect(yes.proposal == accepted.proposal)
        #expect(no.proposal == dismissed.proposal)
        #expect(other.proposal == relabeled.proposal, "the original suggestion is kept beside the new label")
        #expect(open.proposal == untouched.proposal)
        #expect(log.restoredEdits(sampleRate: plan.sampleRate).edits == model.plan?.edits)
    }

    @Test(.timeLimit(.minutes(1))) func acceptingASuggestedMuteOverAMutedTrackIsNamedACut() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.tightenOnExport = false
        settings.autoPlayOnJump = false
        let (model, undo) = try await loadedModel(dir, settings: settings)
        let filler = suggestedFiller(model, at: 2, enabled: false)
        var plan = try #require(model.plan)
        plan.edits = [filler]
        plan.silenceMutes = [Mute(track: 1, startFrame: model.frame(1), endFrame: model.frame(4), fadeFrames: 0, kind: "silence")]
        step(undo) { model.editsChanged(plan, actionName: "Add Suggestion") }
        try #require(model.plan?.edits == [filler])
        try #require(model.plan?.edits.first?.scope == .track(0))
        try #require(model.plan?.otherTrackMuted(for: filler) == true)
        try #require(!filler.isEnabled && MultitrackEditorModel.isSuggestedMute(filler))
        #expect(model.acceptingSuggestedMuteWouldCut(filler))

        step(undo) { model.judge(filler.id, isFiller: true) }
        let accepted = try #require(model.plan?.edits.first)
        #expect(accepted.scope == .both)
        #expect(undo.undoActionName == "Cut Edit")
        #expect(model.acceptingSuggestedMuteWouldCut(accepted))
        #expect(model.plan?.outputFrames == plan.totalFrames - (filler.endFrame - filler.startFrame))
        var proposal = try #require(filler.proposal)
        proposal.track = 0
        #expect(accepted.proposal == proposal)

        let out = dir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var report: AutoEditSession.RenderReport?
        model.export(.twoTracks(directory: out)) { report = $0 }
        for _ in 0..<200 where model.status != .ready { try await Task.sleep(nanoseconds: 50_000_000) }
        try #require(model.status == .ready)
        let rendered = try #require(report)
        let trackA = try #require(rendered.files.first)
        let samples = try AudioIO.decodeMono(URL(fileURLWithPath: trackA)).samples
        #expect(samples.count == Int(plan.totalFrames - (filler.endFrame - filler.startFrame)))
        let log = try ReviewLog.read(out.appendingPathComponent(ReviewLog.fileName(for: plan.sources)))
        let record = try #require(log.records.first { $0.id == filler.id })
        #expect(record.label == "positive" && record.decision == "accepted" && record.finalEnabled)
        #expect(record.track == nil && record.muteBoth == nil)
        #expect(record.proposal == proposal)
        #expect(log.restoredEdits(sampleRate: plan.sampleRate).edits.first == accepted)

        step(undo) { model.judge(filler.id, isFiller: false) }
        #expect(model.plan?.edits.first?.isEnabled == false)
        #expect(undo.undoActionName == "Keep Audio")
    }

    @Test(.timeLimit(.minutes(1))) func relabelingARestoredMutePreservesTheAudioAndUndo() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.autoPlayOnJump = false
        let (model, undo) = try await loadedModel(dir, settings: settings, silenceOnB: 1..<4)
        model.reviewsFolder = dir.appendingPathComponent("Reviews", isDirectory: true)
        model.savesReviews = true
        defer { model.savesReviews = false }

        do {
            undo.beginUndoGrouping()
            defer { undo.endUndoGrouping() }
            model.removeSilence()
            for _ in 0..<200 where model.status != .ready { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        try #require(model.status == .ready)
        let filler = suggestedFiller(model, at: 2, enabled: false)
        var plan = try #require(model.plan)
        try #require(plan.otherTrackMuted(for: filler))
        let silence = try #require(plan.silenceMutes.first { $0.track == 1 })

        // Shorten the silence before accepting the filler, so the filler stays a mute.
        model.selectedSilence = .init(track: silence.track, startFrame: silence.startFrame, endFrame: silence.endFrame)
        try #require(model.beginDrag())
        step(undo) {
            model.setSilenceBounds(start: 3.5)
            model.endSilenceDrag()
        }
        plan = try #require(model.plan)
        try #require(!plan.otherTrackMuted(for: filler))
        plan.edits = [filler]
        step(undo) { model.editsChanged(plan, actionName: "Add Suggestion") }
        step(undo) { model.judge(filler.id, isFiller: true) }
        let accepted = try #require(model.plan?.edits.first)
        try #require(accepted.scope == .track(0) && accepted.isEnabled && accepted.decision == .accepted)
        model.saveReviewNow()
        let reviewURL = try #require(model.reviewLogURL)

        // Restoring recomputes the original, longer Remove Silence span on B.
        model.importTracks(model.trackURLs, restore: true)
        for _ in 0..<200 where model.status != .ready { try await Task.sleep(nanoseconds: 50_000_000) }
        try #require(model.status == .ready)
        let restored = try #require(model.plan)
        try #require(restored.edits == [accepted])
        try #require(restored.otherTrackMuted(for: accepted))
        try #require(restored.outputFrames == restored.totalFrames)

        step(undo) { model.setKind(filler.id, .cough) }
        let relabeled = try #require(model.plan)
        var cough = accepted
        cough.kind = .cough
        #expect(relabeled.edits == [cough])
        #expect(relabeled.segments == restored.segments)
        #expect(relabeled.silenceMutes == restored.silenceMutes)
        #expect(undo.undoActionName == "Change Edit Type")

        undo.undo()
        #expect(model.plan?.edits == [accepted])
        #expect(model.plan?.segments == restored.segments)
        undo.redo()
        #expect(model.plan?.edits == [cough])
        #expect(model.plan?.segments == restored.segments)

        model.saveReviewNow()
        let log = try ReviewLog.read(reviewURL)
        let record = try #require(log.records.first { $0.id == filler.id })
        #expect(record.label == "retagged" && record.kind == "cough" && record.finalEnabled)
        #expect(record.track == 0 && record.proposal == accepted.proposal)
        #expect(log.restoredEdits(sampleRate: restored.sampleRate).edits == [cough])
    }

    @Test func onlyDetectorSuggestionsOfAMuteTypeAreSuggestedMutes() throws {
        let model = MultitrackEditorModel(settings: .shared)
        var edit = suggestedFiller(model, at: 2, enabled: true)
        try #require(edit.proposal != nil && !edit.isDetectedClick)
        for kind in ReviewEdit.Kind.allCases {
            edit.kind = kind
            #expect(MultitrackEditorModel.isSuggestedMute(edit) == MultitrackEditorModel.muteAsKinds.contains(kind), "\(kind)")
        }
        let added = ReviewEdit(kind: .cough, scope: .track(0), startFrame: 0, endFrame: 100, fadeFrames: 0, isEnabled: true)
        try #require(added.proposal == nil)
        #expect(!MultitrackEditorModel.isSuggestedMute(added), "a mute added by hand is not a suggestion")
    }

    @Test func footerNamesTheDragThenTheType() async throws {
        #expect(MultitrackEditorModel.selectionCaption(from: 214, to: 223, verb: "selecting") == "selecting 3:34-3:43, 9 seconds")
        #expect(MultitrackEditorModel.durationPhrase(1) == "1 second")
        #expect(MultitrackEditorModel.durationPhrase(0.4) == "0.4 seconds")

        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, undo) = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 13)
        #expect(model.pointerCaption == "selecting 0:04-0:13, 9 seconds")
        step(undo) { model.typeSelection(as: .contentTrim) }
        #expect(model.rangeSelection == nil)
        #expect(model.pointerCaption == "Content trim")
    }
}

/// Per-track gain has its own undo step, preserves the active preview, and is saved with the review.
@MainActor
struct TrackGainEditorTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mute-guidance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func freshDefaults() -> UserDefaults {
        let name = "MuteSelectionGuidanceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func step(_ undo: UndoManager, _ action: () -> Void) {
        undo.beginUndoGrouping()
        action()
        undo.endUndoGrouping()
    }

    /// An editor with two 20 s tone tracks loaded and audio output disabled.
    private func loadedModel(_ dir: URL, settings: AutoEditSettingsStore? = nil,
                             reviewsFolder: URL? = nil, restore: Bool? = false) async throws -> MultitrackEditorModel {
        let rate = 8000.0
        let tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        let model = MultitrackEditorModel()
        model.savesReviews = false
        if let settings { model.settings = settings }
        if let reviewsFolder {
            model.reviewsFolder = reviewsFolder
            model.savesReviews = true
        }
        model.transcribesInBackground = false
        model.playsAudio = false
        model.importTracks([a, b], restore: restore)
        try await waitReady(model)
        return model
    }

    private func waitReady(_ model: MultitrackEditorModel) async throws {
        for _ in 0..<200 where model.status != .ready {
            if case .failed(let m) = model.status { Issue.record("editor failed: \(m)"); break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
    }


    @Test(.timeLimit(.minutes(1))) func trackGainIsItsOwnUndoStep() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, settings: AutoEditSettingsStore(defaults: freshDefaults()))
        let plan = try #require(model.plan)
        try #require(plan.settings.levelTracks)
        let level = plan.trackGainDB
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo

        step(undo) {
            model.rangeSelection = .init(track: 0, start: 2, end: 4)
            model.addManual(cut: false)
        }
        let mute = try #require(model.plan?.edits.first)
        step(undo) { model.setTrackGain(0, dB: 6) }
        step(undo) { model.setTrackGain(1, dB: -3.4) }
        #expect(model.plan?.trackOffsetDB == [6, -3])
        #expect(abs(model.gainDB(0) - (level[0] + 6)) < 1e-9)
        #expect(model.plan?.trackGainDB == level)
        #expect(undo.undoActionName == "Change Track Gain")

        undo.undo()
        #expect(model.plan?.trackOffsetDB == [6, 0])
        #expect(model.plan?.edits.contains(mute) == true)
        undo.undo()
        #expect(model.plan?.trackOffsetDB == [0, 0])
        #expect(model.plan?.edits.contains(mute) == true)
        undo.redo()
        #expect(model.plan?.trackOffsetDB == [6, 0])

        step(undo) { model.setTrackGain(0, dB: 40) }
        #expect(model.offsetDB(0) == 24)
        model.status = .busy("Testing")
        model.setTrackGain(0, dB: 1)
        #expect(model.offsetDB(0) == 24)
        model.status = .ready
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func passKeepsTrackGainChangedByUndoOrRedo(redoing: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        step(undo) { model.setTrackGain(1, dB: -4) }
        step(undo) { model.setTrackGain(0, dB: 6) }
        if redoing { undo.undo() }

        let (passRelease, releasePass) = AsyncStream<Void>.makeStream()
        defer { releasePass.finish() }
        let gap = Gap(atFrame: model.frame(5), lengthFrames: model.frame(2))
        model.run("Running pass…", actionName: "Run Pass") { _, plan in
            var release = passRelease.makeAsyncIterator()
            _ = await release.next()
            var result = plan
            result.gaps.append(gap)
            result.updateSegments()
            return result
        }
        try #require(model.isBusy)
        if redoing { undo.redo() } else { undo.undo() }
        let offsets: [Double] = [redoing ? 6 : 0, -4]
        #expect(model.plan?.trackOffsetDB == offsets)

        undo.beginUndoGrouping()
        defer { undo.endUndoGrouping() }
        releasePass.finish()
        try await waitReady(model)

        #expect(model.plan?.gaps == [gap])
        #expect(model.plan?.trackOffsetDB == offsets)
    }

    @Test(.timeLimit(.minutes(1))) func trackGainDuringAPreviewKeepsThePreview() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let plan = try #require(model.plan)
        let player = try #require(model.player)
        var preview = plan
        preview.gaps = [Gap(atFrame: model.frame(5), lengthFrames: model.frame(2))]
        preview.updateSegments()
        try #require(preview.outputFrames != plan.outputFrames)
        model.previewingPlan = true
        player.update(preview)

        model.setTrackGain(0, dB: 6)

        #expect(model.previewingPlan)
        player.seek(to: plan.totalFrames)
        #expect(player.outputPosition == preview.outputFrames, "the preview stays loaded")
        #expect(model.plan?.trackOffsetDB == [6, 0])
    }

    @Test(.timeLimit(.minutes(1))) func gainOnlyChangeIsSavedAndReopened() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let reviews = dir.appendingPathComponent("Reviews", isDirectory: true)
        let model = try await loadedModel(dir, reviewsFolder: reviews)
        defer { model.savesReviews = false }
        let plan = try #require(model.plan)
        model.setTrackGain(1, dB: -4)
        model.saveReviewNow()
        let url = reviews.appendingPathComponent(ReviewLog.fileName(for: plan.sources))
        #expect(FileManager.default.fileExists(atPath: url.path))

        let reopened = try await loadedModel(dir, reviewsFolder: reviews, restore: true)
        defer { reopened.savesReviews = false }
        #expect(reopened.plan?.trackOffsetDB == [0, -4])
    }
}

/// Find ▸ Clicks mutes each click on its own track as one undo step and says how many.
@MainActor
struct ClickPassEditorTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("click-pass-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func editor(_ dir: URL, rate: Double = 16_000,
                        samples: [Float], otherTrackFrames: Int? = nil) async throws -> (MultitrackEditorModel, UndoManager) {
        let silence = [Float](repeating: 0, count: otherTrackFrames ?? samples.count)
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(samples, rate: rate, to: a)
        try AutoEditSession.writeWAV(silence, rate: rate, to: b)

        let model = MultitrackEditorModel()
        model.savesReviews = false
        model.playsAudio = false
        model.transcribesInBackground = false
        model.reviewsFolder = dir
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo

        model.importTracks([a, b], restore: false)
        try await waitReady(model)
        return (model, undo)
    }

    private func waitReady(_ model: MultitrackEditorModel) async throws {
        for _ in 0..<200 where model.status != .ready {
            if case .failed(let message) = model.status {
                Issue.record("editor failed: \(message)")
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
    }

    private func step(_ undo: UndoManager, _ action: () -> Void) {
        undo.beginUndoGrouping()
        defer { undo.endUndoGrouping() }
        action()
    }

    /// Run the menu action and its completion in separate undo groups so a registration at each
    /// point would leave two undo steps.
    private func runClicks(_ model: MultitrackEditorModel, _ undo: UndoManager) async throws {
        step(undo) { model.detectClicks() }
        undo.beginUndoGrouping()
        defer { undo.endUndoGrouping() }
        try await waitReady(model)
    }

    @Test(.timeLimit(.minutes(1))) func clicksPassMutesClicksAsOneUndoStepAndKeepsDecisions() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var samples = [Float](repeating: 0, count: 48_000)
        samples[16_000] = 1
        samples[32_000] = -0.8
        let (model, undo) = try await editor(dir, samples: samples)

        step(undo) {
            model.rangeSelection = .init(track: 1, start: 0.5, end: 0.6)
            model.addManual(cut: false, kind: .pop)
        }
        let before = try #require(model.plan)
        model.kindFilter.remove(.pop)

        try await runClicks(model, undo)
        let clicks = try #require(model.plan).edits.filter { $0.isDetectedClick }
        try #require(clicks.count == 2)
        #expect(clicks.allSatisfy { $0.kind == .pop && $0.scope == .track(0) && $0.isEnabled && $0.decision == nil })
        #expect(model.clickCount == 2)
        #expect(model.findCount == 0, "Find's total counts the transcript passes, as before")
        #expect(model.lastAction == "2 clicks found, 2 newly muted")
        #expect(model.kindFilter.contains(.pop))

        #expect(undo.undoActionName == "Find Clicks")
        undo.undo()
        #expect(model.plan?.edits == before.edits)
        // The empty group around the menu action can remain on the undo stack.
        #expect(undo.undoActionName != "Find Clicks")
        undo.redo()
        #expect(model.plan?.edits.filter { $0.isDetectedClick }.map { $0.id } == clicks.map { $0.id })

        model.selectedEditID = clicks[0].id
        step(undo) { model.toggle(clicks[0].id) }
        try await runClicks(model, undo)
        let again = try #require(model.plan).edits.filter { $0.isDetectedClick }
        #expect(again.count == 2)
        let skipped = try #require(again.first { $0.id == clicks[0].id })
        #expect(skipped.decision == .rejected)
        #expect(!skipped.isEnabled)
        #expect(model.selectedEditID == skipped.id)
        #expect(model.lastAction == "2 clicks found, 0 newly muted")

        step(undo) { model.clearClicks() }
        let cleared = try #require(model.plan)
        #expect(!cleared.edits.contains { $0.isDetectedClick })
        #expect(cleared.edits.contains { $0.kind == .pop && $0.proposal == nil && $0.scope == .track(1) })
        #expect(model.selectedEditID == nil)
        #expect(model.findCount == 0)
    }

    @Test(.timeLimit(.minutes(1))) func clicksInASelectionLeaveTheRestAlone() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var samples = [Float](repeating: 0, count: 48_000)
        for i in [8_000, 24_000, 40_000] { samples[i] = 1 }
        let (model, undo) = try await editor(dir, samples: samples)
        let before = try #require(model.plan)
        let session = try #require(model.session)
        try #require(session.clickProposals().count == 3)

        model.rangeSelection = .init(track: 0, start: 1, end: 2)
        try #require(model.pointerCaption?.hasPrefix("selecting") == true)
        try await runClicks(model, undo)
        let clicks = try #require(model.plan).edits
        try #require(clicks.count == 1)
        let click = clicks[0]
        #expect(click.scope == .track(0) && click.isDetectedClick)
        #expect(click.startFrame >= model.frame(1) && click.endFrame <= model.frame(2))
        #expect(model.lastAction == "1 click found in selection, 1 newly muted")
        model.note("Another message")
        #expect(model.pointerCaption == "1 click found in selection, 1 newly muted")
        #expect(undo.undoActionName == "Find Clicks in Selection")
        #expect(model.passTitle("Find Clicks", whole: "Run") == "Find Clicks in Selection")
        undo.undo()
        #expect(model.plan?.edits == before.edits)
        #expect(model.pointerCaption?.hasPrefix("selecting") == true)

        model.rangeSelection = .init(track: 1, start: 1, end: 2)
        try await runClicks(model, undo)
        #expect(model.plan?.edits == before.edits)
        #expect(model.lastAction == "No clicks found in selection")
        #expect(model.pointerCaption == "No clicks found in selection")
        model.rangeSelection = .init(track: 1, start: 1, end: 2.5)
        #expect(model.pointerCaption?.hasPrefix("selecting") == true)

        model.rangeSelection = nil
        try await runClicks(model, undo)
        #expect(model.plan?.edits.count == 3)
        #expect(model.lastAction == "3 clicks found, 3 newly muted")
        #expect(model.pointerCaption != model.lastAction)
        #expect(undo.undoActionName == "Find Clicks")
        #expect(model.passTitle("Find Clicks", whole: "Run") == "Run")
    }

    @Test(.timeLimit(.minutes(1))) func shortSelectionStillScopesClicks() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var samples = [Float](repeating: 0, count: 48_000)
        for i in [8_000, 24_000, 40_000] { samples[i] = 1 }
        let (model, undo) = try await editor(dir, samples: samples)
        let proposals = try #require(model.session).clickProposals()
        let start = 1.493, end = 1.508
        let scope = PassScope(frames: model.frame(start)..<model.frame(end), track: 0)
        try #require(end - start < 0.02)
        try #require(proposals.count == 3)
        try #require(proposals.filter { scope.contains($0) }.count == 1)
        model.rangeSelection = .init(track: 0, start: 1.5, end: 1.5 + 0.1 / model.rate)
        try #require(model.frame(1.5) == model.frame(1.5 + 0.1 / model.rate))
        try await runClicks(model, undo)
        #expect(model.clickCount == 0)
        #expect(model.lastAction == "No clicks found in selection")
        #expect(model.pointerCaption == "No clicks found in selection")
        undo.undo()

        model.rangeSelection = .init(track: 0, start: start, end: end)
        #expect(model.passTitle("Find Clicks") == "Find Clicks in Selection")
        try await runClicks(model, undo)
        let edits = try #require(model.plan).edits
        try #require(edits.count == 1)
        #expect(scope.contains(edits[0]))
        #expect(model.lastAction == "1 click found in selection, 1 newly muted")
    }

    @Test(.timeLimit(.minutes(1))) func importingAnotherEpisodeClearsTheDetectionScope() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, undo) = try await editor(dir, samples: [Float](repeating: 0, count: 48_000))
        model.rangeSelection = .init(track: 0, start: 2, end: 3)
        try #require(model.passScope != nil)
        var samples = [Float](repeating: 0, count: 16_000)
        samples[8_000] = 1
        let a = dir.appendingPathComponent("next-a.wav"), b = dir.appendingPathComponent("next-b.wav")
        try AutoEditSession.writeWAV(samples, rate: 16_000, to: a)
        try AutoEditSession.writeWAV(samples.map { _ in 0 }, rate: 16_000, to: b)
        model.importTracks([a, b], restore: false)
        try await waitReady(model)
        try #require(model.duration < 2)
        try #require(model.session?.clickProposals().count == 1)
        #expect(model.rangeSelection == nil)
        try await runClicks(model, undo)
        #expect(model.clickCount == 1)
        #expect(model.lastAction == "1 click found, 1 newly muted")
    }

    @Test(.timeLimit(.minutes(1))) func clicksOnADelayedTrackLandOnTheTimelineInASelection() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var samples = [Float](repeating: 0, count: 48_000)
        samples[16_000] = 1
        let (model, undo) = try await editor(dir, samples: samples)
        step(undo) { model.setTrackShift(0, seconds: 0.5) }
        try #require(model.plan?.shiftFrames(0) == 8000)
        let session = try #require(model.session)
        let delayed = try #require(model.plan)
        try #require(session.renderTrack(0, plan: delayed)[24_000] != 0)
        try await runClicks(model, undo)
        let muted = try #require(model.plan)
        try #require(muted.edits.count == 1)
        let first = muted.edits[0]
        #expect(first.isDetectedClick && first.startFrame == 23_936)
        #expect(first.proposal?.startFrame == 23_936)
        #expect(session.renderTrack(0, plan: muted)[24_000] == 0)

        model.rangeSelection = .init(track: 0, start: 1.2, end: 1.8)
        try await runClicks(model, undo)
        #expect(model.plan?.edits == [first])
        #expect(model.lastAction == "1 click found in selection, 0 newly muted")

        model.rangeSelection = nil
        try await runClicks(model, undo)
        #expect(model.plan?.edits == [first])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aWholeRunReplacesUndecidedClicksLeftBeforeADelayedTracksSpike(decided: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var samples = [Float](repeating: 0, count: 48_000)
        samples[16_000] = 1
        let (model, undo) = try await editor(dir, samples: samples)
        step(undo) { model.setTrackShift(0, seconds: 0.5) }
        try #require(model.plan?.shiftFrames(0) == 8000)
        let session = try #require(model.session)
        let older = try #require(model.plan).applyingClicks(session.clickProposals())
        step(undo) { model.editsChanged(older, actionName: "Seed Older Click") }
        let seeded = try #require(model.plan).edits
        try #require(seeded.count == 1)
        try #require(seeded[0].isDetectedClick && seeded[0].startFrame == 15_936)
        if decided { step(undo) { model.judge(seeded[0].id, isFiller: false) } }
        let old = try #require(model.plan?.edits.first)
        try #require(old.decision == (decided ? .rejected : nil))

        model.rangeSelection = nil
        try await runClicks(model, undo)
        let edits = try #require(model.plan).edits
        if decided {
            try #require(edits.count == 2)
            #expect(edits[0] == old)
            #expect(edits[1].startFrame == 23_936)
        } else {
            #expect(edits.map { $0.startFrame } == [23_936])
            #expect(!edits.contains { $0.id == old.id })
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func refreshingClicksDistinguishesCoincidentLegacyAndTimelineProposals(decided: Bool, scoped: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var samples = [Float](repeating: 0, count: 48_000)
        samples[32_000] = 1
        samples[40_000] = 1
        let (model, undo) = try await editor(dir, samples: samples)
        step(undo) { model.setTrackShift(0, seconds: 0.5) }
        let session = try #require(model.session)
        let delayed = try #require(model.plan)
        try #require(delayed.shiftFrames(0) == 8_000)
        let older = delayed.applyingClicks(session.clickProposals())
        try #require(older.edits.count == 2)
        let collision = older.edits[1]
        let timeline = session.clickProposals(on: delayed)
        try #require(timeline.count == 2)
        try #require(collision.startFrame == timeline[0].startFrame && collision.endFrame == timeline[0].endFrame)
        try #require(older.clickTrackBounds(for: collision, track: 0).end == 48_000)
        try #require(delayed.clickTrackBounds(for: timeline[0], track: 0).end == 56_000)
        step(undo) { model.editsChanged(older, actionName: "Seed Older Clicks") }
        if decided { step(undo) { model.judge(collision.id, isFiller: false) } }
        let old = try #require(model.plan?.edits.first { $0.id == collision.id })
        try #require(old.decision == (decided ? .rejected : nil))

        model.rangeSelection = scoped ? .init(track: 0, start: 1.8, end: 3.3) : nil
        try await runClicks(model, undo)
        let refreshed = try #require(model.plan)
        #expect(refreshed.edits.count == (decided ? 3 : 2))
        #expect(refreshed.edits.first { $0.id == old.id } == (decided ? old : nil))
        let current = try #require(refreshed.edits.first {
            $0.proposal?.coreStartFrame == 40_000 && $0.decision == nil
        })
        #expect(current.id != old.id)
        #expect(refreshed.clickTrackBounds(for: current, track: 0).end == 56_000)
        #expect(session.renderTrack(0, plan: refreshed)[40_000] == 0)
        #expect(session.renderTrack(0, plan: refreshed)[48_000] == 0)
        step(undo) { model.setBounds(current.id, end: 3.15, commit: true) }
        #expect(model.plan?.edits.first { $0.id == current.id }?.endFrame == model.frame(3.15))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func delayedScopedClickKeepsItsSpikeWhenReviewedOrResized(review: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var samples = [Float](repeating: 0, count: 48_000)
        samples[review ? 40_032 : 42_000] = 1
        let (model, undo) = try await editor(dir, samples: samples)
        step(undo) { model.setTrackShift(0, seconds: 0.5) }
        model.rangeSelection = .init(track: 0, start: 2.9, end: 3.2)
        try await runClicks(model, undo)
        let click = try #require(model.plan?.edits.first)
        let core = try #require(click.proposal?.coreStartFrame)
        let fileEnd = Int64(samples.count)
        try #require(core > fileEnd)
        try #require(review ? click.startFrame < fileEnd : click.startFrame > fileEnd)
        try #require(click.endFrame > core)

        if review {
            step(undo) { model.judge(click.id, isFiller: true) }
        } else {
            step(undo) { model.setBounds(click.id, end: 3.15, commit: true) }
        }
        let updated = try #require(model.plan?.edits.first)
        #expect(updated.startFrame == click.startFrame)
        #expect(updated.endFrame == (review ? click.endFrame : model.frame(3.15)))
        #expect(updated.startFrame <= core && core < updated.endFrame && updated.isEnabled)

        if !review {
            undo.undo()
            undo.undo()
            try #require(model.plan?.edits.isEmpty == true)
            model.rangeSelection = nil
            // Reviews saved earlier can hold a delayed track's click at its position in the file.
            let session = try #require(model.session)
            let older = try #require(model.plan).applyingClicks(session.clickProposals())
            step(undo) { model.editsChanged(older, actionName: "Seed Older Click") }
            let raw = try #require(model.plan?.edits.first)
            try #require(raw.startFrame < fileEnd)
            try #require(model.frame(3.15) > fileEnd && model.frame(3.15) < (model.plan?.totalFrames ?? 0))
            step(undo) { model.setBounds(raw.id, end: 3.15, commit: true) }
            #expect(model.plan?.edits.first?.startFrame == raw.startFrame)
            #expect(model.plan?.edits.first?.endFrame == fileEnd)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func delayedScopedClickCannotMuteBeforeTheTrackStarts(review: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var samples = [Float](repeating: 0, count: 48_000)
        samples[16_000] = 1
        let (model, undo) = try await editor(dir, samples: samples)
        step(undo) { model.setTrackShift(0, seconds: 0.5) }
        let trackStart = try #require(model.plan?.shiftFrames(0))
        try #require(trackStart == model.frame(0.5) && model.frame(0.3) < trackStart)
        model.rangeSelection = .init(track: 0, start: 1.4, end: 1.6)
        try await runClicks(model, undo)
        let click = try #require(model.plan?.edits.first)
        try #require(click.scope == .track(0) && click.isDetectedClick)
        try #require(click.proposal?.coreStartFrame == 16_000 + trackStart)
        try #require(click.startFrame > trackStart && click.endFrame < Int64(samples.count))
        model.rangeSelection = nil

        if review {
            step(undo) { model.setKind(click.id, .contentTrim) }
            step(undo) { model.setContentCut(click.id, cut: true) }
        }
        step(undo) { model.setBounds(click.id, start: 0.1, commit: true) }
        step(undo) { model.setBounds(click.id, end: 0.3, commit: true) }
        let resized = try #require(model.plan?.edits.first { $0.id == click.id })

        if review {
            try #require(resized.scope == .both && resized.endFrame < trackStart)
            step(undo) { model.setKind(click.id, .pop) }
            step(undo) { model.judge(click.id, isFiller: true) }
            let muted = try #require(model.plan?.edits.first { $0.id == click.id })
            #expect(muted.scope == .track(0) && muted.isEnabled && muted.decision == .accepted)
            #expect(muted.startFrame == click.startFrame && muted.endFrame == click.endFrame)
        } else {
            #expect(resized.scope == .track(0))
            #expect(resized.startFrame == trackStart)
            #expect(resized.endFrame == trackStart + 1)
        }
    }

    @Test(.timeLimit(.minutes(1))) func detectedClicksAreJudgedAsMuteClickOrKeepAudio() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var samples = [Float](repeating: 0, count: 48_000)
        samples[16_000] = 1
        samples[32_000] = 1
        let (model, undo) = try await editor(dir, samples: samples)
        try await runClicks(model, undo)
        let clicks = try #require(model.plan).edits.filter { $0.isDetectedClick }
        try #require(clicks.count == 2)

        step(undo) { model.judge(clicks[0].id, isFiller: false) }
        #expect(undo.undoActionName == "Keep Audio")
        let kept = try #require(model.plan?.edits.first { $0.id == clicks[0].id })
        #expect(!kept.isEnabled && kept.decision == .rejected)

        step(undo) { model.judge(clicks[1].id, isFiller: true) }
        #expect(undo.undoActionName == "Mute Click")
        let muted = try #require(model.plan?.edits.first { $0.id == clicks[1].id })
        #expect(muted.isEnabled && muted.decision == .accepted)

        // A hand-marked Pop keeps its usual verdict.
        step(undo) {
            model.rangeSelection = .init(track: 1, start: 0.5, end: 0.6)
            model.addManual(cut: false, kind: .pop)
        }
        let manual = try #require(model.plan?.edits.first { $0.kind == .pop && $0.proposal == nil })
        step(undo) { model.judge(manual.id, isFiller: false) }
        #expect(undo.undoActionName == "Keep (Not a Pop)")
    }

    @Test(.timeLimit(.minutes(1))) func muteClickMutesOnlyTheOriginalTrackAfterATimeCut() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var samples = [Float](repeating: 0, count: 48_000)
        samples[16_000] = 1
        let (model, undo) = try await editor(dir, samples: samples)
        try await runClicks(model, undo)
        let click = try #require(model.plan?.edits.first { $0.isDetectedClick })
        try #require(click.scope == .track(0))

        step(undo) { model.setKind(click.id, .contentTrim) }
        step(undo) { model.setContentCut(click.id, cut: true) }
        step(undo) { model.setKind(click.id, .pop) }
        let cut = try #require(model.plan?.edits.first { $0.id == click.id })
        try #require(cut.scope == .both)

        // A join check on the wider scope leaves a warning on the edit.
        var seeded = try #require(model.plan)
        let index = try #require(seeded.edits.firstIndex { $0.id == click.id })
        let warning = JoinCheck.Warning.gapStays
        seeded.edits[index].proposal?.flags.append("join:" + warning.rawValue)
        seeded.edits[index].note += ", " + warning.text
        step(undo) { model.editsChanged(seeded, actionName: "Seed Join Warning") }
        try #require(model.plan?.edits.first { $0.id == click.id }?.joinWarnings == [warning])

        step(undo) { model.judge(click.id, isFiller: true) }
        #expect(undo.undoActionName == "Mute Click")
        let plan = try #require(model.plan)
        let muted = try #require(plan.edits.first { $0.id == click.id })
        #expect(muted.scope == .track(0))
        #expect(muted.isEnabled && muted.decision == .accepted)
        #expect(muted.joinWarnings.isEmpty, "a warning for the wider scope no longer applies")
        #expect(muted.note == cut.note)
        #expect(plan.outputFrames == plan.totalFrames, "a mute removes no time")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func muteClickFitsTheSpanToTheOriginalTrack(overlapsTrack: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var samples = [Float](repeating: 0, count: 144_000)
        samples[16_000] = 1
        let (model, undo) = try await editor(dir, rate: 48_000, samples: samples, otherTrackFrames: 192_000)
        try await runClicks(model, undo)
        let click = try #require(model.plan?.edits.first { $0.isDetectedClick })
        let trackEnd = Int64(samples.count)
        let cutStart = overlapsTrack ? trackEnd - 1 : model.frame(3.2)

        step(undo) { model.setKind(click.id, .contentTrim) }
        step(undo) { model.setContentCut(click.id, cut: true) }
        step(undo) { model.setBounds(click.id, end: 3.4, commit: true) }
        step(undo) { model.setBounds(click.id, start: model.seconds(cutStart), commit: true) }
        step(undo) { model.setKind(click.id, .pop) }
        let cut = try #require(model.plan?.edits.first { $0.id == click.id })
        try #require(cut.scope == .both && cut.startFrame == cutStart && cut.endFrame == model.frame(3.4))
        try #require(cut.fadeFrames > 0)

        step(undo) { model.judge(click.id, isFiller: true) }
        let plan = try #require(model.plan)
        let muted = try #require(plan.edits.first { $0.id == click.id })
        #expect(muted.scope == .track(0))
        #expect(muted.isEnabled && muted.decision == .accepted)
        #expect(muted.startFrame == (overlapsTrack ? cutStart : click.startFrame))
        #expect(muted.endFrame == (overlapsTrack ? trackEnd : click.endFrame))
        #expect(muted.fadeFrames == (overlapsTrack ? 0 : click.fadeFrames))
        #expect(plan.outputFrames == plan.totalFrames)
    }

    @Test(.timeLimit(.minutes(1))) func keepAudioOnATimeCutClickReenablesAsAOneTrackMute() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var samples = [Float](repeating: 0, count: 48_000)
        samples[16_000] = 1
        let (model, undo) = try await editor(dir, samples: samples)
        try await runClicks(model, undo)
        let click = try #require(model.plan?.edits.first { $0.isDetectedClick })
        try #require(click.scope == .track(0))

        step(undo) { model.setKind(click.id, .contentTrim) }
        step(undo) { model.setContentCut(click.id, cut: true) }
        step(undo) { model.setKind(click.id, .pop) }
        try #require(model.plan?.edits.first { $0.id == click.id }?.scope == .both)

        step(undo) { model.judge(click.id, isFiller: false) }
        #expect(undo.undoActionName == "Keep Audio")
        let kept = try #require(model.plan?.edits.first { $0.id == click.id })
        #expect(!kept.isEnabled && kept.decision == .rejected)
        #expect(kept.scope == .track(0))

        // Turned back on with the row checkbox.
        step(undo) { model.toggle(click.id) }
        var plan = try #require(model.plan)
        var edit = try #require(plan.edits.first { $0.id == click.id })
        #expect(edit.isEnabled && edit.scope == .track(0))
        #expect(plan.outputFrames == plan.totalFrames, "a mute removes no time")
        undo.undo()
        try #require(model.plan?.edits.first { $0.id == click.id }?.isEnabled == false)

        // Turned back on by resizing it.
        step(undo) { model.setBounds(click.id, end: model.seconds(kept.endFrame) + 0.002, commit: true) }
        plan = try #require(model.plan)
        edit = try #require(plan.edits.first { $0.id == click.id })
        #expect(edit.isEnabled && edit.decision == .adjusted && edit.scope == .track(0))
        #expect(plan.outputFrames == plan.totalFrames, "a mute removes no time")
    }

    @Test(.timeLimit(.minutes(1))) func clicksMenuSaysFoundForASkippedClickAndKeepsClear() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var samples = [Float](repeating: 0, count: 48_000)
        samples[16_000] = 1
        let (model, undo) = try await editor(dir, samples: samples)
        try await runClicks(model, undo)
        let click = try #require(model.plan?.edits.first { $0.isDetectedClick })
        step(undo) { model.judge(click.id, isFiller: false) }

        #expect(model.clickCount == 1, "a skipped click still counts, so Clear stays available")
        let text = MultitrackEditorView.clicksPass
        let help = MultitrackEditorView.passHelp("Clicks", about: text.about, count: model.clickCount, doneWord: text.doneWord)
        #expect(help.hasSuffix(" 1 found; use Run Again, or Clear."))
        #expect(!help.contains("1 applied"))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func clicksPreserveUndoAndRedoDuringTheScan(redo: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var samples = [Float](repeating: 0, count: 48_000)
        samples[16_000] = 1
        let (model, undo) = try await editor(dir, samples: samples)

        step(undo) {
            model.rangeSelection = .init(track: 1, start: 0.5, end: 0.6)
            model.addManual(cut: false)
        }
        if redo { undo.undo() }

        model.detectClicks()
        try #require(model.isBusy)
        if redo { undo.redo() } else { undo.undo() }
        let during = try #require(model.plan).edits
        #expect(during.count == (redo ? 1 : 0))

        // Closing an empty undo group clears Redo, so wait for the dropped scan with registration off.
        undo.disableUndoRegistration()
        do {
            defer { undo.enableUndoRegistration() }
            try await waitReady(model)
        }
        // The Undo or Redo stands and the scan's clicks are dropped.
        let after = try #require(model.plan).edits
        #expect(after == during)
        #expect(!after.contains { $0.isDetectedClick })
        #expect(model.lastAction == "Find Clicks canceled by Undo")
        if !redo {
            // The mute undone during the scan can still be redone.
            #expect(undo.canRedo)
            undo.redo()
        }
        let kept = try #require(model.plan).edits
        #expect(kept.count == 1)

        // Run again so one Undo can remove the clicks added by the new scan.
        try await runClicks(model, undo)
        let found = try #require(model.plan).edits
        #expect(found.filter { !$0.isDetectedClick } == kept)
        #expect(found.filter { $0.isDetectedClick }.count == 1)
        #expect(undo.undoActionName == "Find Clicks")
        undo.undo()
        #expect(model.plan?.edits == kept)
    }

    @Test(.timeLimit(.minutes(1))) func resizingShortClickMutesStaysInsideTheirTrack() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var samples = [Float](repeating: 0, count: 144_000)
        for position in [0, 48_000, samples.count - 1] { samples[position] = 1 }
        let (model, undo) = try await editor(dir, rate: 48_000, samples: samples, otherTrackFrames: 192_000)
        try await runClicks(model, undo)
        let clicks = try #require(model.plan).edits
        try #require(clicks.count == 3)

        step(undo) {
            for edit in clicks.prefix(2) {
                model.setBounds(edit.id, start: model.seconds(edit.startFrame) + 0.02, commit: true)
            }
            model.setBounds(clicks[2].id, end: model.seconds(clicks[2].endFrame) + 0.02, commit: true)
        }
        let resized = try #require(model.plan).edits
        for original in clicks.prefix(2) {
            let edit = try #require(resized.first { $0.id == original.id })
            #expect(edit.startFrame > original.startFrame)
            #expect(edit.endFrame == original.endFrame)
            #expect(edit.startFrame == edit.endFrame - 1)
            #expect(edit.fadeFrames == 0)
        }
        let last = try #require(resized.first { $0.id == clicks[2].id })
        #expect(last.endFrame == Int64(samples.count))
    }
}

struct SilenceAdjustmentTests {
    private func mute() -> Mute {
        Mute(track: 0, startFrame: 1000, endFrame: 4000, fadeFrames: 480, kind: "silence")
    }

    @Test func theEndGrowsAndStopsAtTheTrack() {
        let later = MultitrackEditorModel.adjustedSilence(mute(), startFrame: nil, endFrame: 5000, limit: 8000)
        #expect(later.endFrame == 5000)
        #expect(later.startFrame == 1000)
        #expect(later.fadeFrames == 480)
        let capped = MultitrackEditorModel.adjustedSilence(mute(), startFrame: nil, endFrame: 9000, limit: 8000)
        #expect(capped.endFrame == 8000)
    }

    @Test func theStartStopsOneFrameBeforeTheEnd() {
        let pulled = MultitrackEditorModel.adjustedSilence(mute(), startFrame: 5000, endFrame: nil, limit: 8000)
        #expect(pulled.startFrame == 3999)
        #expect(pulled.endFrame == 4000)
        let early = MultitrackEditorModel.adjustedSilence(mute(), startFrame: -10, endFrame: nil, limit: 8000)
        #expect(early.startFrame == 0)
    }
}

struct SilenceWaveformTests {
    @Test func zeroFadeIsSilentAcrossTheWholeMute() {
        let mute = Mute(track: 0, startFrame: 1000, endFrame: 5000, fadeFrames: 0, kind: "silence")
        #expect(SilenceWaveform.fullySilentFrames(mute) == 1000..<5000)
    }

    @Test func fadesStayOutOfTheBlackSpan() {
        let mute = Mute(track: 1, startFrame: 1000, endFrame: 5000, fadeFrames: 480, kind: "silence")
        #expect(SilenceWaveform.fullySilentFrames(mute) == 1480..<4520)
    }

    @Test func aMuteShorterThanTwoFadesNeverReachesSilence() {
        let mute = Mute(track: 0, startFrame: 0, endFrame: 1000, fadeFrames: 600, kind: "silence")
        #expect(SilenceWaveform.fullySilentFrames(mute).isEmpty)
    }

    @Test func theCenterFrameOfAnOddMuteIsSilent() {
        let mute = Mute(track: 0, startFrame: 0, endFrame: 11, fadeFrames: 5, kind: "silence")
        #expect(SilenceWaveform.fullySilentFrames(mute) == 5..<6)
    }
}
