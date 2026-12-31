//
//  LaneInteractionTests.swift
//  CastSnipTests
//
//  Taps, drags and hit-tests on the track lanes, through the shared lane controller.
//  Tests use temporary files without playing audio or transcribing.
//

import CoreGraphics
import Foundation
#if os(iOS)
import UIKit
#endif
import Testing
@_spi(Testing) import AutoEditKit
@testable import CastSnip

@MainActor
struct LaneInteractionTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lane-interaction-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// An editor with two 20 s tone tracks loaded (nothing saved, no audio, no transcription, no undo).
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
        model.importTracks([a, b], restore: false)
        for _ in 0..<200 where model.status != .ready {
            if case .failed(let m) = model.status { Issue.record("import failed: \(m)"); break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
        return model
    }

    /// Lanes 1000 pt wide showing 0-20 s (50 pt a second) under a 22 pt ruler:
    /// track A from y 22 to 122, track B from 122 to 222.
    private func controller(_ model: MultitrackEditorModel, reach: LaneInteractionController.Reach = .mouse) -> LaneInteractionController {
        model.viewStart = 0
        model.viewDuration = 20
        return LaneInteractionController(model: model, geometry: .init(width: 1000, rulerHeight: 22, laneHeight: 100), reach: reach)
    }

    /// The range selection is on `track` (nil for both) from `start` to `end` seconds, to a millisecond.
    private func selection(_ model: MultitrackEditorModel, is track: Int?, _ start: Double, _ end: Double) -> Bool {
        guard let s = model.rangeSelection else { return false }
        return s.track == track && abs(s.start - start) < 0.001 && abs(s.end - end) < 0.001
    }

    /// A detector's proposal as it arrives: off and undecided.
    private func proposed(_ model: MultitrackEditorModel, _ kind: ReviewEdit.Kind, _ scope: ReviewEdit.Scope,
                          _ start: Double, _ end: Double) throws -> ReviewEdit {
        var edit = ReviewEdit(kind: kind, scope: scope, startFrame: model.frame(start), endFrame: model.frame(end),
                              fadeFrames: 10, isEnabled: false)
        let json = #"{"modelID":"test-v1","kind":"\#(kind.rawValue)","startFrame":\#(edit.startFrame),"endFrame":\#(edit.endFrame),"enabled":false,"flags":[]}"#
        edit.proposal = try JSONDecoder().decode(ReviewEdit.Proposal.self, from: Data(json.utf8))
        return edit
    }

    /// Sets Tightened for one test; the returned closure puts the app's saved setting back.
    private func setTightened(_ on: Bool, _ model: MultitrackEditorModel) -> () -> Void {
        let saved = UserDefaults.standard.object(forKey: "autoEditShowTightened")
        model.showTightened = on
        return {
            if let saved { UserDefaults.standard.set(saved, forKey: "autoEditShowTightened") }
            else { UserDefaults.standard.removeObject(forKey: "autoEditShowTightened") }
        }
    }

    @Test(.timeLimit(.minutes(1))) func tapInsideAnEditSelectsIt() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        model.selectedEditID = nil
        model.rangeSelection = .init(track: 1, start: 12, end: 13)

        controller(model).tap(at: CGPoint(x: 250, y: 50), count: 1)   // 5 s on track A

        #expect(model.selectedEditID == mute.id)
        #expect(model.rangeSelection == nil)
        #expect(model.playhead == 5)
    }

    @Test(.timeLimit(.minutes(1))) func tapOnAnEmptyStretchClearsSelectionsAndMovesThePlayhead() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)

        // Same time, the other track: the mute on track A is not under the tap.
        model.rangeSelection = .init(track: 1, start: 12, end: 13)
        controller(model).tap(at: CGPoint(x: 250, y: 150), count: 1)
        #expect(model.selectedEditID == nil)
        #expect(model.rangeSelection == nil)
        #expect(model.playhead == 5)

        // Nothing at 15 s on either track.
        model.selectedEditID = mute.id
        controller(model).tap(at: CGPoint(x: 750, y: 50), count: 1)
        #expect(model.selectedEditID == nil)
        #expect(model.selectedMoveID == nil)
        #expect(model.selectedGapID == nil)
        #expect(model.selectedTightenCut == nil)
        #expect(model.selectedTightenOverrideID == nil)
        #expect(model.playhead == 15)
        #expect(!model.isPlaying, "a single tap does not start playback")
    }

    @Test(.timeLimit(.minutes(1))) func tapOnATightenedPauseWithTightenedOnSelectsIt() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let restore = setTightened(true, model)
        defer { restore() }
        var plan = try #require(model.plan)
        let pause = Cut(startFrame: model.frame(8), endFrame: model.frame(9))
        plan.tightenCuts = [pause]
        model.editsChanged(plan, actionName: "Tighten")
        try #require(!model.collapsed)

        controller(model).tap(at: CGPoint(x: 425, y: 150), count: 1)   // 8.5 s, inside the pause

        #expect(model.selectedTightenCut == pause)
        #expect(model.selectedEditID == nil)
        #expect(model.playhead == 8.5)
    }

    @Test(.timeLimit(.minutes(1))) func tapOnInsertedRoomSelectsIt() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let restore = setTightened(false, model)
        defer { restore() }
        model.playhead = 10
        model.rangeSelection = .init(track: nil, start: 0, end: 1)
        model.insertGap()   // 1 s of room at 10 s
        let room = try #require(model.plan?.gaps.first)
        try #require(model.collapsed)
        model.selectedGapID = nil

        controller(model).tap(at: CGPoint(x: 525, y: 50), count: 1)   // 10.5 s on the edited timeline

        #expect(model.selectedGapID == room.id)
        #expect(model.selectedEditID == nil)
        #expect(model.rangeSelection == nil)
        #expect(model.playhead == 10, "selecting room leaves the playhead where it was")
    }

    @Test(.timeLimit(.minutes(1))) func selectingRoomOrAMovedClipClearsTheOther() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 1, start: 2, end: 3)
        model.moveSelection(toOutput: model.frame(14))
        let clip = try #require(model.selectedMove)
        try #require(model.selectedGap == nil)

        model.playhead = 10
        model.insertGap()
        let room = try #require(model.plan?.gaps.first)
        #expect(model.selectedGap == room)
        #expect(model.selectedMove == nil)

        model.selectedMoveID = nil
        try #require(model.selectedGap == room)
        model.selectedMoveID = clip.id
        #expect(model.selectedMove == clip)
        #expect(model.selectedGap == nil)

        model.selectedGapID = nil
        #expect(model.selectedMove == clip)
    }

    @Test(.timeLimit(.minutes(1))) func tapInsideAnEditKeepsTheView() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        model.selectedEditID = nil
        let lanes = controller(model)
        // 5-15 s at 100 pt a second: the edit's start and lead-in are off the left edge.
        model.viewStart = 5
        model.viewDuration = 10

        lanes.tap(at: CGPoint(x: 50, y: 50), count: 1)   // 5.5 s on track A

        #expect(model.selectedEditID == mute.id)
        #expect(model.viewStart == 5, "a tap on an edit keeps the timeline where it was")
        #expect(model.viewDuration == 10)
        #expect(model.playhead == 5.5)
    }

    @Test(.timeLimit(.minutes(1))) func tapOnASilenceMuteSelectsItOnItsTrack() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        var plan = try #require(model.plan)
        let silence = Mute(track: 0, startFrame: model.frame(8), endFrame: model.frame(10), fadeFrames: 0, kind: "silence")
        plan.silenceMutes = [silence]
        model.editsChanged(plan, actionName: "Remove Silence")
        let lanes = controller(model)

        // Same time on track B: the mute is on track A only.
        lanes.tap(at: CGPoint(x: 450, y: 150), count: 1)   // 9 s
        #expect(model.selectedSilence == nil)
        #expect(model.playhead == 9)

        lanes.tap(at: CGPoint(x: 450, y: 50), count: 1)    // 9 s on track A
        #expect(model.selectedSilence == .init(track: 0, startFrame: silence.startFrame, endFrame: silence.endFrame))
        #expect(model.selectedSilenceMute == silence)
        #expect(model.selectedEditID == nil)
        #expect(model.playhead == 9)

        // Nothing at 15 s: the mute is no longer selected.
        lanes.tap(at: CGPoint(x: 750, y: 50), count: 1)
        #expect(model.selectedSilence == nil)
        #expect(model.playhead == 15)
    }

    @Test(.timeLimit(.minutes(1))) func tapOnAudibleAudioSelectsTheSectionBetweenMutes() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        var plan = try #require(model.plan)
        let first = Mute(track: 0, startFrame: model.frame(2), endFrame: model.frame(5), fadeFrames: 0, kind: "silence")
        let second = Mute(track: 0, startFrame: model.frame(10), endFrame: model.frame(12), fadeFrames: 0, kind: "silence")
        plan.silenceMutes = [first, second]
        model.editsChanged(plan, actionName: "Remove Silence")
        let lanes = controller(model)
        model.rangeSelection = .init(track: 1, start: 14, end: 15)
        model.selectedSilence = .init(track: 0, startFrame: first.startFrame, endFrame: first.endFrame)

        // 7 s on track A, between the mutes: that stretch is selected.
        lanes.tap(at: CGPoint(x: 350, y: 50), count: 1)
        #expect(model.selectedAudible == .init(track: 0, startFrame: model.frame(5), endFrame: model.frame(10)))
        #expect(model.selectedSilence == nil)
        #expect(model.rangeSelection == nil)
        #expect(model.playhead == 7)
        #expect(!model.isPlaying, "a single tap does not start playback")

        // A tap inside a mute selects the mute.
        lanes.tap(at: CGPoint(x: 175, y: 50), count: 1)   // 3.5 s
        #expect(model.selectedSilence == .init(track: 0, startFrame: first.startFrame, endFrame: first.endFrame))
        #expect(model.selectedAudible == nil)

        // Track B has no mutes: its section starts at the start of the track.
        lanes.tap(at: CGPoint(x: 350, y: 150), count: 1)  // 7 s on track B
        #expect(model.selectedAudible?.track == 1)
        #expect(model.selectedAudible?.startFrame == 0)
        #expect(model.selectedAudible?.endFrame == model.plan?.audibleSection(track: 1, at: model.frame(7))?.upperBound)

        // A tap in the ruler clears the selection.
        lanes.tap(at: CGPoint(x: 750, y: 10), count: 1)   // 15 s
        #expect(model.selectedAudible == nil)
        #expect(model.playhead == 15)
    }

    @Test(.timeLimit(.minutes(1))) func chapterHitFindsTheFlagInTheRulerAndTheLineWithinReach() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.playhead = 10
        model.addChapterAtPlayhead()
        let mark = try #require(model.selectedChapter)
        let lanes = controller(model)
        try #require(lanes.xFor(model.displayTime(mark)) == 500)

        // The flag in the ruler: from 4 pt left of the line to 120 pt right of it.
        #expect(lanes.chapterHit(CGPoint(x: 496, y: 10))?.id == mark.id)
        #expect(lanes.chapterHit(CGPoint(x: 620, y: 10))?.id == mark.id)
        #expect(lanes.chapterHit(CGPoint(x: 495, y: 10)) == nil)
        #expect(lanes.chapterHit(CGPoint(x: 621, y: 10)) == nil)

        // The line in the lanes: within 3 pt either side, on either track.
        #expect(lanes.chapterHit(CGPoint(x: 497, y: 150))?.id == mark.id)
        #expect(lanes.chapterHit(CGPoint(x: 503, y: 50))?.id == mark.id)
        #expect(lanes.chapterHit(CGPoint(x: 504, y: 50)) == nil)
        #expect(lanes.chapterHit(CGPoint(x: 600, y: 50)) == nil, "the flag's reach applies only in the ruler")
    }

    @Test func theTimeBarIsAFullTouchTargetOnIPadOnly() {
        #if os(iOS)
        #expect(TrackLanesView.rulerHeight == 44)
        #else
        #expect(TrackLanesView.rulerHeight == 22)
        #endif
    }

    @Test(.timeLimit(.minutes(1))) func aTouchFlagTargetIsTheFlagAsDrawn() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.playhead = 10
        model.addChapterAtPlayhead()
        let id = try #require(model.selectedChapterID)
        model.renameChapter(id, to: "I")
        let mark = try #require(model.selectedChapter)
        model.selectedChapterID = nil
        let w = TrackLanesView.flagWidth(mark, selected: false)
        try #require(w + 8 < 120)

        let reaches: [LaneInteractionController.Reach] = [.touch, .pencil]
        for reach in reaches {
            let lanes = controller(model, reach: reach)
            try #require(lanes.xFor(model.displayTime(mark)) == 500)
            #expect(lanes.chapterHit(CGPoint(x: 495, y: 10))?.id == mark.id)
            #expect(lanes.chapterHit(CGPoint(x: 500 + w + 5, y: 10))?.id == mark.id)
            #expect(lanes.chapterHit(CGPoint(x: 492, y: 10)) == nil)
            #expect(lanes.chapterHit(CGPoint(x: 500 + w + 8, y: 10)) == nil)
        }

        let longTitle = String(repeating: "A long chapter title ", count: 12)
        model.renameChapter(mark.id, to: longTitle)
        let renamed = try #require(model.chapters.first { $0.id == mark.id })
        #expect(TrackLanesView.flagWidth(renamed, selected: false) == 188)
        for reach in reaches {
            let lanes = controller(model, reach: reach)
            #expect(lanes.chapterHit(CGPoint(x: 650, y: 10))?.id == mark.id)
        }
    }

    @Test(.timeLimit(.minutes(1))) func selectionDragFollowsTheLaneUnderThePointer() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = nil

        var lanes = controller(model)
        lanes.begin(at: CGPoint(x: 100, y: 50), bothTracks: false)   // 2 s on track A
        let shouldAutoscroll = lanes.move(to: CGPoint(x: 102, y: 50))
        #expect(!shouldAutoscroll, "a move inside the slop skips autoscroll")
        #expect(model.rangeSelection == nil, "a move inside the slop is still a click")
        lanes.move(to: CGPoint(x: 300, y: 50))
        #expect(selection(model, is: 0, 2, 6))
        lanes.move(to: CGPoint(x: 350, y: 150))   // onto track B
        #expect(selection(model, is: nil, 2, 7))
        lanes.move(to: CGPoint(x: 400, y: 50))   // back onto track A
        lanes.end(at: CGPoint(x: 400, y: 50), count: 1)
        #expect(selection(model, is: 0, 2, 8))

        // A start in the ruler covers both tracks, even ending on one lane.
        lanes = controller(model)
        lanes.begin(at: CGPoint(x: 100, y: 10), bothTracks: false)
        lanes.move(to: CGPoint(x: 300, y: 50))
        lanes.end(at: CGPoint(x: 300, y: 50), count: 1)
        #expect(selection(model, is: nil, 2, 6))

        // Option on the Mac also makes the drag cover both tracks.
        lanes = controller(model)
        lanes.begin(at: CGPoint(x: 100, y: 150), bothTracks: true)
        lanes.move(to: CGPoint(x: 300, y: 150))
        lanes.end(at: CGPoint(x: 300, y: 150), count: 1)
        #expect(selection(model, is: nil, 2, 6))
    }

    @Test(.timeLimit(.minutes(1))) func handleDragResizesTheEditAsOneUndoStep() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        undo.beginUndoGrouping()
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        undo.endUndoGrouping()
        let mute = try #require(model.selectedEdit)
        #expect(mute.decision != .adjusted)

        let lanes = controller(model)
        #expect(lanes.grab(at: CGPoint(x: 300, y: 50)) == .handle(id: mute.id, isStart: false))
        lanes.begin(at: CGPoint(x: 300, y: 50), bothTracks: false)   // the end edge, 6 s
        lanes.move(to: CGPoint(x: 350, y: 50))
        lanes.move(to: CGPoint(x: 400, y: 50))
        undo.beginUndoGrouping()
        lanes.end(at: CGPoint(x: 400, y: 50), count: 1)
        undo.endUndoGrouping()

        let resized = try #require(model.plan?.edits.first { $0.id == mute.id })
        #expect(resized.startFrame == mute.startFrame)
        #expect(abs(resized.endFrame - model.frame(8)) <= 1)
        #expect(resized.decision == .adjusted)
        #expect(undo.undoActionName == "Adjust Edit")

        undo.undo()
        let restored = try #require(model.plan?.edits.first { $0.id == mute.id })
        #expect(restored.endFrame == mute.endFrame)
        #expect(restored.decision == mute.decision)
        #expect(undo.undoActionName == "Mute Selection", "the whole drag was one step")
    }

    @Test(.timeLimit(.minutes(1))) func touchReachTakesTheNearestHandleAndTheMouseTheStartEdge() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 4.16)   // 200 to 208 pt
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)

        let p = CGPoint(x: 205, y: 50)   // 5 pt from the start, 3 from the end
        #expect(controller(model).grab(at: p) == .handle(id: mute.id, isStart: true))
        #expect(controller(model, reach: .touch).grab(at: p) == .handle(id: mute.id, isStart: false))
        let past = CGPoint(x: 220, y: 50)   // 12 pt past the end
        #expect(controller(model, reach: .touch).grab(at: past) == .handle(id: mute.id, isStart: false))
        #expect(controller(model).grab(at: past) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func silenceEdgeDragTrimsTheSelectedMuteAsOneUndoStep() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        var plan = try #require(model.plan)
        let silence = Mute(track: 0, startFrame: model.frame(8), endFrame: model.frame(10), fadeFrames: 0, kind: "silence")
        plan.silenceMutes = [silence]
        undo.beginUndoGrouping()
        model.editsChanged(plan, actionName: "Remove Silence")
        undo.endUndoGrouping()
        model.rangeSelection = nil

        let lanes = controller(model)
        let endEdge = CGPoint(x: 500, y: 50)   // 10 s on track A
        #expect(lanes.grab(at: endEdge) == nil, "an unselected mute has no edges to drag")
        model.selectedSilence = .init(track: 0, startFrame: silence.startFrame, endFrame: silence.endFrame)
        #expect(lanes.grab(at: CGPoint(x: 398, y: 50)) == .silence(isStart: true))
        #expect(lanes.grab(at: CGPoint(x: 504, y: 50)) == .silence(isStart: false))
        #expect(lanes.grab(at: CGPoint(x: 500, y: 150)) == nil, "the edges are on the mute's own track")

        lanes.begin(at: endEdge, bothTracks: false)
        lanes.move(to: CGPoint(x: 550, y: 50))
        lanes.move(to: CGPoint(x: 600, y: 50))
        undo.beginUndoGrouping()
        lanes.end(at: CGPoint(x: 600, y: 50), count: 1)
        undo.endUndoGrouping()

        let trimmed = try #require(model.plan?.silenceMutes.first)
        #expect(trimmed.startFrame == silence.startFrame)
        #expect(abs(trimmed.endFrame - model.frame(12)) <= 1)
        #expect(model.selectedSilenceMute == trimmed, "the mute stays selected at its new edges")
        #expect(model.rangeSelection == nil, "the press did not start a selection")
        #expect(undo.undoActionName == "Adjust Silence")

        undo.undo()
        #expect(model.plan?.silenceMutes == [silence])
        #expect(undo.undoActionName == "Remove Silence", "the whole drag was one step")
    }

    @Test(.timeLimit(.minutes(1))) func touchReachTakesTheNearerSilenceEdgeAndTheMouseTheStartEdge() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        var plan = try #require(model.plan)
        let silence = Mute(track: 0, startFrame: model.frame(8), endFrame: model.frame(8.16), fadeFrames: 0, kind: "silence")   // 400 to 408 pt
        plan.silenceMutes = [silence]
        model.editsChanged(plan, actionName: "Remove Silence")
        model.rangeSelection = nil
        model.selectedSilence = .init(track: 0, startFrame: silence.startFrame, endFrame: silence.endFrame)

        let p = CGPoint(x: 405, y: 50)   // 5 pt from the start, 3 from the end
        #expect(controller(model).grab(at: p) == .silence(isStart: true))
        #expect(controller(model, reach: .touch).grab(at: p) == .silence(isStart: false))
    }

    @Test(.timeLimit(.minutes(1))) func audibleEdgeDragMovesTheMuteBesideItAsOneUndoStep() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        var plan = try #require(model.plan)
        let first = Mute(track: 0, startFrame: model.frame(2), endFrame: model.frame(5), fadeFrames: 0, kind: "silence")
        let second = Mute(track: 0, startFrame: model.frame(10), endFrame: model.frame(12), fadeFrames: 0, kind: "silence")
        plan.silenceMutes = [first, second]
        undo.beginUndoGrouping()
        model.editsChanged(plan, actionName: "Remove Silence")
        undo.endUndoGrouping()
        model.rangeSelection = nil

        let lanes = controller(model)
        let startEdge = CGPoint(x: 250, y: 70)   // 5 s on track A, below the move handle
        #expect(lanes.grab(at: startEdge) == nil, "an unselected section has no edges to drag")
        lanes.begin(at: CGPoint(x: 350, y: 70), bothTracks: false)   // a click at 7 s selects the section
        lanes.end(at: CGPoint(x: 350, y: 70), count: 1)
        try #require(model.selectedAudible == .init(track: 0, startFrame: first.endFrame, endFrame: second.startFrame))
        #expect(lanes.grab(at: CGPoint(x: 252, y: 70)) == .audible(isStart: true))
        #expect(lanes.grab(at: CGPoint(x: 504, y: 70)) == .audible(isStart: false))
        #expect(lanes.grab(at: CGPoint(x: 250, y: 150)) == nil, "the edges are on the section's own track")

        lanes.begin(at: startEdge, bothTracks: false)
        lanes.move(to: CGPoint(x: 225, y: 70))
        lanes.move(to: CGPoint(x: 200, y: 70))   // 4 s
        undo.beginUndoGrouping()
        lanes.end(at: CGPoint(x: 200, y: 70), count: 1)
        undo.endUndoGrouping()

        let mutes = try #require(model.plan?.silenceMutes)
        #expect(mutes.count == 2)
        #expect(mutes.first?.startFrame == first.startFrame)
        #expect(abs((mutes.first?.endFrame ?? 0) - model.frame(4)) <= 1, "the mute before the edge gave way")
        #expect(mutes.last == second)
        #expect(model.selectedAudible?.startFrame == mutes.first?.endFrame)
        #expect(model.selectedAudible?.endFrame == second.startFrame, "the section stays selected at its new edges")
        #expect(model.rangeSelection == nil, "the press did not start a selection")
        #expect(undo.undoActionName == "Adjust Audio Section")

        undo.undo()
        #expect(model.plan?.silenceMutes == [first, second])
        #expect(undo.undoActionName == "Remove Silence", "the whole drag was one step")
    }

    @Test(.timeLimit(.minutes(1))) func audibleMoveHandleDragMovesTheWholeClip() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        var plan = try #require(model.plan)
        plan.silenceMutes = [Mute(track: 0, startFrame: model.frame(2), endFrame: model.frame(5), fadeFrames: 0, kind: "silence"),
                             Mute(track: 0, startFrame: model.frame(10), endFrame: model.frame(12), fadeFrames: 0, kind: "silence")]
        model.editsChanged(plan, actionName: "Remove Silence")
        model.rangeSelection = nil
        let lanes = controller(model)
        lanes.tap(at: CGPoint(x: 350, y: 70), count: 1)   // select 5-10 s on track A
        let sel = try #require(model.selectedAudible)

        // The handle sits in the section's top right corner: 474-496 pt across, 27-43 down.
        let handle = CGPoint(x: 485, y: 35)
        #expect(lanes.grab(at: handle) == .audibleMove(sel))
        #expect(lanes.grab(at: CGPoint(x: 485, y: 70)) == nil, "below the handle is the section itself")

        lanes.begin(at: handle, bothTracks: false)
        #expect(model.selectedAudible == nil)
        #expect(selection(model, is: 0, 5, 10), "the press turns the section into a range selection")
        lanes.move(to: CGPoint(x: 935, y: 35))   // 9 s later
        #expect(abs((model.moveGhost?.start ?? 0) - 14) < 0.001)
        lanes.end(at: CGPoint(x: 935, y: 35), count: 1)

        #expect(model.moveGhost == nil)
        let after = try #require(model.plan)
        let move = try #require(after.moves.first)
        #expect(move.track == 0 && move.startFrame == sel.startFrame && move.endFrame == sel.endFrame)
        #expect(abs(after.destination(move) - model.frame(14)) <= 2)
        #expect(model.selectedMoveID == move.id)
    }

    @Test(.timeLimit(.minutes(1))) func chapterDragMovesItAndATapSelectsItWithoutMoving() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.playhead = 10
        model.addChapterAtPlayhead()
        let mark = try #require(model.selectedChapter)
        model.selectedChapterID = nil
        model.rangeSelection = .init(track: 0, start: 1, end: 2)

        var lanes = controller(model)
        lanes.begin(at: CGPoint(x: 520, y: 10), bothTracks: false)   // on its flag
        lanes.move(to: CGPoint(x: 522, y: 10))   // inside the slop
        lanes.end(at: CGPoint(x: 522, y: 10), count: 1)
        #expect(model.selectedChapterID == mark.id)
        #expect(model.rangeSelection == nil)
        let tapped = try #require(model.chapters.first { $0.id == mark.id })
        #expect(abs(model.outputSeconds(tapped) - 10) < 0.001)

        lanes = controller(model)   // reset the viewport after chapter selection
        lanes.begin(at: CGPoint(x: 500, y: 50), bothTracks: false)   // on its line in track A
        lanes.move(to: CGPoint(x: 550, y: 50))
        lanes.move(to: CGPoint(x: 600, y: 50))
        lanes.end(at: CGPoint(x: 600, y: 50), count: 1)
        let moved = try #require(model.chapters.first { $0.id == mark.id })
        #expect(abs(model.outputSeconds(moved) - 12) < 0.01)
    }

    @Test(.timeLimit(.minutes(1))) func movedClipDragRepositionsIt() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 1, start: 2, end: 3)
        model.moveSelection(toOutput: model.frame(14))
        let clip = try #require(model.selectedMove)
        let dest = try #require(model.plan?.destination(clip))
        let lanes = controller(model)
        let x = lanes.xFor(model.displayTime(ofOutput: dest)) + 10
        model.selectedMoveID = nil
        guard case .clip(let id, _)? = lanes.grab(at: CGPoint(x: x, y: 150)) else {
            Issue.record("expected the moved clip")
            return
        }
        #expect(id == clip.id)
        #expect(model.selectedMoveID == nil, "hit-testing leaves the clip unselected")

        lanes.begin(at: CGPoint(x: x, y: 150), bothTracks: false)
        lanes.move(to: CGPoint(x: x + 100, y: 150))   // 2 s later
        lanes.end(at: CGPoint(x: x + 100, y: 150), count: 1)
        let plan = try #require(model.plan)
        let moved = try #require(plan.moves.first { $0.id == clip.id })
        #expect(abs(plan.destination(moved) - (dest + model.frame(2))) <= 2)
        #expect(model.selectedMoveID == clip.id)
    }

    @Test(.timeLimit(.minutes(1))) func clickingAMovedClipClearsTheRange() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 1, start: 2, end: 3)
        model.moveSelection(toOutput: model.frame(14))
        let clip = try #require(model.selectedMove)
        let before = try #require(model.plan)
        let lanes = controller(model)
        let point = CGPoint(x: lanes.xFor(model.displayTime(ofOutput: before.destination(clip))) + 10, y: 150)
        model.selectedMoveID = nil
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        try #require(model.passScope != nil)

        lanes.begin(at: point, bothTracks: false)
        lanes.end(at: point, count: 1)
        #expect(model.selectedMoveID == clip.id)
        #expect(model.rangeSelection == nil)
        #expect(model.passScope == nil, "the next pass covers the whole episode")
        #expect(model.plan?.moves == before.moves)
    }

    @Test(.timeLimit(.minutes(1))) func whileAPassRunsOnlySelectionDragsChangeAnything() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        model.playhead = 10
        model.addChapterAtPlayhead()
        let mark = try #require(model.selectedChapter)
        model.rangeSelection = .init(track: 1, start: 2, end: 3)
        model.moveSelection(toOutput: model.frame(14))
        let clip = try #require(model.selectedMove)

        let plan = try #require(model.plan)
        let lanes = controller(model)
        let markX = lanes.xFor(model.displayTime(mark))
        let chapterLine = CGPoint(x: markX, y: 50)
        let chapterFlag = CGPoint(x: markX + 20, y: 10)
        let clipX = lanes.xFor(model.displayTime(ofOutput: plan.destination(clip)))
        let clipPoint = CGPoint(x: clipX + 10, y: 150)
        #expect(lanes.grab(at: chapterLine) == .chapter(mark.id))
        #expect(lanes.grab(at: chapterFlag) == .chapter(mark.id))
        #expect(lanes.grab(at: clipPoint) != nil)
        model.selectedEditID = mute.id
        model.selectedChapterID = nil
        model.selectedMoveID = nil
        model.status = .busy("Testing")

        func drag(_ from: CGPoint, by dx: CGFloat) {
            let lanes = controller(model)
            let to = CGPoint(x: from.x + dx, y: from.y)
            lanes.begin(at: from, bothTracks: false)
            lanes.move(to: to)
            lanes.end(at: to, count: 1)
        }

        let handle = CGPoint(x: 300, y: 50)
        #expect(lanes.grab(at: handle) == nil)
        #expect(lanes.grab(at: chapterLine) == nil)
        #expect(lanes.grab(at: chapterFlag) == nil)
        #expect(lanes.grab(at: clipPoint) == nil)
        drag(handle, by: 100)
        drag(chapterFlag, by: 100)
        #expect(model.selectedChapterID == mark.id, "a press on a chapter still selects it")
        #expect(model.rangeSelection == nil)
        drag(clipPoint, by: 100)
        #expect(model.selectedMoveID == clip.id, "a press on a clip still selects it")
        #expect(model.rangeSelection == nil)
        #expect(model.plan?.edits == plan.edits)
        #expect(model.plan?.chapters == plan.chapters)
        #expect(model.plan?.moves == plan.moves)

        drag(CGPoint(x: 100, y: 150), by: 200)   // a selection on track B
        #expect(selection(model, is: 1, 2, 6))
    }

    @Test(.timeLimit(.minutes(1))) func cancellingAHandleDragCommitsItWhereItIsAsOneUndoStep() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        undo.beginUndoGrouping()
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        undo.endUndoGrouping()
        let mute = try #require(model.selectedEdit)

        let lanes = controller(model)
        lanes.begin(at: CGPoint(x: 300, y: 50), bothTracks: false)   // the end edge, 6 s
        lanes.move(to: CGPoint(x: 400, y: 50))
        undo.beginUndoGrouping()
        lanes.cancel(at: CGPoint(x: 700, y: 50))
        undo.endUndoGrouping()

        let kept = try #require(model.plan?.edits.first { $0.id == mute.id })
        #expect(abs(kept.endFrame - model.frame(8)) <= 1, "the edge stays at its last move, not at the cancel point")
        #expect(kept.decision == .adjusted)
        #expect(undo.undoActionName == "Adjust Edit")
        lanes.move(to: CGPoint(x: 500, y: 50))
        #expect(model.plan?.edits.first { $0.id == mute.id }?.endFrame == kept.endFrame, "the drag is over")

        undo.undo()
        let restored = try #require(model.plan?.edits.first { $0.id == mute.id })
        #expect(restored.endFrame == mute.endFrame)
        #expect(undo.undoActionName == "Mute Selection", "the cancelled drag was one step")
    }

    @Test(.timeLimit(.minutes(1))) func cancellingASilenceEdgeDragCommitsItWhereItIsAsOneUndoStep() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        var plan = try #require(model.plan)
        let silence = Mute(track: 0, startFrame: model.frame(8), endFrame: model.frame(10), fadeFrames: 0, kind: "silence")
        plan.silenceMutes = [silence]
        undo.beginUndoGrouping()
        model.editsChanged(plan, actionName: "Remove Silence")
        undo.endUndoGrouping()
        model.rangeSelection = nil
        model.selectedSilence = .init(track: 0, startFrame: silence.startFrame, endFrame: silence.endFrame)

        let lanes = controller(model)
        lanes.begin(at: CGPoint(x: 500, y: 50), bothTracks: false)   // the end edge, 10 s on track A
        lanes.move(to: CGPoint(x: 600, y: 50))
        undo.beginUndoGrouping()
        lanes.cancel(at: CGPoint(x: 800, y: 50))
        undo.endUndoGrouping()

        let kept = try #require(model.plan?.silenceMutes.first)
        #expect(abs(kept.endFrame - model.frame(12)) <= 1, "the edge stays at its last move when cancelled")
        #expect(model.selectedSilenceMute == kept)
        #expect(undo.undoActionName == "Adjust Silence")
        lanes.move(to: CGPoint(x: 700, y: 50))
        #expect(model.plan?.silenceMutes.first == kept, "the drag is over")

        undo.undo()
        #expect(model.plan?.silenceMutes == [silence])
        #expect(undo.undoActionName == "Remove Silence", "the cancelled drag was one step")
    }

    @Test(.timeLimit(.minutes(1))) func cancellingAClipDragCommitsItWhereItIs() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 1, start: 2, end: 3)
        model.moveSelection(toOutput: model.frame(14))
        let clip = try #require(model.selectedMove)
        let dest = try #require(model.plan?.destination(clip))
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo

        let lanes = controller(model)
        let x = lanes.xFor(model.displayTime(ofOutput: dest)) + 10
        lanes.begin(at: CGPoint(x: x, y: 150), bothTracks: false)
        lanes.move(to: CGPoint(x: x + 100, y: 150))   // 2 s later
        undo.beginUndoGrouping()
        lanes.cancel(at: CGPoint(x: x + 300, y: 150))
        undo.endUndoGrouping()

        let plan = try #require(model.plan)
        let moved = try #require(plan.moves.first { $0.id == clip.id })
        #expect(abs(plan.destination(moved) - (dest + model.frame(2))) <= 2)
        #expect(undo.undoActionName == "Move Audio")
        lanes.move(to: CGPoint(x: x + 200, y: 150))
        #expect(model.plan?.moves == plan.moves, "the drag is over")

        undo.undo()
        let restored = try #require(model.plan?.moves.first { $0.id == clip.id })
        #expect(model.plan?.destination(restored) == dest)
    }

    @Test(.timeLimit(.minutes(1))) func cancellingAChapterDragKeepsTheMoveAndAnUnmovedPressDoesNothing() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.playhead = 10
        model.addChapterAtPlayhead()
        let mark = try #require(model.selectedChapter)
        model.selectedChapterID = nil
        model.rangeSelection = .init(track: 0, start: 1, end: 2)

        var lanes = controller(model)
        lanes.begin(at: CGPoint(x: 500, y: 10), bothTracks: false)   // on its flag
        lanes.move(to: CGPoint(x: 502, y: 10))   // inside the slop
        lanes.cancel(at: CGPoint(x: 502, y: 10))
        #expect(model.selectedChapterID == nil, "a cancelled press is not a tap")
        #expect(selection(model, is: 0, 1, 2))
        let untouched = try #require(model.chapters.first { $0.id == mark.id })
        #expect(abs(model.outputSeconds(untouched) - 10) < 0.001)

        lanes = controller(model)
        lanes.begin(at: CGPoint(x: 500, y: 10), bothTracks: false)
        lanes.move(to: CGPoint(x: 600, y: 10))   // 12 s
        lanes.cancel(at: CGPoint(x: 900, y: 10))
        let moved = try #require(model.chapters.first { $0.id == mark.id })
        #expect(abs(model.outputSeconds(moved) - 12) < 0.01, "the mark stays at its last move, not at the cancel point")
        lanes.move(to: CGPoint(x: 700, y: 10))
        let after = try #require(model.chapters.first { $0.id == mark.id })
        #expect(abs(model.outputSeconds(after) - 12) < 0.01, "the drag is over")
    }

    @Test(.timeLimit(.minutes(1))) func cancellingASelectionDragDropsAMoveAndKeepsADrawnSelection() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let before = try #require(model.plan)
        let range = MultitrackEditorModel.RangeSelection(track: 0, start: 4, end: 6)
        model.rangeSelection = range
        model.playhead = 1

        var lanes = controller(model)
        #expect(lanes.grab(at: CGPoint(x: 250, y: 50)) == .selection(range))
        lanes.begin(at: CGPoint(x: 250, y: 50), bothTracks: false)   // inside the selection
        lanes.move(to: CGPoint(x: 450, y: 50))
        #expect(model.moveGhost != nil)
        lanes.cancel(at: CGPoint(x: 450, y: 50))
        #expect(model.moveGhost == nil)
        #expect(model.plan?.moves == before.moves, "nothing was moved")
        #expect(selection(model, is: 0, 4, 6))

        // A selection being drawn stays as it was at the last move.
        model.rangeSelection = nil
        lanes = controller(model)
        lanes.begin(at: CGPoint(x: 100, y: 150), bothTracks: false)   // 2 s on track B
        lanes.move(to: CGPoint(x: 300, y: 150))
        lanes.cancel(at: CGPoint(x: 400, y: 150))
        #expect(selection(model, is: 1, 2, 6))
        lanes.move(to: CGPoint(x: 500, y: 150))
        #expect(selection(model, is: 1, 2, 6), "the drag is over")

        // A press that never left the slop is not a tap: nothing is cleared and the playhead stays.
        lanes = controller(model)
        lanes.begin(at: CGPoint(x: 800, y: 50), bothTracks: false)
        lanes.cancel(at: CGPoint(x: 800, y: 50))
        #expect(selection(model, is: 1, 2, 6))
        #expect(model.playhead == 1)
    }

    @Test(.timeLimit(.minutes(1))) func beginSelectionOverASelectedEditsHandleDrawsASelection() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        let before = try #require(model.plan)
        let undo = UndoManager()   // attached after the mute, so any step is the drag's
        model.undoManager = undo

        var lanes = controller(model)
        let edge = CGPoint(x: 300, y: 50)   // the mute's end edge, 6 s
        try #require(lanes.grab(at: edge) == .handle(id: mute.id, isStart: false))
        lanes.beginSelection(at: edge, bothTracks: false)
        lanes.move(to: CGPoint(x: 400, y: 50))
        #expect(selection(model, is: 0, 6, 8))
        lanes.end(at: CGPoint(x: 450, y: 50), count: 1)
        #expect(selection(model, is: 0, 6, 9))
        #expect(model.plan?.edits == before.edits, "the edit retains its bounds")
        #expect(!undo.canUndo, "drawing a selection leaves undo history empty")

        // From the ruler, or when asked, it covers both tracks.
        lanes = controller(model)
        lanes.beginSelection(at: CGPoint(x: 100, y: 10), bothTracks: false)
        lanes.move(to: CGPoint(x: 300, y: 50))
        lanes.end(at: CGPoint(x: 300, y: 50), count: 1)
        #expect(selection(model, is: nil, 2, 6))
        lanes = controller(model)
        lanes.beginSelection(at: CGPoint(x: 100, y: 150), bothTracks: true)
        lanes.move(to: CGPoint(x: 200, y: 150))
        lanes.end(at: CGPoint(x: 200, y: 150), count: 1)
        #expect(selection(model, is: nil, 2, 4))

        // Range selection stays available during a pass.
        model.status = .busy("Testing")
        lanes = controller(model)
        lanes.beginSelection(at: edge, bothTracks: false)
        lanes.move(to: CGPoint(x: 350, y: 50))
        lanes.end(at: CGPoint(x: 350, y: 50), count: 1)
        #expect(selection(model, is: 0, 6, 7))
        #expect(model.plan?.edits == before.edits)
    }

    @Test(.timeLimit(.minutes(1))) func beginSelectionOverASelectedAudibleSectionsEdgeOrMoveHandleDrawsASelection() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        var plan = try #require(model.plan)
        let first = Mute(track: 0, startFrame: model.frame(2), endFrame: model.frame(5), fadeFrames: 0, kind: "silence")
        let second = Mute(track: 0, startFrame: model.frame(10), endFrame: model.frame(12), fadeFrames: 0, kind: "silence")
        plan.silenceMutes = [first, second]
        model.editsChanged(plan, actionName: "Remove Silence")
        model.rangeSelection = nil
        let before = try #require(model.plan)
        let undo = UndoManager()   // attached after the mutes, so any step is the drag's
        model.undoManager = undo

        var lanes = controller(model)
        lanes.tap(at: CGPoint(x: 350, y: 70), count: 1)   // select 5-10 s on track A
        let sel = try #require(model.selectedAudible)
        let edge = CGPoint(x: 250, y: 70), handle = CGPoint(x: 485, y: 35)
        try #require(lanes.grab(at: edge) == .audible(isStart: true))
        try #require(lanes.grab(at: handle) == .audibleMove(sel))

        // Drawing from the start edge preserves the neighboring mute's bounds.
        lanes.beginSelection(at: edge, bothTracks: false)
        lanes.move(to: CGPoint(x: 150, y: 70))   // 3 s
        lanes.end(at: CGPoint(x: 150, y: 70), count: 1)
        #expect(selection(model, is: 0, 3, 5))
        #expect(model.plan?.silenceMutes == [first, second], "the section's edge stays where it was")

        // Drawing from the move handle leaves the clip in place.
        lanes = controller(model)
        lanes.tap(at: CGPoint(x: 350, y: 70), count: 1)
        try #require(model.selectedAudible == sel)
        lanes.beginSelection(at: handle, bothTracks: false)
        lanes.move(to: CGPoint(x: 685, y: 35))   // 13.7 s
        #expect(model.moveGhost == nil, "the clip is not picked up")
        lanes.endSelection(at: CGPoint(x: 685, y: 35))
        #expect(selection(model, is: 0, 9.7, 13.7))
        #expect(model.plan?.moves == before.moves, "the clip stays where it is")
        #expect(model.plan?.silenceMutes == [first, second])
        #expect(!undo.canUndo, "drawing a selection leaves undo history empty")
    }

    @Test(.timeLimit(.minutes(1))) func aSelectionFromBeginSelectionStaysWithinTheAudio() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        try #require(!model.collapsed, "display seconds are source seconds")
        try #require(abs(model.duration - 20) < 0.001)

        // Past the start and past the end while moving, and on release.
        var lanes = controller(model, reach: .touch)
        lanes.beginSelection(at: CGPoint(x: 250, y: 50), bothTracks: false)   // 5 s
        lanes.move(to: CGPoint(x: -300, y: 50))   // −6 s
        #expect(selection(model, is: 0, 0, 5))
        lanes.move(to: CGPoint(x: 1400, y: 50))   // 28 s
        #expect(selection(model, is: 0, 5, 20))
        lanes.endSelection(at: CGPoint(x: -300, y: 50))
        #expect(selection(model, is: 0, 0, 5))

        lanes = controller(model, reach: .touch)
        lanes.beginSelection(at: CGPoint(x: 250, y: 50), bothTracks: false)
        lanes.move(to: CGPoint(x: -300, y: 50))
        lanes.endSelection(at: CGPoint(x: 1400, y: 50))
        #expect(selection(model, is: 0, 5, 20))

        // A start past the end of the audio, with the view zoomed out beyond it.
        lanes = controller(model, reach: .touch)
        model.viewDuration = 40   // 0–40 s, 25 pt a second
        lanes.beginSelection(at: CGPoint(x: 900, y: 50), bothTracks: false)   // 36 s
        lanes.endSelection(at: CGPoint(x: 100, y: 50))   // 4 s
        #expect(selection(model, is: 0, 4, 20))
    }

    @Test(.timeLimit(.minutes(1))) func cancellingAnAudibleEdgeDragKeepsItAtItsLastMoveAsOneUndoStep() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        var plan = try #require(model.plan)
        let first = Mute(track: 0, startFrame: model.frame(2), endFrame: model.frame(5), fadeFrames: 0, kind: "silence")
        let second = Mute(track: 0, startFrame: model.frame(10), endFrame: model.frame(12), fadeFrames: 0, kind: "silence")
        plan.silenceMutes = [first, second]
        undo.beginUndoGrouping()
        model.editsChanged(plan, actionName: "Remove Silence")
        undo.endUndoGrouping()
        model.rangeSelection = nil

        let lanes = controller(model)
        lanes.tap(at: CGPoint(x: 350, y: 70), count: 1)   // select 5-10 s on track A
        try #require(model.selectedAudible == .init(track: 0, startFrame: first.endFrame, endFrame: second.startFrame))
        lanes.begin(at: CGPoint(x: 252, y: 70), bothTracks: false)   // its start edge
        lanes.move(to: CGPoint(x: 200, y: 70))   // 4 s
        undo.beginUndoGrouping()
        lanes.cancel(at: CGPoint(x: 100, y: 70))
        undo.endUndoGrouping()

        let kept = try #require(model.plan?.silenceMutes.first)
        #expect(abs(kept.endFrame - model.frame(4)) <= 1, "the edge stays at its last move")
        #expect(undo.undoActionName == "Adjust Audio Section", "the drag was committed")
        lanes.move(to: CGPoint(x: 150, y: 70))
        #expect(model.plan?.silenceMutes.first == kept, "the drag is over")
        undo.undo()
        #expect(model.plan?.silenceMutes == [first, second])
        #expect(undo.undoActionName == "Remove Silence", "the whole drag was one step")
    }

    @Test(.timeLimit(.minutes(1))) func pencilReachIsPreciseAndTakesTheNearestHandle() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 4.16)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        let point = CGPoint(x: 205, y: 50)
        let past = CGPoint(x: 220, y: 50)
        try #require(controller(model, reach: .mouse).grab(at: point) == .handle(id: mute.id, isStart: true))
        try #require(controller(model, reach: .touch).grab(at: past) == .handle(id: mute.id, isStart: false))

        let reach = LaneInteractionController.Reach.pencil
        #expect(reach.handle == 8)
        #expect(reach.chapterLine == 6)
        #expect(reach.flagLeading == 6)
        #expect(reach.flagTrailing == 6)
        #expect(reach.flagAsDrawn)
        #expect(reach.slop == 4)
        #expect(reach.nearestHandle)
        let lanes = controller(model, reach: reach)
        #expect(lanes.grab(at: point) == .handle(id: mute.id, isStart: false))
        #expect(lanes.grab(at: CGPoint(x: 215, y: 50)) == .handle(id: mute.id, isStart: false))
        #expect(lanes.grab(at: past) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func deletingARangeCutsBothTracksAndAcceptsTheProposalsInsideItAsOneUndoStep() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let inside = try proposed(model, .filler, .track(0), 5, 5.3)
        let edge = try proposed(model, .filler, .track(1), 7.99, 8.015)
        let outside = try proposed(model, .filler, .track(0), 8.1, 8.4)
        var rejected = try proposed(model, .filler, .track(0), 6, 6.2)
        rejected.decision = .rejected
        var plan = try #require(model.plan)
        plan.edits = [inside, rejected, edge, outside]
        model.editsChanged(plan, actionName: "Test")
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        let before = try #require(model.plan)
        try #require(before.edits == plan.edits)
        try #require(!undo.canUndo)
        model.rangeSelection = .init(track: 0, start: 4, end: 8)

        undo.beginUndoGrouping()
        controller(model, reach: .touch).deleteRange(from: 4, to: 8)
        undo.endUndoGrouping()

        let after = try #require(model.plan)
        for proposal in [inside, edge] {
            let accepted = try #require(after.edits.first { $0.id == proposal.id })
            #expect(accepted.isEnabled)
            #expect(accepted.decision == .accepted)
        }
        for proposal in [outside, rejected] {
            #expect(after.edits.first { $0.id == proposal.id } == before.edits.first { $0.id == proposal.id })
        }
        let added = after.edits.filter { $0.note == "added by you" }
        try #require(added.count == 1)
        let cut = try #require(added.first)
        #expect(cut.kind == .manual)
        #expect(cut.isEnabled)
        #expect(cut.scope == .both)
        let start = model.frame(4), end = model.frame(8)
        #expect(cut.startFrame == start)
        #expect(cut.endFrame == end)
        #expect(after.cuts.contains { $0.startFrame <= start && $0.endFrame >= end })
        #expect(undo.undoActionName == "Delete Range")
        #expect(model.rangeSelection == nil)

        undo.undo()
        #expect(model.plan?.edits == before.edits)
        #expect(model.plan?.cuts == before.cuts)
        #expect(!undo.canUndo)
    }

    @Test(.timeLimit(.minutes(1))) func deletingARangeAddsNoCutWhereAnAcceptedCutCoversFourFifthsOfIt() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let plan = try #require(model.plan)
        let f = model.frame
        func deleting(_ proposal: ReviewEdit, silenceMutes: [Mute] = []) -> EditPlan {
            var p = plan
            p.edits = [proposal]
            p.silenceMutes = silenceMutes
            return LaneInteractionController.deleting(f(4), f(9), slack: f(0.02), fade: f(0.01), from: p).plan
        }

        let fourFifths = try proposed(model, .falseStart, .both, 4, 8)
        try #require(fourFifths.proposal != nil && !fourFifths.isEnabled && fourFifths.decision == nil)
        try #require((fourFifths.endFrame - fourFifths.startFrame) * 5 == (f(9) - f(4)) * 4)
        let covered = deleting(fourFifths)
        #expect(covered.edits.count == 1)
        let accepted = try #require(covered.edits.first)
        #expect(accepted.id == fourFifths.id)
        #expect(accepted.isEnabled)
        #expect(accepted.decision == .accepted)
        #expect(!covered.edits.contains { $0.kind == .manual })

        let threeQuarters = try proposed(model, .falseStart, .both, 4, 7.75)
        let partial = deleting(threeQuarters)
        #expect(partial.edits.count == 2)
        let cut = try #require(partial.edits.first { $0.kind == .manual })
        #expect(cut.scope == .both)
        #expect(cut.startFrame == f(4))
        #expect(cut.endFrame == f(9))
        #expect(cut.fadeFrames == f(0.01))

        let filler = try proposed(model, .filler, .track(0), 4, 9)
        let silence = Mute(track: 1, startFrame: f(3), endFrame: f(10), fadeFrames: 0, kind: "silence")
        let promoted = deleting(filler, silenceMutes: [silence])
        #expect(promoted.edits.count == 1)
        let promotedEdit = try #require(promoted.edits.first)
        #expect(promotedEdit.id == filler.id)
        #expect(promotedEdit.scope == .both)
        #expect(promotedEdit.isEnabled)
        #expect(promotedEdit.decision == .accepted)
    }

    @Test(.timeLimit(.minutes(1))) func deletingCountsCutsTheUserAlreadyMadeTowardCoverage() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let plan = try #require(model.plan)
        let f = model.frame
        func deleting(_ edit: ReviewEdit) -> (plan: EditPlan, selection: UUID?) {
            var p = plan
            p.edits = [edit]
            return LaneInteractionController.deleting(f(4), f(9), slack: f(0.02), fade: f(0.01), from: p)
        }
        var accepted = try proposed(model, .falseStart, .both, 4, 8)
        accepted.isEnabled = true
        accepted.decision = .accepted
        try #require(accepted.proposal != nil && accepted.isEnabled && accepted.scope == .both && accepted.decision == .accepted)
        try #require((accepted.endFrame - accepted.startFrame) * 5 == (f(9) - f(4)) * 4)
        let overAccepted = deleting(accepted)
        #expect(overAccepted.plan.edits == [accepted], "no second cut over an accepted one")
        #expect(overAccepted.selection == accepted.id)

        var adjusted = accepted
        adjusted.decision = .adjusted
        #expect(deleting(adjusted).plan.edits == [adjusted])

        let manual = ReviewEdit(kind: .manual, scope: .both, startFrame: f(4), endFrame: f(8), fadeFrames: f(0.01),
                                isEnabled: true, note: "added by you")
        #expect(deleting(manual).plan.edits == [manual])

        var undecided = accepted
        undecided.decision = nil   // an automatic cut that is on but not reviewed
        let overUndecided = deleting(undecided)
        let added = try #require(overUndecided.plan.edits.first { $0.kind == .manual })
        #expect(overUndecided.plan.edits.first { $0.id == undecided.id } == undecided)
        #expect(overUndecided.selection == added.id)

        var oneTrack = accepted
        oneTrack.scope = .track(0)
        #expect(deleting(oneTrack).plan.edits.contains { $0.kind == .manual }, "a mute of one track removes no time")

        var short = accepted
        short.endFrame = f(7.75)
        #expect(deleting(short).plan.edits.contains { $0.kind == .manual }, "three quarters is not enough")

        // Through the lanes, with cuts shown in place so the accepted cut is visible.
        let restore = setTightened(true, model)
        defer { restore() }
        var withCut = plan
        withCut.edits = [accepted]
        model.editsChanged(withCut, actionName: "Test")
        try #require(!model.collapsed && model.plan?.edits == [accepted])
        model.selectedEditID = nil
        #expect(controller(model).deleteRange(from: 4, to: 9))
        #expect(model.plan?.edits.map { $0.id } == [accepted.id])
        #expect(model.selectedEditID == accepted.id)
    }

    @Test(.timeLimit(.minutes(1))) func deletingARangeSelectsTheCutItAddsOrTheFirstProposalItAccepts() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let restore = setTightened(true, model)
        defer { restore() }
        model.rangeSelection = .init(track: 0, start: 12, end: 13)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        try #require(mute.scope == .track(0) && model.selectedEditID == mute.id)
        let lanes = controller(model)

        #expect(lanes.deleteRange(from: 4, to: 8))
        let cut = try #require(model.plan?.edits.first { $0.kind == .manual && $0.scope == .both })
        #expect(model.selectedEditID == cut.id, "the new cut is selected, as Cut does")

        let small = try proposed(model, .filler, .track(1), 14, 14.3)
        let big = try proposed(model, .falseStart, .both, 14.5, 18)
        var plan = try #require(model.plan)
        plan.edits += [small, big]
        model.editsChanged(plan, actionName: "Test")
        model.selectedEditID = mute.id
        try #require(!model.collapsed)
        try #require(model.plan?.edits.filter { $0.id == small.id || $0.id == big.id } == [small, big])
        #expect(lanes.deleteRange(from: 14, to: 18))
        #expect(model.plan?.edits.filter { $0.kind == .manual && $0.scope == .both }.count == 1, "no cut added")
        #expect(model.selectedEditID == small.id, "the first accepted proposal is selected")
    }

    @Test(.timeLimit(.minutes(1))) func deletingAcrossACollapsedJoinMeasuresCoverageInVisibleFrames() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let restore = setTightened(false, model)
        defer { restore() }
        let f = model.frame
        var repeatCut = try proposed(model, .repeatPhrase, .both, 5, 15)
        repeatCut.isEnabled = true
        var plan = try #require(model.plan)
        plan.edits = [repeatCut]
        model.editsChanged(plan, actionName: "Test")
        try #require(model.plan?.edits == [repeatCut] && repeatCut.decision == nil)
        try #require(model.collapsed)
        let start = model.sourceTime(4), end = model.sourceTime(6)
        try #require(start == 4 && end == 16)
        let lanes = controller(model)
        let shortStart = model.sourceTime(4.995), shortEnd = model.sourceTime(5.005)
        try #require(f(shortEnd) - f(shortStart) == f(10.01))
        #expect(!lanes.deleteRange(from: shortStart, to: shortEnd), "only 10 ms is visible across the join")
        try #require(model.plan?.edits == [repeatCut])

        lanes.deleteRange(from: start, to: end)

        let after = try #require(model.plan)
        #expect(after.cuts == [Cut(startFrame: f(4), endFrame: f(16))])
        #expect(after.edits.first { $0.id == repeatCut.id } == repeatCut)
        #expect(after.edits.contains { $0.kind == .manual && $0.scope == .both })

        var partial = plan
        partial.edits.append(try proposed(model, .falseStart, .both, 5, 15.75))
        let part = LaneInteractionController.deleting(f(4), f(16), slack: f(0.02), fade: f(0.01),
                                                    collapsedCuts: plan.cuts, from: partial).plan
        #expect(part.edits.contains { $0.kind == .manual }, "hidden frames add nothing to the proposal's coverage")

        var covering = plan
        covering.edits.append(try proposed(model, .falseStart, .both, 15, 16))
        let enough = LaneInteractionController.deleting(f(4.9), f(16), slack: f(0.02), fade: f(0.01),
                                                      collapsedCuts: plan.cuts, from: covering).plan
        #expect(enough.edits.first { $0.kind == .falseStart }?.decision == .accepted)
        #expect(!enough.edits.contains { $0.kind == .manual }, "one second covers most of the visible 1.1 seconds")

        let expanded = LaneInteractionController.deleting(f(4), f(16), slack: f(0.02), fade: f(0.01), from: plan).plan
        #expect(expanded.edits.contains { $0.kind == .manual }, "the undecided repeat does not qualify even when its whole span is visible")
    }

    @Test(.timeLimit(.minutes(1))) func deletingChecksCoverageAfterAllAcceptedMutesCanBePromoted() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let f = model.frame
        var a = try proposed(model, .filler, .track(0), 4, 4.45)
        var b = try proposed(model, .filler, .track(1), 4.2, 4.5)
        a.fadeFrames = f(0.01)
        b.fadeFrames = f(0.01)
        var plan = try #require(model.plan)
        plan.silenceMutes = [Mute(track: 1, startFrame: f(3), endFrame: f(4.25), fadeFrames: f(0.01), kind: "silence")]
        plan.edits = [a, b]
        try #require(!plan.otherTrackMuted(for: a))
        var enabled = plan
        enabled.edits[0].isEnabled = true
        enabled.edits[1].isEnabled = true
        try #require(enabled.otherTrackMuted(for: a))
        try #require(!enabled.otherTrackMuted(for: b))

        let after = LaneInteractionController.deleting(f(4), f(4.5), slack: f(0.02), fade: f(0.01), from: plan).plan

        #expect(after.edits.first { $0.id == a.id }?.scope == .both)
        #expect(after.edits.first { $0.id == a.id }?.decision == .accepted)
        #expect(after.edits.first { $0.id == b.id }?.decision == .accepted)
        #expect(!after.edits.contains { $0.kind == .manual })
    }

    @Test(.timeLimit(.minutes(1))) func deletingInvalidatesTheMoveHandleOfACutAudibleSection() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let restore = setTightened(true, model)
        defer { restore() }
        let lanes = controller(model)
        lanes.tap(at: CGPoint(x: 300, y: 50), count: 1)
        let original = try #require(model.selectedAudible)
        try #require(original.startFrame == model.frame(0) && original.endFrame == model.frame(20))
        let handle = CGPoint(x: 985, y: 35)
        try #require(lanes.grab(at: handle) == .audibleMove(original))

        lanes.deleteRange(from: 4, to: 8)

        #expect(model.plan?.cuts.contains { $0.startFrame == model.frame(4) && $0.endFrame == model.frame(8) } == true)
        #expect(model.selectedAudible == nil)
        #expect(lanes.grab(at: handle) != .audibleMove(original))
    }

    @Test(.timeLimit(.minutes(1))) func deletingARangeDoesNothingWhileBusyOrForUnderTwoHundredthsOfASecond() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let proposal = try proposed(model, .filler, .track(0), 5, 5.3)
        var plan = try #require(model.plan)
        plan.edits = [proposal]
        model.editsChanged(plan, actionName: "Test")
        let before = try #require(model.plan?.edits)
        try #require(before == [proposal])
        try #require(!model.isBusy)
        let lanes = controller(model, reach: .touch)

        let shortEnd = 5.01
        try #require(model.frame(shortEnd) - model.frame(5) < model.frame(0.02))
        #expect(!lanes.deleteRange(from: 5, to: shortEnd))
        #expect(model.plan?.edits == before)

        model.status = .busy("Testing")
        try #require(model.isBusy)
        lanes.deleteRange(from: 4, to: 8)
        #expect(model.plan?.edits == before)

        model.status = .ready
        lanes.deleteRange(from: 4, to: 8)
        #expect(model.plan?.edits.first { $0.id == proposal.id }?.decision == .accepted)
        #expect(model.plan?.edits.contains { $0.kind == .manual && $0.scope == .both } == true)
    }

    @Test(.timeLimit(.minutes(1))) func deletingAcceptsExactlyTwentyMillisecondsAtDifferentOffsets() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let lanes = controller(model)
        for start in [0.0, 1.0] {
            let end = start + 0.02
            let lo = model.frame(start), hi = model.frame(end)
            try #require(hi - lo == model.frame(0.02))
            try #require(model.plan?.cuts.contains { $0.startFrame == lo && $0.endFrame == hi } == false)

            #expect(lanes.deleteRange(from: start, to: end))
            #expect(model.plan?.cuts.contains { $0.startFrame == lo && $0.endFrame == hi } == true)
        }
    }

    #if os(iOS)
    private func freshDefaults() -> UserDefaults {
        let name = "LaneInteractionTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    /// A touch surface 1000 pt wide showing 0–20 s, with the iPad ruler and 100 pt lanes.
    private func surface(_ model: MultitrackEditorModel) -> LaneTouchSurface {
        model.viewStart = 0
        model.viewDuration = 20
        let view = LaneTouchSurface()
        view.configure(model: model, geometry: .init(width: 1000, rulerHeight: TrackLanesView.rulerHeight, laneHeight: 100))
        return view
    }

    /// A tap at `p` with no wait: the press is read and acted on at once.
    private func tap(_ touch: LaneTouchSurface, at p: CGPoint, count: Int = 1) {
        if let press = touch.capturePress(at: p) { touch.press(press, count: count) }
    }

    @Test(.timeLimit(.minutes(1))) func tappingAMovedClipClearsTheRange() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 1, start: 2, end: 3)
        model.moveSelection(toOutput: model.frame(14))
        let clip = try #require(model.selectedMove)
        let before = try #require(model.plan)
        let lanes = controller(model)
        let point = CGPoint(x: lanes.xFor(model.displayTime(ofOutput: before.destination(clip))) + 10, y: 150)
        model.selectedMoveID = nil
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        try #require(model.passScope != nil)

        tap(surface(model), at: point)
        #expect(model.selectedMoveID == clip.id)
        #expect(model.rangeSelection == nil)
        #expect(model.passScope == nil, "the next pass covers the whole episode")
        #expect(model.plan?.moves == before.moves)
    }

    /// Lets the model play without starting the audio engine. The player's position moves only when sought.
    private func playsSilently(_ model: MultitrackEditorModel) throws -> EditPlayer {
        let player = try #require(model.player)
        player.setPlaybackRequestObserver { _ in }
        model.playsAudio = true
        return player
    }

    private func advancePlayback(_ model: MultitrackEditorModel, player: EditPlayer, to time: Double) async throws {
        player.seek(to: model.frame(time))
        for _ in 0..<100 where model.playhead != time {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(model.isPlaying && model.playhead == time)
    }

    @Test(.timeLimit(.minutes(1))) func aPencilStrokeFromTheTimeBarNeverSelectsOrDeletes() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let before = try #require(model.plan)
        let undo = UndoManager()
        model.undoManager = undo
        let start = CGPoint(x: 400, y: 10)
        try #require(!model.isBusy && touch.dragTarget(at: start) == nil)
        try #require(model.rangeSelection == nil && !undo.canUndo)

        let offsets: [(CGFloat, CGFloat)] = [(-6, 0), (-300, 0), (6, 0), (300, 0), (-300, 150), (300, 150)]
        for (dx, dy) in offsets {
            let end = CGPoint(x: start.x + dx, y: start.y + dy)
            touch.pencilBegan(at: start)
            #expect(touch.pencilStrokeState(travel: dx, active: false, ending: false) == .began)
            let revision = model.pausedPlayheadRevision
            touch.pencilMoved(to: end)
            #expect(model.rangeSelection == nil)
            #expect(model.pausedPlayheadRevision == revision)
            #expect(abs(model.playhead - Double(end.x / 50)) < 0.001)
            touch.pencilEnded(at: end)
            #expect(model.rangeSelection == nil)
            #expect(model.plan?.edits == before.edits)
            #expect(model.plan?.cuts == before.cuts)
            #expect(!undo.canUndo)
            #expect(abs(model.playhead - Double(end.x / 50)) < 0.001)
        }

        let laneStart = CGPoint(x: 400, y: 50), laneEnd = CGPoint(x: 200, y: 50)
        try #require(touch.dragTarget(at: laneStart) == nil)
        touch.pencilBegan(at: laneStart)
        touch.pencilMoved(to: laneEnd)
        touch.pencilEnded(at: laneEnd)
        let added = try #require(model.plan?.edits.filter { $0.note == "added by you" })
        try #require(added.count == 1)
        let cut = try #require(added.first)
        #expect(cut.scope == .both)
        #expect(cut.startFrame == model.frame(4))
        #expect(cut.endFrame == model.frame(8))
    }

    @Test(.timeLimit(.minutes(1))) func aTouchInTheTimeBarSeeksAsItLandsAndTheTapDoesNotSeekAgain() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        let touch = surface(model)
        model.playhead = 1

        let finger = CGPoint(x: 600, y: 10)
        try #require(!model.isPlaying && model.selectedEditID == mute.id)
        let fingerRevision = model.pausedPlayheadRevision
        touch.touchBegan(at: finger)
        #expect(model.playhead == 12)
        #expect(model.selectedEditID == mute.id)
        #expect(model.pausedPlayheadRevision == fingerRevision)
        touch.touchEnded(at: finger)
        model.playhead = 3
        touch.touchBegan(at: CGPoint(x: 800, y: 50))   // Another touch lands while the tap is still pending.
        tap(touch, at: finger)
        #expect(model.playhead == 3)
        #expect(model.selectedEditID == nil)
        #expect(model.pausedPlayheadRevision == fingerRevision + 1)

        model.selectedEditID = mute.id
        try #require(model.selectedEditID == mute.id)
        let pencil = CGPoint(x: 700, y: 10)
        let press = try #require(touch.capturePress(at: pencil))
        touch.pencilBegan(at: pencil)
        #expect(model.playhead == 14)
        try #require(model.selectedEditID == nil)
        #expect(touch.pencilStrokeState(travel: 0, active: false, ending: true) == .failed)
        let revision = model.pausedPlayheadRevision
        touch.pencilLifted()
        model.playhead = 3
        model.selectedEditID = mute.id
        try #require(model.selectedEditID == mute.id)
        touch.press(press, count: 1)
        #expect(model.selectedEditID == mute.id)
        #expect(model.playhead == 3)
        #expect(model.pausedPlayheadRevision == revision)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aFingerLandingSeeksDuringPlaybackAndTheTapDoesNotSeekAgain(stopsBeforeTap: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let player = try playsSilently(model)
        model.play(from: 2)
        defer { model.stop() }
        try #require(model.isPlaying && player.position == model.frame(2))

        let point = CGPoint(x: 600, y: 10)
        let press = try #require(touch.capturePress(at: point))
        touch.touchBegan(at: point)
        #expect(player.position == model.frame(12))
        touch.fingerContactEnded()

        player.seek(to: model.frame(13))
        for _ in 0..<100 where model.playhead != 13 {
            try await Task.sleep(for: .milliseconds(20))
        }
        if stopsBeforeTap { model.stop() }
        try #require(model.isPlaying == !stopsBeforeTap && model.playhead == 13 && player.position == model.frame(13))
        let revision = model.pausedPlayheadRevision

        touch.press(press, count: 1)
        #expect(player.position == model.frame(13))
        #expect(model.playhead == 13)
        #expect(model.pausedPlayheadRevision == revision)
    }

    @Test(.timeLimit(.minutes(1))) func aPausedFingerTapDoesNotSeekAfterPlaybackStarts() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let player = try playsSilently(model)
        defer { model.stop() }
        try #require(!model.isPlaying)

        let point = CGPoint(x: 600, y: 10)
        let press = try #require(touch.capturePress(at: point))
        touch.touchBegan(at: point)
        try #require(model.playhead == 12 && !model.isPlaying)
        touch.fingerContactEnded()

        model.play(from: 3)
        try await advancePlayback(model, player: player, to: 4)
        try #require(player.position == model.frame(4) && player.position != model.frame(12))
        let revision = model.pausedPlayheadRevision
        touch.press(press, count: 1)
        #expect(player.position == model.frame(4))
        #expect(model.playhead == 4)
        #expect(model.pausedPlayheadRevision == revision)
    }

    @Test(.timeLimit(.minutes(1))) func aPencilScrubLeavesThePlayerAloneUntilTheTipLifts() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let player = try playsSilently(model)
        model.play(from: 1)
        defer { model.stop() }
        try #require(model.isPlaying && player.position == model.frame(1))
        for _ in 0..<100 where model.playhead != 1 {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(model.playhead == 1)

        touch.pencilBegan(at: CGPoint(x: 100, y: 10))
        #expect(player.position == model.frame(2))
        touch.pencilMoved(to: CGPoint(x: 300, y: 10))
        #expect(model.playhead == 6)
        touch.pencilMoved(to: CGPoint(x: 500, y: 60))
        #expect(model.playhead == 10)
        #expect(player.position == model.frame(2))
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.playhead == 10)
        #expect(model.viewStart == 0 && model.viewDuration == 20)

        touch.pencilEnded(at: CGPoint(x: 600, y: 80))
        #expect(model.playhead == 12)
        #expect(player.position == model.frame(12))
        #expect(model.isPlaying)
        player.seek(to: model.frame(13))
        for _ in 0..<100 where model.playhead != 13 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.playhead == 13)

        touch.pencilBegan(at: CGPoint(x: 100, y: 10))
        touch.pencilMoved(to: CGPoint(x: 400, y: 10))
        touch.pencilCancelled(at: CGPoint(x: 900, y: 10))
        #expect(model.playhead == 8)
        #expect(player.position == model.frame(8))
    }

    @Test(.timeLimit(.minutes(1))) func pencilLandingHoldsTheViewportUntilTheStrokeFinishes() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let player = try playsSilently(model)
        model.viewDuration = 10
        model.play(from: 9.6)
        defer { model.stop() }

        for _ in 0..<100 where model.viewStart == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(model.isPlaying && abs(model.viewStart - 8.6) < 0.001)
        model.viewStart = 0

        let start = CGPoint(x: 960, y: 10), end = CGPoint(x: 900, y: 10)
        touch.pencilBegan(at: start)
        try #require(player.position == model.frame(9.6))
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.viewStart == 0)
        touch.pencilMoved(to: end)
        #expect(abs(model.playhead - 9) < 0.001)
        touch.pencilEnded(at: end)
        #expect(player.position == model.frame(9))

        let releases: [(String, () -> Void)] = [
            ("failed stroke", { touch.pencilLifted() }),
            ("tap", { tap(touch, at: start) }),
            ("cancellation", { touch.pencilCancelled(at: start) }),
            ("model replacement", {
                touch.configure(model: MultitrackEditorModel(),
                                geometry: .init(width: 1000, rulerHeight: TrackLanesView.rulerHeight, laneHeight: 100))
            })
        ]
        for (name, release) in releases {
            model.viewStart = 0
            touch.pencilBegan(at: start)
            try #require(touch.pencilStrokeState(travel: 0, active: false, ending: true) == .failed)
            release()
            for _ in 0..<100 where model.viewStart == 0 {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(abs(model.viewStart - 8.6) < 0.001, "paging resumes after \(name)")
        }
    }

    @Test(.timeLimit(.minutes(1))) func aTapBesideAShortFlagSeeksAndATapOnItSelectsTheChapter() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.playhead = 10
        model.addChapterAtPlayhead()
        let id = try #require(model.selectedChapterID)
        model.renameChapter(id, to: "I")
        let mark = try #require(model.selectedChapter)
        model.selectedChapterID = nil
        let touch = surface(model)
        let w = TrackLanesView.flagWidth(mark, selected: false)
        try #require(w + 10 < 120)

        let beside = CGPoint(x: 500 + w + 10, y: 10)
        model.playhead = 3
        touch.touchBegan(at: beside)
        #expect(abs(model.playhead - Double(beside.x / 50)) < 0.001)
        touch.touchEnded(at: beside)
        tap(touch, at: beside)
        #expect(abs(model.playhead - Double(beside.x / 50)) < 0.001)
        #expect(model.selectedChapterID == nil)

        model.playhead = 3
        touch.pencilBegan(at: beside)
        #expect(abs(model.playhead - Double(beside.x / 50)) < 0.001)
        touch.pencilLifted()
        tap(touch, at: beside)
        #expect(abs(model.playhead - Double(beside.x / 50)) < 0.001)
        #expect(model.selectedChapterID == nil)

        let flag = CGPoint(x: 510, y: 10)
        model.playhead = 3
        touch.touchBegan(at: flag)
        #expect(model.playhead == 3)
        touch.touchEnded(at: flag)
        tap(touch, at: flag)
        #expect(model.selectedChapterID == mark.id)
        #expect(model.playhead == 10)

        model.status = .busy("Testing")
        try #require(model.isBusy && touch.dragTarget(at: flag) == nil)
        model.selectedChapterID = nil
        model.playhead = 3
        touch.pencilBegan(at: flag)
        #expect(model.playhead == 3)
        #expect(touch.pencilStrokeState(travel: -50, active: false, ending: false) == .failed)
        touch.pencilMoved(to: CGPoint(x: 460, y: 10))
        #expect(model.rangeSelection == nil)
        touch.pencilLifted()
        tap(touch, at: flag)
        #expect(model.selectedChapterID == mark.id)

        model.status = .ready
        let end = CGPoint(x: 610, y: 10)
        touch.pencilBegan(at: flag)
        touch.pencilMoved(to: end)
        touch.pencilEnded(at: end)
        let moved = try #require(model.chapters.first { $0.id == mark.id })
        #expect(abs(model.outputSeconds(moved) - Double(end.x / 50)) < 0.001)
    }

    @Test(.timeLimit(.minutes(1))) func aSecondTapInTheTimeBarPlaysFromWhereItLanded() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let player = try playsSilently(model)
        defer { model.stop() }
        let first = CGPoint(x: 400, y: 10), second = CGPoint(x: 404, y: 10)
        try #require(model.frame(8) != model.frame(8.08))

        let fingerPress = try #require(touch.capturePress(at: first))
        touch.touchBegan(at: first)
        touch.touchEnded(at: first)
        touch.touchBegan(at: second)
        touch.press(fingerPress, count: 2)
        #expect(model.isPlaying)
        #expect(player.position == model.frame(8.08))
        model.stop()

        let pencilPress = try #require(touch.capturePress(at: first))
        touch.pencilBegan(at: first)
        touch.pencilLifted()
        touch.pencilBegan(at: second)
        #expect(touch.pencilStrokeState(travel: 4, active: false, ending: true) == .failed)
        touch.pencilLifted()
        touch.press(pencilPress, count: 2)
        #expect(model.isPlaying)
        #expect(player.position == model.frame(8.08))
    }

    @Test(.timeLimit(.minutes(1))) func timeBarGesturesKeepTheSelectionAndEditsListInPlace() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        model.rangeSelection = .init(track: 0, start: 17, end: 19)
        model.addManual(cut: false)
        let distant = try #require(model.selectedEdit)
        let before = try #require(model.plan?.edits)
        let undo = UndoManager()
        model.undoManager = undo
        let touch = surface(model)
        model.viewDuration = 10
        model.selectedEditID = mute.id
        model.seek(to: 5)
        try #require(model.playheadEditID == mute.id && !model.isPlaying)
        let revision = model.pausedPlayheadRevision
        model.playhead = 1

        let panStart = CGPoint(x: 500, y: 10), panEnd = CGPoint(x: 400, y: 10)
        try #require(touch.dragTarget(at: panStart) == nil && !undo.canUndo)
        touch.touchBegan(at: panStart)
        #expect(model.playhead == 5)
        touch.touchMoved(to: panEnd)
        touch.touchEnded(at: panEnd)
        #expect(abs(model.viewStart - 1) < 0.001)
        #expect(model.selectedEditID == mute.id)
        #expect(model.pausedPlayheadRevision == revision)

        model.viewStart = 0
        model.viewDuration = 20
        let pinchStart = CGPoint(x: 900, y: 10)
        let nearest = MultitrackEditorModel.pausedEditToReveal(in: model.visibleEdits, at: model.frame(18), selected: mute.id)
        try #require(nearest == distant.id)
        touch.touchBegan(at: pinchStart)
        #expect(model.playhead == 18)
        #expect(touch.twoFingerMoved(from: pinchStart, by: .zero, scale: 2, around: pinchStart.x))
        touch.pinchEnded()
        #expect(model.playheadEditID == mute.id)
        #expect(model.pausedPlayheadRevision == revision)

        model.viewStart = 0
        model.viewDuration = 20
        let rangeStart = CGPoint(x: 100, y: 10), translation = CGPoint(x: 200, y: 40)
        touch.touchBegan(at: rangeStart)
        #expect(model.playhead == 2)
        touch.twoFingerMoved(from: rangeStart, by: translation, scale: 1, around: 100)
        touch.twoFingerEnded(by: translation, cancelled: false)
        #expect(selection(model, is: nil, 2, 6))
        #expect(model.selectedEditID == mute.id)
        #expect(model.playheadEditID == mute.id)
        #expect(model.pausedPlayheadRevision == revision)
        #expect(model.plan?.edits == before)
        #expect(!undo.canUndo)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aFingerLandingInTheTimeBarRestoresOrdinaryPagingDuringAudition(keepsView: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let suite = "LaneInteractionTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        model.settings = AutoEditSettingsStore(defaults: defaults)
        model.settings.auditionSeconds = 2
        model.settings.autoPlayOnJump = true
        model.rangeSelection = .init(track: 0, start: 8, end: 9.8)
        model.addManual(cut: false)
        let edit = try #require(model.selectedEdit)
        let touch = surface(model)
        let player = try playsSilently(model)
        model.viewDuration = 10
        model.select(edit.id, audition: true, keepsView: keepsView)
        defer { model.stop() }
        try #require(model.isPlaying && model.viewStart == 0 && model.playhead == 6)

        player.seek(to: model.frame(9.6))
        for _ in 0..<100 where model.playhead != 9.6 {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(model.playhead == 9.6 && model.viewStart == 0)

        let start = CGPoint(x: 970, y: 10)
        let press = try #require(touch.capturePress(at: start))
        touch.touchBegan(at: start)
        try #require(model.playhead == 9.7 && player.position == model.frame(9.7))
        touch.fingerContactEnded()
        try await advancePlayback(model, player: player, to: 9.65)
        #expect(model.viewStart == 0, "the audition still holds the view before the tap report")

        touch.press(press, count: 1)
        #expect(player.position == model.frame(9.65))
        try await advancePlayback(model, player: player, to: 9.7)
        #expect(abs(model.viewStart - 8.7) < 0.001)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aDelayedTimeBarTapLeavesANewerAuditionsViewHeld(keepsView: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.settings = AutoEditSettingsStore(defaults: freshDefaults())
        model.settings.auditionSeconds = 2
        model.settings.autoPlayOnJump = true
        model.rangeSelection = .init(track: 0, start: 4, end: 5)
        model.addManual(cut: false)
        let first = try #require(model.selectedEdit)
        model.rangeSelection = .init(track: 0, start: 8, end: 9.8)
        model.addManual(cut: false)
        let second = try #require(model.selectedEdit)
        let touch = surface(model)
        let player = try playsSilently(model)
        model.viewDuration = 10
        model.select(first.id, audition: true)
        defer { model.stop() }
        try #require(model.isPlaying && model.selectedEditID == first.id && model.viewStart == 0)

        let point = CGPoint(x: 450, y: 10)
        let press = try #require(touch.capturePress(at: point))
        touch.touchBegan(at: point)
        try #require(player.position == model.frame(4.5))
        touch.fingerContactEnded()

        if keepsView { model.select(second.id, audition: true, keepsView: true) }
        else { model.step(1) }
        try #require(model.isPlaying && model.selectedEditID == second.id && player.position == model.frame(6))
        try await advancePlayback(model, player: player, to: 9.6)
        try #require(model.viewStart == 0 && model.playbackRevealID == second.id)
        try #require(9.6 > model.viewStart + model.viewDuration * 0.95, "ordinary playback would page")

        touch.press(press, count: 1)
        #expect(player.position == model.frame(9.6))
        try await advancePlayback(model, player: player, to: 9.7)
        #expect(model.viewStart == 0)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func aTwoFingerGestureFromTheTimeBarKeepsTheAuditionView(keepsView: Bool, pinches: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.settings = AutoEditSettingsStore(defaults: freshDefaults())
        model.settings.auditionSeconds = 2
        model.settings.autoPlayOnJump = true
        model.rangeSelection = .init(track: 0, start: 8, end: 9.8)
        model.addManual(cut: false)
        let edit = try #require(model.selectedEdit)
        let touch = surface(model)
        let player = try playsSilently(model)
        model.viewDuration = 10
        model.select(edit.id, audition: true, keepsView: keepsView)
        defer { model.stop() }
        try #require(model.isPlaying && model.playhead == 6)
        try await advancePlayback(model, player: player, to: 9.6)
        try #require(model.viewStart == 0, "the audition already protects the view from paging")

        let first = CGPoint(x: 970, y: 10)
        touch.touchBegan(at: first)
        try #require(model.playhead == 9.7 && player.position == model.frame(9.7))
        touch.twoFingerBegan(pinch: pinches)
        if pinches {
            let centroid = CGPoint(x: 850, y: 10)
            try #require(touch.twoFingerMoved(from: centroid, by: .zero, scale: 1.1, around: centroid.x))
            touch.pinchEnded()
        } else {
            let translation = CGPoint(x: 20, y: 5)
            touch.twoFingerMoved(from: first, by: translation, scale: 1, around: first.x)
            touch.twoFingerEnded(by: translation, cancelled: false)
            try #require(selection(model, is: nil, 9.7, 9.9))
        }
        let start = model.viewStart
        try #require(start <= 6 && start + model.viewDuration >= 9.8, "the audition span is still visible")
        try #require(9.75 > start + model.viewDuration * 0.95, "ordinary playback would page")
        try await advancePlayback(model, player: player, to: 9.75)
        #expect(model.viewStart == start)
    }

    @Test(.timeLimit(.minutes(1))) func aTimeBarLandingBeforeTheLeadInKeepsTheAuditionViewForTwoFingerSelection() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.settings = AutoEditSettingsStore(defaults: freshDefaults())
        model.settings.auditionSeconds = 2
        model.settings.autoPlayOnJump = true
        model.rangeSelection = .init(track: 0, start: 8, end: 9.8)
        model.addManual(cut: false)
        let edit = try #require(model.selectedEdit)
        let touch = surface(model)
        let player = try playsSilently(model)
        model.viewDuration = 10
        model.select(edit.id, audition: true)
        defer { model.stop() }
        try #require(model.isPlaying && model.playhead == 6)
        try await advancePlayback(model, player: player, to: 9.6)
        try #require(model.viewStart == 0 && 9.6 > model.viewStart + model.viewDuration * 0.95)

        let first = CGPoint(x: 590, y: 10)
        touch.touchBegan(at: first)
        try #require(abs(model.playhead - 5.9) < 0.001 && player.position == model.frame(5.9))
        try await advancePlayback(model, player: player, to: 5.95)
        try #require(model.displayPlayhead < 6 - 1.0 / model.rate)
        try await advancePlayback(model, player: player, to: 6.1)
        let translation = CGPoint(x: 20, y: 5)
        touch.twoFingerBegan(pinch: false)
        touch.twoFingerMoved(from: first, by: translation, scale: 1, around: first.x)
        touch.twoFingerEnded(by: translation, cancelled: false)
        try #require(selection(model, is: nil, 5.9, 6.1))
        try #require(!model.isViewportGestureActive)

        try await advancePlayback(model, player: player, to: 9.6)
        #expect(model.viewStart == 0)
        try await advancePlayback(model, player: player, to: 9.85)
        #expect(abs(model.viewStart - 8.85) < 0.001, "paging resumes beyond the end handle")
    }

    @Test(.timeLimit(.minutes(1))) func aTimeBarTapOverATightenedPauseSeeksWithoutSelectingIt() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let restore = setTightened(true, model)
        defer { restore() }
        var plan = try #require(model.plan)
        let pause = Cut(startFrame: model.frame(8), endFrame: model.frame(9))
        plan.tightenCuts = [pause]
        model.editsChanged(plan, actionName: "Tighten")
        try #require(model.showTightened && !model.collapsed)
        let touch = surface(model)
        tap(touch, at: CGPoint(x: 425, y: 150))
        try #require(model.selectedTightenCut == pause)
        model.playhead = 1

        let bar = CGPoint(x: 425, y: 10)
        touch.touchBegan(at: bar)
        #expect(model.playhead == 8.5)
        tap(touch, at: bar)
        #expect(model.playhead == 8.5)
        #expect(model.selectedTightenCut == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aFingerTapInTheTimeBarMovesTheEditsListOffTheSelectedEdit() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let first = try #require(model.selectedEdit)
        model.rangeSelection = .init(track: 1, start: 5, end: 7)
        model.addManual(cut: false)
        let second = try #require(model.selectedEdit)
        try #require(first.scope == .track(0) && second.scope == .track(1) && !model.isPlaying)
        try #require(model.visibleEdits.map { $0.id } == [first.id, second.id])
        let touch = surface(model)
        let bar = CGPoint(x: 275, y: 10)
        model.select(second.id, audition: false, keepsView: true)
        let revision = model.pausedPlayheadRevision

        touch.touchBegan(at: bar)
        try #require(model.selectedEditID == second.id && model.playheadEditID == second.id)
        tap(touch, at: bar)
        #expect(model.playhead == 5.5)
        #expect(model.selectedEditID == nil)
        #expect(model.playheadEditID == first.id)
        #expect(model.pausedPlayheadRevision == revision + 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aPlayingFingerLandingDefersEditsListFollowingUntilTheTapResolves(reportsTap: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let first = try #require(model.selectedEdit)
        model.rangeSelection = .init(track: 0, start: 12, end: 14)
        model.addManual(cut: false)
        let second = try #require(model.selectedEdit)
        let touch = surface(model)
        let player = try playsSilently(model)
        model.play(from: 2)
        defer { model.stop() }
        try await advancePlayback(model, player: player, to: 5)
        try #require(first.id != second.id && model.playbackRevealID == first.id)
        try #require(MultitrackEditorModel.editToFollow(in: model.visibleEdits, at: model.frame(13)) == second.id)
        try #require(!model.timelineSeekJumpsList)

        let point = CGPoint(x: 650, y: 10)
        let press = try #require(touch.capturePress(at: point))
        touch.touchBegan(at: point)
        try #require(model.playhead == 13 && player.position == model.frame(13))
        // Observe eight distinct playback ticks before lift and eight more while the tap is pending.
        for tick in 1...16 {
            if tick == 9 { touch.fingerContactEnded() }
            let frame = model.frame(13 + Double(tick) / 32)
            try await advancePlayback(model, player: player, to: model.seconds(frame))
            #expect(model.playbackRevealID == first.id)
        }
        #expect(!model.timelineSeekJumpsList)

        if reportsTap {
            touch.press(press, count: 1)
        } else {
            touch.tapRecognitionEnded()
            for _ in 0..<100 where model.playbackRevealID != second.id {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        #expect(model.playbackRevealID == second.id)
        #expect(model.timelineSeekJumpsList == reportsTap)
    }

    @Test(.timeLimit(.minutes(1))) func aFingerDragsOnlyWhatIsSelectedOrAChapterFlag() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        model.playhead = 10
        model.addChapterAtPlayhead()
        let mark = try #require(model.selectedChapter)
        model.rangeSelection = .init(track: 1, start: 2, end: 3)
        model.moveSelection(toOutput: model.frame(14))
        let clip = try #require(model.selectedMove)
        let dest = try #require(model.plan?.destination(clip))
        let touch = surface(model)
        let markX = controller(model).xFor(model.displayTime(mark))
        let clipPoint = CGPoint(x: controller(model).xFor(model.displayTime(ofOutput: dest)) + 10, y: 150)
        let edge = CGPoint(x: 310, y: 50)   // 10 pt past the mute's end edge

        model.selectedEditID = mute.id   // also deselects the clip
        #expect(touch.dragTarget(at: edge) == .handle(id: mute.id, isStart: false))
        #expect(touch.dragTarget(at: CGPoint(x: markX + 20, y: 10)) == .chapter(mark.id), "a chapter by its flag")
        #expect(touch.dragTarget(at: CGPoint(x: markX, y: 150)) == nil, "a chapter's line across the lanes pans")
        #expect(touch.dragTarget(at: clipPoint) == nil, "a moved clip that is not selected pans")
        #expect(touch.dragTarget(at: CGPoint(x: 900, y: 50)) == nil, "an empty stretch pans")

        model.selectedMoveID = clip.id
        guard case .clip(let id, _)? = touch.dragTarget(at: clipPoint) else {
            Issue.record("expected the selected clip")
            return
        }
        #expect(id == clip.id)

        let range = MultitrackEditorModel.RangeSelection(track: 1, start: 6, end: 8)
        model.rangeSelection = range
        #expect(touch.dragTarget(at: CGPoint(x: 350, y: 150)) == .selection(range))

        model.status = .busy("Testing")
        #expect(touch.dragTarget(at: edge) == nil, "nothing drags while a pass runs")
    }

    @Test(.timeLimit(.minutes(1))) func aTapPicksAChapterThenAClipOverTheEditUnderIt() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 1, start: 2, end: 3)
        model.moveSelection(toOutput: model.frame(14))
        let clip = try #require(model.selectedMove)
        let dest = try #require(model.plan?.destination(clip))
        model.rangeSelection = .init(track: 1, start: 13, end: 16)   // a mute under the clip's new place
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        let clipPoint = CGPoint(x: controller(model).xFor(model.displayTime(ofOutput: dest)) + 10, y: 150)

        // A moved clip wins over the edit under it, on a single tap and on a double-tap.
        tap(surface(model), at: clipPoint)
        #expect(model.selectedMoveID == clip.id)
        #expect(model.selectedEditID == nil)
        tap(surface(model), at: clipPoint, count: 2)
        #expect(model.selectedMoveID == clip.id)
        #expect(model.plan?.edits.first { $0.id == mute.id }?.auditioned == false, "the edit under the clip is not replayed")

        // A chapter's line across the clip wins over both.
        model.playhead = 14.5
        model.addChapterAtPlayhead()
        let mark = try #require(model.selectedChapter)
        model.selectedChapterID = nil
        let line = CGPoint(x: controller(model).xFor(model.displayTime(mark)), y: 150)
        try #require(line.x > clipPoint.x && line.x < clipPoint.x + 30, "the mark's line crosses the clip")
        tap(surface(model), at: line)
        #expect(model.selectedChapterID == mark.id)
        #expect(model.selectedMoveID == nil)
        #expect(model.selectedEditID == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aFingerPressSwitchesBetweenRoomAndAMovedClip() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let restore = setTightened(false, model)
        defer { restore() }
        model.rangeSelection = .init(track: 1, start: 2, end: 3)
        model.moveSelection(toOutput: model.frame(14))
        let clip = try #require(model.selectedMove)
        model.playhead = 10
        model.rangeSelection = .init(track: nil, start: 0, end: 1)
        model.insertGap()
        let room = try #require(model.selectedGap)
        try #require(model.collapsed)
        let dest = try #require(model.plan?.destination(clip))
        let clipX = controller(model).xFor(model.displayTime(ofOutput: dest)) + 10
        let touch = surface(model)

        model.selectedMoveID = nil
        try #require(model.selectedGap == room && model.selectedMove == nil)
        tap(touch, at: CGPoint(x: clipX, y: 150))
        #expect(model.selectedMove == clip)
        #expect(model.selectedGap == nil)

        model.selectedGapID = nil
        try #require(model.selectedMove == clip && model.selectedGap == nil)
        tap(touch, at: CGPoint(x: 525, y: 50))   // 10.5 s, inside the room
        #expect(model.selectedGap == room)
        #expect(model.selectedMove == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aTapInsideHandleReachOfAShortSelectedEditRegistersNoUndoStep() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 4.16)   // 200 to 208 pt
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        let before = try #require(model.plan)
        let undo = UndoManager()   // attached after the mute, so any step is the touch's
        model.undoManager = undo
        let inside = CGPoint(x: 205, y: 50), past = CGPoint(x: 220, y: 50)
        try #require(controller(model, reach: .touch).grab(at: inside) == .handle(id: mute.id, isStart: false))
        try #require(controller(model, reach: .touch).grab(at: past) == .handle(id: mute.id, isStart: false))

        // A finger that lands on the handle and lifts inside the slop.
        var touch = surface(model)
        touch.touchBegan(at: past)
        touch.touchMoved(to: CGPoint(x: 227, y: 50))
        touch.touchEnded(at: CGPoint(x: 227, y: 50))
        #expect(!undo.canUndo)
        #expect(model.plan?.edits == before.edits)

        // A tap past the edge, still within reach: nothing is under it, so it deselects and seeks.
        touch.touchBegan(at: past)
        tap(touch, at: past)
        #expect(model.selectedEditID == nil)
        #expect(abs(model.playhead - 4.4) < 0.001)
        #expect(!undo.canUndo, "a tap registers no undo step")

        // A tap inside the edit selects it.
        touch = surface(model)
        touch.touchBegan(at: inside)
        tap(touch, at: inside)
        #expect(model.selectedEditID == mute.id)
        #expect(!undo.canUndo, "a tap registers no undo step")
        #expect(model.plan?.edits == before.edits)
    }

    @Test(.timeLimit(.minutes(1))) func aDragThatEndsBeyondItsLastMoveUsesTheReleasePoint() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        undo.beginUndoGrouping()
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        undo.endUndoGrouping()
        let mute = try #require(model.selectedEdit)

        let touch = surface(model)
        touch.touchBegan(at: CGPoint(x: 310, y: 50))   // 10 pt past the end edge, inside the 22 pt reach
        touch.touchMoved(to: CGPoint(x: 316, y: 50))   // inside the slop: no drag yet
        #expect(model.plan?.edits.first { $0.id == mute.id }?.endFrame == mute.endFrame)
        touch.touchMoved(to: CGPoint(x: 350, y: 50))
        let live = try #require(model.plan?.edits.first { $0.id == mute.id })
        #expect(abs(live.endFrame - model.frame(7)) <= 1, "the edge follows the finger")
        undo.beginUndoGrouping()
        touch.touchEnded(at: CGPoint(x: 400, y: 50))
        undo.endUndoGrouping()

        let resized = try #require(model.plan?.edits.first { $0.id == mute.id })
        #expect(resized.startFrame == mute.startFrame)
        #expect(abs(resized.endFrame - model.frame(8)) <= 1, "the edge ends at the release point")
        #expect(resized.decision == .adjusted)
        #expect(undo.undoActionName == "Adjust Edit")
        undo.undo()
        #expect(model.plan?.edits.first { $0.id == mute.id }?.endFrame == mute.endFrame)
        #expect(undo.undoActionName == "Mute Selection", "the whole drag was one step")
    }

    @Test(.timeLimit(.minutes(1))) func aReleaseAfterTheViewPagedMovesTheEdgeToTheTimeUnderTheFinger() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)

        let touch = surface(model)
        touch.touchBegan(at: CGPoint(x: 310, y: 50))
        touch.touchMoved(to: CGPoint(x: 350, y: 50))   // 7 s
        #expect(abs((model.plan?.edits.first { $0.id == mute.id }?.endFrame ?? 0) - model.frame(7)) <= 1)
        model.viewStart = 2   // the view pages: 350 pt is now 9 s
        touch.touchEnded(at: CGPoint(x: 350, y: 50))

        let resized = try #require(model.plan?.edits.first { $0.id == mute.id })
        #expect(abs(resized.endFrame - model.frame(9)) <= 1, "the same x is a later time once the view has paged")
        #expect(resized.decision == .adjusted)
    }

    @Test(.timeLimit(.minutes(1))) func aCancelledTouchKeepsTheDragAtItsLastMove() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)

        let touch = surface(model)
        touch.touchBegan(at: CGPoint(x: 310, y: 50))
        touch.touchMoved(to: CGPoint(x: 350, y: 50))
        touch.touchCancelled(at: CGPoint(x: 400, y: 50))
        let kept = try #require(model.plan?.edits.first { $0.id == mute.id })
        #expect(abs(kept.endFrame - model.frame(7)) <= 1, "not the cancel point")
        #expect(kept.decision == .adjusted, "the drag was committed")
        touch.touchMoved(to: CGPoint(x: 450, y: 50))
        #expect(model.plan?.edits.first { $0.id == mute.id }?.endFrame == kept.endFrame, "the touch is over")
    }

    @Test(.timeLimit(.minutes(1))) func aFingerDragsTheEdgeOfASelectedSilenceMuteAsOneUndoStep() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        var plan = try #require(model.plan)
        let silence = Mute(track: 0, startFrame: model.frame(8), endFrame: model.frame(10), fadeFrames: 0, kind: "silence")
        plan.silenceMutes = [silence]
        undo.beginUndoGrouping()
        model.editsChanged(plan, actionName: "Remove Silence")
        undo.endUndoGrouping()
        model.rangeSelection = nil

        let touch = surface(model)
        let edge = CGPoint(x: 510, y: 50)   // 10 pt past the end edge at 10 s, inside the 22 pt reach
        #expect(touch.dragTarget(at: edge) == nil, "an unselected mute pans")
        model.selectedSilence = .init(track: 0, startFrame: silence.startFrame, endFrame: silence.endFrame)
        #expect(touch.dragTarget(at: edge) == .silence(isStart: false))
        #expect(touch.dragTarget(at: CGPoint(x: 510, y: 150)) == nil, "the edges are on the mute's own track")

        touch.touchBegan(at: edge)
        touch.touchMoved(to: CGPoint(x: 560, y: 50))
        undo.beginUndoGrouping()
        touch.touchEnded(at: CGPoint(x: 600, y: 50))
        undo.endUndoGrouping()

        let trimmed = try #require(model.plan?.silenceMutes.first)
        #expect(trimmed.startFrame == silence.startFrame)
        #expect(abs(trimmed.endFrame - model.frame(12)) <= 1, "the edge ends at the release point")
        #expect(model.selectedSilenceMute == trimmed, "the mute stays selected at its new edges")
        #expect(model.viewStart == 0 && model.viewDuration == 20, "a drag does not pan")
        #expect(undo.undoActionName == "Adjust Silence")
        undo.undo()
        #expect(model.plan?.silenceMutes == [silence])
        #expect(undo.undoActionName == "Remove Silence", "the whole drag was one step")
    }

    @Test(.timeLimit(.minutes(1))) func aTapOnASilenceMuteSelectsItOnItsTrackAndATapElsewhereClearsIt() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        var plan = try #require(model.plan)
        let silence = Mute(track: 0, startFrame: model.frame(8), endFrame: model.frame(10), fadeFrames: 0, kind: "silence")
        plan.silenceMutes = [silence]
        model.editsChanged(plan, actionName: "Remove Silence")

        // Same time on track B: the mute is on track A only.
        tap(surface(model), at: CGPoint(x: 450, y: 150))   // 9 s
        #expect(model.selectedSilence == nil)
        #expect(abs(model.playhead - 9) < 0.001)

        tap(surface(model), at: CGPoint(x: 450, y: 50))    // 9 s on track A
        #expect(model.selectedSilence == .init(track: 0, startFrame: silence.startFrame, endFrame: silence.endFrame))
        #expect(model.selectedEditID == nil)
        #expect(abs(model.playhead - 9) < 0.001)

        // Nothing at 15 s: the mute is no longer selected.
        tap(surface(model), at: CGPoint(x: 750, y: 50))
        #expect(model.selectedSilence == nil)
        #expect(abs(model.playhead - 15) < 0.001)
    }

    @Test(.timeLimit(.minutes(1))) func aTouchTapInsideAnEditKeepsTheView() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        model.selectedEditID = nil
        let touch = surface(model)
        // 5-15 s at 100 pt a second: the edit's start and lead-in are off the left edge.
        model.viewStart = 5
        model.viewDuration = 10

        tap(touch, at: CGPoint(x: 50, y: 50))   // 5.5 s on track A

        #expect(model.selectedEditID == mute.id)
        #expect(model.viewStart == 5, "a tap on an edit keeps the timeline where it was")
        #expect(model.viewDuration == 10)
        #expect(abs(model.playhead - 5.5) < 0.001)
    }

    @Test(.timeLimit(.minutes(1))) func aFingerPansTheLanesAndDragsAChapterOnlyByItsFlag() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.playhead = 10
        model.addChapterAtPlayhead()
        let mark = try #require(model.selectedChapter)
        model.selectedChapterID = nil

        // On the mark's line in a lane: the content follows the finger and the mark stays.
        var touch = surface(model)
        model.viewDuration = 10
        model.viewStart = 5   // 5 to 15 s, 100 pt a second: the mark is at 500 pt
        touch.touchBegan(at: CGPoint(x: 500, y: 50))
        touch.touchMoved(to: CGPoint(x: 400, y: 50))   // 100 pt left: 1 s later
        touch.touchMoved(to: CGPoint(x: 350, y: 50))
        touch.touchEnded(at: CGPoint(x: 350, y: 50))
        #expect(abs(model.viewStart - 6.5) < 0.001)
        #expect(model.viewDuration == 10, "a pan does not zoom")
        #expect(model.rangeSelection == nil, "a pan selects nothing")
        #expect(model.selectedChapterID == nil)
        let stayed = try #require(model.chapters.first { $0.id == mark.id })
        #expect(abs(model.outputSeconds(stayed) - 10) < 0.001)

        // On its flag in the ruler: the mark moves and the view stays.
        touch = surface(model)   // 0 to 20 s again: the mark is at 500 pt
        touch.touchBegan(at: CGPoint(x: 510, y: 10))
        touch.touchMoved(to: CGPoint(x: 560, y: 10))
        touch.touchEnded(at: CGPoint(x: 600, y: 10))
        let moved = try #require(model.chapters.first { $0.id == mark.id })
        #expect(abs(model.outputSeconds(moved) - 12) < 0.01)
        #expect(model.viewStart == 0 && model.viewDuration == 20, "a drag does not pan")
    }

    @Test(.timeLimit(.minutes(1))) func aVerticalIndirectScrollPans() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        model.viewDuration = 10

        touch.scrolled(by: CGPoint(x: 5, y: -100), state: .began)   // mostly vertical: a tenth of the 10 s window
        #expect(abs(model.viewStart - 1) < 0.001)
        touch.scrolled(by: CGPoint(x: 40, y: 10), state: .ended)   // mostly horizontal: the content moves right
        #expect(abs(model.viewStart - 0.6) < 0.001)
        #expect(model.viewDuration == 10, "scrolling does not zoom")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aTimeBarSwipeHoldsTheViewUntilATapOrNewPlay(restartsPlayback: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let player = try playsSilently(model)
        model.viewDuration = 10
        model.viewStart = 8
        model.play(from: 18)
        defer { model.stop() }
        for _ in 0..<100 where model.playhead != 18 {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(model.isPlaying && model.playhead == 18)
        try #require(model.viewStart == 17, "playback pages before any swipe")

        model.viewStart = 8
        let start = CGPoint(x: 200, y: 10), end = CGPoint(x: 1000, y: 10)
        touch.touchBegan(at: start)
        try #require(player.position == model.frame(10), "the finger seeks on landing")
        touch.touchMoved(to: end)
        touch.touchEnded(at: end)
        try #require(model.viewStart == 0, "the swipe moves the viewport away from playback")

        for time in [11.0, 12.0] {
            player.seek(to: model.frame(time))
            for _ in 0..<100 where model.playhead != time {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(model.isPlaying && model.playhead == time && player.position == model.frame(time))
            try #require(model.viewStart == 0)
        }

        let target: Double
        if restartsPlayback {
            target = 13
            model.play(from: target)
        } else {
            target = 9.8
            let point = CGPoint(x: 980, y: 10)
            let press = try #require(touch.capturePress(at: point))
            touch.touchBegan(at: point)
            touch.fingerContactEnded()   // a tap lifts without a recognized pan
            touch.press(press, count: 1)
        }
        try #require(player.position == model.frame(target))
        for _ in 0..<100 where model.viewStart == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.isPlaying && abs(model.viewStart - (target - 1)) < 0.001)
    }

    @Test(.timeLimit(.minutes(1))) func aSwipeAheadHoldsTheViewUntilPlaybackReachesIt() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let player = try playsSilently(model)
        model.viewDuration = 10
        model.play(from: 2)
        defer { model.stop() }
        try #require(model.isPlaying && player.position == model.frame(2))

        let start = CGPoint(x: 700, y: 50), end = CGPoint(x: 200, y: 50)
        touch.touchBegan(at: start)
        touch.touchMoved(to: end)
        touch.touchEnded(at: end)
        try #require(model.viewStart == 5 && player.position == model.frame(2))

        for (time, expectedStart) in [(3.0, 5.0), (6.0, 5.0), (15.0, 14.0)] {
            player.seek(to: model.frame(time))
            for _ in 0..<100 where model.playhead != time {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(model.isPlaying && model.playhead == time)
            #expect(model.viewStart == expectedStart, "viewport at playback time \(time)")
        }
    }

    enum PanEnding: CaseIterable {
        case lift, cancel, twoFingers, replaceDuringPan, scrollEnd, scrollCancel, replaceDuringScroll
    }

    @Test(.timeLimit(.minutes(1)), arguments: PanEnding.allCases)
    func playbackWaitsForAStationaryPanOrScrollToFinish(ending: PanEnding) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let player = try playsSilently(model)
        model.viewDuration = 10
        model.play(from: 2)
        defer { model.stop() }
        try #require(model.isPlaying && player.position == model.frame(2))

        let start = CGPoint(x: 700, y: 50), end = CGPoint(x: 200, y: 50)
        switch ending {
        case .lift, .cancel, .twoFingers, .replaceDuringPan:
            try #require(touch.dragTarget(at: start) == nil)
            touch.touchBegan(at: start)
            touch.touchMoved(to: end)
        case .scrollEnd, .scrollCancel, .replaceDuringScroll:
            touch.scrolled(by: CGPoint(x: -500, y: 0), state: .began)
        }
        try #require(model.viewStart == 5)

        try await advancePlayback(model, player: player, to: 6)
        try await advancePlayback(model, player: player, to: 15)
        #expect(model.viewStart == 5, "playback cannot release the hold while the gesture is still active")

        switch ending {
        case .lift: touch.touchEnded(at: end)
        case .cancel: touch.touchCancelled(at: end)
        case .twoFingers: touch.twoFingerBegan(pinch: false)
        case .replaceDuringPan, .replaceDuringScroll:
            touch.configure(model: MultitrackEditorModel(),
                            geometry: .init(width: 1000, rulerHeight: TrackLanesView.rulerHeight, laneHeight: 100))
        case .scrollEnd: touch.scrolled(by: .zero, state: .ended)
        case .scrollCancel: touch.scrolled(by: .zero, state: .cancelled)
        }
        try await advancePlayback(model, player: player, to: 16)
        #expect(model.viewStart == 5, "lifting or cancelling still leaves the hold until playback catches up")
        try await advancePlayback(model, player: player, to: 7)
        try await advancePlayback(model, player: player, to: 17)
        #expect(model.viewStart == 16, "paging resumes once playback catches up after the gesture ends")
    }

    enum FingerContactEnding: CaseIterable {
        case lift, tap, longHold, cancel, twoFingers, pencil, removeSurface
    }

    @Test(.timeLimit(.minutes(1)), arguments: FingerContactEnding.allCases)
    func playbackWaitsFromFingerLandingUntilTheContactEnds(ending: FingerContactEnding) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let player = try playsSilently(model)
        model.viewDuration = 10
        model.play(from: 2)
        defer { model.stop() }
        try await advancePlayback(model, player: player, to: 14)
        try #require(model.viewStart == 13 && !model.isViewportGestureActive)
        model.viewStart = 0

        let start = CGPoint(x: 700, y: 50)
        try #require(touch.dragTarget(at: start) == nil)
        let press = try #require(touch.capturePress(at: start))
        touch.touchBegan(at: start)
        #expect(model.isViewportGestureActive)
        try await advancePlayback(model, player: player, to: 15)
        #expect(model.viewStart == 0, "the finger has not moved yet")

        switch ending {
        case .lift: touch.fingerContactEnded()
        case .tap:
            let taps = (touch.gestureRecognizers ?? []).compactMap { $0 as? UITapGestureRecognizer }
            try #require(taps.contains { $0.numberOfTapsRequired == 2 })
            #expect(taps.allSatisfy { !$0.delaysTouchesEnded })
            touch.fingerContactEnded()
            touch.press(press, count: 1)
        case .longHold:
            try await Task.sleep(for: .milliseconds(650))
            #expect(model.viewStart == 0)
            touch.fingerContactEnded()
        case .cancel: touch.touchCancelled(at: start)
        case .twoFingers:
            touch.twoFingerBegan(pinch: false)
            touch.twoFingerEnded(by: .zero, cancelled: true)
        case .pencil:
            touch.pencilBegan(at: start)
            #expect(!model.isViewportGestureActive, "the Pencil released the finger's hold at touchdown")
            touch.pencilLifted()
        case .removeSurface: LaneTouchLayer.dismantleUIView(touch, coordinator: ())
        }
        #expect(!model.isViewportGestureActive)
        try await advancePlayback(model, player: player, to: 16)
        #expect(model.viewStart == 15, "touchdown without movement leaves no lasting hold")
    }

    @Test(.timeLimit(.minutes(1))) func auditionProtectionDoesNotKeepAHoldAfterPlaybackCatchesUp() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let defaults = freshDefaults()
        model.settings = AutoEditSettingsStore(defaults: defaults)
        model.settings.auditionSeconds = 2
        model.settings.autoPlayOnJump = true
        model.rangeSelection = .init(track: 0, start: 8, end: 9.8)
        model.addManual(cut: false)
        let edit = try #require(model.selectedEdit)
        let touch = surface(model)
        let player = try playsSilently(model)
        model.viewDuration = 10
        model.select(edit.id, audition: true, keepsView: false)
        defer { model.stop() }
        try #require(model.isPlaying && model.viewStart == 0 && model.playhead == 6)

        try await advancePlayback(model, player: player, to: 9.7)
        try #require(model.viewStart == 0, "audition protection blocks paging near the visible end handle")

        let start = CGPoint(x: 700, y: 150), end = CGPoint(x: 690, y: 150)
        try #require(touch.dragTarget(at: start) == nil)
        touch.touchBegan(at: start)
        touch.touchMoved(to: end)
        touch.touchEnded(at: end)
        try #require(abs(model.viewStart - 0.1) < 0.001)

        try await advancePlayback(model, player: player, to: 7)
        try await advancePlayback(model, player: player, to: 9.7)
        #expect(abs(model.viewStart - 0.1) < 0.001, "audition protection still blocks paging after the hold releases")
        try await advancePlayback(model, player: player, to: 10.5)
        #expect(model.viewStart == 9.5, "the released hold does not block paging after the audition span")
    }

    @Test(.timeLimit(.minutes(1))) func aPanFollowsTheFingerFromAPartialPlaybackWindow() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let player = try playsSilently(model)
        model.viewDuration = 10
        model.play(from: 8)
        defer { model.stop() }
        try await advancePlayback(model, player: player, to: 18)
        try #require(model.viewStart == 17 && model.viewStart > model.displayDuration - model.viewDuration)

        let start = CGPoint(x: 500, y: 50), earlier = CGPoint(x: 600, y: 50), later = CGPoint(x: 400, y: 50)
        try #require(touch.dragTarget(at: start) == nil)
        touch.touchBegan(at: start)
        touch.touchMoved(to: earlier)
        #expect(model.viewStart == 16)
        touch.touchEnded(at: later)
        #expect(model.viewStart == 18)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aFingerPanKeepsItsPartialWindowWhenPlaybackEnds(endsBeforeMovement: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let player = try playsSilently(model)
        model.viewDuration = 10
        model.play(from: 8)
        defer { model.stop() }
        try await advancePlayback(model, player: player, to: 18)
        let lastFullStart = model.displayDuration - model.viewDuration
        try #require(model.viewStart == 17 && model.viewStart > lastFullStart)

        let start = CGPoint(x: 500, y: 50), earlier = CGPoint(x: 600, y: 50), later = CGPoint(x: 400, y: 50)
        try #require(touch.dragTarget(at: start) == nil)
        touch.touchBegan(at: start)
        if !endsBeforeMovement {
            touch.touchMoved(to: earlier)
            try #require(model.viewStart == 16)
        }

        player.pause()
        for _ in 0..<100 where model.isPlaying { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!model.isPlaying && model.viewStart > lastFullStart)
        if endsBeforeMovement {
            touch.touchMoved(to: earlier)
            #expect(model.viewStart == 16)
        }
        touch.touchEnded(at: later)
        #expect(model.viewStart == 18)
    }

    @Test(.timeLimit(.minutes(1))) func aDoubleTapInsideAnEditAuditionsItWithAutoPlayOff() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.autoPlayOnJump = false
        model.settings = settings
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        model.selectedEditID = nil
        let p = CGPoint(x: 250, y: 50)   // 5 s on track A

        tap(surface(model), at: p)
        #expect(model.selectedEditID == mute.id)
        #expect(model.plan?.edits.first { $0.id == mute.id }?.auditioned == false, "a single tap does not play")

        model.selectedEditID = nil
        model.rangeSelection = .init(track: 1, start: 12, end: 13)
        tap(surface(model), at: p, count: 2)
        #expect(model.selectedEditID == mute.id)
        #expect(model.rangeSelection == nil)
        #expect(model.plan?.edits.first { $0.id == mute.id }?.auditioned == true, "a double-tap plays it with auto-play off")
    }

    @Test(.timeLimit(.minutes(1))) func tapsSelectAChapterOrAMovedClipEvenWhileAPassRuns() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.playhead = 10
        model.addChapterAtPlayhead()
        let mark = try #require(model.selectedChapter)
        model.rangeSelection = .init(track: 1, start: 2, end: 3)
        model.moveSelection(toOutput: model.frame(14))
        let clip = try #require(model.selectedMove)
        let plan = try #require(model.plan)
        let clipPoint = CGPoint(x: controller(model).xFor(model.displayTime(ofOutput: plan.destination(clip))) + 10, y: 150)
        let flag = CGPoint(x: controller(model).xFor(model.displayTime(mark)) + 20, y: 10)
        let undo = UndoManager()   // attached after the setup, so any step is a tap's
        model.undoManager = undo
        model.selectedChapterID = nil
        model.selectedMoveID = nil

        tap(surface(model), at: clipPoint)
        #expect(model.selectedMoveID == clip.id)
        #expect(!undo.canUndo, "selecting a clip is not an undo step")

        model.selectedMoveID = nil
        model.status = .busy("Testing")
        tap(surface(model), at: clipPoint)
        #expect(model.selectedMoveID == clip.id, "a clip can be selected while a pass runs")
        tap(surface(model), at: flag)
        #expect(model.selectedChapterID == mark.id, "and so can a chapter")
        #expect(!undo.canUndo)
        #expect(model.plan?.moves == plan.moves)
        #expect(model.plan?.chapters == plan.chapters)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func touchResizesAnOffCutUntilItIsExplicitlyApplied(withPencil: Bool, wasRejected: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let restore = setTightened(false, model)
        defer { restore() }
        var cut = try proposed(model, .falseStart, .both, 4, 6)
        if wasRejected { cut.decision = .rejected }
        var plan = try #require(model.plan)
        plan.edits = [cut]
        model.editsChanged(plan, actionName: "Add Proposal")
        model.selectedEditID = cut.id
        try #require(model.selectedEdit == cut && !cut.isEnabled && !model.collapsed)

        let touch = surface(model)
        let begin = withPencil ? touch.pencilBegan(at:) : touch.touchBegan(at:)
        let move = withPencil ? touch.pencilMoved(to:) : touch.touchMoved(to:)
        let end = withPencil ? touch.pencilEnded(at:) : touch.touchEnded(at:)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        var beforeDrags: [ReviewEdit] = []
        let drags: [(from: CGFloat, to: CGFloat, start: Double, end: Double)] = [(200, 150, 3, 6), (300, 350, 3, 7)]
        for drag in drags {
            beforeDrags.append(try #require(model.selectedEdit))
            let landing = CGPoint(x: drag.from, y: 50), release = CGPoint(x: drag.to, y: 50)
            begin(landing)
            move(release)
            undo.beginUndoGrouping()
            end(release)
            undo.endUndoGrouping()

            let resized = try #require(model.selectedEdit)
            #expect(resized.startFrame == model.frame(drag.start))
            #expect(resized.endFrame == model.frame(drag.end))
            #expect(!resized.isEnabled && resized.decision == cut.decision)
            #expect(model.plan?.cuts.isEmpty == true)
        }

        let resized = try #require(model.selectedEdit)
        undo.beginUndoGrouping()
        model.judge(cut.id, isFiller: true)
        undo.endUndoGrouping()
        let applied = try #require(model.plan?.edits.first { $0.id == cut.id })
        #expect(applied.isEnabled && applied.decision == .accepted)
        #expect(model.plan?.cuts == [Cut(startFrame: model.frame(3), endFrame: model.frame(7))])

        model.reviewsFolder = dir.appendingPathComponent("reviews", isDirectory: true)
        model.savesReviews = true
        model.saveReviewNow()
        let reviewURL = try #require(model.reviewLogURL)
        let log = try ReviewLog.read(reviewURL)
        let record = try #require(log.records.first { $0.id == cut.id })
        #expect(record.finalEnabled && record.finalStartFrame == model.frame(3) && record.finalEndFrame == model.frame(7))
        model.savesReviews = false

        undo.undo()
        #expect(model.plan?.edits.first { $0.id == cut.id } == resized)
        for before in beforeDrags.reversed() {
            try #require(undo.canUndo)
            undo.undo()
            #expect(model.plan?.edits.first { $0.id == cut.id } == before)
        }
        #expect(!undo.canUndo)

        model.selectedEditID = cut.id
        let mouse = controller(model)
        let landing = CGPoint(x: 300, y: 50), release = CGPoint(x: 350, y: 50)
        try #require(model.selectedEdit == cut && mouse.grab(at: landing) == .handle(id: cut.id, isStart: false))
        mouse.begin(at: landing, bothTracks: false)
        mouse.move(to: release)
        undo.beginUndoGrouping()
        mouse.end(at: release, count: 1)
        undo.endUndoGrouping()
        let mouseResized = try #require(model.selectedEdit)
        #expect(mouseResized.isEnabled && mouseResized.decision == .adjusted)
        #expect(mouseResized.endFrame == model.frame(7))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func touchResizesBothEdgesOfACollapsedCutInBothDirections(withPencil: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let restore = setTightened(false, model)
        defer { restore() }
        model.rangeSelection = .init(track: nil, start: 4, end: 6)
        model.addManual(cut: true)
        let cut = try #require(model.selectedEdit)
        try #require(model.collapsed && cut.isEnabled && cut.scope == .both && cut.decision != .adjusted)
        try #require(model.displayTime(4) == model.displayTime(6) && model.sourceTime(4) == 6)

        let reach: LaneInteractionController.Reach = withPencil ? .pencil : .touch
        let lanes = controller(model, reach: reach)
        let touch = surface(model)
        let begin = withPencil ? touch.pencilBegan(at:) : touch.touchBegan(at:)
        let move = withPencil ? touch.pencilMoved(to:) : touch.touchMoved(to:)
        let end = withPencil ? touch.pencilEnded(at:) : touch.touchEnded(at:)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo

        func expectHandles(startX: CGFloat, endX: CGFloat) {
            #expect(lanes.grab(at: CGPoint(x: startX, y: 50)) == .handle(id: cut.id, isStart: true))
            #expect(lanes.grab(at: CGPoint(x: endX, y: 50)) == .handle(id: cut.id, isStart: false))
        }

        expectHandles(startX: 199, endX: 201)
        expectHandles(startX: 192 - reach.handle, endX: 208 + reach.handle)
        #expect(lanes.grab(at: CGPoint(x: 192 - reach.handle - 1, y: 50)) == nil)
        #expect(lanes.grab(at: CGPoint(x: 208 + reach.handle + 1, y: 50)) == nil)

        var beforeDrags: [ReviewEdit] = []
        let drags: [(isStart: Bool, moves: [(travel: CGFloat, edge: Double)])] = [
            (false, [(25, 6.5), (50, 7), (50, 7)]),
            (true, [(-50, 3)]),
            (true, [(25, 3.5)]),
            (false, [(-25, 6.5)])
        ]
        for drag in drags {
            let before = try #require(model.selectedEdit)
            beforeDrags.append(before)
            let join = lanes.xFor(model.displayTime(model.seconds(before.startFrame)))
            expectHandles(startX: join - 8, endX: join + 8)
            let landing = CGPoint(x: join + (drag.isStart ? -8 : 8), y: 50)
            begin(landing)
            var release = landing
            for step in drag.moves {
                release.x = landing.x + step.travel
                move(release)
                let live = try #require(model.selectedEdit)
                #expect(live.startFrame == (drag.isStart ? model.frame(step.edge) : before.startFrame))
                #expect(live.endFrame == (drag.isStart ? before.endFrame : model.frame(step.edge)))
            }
            let live = try #require(model.selectedEdit)
            undo.beginUndoGrouping()
            end(release)
            undo.endUndoGrouping()
            let kept = try #require(model.selectedEdit)
            #expect(kept.startFrame == live.startFrame && kept.endFrame == live.endFrame)
            #expect(kept.isEnabled && kept.decision == .adjusted)
        }
        expectHandles(startX: 167, endX: 183)
        #expect(model.plan?.cuts == [Cut(startFrame: model.frame(3.5), endFrame: model.frame(6.5))])
        model.viewStart = 3.5
        expectHandles(startX: 3, endX: 19)

        for before in beforeDrags.reversed() {
            try #require(undo.canUndo)
            undo.undo()
            #expect(model.selectedEdit == before)
        }
        #expect(!undo.canUndo)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func collapsedCutHandlesRemainReachableJustOutsideTheViewport(withPencil: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let restore = setTightened(false, model)
        defer { restore() }
        model.rangeSelection = .init(track: nil, start: 9, end: 11)
        model.addManual(cut: true)
        let cut = try #require(model.selectedEdit)
        try #require(!model.isBusy && model.collapsed && cut.isEnabled && cut.scope == .both)
        let joinTime = model.displayTime(model.seconds(cut.startFrame))
        try #require(joinTime == model.displayTime(model.seconds(cut.endFrame)))

        let lanes = controller(model, reach: withPencil ? .pencil : .touch)
        lanes.geometry.width = 1024
        model.viewDuration = 8   // 128 pt per second, so every test position is exact
        let nearEdges: [(join: CGFloat, start: CGFloat, end: CGFloat)] = [
            (-6, 3, 19), (-11, 3, 19), (1030, 1005, 1021), (1035, 1005, 1021)
        ]
        for edge in nearEdges {
            model.viewStart = joinTime - Double(edge.join) / 128
            try #require(lanes.xFor(joinTime) == edge.join)
            #expect(lanes.grab(at: CGPoint(x: edge.start, y: 50)) == .handle(id: cut.id, isStart: true))
            #expect(lanes.grab(at: CGPoint(x: edge.end, y: 50)) == .handle(id: cut.id, isStart: false))
        }

        let farEdges: [(join: CGFloat, innerHandle: CGFloat, viewportEdge: CGFloat, isStart: Bool)] = [
            (-12, 19, 0, false), (1036, 1005, 1024, true)
        ]
        for edge in farEdges {
            model.viewStart = joinTime - Double(edge.join) / 128
            try #require(lanes.xFor(joinTime) == edge.join)
            #expect(lanes.grab(at: CGPoint(x: edge.innerHandle, y: 50)) == nil)
            #expect(lanes.grab(at: CGPoint(x: edge.viewportEdge, y: 50)) == .handle(id: cut.id, isStart: edge.isStart))
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func collapsedCutHandleMidpointPicksTheEndHandle(withPencil: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let restore = setTightened(false, model)
        defer { restore() }
        model.rangeSelection = .init(track: nil, start: 9, end: 11)
        model.addManual(cut: true)
        let cut = try #require(model.selectedEdit)
        try #require(!model.isBusy && model.collapsed && cut.isEnabled && cut.scope == .both)
        let joinTime = model.displayTime(model.seconds(cut.startFrame))
        try #require(joinTime == model.displayTime(model.seconds(cut.endFrame)))

        let lanes = controller(model, reach: withPencil ? .pencil : .touch)
        lanes.geometry.width = 1024
        model.viewDuration = 8
        let positions: [(join: CGFloat, midpoint: CGFloat)] = [(6, 11), (1018, 1013), (512, 512)]
        for position in positions {
            model.viewStart = joinTime - Double(position.join) / 128
            try #require(lanes.xFor(joinTime) == position.join)
            try #require(lanes.grab(at: CGPoint(x: position.midpoint - 8, y: 50)) == .handle(id: cut.id, isStart: true))
            try #require(lanes.grab(at: CGPoint(x: position.midpoint + 8, y: 50)) == .handle(id: cut.id, isStart: false))
            #expect(lanes.grab(at: CGPoint(x: position.midpoint - 1, y: 50)) == .handle(id: cut.id, isStart: true))
            #expect(lanes.grab(at: CGPoint(x: position.midpoint, y: 50)) == .handle(id: cut.id, isStart: false))
            #expect(lanes.grab(at: CGPoint(x: position.midpoint + 1, y: 50)) == .handle(id: cut.id, isStart: false))
        }
    }

    @Test(.timeLimit(.minutes(1))) func liftingAtTheLastMoveKeepsAResizedCollapsedCut() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let restore = setTightened(false, model)
        defer { restore() }
        model.rangeSelection = .init(track: nil, start: 4, end: 6)
        model.addManual(cut: true)
        let cut = try #require(model.selectedEdit)
        try #require(model.collapsed && cut.isEnabled && model.displayTime(4) == model.displayTime(6))

        let touch = surface(model)
        let start = CGPoint(x: 192, y: 50), last = CGPoint(x: 167, y: 50)   // half a second left of the start handle
        try #require(touch.dragTarget(at: start) == .handle(id: cut.id, isStart: true))
        touch.touchBegan(at: start)
        touch.touchMoved(to: last)
        let live = try #require(model.plan?.edits.first { $0.id == cut.id })
        #expect(live.startFrame == model.frame(3.5))
        #expect(model.sourceTime(3.5) == 6, "the live resize moved the join")

        touch.touchEnded(at: last)
        let kept = try #require(model.plan?.edits.first { $0.id == cut.id })
        #expect(kept.startFrame == live.startFrame)
        #expect(kept.endFrame == cut.endFrame)
        #expect(kept.decision == .adjusted)
    }

    @Test(.timeLimit(.minutes(1))) func releasingPastSlopStartsAndFinishesAPendingHandleDrag() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)

        let touch = surface(model)
        touch.touchBegan(at: CGPoint(x: 300, y: 50))
        touch.touchMoved(to: CGPoint(x: 308, y: 75))
        #expect(model.selectedEdit?.endFrame == mute.endFrame)
        touch.touchEnded(at: CGPoint(x: 325, y: 75))

        let resized = try #require(model.selectedEdit)
        #expect(resized.endFrame == model.frame(6.5))
        #expect(resized.decision == .adjusted)
    }

    @Test(.timeLimit(.minutes(1))) func aPanUsesTheDistanceFromItsLastMoveToRelease() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        model.viewDuration = 10

        touch.touchBegan(at: CGPoint(x: 500, y: 50))
        touch.touchMoved(to: CGPoint(x: 400, y: 50))
        #expect(abs(model.viewStart - 1) < 0.001)
        touch.touchEnded(at: CGPoint(x: 350, y: 50))
        #expect(abs(model.viewStart - 1.5) < 0.001)
    }

    @Test(.timeLimit(.minutes(1))) func aPendingHandleDragCannotPickUpAClipAfterPaging() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 1, start: 2, end: 3)
        model.moveSelection(toOutput: model.frame(14))
        model.rangeSelection = .init(track: 1, start: 4, end: 6)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        let before = try #require(model.plan)
        let clip = try #require(before.moves.first)
        let touch = surface(model)
        let lanes = controller(model, reach: .touch)
        let start = CGPoint(x: 600, y: 150)
        model.viewDuration = 10
        model.selectedMoveID = nil
        try #require(lanes.grab(at: start) == .handle(id: mute.id, isStart: false))

        touch.touchBegan(at: start)
        model.viewStart = 8.5
        try #require(lanes.grab(at: start) == .clip(id: clip.id, offset: model.frame(0.5)))
        touch.touchMoved(to: CGPoint(x: 625, y: 150))
        touch.touchEnded(at: CGPoint(x: 650, y: 150))

        #expect(model.selectedEditID == mute.id)
        #expect(model.selectedMoveID == nil)
        #expect(model.plan?.moves == before.moves)
        #expect(model.plan?.edits == before.edits)
    }

    @Test(.timeLimit(.minutes(1))) func aDelayedTapUsesItsOriginalTargetAndSeekPositionAfterPaging() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        model.playhead = 13.5
        model.addChapterAtPlayhead()
        model.selectedChapterID = nil
        model.selectedEditID = nil
        let touch = surface(model)
        model.viewDuration = 10
        let editPress = try #require(touch.capturePress(at: CGPoint(x: 500, y: 50)))
        let emptyPress = try #require(touch.capturePress(at: CGPoint(x: 500, y: 10)))

        model.viewStart = 8.5
        touch.press(editPress, count: 1)
        #expect(model.selectedEditID == mute.id)
        #expect(model.selectedChapterID == nil)
        #expect(abs(model.playhead - 5) < 0.001)

        model.viewStart = 8.5
        model.viewDuration = 10
        model.playhead = 13.5
        touch.press(emptyPress, count: 1)
        #expect(model.selectedEditID == nil)
        #expect(model.selectedChapterID == nil)
        #expect(model.selectedAudible == nil)
        #expect(abs(model.playhead - 5) < 0.001)
    }

    @Test(.timeLimit(.minutes(1))) func aDelayedTapOnEmptyLanesDoesNotSelectANewlyShownFiller() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false, kind: .filler)
        let filler = try #require(model.selectedEdit)
        model.selectedEditID = nil
        model.clickKindChip(.filler, solo: false)
        try #require(!model.showsEdit(filler))
        model.rangeSelection = .init(track: 1, start: 12, end: 13)

        let touch = surface(model)
        let press = try #require(touch.capturePress(at: CGPoint(x: 250, y: 50)))
        model.clickKindChip(.filler, solo: false)
        try #require(model.showsEdit(filler))
        touch.press(press, count: 1)

        #expect(model.selectedEditID == nil)
        #expect(model.rangeSelection == nil)
        #expect(abs(model.playhead - 5) < 0.001)
    }

    @Test(.timeLimit(.minutes(1))) func aDelayedTapSeeksToTheSourceTimeCapturedBeforeTightenedSwitches() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let restore = setTightened(false, model)
        defer { restore() }
        model.rangeSelection = .init(track: nil, start: 4, end: 6)
        model.addManual(cut: true)
        model.selectedEditID = nil

        for count in [1, 2] {
            let touch = surface(model)
            try #require(model.collapsed)
            try #require(model.sourceTime(8) == 10)
            let press = try #require(touch.capturePress(at: CGPoint(x: 400, y: 50)))
            model.showTightened = true
            model.playhead = 0
            touch.press(press, count: count)

            #expect(model.selectedEditID == nil)
            #expect(abs(model.playhead - 10) < 0.001, "display second 8 was source second 10 when the finger landed")
            model.showTightened = false
        }
    }

    @Test(.timeLimit(.minutes(1))) func aDelayedTapOnAChapterHiddenSinceLeavesChaptersHidden() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.playhead = 10
        model.addChapterAtPlayhead()
        let mark = try #require(model.selectedChapter)
        model.selectedChapterID = nil
        let flag = CGPoint(x: 520, y: 10)

        // The view paged during the wait: the tap still selects the chapter it landed on.
        var touch = surface(model)
        var press = try #require(touch.capturePress(at: flag))
        model.viewStart = 5
        touch.press(press, count: 1)
        #expect(model.selectedChapterID == mark.id)

        // The chapter was deleted during the wait: nothing is selected.
        model.selectedChapterID = nil
        touch = surface(model)
        press = try #require(touch.capturePress(at: flag))
        model.deleteChapter(mark.id)
        model.playhead = 3
        touch.press(press, count: 1)
        #expect(model.chapters.isEmpty)
        #expect(model.selectedChapterID == nil)
        #expect(model.playhead == 3, "the tap does nothing else")
    }

    @Test func twoFingerIntentTable() {
        func intent(_ dx: CGFloat, _ dy: CGFloat, _ scale: CGFloat) -> TwoFingerIntent {
            TwoFingerIntent.resolve(translation: CGPoint(x: dx, y: dy), scale: scale)
        }
        #expect(intent(0, 0, 1) == .undecided)
        #expect(intent(15, 0, 1) == .undecided, "under 16 pt")
        #expect(intent(10, 10, 1.05) == .undecided, "14 pt along the diagonal")
        #expect(intent(3, 1, 1.05) == .undecided, "a slow pinch, before its spread has changed 8%")
        #expect(intent(3, 1, 1.09) == .zoom, "the same slow pinch once it has")
        #expect(intent(2, 0, 0.9) == .zoom, "pinching in")
        #expect(intent(0, 0, 0.92) == .zoom, "exactly 8% in")
        #expect(intent(0, 0, 1.08) == .zoom, "exactly 8% out")
        #expect(intent(0, 0, 0.921) == .undecided)
        #expect(intent(0, 0, 1.079) == .undecided)
        #expect(intent(20, 0, 0.92) == .zoom, "an exact 8% inward pinch moving right does not select")
        #expect(intent(16, 0, 1) == .select)
        #expect(intent(20, 3, 1.02) == .select)
        #expect(intent(14, 12, 0.97) == .select, "more across than down")
        #expect(intent(40, 0, 1.1) == .zoom, "moving right while the spread changes is a pinch")
        #expect(intent(-20, 0, 1) == .zoom, "leftward")
        #expect(intent(-200, 5, 1.02) == .zoom)
        #expect(intent(2, 20, 1) == .zoom, "vertical")
        #expect(intent(12, 14, 1) == .zoom, "more down than across")
    }

    @Test func directTouchSpreadTakesPrecedenceOverRightwardTravel() throws {
        let scale = try #require(TwoFingerIntent.scale(from: 40, to: 44))
        #expect(abs(scale - 1.1) < 0.001)
        let travel = CGPoint(x: 20, y: 0)
        #expect(TwoFingerIntent.resolve(translation: travel, scale: scale) == .zoom)
    }

    @Test(.timeLimit(.minutes(1))) func aTwoFingerDragToTheRightSelectsARangeAndNeverZooms() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let before = try #require(model.plan)
        model.playhead = 1

        var touch = surface(model)
        let start = CGPoint(x: 300, y: 50)   // on the selected mute's end handle
        #expect(!touch.twoFingerMoved(from: start, by: CGPoint(x: 10, y: 1), scale: 1.02, around: 300))
        #expect(model.rangeSelection == nil, "undecided")
        touch.twoFingerMoved(from: start, by: CGPoint(x: 100, y: 2), scale: 1.03, around: 350)
        #expect(selection(model, is: 0, 6, 8))
        // The spread grows and a finger lifts. The selection still uses the original centroid.
        #expect(!touch.twoFingerMoved(from: CGPoint(x: 360, y: 80), by: CGPoint(x: 150, y: 2), scale: 1.3, around: 400))
        #expect(selection(model, is: 0, 6, 9))
        touch.twoFingerMoved(from: start, by: CGPoint(x: 200, y: 100), scale: 1.3, around: 400)   // onto track B
        #expect(selection(model, is: nil, 6, 10))
        touch.twoFingerEnded(by: CGPoint(x: 200, y: 100), cancelled: false)
        #expect(selection(model, is: nil, 6, 10))
        #expect(model.viewStart == 0 && model.viewDuration == 20, "selection leaves the viewport in place")
        #expect(model.plan?.edits == before.edits, "the edit under the fingers retains its bounds")
        #expect(model.playhead == 1)

        // From the ruler it covers both tracks.
        touch = surface(model)
        touch.twoFingerMoved(from: CGPoint(x: 100, y: 10), by: CGPoint(x: 200, y: 40), scale: 1, around: 100)
        touch.twoFingerEnded(by: CGPoint(x: 200, y: 40), cancelled: false)
        #expect(selection(model, is: nil, 2, 6))

        // A new gesture starts fresh, and cancellation keeps its last drawn range.
        touch.twoFingerMoved(from: CGPoint(x: 100, y: 150), by: CGPoint(x: 100, y: 0), scale: 1, around: 100)
        touch.twoFingerEnded(by: CGPoint(x: 300, y: 0), cancelled: true)
        #expect(selection(model, is: 1, 2, 4))
    }

    @Test(.timeLimit(.minutes(1))) func aSlowPinchZoomsOnceDecidedAndALeftwardDragDoesNothing() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.playhead = 1
        let centre = CGPoint(x: 500, y: 100)

        var touch = surface(model)
        #expect(!touch.twoFingerMoved(from: centre, by: CGPoint(x: 1, y: 0), scale: 1.03, around: 500))
        #expect(!touch.twoFingerMoved(from: centre, by: CGPoint(x: 2, y: 1), scale: 1.06, around: 500))
        #expect(model.viewDuration == 20, "nothing is applied while undecided")
        #expect(touch.twoFingerMoved(from: centre, by: CGPoint(x: 2, y: 1), scale: 1.1, around: 500))
        #expect(abs(model.viewDuration - 20 / 1.1) < 0.001, "the accumulated scale is applied at once")
        #expect(abs(model.viewStart - (10 - 10 / 1.1)) < 0.001, "around the time under the pinch")
        #expect(touch.twoFingerMoved(from: centre, by: CGPoint(x: 60, y: 0), scale: 1.05, around: 500))   // drifting right
        #expect(abs(model.viewDuration - 20 / 1.1 / 1.05) < 0.001, "and it continues")
        touch.twoFingerEnded(by: CGPoint(x: 60, y: 0), cancelled: false)
        #expect(model.rangeSelection == nil, "a pinch leaves the selection empty")

        touch = surface(model)   // 0 to 20 s again
        #expect(!touch.twoFingerMoved(from: centre, by: CGPoint(x: -100, y: 4), scale: 1, around: 500))
        #expect(!touch.twoFingerMoved(from: centre, by: CGPoint(x: 50, y: 4), scale: 1, around: 500), "the first direction decides the intent")
        touch.twoFingerEnded(by: CGPoint(x: 50, y: 4), cancelled: false)
        #expect(model.rangeSelection == nil)
        #expect(model.viewStart == 0 && model.viewDuration == 20)
        #expect(model.playhead == 1, "the playhead stays in place")
    }

    @Test(.timeLimit(.minutes(1))) func aLeftwardDragWaitsForPinchSpreadBeforeZooming() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let start = CGPoint(x: 500, y: 50)

        #expect(!touch.twoFingerMoved(from: start, by: CGPoint(x: -20, y: 0), scale: 1.02, around: 500))
        #expect(!touch.twoFingerMoved(from: start, by: CGPoint(x: -40, y: 0), scale: 1.06, around: 500))
        #expect(model.viewStart == 0 && model.viewDuration == 20)
        #expect(touch.twoFingerMoved(from: start, by: CGPoint(x: -60, y: 0), scale: 1.1, around: 500))
        #expect(abs(model.viewDuration - 20 / 1.1) < 0.001)
        #expect(touch.twoFingerMoved(from: start, by: CGPoint(x: -70, y: 0), scale: 1.02, around: 500))
        #expect(abs(model.viewDuration - 20 / 1.1 / 1.02) < 0.001)
    }

    @Test(.timeLimit(.minutes(1))) func aPinchEndingLastLetsTheNextGestureDecideAfresh() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let centre = CGPoint(x: 500, y: 100)

        touch.twoFingerBegan(pinch: true)
        #expect(touch.twoFingerMoved(from: centre, by: .zero, scale: 1.1, around: 500), "a pinch alone zooms")
        touch.twoFingerBegan(pinch: false)
        touch.twoFingerEnded(by: .zero, cancelled: false)   // the pan ends first
        #expect(touch.twoFingerMoved(from: centre, by: .zero, scale: 1.02, around: 500), "while the pinch is still down the gesture keeps zooming")
        touch.pinchEnded()

        model.viewStart = 0
        model.viewDuration = 20
        let start = CGPoint(x: 250, y: 50)
        #expect(!touch.twoFingerMoved(from: start, by: CGPoint(x: 5, y: 0), scale: 1.02, around: 250), "undecided again")
        #expect(model.viewStart == 0 && model.viewDuration == 20)
        touch.twoFingerMoved(from: start, by: CGPoint(x: 40, y: 0), scale: 1, around: 250)
        #expect(selection(model, is: 0, 5, 5.8), "a rightward drag selects")
    }

    @Test(.timeLimit(.minutes(1))) func aPinchAndPanEndingTogetherNeverTurnAZoomIntoASelection() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let centre = CGPoint(x: 500, y: 100)
        let drift = CGPoint(x: 60, y: 0)
        try #require(TwoFingerIntent.resolve(translation: drift, scale: 1) == .select, "the closing travel would select if the gesture were undecided")

        for pinchEndsFirst in [true, false] {
            let touch = surface(model)   // 0 to 20 s
            touch.twoFingerBegan(pinch: true)
            try #require(touch.twoFingerMoved(from: centre, by: .zero, scale: 1.1, around: 500))
            touch.twoFingerBegan(pinch: false)
            #expect(touch.twoFingerMoved(from: centre, by: drift, scale: 1.05, around: 500))
            let zoomed = model.viewDuration

            // Both recognizers end in one event. The pan reports its whole travel and the spread since the last zoom.
            if pinchEndsFirst {
                touch.pinchEnded()
                touch.twoFingerEnded(by: drift, scale: 1, cancelled: false)
            } else {
                touch.twoFingerEnded(by: drift, scale: 1, cancelled: false)
                touch.pinchEnded()
            }
            #expect(model.rangeSelection == nil, "the finished zoom is not replaced by a selection (pinch first: \(pinchEndsFirst))")
            #expect(model.viewDuration == zoomed)

            // Both ends have been handled, so the next gesture decides afresh.
            model.viewStart = 0
            model.viewDuration = 20
            let start = CGPoint(x: 250, y: 50)
            #expect(!touch.twoFingerMoved(from: start, by: CGPoint(x: 5, y: 0), scale: 1.02, around: 250), "undecided again")
            #expect(model.viewDuration == 20)
            touch.twoFingerMoved(from: start, by: CGPoint(x: 40, y: 0), scale: 1, around: 250)
            #expect(selection(model, is: 0, 5, 5.8), "a rightward drag selects")
            touch.twoFingerEnded(by: CGPoint(x: 40, y: 0), cancelled: false)
            model.rangeSelection = nil
        }
    }

    @Test(.timeLimit(.minutes(1))) func anExactEightPercentSpreadChangeAppliesTheFirstZoom() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let start = CGPoint(x: 500, y: 50)
        for scale: CGFloat in [0.92, 1.08] {
            let touch = surface(model)
            model.viewDuration = 10   // 0–10 s, so zooming out has room
            #expect(!touch.twoFingerMoved(from: start, by: CGPoint(x: -20, y: 0), scale: 1, around: 500), "leftward travel decides on zooming")
            #expect(touch.twoFingerMoved(from: start, by: CGPoint(x: -20, y: 0), scale: scale, around: 500))
            #expect(abs(model.viewDuration - 10 / Double(scale)) < 0.001)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aTwoFingerSelectionEndingNearItsStartDoesNotSeek() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let start = CGPoint(x: 250, y: 50)
        model.playhead = 1
        model.playbackDidStart(audition: nil)
        defer { model.stop() }

        touch.twoFingerMoved(from: start, by: CGPoint(x: 40, y: 0), scale: 1, around: 250)
        #expect(selection(model, is: 0, 5, 5.8))
        touch.twoFingerEnded(by: CGPoint(x: 5, y: 0), cancelled: false)
        #expect(selection(model, is: 0, 5, 5.1))
        #expect(model.playhead == 1)
        #expect(model.isPlaying)
    }

    @Test(.timeLimit(.minutes(1))) func aTwoFingerSelectionFollowsTheFingersBackInsideTheSlop() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let start = CGPoint(x: 250, y: 50)   // 5 s on track A

        touch.twoFingerMoved(from: start, by: CGPoint(x: 40, y: 0), scale: 1, around: 250)
        try #require(selection(model, is: 0, 5, 5.8))
        touch.twoFingerMoved(from: start, by: CGPoint(x: 5, y: 0), scale: 1, around: 250)   // inside the 10 pt slop
        #expect(selection(model, is: 0, 5, 5.1), "the range follows the fingers back toward the start")
        touch.twoFingerMoved(from: start, by: CGPoint(x: -5, y: 0), scale: 1, around: 250)
        #expect(selection(model, is: 0, 4.9, 5), "and past it")
        touch.twoFingerEnded(by: CGPoint(x: -5, y: 0), cancelled: true)
        #expect(selection(model, is: 0, 4.9, 5), "cancellation keeps the range last drawn")
    }

    @Test(.timeLimit(.minutes(1))) func aTwoFingerSelectionPastEitherEndStopsAtTheAudio() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let start = CGPoint(x: 250, y: 50)   // 5 s

        touch.twoFingerMoved(from: start, by: CGPoint(x: 40, y: 0), scale: 1, around: 250)
        #expect(selection(model, is: 0, 5, 5.8))
        touch.twoFingerMoved(from: start, by: CGPoint(x: -600, y: 0), scale: 1, around: 250)   // −7 s
        #expect(selection(model, is: 0, 0, 5))
        touch.twoFingerEnded(by: CGPoint(x: 1200, y: 0), cancelled: false)   // 29 s
        #expect(selection(model, is: 0, 5, 20))
    }

    @Test(.timeLimit(.minutes(1))) func aTwoFingerPanCanCrossTheSelectionThresholdOnRelease() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let start = CGPoint(x: 250, y: 50)
        let release = CGPoint(x: 18, y: 0)

        touch.twoFingerMoved(from: start, by: CGPoint(x: 15, y: 0), scale: 1, around: 250)
        #expect(model.rangeSelection == nil)
        touch.twoFingerEnded(by: release, cancelled: true)
        #expect(model.rangeSelection == nil)

        touch.twoFingerMoved(from: start, by: CGPoint(x: 15, y: 0), scale: 1, around: 250)
        touch.twoFingerEnded(by: release, scale: 1.1, cancelled: false)
        #expect(model.rangeSelection == nil, "release spread takes precedence over travel")

        touch.twoFingerMoved(from: start, by: CGPoint(x: 15, y: 0), scale: 1, around: 250)
        touch.twoFingerEnded(by: release, cancelled: false)
        #expect(selection(model, is: 0, 5, 5.36))
    }

    @Test(.timeLimit(.minutes(1))) func aTwoFingerTapPausesAndDoesNothingWithACardUp() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        defer { model.stop() }

        model.playbackDidStart(audition: nil)   // updates the playing state without starting audio
        touch.twoFingerTapped()
        #expect(!model.isPlaying, "a two-finger tap pauses")

        struct Stopped: Error {}
        model.run("Auto editing…", actionName: "Auto Edit", autoEdit: .init(fillersSkipped: true)) { _, _ in throw Stopped() }
        try #require(model.autoEditRun != nil)
        model.playbackDidStart(audition: nil)
        touch.twoFingerTapped()
        #expect(model.isPlaying, "the card blocks the tap just as it disables the Play button")
        model.stop()

        for _ in 0..<200 where model.isBusy { try await Task.sleep(nanoseconds: 50_000_000) }
        try #require(model.autoEditRun != nil, "the failed card is still up")
        model.playbackDidStart(audition: nil)
        touch.twoFingerTapped()
        #expect(model.isPlaying)
        model.dismissAutoEditOverlay()
        touch.twoFingerTapped()
        #expect(!model.isPlaying, "the tap works again once the card is dismissed")

        let empty = MultitrackEditorModel()
        empty.playsAudio = false
        let bare = surface(empty)
        defer { empty.stop() }
        empty.playbackDidStart(audition: nil)
        bare.twoFingerTapped()
        #expect(empty.isPlaying, "the tap leaves playback alone without a plan")
    }

    @Test func theTwoFingerPanRecognizesTogetherWithThePinchOnly() throws {
        let touch = LaneTouchSurface()
        defer { withExtendedLifetime(touch) {} }   // the recognizer's delegate is weak
        let all = touch.gestureRecognizers ?? []
        let pinch = try #require(all.first { $0 is UIPinchGestureRecognizer })
        let pan = try #require(all.compactMap { $0 as? UIPanGestureRecognizer }.first { $0.minimumNumberOfTouches == 2 })
        #expect(pan.maximumNumberOfTouches == 2)
        #expect(pan.delegate?.gestureRecognizer?(pan, shouldRecognizeSimultaneouslyWith: pinch) == true)
        for other in all where other !== pinch && other !== pan {
            #expect(pan.delegate?.gestureRecognizer?(pan, shouldRecognizeSimultaneouslyWith: other) != true)
        }
        #expect(all.contains { ($0 as? UITapGestureRecognizer)?.numberOfTouchesRequired == 2 })
    }

    @Test(.timeLimit(.minutes(1))) func aPendingSilenceGrabDoesNotResizeAMuteSelectedAfterTheFingerLanded() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        var plan = try #require(model.plan)
        // The mutes on track A span 400–500 pt and 510–520 pt.
        let first = Mute(track: 0, startFrame: model.frame(8), endFrame: model.frame(10), fadeFrames: 0, kind: "silence")
        let second = Mute(track: 0, startFrame: model.frame(10.2), endFrame: model.frame(10.4), fadeFrames: 0, kind: "silence")
        plan.silenceMutes = [first, second]
        model.editsChanged(plan, actionName: "Remove Silence")
        model.rangeSelection = nil
        let before = try #require(model.plan?.silenceMutes)
        let firstSel = MultitrackEditorModel.SilenceSelection(track: 0, startFrame: first.startFrame, endFrame: first.endFrame)
        let secondSel = MultitrackEditorModel.SilenceSelection(track: 0, startFrame: second.startFrame, endFrame: second.endFrame)
        let touch = surface(model)
        let p = CGPoint(x: 520, y: 50)   // 20 pt past the first mute's end, on the second mute's end
        model.selectedSilence = firstSel
        try #require(touch.dragTarget(at: p) == .silence(isStart: false))

        touch.touchBegan(at: p)
        model.selectedSilence = secondSel
        try #require(touch.dragTarget(at: p) == .silence(isStart: false), "the same grab for either mute")
        touch.touchMoved(to: CGPoint(x: 560, y: 50))
        touch.touchEnded(at: CGPoint(x: 600, y: 50))

        #expect(model.plan?.silenceMutes == before, "neither mute is resized")
        #expect(model.selectedSilence == secondSel)
        #expect(model.viewStart == 0 && model.viewDuration == 20, "the finger does nothing")
    }

    @Test(.timeLimit(.minutes(1))) func aFingerTapSelectsAudibleAudioAndDragsItsEdgeAsOneUndoStep() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        var plan = try #require(model.plan)
        let first = Mute(track: 0, startFrame: model.frame(2), endFrame: model.frame(5), fadeFrames: 0, kind: "silence")
        let second = Mute(track: 0, startFrame: model.frame(10), endFrame: model.frame(12), fadeFrames: 0, kind: "silence")
        plan.silenceMutes = [first, second]
        undo.beginUndoGrouping()
        model.editsChanged(plan, actionName: "Remove Silence")
        undo.endUndoGrouping()
        model.rangeSelection = nil

        let touch = surface(model)
        let edge = CGPoint(x: 260, y: 70)
        #expect(touch.dragTarget(at: edge) == nil, "an unselected section pans")
        tap(touch, at: CGPoint(x: 350, y: 70))
        #expect(model.selectedAudible == .init(track: 0, startFrame: first.endFrame, endFrame: second.startFrame))
        #expect(model.selectedSilence == nil)
        #expect(abs(model.playhead - 7) < 0.001)
        #expect(touch.dragTarget(at: edge) == .audible(isStart: true))
        #expect(touch.dragTarget(at: CGPoint(x: 260, y: 170)) == nil, "the edges are on the section's own track")

        touch.touchBegan(at: edge)
        touch.touchMoved(to: CGPoint(x: 225, y: 70))
        undo.beginUndoGrouping()
        touch.touchEnded(at: CGPoint(x: 200, y: 70))
        undo.endUndoGrouping()

        let mutes = try #require(model.plan?.silenceMutes)
        #expect(mutes.count == 2)
        let resized = try #require(mutes.first)
        #expect(abs(resized.endFrame - model.frame(4)) <= 1, "the edge ends at the release point")
        #expect(mutes.last == second)
        #expect(model.selectedAudible?.startFrame == resized.endFrame)
        #expect(model.viewStart == 0 && model.viewDuration == 20, "a drag does not pan")
        #expect(undo.undoActionName == "Adjust Audio Section")

        tap(touch, at: CGPoint(x: 750, y: 10))
        #expect(model.selectedAudible == nil)
        #expect(abs(model.playhead - 15) < 0.001)

        undo.undo()
        #expect(model.plan?.silenceMutes == [first, second])
        #expect(undo.undoActionName == "Remove Silence", "the whole drag was one step")
    }

    @Test(.timeLimit(.minutes(1))) func aFingerDragsTheMoveHandleOfASelectedAudibleSectionToMoveTheWholeClip() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        var plan = try #require(model.plan)
        plan.silenceMutes = [Mute(track: 0, startFrame: model.frame(2), endFrame: model.frame(5), fadeFrames: 0, kind: "silence"),
                             Mute(track: 0, startFrame: model.frame(10), endFrame: model.frame(12), fadeFrames: 0, kind: "silence")]
        model.editsChanged(plan, actionName: "Remove Silence")
        model.rangeSelection = nil

        let touch = surface(model)
        tap(touch, at: CGPoint(x: 350, y: 70))
        let sel = try #require(model.selectedAudible)
        let handle = CGPoint(x: 485, y: TrackLanesView.rulerHeight + 13)
        #expect(touch.dragTarget(at: handle) == .audibleMove(sel))

        touch.touchBegan(at: handle)
        touch.touchMoved(to: CGPoint(x: 935, y: handle.y))
        #expect(model.selectedAudible == nil)
        #expect(selection(model, is: 0, 5, 10))
        #expect(abs((model.moveGhost?.start ?? 0) - 14) < 0.001)

        touch.touchEnded(at: CGPoint(x: 935, y: handle.y))
        #expect(model.moveGhost == nil)
        let after = try #require(model.plan)
        let move = try #require(after.moves.first)
        #expect(move.track == 0 && move.startFrame == sel.startFrame && move.endFrame == sel.endFrame)
        #expect(abs(after.destination(move) - model.frame(14)) <= 2)
        #expect(model.selectedMoveID == move.id)
        #expect(model.viewStart == 0 && model.viewDuration == 20)
    }

    @Test(.timeLimit(.minutes(1))) func aTwoFingerDragOverASelectedAudibleSectionsEdgeOrMoveHandleSelectsARange() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        var plan = try #require(model.plan)
        let first = Mute(track: 0, startFrame: model.frame(2), endFrame: model.frame(5), fadeFrames: 0, kind: "silence")
        let second = Mute(track: 0, startFrame: model.frame(10), endFrame: model.frame(12), fadeFrames: 0, kind: "silence")
        plan.silenceMutes = [first, second]
        model.editsChanged(plan, actionName: "Remove Silence")
        model.rangeSelection = nil
        let before = try #require(model.plan)
        let undo = UndoManager()   // attached after the mutes, so any step is the gesture's
        model.undoManager = undo

        let touch = surface(model)
        tap(touch, at: CGPoint(x: 350, y: 70))   // select 5-10 s on track A
        let sel = try #require(model.selectedAudible)
        let edge = CGPoint(x: 260, y: 70), handle = CGPoint(x: 485, y: TrackLanesView.rulerHeight + 13)
        try #require(touch.dragTarget(at: edge) == .audible(isStart: true))
        try #require(touch.dragTarget(at: handle) == .audibleMove(sel))

        // Two fingers moving right from the start edge draw a selection and preserve the edge.
        touch.touchBegan(at: edge)   // the first finger lands on the edge
        touch.twoFingerMoved(from: edge, by: CGPoint(x: 100, y: 0), scale: 1, around: 260)
        touch.twoFingerEnded(by: CGPoint(x: 100, y: 0), cancelled: false)
        #expect(selection(model, is: 0, 5.2, 7.2))
        #expect(model.plan?.silenceMutes == [first, second], "the section's edge stays where it was")

        // Two fingers moving from the move handle draw a selection and leave the clip in place.
        tap(touch, at: CGPoint(x: 350, y: 70))
        try #require(model.selectedAudible == sel)
        touch.touchBegan(at: handle)
        touch.twoFingerMoved(from: handle, by: CGPoint(x: 100, y: 0), scale: 1, around: 485)
        #expect(model.moveGhost == nil, "the clip is not picked up")
        touch.twoFingerEnded(by: CGPoint(x: 100, y: 0), cancelled: false)
        #expect(selection(model, is: 0, 9.7, 11.7))
        #expect(model.plan?.moves == before.moves, "the clip stays where it is")
        #expect(model.viewStart == 0 && model.viewDuration == 20, "selection leaves the viewport in place")
        #expect(!undo.canUndo)
    }

    @Test(.timeLimit(.minutes(1))) func aPendingAudibleGrabDoesNotResizeASectionSelectedAfterTheFingerLanded() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        var plan = try #require(model.plan)
        let first = Mute(track: 0, startFrame: model.frame(8), endFrame: model.frame(10), fadeFrames: 0, kind: "silence")
        let second = Mute(track: 0, startFrame: model.frame(10.2), endFrame: model.frame(10.4), fadeFrames: 0, kind: "silence")
        plan.silenceMutes = [first, second]
        model.editsChanged(plan, actionName: "Remove Silence")
        model.rangeSelection = nil
        let before = try #require(model.plan?.silenceMutes)
        let firstSection = MultitrackEditorModel.AudibleSelection(track: 0, startFrame: first.endFrame, endFrame: second.startFrame)
        let later = try #require(model.plan?.audibleSection(track: 0, at: model.frame(15)))
        let secondSection = MultitrackEditorModel.AudibleSelection(track: 0, startFrame: later.lowerBound, endFrame: later.upperBound)
        let touch = surface(model)
        let p = CGPoint(x: 503, y: 70)   // 3 pt from the first section's start and 17 pt from the second's
        model.selectedAudible = firstSection
        try #require(touch.dragTarget(at: p) == .audible(isStart: true))

        touch.touchBegan(at: p)
        model.selectedAudible = secondSection
        try #require(touch.dragTarget(at: p) == .audible(isStart: true), "the same grab for either section")
        touch.touchMoved(to: CGPoint(x: 560, y: 70))
        touch.touchEnded(at: CGPoint(x: 600, y: 70))

        #expect(model.plan?.silenceMutes == before, "neither section is resized")
        #expect(model.selectedAudible == secondSection)
        #expect(model.viewStart == 0 && model.viewDuration == 20, "the finger does nothing")
    }

    @Test(.timeLimit(.minutes(1))) func aDelayedTapOnAudibleAudioReshapedSinceSelectsNothing() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        var plan = try #require(model.plan)
        plan.silenceMutes = [Mute(track: 0, startFrame: model.frame(2), endFrame: model.frame(5), fadeFrames: 0, kind: "silence"),
                             Mute(track: 0, startFrame: model.frame(10), endFrame: model.frame(12), fadeFrames: 0, kind: "silence")]
        model.editsChanged(plan, actionName: "Remove Silence")

        let touch = surface(model)
        let p = CGPoint(x: 350, y: 70)
        let press = try #require(touch.capturePress(at: p))
        var reshaped = try #require(model.plan)
        reshaped.silenceMutes[1].startFrame = model.frame(9)
        model.editsChanged(reshaped, actionName: "Adjust Silence")
        model.playhead = 1
        touch.press(press, count: 1)

        #expect(model.selectedAudible == nil)
        #expect(model.playhead == 1, "the tap does nothing else")

        tap(touch, at: p)
        #expect(model.selectedAudible == .init(track: 0, startFrame: model.frame(5), endFrame: model.frame(9)))
    }

    /// A finger drags the end edge of a mute on track A from 6 s to 7 s. `start` runs while the finger is still down.
    /// The drag must already be committed as its own undo step, and lifting the finger afterwards changes nothing.
    private func startDuringAFingerDrag(_ dir: URL, _ start: (MultitrackEditorModel) -> Void) async throws {
        let model = try await loadedModel(dir)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        undo.beginUndoGrouping()
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        undo.endUndoGrouping()
        let mute = try #require(model.selectedEdit)

        let touch = surface(model)
        touch.touchBegan(at: CGPoint(x: 310, y: 50))   // 10 pt past the end edge at 6 s
        touch.touchMoved(to: CGPoint(x: 350, y: 50))   // 7 s
        let live = try #require(model.plan?.edits.first { $0.id == mute.id })
        try #require(abs(live.endFrame - model.frame(7)) <= 1, "the drag has already resized the edit")
        try #require(live.decision == mute.decision, "the resize is still in progress")
        try #require(undo.undoActionName == "Mute Selection", "the drag has not registered undo yet")

        undo.beginUndoGrouping()
        start(model)
        undo.endUndoGrouping()
        #expect(model.isBusy)
        let kept = try #require(model.plan?.edits.first { $0.id == mute.id })
        #expect(abs(kept.endFrame - model.frame(7)) <= 1)
        #expect(kept.decision == .adjusted, "starting the work committed the drag")
        #expect(undo.undoActionName == "Adjust Edit")

        touch.touchMoved(to: CGPoint(x: 400, y: 50))
        touch.touchEnded(at: CGPoint(x: 400, y: 50))
        #expect(model.plan?.edits.first { $0.id == mute.id } == kept, "the drag is over")

        // Any undo step from the work goes in its own group.
        undo.beginUndoGrouping()
        defer { undo.endUndoGrouping() }
        for _ in 0..<200 where model.isBusy { try await Task.sleep(nanoseconds: 50_000_000) }
        #expect(model.status == .ready)
        #expect(model.plan?.edits.first { $0.id == mute.id }?.decision == .adjusted, "the committed drag survives completion")
    }

    @Test(.timeLimit(.minutes(1))) func aPassStartedDuringAFingerDragKeepsTheDragAsItsOwnUndoStep() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startDuringAFingerDrag(dir) { model in
            model.run("Test pass…", actionName: "Test Pass") { _, plan in
                try await Task.sleep(nanoseconds: 100_000_000)
                return plan
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func findClicksStartedDuringAFingerDragKeepsTheDragAsItsOwnUndoStep() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await startDuringAFingerDrag(dir) { $0.detectClicks() }
    }

    @Test(.timeLimit(.minutes(1))) func anExportStartedDuringAFingerDragKeepsTheDragAsItsOwnUndoStep() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try await startDuringAFingerDrag(dir) { $0.export(.twoTracks(directory: out)) { _ in } }
    }

    @Test(.timeLimit(.minutes(1))) func aPencilStrokeFromEmptyLanesSelectsFromWhereTheTipLanded() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let before = try #require(model.plan?.edits)
        let landing = CGPoint(x: 200, y: 50)
        try #require(touch.dragTarget(at: landing) == nil)
        try #require(model.rangeSelection == nil)

        touch.pencilBegan(at: landing)
        #expect(model.rangeSelection == nil)
        touch.pencilMoved(to: CGPoint(x: 206, y: 52))
        #expect(selection(model, is: 0, 4, 4.12), "the range grows from where the tip landed")
        touch.pencilMoved(to: CGPoint(x: 300, y: 60))
        #expect(selection(model, is: 0, 4, 6))
        touch.pencilEnded(at: CGPoint(x: 350, y: 60))
        #expect(selection(model, is: 0, 4, 7))
        #expect(model.viewStart == 0 && model.viewDuration == 20, "the Pencil never pans")
        #expect(model.plan?.edits == before)

        let rulerEnd = CGPoint(x: 200, y: 10)
        touch.pencilBegan(at: CGPoint(x: 100, y: 10))
        touch.pencilMoved(to: rulerEnd)
        touch.pencilEnded(at: rulerEnd)
        #expect(model.rangeSelection == nil)
        #expect(abs(model.playhead - 4) < 0.001)

        touch.pencilBegan(at: CGPoint(x: 600, y: 50))
        touch.pencilMoved(to: CGPoint(x: 500, y: 50))
        try #require(selection(model, is: 0, 10, 12))
        touch.pencilCancelled(at: CGPoint(x: 400, y: 50))
        #expect(selection(model, is: 0, 10, 12), "cancellation keeps the last drawn range")
        #expect(model.plan?.edits == before)
    }

    @Test(.timeLimit(.minutes(1))) func aPencilRangeWaitsForItsTravelAndRecognizesMovementAtLift() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let start = CGPoint(x: 200, y: 50), near = CGPoint(x: 203, y: 50), end = CGPoint(x: 210, y: 50)
        try #require(touch.dragTarget(at: start) == nil)
        try #require(near.x - start.x < LaneTouchSurface.pencilRangeTravel)
        try #require(model.rangeSelection == nil)
        touch.pencilBegan(at: start)
        #expect(touch.pencilStrokeState(travel: 0, active: false, ending: true) == .failed, "a stationary Pencil tap stays a tap")
        #expect(touch.pencilStrokeState(travel: near.x - start.x, active: false, ending: false) == .possible)
        #expect(touch.pencilStrokeState(travel: near.x - start.x, active: false, ending: true) == .failed, "a wobble stays a tap")
        touch.pencilLifted()
        #expect(model.rangeSelection == nil)

        touch.pencilBegan(at: start)
        try #require(model.rangeSelection == nil)
        try #require(touch.pencilStrokeState(travel: end.x - start.x, active: false, ending: true) == .ended)
        touch.pencilEnded(at: end)
        #expect(selection(model, is: 0, 4, 4.2), "a stroke first recognized at lift uses the final point")
    }

    @Test(.timeLimit(.minutes(1))) func aPencilStrokeShorterThanItsTravelChangesNothingAndRestoresTheRange() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let previous = MultitrackEditorModel.RangeSelection(track: 1, start: 12, end: 14)
        model.rangeSelection = previous
        let before = try #require(model.plan?.edits)
        let start = CGPoint(x: 400, y: 50)
        let travel = LaneTouchSurface.pencilRangeTravel
        #expect(travel == 6)
        try #require(!model.isBusy && touch.dragTarget(at: start) == nil)
        for dx in [-(travel - 0.5), travel - 0.5] {
            touch.pencilBegan(at: start)
            #expect(touch.pencilStrokeState(travel: dx, active: false, ending: false) == .possible)
            #expect(touch.pencilStrokeState(travel: dx, active: false, ending: true) == .failed, "a short stroke stays a tap")

            let outward = dx * 2
            try #require(touch.pencilStrokeState(travel: outward, active: false, ending: false) == .began)
            touch.pencilMoved(to: CGPoint(x: start.x + outward, y: 50))
            try #require(model.rangeSelection != nil && model.rangeSelection != previous)
            #expect(touch.pencilStrokeState(travel: dx, active: true, ending: true) == .ended)
            touch.pencilEnded(at: CGPoint(x: start.x + dx, y: 50))
            #expect(model.plan?.edits == before)
            #expect(model.rangeSelection == previous)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aPencilStrokeJustPastItsTravelSelectsOrDeletes() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let before = try #require(model.plan?.edits)
        let start = CGPoint(x: 400, y: 50)
        let travel = LaneTouchSurface.pencilRangeTravel   // 0.12 s at 50 pt a second
        try #require(!model.isBusy && touch.dragTarget(at: start) == nil)
        touch.pencilBegan(at: start)
        #expect(touch.pencilStrokeState(travel: travel - 0.5, active: false, ending: false) == .possible)
        #expect(touch.pencilStrokeState(travel: travel, active: false, ending: false) == .began)
        #expect(touch.pencilStrokeState(travel: -travel, active: false, ending: true) == .ended)
        let right = CGPoint(x: start.x + travel, y: 50)
        touch.pencilMoved(to: right)
        touch.pencilEnded(at: right)
        #expect(selection(model, is: 0, 8, 8.12))
        #expect(model.plan?.edits == before)

        model.rangeSelection = nil   // otherwise the tip would land on the selection and drag it
        let left = CGPoint(x: start.x - travel, y: 50)
        touch.pencilBegan(at: start)
        touch.pencilMoved(to: left)
        touch.pencilEnded(at: left)
        let cut = try #require(model.plan?.edits.first { $0.note == "added by you" })
        #expect(cut.scope == .both)
        #expect(abs(cut.startFrame - model.frame(7.88)) <= 1)
        #expect(cut.endFrame == model.frame(8))
        #expect(model.selectedEditID == cut.id)
        #expect(model.rangeSelection == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aPencilStrokeKeepsTheRoleItTookWhereTheTipLanded() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 8, end: 10)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        let before = try #require(model.plan?.edits)
        let touch = surface(model)
        let landing = CGPoint(x: 200, y: 50), end = CGPoint(x: 250, y: 50)
        try #require(touch.dragTarget(at: landing) == nil)

        touch.pencilBegan(at: landing)
        model.viewStart = 4
        try #require(touch.dragTarget(at: landing) == .handle(id: mute.id, isStart: true))
        touch.pencilMoved(to: end)
        touch.pencilEnded(at: end)

        #expect(selection(model, is: 0, 4, 9))
        #expect(model.plan?.edits == before)
    }

    @Test(.timeLimit(.minutes(1))) func aPencilDragsAnEdgeWithAPencilSizedReachAndSlop() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        let touch = surface(model)
        let landing = CGPoint(x: 303, y: 50)
        try #require(mute.endFrame == model.frame(6))
        try #require(touch.dragTarget(at: landing) == .handle(id: mute.id, isStart: false))

        touch.pencilBegan(at: landing)
        #expect(touch.pencilStrokeState(travel: 4, active: false, ending: false) == .possible)
        #expect(touch.pencilStrokeState(travel: 6, active: false, ending: true) == .ended)
        touch.pencilMoved(to: CGPoint(x: 307, y: 50))
        #expect(model.selectedEdit?.endFrame == mute.endFrame, "four points is still within the Pencil slop")
        touch.pencilMoved(to: CGPoint(x: 309, y: 50))
        let live = try #require(model.selectedEdit)
        #expect(abs(live.endFrame - model.frame(6.18)) <= 1)
        touch.pencilEnded(at: CGPoint(x: 350, y: 50))
        #expect(model.selectedEdit?.endFrame == model.frame(7))
        #expect(model.selectedEdit?.decision == .adjusted)
        #expect(model.rangeSelection == nil)
        #expect(model.viewStart == 0 && model.viewDuration == 20)

        let past = CGPoint(x: 365, y: 50)
        try #require(touch.dragTarget(at: past) == .handle(id: mute.id, isStart: false), "a finger keeps the touch reach")
        let end = CGPoint(x: 400, y: 50)
        touch.pencilBegan(at: past)
        touch.pencilMoved(to: end)
        touch.pencilEnded(at: end)
        #expect(selection(model, is: 0, 7.3, 8))
        #expect(model.selectedEdit?.endFrame == model.frame(7))
    }

    @Test(.timeLimit(.minutes(1))) func aPencilSwipeRightToLeftDeletesTheSwipedTimeFromBothTracksAsOneUndoStep() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        let before = try #require(model.plan)
        let start = CGPoint(x: 400, y: 50), middle = CGPoint(x: 300, y: 50), end = CGPoint(x: 200, y: 50)
        try #require(touch.dragTarget(at: start) == nil)
        try #require(model.selectedEditID == nil)
        try #require(!undo.canUndo)

        undo.beginUndoGrouping()
        touch.pencilBegan(at: start)
        touch.pencilMoved(to: CGPoint(x: 390, y: 50))
        #expect(selection(model, is: 0, 7.8, 8), "the swiped range shows during the stroke")
        touch.pencilMoved(to: middle)
        touch.pencilEnded(at: end)
        undo.endUndoGrouping()

        let added = try #require(model.plan?.edits.filter { $0.note == "added by you" })
        try #require(added.count == 1)
        let cut = try #require(added.first)
        #expect(cut.scope == .both)
        #expect(cut.startFrame == model.frame(4))
        #expect(cut.endFrame == model.frame(8))
        #expect(model.rangeSelection == nil)
        #expect(model.selectedEditID == cut.id, "the Pencil selects the cut it made")
        #expect(undo.undoActionName == "Delete Range")
        undo.undo()
        #expect(model.plan?.edits == before.edits)
        #expect(!undo.canUndo)

        touch.pencilBegan(at: start)
        touch.pencilMoved(to: middle)
        touch.pencilEnded(at: CGPoint(x: 450, y: 50))
        #expect(selection(model, is: 0, 8, 9), "the direction is measured from landing to lift")
        #expect(model.plan?.edits == before.edits)

        model.status = .busy("Testing")
        try #require(model.isBusy)
        touch.pencilBegan(at: CGPoint(x: 400, y: 150))
        touch.pencilMoved(to: CGPoint(x: 300, y: 150))
        try #require(selection(model, is: 1, 6, 8))
        touch.pencilEnded(at: CGPoint(x: 200, y: 150))
        #expect(model.plan?.edits == before.edits)
        #expect(selection(model, is: 0, 8, 9), "a refused delete restores the previous selection")
    }

    @Test(.timeLimit(.minutes(1))) func aPencilStrokeBeginningOnALockedHandleCannotDeleteAfterUnlock() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        let before = try #require(model.plan?.edits)
        let touch = surface(model)
        let start = CGPoint(x: 300, y: 50), middle = CGPoint(x: 275, y: 50), end = CGPoint(x: 250, y: 50)
        try #require(touch.dragTarget(at: start) == .handle(id: mute.id, isStart: false))
        model.status = .busy("Testing")
        try #require(model.isBusy && touch.dragTarget(at: start) == nil)

        touch.pencilBegan(at: start)
        touch.pencilMoved(to: middle)
        try #require(selection(model, is: 0, 5.5, 6))
        model.status = .ready
        try #require(!model.isBusy)
        touch.pencilEnded(at: end)

        #expect(model.plan?.edits == before)
        #expect(model.selectedEditID == mute.id)
        #expect(model.rangeSelection == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aPassDuringAPencilRangePreventsDeleteEvenWhenItFinishesBeforeLift() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        let before = try #require(model.plan?.edits)
        let start = CGPoint(x: 400, y: 50), middle = CGPoint(x: 300, y: 50), end = CGPoint(x: 200, y: 50)
        try #require(!model.isBusy && touch.dragTarget(at: start) == nil)
        touch.pencilBegan(at: start)
        touch.pencilMoved(to: middle)
        try #require(selection(model, is: 0, 6, 8))

        model.run("Testing", actionName: "Test") { _, plan in plan }
        try #require(model.isBusy)
        for _ in 0..<200 where model.isBusy { try await Task.sleep(nanoseconds: 50_000_000) }
        try #require(model.status == .ready && model.plan?.edits == before)
        touch.pencilEnded(at: end)

        #expect(model.plan?.edits == before)
        #expect(model.rangeSelection == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aTooShortPencilDeleteRestoresThePreviousRange() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let touch = surface(model)
        model.viewStart = 4
        model.viewDuration = 0.5
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        let previous = try #require(model.rangeSelection)
        let before = try #require(model.plan?.edits)
        let start = CGPoint(x: 200, y: 150), end = CGPoint(x: 180, y: 150)
        try #require(!model.isBusy && touch.dragTarget(at: start) == nil)

        touch.pencilBegan(at: start)
        touch.pencilMoved(to: end)
        try #require(selection(model, is: 1, 4.09, 4.1))
        touch.pencilEnded(at: end)

        #expect(model.plan?.edits == before)
        #expect(model.rangeSelection == previous)
    }

    @Test(.timeLimit(.minutes(1))) func aPencilTouchThatNeverMovesLeavesFingersAsBefore() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 4, end: 6)
        model.addManual(cut: false)
        let mute = try #require(model.selectedEdit)
        let before = try #require(model.plan?.edits)
        let touch = surface(model)
        let nearHandle = CGPoint(x: 303, y: 50), empty = CGPoint(x: 700, y: 50)
        try #require(touch.dragTarget(at: nearHandle) == .handle(id: mute.id, isStart: false))
        try #require(touch.dragTarget(at: empty) == nil)

        touch.pencilBegan(at: nearHandle)
        touch.pencilLifted()
        touch.pencilMoved(to: CGPoint(x: 350, y: 50))
        #expect(model.plan?.edits == before)
        #expect(model.rangeSelection == nil)

        touch.pencilBegan(at: empty)
        touch.pencilLifted()
        touch.pencilMoved(to: CGPoint(x: 750, y: 50))
        #expect(model.rangeSelection == nil)

        model.viewDuration = 10
        let panStart = CGPoint(x: 500, y: 50)
        try #require(touch.dragTarget(at: panStart) == nil)
        touch.touchBegan(at: panStart)
        touch.touchMoved(to: CGPoint(x: 400, y: 50))
        touch.touchEnded(at: CGPoint(x: 350, y: 50))
        #expect(abs(model.viewStart - 1.5) < 0.001)

        let handle = CGPoint(x: 450, y: 50)   // 6 s after the pan
        try #require(touch.dragTarget(at: handle) == .handle(id: mute.id, isStart: false))
        touch.touchBegan(at: handle)
        touch.touchMoved(to: CGPoint(x: 458, y: 50))
        #expect(model.selectedEdit?.endFrame == mute.endFrame)

        touch.touchMoved(to: CGPoint(x: 475, y: 50))
        try #require(model.selectedEdit?.endFrame == model.frame(6.25))
        touch.pencilCancelled(at: .zero)
        touch.touchEnded(at: CGPoint(x: 500, y: 50))
        #expect(model.selectedEdit?.endFrame == model.frame(6.5), "an idle Pencil leaves a finger drag active")
    }
    #endif
}
