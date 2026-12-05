//
//  TightenRestoreTests.swift
//  CastSnipTests
//
//  Restoring one tightened pause puts that stretch back and remembers it.
//  The other pauses stay cut. Clearing Tighten does not forget a kept pause.
//  Undo puts the pause, or the keep, back. Nothing is written and no audio plays.
//

import Foundation
import Testing
import AutoEditKit
@testable import CastSnip

@MainActor
struct TightenRestoreTests {
    private func editor() async throws -> (MultitrackEditorModel, UndoManager) {
        let rate = 16_000.0
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tighten-restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var samples = [Float](repeating: 0, count: Int(rate * 7))
        for i in samples.indices { samples[i] = Float.random(in: -0.0003...0.0003) }
        for (a, b) in [(0.0, 1.0), (3.0, 4.0), (6.0, 7.0)] {
            for i in Int(a * rate)..<Int(b * rate) {
                samples[i] = 0.2 * Float(sin(2 * Double.pi * 220 * Double(i) / rate))
            }
        }
        let a = dir.appendingPathComponent("a.wav")
        let b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(samples, rate: rate, to: a)
        try AutoEditSession.writeWAV([Float](repeating: 0, count: samples.count), rate: rate, to: b)
        let model = MultitrackEditorModel()
        model.savesReviews = false
        model.playsAudio = false
        model.transcribesInBackground = false
        model.reviewsFolder = dir
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        model.importTracks([a, b], restore: false)
        try await waitUntilReady(model)
        return (model, undo)
    }

    private func waitUntilReady(_ model: MultitrackEditorModel) async throws {
        for _ in 0..<200 where model.status != .ready {
            if case .failed(let message) = model.status { Issue.record("editor failed: \(message)"); break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
    }

    private func step(_ undo: UndoManager, _ action: () -> Void) {
        undo.beginUndoGrouping()
        action()
        undo.endUndoGrouping()
    }

    @Test(.timeLimit(.minutes(1))) func restoringOnePauseKeepsTheOthersAndUndoes() async throws {
        let (model, undo) = try await editor()
        // The pass records its undo when it finishes, after this function has awaited.
        undo.beginUndoGrouping()
        model.tighten()
        try await waitUntilReady(model)
        undo.endUndoGrouping()
        let cuts = try #require(model.plan?.tightenCuts)
        try #require(cuts.count == 2)
        let first = cuts[0]
        let second = cuts[1]
        model.selectedTightenCut = first

        let tightenOnExport = model.settings.tightenOnExport
        model.settings.tightenOnExport = true
        defer { model.settings.tightenOnExport = tightenOnExport }
        #expect(!model.exportTightensPauses)

        step(undo) { model.restoreSelectedTightenCut() }

        let restored = try #require(model.plan)
        #expect(restored.tightenCuts == [second])
        #expect(restored.tightenOverrides.count == 1)
        let kept = try #require(restored.tightenOverrides.first)
        #expect(kept.startFrame == first.startFrame && kept.endFrame == first.endFrame)
        #expect(model.selectedTightenOverrideID == kept.id)
        let mid = (first.startFrame + first.endFrame) / 2
        #expect(restored.outputFrame(ofSource: mid) < restored.outputFrame(ofSource: first.endFrame))

        #expect(!model.exportTightensPauses)

        undo.undo()
        #expect(model.plan?.tightenCuts == [first, second])
        #expect(model.plan?.tightenOverrides.isEmpty == true)
        #expect(!model.exportTightensPauses)

        model.selectedTightenCut = first
        step(undo) { model.restoreSelectedTightenCut() }
        let keptID = try #require(model.selectedTightenOverrideID)
        step(undo) { model.removeTightenOverride(keptID) }
        #expect(model.plan?.tightenOverrides.isEmpty == true)
        #expect(model.plan?.tightenCuts == [second])

        undo.undo()
        #expect(model.plan?.tightenOverrides.count == 1)
        #expect(model.plan?.tightenCuts == [second])
        #expect(!model.exportTightensPauses)

        step(undo) { model.clearTighten() }
        #expect(model.plan?.tightenCuts.isEmpty == true)
        #expect(model.plan?.tightenOverrides.count == 1)
        #expect(!model.tightenActive)
        #expect(model.selectedTightenCut == nil)
    }

    @Test(.timeLimit(.minutes(1))) func restoreAndRemoveWaitUntilThePassFinishes() async throws {
        let (model, undo) = try await editor()
        undo.beginUndoGrouping()
        model.tighten()
        try await waitUntilReady(model)
        undo.endUndoGrouping()
        let cuts = try #require(model.plan?.tightenCuts)
        let first = cuts[0]

        model.status = .busy("Tightening pauses…")
        model.restoreTightenCut(first)
        #expect(model.plan?.tightenCuts == cuts)
        #expect(model.plan?.tightenOverrides.isEmpty == true)

        model.status = .ready
        step(undo) { model.restoreTightenCut(first) }
        let keptID = try #require(model.selectedTightenOverrideID)

        model.status = .busy("Tightening pauses…")
        model.removeTightenOverride(keptID)
        model.clearTightenOverrides()
        #expect(model.plan?.tightenOverrides.map(\.id) == [keptID])
        #expect(model.plan?.tightenCuts == Array(cuts.dropFirst()))
    }
}
