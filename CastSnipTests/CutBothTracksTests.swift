//
//  CutBothTracksTests.swift
//  CastSnipTests
//
//  A mute on one track becomes a both-track cut when the other track is already muted over it.
//  X with no dragged range cuts the selected mute from both tracks.
//

import Foundation
import Testing
@_spi(Testing) import AutoEditKit
@testable import CastSnip

@MainActor
struct CutBothTracksTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cut-both-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func loadedModel(_ dir: URL) async throws -> MultitrackEditorModel {
        let rate = 8000.0
        let tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone, rate: rate, to: b)
        let model = MultitrackEditorModel(settings: .shared)
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        model.undoManager = UndoManager()
        model.importTracks([a, b], restore: false)
        for _ in 0..<200 where model.status != .ready {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
        return model
    }

    private func mute(_ model: MultitrackEditorModel, track: Int?, _ start: Double, _ end: Double,
                      kind: ReviewEdit.Kind = .filler) -> ReviewEdit? {
        model.rangeSelection = .init(track: track, start: start, end: end)
        model.addManual(cut: false, kind: kind)
        return model.selectedEdit
    }

    @Test(.timeLimit(.minutes(1))) func filteringOverAMutedOtherTrackCutsBoth() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)

        let b = try #require(mute(model, track: 1, 2, 4))
        #expect(b.scope == .track(1))
        let a = try #require(mute(model, track: 0, 2, 4))
        #expect(a.scope == .both)
        #expect(a.isEnabled)
        #expect(model.plan?.cuts.contains { $0.startFrame <= a.startFrame && $0.endFrame >= a.endFrame } == true)
    }

    @Test(.timeLimit(.minutes(1))) func removeSilenceOnTheOtherTrackCountsAsMuted() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        var plan = try #require(model.plan)
        let rate = plan.sampleRate
        plan.silenceMutes = [Mute(track: 1, startFrame: Int64(1 * rate), endFrame: Int64(5 * rate), fadeFrames: 0, kind: "silence")]
        model.editsChanged(plan, actionName: "Test Silence")

        let a = try #require(mute(model, track: 0, 2, 3))
        #expect(a.scope == .both)
        // Only partly covered by the silence (ends at 5 s): stays a one-track mute.
        let partial = try #require(mute(model, track: 0, 4.5, 6.5))
        #expect(partial.scope == .track(0))
        // Even a sliver of audible B beyond A's own 10 ms fade is not enough: 4.0 to 5.05 s.
        let sliver = try #require(mute(model, track: 0, 4.0, 5.05))
        #expect(sliver.scope == .track(0))
        // Exactly the muted span is.
        let exact = try #require(mute(model, track: 0, 1, 5))
        #expect(exact.scope == .both)
    }

    @Test(.timeLimit(.minutes(1))) func applyingASkippedMuteCutsBothWhenTheOtherTrackIsMuted() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)

        let a = try #require(mute(model, track: 0, 8, 9))
        model.toggle(a.id)                                   // skip A
        #expect(model.plan?.edits.first { $0.id == a.id }?.isEnabled == false)
        _ = try #require(mute(model, track: 1, 8, 9))        // B muted; the skipped A does not count
        #expect(model.plan?.edits.first { $0.id == a.id }?.scope == .track(0))

        model.toggle(a.id)                                   // apply A: B is muted, so cut both
        let applied = try #require(model.plan?.edits.first { $0.id == a.id })
        #expect(applied.isEnabled)
        #expect(applied.scope == .both)
    }

    @Test(.timeLimit(.minutes(1))) func xCutsTheSelectedMuteFromBothTracks() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)

        let a = try #require(mute(model, track: 0, 10, 12))
        #expect(a.scope == .track(0))
        model.selectedEditID = a.id
        model.cutSelection()
        let cut = try #require(model.plan?.edits.first { $0.id == a.id })
        #expect(cut.scope == .both)
        #expect(cut.isEnabled)
        #expect(model.plan?.cuts.isEmpty == false)

        // A skipped edit is applied by X too.
        let skipped = try #require(mute(model, track: 1, 14, 15))
        model.toggle(skipped.id)
        model.selectedEditID = skipped.id
        model.cutSelection()
        let applied = try #require(model.plan?.edits.first { $0.id == skipped.id })
        #expect(applied.scope == .both && applied.isEnabled)
    }

    @Test(.timeLimit(.minutes(1))) func xWithADraggedRangeStillCutsThatRange() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: nil, start: 3, end: 4)
        model.cutSelection()
        #expect(model.selectedEdit?.scope == .both)
    }
}

@MainActor
struct HideMutesTests {
    private func edit(_ scope: ReviewEdit.Scope, enabled: Bool = true) -> ReviewEdit {
        ReviewEdit(kind: .filler, scope: scope, startFrame: 0, endFrame: 100, fadeFrames: 0, isEnabled: enabled)
    }

    @Test func hidingMutesKeepsOnlyCutsSkippedEditsAndTheSelection() {
        let mute = edit(.track(0)), muteBoth = edit(.muteBoth), cut = edit(.both), skipped = edit(.track(1), enabled: false)
        func draws(_ e: ReviewEdit, show: Bool, selected: UUID? = nil) -> Bool {
            TrackLanesView.drawsEdit(e, showMutes: show, selectedID: selected)
        }
        for e in [mute, muteBoth, cut, skipped] { #expect(draws(e, show: true)) }
        #expect(!draws(mute, show: false))
        #expect(!draws(muteBoth, show: false))
        #expect(draws(cut, show: false))
        #expect(draws(skipped, show: false))
        #expect(draws(mute, show: false, selected: mute.id))
    }
}

@MainActor
struct CutSelectedMuteBothTests {
    @Test func xTurnsAMuteBothEditIntoABothTrackCut() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cut-mb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rate = 8000.0
        let tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone, rate: rate, to: b)
        let model = MultitrackEditorModel(settings: .shared)
        model.savesReviews = false; model.transcribesInBackground = false; model.playsAudio = false
        model.undoManager = UndoManager()
        model.importTracks([a, b], restore: false)
        for _ in 0..<200 where model.status != .ready { try await Task.sleep(nanoseconds: 50_000_000) }
        try #require(model.status == .ready)

        var plan = try #require(model.plan)
        let mb = ReviewEdit(kind: .contentTrim, scope: .muteBoth, startFrame: Int64(2 * rate), endFrame: Int64(4 * rate),
                            fadeFrames: 0, isEnabled: false)
        plan.edits.append(mb)
        model.editsChanged(plan, actionName: "Test Add")
        model.selectedEditID = mb.id
        model.cutSelection()
        let cut = try #require(model.plan?.edits.first { $0.id == mb.id })
        #expect(cut.scope == .both)
        #expect(cut.isEnabled)
    }
}

@MainActor
struct PromoteOnEditsChangedTests {
    @Test(.timeLimit(.minutes(1))) func anEnabledMuteOverASilentTrackBecomesACutInOneUndoStep() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("promote-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rate = 8000.0
        let tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone, rate: rate, to: b)
        let model = MultitrackEditorModel(settings: .shared)
        model.savesReviews = false; model.transcribesInBackground = false; model.playsAudio = false
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        model.importTracks([a, b], restore: false)
        for _ in 0..<200 where model.status != .ready { try await Task.sleep(nanoseconds: 50_000_000) }
        try #require(model.status == .ready)

        // B is already muted 2–6 s.
        var plan = try #require(model.plan)
        plan.silenceMutes = [Mute(track: 1, startFrame: Int64(2 * rate), endFrame: Int64(6 * rate), fadeFrames: 0, kind: "silence")]
        undo.beginUndoGrouping()
        model.editsChanged(plan, actionName: "Test Silence")
        undo.endUndoGrouping()

        // An enabled filler on A inside it, arriving the way a pass would add it.
        plan = try #require(model.plan)
        let filler = ReviewEdit(kind: .filler, scope: .track(0), startFrame: Int64(3 * rate), endFrame: Int64(4 * rate),
                                fadeFrames: 0, isEnabled: true)
        plan.edits.append(filler)
        undo.beginUndoGrouping()
        model.editsChanged(plan, actionName: "Test Filler")
        undo.endUndoGrouping()
        #expect(model.plan?.edits.first { $0.id == filler.id }?.scope == .both)

        undo.undo()
        #expect(model.plan?.edits.contains { $0.id == filler.id } == false)   // one step took it all back
    }
}
