//
//  LaneInteractionTests.swift
//  CastSnipTests
//
//  Taps, drags and hit-tests on the track lanes, through the shared lane controller.
//  Nothing is saved, no audio plays and nothing is transcribed.
//

import CoreGraphics
import Foundation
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
}
