//
//  AutoEditOverlayTests.swift
//  CastSnipTests
//
//  Auto Edit puts its progress on a card. The finished card uses the same counts and
//  the same words as the footer summary. No filler model, so Remove Fillers is skipped.
//  Nothing is saved and no audio plays.
//

import Foundation
import Testing
import AutoEditKit
@testable import CastSnip

@MainActor
struct AutoEditOverlayTests {
    @Test func stageOrderMatchesCleanUp() {
        let stages = AutoEditRun.Stage.allCases
        #expect(stages.map(\.title) == ["Remove Silence", "Remove Fillers", "Tighten"])
        #expect(stages.map(\.symbolName) == ["speaker.slash", "waveform.badge.minus", "arrow.right.and.line.vertical.and.arrow.left"])
    }

    @Test func finishedCardUsesTheFooterWords() {
        let report = AutoEditRun.Report.make(
            silenceCount: 4, fillersRemoved: 2, fillersFound: 5, pausesTightened: 3,
            rawSeconds: 62, editedSeconds: 48.5, elapsed: 1.24)
        #expect(report.silenceStat == "4 silences")
        #expect(report.fillerStat == "2/5 fillers removed")
        #expect(report.tightenStat == "3 pauses tightened")
        #expect(report.elapsedStat == "Auto Edit took 1.2 s")
        #expect(report.durationStat == "Raw \(MultitrackEditorModel.clock(62)) → edited \(MultitrackEditorModel.clock(48.5))")
    }

    @Test func autoEditKeepsTheCardUntilDismissed() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("auto-edit-overlay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loaded(dir)

        model.autoEditAll(fillerModelURL: nil)
        let running = try #require(model.autoEditRun)
        #expect(running.fillersSkipped)
        if case .working(let stage, _) = running.phase {
            #expect(stage == .silence)
        } else {
            Issue.record("Auto Edit should open on Remove Silence")
        }
        model.dismissAutoEditOverlay()
        #expect(model.autoEditRun != nil, "the card stays up while the passes run")

        let report = try await finishedReport(model)
        let plan = try #require(model.plan)
        #expect(report.silenceCount == plan.silenceMutes.count)
        #expect(report.silenceCount > 0)
        #expect(report.pausesTightened == plan.tightenCuts.count)
        #expect(report.pausesTightened > 0)
        #expect(report.fillersFound == 0)
        #expect(model.summary.contains(report.silenceStat))
        #expect(model.summary.contains(report.tightenStat))
        #expect(model.summary.contains(report.durationStat))
        #expect(model.summary.contains(report.elapsedStat))
        if case .finished = model.autoEditRun?.phase {
            #expect(model.autoEditRun?.fillersSkipped == true, "the card says fillers were skipped")
        } else {
            Issue.record("the card shows the results with the missing-model note")
        }
        if case .failed = model.status { Issue.record("a missing filler model is not a failure") }

        model.dismissAutoEditOverlay()
        #expect(model.autoEditRun == nil)
    }

    private func loaded(_ dir: URL) async throws -> MultitrackEditorModel {
        let rate = 8000.0
        var tone = (0..<Int(rate * 16)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        for i in Int(4 * rate)..<Int(8 * rate) { tone[i] = 0 }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        let model = MultitrackEditorModel()
        model.reviewsFolder = dir.appendingPathComponent("Reviews", isDirectory: true)
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        model.matchesTopicsAutomatically = false
        model.importTracks([a, b], restore: false)
        for _ in 0..<400 where model.status != .ready {
            if case .failed(let message) = model.status { Issue.record("import failed: \(message)"); break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
        return model
    }

    private func finishedReport(_ model: MultitrackEditorModel) async throws -> AutoEditRun.Report {
        for _ in 0..<400 {
            if case .finished(let report) = model.autoEditRun?.phase { return report }
            if case .failed(let message) = model.autoEditRun?.phase {
                Issue.record("Auto Edit failed: \(message)")
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return try #require(nil as AutoEditRun.Report?)
    }
}

/// #164: Undo and Redo wait while a pass runs, and the step is still there afterwards.
@MainActor
struct PassLockUndoManagerTests {
    private final class Counter { var value = 0 }

    @Test func refusedUndoStaysAvailableAfterThePass() {
        let undo = PassLockUndoManager()
        undo.groupsByEvent = false
        let counter = Counter()
        counter.value = 1
        undo.beginUndoGrouping()
        undo.registerUndo(withTarget: counter) { [unowned undo] c in
            c.value = 0
            undo.registerUndo(withTarget: c) { $0.value = 1 }   // what Undo leaves for Redo
        }
        undo.endUndoGrouping()

        var running = true
        undo.isLocked = { running }
        #expect(!undo.canUndo, "the menu item is off while a pass runs")
        undo.undo()
        #expect(counter.value == 1, "an undo during the pass changes nothing")

        running = false
        #expect(undo.canUndo, "the refused step is still on the stack")
        undo.undo()
        #expect(counter.value == 0)
        #expect(undo.canRedo)

        running = true
        #expect(!undo.canRedo)
        undo.redo()
        #expect(counter.value == 0, "redo waits too")
        running = false
        #expect(undo.canRedo)
    }
}
