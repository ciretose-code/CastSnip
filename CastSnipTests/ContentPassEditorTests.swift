//
//  ContentPassEditorTests.swift
//  CastSnipTests
//
//  The Content pass in the multitrack editor: settings and the edit-cue list (empty by
//  default, saved to its own file), a run on a made-up transcript (everything off, mute
//  both tracks), switching to a time cut, nesting of short edits, the review label, and
//  Clear, and saving and reopening reviews after clearing the last edits. Made-up words
//  only; no audio plays. The synthetic tracks can be exported without using an audio device.
//

import Foundation
import os
import Testing
@_spi(Testing) import AutoEditKit
import AutoEditChapters
@testable import CastSnip

@MainActor
struct ContentPassEditorTests {
    private let tightenLine = "Pauses will be tightened on export (Settings → Auto Edit)"

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-content-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func freshDefaults() -> UserDefaults {
        let name = "ContentPassEditorTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    private func words(_ spec: [(String, Double, Double)]) -> [TranscriptWord] {
        spec.map { TranscriptWord(text: $0.0, start: $0.1, end: $0.2) }
    }

    /// An abandoned start, a stumble, the restart; later an edit cue on track B.
    private func transcript() -> Transcript {
        let a = words([
            (" We", 1.0, 1.2), (" were", 1.2, 1.4), (" going", 1.4, 1.6), (" to", 1.6, 1.7), (" talk", 1.7, 2.0),
            (" about", 2.0, 2.3), (" the", 2.3, 2.4), (" release,", 2.4, 2.9), (" um,", 3.6, 3.9),
            (" We", 4.6, 4.8), (" were", 4.8, 5.0), (" going", 5.0, 5.2), (" to", 5.2, 5.3), (" talk", 5.3, 5.6),
            (" about", 5.6, 5.9), (" the", 5.9, 6.0), (" new", 6.0, 6.2), (" release", 6.2, 6.6), (" today.", 6.6, 7.0),
        ])
        let b = words([(" Okay.", 9.0, 9.4), (" So", 11.0, 11.2), (" the", 11.2, 11.4), (" thing", 11.4, 11.8),
                       (" let", 12.3, 12.5), (" me", 12.5, 12.6), (" start", 12.6, 12.9), (" over.", 12.9, 13.3), (" The", 14.0, 14.2)])
        return Transcript(engine: "test", locale: "en-US", tracks: [a, b])
    }

    /// The optional `quiet` range leaves a shared pause on both tracks for Silence and Tighten.
    private func loadedModel(_ dir: URL, cues: [String] = [], quiet: Range<Double>? = nil,
                             settings: AutoEditSettingsStore? = nil) async throws -> MultitrackEditorModel {
        let rate = 8000.0
        var tone = (0..<Int(rate * 16)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        if let quiet {
            for i in Int(quiet.lowerBound * rate)..<Int(quiet.upperBound * rate) { tone[i] = 0 }
        }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        let store = ContentPassStore(url: dir.appendingPathComponent("EditCues.json"), defaults: freshDefaults())
        store.cuePhrases = cues
        let model = MultitrackEditorModel()
        model.reviewsFolder = dir.appendingPathComponent("Reviews", isDirectory: true)
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        model.matchesTopicsAutomatically = false
        model.fetchesArticleTitlesOnAttach = false
        model.flaggedWordsStore = FlaggedWordsStore(url: dir.appendingPathComponent("FlaggedWords.json"), defaults: freshDefaults())
        model.contentPassStore = store
        if let settings { model.settings = settings }
        model.importTracks([a, b], restore: false)
        try await waitReady(model)
        model.useTranscriptForTesting(transcript())
        return model
    }

    private func waitReady(_ model: MultitrackEditorModel) async throws {
        for _ in 0..<400 where model.status != .ready {
            if case .failed(let m) = model.status { Issue.record("failed: \(m)"); break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
    }

    private func content(_ model: MultitrackEditorModel) -> [ReviewEdit] {
        model.plan?.edits.filter(\.isDetectedContent) ?? []
    }

    /// Record playback requests in place of starting the audio engine, and let the model play.
    private func recordPlayback(_ model: MultitrackEditorModel) throws -> OSAllocatedUnfairLock<[EditPlayer.PlaybackRequest]> {
        let requests = OSAllocatedUnfairLock(initialState: [EditPlayer.PlaybackRequest]())
        try #require(model.player).setPlaybackRequestObserver { request in requests.withLock { $0.append(request) } }
        model.playsAudio = true
        return requests
    }

    /// Add an unchecked edit to the plan.
    private func addUnchecked(_ kind: ReviewEdit.Kind, _ scope: ReviewEdit.Scope, _ start: Double, _ end: Double,
                              to model: MultitrackEditorModel) throws -> ReviewEdit {
        let edit = ReviewEdit(kind: kind, scope: scope, startFrame: model.frame(start), endFrame: model.frame(end),
                              fadeFrames: 0, isEnabled: false)
        return try addUnchecked(edit, to: model)
    }

    private func addUnchecked(_ edit: ReviewEdit, to model: MultitrackEditorModel) throws -> ReviewEdit {
        var p = try #require(model.plan)
        p.edits.append(edit)
        p.edits.sort { $0.startFrame < $1.startFrame }
        model.editsChanged(p, actionName: "Add Unchecked Edit")
        let unchecked = try #require(model.plan?.edits.first { $0.id == edit.id })
        try #require(!unchecked.isEnabled && unchecked.decision == nil && unchecked.scope == edit.scope)
        return unchecked
    }

    /// Check the playback window and confirm the unchecked edit stays audible in the committed plan.
    private func expectPlaysUncheckedInPlan(_ request: EditPlayer.PlaybackRequest, _ edit: ReviewEdit,
                                            context: Int64, committed: EditPlan) throws {
        #expect(!request.original, "replaying plays the edited timeline")
        let plan = try #require(request.plan)
        #expect(plan.segments == committed.segments, "the player has the committed timeline")
        #expect(plan.edits.first { $0.id == edit.id }?.isEnabled == false, "the unchecked edit stays unchecked")
        #expect(plan.mutes.allSatisfy { $0.endFrame <= edit.startFrame || $0.startFrame >= edit.endFrame },
                "the unchecked edit stays audible")
        let sourceStart = edit.startFrame - context
        let sourceEnd = edit.endFrame + context
        #expect(request.startFrame == committed.outputFrame(ofSource: sourceStart),
                "playback starts the audition length before the edit")
        #expect(request.endFrame == committed.outputFrame(ofSource: sourceEnd),
                "playback stops the audition length after the edit")
        #expect(request.startFrame != sourceStart, "the start includes the preceding gap")
        #expect(request.endFrame != sourceEnd, "the end includes the preceding gap")
    }

    /// Give two detected edits a gap warning regardless of the Tighten result.
    private func warnedEdits(_ model: MultitrackEditorModel) throws -> (ReviewEdit, ReviewEdit) {
        var p = try #require(model.plan)
        let indices = p.edits.indices.filter { p.edits[$0].isDetectedContent }.prefix(2)
        try #require(indices.count == 2)
        let warning = JoinCheck.Warning.gapStays
        for i in indices where !p.edits[i].joinWarnings.contains(warning) {
            p.edits[i].proposal?.flags.append("join:" + warning.rawValue)
            p.edits[i].note += ", " + warning.text
        }
        model.editsChanged(p, actionName: "Seed Join Warnings")
        let warned = content(model).filter { $0.joinWarnings.contains(warning) }
        try #require(warned.count >= 2)
        return (warned[0], warned[1])
    }

    @Test func storeDefaultsAndSavesTheCueList() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("EditCues.json")
        let defaults = freshDefaults()
        let store = ContentPassStore(url: url, defaults: defaults)
        #expect(store.cuePhrases.isEmpty, "the edit-cue list starts empty")
        #expect(store.longRestarts && store.editCues && store.sections && !store.crosstalk)
        #expect(store.unusedExamples.count == EditCueList.examples.count)
        store.add("let me start over")
        store.crosstalk = true
        #expect(ContentPassStore(url: url, defaults: defaults).cuePhrases == ["let me start over"])
        #expect(ContentPassStore(url: url, defaults: defaults).crosstalk)
        #expect(!store.unusedExamples.contains("let me start over"))
        store.remove(at: 0)
        #expect(ContentPassStore(url: url, defaults: defaults).cuePhrases.isEmpty)
        #expect(EditCueList.defaultURL.lastPathComponent == "EditCues.json")
    }

    @Test func runListsEverythingOffAsMuteBoth() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.detectContent()
        try await waitReady(model)
        let found = content(model)
        #expect(!found.isEmpty)
        #expect(found.allSatisfy { !$0.isEnabled && $0.decision == nil && $0.scope == .muteBoth })
        #expect(found.contains { $0.kind == .restart })
        // a restart proposal ending at the cue may move its start earlier; with restarts off the
        // cue starts after the last long pause (and running again keeps the restarts listed)
        let restarts = found.filter { $0.kind == .restart }.count
        model.contentPass.longRestarts = false
        model.detectContent()
        try await waitReady(model)
        #expect(content(model).filter { $0.kind == .restart }.count == restarts)
        let cue = try #require(content(model).first { $0.kind == .editCue })
        #expect(model.seconds(cue.startFrame) == 11.0)
        #expect(cue.note.hasPrefix("edit cue · "))
        // notes never carry transcript words
        #expect(found.allSatisfy { !$0.note.contains("release") && !$0.note.contains("start over") })
        #expect(model.kindFilter.isSuperset(of: MultitrackEditorModel.contentKinds))
        #expect(model.contentCount == found.count)
        #expect(model.plan?.mutes.isEmpty ?? false, "nothing is applied by the pass")

        // time cut and back
        model.setContentCut(cue.id, cut: true)
        #expect(model.plan?.edits.first { $0.id == cue.id }?.scope == .both)
        model.setContentCut(cue.id, cut: false)
        #expect(model.plan?.edits.first { $0.id == cue.id }?.scope == .muteBoth)

        // accept: mutes both tracks, saved as a positive label of its kind
        model.judge(cue.id, isFiller: true)
        #expect(model.plan?.mutes.filter { $0.kind == "editCue" }.map { $0.track }.sorted() == [0, 1])
        let log = ReviewLog(plan: try #require(model.plan), app: "test", exported: false)
        let rec = try #require(log.records.first { $0.id == cue.id })
        #expect(rec.kind == "editCue" && rec.label == "positive" && rec.muteBoth == true && rec.track == nil)

        // the start edge snaps back to the previous sentence start
        #expect(model.previousSentenceStart(cue).map { abs($0 - 8.9) < 1e-6 } == true)

        // running again keeps the decision; Clear removes the suggestions
        model.detectContent()
        try await waitReady(model)
        #expect(content(model).first { $0.id == cue.id }?.decision == .accepted)
        model.clearContent()
        #expect(content(model).isEmpty)
    }

    @Test func clearingTheLastContentEditsEmptiesTheSavedReview() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.savesReviews = true
        defer { model.savesReviews = false }   // pending autosaves must not recreate the folder

        // Content is the only pass. Accept one suggestion and save.
        model.detectContent()
        try await waitReady(model)
        let cue = try #require(content(model).first { $0.kind == .editCue })
        model.judge(cue.id, isFiller: true)
        model.saveReviewNow()
        let url = try #require(model.reviewLogURL)
        #expect(url.deletingLastPathComponent().standardizedFileURL == model.reviewsFolder.standardizedFileURL)
        #expect(try ReviewLog.read(url).records.contains { $0.id == cue.id && $0.label == "positive" })

        // Clearing the last edits still needs to update the review file.
        model.clearContent()
        let plan = try #require(model.plan)
        #expect(plan.edits.isEmpty && plan.deletedEdits.isEmpty && plan.silenceMutes.isEmpty && plan.chapters.isEmpty)
        model.saveReviewNow()

        let saved = try ReviewLog.read(url)
        #expect(saved.records.isEmpty)
        #expect(saved.userWork == 0)
    }

    @Test(arguments: [true, false])
    func clearingContentPreservesSavedTimelineChanges(insertsRoom: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.savesReviews = true
        defer { model.savesReviews = false }

        model.detectContent()
        try await waitReady(model)
        let cue = try #require(content(model).first { $0.kind == .editCue })
        model.judge(cue.id, isFiller: true)
        if insertsRoom {
            model.playhead = 10
            model.insertGap()
        } else {
            model.rangeSelection = .init(track: 0, start: 1, end: 2)
            model.moveSelection(toOutput: model.frame(10))
        }
        let beforeClear = try #require(model.plan)
        try #require(beforeClear.gaps.count == (insertsRoom ? 1 : 0))
        try #require(beforeClear.moves.count == (insertsRoom ? 0 : 1))
        model.saveReviewNow()
        let url = try #require(model.reviewLogURL)
        #expect(try ReviewLog.read(url).records.contains { $0.id == cue.id && $0.label == "positive" })

        model.clearContent()
        model.saveReviewNow()
        let saved = try ReviewLog.read(url)
        #expect(saved.records.isEmpty)
        #expect(saved.gaps == beforeClear.gaps)
        #expect(saved.moves == beforeClear.moves)

        let reopened = MultitrackEditorModel()
        reopened.reviewsFolder = model.reviewsFolder
        reopened.savesReviews = false
        reopened.transcribesInBackground = false
        reopened.playsAudio = false
        reopened.importTracks(model.trackURLs, restore: true)
        try await waitReady(reopened)

        let restored = try #require(reopened.plan)
        #expect(reopened.reviewLogURL == url)
        #expect(restored.gaps == beforeClear.gaps)
        #expect(restored.moves == beforeClear.moves)
        #expect(restored.edits.isEmpty && restored.deletedEdits.isEmpty)
    }

    @Test(arguments: [false, true])
    func continuingRestoresAReviewWhoseOnlyWorkIsSilenceOrTighten(silence: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Tighten shortens this shared pause, and Silence mutes it.
        let model = try await loadedModel(dir, quiet: 6.0..<9.0)
        if silence { model.removeSilence() } else { model.tighten() }
        try await waitReady(model)
        let applied = try #require(model.plan)
        try #require(silence ? !applied.silenceMutes.isEmpty : !applied.tightenCuts.isEmpty)
        try #require(applied.edits.isEmpty && applied.deletedEdits.isEmpty && applied.chapters.isEmpty
                     && applied.moves.isEmpty && applied.gaps.isEmpty)

        // Clear Content can leave a review with zero records and one pass applied.
        try FileManager.default.createDirectory(at: model.reviewsFolder, withIntermediateDirectories: true)
        let url = model.reviewsFolder.appendingPathComponent(ReviewLog.fileName(for: applied.sources))
        var log = ReviewLog(plan: applied, app: "CastSnip", exported: false)
        log.tightenCuts = nil   // older reviews recorded only whether the pass ran
        try #require(log.records.isEmpty && log.userWork == 0)
        try #require(log.silenceApplied == silence && log.tightenApplied == !silence)
        try log.write(to: url)

        let reopened = MultitrackEditorModel()
        reopened.reviewsFolder = model.reviewsFolder
        reopened.savesReviews = false
        reopened.transcribesInBackground = false
        reopened.playsAudio = false
        reopened.importTracks(model.trackURLs, restore: true)
        try await waitReady(reopened)

        let restored = try #require(reopened.plan)
        #expect(reopened.reviewLogURL == url)
        #expect(reopened.tightenActive == !silence)
        #expect(restored.silenceMutes == applied.silenceMutes)
        #expect(restored.tightenCuts == applied.tightenCuts)
        #expect(restored.outputFrames == applied.outputFrames)
    }

    @Test(arguments: [true, false])
    func aMoveOrGapAfterContinuingAClearedReviewIsSaved(insertsRoom: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.savesReviews = true
        defer { model.savesReviews = false }

        // Save a Content-only review, then save again after clearing Content.
        model.detectContent()
        try await waitReady(model)
        let cue = try #require(content(model).first { $0.kind == .editCue })
        model.judge(cue.id, isFiller: true)
        model.saveReviewNow()
        let url = try #require(model.reviewLogURL)
        model.clearContent()
        model.viewDuration = 6
        model.viewStart = 2
        model.playhead = 4
        model.saveReviewNow()
        let cleared = try ReviewLog.read(url)
        try #require(cleared.userWork == 0 && cleared.records.isEmpty)
        try #require(cleared.silenceApplied == false && cleared.tightenApplied == false)
        try #require(cleared.view == .init(start: 2, duration: 6, playhead: 4, selectedEdit: nil))
        // Done with this model: a debounced autosave from it landing later would overwrite the
        // review log (same sources, same file) with the cleared state, under the models below.
        model.savesReviews = false

        let reopened = MultitrackEditorModel()
        reopened.reviewsFolder = model.reviewsFolder
        reopened.savesReviews = true
        defer { reopened.savesReviews = false }   // pending autosaves must not recreate the folder
        reopened.transcribesInBackground = false
        reopened.playsAudio = false
        reopened.importTracks(model.trackURLs, restore: true)
        try await waitReady(reopened)
        #expect(reopened.reviewLogURL == url)
        #expect(!reopened.tightenActive)
        #expect(reopened.viewStart == 2)
        #expect(reopened.viewDuration == 6)
        #expect(reopened.playhead == 4)

        if insertsRoom {
            reopened.playhead = 10
            reopened.insertGap()
        } else {
            reopened.rangeSelection = .init(track: 0, start: 1, end: 2)
            reopened.moveSelection(toOutput: reopened.frame(10))
        }
        let edited = try #require(reopened.plan)
        try #require(edited.gaps.count == (insertsRoom ? 1 : 0))
        try #require(edited.moves.count == (insertsRoom ? 0 : 1))
        reopened.saveReviewNow()

        #expect(reopened.reviewLogURL == url)
        let saved = try ReviewLog.read(url)
        #expect(saved.gaps == edited.gaps)
        #expect(saved.moves == edited.moves)

        // The next Continue restores the saved timeline change.
        let again = MultitrackEditorModel()
        again.reviewsFolder = model.reviewsFolder
        again.savesReviews = false
        again.transcribesInBackground = false
        again.playsAudio = false
        again.importTracks(model.trackURLs, restore: true)
        try await waitReady(again)
        #expect(again.plan?.gaps == edited.gaps)
        #expect(again.plan?.moves == edited.moves)
    }

    @Test func shortEditsNestUnderAContentEdit() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.detectContent()
        try await waitReady(model)
        let cue = try #require(content(model).first { $0.kind == .editCue })
        var p = try #require(model.plan)
        let inside = ReviewEdit(kind: .repeatPhrase, scope: .both, startFrame: cue.startFrame + 800, endFrame: cue.startFrame + 2400,
                                fadeFrames: 10, isEnabled: false, note: "word said twice")
        p.edits.append(inside)
        p.edits.sort { $0.startFrame < $1.startFrame }
        model.editsChanged(p, actionName: "test")
        #expect(model.plan?.edits.first { $0.id == inside.id }?.note == "word said twice, inside a suggested content edit")
        #expect(model.plan?.contentChildren(of: cue).map { $0.id } == [inside.id])
        #expect(model.plan?.edits.first { $0.id == cue.id }?.note.contains("covers 1 shorter edit") == true)
    }

    @Test func aShortEditInsideAnAppliedContentEditIsCoveredAndPPlaysTheOriginal() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        let model = try await loadedModel(dir, cues: ["let me start over"], settings: settings)
        model.detectContent()
        try await waitReady(model)
        let cue = try #require(content(model).first { $0.kind == .editCue })
        var p = try #require(model.plan)
        var inside = ReviewEdit(kind: .repeatPhrase, scope: .both, startFrame: cue.startFrame + 800, endFrame: cue.startFrame + 2400,
                                fadeFrames: 10, isEnabled: false, note: "word said twice")
        let json = #"{"kind":"\#(inside.kind.rawValue)","startFrame":\#(inside.startFrame),"endFrame":\#(inside.endFrame),"enabled":false,"flags":[]}"#
        inside.proposal = try JSONDecoder().decode(ReviewEdit.Proposal.self, from: Data(json.utf8))
        p.edits.append(inside)
        p.edits.sort { $0.startFrame < $1.startFrame }
        model.editsChanged(p, actionName: "test")
        #expect(model.coveredNote(inside) == nil, "a suggestion left off covers nothing")

        model.toggle(cue.id)
        let at = MultitrackEditorModel.clock(model.displayTime(model.seconds(cue.startFrame)), tenths: true)
        try #require(model.coveredNote(inside) == "covered by the edit cue at \(at)")

        let requests = try recordPlayback(model)
        defer { model.stop() }
        model.select(inside.id, audition: false)
        model.auditionSelected(original: false)
        #expect(model.acrossCutTask == nil && !model.previewingPlan, "a covered edit builds no preview")
        let played = try #require(requests.withLock { $0.last })
        #expect(played.original, "P on a covered edit plays the original audio")
        #expect(played.startFrame < inside.startFrame && (played.endFrame ?? 0) > inside.endFrame, "with context either side")
        model.auditionSelected(original: true)
        let original = try #require(requests.withLock { $0.last })
        #expect(original.original && original.startFrame == played.startFrame && original.endFrame == played.endFrame,
                "P plays what O plays")

        model.replay(inside.id)
        #expect(requests.withLock { $0.last }?.original == false, "replaying still plays the plan")

        let log = ReviewLog(plan: try #require(model.plan), app: "test", exported: true)
        #expect(log.records.first { $0.id == inside.id }?.label == "unreviewed")

        model.setBounds(cue.id, end: model.seconds(inside.endFrame) - 0.05, commit: true)
        try #require(model.coveredNote(inside) == nil)
        try #require(model.plan?.edits.first { $0.id == inside.id }?.isEnabled == false)
        let previousCount = requests.withLock { $0.count }
        model.select(inside.id, audition: false)
        model.auditionSelected(original: false)
        let pending = try #require(model.acrossCutTask)
        await pending.value
        let playedAfterResize = requests.withLock { $0 }
        try #require(playedAfterResize.count == previousCount + 1)
        let uncovered = try #require(playedAfterResize.last)
        #expect(!uncovered.original)
        #expect(uncovered.plan?.edits.first { $0.id == inside.id }?.isEnabled == true,
                "P previews the edit when coverage ends")
    }

    @Test func rerunDoesNotAddARestartBesideOneGivenAnotherType() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.detectContent()
        try await waitReady(model)
        let restart = try #require(content(model).first { $0.kind == .restart })
        model.setKind(restart.id, .cough)
        model.detectContent()
        try await waitReady(model)
        let edits = model.plan?.edits ?? []
        #expect(edits.first { $0.id == restart.id }?.kind == .cough)
        #expect(!edits.contains { $0.kind == .restart && $0.proposal?.startFrame == restart.proposal?.startFrame
                                  && $0.proposal?.endFrame == restart.proposal?.endFrame },
                "no new Long restart over the same span")
    }

    @Test(arguments: [false, true])
    func changingAnEditsBoundsClearsOnlyItsJoinWarnings(drags: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.detectContent()
        try await waitReady(model)
        let (edit, other) = try warnedEdits(model)

        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        let newStart = model.seconds(edit.startFrame) + 0.1
        undo.beginUndoGrouping()
        if drags {
            model.beginDrag()
            model.setBounds(edit.id, start: newStart, commit: false)
            model.endDrag(edit.id)
        } else {
            model.setBounds(edit.id, start: newStart, commit: true)
        }
        undo.endUndoGrouping()

        let changed = try #require(model.plan?.edits.first { $0.id == edit.id })
        #expect(changed.startFrame == model.frame(newStart))
        #expect(changed.joinWarnings.isEmpty)
        #expect(JoinCheck.Warning.allCases.allSatisfy { !changed.note.contains($0.text) })
        #expect(changed.proposal?.flags == edit.proposal?.flags.filter { !$0.hasPrefix("join:") })

        let after = try #require(model.plan?.edits.first { $0.id == other.id })
        #expect(after.joinWarnings == other.joinWarnings)
        #expect(other.joinWarnings.allSatisfy { after.note.contains($0.text) })
        let visible = model.visibleEdits
        #expect(visible.contains { $0.id == other.id } && visible.contains { $0.id == edit.id })
        #expect(zip(visible, visible.dropFirst()).allSatisfy { $0.startFrame <= $1.startFrame },
                "the list stays in time order whatever the warnings")
        #expect(MultitrackEditorModel.joinWarningHelp(after) != nil, "the other edit keeps its warning marker")
        #expect(MultitrackEditorModel.joinWarningHelp(changed) == nil, "the changed edit loses its marker")

        undo.undo()
        #expect(model.plan?.edits.first { $0.id == edit.id } == edit)
        undo.redo()
        let redone = try #require(model.plan?.edits.first { $0.id == edit.id })
        #expect(redone.joinWarnings.isEmpty)
        #expect(redone.startFrame == model.frame(newStart))
    }

    @Test func switchingToATimeCutClearsTheJoinWarnings() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.detectContent()
        try await waitReady(model)
        let (edit, other) = try warnedEdits(model)
        try #require(edit.joinWarnings.contains(.gapStays))

        model.setContentCut(edit.id, cut: true)
        let cut = try #require(model.plan?.edits.first { $0.id == edit.id })
        #expect(cut.scope == .both && cut.joinWarnings.isEmpty)
        #expect(!cut.note.contains(JoinCheck.Warning.gapStays.text))
        #expect(model.plan?.edits.first { $0.id == other.id }?.joinWarnings == other.joinWarnings)

        model.setContentCut(edit.id, cut: false)
        #expect(model.plan?.edits.first { $0.id == edit.id }?.joinWarnings.isEmpty == true)
    }

    @Test(arguments: [false, true])
    func changingAManualContentEditClearsItsJoinWarningNote(resizes: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: nil, start: 8, end: 8.15)
        model.addManual(cut: true)
        let id = try #require(model.selectedEditID)
        model.setKind(id, .restart)
        model.setContentCut(id, cut: false)
        model.detectContent()
        try await waitReady(model)

        let checked = try #require(model.plan?.edits.first { $0.id == id })
        try #require(checked.proposal == nil)
        try #require(checked.note.contains(JoinCheck.Warning.gapStays.text))

        if resizes {
            model.setBounds(id, start: 8.05, commit: true)
        } else {
            model.setContentCut(id, cut: true)
        }
        let changed = try #require(model.plan?.edits.first { $0.id == id })
        #expect(changed.startFrame == model.frame(resizes ? 8.05 : 8))
        #expect(changed.scope == (resizes ? .muteBoth : .both))
        #expect(changed.note == "added by you")
    }

    @Test func endingADragKeepsWarningsOnAnEditRecheckedDuringTheDrag() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.detectContent()
        try await waitReady(model)
        let (edit, other) = try warnedEdits(model)

        // The drag snapshot holds an older scope for the edit the pass will recheck.
        model.setContentCut(other.id, cut: true)
        try #require(model.plan?.edits.first { $0.id == other.id }?.scope == .both)
        try #require(model.beginDrag())
        model.setContentCut(other.id, cut: false)
        let newStart = model.seconds(edit.startFrame) + 0.1
        model.setBounds(edit.id, start: newStart, commit: false)
        model.detectContent()
        try await waitReady(model)

        let rechecked = try #require(model.plan?.edits.first { $0.id == other.id })
        try #require(rechecked.scope == .muteBoth)
        try #require(!rechecked.joinWarnings.isEmpty)

        model.setBounds(edit.id, start: newStart, commit: false)
        model.endDrag(edit.id)
        let changed = try #require(model.plan?.edits.first { $0.id == edit.id })
        #expect(changed.startFrame == model.frame(newStart))
        #expect(changed.joinWarnings.isEmpty)
        let after = try #require(model.plan?.edits.first { $0.id == other.id })
        #expect(after.joinWarnings == rechecked.joinWarnings)
        #expect(after.note == rechecked.note)
    }

    @Test func aDragBackToTheStartKeepsTheJoinWarnings() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.detectContent()
        try await waitReady(model)
        let (edit, _) = try warnedEdits(model)

        model.beginDrag()
        model.setBounds(edit.id, start: model.seconds(edit.startFrame) + 0.3, commit: false)
        model.setBounds(edit.id, start: model.seconds(edit.startFrame), commit: false)
        model.endDrag(edit.id)

        let back = try #require(model.plan?.edits.first { $0.id == edit.id })
        #expect(back.startFrame == edit.startFrame && back.endFrame == edit.endFrame)
        #expect(back.joinWarnings == edit.joinWarnings)
        #expect(back.note == edit.note)
    }

    @Test func anEditKeepsTightenCutsUntilTightenRuns() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"], settings: AutoEditSettingsStore(defaults: freshDefaults()))
        model.detectContent()
        try await waitReady(model)
        #expect(model.summary.contains(tightenLine), "never tightened: export will tighten")
        model.tighten()
        try await waitReady(model)
        let tightened = try #require(model.plan)
        #expect(!model.exportTightensPauses && !model.summary.contains(tightenLine), "freshly tightened")

        let edit = try #require(content(model).first)
        model.toggle(edit.id)
        let accepted = try #require(model.plan)
        let session = try #require(model.session)
        let retightened = session.tighten(accepted)
        try #require(retightened.tightenCuts != accepted.tightenCuts, "a Tighten pass would close the accepted edit's gap")
        // Give asynchronous changes time to reach the editor.
        for _ in 0..<20 where model.plan?.tightenCuts == tightened.tightenCuts {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(model.plan?.tightenCuts == tightened.tightenCuts, "the edit does not re-run Tighten")
        #expect(model.plan?.outputFrames == tightened.outputFrames, "the muted time stays until Tighten runs")
        #expect(model.summary.contains(tightenLine))

        model.tighten()
        try await waitReady(model)
        #expect(model.plan?.tightenCuts == retightened.tightenCuts, "running Tighten closes the gap")
        #expect(!model.summary.contains(tightenLine))
    }

    // MARK: Toolbar groups (Clean Up, Find)

    @Test func groupCountsAreZeroWithoutAPlan() {
        let model = MultitrackEditorModel()
        #expect(model.plan == nil)
        #expect(model.cleanUpCount == 0)
        #expect(model.findCount == 0)
    }

    @Test func cleanUpCountSumsSilenceFillersAndTighten() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, quiet: 6.0..<9.0)
        try #require(model.cleanUpCount == 0)
        model.removeSilence()
        try await waitReady(model)
        model.tighten()
        try await waitReady(model)
        let plan = try #require(model.plan)
        let fillers = plan.edits.filter { $0.kind == .filler }.count
        #expect(model.cleanUpCount == plan.silenceMutes.count + fillers + plan.tightenCuts.count)
        #expect(model.cleanUpCount > 0)
    }

    @Test func cleanUpCountWithOnlyTightenIsTheTightenCuts() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, quiet: 6.0..<9.0)
        model.tighten()
        try await waitReady(model)
        #expect(model.cleanUpCount == model.plan?.tightenCuts.count)
        #expect(model.cleanUpCount > 0)
    }

    @Test func silenceAndTightenIgnoreTheSelection() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        let model = try await loadedModel(dir, quiet: 6.0..<9.0, settings: settings)
        let before = try #require(model.plan)
        let session = try #require(model.session)
        let expected = session.removeSilence(before).silenceMutes
        try #require(!expected.isEmpty)
        model.rangeSelection = .init(track: nil, start: 0, end: 1)
        model.removeSilence()
        try await waitReady(model)
        #expect(model.plan?.silenceMutes == expected)
        model.tighten()
        try await waitReady(model)
        #expect(model.plan?.tightenCuts.isEmpty == false)
    }

    @Test func fillersInASelectionKeepAFillerOutsideIt() async throws {
        _ = try #require(AutoEditModelStore.shared.currentURL)
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.rangeSelection = .init(track: 0, start: 2, end: 2.5)
        model.addManual(cut: false, kind: .filler)
        let manual = try #require(model.plan?.edits.first)
        try #require(manual.kind == .filler && manual.scope == .track(0) && manual.proposal == nil)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo

        model.rangeSelection = .init(track: nil, start: 8, end: 16)
        undo.beginUndoGrouping()
        model.detectFillers()
        try await waitReady(model)
        undo.endUndoGrouping()
        #expect(model.plan?.edits.first { $0.id == manual.id } == manual)
        #expect(undo.undoActionName == "Remove Fillers in Selection")

        model.rangeSelection = nil
        undo.beginUndoGrouping()
        model.detectFillers()
        try await waitReady(model)
        undo.endUndoGrouping()
        #expect(model.plan?.edits.contains { $0.id == manual.id } == false)
    }

    @Test func findCountSumsTranscriptPasses() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        try #require(model.findCount == 0)
        model.detectContent()
        try await waitReady(model)
        model.detectRestarts(.falseStart)
        try await waitReady(model)
        let detected = model.plan?.edits.filter {
            [.falseStart, .repeatPhrase, .flaggedWord].contains($0.kind) && $0.proposal != nil
        }.count ?? 0
        #expect(model.findCount == detected + model.contentCount)
        #expect(model.contentCount > 0)
    }

    @Test func runAllFindMatchesRunningEachTranscriptPass() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let single = try await loadedModel(dir, cues: ["let me start over"])
        single.flaggedWordsStore?.terms = [FlaggedTerm(term: "release")]
        single.detectRestarts(.falseStart); try await waitReady(single)
        single.detectRestarts(.repeatPhrase); try await waitReady(single)
        single.detectFlaggedWords(); try await waitReady(single)
        single.detectContent(); try await waitReady(single)
        try #require(single.findCount > 0)

        let dir2 = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir2) }
        let all = try await loadedModel(dir2, cues: ["let me start over"])
        all.flaggedWordsStore?.terms = [FlaggedTerm(term: "release")]
        all.detectAllFindPasses()
        try await waitReady(all)
        #expect(all.findCount == single.findCount)
        #expect(all.contentCount == single.contentCount)
        #expect(all.plan?.edits.contains { $0.kind == .flaggedWord } == true)
    }

    @Test func runAllFindWithAnEmptyFlaggedListStillRunsTheOthers() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        try #require(model.flaggedWords.hasAnything == false)
        model.detectAllFindPasses()
        try await waitReady(model)   // fails the test if the empty list sets a .failed status
        #expect(model.contentCount > 0)
        #expect(model.plan?.edits.contains { $0.kind == .flaggedWord } == false)
    }

    @Test func runAllFindNotesAFlagInsideAContentEdit() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.flaggedWordsStore?.terms = [FlaggedTerm(term: "start")]
        model.detectAllFindPasses()
        try await waitReady(model)
        let plan = try #require(model.plan)
        let flags = plan.edits.filter { $0.kind == .flaggedWord }
        let nested = flags.filter { plan.contentParent(of: $0) != nil }
        try #require(!nested.isEmpty, "the flag sits inside the edit-cue content edit")
        for flag in nested {
            #expect(flag.note.contains("inside a suggested content edit"), "Run All relinks nesting after flagging")
        }
    }

    @Test func runAllFindInASelectionMatchesAWholeRunInside() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.flaggedWordsStore?.terms = [FlaggedTerm(term: "release"), FlaggedTerm(term: "start")]
        model.detectAllFindPasses()
        try await waitReady(model)
        var plan = try #require(model.plan)
        let scope = PassScope(frames: model.frame(8)..<model.frame(16))
        let inside = plan.edits(in: scope)
        let outside = plan.edits.filter { !scope.contains($0) }
        try #require(inside.contains { $0.kind == .editCue })
        try #require(outside.count >= 2)

        plan.edits = [outside[0]]
        model.editsChanged(plan, actionName: "Keep One Edit")
        let before = try #require(model.plan).edits
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        model.rangeSelection = .init(track: nil, start: 8, end: 16)
        undo.beginUndoGrouping()
        model.detectAllFindPasses()
        try await waitReady(model)
        undo.endUndoGrouping()

        let merged = try #require(model.plan)
        #expect(merged.edits.filter { !scope.contains($0) } == before)
        let found = merged.edits(in: scope)
        try #require(found.count == inside.count)
        for (actual, expected) in zip(found, inside) {
            #expect(actual.kind == expected.kind)
            #expect(actual.scope == expected.scope)
            #expect(actual.startFrame == expected.startFrame && actual.endFrame == expected.endFrame)
            #expect(actual.isEnabled == expected.isEnabled)
            #expect(actual.note == expected.note)
        }
        #expect(model.lastAction == "\(inside.count) found in selection")
        #expect(undo.undoActionName == "Find All in Selection")
        undo.undo()
        #expect(model.plan?.edits == before)
    }

    @Test func nothingFoundInASelectionSaysSo() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.rangeSelection = .init(track: nil, start: 14.5, end: 15.5)
        model.detectRestarts(.repeatPhrase)
        try await waitReady(model)
        #expect(model.lastAction == "No repeats found in selection")
        #expect(model.plan?.edits.isEmpty == true)
        model.detectContent()
        try await waitReady(model)
        #expect(model.lastAction == "No content edits found in selection")
        #expect(model.plan?.edits.isEmpty == true)
        model.detectAllFindPasses()
        try await waitReady(model)
        #expect(model.lastAction == "Nothing found in selection")
        #expect(model.plan?.edits.isEmpty == true)

        model.rangeSelection = nil
        model.detectContent()
        try await waitReady(model)
        #expect(model.contentCount > 0)
    }

    @Test func contentInASelectionRefreshesJoinWarningsOfEditsThatStay() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.detectContent()
        try await waitReady(model)
        let cue = try #require(content(model).first { $0.kind == .editCue })
        let restart = try #require(content(model).first { $0.kind == .restart })
        let scope = PassScope(frames: model.frame(8)..<model.frame(16))
        try #require(scope.contains(cue) && !scope.contains(restart))

        model.judge(cue.id, isFiller: false)
        let rejected = try #require(content(model).first { $0.id == cue.id })
        try #require(rejected.decision == .rejected)
        let real = rejected.joinWarnings
        let stale = try #require(JoinCheck.Warning.allCases.first {
            !real.contains($0) && !restart.joinWarnings.contains($0)
        })
        var plan = try #require(model.plan)
        for i in plan.edits.indices where plan.edits[i].id == cue.id || plan.edits[i].id == restart.id {
            plan.edits[i].clearJoinWarnings()
            plan.edits[i].proposal?.flags.append("join:" + stale.rawValue)
            plan.edits[i].note += ", " + stale.text
        }
        model.editsChanged(plan, actionName: "Seed Join Warnings")
        let seededCue = try #require(content(model).first { $0.id == cue.id })
        let seededRestart = try #require(content(model).first { $0.id == restart.id })
        try #require(seededCue.joinWarnings == [stale] && seededRestart.joinWarnings == [stale])
        try #require(seededCue.note.contains(stale.text) && seededRestart.note.contains(stale.text))

        model.rangeSelection = .init(track: nil, start: 8, end: 16)
        model.detectContent()
        try await waitReady(model)
        var refreshed = try #require(content(model).first { $0.id == cue.id })
        #expect(refreshed.joinWarnings == real)
        #expect(refreshed.decision == .rejected)
        #expect(real.allSatisfy { refreshed.note.contains($0.text) })
        #expect(!refreshed.note.contains(stale.text))
        var original = seededCue
        refreshed.clearJoinWarnings()
        original.clearJoinWarnings()
        #expect(refreshed == original)
        #expect(content(model).first { $0.id == restart.id } == seededRestart)
    }

    @Test func scopedContentStatusesExcludeObsoleteDecisions() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.contentPass.longRestarts = false
        model.contentPass.sections = false
        model.contentPass.crosstalk = false
        model.rangeSelection = .init(track: nil, start: 8, end: 16)
        model.detectContent()
        try await waitReady(model)
        let cue = try #require(content(model).first)
        try #require(cue.kind == .editCue)
        model.judge(cue.id, isFiller: false)
        model.detectContent()
        try await waitReady(model)
        let rejected = try #require(content(model).first)
        try #require(rejected.id == cue.id && rejected.decision == .rejected)
        #expect(model.lastAction?.hasPrefix("1 content edit in selection to review") == true)

        model.contentPass.cuePhrases = ["unrelated phrase"]
        let session = try #require(model.session)
        let before = try #require(model.plan)
        let whole = session.detectContent(before, transcript: transcript(), options: model.contentPass.options)
        try #require(whole.edits.isEmpty)
        model.detectContent()
        try await waitReady(model)
        #expect(content(model) == [rejected])
        #expect(model.lastAction == "No content edits found in selection")
        model.detectAllFindPasses()
        try await waitReady(model)
        #expect(content(model) == [rejected])
        #expect(model.lastAction == "Nothing found in selection")
    }

    @Test(arguments: ["Remove Silence", "False Starts", "Repeats", "Content"])
    func otherPassesLeaveTightenCutsAlone(pass: String) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        let model = try await loadedModel(dir, cues: ["let me start over"], quiet: 6.0..<9.0, settings: settings)
        model.tighten()
        try await waitReady(model)
        let tightened = try #require(model.plan)
        try #require(!tightened.tightenCuts.isEmpty)
        settings.settings.keptPauseSeconds = 1.0
        var retuned = tightened
        retuned.settings = settings.settings
        let session = try #require(model.session)
        try #require(session.tighten(retuned).tightenCuts != tightened.tightenCuts)
        switch pass {
        case "Remove Silence": model.removeSilence()
        case "False Starts": model.detectRestarts(.falseStart)
        case "Repeats": model.detectRestarts(.repeatPhrase)
        default: model.detectContent()
        }
        try await waitReady(model)
        #expect(model.plan?.tightenCuts == tightened.tightenCuts, "\(pass) does not run Tighten")
        #expect(model.summary.contains(tightenLine))
    }

    @Test(arguments: [false, true], [false, true])
    func tightenOnExportRendersATightenedCopyAndLeavesTheEdit(tracks: Bool, hasPause: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        let model = try await loadedModel(dir, quiet: hasPause ? 6.0..<9.0 : nil, settings: settings)
        try #require(model.settings.tightenOnExport)
        let undo = UndoManager()
        model.undoManager = undo
        let before = try #require(model.plan)
        try #require(before.tightenCuts.isEmpty && !model.tightenActive)
        #expect(model.summary.contains(tightenLine))
        let session = try #require(model.session)
        settings.settings.keptPauseSeconds = 1.0
        var exportInput = before
        exportInput.settings.keptPauseSeconds = 1.0
        let expected = session.tighten(exportInput)
        try #require(expected.tightenCuts.isEmpty == !hasPause)

        let out = dir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let mix = out.appendingPathComponent("mix.wav")
        var report: AutoEditSession.RenderReport?
        model.export(tracks ? .twoTracks(directory: out) : .mix(url: mix)) { report = $0 }
        try await waitReady(model)
        let rendered = try #require(report)
        #expect(rendered.outputSeconds == Double(expected.outputFrames) / expected.sampleRate, "the export is tightened")

        let after = try #require(model.plan)
        #expect(after.tightenCuts.isEmpty && after.segments == before.segments, "the editor's plan is unchanged")
        #expect(after.settings == before.settings)
        #expect(!model.tightenActive)
        #expect(!undo.canUndo, "export adds no undo step")
        #expect(model.summary.contains(tightenLine))

        if tracks {
            let log = try ReviewLog.read(out.appendingPathComponent(ReviewLog.fileName(for: before.sources)))
            #expect(log.tightenApplied == true, "the review beside the tracks records the tightened export")
            #expect(log.settings == expected.settings)
            let restored = try session.restore(log)
            #expect(restored.tightenCuts == expected.tightenCuts, "restoring the review reproduces the exported pauses")
        } else {
            let side = try ChapterTranscript.read(ChapterSidecar.transcriptURL(forMix: mix))
            #expect(side == ChapterTranscript(edited: transcript(), plan: expected), "the mix's transcript is on the tightened timeline")
            if hasPause { #expect(side != ChapterTranscript(edited: transcript(), plan: before)) }
        }
    }

    @Test func aTightenPassThatCutsNothingIsSavedAndRestored() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        let model = try await loadedModel(dir, settings: settings)   // no shared pause: Tighten cuts nothing
        model.savesReviews = true
        defer { model.savesReviews = false }   // pending autosaves must not recreate the folder
        model.tighten()
        try await waitReady(model)
        try #require(model.tightenActive && model.plan?.tightenCuts.isEmpty == true)
        try #require(!model.summary.contains(tightenLine))
        model.saveReviewNow()
        let url = try #require(model.reviewLogURL, "a Tighten pass alone is saved")
        #expect(try ReviewLog.read(url).tightenApplied == true)

        let reopened = MultitrackEditorModel()
        reopened.reviewsFolder = model.reviewsFolder
        reopened.savesReviews = false
        reopened.transcribesInBackground = false
        reopened.playsAudio = false
        reopened.settings = settings
        reopened.importTracks(model.trackURLs, restore: true)
        try await waitReady(reopened)
        #expect(reopened.reviewLogURL == url)
        #expect(reopened.tightenActive, "reopening restores Tighten as it was")
        #expect(reopened.plan?.tightenCuts.isEmpty == true)
        #expect(!reopened.summary.contains(tightenLine), "the reopened edit counts as freshly tightened")

        model.savesReviews = false
        reopened.savesReviews = true
        defer { reopened.savesReviews = false }
        reopened.clearTighten()
        #expect(!reopened.tightenActive)
        reopened.saveReviewNow()
        #expect(try ReviewLog.read(url).tightenApplied == false)
    }

    @Test func undoingClearTightenSavesTheRestoredCuts() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        let model = try await loadedModel(dir, quiet: 6.0..<9.0, settings: settings)
        model.tighten()
        try await waitReady(model)
        let tightened = try #require(model.plan)
        try #require(model.tightenActive && !tightened.tightenCuts.isEmpty)

        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        undo.beginUndoGrouping()
        model.clearTighten()
        undo.endUndoGrouping()
        #expect(!model.tightenActive && model.plan?.tightenCuts.isEmpty == true)
        undo.undo()
        #expect(model.tightenActive)
        #expect(model.plan?.tightenCuts == tightened.tightenCuts)

        model.savesReviews = true
        defer { model.savesReviews = false }
        model.saveReviewNow()
        let log = try ReviewLog.read(try #require(model.reviewLogURL))
        #expect(log.tightenApplied == true)
        let session = try #require(model.session)
        let restored = try session.restore(log)
        #expect(restored.tightenCuts == tightened.tightenCuts)
        #expect(restored.outputFrames == tightened.outputFrames)

        undo.redo()
        #expect(!model.tightenActive && model.plan?.tightenCuts.isEmpty == true)
    }

    @Test(arguments: [false, true])
    func workingAndTrackReviewsPreserveAnEmptyTightenCutList(tightened: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.tightenOnExport = false
        let model = try await loadedModel(dir, cues: ["let me start over"], settings: settings)
        if tightened {
            model.tighten()
            try await waitReady(model)
        }
        model.detectContent()
        try await waitReady(model)
        let edit = try #require(content(model).first)
        try #require(edit.scope == .muteBoth && !edit.isEnabled)
        model.judge(edit.id, isFiller: true)
        let plan = try #require(model.plan)
        try #require(plan.tightenCuts.isEmpty && model.tightenActive == tightened)
        let session = try #require(model.session)
        try #require(session.tighten(plan).outputFrames < plan.outputFrames, "the newly accepted mute could be shortened")

        model.savesReviews = true
        model.saveReviewNow()
        model.savesReviews = false
        let workingReview = try #require(model.reviewLogURL)
        let out = dir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var report: AutoEditSession.RenderReport?
        model.export(.twoTracks(directory: out)) { report = $0 }
        try await waitReady(model)
        let rendered = try #require(report)
        #expect(rendered.outputSeconds == Double(plan.outputFrames) / plan.sampleRate)
        let trackReview = out.appendingPathComponent(ReviewLog.fileName(for: plan.sources))
        for review in [workingReview, trackReview] {
            let log = try ReviewLog.read(review)
            #expect(log.tightenApplied == tightened)
            #expect(log.tightenCuts == [])
            #expect(log.settings == plan.settings)
            let restored = try session.restore(log)
            #expect(restored.tightenCuts.isEmpty)
            #expect(restored.segments == plan.segments)
        }
    }

    @Test(arguments: [false, true])
    func anExportWritesTheNotesItStartedWith(tracks: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        let model = try await loadedModel(dir, settings: settings)
        let notesURL = dir.appendingPathComponent("notes.md")
        try MultitrackNotesTests.notesText.write(to: notesURL, atomically: true, encoding: .utf8)
        try #require(model.attachNotes(from: notesURL))
        let attached = try #require(model.notes)
        let plan = try #require(model.plan)
        let out = dir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let mix = out.appendingPathComponent("mix.wav")
        var report: AutoEditSession.RenderReport?
        model.export(tracks ? .twoTracks(directory: out) : .mix(url: mix)) { report = $0 }
        model.removeNotes()   // refused: editing is locked while the export renders (#114)
        try await waitReady(model)
        try #require(report != nil)
        #expect(model.notes?.sha256 == attached.sha256)
        if tracks {
            let log = try ReviewLog.read(out.appendingPathComponent(ReviewLog.fileName(for: plan.sources)))
            #expect(log.notes?.sha256 == attached.sha256, "the track review has the notes the export started with")
        } else {
            let side = try ChapterSidecar.read(ChapterSidecar.url(forMix: mix))
            #expect(side.notes?.sha256 == attached.sha256, "the sidecar has the notes the export started with")
        }
    }

    @Test func aMixUsesItsOwnTranscriptWhenAnotherImportStarts() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.tightenOnExport = false
        let model = try await loadedModel(dir, settings: settings)
        let original = try #require(model.plan)
        let sourceTranscript = try #require(model.transcript)
        let mix = dir.appendingPathComponent("mix.wav")
        let nextTracks = try ["next-a.wav", "next-b.wav"].map { name in
            let url = dir.appendingPathComponent(name)
            try AutoEditSession.writeWAV([Float](repeating: 0, count: 8000), rate: 8000, to: url)
            return url
        }

        var report: AutoEditSession.RenderReport?
        model.export(.mix(url: mix)) { report = $0 }
        model.importTracks(nextTracks, restore: false)   // refused while the export renders (#114)

        for _ in 0..<400 where report == nil || model.plan == nil {
            if case .failed(let message) = model.status {
                Issue.record("failed: \(message)")
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(report != nil)
        let next = try #require(model.plan)
        #expect(next.sources == original.sources, "Import Tracks is locked during an export")
        let side = try ChapterTranscript.read(ChapterSidecar.transcriptURL(forMix: mix))
        #expect(side == ChapterTranscript(edited: sourceTranscript, plan: original))
    }

    @Test(arguments: [false, true])
    func aMixUsesTheDiskTranscriptAvailableAtExportStart(alreadyCached: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.tightenOnExport = false
        let model = MultitrackEditorModel()
        model.settings = settings
        model.reviewsFolder = dir.appendingPathComponent("Reviews", isDirectory: true)
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false

        // Give these tracks their own transcript cache key.
        let prefix = withUnsafeBytes(of: UUID().uuid) { bytes in bytes.map { Float($0) / 512 } }
        let samples = prefix + [Float](repeating: 0.2, count: 128_000 - prefix.count)
        let tracks = try ["a.wav", "b.wav"].map { name in
            let url = dir.appendingPathComponent(name)
            try AutoEditSession.writeWAV(samples, rate: 8000, to: url)
            return url
        }
        model.importTracks(tracks, restore: false)
        try await waitReady(model)
        let plan = try #require(model.plan)
        let cacheURL = MultitrackEditorModel.transcriptURL(for: plan.sources)
        try #require(model.transcript == nil && !FileManager.default.fileExists(atPath: cacheURL.path))
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let cached = transcript()
        if alreadyCached { MultitrackEditorModel.saveTranscript(cached, for: plan.sources) }

        let mix = dir.appendingPathComponent("mix.wav")
        var report: AutoEditSession.RenderReport?
        model.export(.mix(url: mix)) { report = $0 }
        if alreadyCached {
            try FileManager.default.removeItem(at: cacheURL)
        } else {
            MultitrackEditorModel.saveTranscript(cached, for: plan.sources)
            try #require(MultitrackEditorModel.savedTranscript(for: plan.sources) == cached)
        }
        try await waitReady(model)
        try #require(report != nil)
        let sidecar = ChapterSidecar.transcriptURL(forMix: mix)
        if alreadyCached {
            #expect(try ChapterTranscript.read(sidecar) == ChapterTranscript(edited: cached, plan: plan))
        } else {
            #expect(!FileManager.default.fileExists(atPath: sidecar.path))
        }
    }

    @Test(arguments: [false, true])
    func withTightenOnExportOffExportMatchesTheEditor(tightened: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.tightenOnExport = false
        let model = try await loadedModel(dir, quiet: 6.0..<9.0, settings: settings)
        if tightened {
            model.tighten()
            try await waitReady(model)
            settings.settings.keptPauseSeconds = 1.0
        }
        let plan = try #require(model.plan)
        try #require(plan.tightenCuts.isEmpty != tightened)
        #expect(!model.summary.contains(tightenLine))
        let mix = dir.appendingPathComponent("mix.wav")
        var report: AutoEditSession.RenderReport?
        model.export(.mix(url: mix)) { report = $0 }
        try await waitReady(model)
        let rendered = try #require(report)
        #expect(rendered.outputSeconds == Double(plan.outputFrames) / plan.sampleRate, "export renders what the editor plays")
        #expect(model.plan?.tightenCuts == plan.tightenCuts)
    }

    @Test func muteBothWithTightenOffKeepsTheTimeAndPreviewMatchesExport() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.tightenOnExport = false
        let model = try await loadedModel(dir, cues: ["let me start over"], settings: settings)
        model.detectContent()
        try await waitReady(model)
        try #require(!model.tightenActive)
        let edit = try #require(content(model).first)
        #expect(edit.scope == .muteBoth)
        try #require(model.seconds(edit.endFrame - edit.startFrame) <= 5 && !edit.auditioned && !edit.isEnabled)
        #expect(model.gapStaysNote(edit) == nil, "nothing played or applied yet")

        // Build the preview before applying the edit.
        let preview = MultitrackEditorModel.acrossCutPlan(try #require(model.plan), enabling: edit.id)
        #expect(preview.tightenCuts == model.plan?.tightenCuts, "the preview keeps the editor's Tighten cuts")
        model.auditionAcrossCut(edit.id)
        let auditioned = try #require(model.plan?.edits.first { $0.id == edit.id })
        try #require(auditioned.auditioned && !auditioned.isEnabled)
        let previewNote = try #require(model.gapStaysNote(auditioned))
        #expect(previewNote.text == "The gap stays until you run Tighten.")
        #expect(!previewNote.offersTimeCut)

        model.judge(edit.id, isFiller: true)
        let exported = model.exportPlan(try #require(model.plan))
        #expect(exported.tightenCuts.isEmpty, "applying a mute-both edit does not run Tighten")
        #expect(preview.tightenCuts == exported.tightenCuts)
        #expect(preview.segments == exported.segments, "the preview plays what will export")
        for track in 0..<2 {
            let mute = Mute(track: track, startFrame: edit.startFrame, endFrame: edit.endFrame,
                            fadeFrames: edit.fadeFrames, kind: edit.kind.rawValue)
            #expect(preview.mutes.contains(mute))
            #expect(exported.mutes.contains(mute))
        }
        #expect(exported.outputFrame(ofSource: edit.endFrame) - exported.outputFrame(ofSource: edit.startFrame)
                == edit.endFrame - edit.startFrame, "the muted time stays")
        let applied = try #require(model.plan?.edits.first { $0.id == edit.id })
        #expect(model.gapStaysNote(applied)?.text == "The gap stays until you run Tighten.")

        model.setContentCut(edit.id, cut: true)
        #expect(model.gapStaysNote(try #require(model.plan?.edits.first { $0.id == edit.id })) == nil)
    }

    @Test func selectingALongMuteShowsTheGapAndTimeCutCanBeUndone() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, settings: AutoEditSettingsStore(defaults: freshDefaults()))
        let edit = try addUnchecked(.contentTrim, .muteBoth, 2, 12, to: model)
        model.select(edit.id, audition: false)
        let selected = try #require(model.selectedEdit)
        try #require(selected.id == edit.id && selected.scope == .muteBoth && !selected.isEnabled && !selected.auditioned)
        try #require(model.seconds(selected.endFrame - selected.startFrame) == 10 && model.plan?.cuts.isEmpty == true)

        let note = try #require(model.gapStaysNote(selected))
        #expect(note.text == "0:10 of silence stays until you run Tighten.")
        #expect(note.offersTimeCut)

        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        undo.beginUndoGrouping()
        model.setContentCut(edit.id, cut: true)
        undo.endUndoGrouping()

        let cut = try #require(model.selectedEdit)
        try #require(cut.scope == .both && undo.canUndo)
        #expect(model.gapStaysNote(cut) == nil)

        undo.undo()
        let restored = try #require(model.selectedEdit)
        #expect(restored == selected)
        #expect(!undo.canUndo)
        #expect(model.gapStaysNote(restored)?.text == note.text)
        #expect(model.gapStaysNote(restored)?.offersTimeCut == true)
    }

    @Test func acrossTheCutKeepsTheEditorsTightenCuts() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        let model = try await loadedModel(dir, cues: ["let me start over"], quiet: 6.0..<9.0, settings: settings)
        model.detectContent()
        try await waitReady(model)
        model.tighten()
        try await waitReady(model)
        let tightenedPlan = try #require(model.plan)
        try #require(model.tightenActive && !tightenedPlan.tightenCuts.isEmpty && settings.tightenOnExport)
        // An edit no earlier Tighten cut covers.
        let edit = try #require(content(model).first { e in
            tightenedPlan.tightenCuts.allSatisfy { $0.endFrame <= e.startFrame || $0.startFrame >= e.endFrame }
        })
        try #require(edit.scope == .muteBoth && !edit.isEnabled)
        let session = try #require(model.session)
        let preview = MultitrackEditorModel.acrossCutPlan(tightenedPlan, enabling: edit.id)
        try #require(session.tighten(preview).tightenCuts != tightenedPlan.tightenCuts, "a Tighten pass would close the edit's gap")

        #expect(preview.tightenCuts == tightenedPlan.tightenCuts, "P keeps the editor's Tighten cuts")
        #expect(preview.settings == tightenedPlan.settings)
        #expect(preview.outputFrame(ofSource: edit.endFrame) - preview.outputFrame(ofSource: edit.startFrame)
                == edit.endFrame - edit.startFrame, "the muted gap is heard")
        model.toggle(edit.id)
        #expect(model.plan?.tightenCuts == tightenedPlan.tightenCuts)
        #expect(model.plan?.segments == preview.segments, "P plays what the editor plays once the edit is checked")
    }

    @Test func theGapNoteFollowsTheTightenCutsOverTheMute() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"], settings: AutoEditSettingsStore(defaults: freshDefaults()))
        model.detectContent()
        try await waitReady(model)
        let edit = try #require(content(model).first)
        try #require(edit.scope == .muteBoth)
        func current() throws -> ReviewEdit { try #require(model.plan?.edits.first { $0.id == edit.id }) }
        func covered() throws -> Bool {
            try #require(model.plan).tightenCuts.contains { $0.startFrame < edit.endFrame && $0.endFrame > edit.startFrame }
        }
        let note = "The gap stays until you run Tighten."

        model.tighten()   // before the edit is applied: no Tighten cut over it
        try await waitReady(model)
        try #require(model.tightenActive && !(try covered()))
        model.toggle(edit.id)
        #expect(model.gapStaysNote(try current())?.text == note, "Tighten ran, but no cut shortens this mute")

        model.tighten()
        try await waitReady(model)
        try #require(try covered())
        #expect(model.gapStaysNote(try current()) == nil, "a Tighten cut shortens the mute")

        model.clearTighten()
        #expect(model.gapStaysNote(try current())?.text == note)
    }

    @Test func anExtendedMuteShowsTheGapLeftByOverlappingCuts() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, settings: AutoEditSettingsStore(defaults: freshDefaults()))
        let edit = try addUnchecked(.contentTrim, .muteBoth, 4, 7, to: model)
        var plan = try #require(model.plan)
        let oldCut = Cut(startFrame: model.frame(3), endFrame: edit.endFrame)
        plan.tightenCuts = [oldCut]
        plan.edits.append(ReviewEdit(kind: .manual, scope: .both, startFrame: model.frame(6), endFrame: model.frame(8),
                                     fadeFrames: 0, isEnabled: true))
        model.editsChanged(plan, actionName: "Seed Cuts")
        model.select(edit.id, audition: false)

        model.setBounds(edit.id, end: 14, commit: true)
        let extended = try #require(model.selectedEdit)
        try #require(extended.scope == .muteBoth && extended.isEnabled && extended.endFrame == model.frame(14))
        plan = try #require(model.plan)
        try #require(plan.tightenCuts == [oldCut] && oldCut.endFrame < extended.endFrame)
        let remaining = plan.outputFrame(ofSource: extended.endFrame) - plan.outputFrame(ofSource: extended.startFrame)
        try #require(remaining == model.frame(6), "the Tighten cut and time cut overlap and leave six seconds")
        let note = try #require(model.gapStaysNote(extended))
        #expect(note.text == "0:06 of silence stays until you run Tighten.")
        #expect(note.offersTimeCut)

        plan.tightenCuts[0].endFrame = model.frame(9)
        model.editsChanged(plan, actionName: "Extend Tighten Cut")
        let shortened = try #require(model.plan)
        try #require(shortened.outputFrame(ofSource: extended.endFrame) - shortened.outputFrame(ofSource: extended.startFrame)
                     == model.frame(5))
        #expect(model.gapStaysNote(try #require(model.selectedEdit)) == nil)

        plan.tightenCuts[0].endFrame = extended.endFrame
        model.editsChanged(plan, actionName: "Cover Mute with Tighten Cut")
        let covered = try #require(model.plan)
        try #require(covered.outputFrame(ofSource: extended.endFrame) == covered.outputFrame(ofSource: extended.startFrame))
        #expect(model.gapStaysNote(try #require(model.selectedEdit)) == nil)
    }

    @Test func pendingAcrossTheCutUsesTheCurrentTrackGain() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.settings = AutoEditSettingsStore(defaults: freshDefaults())
        model.detectContent()
        try await waitReady(model)
        model.tighten()
        try await waitReady(model)
        try #require(model.tightenActive)
        let edit = try #require(content(model).first)
        let plan = try #require(model.plan)
        _ = try #require(model.session)
        let player = try #require(model.player)
        // Across the Cut enables the suggestion and keeps the plan's own Tighten cuts (it never runs Tighten).
        let expected = MultitrackEditorModel.acrossCutPlan(plan, enabling: edit.id)
        try #require(expected.edits.first { $0.id == edit.id }?.isEnabled == true)
        try #require(plan.edits.first { $0.id == edit.id }?.isEnabled == false)
        let installedPlans = OSAllocatedUnfairLock(initialState: [EditPlan]())
        player.setPlanUpdateObserver { plan in installedPlans.withLock { $0.append(plan) } }

        model.auditionAcrossCut(edit.id)
        let pending = try #require(model.acrossCutTask)
        // The preview's MainActor completion runs after this gain change.
        model.setTrackGain(0, dB: 6)
        await pending.value

        let preview = try #require(installedPlans.withLock { $0.first })
        #expect(preview.edits.first { $0.id == edit.id }?.isEnabled == true)
        #expect(preview.tightenCuts == plan.tightenCuts)
        #expect(preview.segments == expected.segments)
        #expect(preview.trackOffsetDB == [6, 0])
        #expect(preview.trackGains == model.plan?.trackGains)
    }

    enum PlaybackControl: CaseIterable { case gain, speed, solo, mute }

    @Test(arguments: PlaybackControl.allCases)
    func playbackControlChangesKeepThePreviewPlaying(control: PlaybackControl) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, settings: AutoEditSettingsStore(defaults: freshDefaults()))
        let edit = try addUnchecked(.filler, .both, 5, 7, to: model)
        let committed = try #require(model.plan)
        let requests = try recordPlayback(model)
        let player = try #require(model.player)
        defer { model.stop() }

        model.auditionAcrossCut(edit.id)
        let pending = try #require(model.acrossCutTask)
        await pending.value
        try #require(model.previewingPlan && model.isPlaying && player.isPlaying)
        let started = requests.withLock { $0 }
        try #require(started.count == 1)
        try #require(started[0].plan?.edits.first { $0.id == edit.id }?.isEnabled == true)
        let preview = try #require(started[0].plan)
        let source = edit.endFrame
        let previewOutput = preview.outputFrame(ofSource: source)
        try #require(previewOutput != committed.outputFrame(ofSource: source))
        player.seek(to: source)
        try #require(player.outputPosition == previewOutput)

        let defaults = UserDefaults.standard
        let key = "autoEditPlaybackRate"
        let savedRate = defaults.object(forKey: key)
        defer {
            if case .speed = control { defaults.set(savedRate, forKey: key) }
        }
        switch control {
        case .gain:
            try #require(model.offsetDB(0) == 0)
            model.setTrackGain(0, dB: 6)
            #expect(model.offsetDB(0) == 6)
        case .speed:
            let rate = model.playbackRate == 1.25 ? 1.5 : 1.25
            try #require(player.rate != Float(rate))
            model.playbackRate = rate
            #expect(player.rate == Float(rate))
        case .solo:
            try #require(model.trackGains == [1, 1])
            #expect(model.perform(.toggleSolo(track: 0)))
            #expect(model.trackGains == [1, 0])
        case .mute:
            try #require(model.trackGains == [1, 1])
            #expect(model.perform(.toggleMute(track: 0)))
            #expect(model.trackGains == [0, 1])
        }

        #expect(model.previewingPlan && model.isPlaying && player.isPlaying)
        #expect(requests.withLock { $0.count } == 1)
        player.seek(to: source)
        #expect(player.outputPosition == previewOutput)
    }

    @Test(arguments: [false, true])
    func aNewerPlayOrStopDropsAPendingAcrossTheCut(stops: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.detectContent()
        try await waitReady(model)
        try #require(!model.tightenActive)
        let edit = try #require(content(model).first)
        let session = try #require(model.session)
        let player = try #require(model.player)
        let plan = try #require(model.plan)
        // A plan the player can tell apart from the edit (Tighten closes the muted span).
        let marker = session.tighten(MultitrackEditorModel.acrossCutPlan(plan, enabling: edit.id))
        try #require(marker.outputFrames != plan.outputFrames)

        model.auditionAcrossCut(edit.id)
        let pending = try #require(model.acrossCutTask)
        // The newer request is either "▶ What's removed" or a stop.
        if stops { model.stop() } else { model.auditionRemoved(edit.id) }
        #expect(pending.isCancelled)
        #expect(model.acrossCutTask == nil)
        // Stand-in for what the newer request has loaded (no audio device in tests).
        model.previewingPlan = true
        player.update(marker)

        await pending.value
        #expect(model.previewingPlan, "the older preview did not stop the newer playback")
        player.seek(to: plan.totalFrames)
        #expect(player.outputPosition == marker.outputFrames, "the older preview was not installed")
        model.stop()
        player.seek(to: plan.totalFrames)
        #expect(player.outputPosition == plan.outputFrames, "stopping restores the edit")
    }

    @Test func aPreviewFromThePreviousSessionLeavesTheCurrentPlayerAlone() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.detectContent()
        try await waitReady(model)
        let edit = try #require(content(model).first)
        let session = try #require(model.session)
        let preview = MultitrackEditorModel.acrossCutPlan(try #require(model.plan), enabling: edit.id)

        // Deliver the old preview after the replacement session is installed.
        model.importTracks(model.trackURLs, restore: false)
        try await waitReady(model)
        let currentSession = try #require(model.session)
        try #require(currentSession !== session)
        let player = try #require(model.player)
        let plan = try #require(model.plan)
        var marker = plan
        marker.tightenCuts = [Cut(startFrame: edit.startFrame, endFrame: edit.endFrame)]
        marker.updateSegments()
        try #require(marker.outputFrames != plan.outputFrames)
        model.previewingPlan = true
        player.update(marker)

        model.finishAcrossCutPreview(preview, for: edit, session: session)

        #expect(model.previewingPlan, "the previous session's preview did not stop playback")
        player.seek(to: plan.totalFrames)
        #expect(player.outputPosition == marker.outputFrames, "the current player's plan stayed loaded")
    }

    @Test func jumpingToAnUncheckedContentEditPlaysTheCurrentPlan() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        try #require(settings.autoPlayOnJump, "Play the edit when jumping to it is on by default")
        model.settings = settings
        model.detectContent()
        try await waitReady(model)
        try #require(!model.tightenActive)
        let edit = try #require(content(model).first)
        try #require(!edit.isEnabled && !edit.auditioned)
        try #require(edit.scope == .muteBoth)
        let session = try #require(model.session)
        let player = try #require(model.player)
        let plan = try #require(model.plan)
        // Stand-in for a loaded preview (Tighten closes the muted span so the player can tell it apart).
        let preview = session.tighten(MultitrackEditorModel.acrossCutPlan(plan, enabling: edit.id))
        try #require(preview.outputFrames != plan.outputFrames)
        model.previewingPlan = true
        player.update(preview)
        let installedPlan = OSAllocatedUnfairLock(initialState: nil as EditPlan?)
        player.setPlanUpdateObserver { plan in installedPlan.withLock { $0 = plan } }

        model.select(edit.id, audition: true)

        #expect(model.acrossCutTask == nil, "jumping does not build an Across the Cut preview")
        #expect(!model.previewingPlan)
        let after = try #require(model.plan)
        player.seek(to: after.totalFrames)
        #expect(player.outputPosition == after.outputFrames, "the player has the committed timeline")
        let loaded = try #require(installedPlan.withLock { $0 })
        #expect(loaded.mutes.allSatisfy { $0.endFrame <= edit.startFrame || $0.startFrame >= edit.endFrame },
                "the player has no mutes in the unchecked span")
        let played = try #require(after.edits.first { $0.id == edit.id })
        #expect(!played.isEnabled, "the unchecked edit stays unchecked")
        #expect(played.auditioned, "jumping marks the edit as played")
    }

    @Test(arguments: [true, false])
    func doubleClickingAnEditPlaysItAgain(autoPlayOnJump: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.autoPlayOnJump = autoPlayOnJump
        settings.auditionSeconds = 0.5
        model.settings = settings
        model.detectContent()
        try await waitReady(model)
        try #require(!model.tightenActive)
        let edit = try #require(content(model).first)
        try #require(!edit.isEnabled && !edit.auditioned)
        let context = model.frame(settings.auditionSeconds)
        try #require(edit.startFrame > context, "the audition window has room for the full lead-in")
        // Shift both audition boundaries on the committed timeline.
        model.playhead = 0
        model.insertGap()
        let session = try #require(model.session)
        let player = try #require(model.player)
        let requests = try recordPlayback(model)
        defer { model.stop() }

        // The first click selects the edit. Auto-play controls playback.
        model.select(edit.id, audition: true)
        try #require(model.selectedEditID == edit.id)
        #expect(requests.withLock { $0.count } == (autoPlayOnJump ? 1 : 0))
        #expect(model.plan?.edits.first { $0.id == edit.id }?.auditioned == autoPlayOnJump)

        // Double-clicking an unselected row selects it and plays it once.
        model.select(nil, audition: false)
        requests.withLock { $0.removeAll() }
        model.replay(edit.id)
        #expect(model.selectedEditID == edit.id)
        #expect(model.isPlaying)
        let first = requests.withLock { $0 }
        try #require(first.count == 1, "one double-click, one playback")
        try expectPlaysUncheckedInPlan(first[0], edit, context: context, committed: try #require(model.plan))

        // Double-clicking the selected row plays it again with a preview still loaded.
        let plan = try #require(model.plan)
        let preview = session.tighten(MultitrackEditorModel.acrossCutPlan(plan, enabling: edit.id))
        try #require(preview.outputFrames != plan.outputFrames)
        model.previewingPlan = true
        player.update(preview)
        model.playhead = 0
        requests.withLock { $0.removeAll() }

        model.replay(edit.id)

        #expect(model.selectedEditID == edit.id)
        let expectedStart = max(0, model.seconds(edit.startFrame) - settings.auditionSeconds)
        #expect(model.frame(model.playhead) == model.frame(expectedStart),
                "the playhead is back at the start of the audition window")
        #expect(model.acrossCutTask == nil, "replaying does not build an Across the Cut preview")
        #expect(!model.previewingPlan, "replaying stops the preview and plays the committed plan")
        let again = requests.withLock { $0 }
        try #require(again.count == 1, "the selected edit plays again")
        let after = try #require(model.plan)
        try expectPlaysUncheckedInPlan(again[0], edit, context: context, committed: after)
        #expect(again[0].plan?.outputFrames != preview.outputFrames, "playback uses the committed timeline length")
        let played = try #require(after.edits.first { $0.id == edit.id })
        #expect(played.auditioned, "replaying marks the edit as played")
        #expect(!played.isEnabled, "the unchecked edit stays unchecked")
    }

    /// #181: a click on the row that is already selected jumps to it and plays it.
    @Test(arguments: [true, false])
    func clickingTheSelectedEditPlaysIt(autoPlayOnJump: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.autoPlayOnJump = autoPlayOnJump
        model.settings = settings
        model.detectContent()
        try await waitReady(model)
        let edit = try #require(content(model).first)
        let requests = try recordPlayback(model)
        defer { model.stop() }
        func plays() -> Int { requests.withLock { $0.count } }

        // Clicking another row: the list's binding selects it and plays it. The click is not counted twice.
        model.noteListSelection(edit.id)
        model.select(edit.id, audition: true)
        model.clickEditRow(edit.id, pressedAt: Date().addingTimeInterval(-0.01))
        #expect(plays() == (autoPlayOnJump ? 1 : 0), "the click that selected the row plays once")

        // A pass left the first edit selected without playing it, or the editor wants to hear it again:
        // a later click on the selected row plays it.
        try await Task.sleep(nanoseconds: UInt64((MultitrackEditorModel.doubleClickWindow + 0.15) * 1_000_000_000))
        model.clickEditRow(edit.id, pressedAt: Date())
        #expect(plays() == (autoPlayOnJump ? 2 : 0), "a click on the selected row plays it again")

        // The second click of a double-click, and the replay that follows it, do not play it a third time.
        model.clickEditRow(edit.id, pressedAt: Date())
        model.replayFromDoubleClick(edit.id)
        #expect(plays() == (autoPlayOnJump ? 2 : 1), "a double-click plays once")

        // A double-click when nothing has just played still replays it.
        try await Task.sleep(nanoseconds: UInt64((MultitrackEditorModel.doubleClickWindow + 0.15) * 1_000_000_000))
        model.replayFromDoubleClick(edit.id)
        #expect(plays() == (autoPlayOnJump ? 3 : 2), "a double-click replays regardless of auto-play")
    }

    /// #181 review: a recent audition that was not a click on this row must not swallow the click.
    @Test
    func aRecentKeyboardAuditionDoesNotSwallowAClick() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.autoPlayOnJump = true
        model.settings = settings
        model.detectContent()
        try await waitReady(model)
        let edit = try #require(content(model).first)
        let requests = try recordPlayback(model)
        defer { model.stop() }

        model.select(edit.id, audition: true)          // a keyboard step: no click on the row
        #expect(requests.withLock { $0.count } == 1)
        model.clickEditRow(edit.id, pressedAt: Date()) // clicking the selected row right after still plays
        #expect(requests.withLock { $0.count } == 2, "only a click on this row counts toward a double-click")
        model.replayFromDoubleClick(edit.id)
        #expect(requests.withLock { $0.count } == 2, "and its double-click plays once")

        // A checkbox click, or a move away and back, between two clicks ends the double-click.
        model.toggle(edit.id)
        model.clickEditRow(edit.id, pressedAt: Date())
        #expect(requests.withLock { $0.count } == 3, "a click after a checkbox toggle still plays")
        model.select(nil, audition: false)
        model.select(edit.id, audition: false)
        model.clickEditRow(edit.id, pressedAt: Date())
        #expect(requests.withLock { $0.count } == 4, "a click after moving away and back still plays")
    }

    @Test(arguments: [false, true])
    func doubleClickingAChapterRowOrAMissingEditPlaysNothing(missing: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let requests = try recordPlayback(model)
        defer { model.stop() }
        model.playhead = 3.0
        model.addChapterAtPlayhead()
        let chapter = try #require(model.selectedChapterID)
        model.playhead = 5.0

        model.replay(missing ? UUID() : chapter)

        #expect(model.selectedChapterID == chapter)
        #expect(model.selectedEditID == nil)
        #expect(model.playhead == 5.0)
        #expect(requests.withLock { $0.isEmpty }, "nothing plays")
        #expect(!model.isPlaying)
    }

    @Test(arguments: [true, false])
    func playAndAcrossTheCutStillPreviewAContentEditApplied(usesKeyboardShortcut: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        let model = try await loadedModel(dir, cues: ["let me start over"], settings: settings)
        model.detectContent()
        try await waitReady(model)
        try #require(!model.tightenActive)
        try #require(settings.tightenOnExport)
        settings.settings.keptPauseSeconds = 1.0
        let edit = try #require(content(model).first)
        try #require(!edit.isEnabled && edit.scope == .muteBoth)
        let player = try #require(model.player)
        let installedPlans = OSAllocatedUnfairLock(initialState: [EditPlan]())
        player.setPlanUpdateObserver { plan in installedPlans.withLock { $0.append(plan) } }

        if usesKeyboardShortcut {
            model.select(edit.id, audition: false)
            model.auditionSelected(original: false)
        } else {
            model.auditionAcrossCut(edit.id)
        }
        let pending = try #require(model.acrossCutTask)
        await pending.value

        // With playback disabled, the player installs the preview before restoring the edit.
        let preview = try #require(installedPlans.withLock { $0.first })
        #expect(preview.edits.first { $0.id == edit.id }?.isEnabled == true, "the player has the edit applied")
        for track in 0..<2 {
            let mute = Mute(track: track, startFrame: edit.startFrame, endFrame: edit.endFrame,
                            fadeFrames: edit.fadeFrames, kind: edit.kind.rawValue)
            #expect(preview.mutes.contains(mute))
        }
        #expect(model.plan?.edits.first { $0.id == edit.id }?.isEnabled == false, "previewing does not apply the edit")
        let plan = try #require(model.plan)
        #expect(preview.tightenCuts == plan.tightenCuts, "P runs no Tighten pass, even with Tighten on export")
        #expect(preview.settings == plan.settings)
        #expect(preview.outputFrame(ofSource: edit.endFrame) - preview.outputFrame(ofSource: edit.startFrame)
                == edit.endFrame - edit.startFrame, "the muted gap is heard")

        model.toggle(edit.id)
        #expect(model.plan?.segments == preview.segments, "P plays what the editor plays once the edit is checked")
    }

    @Test(arguments: [ReviewEdit.Scope.track(0), .muteBoth, .both])
    func playEditPreviewsAnUnappliedEditAsIfApplied(scope: ReviewEdit.Scope) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.auditionSeconds = 1.5
        let model = try await loadedModel(dir, settings: settings)
        var detected = ReviewEdit(FillerProposal(track: 0, score: 0.9, detectedStartSec: 5, detectedEndSec: 7,
                                                 coreStartSec: 5, coreEndSec: 7, startSec: 5, endSec: 7,
                                                 startFrame: model.frame(5), endFrame: model.frame(7), fadeFrames: 0,
                                                 sampleRate: model.rate, context: "isolated", role: "speaker",
                                                 otherSpeechFraction: 0, flags: [], tier: .review, isEnabled: false))
        detected.scope = scope
        let edit = try addUnchecked(detected, to: model)
        let other = try addUnchecked(.filler, .track(1), 10, 11, to: model)
        let undo = UndoManager()
        model.undoManager = undo
        let committed = try #require(model.plan)
        let context = model.frame(settings.auditionSeconds)
        try #require(!edit.auditioned && committed.coveringContentEdit(of: edit) == nil)
        try #require(committed.outputFrames == committed.totalFrames && edit.startFrame > context)
        let beforeLog = ReviewLog(plan: committed, app: "test", exported: false)
        let beforeRecord = try #require(beforeLog.records.first { $0.id == edit.id })
        try #require(beforeRecord.label == "unreviewed" && beforeRecord.proposal != nil)
        let installed = OSAllocatedUnfairLock(initialState: nil as EditPlan?)
        try #require(model.player).setPlanUpdateObserver { plan in installed.withLock { $0 = plan } }
        let requests = try recordPlayback(model)
        defer { model.stop() }

        model.select(edit.id, audition: false)
        #expect(model.perform(.playSelected))
        let pending = try #require(model.acrossCutTask)
        await pending.value

        let played = requests.withLock { $0 }
        try #require(played.count == 1)
        #expect(!played[0].original)
        let preview = try #require(played[0].plan)
        let previewed = try #require(preview.edits.first { $0.id == edit.id })
        #expect(previewed.isEnabled && previewed.scope == scope, "the player has the edit applied")
        #expect(preview.edits.first { $0.id == other.id } == other)
        let removed = scope == .both ? edit.endFrame - edit.startFrame : 0
        #expect(preview.outputFrames == committed.outputFrames - removed)
        #expect(played[0].startFrame == edit.startFrame - context)
        #expect(played[0].endFrame == edit.endFrame - removed + context)

        // Only the played mark changes in the committed plan.
        var expected = committed.edits
        let index = try #require(expected.firstIndex { $0.id == edit.id })
        expected[index].auditioned = true
        let after = try #require(model.plan)
        #expect(after.edits == expected, "no verdict, and other edits are unchanged")
        let afterEdit = try #require(after.edits.first { $0.id == edit.id })
        #expect(afterEdit.decision == nil && !afterEdit.isEnabled)
        let afterLog = ReviewLog(plan: after, app: "test", exported: false)
        let afterRecord = try #require(afterLog.records.first { $0.id == edit.id })
        #expect(afterRecord.label == "unreviewed" && afterRecord.auditioned)
        #expect(after.segments == committed.segments)
        #expect(!undo.canUndo, "previewing adds no undo step")

        #expect(model.previewingPlan)
        model.stop()
        #expect(!model.previewingPlan)
        let restored = try #require(installed.withLock { $0 })
        #expect(restored.edits.first { $0.id == edit.id }?.isEnabled == false, "stopping restores the committed plan")
        #expect(restored.segments == committed.segments)
    }

    @Test func playEditPreviewsTheCutThatApplyingMakesOverAMutedTrack() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, settings: AutoEditSettingsStore(defaults: freshDefaults()))
        var p = try #require(model.plan)
        p.silenceMutes = [Mute(track: 1, startFrame: model.frame(4), endFrame: model.frame(8), fadeFrames: 0, kind: "silence")]
        p.tightenCuts = [Cut(startFrame: model.frame(1), endFrame: model.frame(2))]
        model.editsChanged(p, actionName: "Test Silence")
        let edit = try addUnchecked(.filler, .track(0), 5, 7, to: model)
        let committed = try #require(model.plan)
        try #require(committed.otherTrackMuted(for: edit))
        try #require(committed.cuts == p.tightenCuts, "the unchecked edit has not cut any time")
        let requests = try recordPlayback(model)
        defer { model.stop() }

        model.select(edit.id, audition: false)
        model.auditionSelected(original: false)
        let pending = try #require(model.acrossCutTask)
        await pending.value

        let preview = try #require(requests.withLock { $0.last }?.plan)
        #expect(preview.edits.first { $0.id == edit.id }?.scope == .both)
        #expect(preview.tightenCuts == committed.tightenCuts, "the preview keeps the plan's Tighten cuts")
        #expect(model.plan?.edits.first { $0.id == edit.id }?.scope == .track(0), "the edit itself is unchanged")
        model.stop()
        model.toggle(edit.id)
        #expect(model.plan?.segments == preview.segments, "P plays what applying the edit gives")
    }

    @Test func aTimeCutPreviewStartsBeforeRoomInsideTheCut() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.auditionSeconds = 1.5
        let model = try await loadedModel(dir, settings: settings)
        var plan = try #require(model.plan)
        let room = Gap(atFrame: model.frame(6), lengthFrames: model.frame(4))
        plan.gaps = [room]
        model.editsChanged(plan, actionName: "Insert Room")
        let edit = try addUnchecked(.filler, .both, 5, 7, to: model)
        try #require(edit.startFrame < room.atFrame && room.atFrame < edit.endFrame)
        let requests = try recordPlayback(model)
        defer { model.stop() }

        model.auditionAcrossCut(edit.id)
        let pending = try #require(model.acrossCutTask)
        await pending.value

        let request = try #require(requests.withLock { $0.first })
        let preview = try #require(request.plan)
        let roomSegment = try #require(preview.gapSegment(atOutput: model.frame(7.5)))
        try #require(roomSegment.sourceStart == edit.endFrame && roomSegment.gapFrames == room.lengthFrames)
        let oldStart = preview.outputFrame(ofSource: edit.startFrame) - model.frame(model.auditionContext)
        try #require(oldStart == model.frame(7.5), "output-time context starts inside the room")
        #expect(request.startFrame == model.frame(3.5))
        #expect(request.endFrame == model.frame(10.5))
        #expect(preview.tightenCuts == plan.tightenCuts)
    }

    @Test func playEditOnAnAppliedEditPlaysTheCommittedPlan() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.auditionSeconds = 1.5
        let model = try await loadedModel(dir, settings: settings)
        let edit = try addUnchecked(.filler, .track(0), 5, 7, to: model)
        model.toggle(edit.id)
        try #require(model.plan?.edits.first { $0.id == edit.id }?.isEnabled == true)
        let requests = try recordPlayback(model)
        defer { model.stop() }

        model.select(edit.id, audition: false)
        model.auditionSelected(original: false)

        #expect(model.acrossCutTask == nil && !model.previewingPlan)
        let played = try #require(requests.withLock { $0.last })
        #expect(!played.original)
        #expect(played.plan?.edits.first { $0.id == edit.id }?.isEnabled == true)
        #expect(played.startFrame == edit.startFrame - model.frame(1.5))
        #expect(played.endFrame == edit.endFrame + model.frame(1.5))
    }

    @Test func selectingReplayingAndPlayOriginalDoNotPreviewAnUnappliedEdit() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.autoPlayOnJump = true
        let model = try await loadedModel(dir, settings: settings)
        let edit = try addUnchecked(.filler, .track(0), 5, 7, to: model)
        let requests = try recordPlayback(model)
        defer { model.stop() }

        model.select(edit.id, audition: true)
        #expect(model.acrossCutTask == nil && !model.previewingPlan)
        try #require(requests.withLock { $0.count } == 1)
        model.replay(edit.id)
        #expect(model.acrossCutTask == nil && !model.previewingPlan)
        let played = requests.withLock { $0 }
        try #require(played.count == 2)
        for request in played {
            #expect(!request.original)
            #expect(request.plan?.edits.first { $0.id == edit.id }?.isEnabled == false, "the committed plan plays")
        }

        model.auditionSelected(original: true)
        #expect(model.acrossCutTask == nil && !model.previewingPlan)
        try #require(requests.withLock { $0.count } == 3)
        #expect(requests.withLock { $0.last }?.original == true)
    }

    @Test(arguments: [false, true])
    func playingFromTheTimelineReplacesAPreviewWithTheCommittedPlan(seeks: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, settings: AutoEditSettingsStore(defaults: freshDefaults()))
        let edit = try addUnchecked(.filler, .track(0), 5, 7, to: model)
        let requests = try recordPlayback(model)
        defer { model.stop() }
        model.select(edit.id, audition: false)
        model.auditionSelected(original: false)
        let pending = try #require(model.acrossCutTask)
        await pending.value
        try #require(model.previewingPlan && model.isPlaying)
        try #require(requests.withLock { $0.count } == 1)
        let preview = try #require(requests.withLock { $0.first })
        try #require(preview.endFrame != nil && preview.plan?.edits.first { $0.id == edit.id }?.isEnabled == true)

        if seeks { model.seek(to: 4.5) } else { model.play(from: 4.5) }

        #expect(!model.previewingPlan)
        #expect(model.isPlaying)
        try #require(requests.withLock { $0.count } == 2)
        let played = try #require(requests.withLock { $0.last })
        #expect(played.startFrame == model.frame(4.5))
        #expect(played.endFrame == nil)
        #expect(played.plan?.edits.first { $0.id == edit.id }?.isEnabled == false)
    }

    @Test func seekingTheTimelineCancelsAPendingPreview() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, settings: AutoEditSettingsStore(defaults: freshDefaults()))
        let edit = try addUnchecked(.filler, .track(0), 5, 7, to: model)
        let requests = try recordPlayback(model)
        defer { model.stop() }
        model.select(edit.id, audition: false)
        model.auditionSelected(original: false)
        let pending = try #require(model.acrossCutTask)
        try #require(!model.previewingPlan && !model.isPlaying && !pending.isCancelled)

        model.seek(to: 4.5)
        await pending.value

        #expect(pending.isCancelled)
        #expect(model.acrossCutTask == nil && !model.previewingPlan && !model.isPlaying)
        #expect(model.playhead == 4.5)
        #expect(requests.withLock { $0.isEmpty })
    }

    @Test(arguments: [false, true])
    func timeCutPreviewKeepsThePlayheadOnTheCommittedTimeline(finishes: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.auditionSeconds = 1.5
        let model = try await loadedModel(dir, settings: settings)
        let previousShowTightened = model.showTightened
        defer { model.showTightened = previousShowTightened }
        model.showTightened = false
        var plan = try #require(model.plan)
        plan.tightenCuts = [Cut(startFrame: model.frame(1), endFrame: model.frame(2))]
        model.editsChanged(plan, actionName: "Cut Pause")
        let edit = try addUnchecked(.filler, .both, 5, 7, to: model)
        let player = try #require(model.player)
        let requests = try recordPlayback(model)
        defer { model.stop() }
        model.select(edit.id, audition: false)
        model.auditionSelected(original: false)
        let pending = try #require(model.acrossCutTask)
        await pending.value
        try #require(model.collapsed && model.previewingPlan && player.isPlaying)
        let request = try #require(requests.withLock { $0.first })
        try #require(request.endFrame == model.frame(5.5))

        let sourceFrame = model.frame(8)
        player.seek(to: sourceFrame)
        try #require(player.outputPosition == model.frame(5))
        for _ in 0..<100 where model.frame(model.playhead) != sourceFrame { try await Task.sleep(for: .milliseconds(20)) }
        try #require(model.isPlaying && model.frame(model.playhead) == sourceFrame)
        #expect(model.displayPlayhead == 7)

        player.seek(to: model.frame(8.5))
        try #require(player.outputPosition == request.endFrame)
        if finishes {
            // The player has reached the scheduled end before the editor's next tick.
            player.pause()
            for _ in 0..<100 where model.isPlaying { try await Task.sleep(for: .milliseconds(20)) }
        } else {
            model.stop()
        }

        #expect(!model.previewingPlan && !model.isPlaying)
        #expect(model.frame(model.playhead) == model.frame(8.5))
        #expect(model.displayPlayhead == 7.5)
        #expect(player.outputPosition == model.frame(7.5))
    }

    @Test func applyingATimeCutAfterItsPreviewRemapsTheDisplayedPlayhead() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.auditionSeconds = 3
        let model = try await loadedModel(dir, settings: settings)
        let previousShowTightened = model.showTightened
        defer { model.showTightened = previousShowTightened }
        model.showTightened = false
        model.seek(to: 12)
        model.insertGap()
        let edit = try addUnchecked(.filler, .both, 5, 7, to: model)
        let player = try #require(model.player)
        let requests = try recordPlayback(model)
        defer { model.stop() }

        model.select(edit.id, audition: false)
        model.auditionSelected(original: false)
        let pending = try #require(model.acrossCutTask)
        await pending.value
        try #require(model.collapsed && model.previewingPlan && model.isPlaying)
        let request = try #require(requests.withLock { $0.first })
        let preview = try #require(request.plan)
        let sourceFrame = model.frame(10)
        player.seek(to: sourceFrame)
        try #require(player.outputPosition == request.endFrame && request.endFrame == model.frame(8))
        model.stop()

        try #require(!model.previewingPlan && !model.isPlaying)
        try #require(model.acrossCutTask == nil)
        try #require(model.frame(model.playhead) == sourceFrame)
        let cached = try #require(model.playheadOutput)
        try #require(cached.frame == sourceFrame && cached.source == model.playhead)
        try #require(preview.gapSegment(atOutput: cached.frame) != nil)

        model.toggle(edit.id)

        try #require(model.plan?.segments == preview.segments)
        #expect(model.frame(model.playhead) == sourceFrame)
        #expect(model.displayPlayhead == model.displayTime(model.playhead))
    }

    @Test func stoppingATimeCutPreviewKeepsThePlayheadInsideAnInsertedGap() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, settings: AutoEditSettingsStore(defaults: freshDefaults()))
        let previousShowTightened = model.showTightened
        defer { model.showTightened = previousShowTightened }
        model.showTightened = false
        var plan = try #require(model.plan)
        plan.gaps = [Gap(atFrame: model.frame(6), lengthFrames: model.frame(0.5))]
        model.editsChanged(plan, actionName: "Insert Room")
        let edit = try addUnchecked(.filler, .both, 5, 7, to: model)
        let player = try #require(model.player)
        let requests = try recordPlayback(model)
        defer { model.stop() }
        model.seek(to: 4)
        model.markSectionStart()
        try #require(model.sectionMarkStart == 4 && model.sectionMarkOutputFrame == nil)
        model.select(edit.id, audition: false)
        model.auditionSelected(original: false)
        let pending = try #require(model.acrossCutTask)
        await pending.value
        let request = try #require(requests.withLock { $0.first })
        let previewGap = try #require(request.plan?.gapSegment(atOutput: model.frame(5.25)))
        let committedGap = try #require(model.plan?.gapSegment(atOutput: model.frame(6.25)))
        try #require(model.collapsed && model.previewingPlan && model.isPlaying)
        try #require(previewGap.sourceStart == model.frame(7) && committedGap.sourceStart == model.frame(6))

        try player.play(fromOutput: model.frame(5.25), untilOutput: request.endFrame)
        try #require(player.position == previewGap.sourceStart && player.outputPosition == model.frame(5.25))
        model.stop()

        #expect(model.displayPlayhead == 6.25)
        #expect(model.frame(model.playhead) == model.frame(6))
        model.markSectionEnd()
        #expect(model.rangeSelection == .init(track: nil, start: 4, end: 6))
        model.togglePlay()
        #expect(requests.withLock { $0.last }?.startFrame == model.frame(6.25))
    }

    @Test(arguments: [false, true])
    func changingThePlanKeepsThePlayheadInsideTheSameRoom(previewing: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, settings: AutoEditSettingsStore(defaults: freshDefaults()))
        var plan = try #require(model.plan)
        let room = Gap(atFrame: model.frame(8), lengthFrames: model.frame(2))
        plan.gaps = [room]
        model.editsChanged(plan, actionName: "Insert Room")
        let edit = try addUnchecked(.filler, .both, 4, 5, to: model)
        let earlierCut = try addUnchecked(.filler, .both, 1, 2, to: model)
        _ = try recordPlayback(model)
        let player = try #require(model.player)
        defer { model.stop() }

        if previewing {
            model.auditionAcrossCut(edit.id)
            let pending = try #require(model.acrossCutTask)
            await pending.value
            try player.play(fromOutput: model.frame(8.5))
        } else {
            model.playOutput(from: 9.5, until: nil)
        }
        let before = model.frame(9.5)
        for _ in 0..<100 where model.playheadOutput?.frame != before { try await Task.sleep(for: .milliseconds(20)) }
        let previousShowTightened = model.showTightened
        defer { model.showTightened = previousShowTightened }
        model.showTightened = false
        try #require(model.collapsed && model.isPlaying && model.previewingPlan == previewing)
        try #require(model.playheadOutput?.frame == before && model.playhead == 8)
        try #require(model.plan?.gapSegment(atOutput: before)?.sourceStart == room.atFrame)

        model.toggle(earlierCut.id)

        try #require(model.plan?.gapSegment(atOutput: model.frame(8.5))?.outputStart == model.frame(7))
        #expect(!model.previewingPlan && model.isPlaying == !previewing)
        #expect(model.playhead == 8 && model.displayPlayhead == 8.5)
        if !previewing { #expect(player.outputPosition == model.frame(8.5)) }

        model.stop()
        model.setGapLength(room.id, seconds: 0.5)
        let lastRoomFrame = model.frame(7.5) - 1
        #expect(model.playheadOutput?.frame == lastRoomFrame)
        #expect(model.displayPlayhead == model.seconds(lastRoomFrame))
    }

    @Test(arguments: [false, true])
    func movingOrReplacingRoomClearsTheCachedPlayhead(moves: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, settings: AutoEditSettingsStore(defaults: freshDefaults()))
        var plan = try #require(model.plan)
        let room = Gap(atFrame: model.frame(5), lengthFrames: model.frame(1))
        plan.gaps = [room]
        plan.tightenCuts = [Cut(startFrame: model.frame(4), endFrame: model.frame(7))]
        model.editsChanged(plan, actionName: "Insert Room Inside Cut")
        let committed = try #require(model.plan)
        let output = model.frame(4.5)
        let segment = try #require(committed.gapSegment(atOutput: output))
        try #require(segment.sourceStart == model.frame(7))
        model.playhead = model.seconds(segment.sourceStart)
        model.playheadOutput = (output, model.playhead)

        var updated = committed
        let replacement = moves ? Gap(id: room.id, atFrame: model.frame(6), lengthFrames: room.lengthFrames)
            : Gap(atFrame: room.atFrame, lengthFrames: room.lengthFrames)
        updated.gaps = [replacement]
        updated.updateSegments()
        try #require(updated.gaps != committed.gaps && updated.segments == committed.segments)
        model.editsChanged(updated, actionName: "Change Room")

        #expect(model.playheadOutput == nil)
    }

    @Test(arguments: [false, true])
    func metadataUpdatesKeepTheActivePreview(transcriptFinishes: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, settings: AutoEditSettingsStore(defaults: freshDefaults()))
        let edit = try addUnchecked(.filler, .track(0), 5, 7, to: model)
        let committed = try #require(model.plan)
        try #require(committed.chapters.isEmpty && committed.edits.allSatisfy { $0.kind != .flaggedWord })
        let requests = try recordPlayback(model)
        let player = try #require(model.player)
        let installed = OSAllocatedUnfairLock(initialState: EditPlan?.none)
        player.setPlanUpdateObserver { plan in installed.withLock { $0 = plan } }
        defer { model.stop() }
        model.select(edit.id, audition: false)
        model.auditionSelected(original: false)
        let pending = try #require(model.acrossCutTask)
        await pending.value
        try #require(model.previewingPlan && model.isPlaying && player.isPlaying)
        let preview = try #require(installed.withLock { $0 })
        try #require(preview.mutes.contains { $0.track == 0 && $0.startFrame == edit.startFrame })
        try #require(player.position < edit.startFrame)

        if transcriptFinishes {
            model.flaggedWords.terms = [FlaggedTerm(term: "release")]
            model.useTranscriptForTesting(transcript())
            let flag = try #require(model.plan?.edits.first { $0.kind == .flaggedWord })
            try #require(!flag.isEnabled)
        } else {
            model.addChapterAtPlayhead()
            try #require(model.plan?.chapters.count == 1)
        }

        let updated = try #require(model.plan)
        try #require(updated.mutes == committed.mutes && updated.segments == committed.segments)
        #expect(model.previewingPlan && model.isPlaying && player.isPlaying)
        #expect(requests.withLock { $0.count } == 1)
        #expect(installed.withLock { $0 }?.mutes == preview.mutes)
        #expect(installed.withLock { $0 }?.edits.first { $0.id == edit.id }?.isEnabled == true)
        model.stop()
        let restored = try #require(installed.withLock { $0 })
        #expect(restored.edits == updated.edits && restored.chapters == updated.chapters)
    }

    @Test(arguments: [false, true])
    func applyingAnotherEditEndsThePreview(alreadyPlaying: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, settings: AutoEditSettingsStore(defaults: freshDefaults()))
        let edit = try addUnchecked(.filler, .track(0), 5, 7, to: model)
        let other = try addUnchecked(.filler, .both, 10, 11, to: model)
        let committed = try #require(model.plan)
        let requests = try recordPlayback(model)
        let player = try #require(model.player)
        let installed = OSAllocatedUnfairLock(initialState: EditPlan?.none)
        player.setPlanUpdateObserver { plan in installed.withLock { $0 = plan } }
        defer { model.stop() }
        model.select(edit.id, audition: false)
        model.auditionSelected(original: false)
        let pending = try #require(model.acrossCutTask)
        if alreadyPlaying {
            await pending.value
            try #require(model.previewingPlan && model.isPlaying && player.isPlaying)
        } else {
            try #require(!model.previewingPlan && !pending.isCancelled)
        }

        model.toggle(other.id)
        if !alreadyPlaying { #expect(pending.isCancelled) }
        await pending.value

        let updated = try #require(model.plan)
        try #require(updated.outputFrames < committed.outputFrames)
        #expect(!model.previewingPlan && !model.isPlaying && !player.isPlaying)
        #expect(requests.withLock { $0.count } == (alreadyPlaying ? 1 : 0))
        let restored = try #require(installed.withLock { $0 })
        #expect(restored.edits == updated.edits && restored.segments == updated.segments)
    }

    @Test func aPreviewStartupFailureReportsTheErrorAndRestoresThePlan() async throws {
        struct StartupFailure: LocalizedError {
            var errorDescription: String? { "Output unavailable" }
        }

        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, settings: AutoEditSettingsStore(defaults: freshDefaults()))
        let edit = try addUnchecked(.filler, .both, 5, 7, to: model)
        let committed = try #require(model.plan)
        let player = try #require(model.player)
        let installed = OSAllocatedUnfairLock(initialState: EditPlan?.none)
        player.setPlanUpdateObserver { plan in installed.withLock { $0 = plan } }
        let attempts = OSAllocatedUnfairLock(initialState: [EditPlayer.PlaybackRequest]())
        player.setPlaybackRequestObserver { request in
            attempts.withLock { $0.append(request) }
            throw StartupFailure()
        }
        model.playsAudio = true
        defer { model.stop() }
        try #require(model.playbackError == nil && !player.isPlaying)
        model.select(edit.id, audition: false)
        model.auditionSelected(original: false)
        let pending = try #require(model.acrossCutTask)
        await pending.value

        let attempted = try #require(attempts.withLock { $0.first }?.plan)
        try #require(attempted.outputFrames < committed.outputFrames)
        #expect(model.playbackError == "Playback failed: Output unavailable")
        #expect(!model.previewingPlan && !model.isPlaying && !player.isPlaying)
        let restored = try #require(installed.withLock { $0 })
        #expect(restored.segments == committed.segments)
        #expect(restored.edits.first { $0.id == edit.id }?.isEnabled == false)
        #if os(iOS)
        #expect(!model.allowsInterruptionResume)
        #endif
    }

    @Test(arguments: [false, true])
    func aSourcePlaybackStartupFailureStopsPlayback(throughModel: Bool) async throws {
        struct StartupFailure: LocalizedError {
            var errorDescription: String? { "Output unavailable" }
        }

        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, settings: AutoEditSettingsStore(defaults: freshDefaults()))
        let player = try #require(model.player)
        let requests = try recordPlayback(model)
        defer { model.stop() }
        model.play(from: 1)
        try #require(model.isPlaying && player.isPlaying && model.playbackError == nil)
        try #require(requests.withLock { $0.count } == 1)

        let attempts = OSAllocatedUnfairLock(initialState: [Int64]())
        player.setPlaybackRequestObserver { request in
            attempts.withLock { $0.append(request.startFrame) }
            throw StartupFailure()
        }
        let start = model.frame(5)
        if throughModel {
            model.play(from: 5)
            #expect(!model.isPlaying)
            #expect(model.playbackError == "Playback failed: Output unavailable")
        } else {
            #expect(throws: StartupFailure.self) { try player.play(from: start) }
        }
        #expect(attempts.withLock { $0 } == [start])
        #expect(!player.isPlaying)
    }

    @Test func aContentPreviewKeepsItsOwnContext() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.auditionSeconds = 1.5
        let model = try await loadedModel(dir, settings: settings)
        let edit = try addUnchecked(.contentTrim, .muteBoth, 5, 7, to: model)
        try #require(model.auditionContext != MultitrackEditorModel.acrossContext)
        let requests = try recordPlayback(model)
        defer { model.stop() }
        model.select(edit.id, audition: false)
        model.auditionSelected(original: false)
        let pending = try #require(model.acrossCutTask)
        await pending.value

        let played = try #require(requests.withLock { $0.last })
        let context = model.frame(MultitrackEditorModel.acrossContext)
        #expect(played.startFrame == edit.startFrame - context)
        #expect(played.endFrame == edit.endFrame + context)
    }

    @Test func nothingOnAsksForSettings() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.contentPass.longRestarts = false
        model.contentPass.sections = false
        model.detectContent()
        if case .failed(let m) = model.status { #expect(m.contains("Content")) } else { Issue.record("expected a hint") }
    }
}
