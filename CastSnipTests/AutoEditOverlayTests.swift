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

    @Test func onlyTheRunningPassHasARing() {
        func rings(_ run: AutoEditRun) -> [AutoEditRun.Ring?] {
            AutoEditRun.Stage.allCases.map { run.ring(around: $0) }
        }
        var run = AutoEditRun(phase: .working(.fillers, fraction: nil), fillersSkipped: false)
        #expect(rings(run) == [nil, .activity, nil, nil], "no portion reported yet")
        run.phase = .working(.fillers, fraction: 0.4)
        #expect(rings(run) == [nil, .portion(0.4), nil, nil], "the reported portion, unchanged")

        run.phase = .working(.find, fraction: nil)
        #expect(rings(run) == [nil, nil, .activity, nil], "the next pass starts without the last one's portion")
        run.findFailure = "No speech"
        #expect(rings(run) == [nil, nil, nil, nil], "a skipped Find has no ring")

        run.phase = .working(.tighten, fraction: nil)
        #expect(rings(run) == [nil, nil, nil, .activity])
        run.phase = .failed("Stopped")
        #expect(rings(run) == [nil, nil, nil, nil])
    }

    @Test func theReportedPortionNeverGoesDownWithinAPass() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("auto-edit-portion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loaded(dir)
        model.autoEditAll(fillerModelURL: nil)

        // No await until the last check: the running pass needs the main actor to change the card.
        model.noteAutoEditStage(.fillers)
        #expect(model.autoEditRun?.phase == .working(.fillers, fraction: nil))
        model.noteAutoEditFraction(.fillers, 0.6)
        #expect(model.autoEditRun?.phase == .working(.fillers, fraction: 0.6))
        model.noteAutoEditFraction(.fillers, 0.4)
        #expect(model.autoEditRun?.phase == .working(.fillers, fraction: 0.6), "a smaller value that arrives late is ignored")
        model.noteAutoEditFraction(.fillers, 0.7)
        #expect(model.autoEditRun?.phase == .working(.fillers, fraction: 0.7))

        model.noteAutoEditStage(.find)
        model.noteAutoEditFraction(.fillers, 0.9)
        #expect(model.autoEditRun?.phase == .working(.find, fraction: nil), "the next pass starts without a portion")
        model.noteAutoEditFraction(.find, 0.1)
        #expect(model.autoEditRun?.phase == .working(.find, fraction: 0.1), "the last pass's portion does not carry over")

        _ = try await finishedReport(model)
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
        let withFillers = AutoEditRun.Report.make(
            silenceCount: 0, fillersRemoved: 0, fillersFound: 3, pausesTightened: 0,
            findApplied: 0, findToReview: 1, fillersToReview: 3,
            rawSeconds: 10, editedSeconds: 10, elapsed: 0.5)
        #expect(withFillers.totalStat == "Applied 0 · 4 to review", "fillers left off wait for review too")
    }

    /// A restart or repeat as the detector leaves it: off, with a proposal behind it.
    private func detected(_ kind: ReviewEdit.Kind, _ start: Int64, confident: Bool, track: Int = 0) throws -> ReviewEdit {
        var e = ReviewEdit(kind: kind, scope: .both, startFrame: start, endFrame: start + 800, fadeFrames: 10, isEnabled: false)
        e.confident = confident
        let json = #"{"modelID":"restarts-v1","kind":"\#(kind.rawValue)","startFrame":\#(start),"endFrame":\#(start + 800),"enabled":false,"flags":["track\#(track)"]}"#
        e.proposal = try JSONDecoder().decode(ReviewEdit.Proposal.self, from: Data(json.utf8))
        return e
    }

    @Test func wandSwitchesOnClearRepeatsAndKeepsEarlierVerdicts() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("auto-edit-settle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loaded(dir)
        var plan = try #require(model.plan)

        var skipped = try detected(.repeatPhrase, 1000, confident: true)
        skipped.decision = .rejected                       // the editor skipped this one last time
        var adjusted = try detected(.falseStart, 20000, confident: true)
        adjusted.startFrame += 120                          // the editor moved its edge
        adjusted.isEnabled = true
        adjusted.decision = .adjusted
        let before = [skipped, adjusted]
        let removed = try detected(.repeatPhrase, 30000, confident: true)   // the editor deleted this one
        let clear = try detected(.repeatPhrase, 5000, confident: true)
        let unsure = try detected(.repeatPhrase, 9000, confident: false)
        let restart = try detected(.falseStart, 13000, confident: true)
        plan.edits = [try detected(.repeatPhrase, 1000, confident: true), clear, unsure, restart,
                      try detected(.falseStart, 20000, confident: true), try detected(.repeatPhrase, 30000, confident: true)]
        plan.deletedEdits = []
        MultitrackEditorModel.settleRestarts(&plan, keeping: before, deleted: [removed])

        func edit(_ start: Int64) -> ReviewEdit? { plan.edits.first { $0.startFrame == start } }
        #expect(edit(1000)?.isEnabled == false && edit(1000)?.decision == .rejected, "an earlier skip survives the rerun")
        #expect(edit(5000)?.isEnabled == true, "a clear repeat is applied")
        #expect(edit(9000)?.isEnabled == false, "a doubtful repeat waits for review")
        #expect(edit(13000)?.isEnabled == false, "a false start waits for review")
        #expect(edit(20120)?.isEnabled == true && edit(20120)?.decision == .adjusted, "a moved edge and its verdict survive")
        #expect(edit(20000) == nil)
        #expect(plan.edits.contains { $0.startFrame == 30000 } == false, "a deleted suggestion does not come back")
        #expect(plan.deletedEdits.contains { $0.startFrame == 30000 }, "and stays recorded as deleted")
    }

    @Test func aRetaggedSuggestionIsNotRecreated() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("auto-edit-retag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loaded(dir)
        var plan = try #require(model.plan)
        var retagged = try detected(.repeatPhrase, 1000, confident: true)
        retagged.kind = .noise                              // the editor changed its Type
        plan.edits = [try detected(.repeatPhrase, 1000, confident: true)]
        MultitrackEditorModel.settleRestarts(&plan, keeping: [retagged])
        #expect(plan.edits.count == 1)
        #expect(plan.edits.first?.kind == .noise, "the retag stays and the original suggestion is not applied")
        #expect(plan.edits.first?.isEnabled == false)

        // A rerun leaves the retagged edit in the plan next to the fresh suggestion: one edit, not two.
        plan.edits = [retagged, try detected(.repeatPhrase, 1000, confident: true)]
        plan.deletedEdits = [retagged]
        MultitrackEditorModel.settleRestarts(&plan, keeping: [retagged], deleted: [retagged])
        #expect(plan.edits.isEmpty, "the retagged edit was deleted, so neither copy stays")
        #expect(plan.deletedEdits.count == 1, "and its deletion is recorded once")

        plan.edits = [retagged, try detected(.repeatPhrase, 1000, confident: true)]
        plan.deletedEdits = []
        MultitrackEditorModel.settleRestarts(&plan, keeping: [retagged])
        #expect(plan.edits.map(\.id) == [retagged.id], "one edit, with one id")
    }

    @Test func theSameSpanOnTheOtherHostIsADifferentSuggestion() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("auto-edit-tracks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loaded(dir)
        var plan = try #require(model.plan)
        var skippedOnA = try detected(.repeatPhrase, 1000, confident: true, track: 0)
        skippedOnA.decision = .rejected
        plan.edits = [try detected(.repeatPhrase, 1000, confident: true, track: 0),
                      try detected(.repeatPhrase, 1000, confident: true, track: 1)]
        MultitrackEditorModel.settleRestarts(&plan, keeping: [skippedOnA])
        let onA = plan.edits.first { $0.proposal?.flags.contains("track0") == true }
        let onB = plan.edits.first { $0.proposal?.flags.contains("track1") == true }
        #expect(onA?.isEnabled == false && onA?.decision == .rejected, "host A's skip stays on host A")
        #expect(onB?.isEnabled == true, "host B's clear repeat is still applied")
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

    @Test func autoEditIgnoresTheSelection() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("auto-edit-selection-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FlaggedWordsStore(url: dir.appendingPathComponent("FlaggedWords.json"),
                                      defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let model = try await loaded(dir, flaggedWordsStore: store)
        store.terms = [FlaggedTerm(term: "Zorblax")]
        let t = Transcript(engine: "test", locale: "en-US",
                           tracks: [[TranscriptWord(text: " Zorblax", start: 10, end: 10.3)], []])
        // Flagged Words runs by itself once. Use that up so only Auto Edit can add the flag.
        model.useTranscriptForTesting(t)
        try #require(model.plan?.edits.contains { $0.kind == .flaggedWord } == true)
        model.clearFlaggedWords()
        let before = try #require(model.plan)
        try #require(before.edits.isEmpty)
        let expected = before.applyingFlaggedWords(transcript: t, terms: store.terms).edits
        try #require(expected.count == 1)
        model.rangeSelection = .init(track: nil, start: 0, end: 1)
        let scope = try #require(model.passScope)
        try #require(!scope.contains(expected[0]))

        model.autoEditAll(fillerModelURL: nil)
        let report = try await finishedReport(model)
        #expect(report.silenceCount > 0)
        #expect(report.pausesTightened > 0)
        let flags = model.plan?.edits.filter { $0.kind == .flaggedWord } ?? []
        #expect(flags.map { $0.startFrame } == expected.map { $0.startFrame })
        #expect(report.findToReview == 1)
    }

    @Test func startingAutoEditClosesTheShortcutsCard() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("auto-edit-shortcuts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loaded(dir)
        model.showsShortcuts = true
        model.autoEditAll(fillerModelURL: nil)
        #expect(model.autoEditRun != nil)
        #expect(!model.showsShortcuts, "one overlay at a time: the results card replaces the shortcuts card")
        _ = try await finishedReport(model)
        model.dismissAutoEditOverlay()
        #expect(!model.showsShortcuts, "the shortcuts card does not come back under the results card")
    }

    /// A short edit as a detector leaves it, with a proposal and no verdict.
    private func suggestion(_ kind: ReviewEdit.Kind, _ start: Int64, _ end: Int64) throws -> ReviewEdit {
        var e = ReviewEdit(kind: kind, scope: .track(0), startFrame: start, endFrame: end, fadeFrames: 10, isEnabled: false)
        let json = #"{"kind":"\#(kind.rawValue)","startFrame":\#(start),"endFrame":\#(end),"enabled":false,"flags":[]}"#
        e.proposal = try JSONDecoder().decode(ReviewEdit.Proposal.self, from: Data(json.utf8))
        return e
    }

    @Test func coveredEditsAreNotLeftToReviewInTheFooter() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("covered-footer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loaded(dir)
        var plan = try #require(model.plan)
        let restart = ReviewEdit(kind: .restart, scope: .muteBoth, startFrame: 80_000, endFrame: 96_000, fadeFrames: 80, isEnabled: true)
        let flagged = try suggestion(.flaggedWord, 84_000, 86_000)
        plan.edits = [restart, flagged]
        model.editsChanged(plan, actionName: "test")
        #expect(model.summary.contains("1 flagged word (0 to review)"), "the applied restart removes it")
        model.toggle(restart.id)
        #expect(model.summary.contains("1 flagged word (1 to review)"), "back to normal review")
    }

    @Test func autoEditDoesNotCountCoveredEditsAsLeftToReview() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("covered-card-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loaded(dir)
        var plan = try #require(model.plan)
        let restart = ReviewEdit(kind: .restart, scope: .muteBoth, startFrame: 80_000, endFrame: 96_000, fadeFrames: 80, isEnabled: true)
        let filler = try suggestion(.filler, 84_000, 86_000)
        plan.edits = [restart, filler]
        model.editsChanged(plan, actionName: "test")

        model.autoEditAll(fillerModelURL: nil)
        let report = try await finishedReport(model)
        let after = try #require(model.plan?.edits.first { $0.id == filler.id })
        try #require(!after.isEnabled && after.decision == nil, "the filler is still off and unjudged")
        #expect(report.totalStat.hasSuffix("· 0 to review"), "the restart covers it, so nothing waits")
    }

    private func loaded(_ dir: URL, flaggedWordsStore: FlaggedWordsStore? = nil) async throws -> MultitrackEditorModel {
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
        model.flaggedWordsStore = flaggedWordsStore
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
