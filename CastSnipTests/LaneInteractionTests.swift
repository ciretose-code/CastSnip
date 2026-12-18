//
//  LaneInteractionTests.swift
//  CastSnipTests
//
//  Taps and chapter hit-tests on the track lanes, through the shared lane controller.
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
    private func controller(_ model: MultitrackEditorModel) -> LaneInteractionController {
        model.viewStart = 0
        model.viewDuration = 20
        return LaneInteractionController(model: model, geometry: .init(width: 1000, rulerHeight: 22, laneHeight: 100))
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
}
