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
        #expect(stages.map(\.title) == ["Remove Silence", "Remove Fillers", "Find", "Tighten"])
        #expect(stages.map(\.symbolName) == ["speaker.slash", "waveform.badge.minus", "magnifyingglass", "arrow.right.and.line.vertical.and.arrow.left"])
    }

    @Test func finishedCardUsesTheFooterWords() {
        let report = AutoEditRun.Report.make(
            silenceCount: 4, fillersRemoved: 2, fillersFound: 5, pausesTightened: 3,
            rawSeconds: 62, editedSeconds: 48.5, elapsed: 1.24)
        #expect(report.silenceStat == "4 silences")
        #expect(report.fillerStat == "2/5 fillers removed")
        #expect(report.tightenStat == "3 pauses tightened")
        #expect(report.elapsedStat == "Auto Edit took 1.2 s")
        #expect(report.findStat == "0 applied, 0 to review")
        #expect(report.totalStat == "Applied 9 · 0 to review")
        #expect(report.durationStat == "Raw \(MultitrackEditorModel.clock(62)) → edited \(MultitrackEditorModel.clock(48.5))")
    }

    @Test func findPassesCountInTheTotal() {
        let report = AutoEditRun.Report.make(
            silenceCount: 4, fillersRemoved: 2, fillersFound: 5, pausesTightened: 3,
            findApplied: 1, findToReview: 9,
            rawSeconds: 62, editedSeconds: 48.5, elapsed: 1.24)
        #expect(report.findStat == "1 applied, 9 to review")
        #expect(report.totalStat == "Applied 10 · 9 to review")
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
        #expect(report.findApplied == 0 && report.findToReview == 0, "an empty transcript finds nothing")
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
        // Find reads this instead of transcribing the tones.
        model.useTranscriptForTesting(Transcript(engine: "test", locale: "en-US", tracks: [[], []]))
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

/// #164: an Undo that arrives while a pass runs stands, and the pass result is dropped.
@MainActor
struct UndoDuringPassTests {
    @Test func undoDuringAPassStandsAndKeepsRedo() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("undo-pass-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rate = 8000.0
        let tone = (0..<Int(rate * 8)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone, rate: rate, to: b)
        let model = MultitrackEditorModel()
        model.reviewsFolder = dir.appendingPathComponent("Reviews", isDirectory: true)
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        model.matchesTopicsAutomatically = false
        model.importTracks([a, b], restore: false)
        for _ in 0..<400 where model.status != .ready { try await Task.sleep(nanoseconds: 50_000_000) }
        try #require(model.status == .ready)

        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        var edited = try #require(model.plan)
        edited.silenceMutes = [Mute(track: 0, startFrame: 1000, endFrame: 4000, fadeFrames: 0, kind: "silence")]
        undo.beginUndoGrouping()
        model.editsChanged(edited, actionName: "Test Edit")
        undo.endUndoGrouping()

        // A slow pass that would hand back the plan it started from, mute included.
        model.run("Slow pass…", actionName: "Slow Pass") { _, plan in
            try await Task.sleep(nanoseconds: 300_000_000)
            return plan
        }
        #expect(model.isBusy)
        undo.undo()
        #expect(model.plan?.silenceMutes.isEmpty == true)

        for _ in 0..<200 where model.isBusy { try await Task.sleep(nanoseconds: 50_000_000) }
        #expect(model.status == .ready)
        #expect(model.plan?.silenceMutes.isEmpty == true, "the finished pass does not put the undone mute back")
        #expect(undo.canRedo, "Redo still brings the mute back")
        #expect(model.lastAction == "Slow Pass canceled by Undo")
    }

    @Test func aFailingPassAfterAnUndoIsStillCanceled() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("undo-fail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rate = 8000.0
        let tone = (0..<Int(rate * 8)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone, rate: rate, to: b)
        let model = MultitrackEditorModel()
        model.reviewsFolder = dir.appendingPathComponent("Reviews", isDirectory: true)
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        model.matchesTopicsAutomatically = false
        model.importTracks([a, b], restore: false)
        for _ in 0..<400 where model.status != .ready { try await Task.sleep(nanoseconds: 50_000_000) }
        try #require(model.status == .ready)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        var edited = try #require(model.plan)
        edited.silenceMutes = [Mute(track: 0, startFrame: 1000, endFrame: 4000, fadeFrames: 0, kind: "silence")]
        undo.beginUndoGrouping()
        model.editsChanged(edited, actionName: "Test Edit")
        undo.endUndoGrouping()

        struct Boom: Error {}
        model.run("Failing pass…", actionName: "Failing Pass") { _, _ in
            try await Task.sleep(nanoseconds: 300_000_000)
            throw Boom()
        }
        undo.undo()
        for _ in 0..<200 where model.isBusy { try await Task.sleep(nanoseconds: 50_000_000) }
        #expect(model.status == .ready, "the undo wins over the failure")
        #expect(model.lastAction == "Failing Pass canceled by Undo")
    }
}
