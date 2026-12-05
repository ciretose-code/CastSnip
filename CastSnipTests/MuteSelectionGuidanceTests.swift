//
//  MuteSelectionGuidanceTests.swift
//  CastSnipTests
//
//  A drag that crosses from one lane onto the other becomes a both-track selection.
//  Filler and Mute on that selection add the same filter to A and B as one undo step.
//  A cut is still one shared edit. Nothing is written to the review folder and no audio plays.
//

import Foundation
import Testing
import AutoEditKit
@testable import CastSnip

@MainActor
struct MuteSelectionGuidanceTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mute-guidance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// An editor with two 20 s tone tracks loaded (nothing saved, no audio played).
    private func loadedModel(_ dir: URL) async throws -> (MultitrackEditorModel, UndoManager) {
        let rate = 8000.0
        let tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        let model = MultitrackEditorModel()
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

    @Test func draggingOntoTheOtherLanePromotesToBothTracksAndStaysThere() {
        let sel = MultitrackEditorModel.RangeSelection.self
        #expect(sel.draggingTrack(from: 0, pointerLane: 0) == 0)
        #expect(sel.draggingTrack(from: 1, pointerLane: 1) == 1)
        #expect(sel.draggingTrack(from: 0, pointerLane: 1) == nil)
        #expect(sel.draggingTrack(from: 1, pointerLane: 0) == nil)
        // The ruler and the space outside the lanes do not promote.
        #expect(sel.draggingTrack(from: 0, pointerLane: nil) == 0)
        // Option-drag and ruler-drag already span both, and stay both.
        #expect(sel.draggingTrack(from: nil, pointerLane: 1) == nil)
        // The drag stores the promoted lane, so crossing back stays both.
        let promoted = sel.draggingTrack(from: 0, pointerLane: 1)
        #expect(sel.draggingTrack(from: promoted, pointerLane: 0) == nil)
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
}
