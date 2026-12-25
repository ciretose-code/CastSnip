//
//  MultitrackChapterTests.swift
//  CastSnipTests
//
//  Chapters in the multitrack editor: marks follow edits, review actions and undo,
//  and exported WAV markers come back as chapters on Mix & Finish. Nothing is written
//  to the review folder (savesReviews is off) and no audio plays (playsAudio is off).
//  User edits are refused while a pass runs, so the pass cannot overwrite them.
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Foundation
import os
import SwiftUI
import Testing
@_spi(Testing) import AutoEditKit
import AutoEditChapters
@testable import CastSnip

@MainActor
struct MultitrackChapterTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-chapters-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// An editor with two 20 s tone tracks loaded (no saved edit restored, nothing saved).
    private func loadedModel(_ dir: URL, settings: AutoEditSettingsStore? = nil,
                             chapterReviewStyle: MultitrackEditorModel.ChapterReviewStyle = .platformDefault) async throws -> (MultitrackEditorModel, UndoManager) {
        let rate = 8000.0
        let tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        let model = MultitrackEditorModel(settings: settings ?? .shared, chapterReviewStyle: chapterReviewStyle)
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

    private func freshDefaults() -> UserDefaults {
        let name = "MultitrackChapterTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func waitReady(_ model: MultitrackEditorModel) async throws {
        for _ in 0..<400 where model.status != .ready {
            if case .failed(let message) = model.status {
                Issue.record("failed: \(message)")
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
    }

    /// Compare every stored field of the plan.
    private func encoded(_ model: MultitrackEditorModel) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(try #require(model.plan))
    }

    private func suggestion(_ model: MultitrackEditorModel, at seconds: Double, keywords: String) -> ChapterMark {
        var m = model.plan!.placing(ChapterMark(anchorFrame: 0, keywords: keywords, status: .pending, score: 0.8, modelID: "test"),
                                    atOutput: model.frame(seconds))
        m.markProposed()
        return m
    }

    @Test(.timeLimit(.minutes(1))) func aChangeDuringAPassIsRefusedNotLost() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        model.undoManager = nil   // A pass registers undo outside an explicit group.
        model.playhead = 6
        model.removeSilence()
        try #require(model.isBusy)
        model.addChapterAtPlayhead()
        let chaptersWhileRunning = model.chapters.count
        #expect(chaptersWhileRunning == 0, "A chapter can't be added while a pass runs")
        try await waitReady(model)
        #expect(model.chapters.count == chaptersWhileRunning, "The pass preserves the chapter count")
        model.addChapterAtPlayhead()
        #expect(model.chapters.count == 1)

        model.tighten()
        try #require(model.isBusy)
        model.rangeSelection = .init(track: 0, start: 2, end: 3)
        model.addManual(cut: false)
        let editsWhileRunning = model.plan?.edits.count
        #expect(editsWhileRunning == 0, "A mute can't be added while a pass runs")
        #expect(model.rangeSelection != nil, "The selection stays so it can be muted once the pass is done")
        try await waitReady(model)
        #expect(model.plan?.edits.count == editsWhileRunning)
        model.addManual(cut: false)
        #expect(model.plan?.edits.count == 1)
        #expect(model.chapters.count == 1, "The chapter added after the first pass is kept")
    }

    @Test(.timeLimit(.minutes(1))) func importingTracksDuringAPassKeepsTheSession() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        model.undoManager = nil
        let tracks = model.trackURLs
        let replacement = Array(tracks.reversed())
        let session = try #require(model.session)
        let player = try #require(model.player)
        let before = try encoded(model)

        model.removeSilence()
        let passStatus = model.status
        try #require(model.isBusy)
        model.importTracks(replacement, restore: false)
        try #require(model.status == passStatus)
        #expect(model.trackURLs == tracks)
        #expect(try encoded(model) == before)

        try await waitReady(model)
        #expect(model.trackURLs == tracks)
        #expect(model.session === session)
        #expect(model.player === player)

        model.importTracks(replacement, restore: false)
        try await waitReady(model)
        #expect(model.trackURLs == replacement)
        #expect(model.session !== session)
    }

    @Test(.timeLimit(.minutes(1))) func aReviewSaveFailureKeepsThePassLocked() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        model.undoManager = nil
        model.playhead = 6
        model.addChapterAtPlayhead()
        let chapters = model.chapters
        let blockedFolder = dir.appendingPathComponent("NotADirectory")
        try Data().write(to: blockedFolder)
        model.reviewsFolder = blockedFolder
        model.savesReviews = true
        defer { model.savesReviews = false }

        model.tighten()
        let passStatus = model.status
        try #require(model.isBusy)
        model.saveReviewNow()
        #expect(model.status == passStatus)
        let failure = try #require(model.reviewSaveError)
        #expect(failure.hasPrefix("Could not save review labels:"))
        model.playhead = 12
        model.addChapterAtPlayhead()
        #expect(model.chapters == chapters)

        try await waitReady(model)
        #expect(model.reviewSaveError == failure)
        model.reviewsFolder = dir.appendingPathComponent("Reviews", isDirectory: true)
        model.saveReviewNow()
        #expect(model.reviewLogURL != nil)
        #expect(model.reviewSaveError == nil)
    }

    @Test(.timeLimit(.minutes(1))) func everyPlanEditIsRefusedWhileBusyAndWorksAfterwards() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        model.undoManager = nil
        let settings = AutoEditSettingsStore(defaults: freshDefaults())
        settings.autoPlayOnJump = false   // Judging steps forward without marking the next edit played.
        settings.settings = try #require(model.plan).settings
        model.settings = settings

        model.rangeSelection = .init(track: 0, start: 2, end: 3)
        model.addManual(cut: false)
        let edit = try #require(model.selectedEditID)
        model.rangeSelection = .init(track: 1, start: 8, end: 9)
        model.addManual(cut: false, kind: .restart)
        let content = try #require(model.selectedEditID)
        model.rangeSelection = .init(track: 0, start: 14, end: 15)
        model.moveSelection(toOutput: model.frame(16))
        let move = try #require(model.selectedMoveID)
        model.rangeSelection = nil
        model.playhead = 17
        model.insertGap()
        let gap = try #require(model.selectedGapID)
        model.addChapterSuggestions([suggestion(model, at: 4, keywords: "Bees")])
        let pending = try #require(model.chapters.first { $0.isDetected }?.id)
        model.playhead = 12
        model.addChapterAtPlayhead()
        let added = try #require(model.selectedChapterID)

        func destination() -> Int64 {
            let plan = model.plan!
            return plan.destination(plan.moves.first { $0.id == move }!)
        }

        func chapterFrame() -> Int64 {
            let plan = model.plan!
            return plan.outputFrame(of: plan.chapters.first { $0.id == added }!)
        }

        let actions: [(String, @MainActor () -> Void)] = [
            ("toggle", { model.toggle(edit) }),
            ("judge", { model.judge(edit, isFiller: true) }),
            ("type", { model.setKind(edit, .noise) }),
            ("nudge edit", { model.setBounds(edit, start: 2.2, commit: true) }),
            ("drag handle", {
                model.beginDrag()
                model.setBounds(edit, end: 3.3, commit: false)
                model.endDrag(edit)
            }),
            ("mark played", { model.markAuditioned(edit) }),
            ("time cut", { model.setContentCut(content, cut: true) }),
            ("mute", {
                model.rangeSelection = .init(track: 0, start: 5, end: 6)
                model.addManual(cut: false)
            }),
            ("missed filler", {
                model.rangeSelection = .init(track: 1, start: 5, end: 6)
                model.addManual(cut: false, kind: .filler)
            }),
            ("cut", {
                model.rangeSelection = .init(track: nil, start: 10, end: 10.5)
                model.addManual(cut: true)
            }),
            ("move selection", {
                model.rangeSelection = .init(track: 1, start: 6.5, end: 7)
                model.moveSelection(toOutput: model.frame(7.5))
            }),
            ("nudge clip", { model.setMoveDestination(move, toOutput: destination() + model.frame(0.1), commit: true) }),
            ("drag clip", {
                #expect(model.beginDrag() == !model.isBusy)
                model.setMoveDestination(move, toOutput: destination() + model.frame(0.1), commit: false)
                model.endMoveDrag()
            }),
            ("insert room", {
                model.rangeSelection = nil
                model.playhead = 18
                model.insertGap()
            }),
            ("room length", { model.setGapLength(gap, seconds: 1) }),
            ("rename chapter", { model.renameChapter(added, to: "Bees") }),
            ("chapter topic", { model.setTopic(added, to: nil) }),
            ("chapter link", { model.setChapterURL(added, to: "example.com/bees") }),
            ("chapter art", {
                model.setChapterArt(added, path: dir.appendingPathComponent("art.jpg").path, source: "file", imageURL: nil)
            }),
            ("hear chapter", { model.hearChapter(added) }),
            ("nudge chapter", { model.nudgeChapter(added, by: 0.5) }),
            ("drag chapter", {
                #expect(model.beginDrag() == !model.isBusy)
                model.moveChapter(added, toOutput: chapterFrame() + model.frame(1), commit: false)
                model.endChapterDrag(added)
            }),
            ("accept chapter", { model.acceptChapter(pending) }),
            ("reopen chapter", { model.reopenChapter(pending) }),
            ("toggle chapter", { model.toggleChapterAccepted(pending) }),
            ("reject chapter", { model.rejectChapter(pending) }),
            ("add chapter", {
                model.playhead = 6
                model.addChapterAtPlayhead()
            }),
            ("delete chapter", { model.deleteChapter(added) }),
            ("delete clip", { model.deleteMove(move) }),
            ("delete room", { model.deleteGap(gap) }),
            ("delete edit", { model.delete(edit) }),
        ]
        for (name, action) in actions {
            let before = try encoded(model)
            model.status = .busy("Removing silence…")
            action()
            #expect(try encoded(model) == before, "\(name) changed the plan while a pass was running")
            model.status = .ready
            action()
            #expect(try encoded(model) != before, "\(name) did nothing once the pass was done")
        }

        let before = try encoded(model)
        model.status = .busy("Removing silence…")
        settings.settings.levelTracks.toggle()
        model.applyLevelSettings()
        #expect(try encoded(model) == before)
        model.status = .ready
        model.applyLevelSettings()
        #expect(model.plan?.settings.levelTracks == settings.settings.levelTracks)
    }

    @Test(.timeLimit(.minutes(1))) func addChapterAtPlayheadIsUndoableAndFollowsCuts() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, undo) = try await loadedModel(dir)
        model.playhead = 12
        step(undo) { model.addChapterAtPlayhead() }
        let mark = try #require(model.selectedChapter)
        #expect(mark.status == .accepted && !mark.isDetected)
        #expect(abs(model.outputSeconds(mark) - 12) < 0.001)
        // a cut before it moves it earlier with the audio
        model.rangeSelection = .init(track: nil, start: 2, end: 5)
        step(undo) { model.addManual(cut: true) }
        #expect(abs(model.outputSeconds(model.chapters[0]) - 9) < 0.001)
        // undo the cut, then the chapter
        undo.undo()
        #expect(abs(model.outputSeconds(model.chapters[0]) - 12) < 0.001)
        undo.undo()
        #expect(model.chapters.isEmpty)
        undo.redo()
        #expect(model.chapters.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func reviewAcceptRejectStepAndRename() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, undo) = try await loadedModel(dir)
        step(undo) {
            model.addChapterSuggestions([suggestion(model, at: 4, keywords: "Bees, Hive"),
                                         suggestion(model, at: 10, keywords: "Mars"),
                                         suggestion(model, at: 16, keywords: "Cats")])
        }
        #expect(model.chapters.map(\.status) == [.pending, .pending, .pending])
        model.playhead = 0
        model.stepChapter(1)
        #expect(model.selectedChapter?.keywords == "Bees, Hive")
        step(undo) { model.renameChapter(model.selectedChapterID!, to: "  Bees  ") }
        #expect(model.selectedChapter?.title == "Bees")
        step(undo) { model.acceptChapter(model.selectedChapterID!) }   // then the next pending one
        #expect(model.chapters[0].status == .accepted)
        #expect(model.selectedChapter?.keywords == "Mars")
        step(undo) { model.rejectChapter(model.selectedChapterID!) }
        #expect(model.chapters[1].status == .rejected)
        #expect(model.selectedChapter?.keywords == "Cats")
        model.stepChapter(-1)
        #expect(model.selectedChapter?.keywords == "Mars")   // stepping visits decided ones too
        // export markers: Intro, then the accepted (named) chapter only
        #expect(model.plan!.chapterCues().map(\.title) == ["Intro", "Bees"])
        // undo the reject, then the accept
        undo.undo()
        #expect(model.chapters[1].status == .pending)
        undo.undo()
        #expect(model.chapters[0].status == .pending)
        // nudge moves it on the edited timeline and keeps the proposal for the label
        let id = model.chapters[0].id
        step(undo) { model.nudgeChapter(id, by: 0.5) }
        let moved = model.chapters.first { $0.id == id }!
        #expect(abs(model.outputSeconds(moved) - 4.5) < 0.001)
        #expect(model.plan!.proposedOutputFrame(of: moved) == model.frame(4))
        let record = ReviewLog(plan: model.plan!, app: "test", exported: false).chapters?.first { $0.id == id }
        #expect(record?.moved == true)
    }

    @Test(.timeLimit(.minutes(1))) func reRunKeepsDecisionsAndDropsNearbyDuplicates() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // undo is registered in groups, as AppKit does per event (an ungrouped registration
        // with groupsByEvent off raises inside UndoManager)
        let (model, undo) = try await loadedModel(dir)
        step(undo) { model.addChapterSuggestions([suggestion(model, at: 3, keywords: "A"), suggestion(model, at: 15, keywords: "B")]) }
        step(undo) { model.acceptChapter(model.chapters[0].id) }
        let merged = MultitrackEditorModel.merging([suggestion(model, at: 5, keywords: "near A"), suggestion(model, at: 14, keywords: "B2")],
                                                   into: model.plan!)
        // accepted "A" stays, "near A" is within 20 s of it and dropped, pending "B" is replaced
        #expect(merged.sortedChapters.map(\.keywords) == ["A"])
        step(undo) { model.clearChapters() }
        #expect(model.chapters.map(\.keywords) == ["A"])
    }

    /// The export writes accepted chapters as WAV markers; Mix & Finish reads them back as chapters.
    @Test(.timeLimit(.minutes(1))) func clickingTheCircleTogglesAcceptedAndProposed() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, undo) = try await loadedModel(dir)
        step(undo) { model.addChapterSuggestions([suggestion(model, at: 4, keywords: "Bees")]) }
        let id = model.chapters[0].id
        model.selectedChapterID = nil
        step(undo) { model.toggleChapterAccepted(id) }
        #expect(model.chapters[0].status == .accepted)
        #expect(model.selectedChapterID == nil)   // a click on the circle doesn't move the selection
        step(undo) { model.toggleChapterAccepted(id) }
        #expect(model.chapters[0].status == .pending)
        // a rejected suggestion can be brought back by clicking too
        step(undo) { model.rejectChapter(id) }
        #expect(model.chapters[0].status == .rejected)
        step(undo) { model.toggleChapterAccepted(id) }
        #expect(model.chapters[0].status == .accepted)
    }

    @Test(.timeLimit(.minutes(1))) func sidebarChapterTapsMoveThePlayheadWithoutStartingPlayback() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir, chapterReviewStyle: .sidebar)
        model.undoManager = nil
        let player = try #require(model.player)
        let requests = OSAllocatedUnfairLock(initialState: [EditPlayer.PlaybackRequest]())
        player.setPlaybackRequestObserver { request in requests.withLock { $0.append(request) } }
        model.playsAudio = true
        defer { model.stop() }

        // A cut makes the chapter's output start differ from its source anchor.
        model.rangeSelection = .init(track: nil, start: 2, end: 5)
        model.addManual(cut: true)
        let pending = suggestion(model, at: 4, keywords: "Bees")
        let accepted = suggestion(model, at: 12, keywords: "Mars")
        model.addChapterSuggestions([pending, accepted])
        model.toggleChapterAccepted(accepted.id)
        let plan = try #require(model.plan)
        let output = plan.outputFrame(of: pending)
        let source = plan.sourceFrame(ofOutput: output)
        try #require(output == model.frame(4) && source != output)
        try #require(model.chapters.first { $0.id == pending.id }?.status == .pending)
        try #require(model.chapters.first { $0.id == accepted.id }?.status == .accepted)

        model.selectChapter(accepted.id, audition: false)
        model.viewStart = 10
        model.viewDuration = 3
        model.seek(to: 14)
        model.rangeSelection = .init(track: nil, start: 12, end: 14)
        try #require(model.selectedChapterID == accepted.id && !model.isPlaying)
        try #require(model.displayTime(pending) < model.viewStart)
        try #require(model.rangeSelection != nil)
        try #require(requests.withLock { $0.isEmpty })

        model.tapChapterRow(pending.id)
        #expect(model.selectedChapterID == pending.id)
        #expect(model.rangeSelection == nil)
        #expect(!model.isPlaying && requests.withLock { $0.isEmpty })
        #expect(model.playhead == model.seconds(source))
        #expect(model.playheadOutput?.frame == output)
        #expect(model.displayTime(pending) >= model.viewStart && model.displayTime(pending) <= model.viewStart + model.viewDuration)

        // The selected row goes back to its start, and Play then starts there.
        model.seek(to: 14)
        try #require(model.selectedChapterID == pending.id && !model.isPlaying && model.playhead == 14)
        model.tapChapterRow(pending.id)
        #expect(!model.isPlaying && model.playhead == model.seconds(source))
        try #require(requests.withLock { $0.isEmpty })
        model.togglePlay()
        try #require(model.isPlaying && requests.withLock { $0.count } == 1)
        #expect(player.outputPosition == output)

        // Audio that is already playing carries on from the tapped chapter.
        player.seek(to: model.frame(13))
        try #require(model.isPlaying && model.selectedChapterID == pending.id && player.outputPosition != output)
        model.tapChapterRow(pending.id)
        #expect(model.isPlaying && player.outputPosition == output)
        #expect(model.playhead == model.seconds(source))

        model.tapChapterRow(accepted.id)
        #expect(model.isPlaying && model.selectedChapterID == accepted.id)
        #expect(player.outputPosition == plan.outputFrame(of: accepted))
        let played = requests.withLock { $0 }
        #expect(played.count == 3)
        #expect(played.dropFirst().map { $0.startFrame } == [output, plan.outputFrame(of: accepted)])
        #expect(played.dropFirst().allSatisfy { $0.endFrame == nil && !$0.original })

        model.stop()
        model.status = .busy("Finding chapters…")
        try #require(model.selectedChapterID == accepted.id && !model.isPlaying)
        model.tapChapterRow(pending.id)
        #expect(model.selectedChapterID == pending.id && !model.isPlaying)
        #expect(requests.withLock { $0.count } == played.count)
        model.togglePlay()
        try #require(model.isPlaying)
        model.tapChapterRow(accepted.id)
        #expect(model.isPlaying && player.outputPosition == plan.outputFrame(of: accepted))
        model.status = .ready
    }

    @Test(.timeLimit(.minutes(1))) func playStartsAtAChapterInsideRoomWithRemovedTimeShown() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir, chapterReviewStyle: .sidebar)
        model.undoManager = nil
        let player = try #require(model.player)
        let requests = OSAllocatedUnfairLock(initialState: [EditPlayer.PlaybackRequest]())
        player.setPlaybackRequestObserver { request in requests.withLock { $0.append(request) } }
        model.playsAudio = true
        defer { model.stop() }
        var plan = try #require(model.plan)
        plan.gaps = [Gap(atFrame: model.frame(3), lengthFrames: model.frame(2))]
        plan.updateSegments()
        let output = model.frame(4)
        let mark = plan.placing(ChapterMark(anchorFrame: 0, status: .accepted), atOutput: output)
        try #require(plan.outputFrame(of: mark) == output && plan.gapSegment(atOutput: output) != nil)
        plan.chapters.append(mark)
        model.editsChanged(plan, actionName: "Insert Room")
        let wasShowingRemovedTime = model.showTightened
        defer { model.showTightened = wasShowingRemovedTime }
        model.showTightened = true
        model.tapChapterRow(mark.id)
        let installed = try #require(model.plan)
        try #require(!model.collapsed && !model.isPlaying)
        try #require(installed.gapSegment(atOutput: output) != nil)
        try #require(model.playheadOutput?.frame == output)
        try #require(installed.outputFrame(ofSource: model.frame(model.playhead)) != output)
        model.togglePlay()
        try #require(model.isPlaying)
        #expect(requests.withLock { $0.last?.startFrame } == output)
    }

    @Test(.timeLimit(.minutes(1))) func sidebarChapterCheckboxChangesTheDecisionWithoutPlaying() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir, chapterReviewStyle: .sidebar)
        model.undoManager = nil
        let player = try #require(model.player)
        let requests = OSAllocatedUnfairLock(initialState: [EditPlayer.PlaybackRequest]())
        player.setPlaybackRequestObserver { request in requests.withLock { $0.append(request) } }
        model.playsAudio = true
        defer { model.stop() }
        let mark = suggestion(model, at: 4, keywords: "Bees")
        model.addChapterSuggestions([mark])
        try #require(model.selectedChapterID == nil && model.chapters.first?.status == .pending)
        model.tapChapterRow(mark.id)
        try #require(model.selectedChapterID == mark.id && !model.isPlaying)
        model.playFromChapter(mark.id)
        try #require(model.isPlaying && player.outputPosition == model.frame(4))
        player.seek(to: model.frame(6))
        try #require(player.outputPosition == model.frame(6) && requests.withLock { $0.count } == 1)
        let proposedRow = ChapterRow(mark: try #require(model.chapters.first), model: model)
        try #require(!proposedRow.acceptance.wrappedValue)
        proposedRow.acceptance.wrappedValue = true
        #expect(model.chapters.first?.status == .accepted)
        #expect(model.isPlaying && player.outputPosition == model.frame(6))
        #expect(requests.withLock { $0.count } == 1)
        model.stop()
        try #require(requests.withLock { $0.count } == 1)
        let acceptedRow = ChapterRow(mark: try #require(model.chapters.first), model: model)
        try #require(acceptedRow.acceptance.wrappedValue)
        acceptedRow.acceptance.wrappedValue = false
        #expect(model.chapters.first?.status == .pending)
        #expect(model.selectedChapterID == mark.id)
        #expect(!model.isPlaying && requests.withLock { $0.count } == 1)
        model.selectedChapterID = nil
        let unselectedRow = ChapterRow(mark: try #require(model.chapters.first), model: model)
        try #require(!unselectedRow.acceptance.wrappedValue && model.selectedChapterID == nil)
        unselectedRow.acceptance.wrappedValue = true
        #expect(model.chapters.first?.status == .accepted)
        #expect(model.selectedChapterID == nil)
        #expect(!model.isPlaying && requests.withLock { $0.count } == 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func sidebarChapterDecisionsAdvanceWithoutChangingPlayback(reject: Bool, playing: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir, chapterReviewStyle: .sidebar)
        model.undoManager = nil
        let player = try #require(model.player)
        let requests = OSAllocatedUnfairLock(initialState: [EditPlayer.PlaybackRequest]())
        player.setPlaybackRequestObserver { request in requests.withLock { $0.append(request) } }
        model.playsAudio = true
        defer { model.stop() }
        let first = suggestion(model, at: 4, keywords: "Bees")
        let next = suggestion(model, at: 12, keywords: "Mars")
        model.addChapterSuggestions([first, next])
        model.selectChapter(first.id, audition: false)
        if playing {
            model.playFromChapter(first.id)
            model.seek(to: 6)
            try #require(player.outputPosition == model.frame(6) && model.playhead == 6)
        }
        try #require(model.selectedChapterID == first.id && model.pendingChapterCount == 2)
        try #require(model.isPlaying == playing && requests.withLock { $0.count } == (playing ? 1 : 0))
        try #require(model.chapters.first { $0.id == next.id }?.auditioned == false)
        let position = player.outputPosition
        let playhead = model.playhead

        if reject { model.rejectChapter(first.id) } else { model.acceptChapter(first.id) }

        #expect(model.chapters.first { $0.id == first.id }?.status == (reject ? .rejected : .accepted))
        #expect(model.selectedChapterID == next.id)
        #expect(model.selectedChapter?.auditioned == false)
        #expect(model.isPlaying == playing && requests.withLock { $0.count } == (playing ? 1 : 0))
        if playing {
            #expect(player.outputPosition == position && model.playhead == playhead)
        } else {
            let plan = try #require(model.plan)
            let mark = try #require(model.selectedChapter)
            #expect(model.playheadOutput?.frame == plan.outputFrame(of: mark))
        }
    }

    @Test func selectionMovesTheInspectorBetweenEditsAndChapters() {
        let model = MultitrackEditorModel()
        #expect(model.inspectorTab == .edits)
        model.selectedChapterID = UUID()
        #expect(model.inspectorTab == .chapters)
        model.selectedEditID = UUID()
        #expect(model.inspectorTab == .edits)
    }

    @Test func selectionNeverLeavesTheNotesTab() {
        let model = MultitrackEditorModel()
        model.inspectorTab = .notes
        model.selectedChapterID = UUID()
        #expect(model.inspectorTab == .notes)
        model.selectedEditID = UUID()
        #expect(model.inspectorTab == .notes)
    }

    @Test(.timeLimit(.minutes(1))) func mixOffersReviewOnlyForPendingChapters() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        model.undoManager = nil
        model.addChapterSuggestions([suggestion(model, at: 4, keywords: "Bees"),
                                     suggestion(model, at: 10, keywords: "Mars"),
                                     suggestion(model, at: 16, keywords: "Cats")])
        model.rejectChapter(try #require(model.chapters.first { $0.keywords == "Mars" }?.id))
        try #require(model.pendingChapterCount == 2)
        try #require(!model.chapters.contains { $0.status == .accepted })
        model.inspectorTab = .edits
        var requests: [DialogRequest] = []
        var reviews = 0
        var mixes = 0
        func confirm() {
            model.confirmMixAndFinish(ask: { requests.append($0) }, showInspector: { reviews += 1 }, mix: { mixes += 1 })
        }
        confirm()
        try #require(requests.count == 1)
        #expect(requests[0].choices.map { $0.title } == ["Review Chapters", "Mix Without Chapters", "Cancel"])
        #expect(requests[0].message.contains("2 chapter suggestions"))
        #expect(mixes == 0)
        requests[0].answer(0)
        #expect(model.inspectorTab == .chapters)
        #expect(reviews == 1)
        #expect(mixes == 0)
        #expect(model.chapterFindRun == nil)
        #expect(model.pendingChapterCount == 2)

        model.toggleChapterAccepted(try #require(model.chapters.first { $0.status == .pending }?.id))
        try #require(model.chapters.contains { $0.status == .accepted })
        confirm()
        #expect(requests.count == 1)
        #expect(mixes == 1)
    }

    @Test func showsNotesPanelBridgesTheTab() {
        let model = MultitrackEditorModel()
        model.showsNotesPanel = true
        #expect(model.inspectorTab == .notes)
        model.showsNotesPanel = false
        #expect(model.inspectorTab == .edits)
    }

    @Test(.timeLimit(.minutes(1))) func acceptAllAcceptsOnlyPendingSuggestionsInOneUndoStep() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, undo) = try await loadedModel(dir)
        step(undo) {
            model.addChapterSuggestions([suggestion(model, at: 4, keywords: "Bees"),
                                         suggestion(model, at: 10, keywords: "Mars"),
                                         suggestion(model, at: 16, keywords: "Cats")])
        }
        model.playhead = 2
        step(undo) { model.addChapterAtPlayhead() }
        let rejected = try #require(model.chapters.first { $0.keywords == "Mars" }?.id)
        step(undo) { model.rejectChapter(rejected) }
        #expect(model.pendingChapterCount == 2)
        step(undo) { model.acceptAllPendingChapters() }
        #expect(model.pendingChapterCount == 0)
        #expect(model.chapters.first { $0.id == rejected }?.status == .rejected)
        #expect(model.chapters.filter { $0.status == .accepted }.count == 3)   // yours + two suggestions
        undo.undo()
        #expect(model.pendingChapterCount == 2)
        #expect(model.chapters.first { $0.id == rejected }?.status == .rejected)
    }

    @Test(.timeLimit(.minutes(1))) func acceptAllWithNothingPendingMakesNoUndoStep() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, undo) = try await loadedModel(dir)
        undo.removeAllActions()
        model.acceptAllPendingChapters()
        #expect(!undo.canUndo)
    }

    @Test(.timeLimit(.minutes(1))) func exportedMarkersOpenAsChapters() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("mix.wav")
        let rate = 8000.0
        try AutoEditSession.writeWAV([Float](repeating: 0.01, count: Int(rate * 30)), rate: rate, to: url,
                                     cues: [ChapterCue(frame: 0, title: "Intro"), ChapterCue(frame: 80_000, title: "Bees"),
                                            ChapterCue(frame: 160_000, title: "Mars & Café")])
        let chapters = try await AudioMarkerImporter.chapters(from: url, durationMillis: 30_000)
        #expect(chapters.map(\.title) == ["Intro", "Bees", "Mars & Café"])
        #expect(chapters.map(\.startTime) == [0, 10_000, 20_000])
        #expect(chapters.last?.endTime == 30_000)
    }

    @MainActor
    private struct ReturnFixture {
        let model: MultitrackEditorModel
        let undo: UndoManager
        let audio: AudioFile
        let mix: URL
        let sidecar: ChapterSidecar
        let defaults: UserDefaults
        let review: String
        let first: UUID
        let second: UUID

        func request(file: URL? = nil) throws -> MetadataChapterReturn {
            try #require(MetadataChapterReturn(audioFile: audio, file: file ?? mix, review: review, defaults: defaults))
        }
    }

    private func returnFixture(_ dir: URL, insideRoom: Bool = false, cutRoom: Bool = false) async throws -> ReturnFixture {
        let defaults = freshDefaults()
        let settings = AutoEditSettingsStore(defaults: defaults)
        settings.tightenOnExport = false
        let (model, undo) = try await loadedModel(dir, settings: settings)
        model.reviewsFolder = dir.appendingPathComponent("Reviews")
        var first = suggestion(model, at: 5, keywords: "First")
        first.title = "First"
        first.url = "https://example.com/original"
        first.urlEdited = false
        let second = suggestion(model, at: 12, keywords: "Second")
        let art = dir.appendingPathComponent("original.jpg")
        try #require(ID3Writer.jpegData(from: TestImage.solid(.blue, side: 8))).write(to: art)
        step(undo) {
            model.addChapterSuggestions([first, second])
            model.acceptAllPendingChapters()
            model.setChapterArt(first.id, path: art.path, source: "file", imageURL: nil)
            if insideRoom {
                model.playhead = 9
                model.rangeSelection = .init(track: nil, start: 9, end: 11)
                model.insertGap()
                if cutRoom {
                    model.rangeSelection = .init(track: nil, start: 8, end: 10)
                    model.addManual(cut: true)
                }
            }
        }
        model.savesReviews = true
        model.saveReviewNow()
        let review = try #require(model.reviewLogURL?.lastPathComponent)
        let mix = dir.appendingPathComponent("mix.wav")
        model.export(.mix(url: mix)) { _ in }
        try await waitReady(model)
        let sidecar = try ChapterSidecar.read(ChapterSidecar.url(forMix: mix))
        try #require(sidecar.timeline != nil)
        try #require(sidecar.chapters.map { $0.markID } == [nil, first.id, second.id])
        MixOrigin.record(file: mix, review: review, defaults: defaults)
        let audio = AudioFile()
        await audio.loadPodcast(from: mix, defaults: defaults)
        try #require(audio.chapterMetadataLoaded)
        try #require(audio.podcast.chapters.map { $0.title } == ["Intro", "First", "Second"])
        try #require(audio.podcast.chapters[1].sourceIdentity != nil)
        try #require(audio.podcast.chapters[1].image != nil)
        undo.removeAllActions()
        return ReturnFixture(model: model, undo: undo, audio: audio, mix: mix, sidecar: sidecar,
                             defaults: defaults, review: review, first: first.id, second: second.id)
    }

    enum MetadataChange: String, CaseIterable, Sendable {
        case title, link, art, move, add, delete, all
    }

    @Test(.timeLimit(.minutes(1)), arguments: MetadataChange.allCases)
    func metadataChangesReturnAsOneUndoStep(_ change: MetadataChange) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let model = f.model, undo = f.undo
        let before = model.chapters
        let original = try #require(before.first { $0.id == f.first })
        let first = f.audio.podcast.chapters[1]
        func includes(_ field: MetadataChange) -> Bool { change == field || change == .all }
        if includes(.title) { first.title = "Edited title" }
        if includes(.link) { first.url = "https://example.com/new" }
        if includes(.art) { first.image = TestImage.solid(.red, side: 8) }
        if includes(.move) { first.startTime = 8000 }
        if includes(.add) { f.audio.podcast.chapters.append(Chapter(title: "Added", startTime: 14_000)) }
        if includes(.delete) { f.audio.podcast.chapters.removeAll { $0.title == "Second" } }
        // Each selected field differs from the exported baseline.
        #expect(!undo.canUndo)
        if includes(.title) { try #require(first.title != original.title && original.titleSource != "typed") }
        if includes(.link) { try #require(first.url != original.url && original.urlEdited != true) }
        if includes(.art) {
            try #require(MetadataChapterBaseline.artDigest(first.image)
                != MetadataChapterBaseline.artDigest(original.artPath.flatMap { PlatformImage(contentsOfFile: $0) }))
        }
        if includes(.move) { try #require(model.outputSeconds(original) == 5 && first.startTime == 8000) }
        if includes(.add) { try #require(!before.contains { $0.title == "Added" }) }
        if includes(.delete) { try #require(before.contains { $0.id == f.second && $0.isDetected }) }

        model.returnChapters(try f.request(), artDirectory: dir.appendingPathComponent("Chosen"))
        let mark = try #require(model.chapters.first { $0.id == f.first })
        #expect(mark.title == (includes(.title) ? "Edited title" : original.title))
        #expect(mark.url == (includes(.link) ? "https://example.com/new" : original.url))
        #expect(abs(model.outputSeconds(mark) - (includes(.move) ? 8 : 5)) < 0.001)
        if includes(.title) { #expect(mark.titleSource == "typed") }
        if includes(.link) { #expect(mark.urlEdited == true) }
        if includes(.art) {
            let path = try #require(mark.artPath)
            #expect(path != original.artPath)
            #expect(PlatformImage(contentsOfFile: path) != nil)
            #expect(path.hasSuffix(".jpg"))
        } else { #expect(mark.artPath == original.artPath) }
        #expect(model.chapters.contains { $0.id == f.second } == !includes(.delete))
        if includes(.add) {
            let added = try #require(model.chapters.first { $0.title == "Added" })
            #expect(added.status == .accepted && !added.isDetected)
            #expect(abs(model.outputSeconds(added) - 14) < 0.001)
        }
        #expect(model.chapters.count == 2 + (includes(.add) ? 1 : 0) - (includes(.delete) ? 1 : 0))
        #expect(undo.undoActionName == "Chapter Changes from Metadata")
        #expect(model.lastAction?.contains("Chapter changes from metadata") == true)
        let saved = try ReviewLog.read(try #require(model.reviewLogURL))
        #expect(saved.restoredChapters() == model.chapters)
        undo.undo()
        #expect(model.chapters == before)
        #expect(!undo.canUndo)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func addedMetadataChapterFollowsTheSourceAfterAnotherCut(insideRoom: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir, insideRoom: insideRoom)
        let model = f.model
        let time: UInt32 = insideRoom ? 9250 : 10_000
        let original = try #require(f.sidecar.timeline)
        if insideRoom {
            try #require(original.segments.contains { $0.isGap && $0.sourceStart == model.frame(9) })
        }
        f.audio.podcast.chapters.append(Chapter(title: "Added", startTime: time))
        model.rangeSelection = .init(track: nil, start: 2, end: 4)
        step(f.undo) { model.addManual(cut: true) }
        try #require(model.plan?.outputFrames == original.outputFrames - model.frame(2))
        model.returnChapters(try f.request(), artDirectory: dir)
        let mark = try #require(model.chapters.first { $0.title == "Added" })
        #expect(mark.anchorFrame == model.frame(insideRoom ? 9 : 10))
        #expect(mark.offsetFrames == (insideRoom ? -model.frame(1.75) : 0))
        #expect(abs(model.outputSeconds(mark) - (Double(time) / 1000 - 2)) < 0.001)
    }

    @Test(.timeLimit(.minutes(1))) func addedChapterFollowsRoomDisplacedByAnUndoneCut() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir, insideRoom: true, cutRoom: true)
        let model = f.model
        let timeline = try #require(f.sidecar.timeline)
        let gap = try #require(model.plan?.gaps.first)
        let rendered = try #require(timeline.segments.first { $0.isGap })
        try #require(gap.atFrame == model.frame(9) && rendered.sourceStart == model.frame(10))
        try #require(rendered.outputStart == model.frame(8))
        let cut = try #require(model.plan?.edits.first)
        step(f.undo) { model.toggle(cut.id) }
        try #require(model.plan?.segments.first { $0.isGap }?.outputStart == model.frame(9))
        f.audio.podcast.chapters.append(Chapter(title: "In room", startTime: 8250))
        model.returnChapters(try f.request(), artDirectory: dir)
        let mark = try #require(model.chapters.first { $0.title == "In room" })
        #expect(mark.anchorFrame == gap.atFrame)
        #expect(model.outputSeconds(mark) == 9.25)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func metadataConflictsKeepTheChangesMadeInTheEdit(sameArtPath: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let model = f.model
        let first = f.audio.podcast.chapters[1]
        first.title = "Metadata title"
        first.url = "https://example.com/metadata"
        first.startTime = 8000
        first.image = TestImage.solid(.red, side: 8)
        let originalArt = try #require(f.model.chapters.first { $0.id == f.first }?.artPath)
        let editArt = sameArtPath ? URL(fileURLWithPath: originalArt) : dir.appendingPathComponent("edit.jpg")
        try #require(ID3Writer.jpegData(from: TestImage.solid(.green, side: 8))).write(to: editArt)
        step(f.undo) {
            model.renameChapter(f.first, to: "Edit title")
            model.setChapterURL(f.first, to: "https://example.com/edit")
            model.setChapterArt(f.first, path: editArt.path, source: "file", imageURL: nil)
            model.moveChapter(f.first, toOutput: model.frame(7), commit: true)
            model.renameChapter(f.second, to: "Edit second title")
        }
        let editMark = try #require(model.chapters.first { $0.id == f.first })
        try #require(editMark.title != first.title && editMark.url != first.url)
        try #require(f.sidecar.chapters[1].imageHash != ChapterSidecar.Entry.hashImage(at: editMark.artPath))
        try #require(model.outputSeconds(editMark) == 7 && first.startTime == 8000)
        f.audio.podcast.chapters[2].url = "https://example.com/second"
        model.returnChapters(try f.request(), artDirectory: dir)
        #expect(model.chapters.first { $0.id == f.first } == editMark)
        let second = try #require(model.chapters.first { $0.id == f.second })
        #expect(second.title == "Edit second title")
        #expect(second.url == "https://example.com/second")
        #expect(second.urlEdited == true)
        first.title = "Another metadata title"
        model.returnChapters(try f.request(), artDirectory: dir)
        #expect(model.chapters.first { $0.id == f.first } == editMark)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func legacyChapterArtSurvivesAReviewSaveAndCanBeReplaced(unchangedFirst: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let reviewURL = try #require(f.model.reviewLogURL)
        f.model.detachesOnClose = true
        try #require(f.model.close())
        var legacy = try ReviewLog.read(reviewURL)
        legacy.chapterArtSaved = nil
        for index in legacy.chapters!.indices {
            legacy.chapters?[index].artPath = nil
            legacy.chapters?[index].artSource = nil
            legacy.chapters?[index].artImageURL = nil
        }
        try legacy.write(to: reviewURL)
        let model = MultitrackEditorModel(settings: AutoEditSettingsStore(defaults: f.defaults))
        model.reviewsFolder = f.model.reviewsFolder
        model.playsAudio = false
        model.transcribesInBackground = false
        model.importTracks(f.model.trackURLs, restore: true)
        try await waitReady(model)
        let old = try #require(model.chapters.first { $0.id == f.first })
        let picture = try #require(f.sidecar.chapters[1].image)
        try #require(old.artPath == nil && f.audio.podcast.chapters[1].image != nil)
        if unchangedFirst {
            model.undoManager = f.undo
            f.undo.removeAllActions()
            let before = model.chapters
            model.returnChapters(try f.request(), artDirectory: dir)
            #expect(model.chapters == before)
            #expect(!f.undo.canUndo)
            let returned = try #require(MixOrigin.baseline(for: f.mix, sidecar: f.sidecar, defaults: f.defaults))
            try #require(returned.rows.first { $0.markID == f.first }?.editorArtUnknown == true)
            let snapshot = MixMetadataSnapshot(podcast: f.audio.podcast, previousSidecar: f.sidecar, returnedBaseline: returned)
            let remix = dir.appendingPathComponent("remix.wav")
            model.export(.mix(url: remix)) { _ in }
            try await waitReady(model)
            let sidecar = try ChapterSidecar.read(ChapterSidecar.url(forMix: remix))
            try #require(sidecar.chapters.first { $0.markID == f.first }?.image == nil)
            let audio = AudioFile()
            await audio.loadPodcast(from: remix, defaults: f.defaults)
            let chapter = try #require(audio.podcast.chapters.first { $0.title == "First" })
            try #require(chapter.image == nil)
            snapshot.apply(to: audio.podcast, newSidecar: sidecar)
            #expect(MetadataChapterBaseline.artDigest(chapter.image) == MetadataChapterBaseline.artDigest(f.audio.podcast.chapters[1].image))
            #expect(!f.undo.canUndo)
            model.saveReviewNow()
        }
        f.audio.podcast.chapters[1].title = "Returned title"
        model.returnChapters(try f.request(), artDirectory: dir)
        let saved = try ReviewLog.read(reviewURL)
        try #require(saved.chapterArtSaved == true)
        #expect(saved.restoredChapters().first { $0.id == f.first }?.artPath == picture)
        f.audio.podcast.chapters[1].image = TestImage.solid(.red, side: 8)
        model.returnChapters(try f.request(), artDirectory: dir.appendingPathComponent("Chosen"))
        let updated = try #require(model.chapters.first { $0.id == f.first })
        let newPicture = try #require(updated.artPath)
        #expect(newPicture != picture)
        #expect(ChapterSidecar.Entry.hashImage(at: newPicture) != ChapterSidecar.Entry.hashImage(at: picture))
        #expect(PlatformImage(contentsOfFile: newPicture) != nil)
    }

    @Test(.timeLimit(.minutes(1))) func unchangedAndRepeatedReturnsHaveNoUndoStepAndNewChangesStillArrive() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let model = f.model, undo = f.undo
        let initial = model.chapters
        try #require(MixOrigin.baseline(for: f.mix, sidecar: f.sidecar, defaults: f.defaults) == nil)
        model.returnChapters(try f.request(), artDirectory: dir)
        #expect(model.chapters == initial)
        #expect(!undo.canUndo)
        #expect(MixOrigin.baseline(for: f.mix, sidecar: f.sidecar, defaults: f.defaults)?.returned == true)

        let added = Chapter(title: "Added", startTime: 9000)
        f.audio.podcast.chapters.append(added)
        model.returnChapters(try f.request(), artDirectory: dir)
        let mark = try #require(model.chapters.first { $0.title == "Added" })
        try #require(model.chapters.count == 3)
        let after = model.chapters
        undo.removeAllActions()
        model.returnChapters(try f.request(), artDirectory: dir)
        #expect(model.chapters == after)
        #expect(!undo.canUndo)

        added.title = "Renamed after return"
        added.startTime = 10_000
        model.returnChapters(try f.request(), artDirectory: dir)
        let renamed = try #require(model.chapters.first { $0.id == mark.id })
        #expect(renamed.title == added.title)
        #expect(model.outputSeconds(renamed) == 10)
        #expect(model.chapters.count == 3)
        #expect(undo.canUndo)
    }

    @Test(.timeLimit(.minutes(1))) func addedUnlinkedChaptersCanTakeATopicLinkAndClearedLinksStayEdited() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let model = f.model
        let existing = f.audio.podcast.chapters[1]
        try #require(!existing.url.isEmpty)
        existing.url = ""
        f.audio.podcast.chapters.append(Chapter(title: "New", startTime: 9000))
        f.audio.podcast.chapters.append(Chapter(title: "With link", url: "https://example.com/custom", startTime: 10_000))
        model.returnChapters(try f.request(), artDirectory: dir)
        let added = try #require(model.chapters.first { $0.title == "New" })
        let supplied = try #require(model.chapters.first { $0.title == "With link" })
        let cleared = try #require(model.chapters.first { $0.id == f.first })
        try #require((added.url ?? "").isEmpty && (cleared.url ?? "").isEmpty)
        #expect(added.urlEdited != true)
        #expect(supplied.urlEdited == true && cleared.urlEdited == true)
        model.fetchesArticleTitlesOnAttach = false
        model.matchesTopicsAutomatically = false
        let notes = dir.appendingPathComponent("notes.md")
        try "# Notes\n\n## New topic\n- Chapter link: https://example.com/topic\n".write(to: notes, atomically: true, encoding: .utf8)
        try #require(model.attachNotes(from: notes))
        let topic = try #require(model.notes?.topics.first { !$0.links.isEmpty })
        let link = try #require(topic.links.first?.url)
        step(f.undo) {
            model.setTopic(added.id, to: topic.id)
            model.setTopic(cleared.id, to: topic.id)
            model.setTopic(supplied.id, to: topic.id)
        }
        #expect(model.chapters.first { $0.id == added.id }?.url == link)
        #expect(model.chapters.first { $0.id == cleared.id }?.url == "")
        #expect(model.chapters.first { $0.id == supplied.id }?.url == supplied.url)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["title", "link", "art"])
    func editedSyntheticIntroBecomesAChapterAtTheStart(_ field: String) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let intro = try #require(f.audio.podcast.chapters.first)
        try #require(intro.title == "Intro" && f.sidecar.chapters.first?.markID == nil)
        try #require(!f.model.chapters.contains { f.model.outputSeconds($0) == 0 })
        switch field {
        case "title": intro.title = "Opening"
        case "link": intro.url = "https://example.com/intro"
        default: intro.image = TestImage.solid(.red, side: 8)
        }
        f.model.returnChapters(try f.request(), artDirectory: dir)
        let mark = try #require(f.model.chapters.first)
        #expect(mark.status == .accepted && !mark.isDetected)
        #expect(f.model.outputSeconds(mark) == 0)
        #expect(mark.title == intro.title)
        #expect((mark.url ?? "") == intro.url)
        #expect((mark.urlEdited == true) == (field == "link"))
        #expect((mark.artPath != nil) == (field == "art"))
        #expect(f.model.chapters.count == 3)
    }

    @Test(.timeLimit(.minutes(1))) func generatedMP3IntroKeepsItsReturnedMarkAfterReload() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        step(f.undo) { f.model.moveChapter(f.first, toOutput: f.model.frame(0.5), commit: true) }
        let mix = dir.appendingPathComponent("short-intro.wav")
        f.model.export(.mix(url: mix)) { _ in }
        try await waitReady(f.model)
        let sidecar = try ChapterSidecar.read(ChapterSidecar.url(forMix: mix))
        try #require(sidecar.chapters.first?.start == 0.5)
        await f.audio.loadPodcast(from: mix, defaults: f.defaults)
        try #require(f.audio.podcast.chapters.first?.startTime == 500)
        let origin = try #require(MetadataChapterBaseline.forEncoding(f.audio, source: mix, defaults: f.defaults))
        let mp3 = try await PodcastEncoder.encode(from: mix, to: dir.appendingPathComponent("encoded.mp3"),
            using: .lameInProcess, tagging: f.audio.podcast, bitrateKbps: 64, channels: .mono, sampleRate: .hz44100)
        MixOrigin.carry(from: mix, to: mp3, defaults: f.defaults, chapters: origin)
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        let intro = try #require(f.audio.podcast.chapters.first)
        try #require(intro.startTime == 0 && intro.title == "Intro")
        try #require(f.audio.diskChapterSnapshot?.rows.contains { $0.start == 0 } == false)
        intro.title = "Opening"
        f.model.returnChapters(try f.request(file: mp3), artDirectory: dir)
        let mark = try #require(f.model.chapters.first { $0.title == "Opening" })
        try #require(f.model.outputSeconds(mark) == 0 && f.model.chapters.count == 3)
        f.audio.closeDocument()
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        let reloaded = try #require(f.audio.podcast.chapters.first)
        try #require(reloaded.title == "Intro" && reloaded.id != intro.id && reloaded.startTime == 0)
        reloaded.title = "New opening"
        f.model.returnChapters(try f.request(file: mp3), artDirectory: dir)
        #expect(f.model.chapters.first { $0.id == mark.id }?.title == "New opening")
        #expect(f.model.chapters.filter { f.model.outputSeconds($0) == 0 }.count == 1)
        #expect(f.model.chapters.count == 3)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func oldSidecarPlacesTimingChangesOnlyWithTheSameRenderedLength(lengthChanged: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let plan = try #require(f.model.plan)
        let old = ChapterSidecar(cues: plan.chapterCues(), sampleRate: plan.sampleRate)
        try old.write(to: ChapterSidecar.url(forMix: f.mix))
        await f.audio.loadPodcast(from: f.mix, defaults: f.defaults)
        try #require(try ChapterSidecar.read(ChapterSidecar.url(forMix: f.mix)).timeline == nil)
        if lengthChanged {
            f.model.rangeSelection = .init(track: nil, start: 2, end: 4)
            step(f.undo) { f.model.addManual(cut: true) }
        }
        let length = try #require(f.model.plan?.outputFrames)
        try #require((length != plan.outputFrames) == lengthChanged)
        let first = f.audio.podcast.chapters[1]
        first.title = "Renamed"
        first.url = "https://example.com/old"
        first.image = nil
        first.startTime = 8000
        f.audio.podcast.chapters.removeAll { $0.title == "Second" }
        f.audio.podcast.chapters.append(Chapter(title: "Added", startTime: 14_000))
        f.model.returnChapters(try f.request(), artDirectory: dir)
        let mark = try #require(f.model.chapters.first { $0.id == f.first })
        #expect(mark.title == "Renamed")
        #expect(mark.url == "https://example.com/old")
        #expect(mark.artPath == nil)
        #expect(f.model.chapters.contains { $0.id == f.second })
        #expect(f.model.lastAction?.contains("missing chapters kept") == true)
        #expect(f.model.outputSeconds(mark) == (lengthChanged ? 3 : 8))
        #expect(f.model.chapters.contains { $0.title == "Added" } == !lengthChanged)
        if lengthChanged { #expect(f.model.lastAction?.contains("2 could not be placed") == true) }
    }

    @Test(.timeLimit(.minutes(1))) func legacySubmillisecondChapterCanMoveAfterUnchangedReturn() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let frame = f.model.frame(5) + Int64(f.model.rate / 2000)
        step(f.undo) { f.model.moveChapter(f.first, toOutput: frame, commit: true) }
        let mix = dir.appendingPathComponent("legacy.wav")
        f.model.export(.mix(url: mix)) { _ in }
        try await waitReady(f.model)
        let plan = try #require(f.model.plan)
        let legacy = ChapterSidecar(cues: plan.chapterCues(), sampleRate: plan.sampleRate)
        try legacy.write(to: ChapterSidecar.url(forMix: mix))
        await f.audio.loadPodcast(from: mix, defaults: f.defaults)
        let chapter = try #require(f.audio.podcast.chapters.first { $0.title == "First" })
        let before = try #require(f.model.chapters.first { $0.id == f.first })
        try #require(legacy.editorChapters == nil && chapter.startTime == 5000)
        try #require(before.anchorFrame == frame && before.anchorFrame != f.model.frame(5))
        f.undo.removeAllActions()
        f.model.returnChapters(try f.request(file: mix), artDirectory: dir)
        #expect(!f.undo.canUndo)
        try #require(f.model.chapters.first { $0.id == f.first } == before)
        chapter.startTime = 8000
        f.model.returnChapters(try f.request(file: mix), artDirectory: dir)
        let moved = try #require(f.model.chapters.first { $0.id == f.first })
        #expect(f.model.outputSeconds(moved) == 8)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func encodedMP3ReturnsMovedAndRenamedChapters(explicitIdentity: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let first = f.audio.podcast.chapters[1]
        first.startTime = 8000
        if explicitIdentity { first.title = "Renamed before encoding" }
        let second = f.audio.podcast.chapters[2]
        second.title = "Renamed at same time"
        let identity = explicitIdentity ? MetadataChapterBaseline.forEncoding(f.audio, source: f.mix, defaults: f.defaults) : nil
        if explicitIdentity { try #require(identity != nil) }
        let mp3 = try await PodcastEncoder.encode(from: f.mix, to: dir.appendingPathComponent("encoded.mp3"),
            using: .lameInProcess, tagging: f.audio.podcast, bitrateKbps: 64, channels: .mono, sampleRate: .hz44100)
        MixOrigin.carry(from: f.mix, to: mp3, defaults: f.defaults, chapters: identity)
        try #require(MixOrigin.chapterSidecar(for: mp3, defaults: f.defaults)?.timeline == f.sidecar.timeline)
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        try #require(f.audio.chapterMetadataLoaded)
        try #require(f.audio.podcast.chapters.contains { $0.startTime == 8000 && $0.title == first.title })
        f.model.returnChapters(try f.request(file: mp3), artDirectory: dir)
        let moved = try #require(f.model.chapters.first { $0.id == f.first })
        #expect(moved.title == first.title)
        #expect(f.model.outputSeconds(moved) == 8)
        #expect(f.model.chapters.first { $0.id == f.second }?.title == second.title)
        #expect(f.model.chapters.count == 2)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["discard", "restore", "older"])
    func reopeningEncodedMP3DoesNotReverseReturnedChanges(_ draft: String) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let origin = try #require(MetadataChapterBaseline.forEncoding(f.audio, source: f.mix, defaults: f.defaults))
        let mp3 = try await PodcastEncoder.encode(from: f.mix, to: dir.appendingPathComponent("encoded.mp3"),
            using: .lameInProcess, tagging: f.audio.podcast, bitrateKbps: 64, channels: .mono, sampleRate: .hz44100)
        MixOrigin.carry(from: f.mix, to: mp3, defaults: f.defaults, chapters: origin)
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        let drafts = EditDrafts(folder: dir.appendingPathComponent("Drafts"), importedDirectory: dir, defaults: f.defaults)
        try #require(drafts.didLoad(f.audio, from: mp3) == .none)
        let first = try #require(f.audio.podcast.chapters.first { $0.title == "First" })
        if draft == "older" {
            first.title = "Earlier draft"
            f.audio.markAsModified()
            try #require(drafts.keep(f.audio, window: mp3) == .written)
        }
        first.title = "Returned title"
        f.audio.podcast.chapters.append(Chapter(title: "Added", startTime: 9000))
        f.audio.markAsModified()
        if draft == "restore" { try #require(drafts.keep(f.audio, window: mp3) == .written) }
        f.model.returnChapters(try f.request(file: mp3), artDirectory: dir)
        let added = try #require(f.model.chapters.first { $0.title == "Added" })
        try #require(f.model.chapters.first { $0.id == f.first }?.title == "Returned title")
        let after = f.model.chapters
        f.model.detachesOnClose = true
        try #require(f.model.close())
        let model = MultitrackEditorModel(settings: AutoEditSettingsStore(defaults: f.defaults))
        model.reviewsFolder = f.model.reviewsFolder
        model.playsAudio = false
        model.transcribesInBackground = false
        model.undoManager = f.undo
        model.importTracks(f.model.trackURLs, restore: true)
        try await waitReady(model)
        try #require(model.chapters == after)
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        try #require(f.audio.podcast.chapters.contains { $0.title == "First" })
        try #require(!f.audio.podcast.chapters.contains { $0.title == "Added" })
        if draft != "discard" { try #require(drafts.didLoad(f.audio, from: mp3) == .applied) }
        if draft == "older" {
            #expect(MetadataChapterReturn(audioFile: f.audio, file: mp3, review: f.review, defaults: f.defaults) == nil)
            return
        }
        model.returnChapters(try f.request(file: mp3), artDirectory: dir)
        #expect(model.chapters == after)
        #expect(!f.undo.canUndo)
        let reloaded = try #require(f.audio.podcast.chapters.first { $0.startTime == 5000 })
        reloaded.title = "Changed again"
        model.returnChapters(try f.request(file: mp3), artDirectory: dir)
        #expect(model.chapters.first { $0.id == f.first }?.title == "Changed again")
        #expect(model.chapters.contains { $0.id == added.id })
        let beforeSave = model.chapters
        try f.audio.save(to: mp3, defaults: f.defaults)
        try #require(MixOrigin.review(for: mp3, defaults: f.defaults) == f.review)
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        model.returnChapters(try f.request(file: mp3), artDirectory: dir)
        #expect(model.chapters == beforeSave)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func incompleteWAVReadDoesNotBecomeChapterDeletionsWhenEncoded(partial: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let plan = try #require(f.model.plan)
        let cues = partial ? Array(plan.chapterCues().prefix(2)) : []
        try FileManager.default.removeItem(at: f.mix)
        try AutoEditSession.writeWAV([Float](repeating: 0, count: Int(plan.outputFrames)),
                                     rate: plan.sampleRate, to: f.mix, cues: cues)
        MixOrigin.recordRenderedMix(file: f.mix, review: f.review, sidecar: f.sidecar, defaults: f.defaults)
        await f.audio.loadPodcast(from: f.mix, defaults: f.defaults)
        try #require(f.audio.podcast.file != nil && !f.audio.chapterReadComplete)
        try #require(f.audio.podcast.chapters.count < f.sidecar.chapters.count)
        try #require(f.model.chapters.contains { $0.id == f.second })
        if partial {
            try #require(f.audio.podcast.chapters.sorted().map { $0.title } == ["Intro", "First"])
            let first = try #require(f.audio.podcast.chapters.first { $0.title == "First" })
            first.title = "Renamed"
            let request = try f.request()
            #expect(!request.canDeleteChapters)
            f.model.returnChapters(request, artDirectory: dir)
            #expect(f.model.chapters.first { $0.id == f.first }?.title == "Renamed")
            #expect(f.model.chapters.contains { $0.id == f.second })
            #expect(f.model.lastAction?.contains("missing chapters kept") == true)
        } else {
            #expect(!f.audio.chapterMetadataLoaded)
        }
        let origin = MetadataChapterBaseline.forEncoding(f.audio, source: f.mix, defaults: f.defaults)
        #expect(origin == nil)
        let mp3 = try await PodcastEncoder.encode(from: f.mix, to: dir.appendingPathComponent("encoded.mp3"),
            using: .lameInProcess, tagging: f.audio.podcast, bitrateKbps: 64, channels: .mono, sampleRate: .hz44100)
        MixOrigin.carry(from: f.mix, to: mp3, defaults: f.defaults, chapters: origin, includesChapters: origin != nil)
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        try #require(f.audio.podcast.file != nil)
        #expect(MixOrigin.review(for: mp3, defaults: f.defaults) == f.review)
        #expect(MixOrigin.chapterSidecar(for: mp3, defaults: f.defaults) == nil)
        #expect(MetadataChapterReturn(audioFile: f.audio, file: mp3, review: f.review, defaults: f.defaults) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func savingIncompleteMP3KeepsChapterReconciliationDisabled() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let origin = try #require(MetadataChapterBaseline.forEncoding(f.audio, source: f.mix, defaults: f.defaults))
        let mp3 = try await PodcastEncoder.encode(from: f.mix, to: dir.appendingPathComponent("encoded.mp3"),
            using: .lameInProcess, tagging: f.audio.podcast, bitrateKbps: 64, channels: .mono, sampleRate: .hz44100)
        MixOrigin.carry(from: f.mix, to: mp3, defaults: f.defaults, chapters: origin)
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        try #require(f.audio.chapterMetadataLoaded)
        try #require(MixOrigin.chapterSidecar(for: mp3, defaults: f.defaults) != nil)
        f.audio.invalidateChapterMetadataRead()
        f.audio.podcast.chapters.removeAll()
        try f.audio.save(to: mp3, defaults: f.defaults)
        #expect(MixOrigin.review(for: mp3, defaults: f.defaults) == f.review)
        #expect(MixOrigin.chapterSidecar(for: mp3, defaults: f.defaults) == nil)
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        #expect(MetadataChapterReturn(audioFile: f.audio, file: mp3, review: f.review, defaults: f.defaults) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func replacingEncodedMP3CannotReturnChaptersToItsPreviousEdit() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let origin = try #require(MetadataChapterBaseline.forEncoding(f.audio, source: f.mix, defaults: f.defaults))
        let mp3 = try await PodcastEncoder.encode(from: f.mix, to: dir.appendingPathComponent("encoded.mp3"),
            using: .lameInProcess, tagging: f.audio.podcast, bitrateKbps: 64, channels: .mono, sampleRate: .hz44100)
        MixOrigin.carry(from: f.mix, to: mp3, defaults: f.defaults, chapters: origin)
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        f.model.returnChapters(try f.request(file: mp3), artDirectory: dir)
        let before = f.model.chapters
        try #require(MixOrigin.baseline(for: mp3, sidecar: f.sidecar, defaults: f.defaults)?.returned == true)
        let request = try f.request(file: mp3)
        let reviewURL = try #require(f.model.reviewLogURL)
        let saved = MultitrackEditorModel.SavedEdit(url: reviewURL, log: try ReviewLog.read(reviewURL))
        try #require(MixOrigin.savedEdit(for: mp3, in: [saved], defaults: f.defaults)?.url == reviewURL)
        let unrelated = dir.appendingPathComponent("unrelated.wav")
        let plan = try #require(f.model.plan)
        try AutoEditSession.writeWAV([Float](repeating: 0, count: Int(plan.outputFrames)),
                                     rate: plan.sampleRate, to: unrelated)
        let replacement = try await PodcastEncoder.encode(from: unrelated, to: mp3,
            using: .lameInProcess, bitrateKbps: 64, channels: .mono, sampleRate: .hz44100)
        try #require(replacement == mp3)
        try #require(MixOrigin.FileIdentity(mp3) != f.audio.loadedFileIdentity)
        #expect(!request.isCurrent)
        #expect(MixOrigin.review(for: mp3, defaults: f.defaults) == nil)
        MixOrigin.carry(from: unrelated, to: mp3, defaults: f.defaults)
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        try #require(f.audio.podcast.file != nil)
        #expect(MixOrigin.review(for: mp3, defaults: f.defaults) == nil)
        #expect(MixOrigin.chapterSidecar(for: mp3, defaults: f.defaults) == nil)
        #expect(MixOrigin.baseline(for: mp3, sidecar: f.sidecar, defaults: f.defaults) == nil)
        #expect(MixOrigin.persistedBaseline(for: mp3, sidecar: f.sidecar, defaults: f.defaults) == nil)
        #expect(MixOrigin.savedEdit(for: mp3, in: [saved], defaults: f.defaults) == nil)
        #expect(MetadataChapterReturn(audioFile: f.audio, file: mp3, review: f.review, defaults: f.defaults) == nil)
        f.model.returnChapters(request, artDirectory: dir)
        #expect(f.model.chapters == before)
    }

    private func missingLastCHAP(in original: Data) throws -> Data {
        let frames = try ID3Parser.readFrames(from: original)
        let toc = try #require(frames.first { $0.name == "CTOC" })
        try #require(ID3Parser.ctocChildIDs(from: toc.body).count == 3)
        let lastChapter = try #require(frames.lastIndex { $0.name == "CHAP" })
        var body = Data()
        for (index, frame) in frames.enumerated() where index != lastChapter {
            body.append(contentsOf: frame.name.utf8)
            body.append(contentsOf: ID3Parser.uint32Bytes(UInt32(frame.body.count)))
            body.append(contentsOf: [0, 0])
            body.append(frame.body)
        }
        var tag = Data([0x49, 0x44, 0x33, 3, 0, 0])
        tag.append(contentsOf: ID3Parser.synchsafeBytes(UInt32(body.count)))
        tag.append(body)
        return tag + ID3Writer.mpegAudioPayload(from: original)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func legacyMP3KeepsMissingChapters(partialTOC: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let mp3 = try await PodcastEncoder.encode(from: f.mix, to: f.mix.deletingPathExtension().appendingPathExtension("mp3"),
            using: .lameInProcess, tagging: f.audio.podcast, bitrateKbps: 64, channels: .mono, sampleRate: .hz44100)
        var origins = f.defaults.dictionary(forKey: MixOrigin.key) as? [String: String] ?? [:]
        origins[mp3.standardizedFileURL.path] = f.review
        f.defaults.set(origins, forKey: MixOrigin.key)
        let originalIdentity = try #require(MixOrigin.FileIdentity(mp3))
        let original = try Data(contentsOf: mp3)
        if partialTOC {
            // Retain the original table of contents, but remove its last referenced chapter frame.
            try missingLastCHAP(in: original).write(to: mp3, options: .atomic)
            let incompleteFrames = try ID3Parser.readFrames(from: Data(contentsOf: mp3))
            let remainingTOC = try #require(incompleteFrames.first { $0.name == "CTOC" })
            try #require(ID3Parser.ctocChildIDs(from: remainingTOC.body).count == 3)
            try #require(incompleteFrames.filter { $0.name == "CHAP" }.count == 2)
        } else {
            // The replacement has a valid table of contents for its own smaller chapter list.
            f.audio.podcast.chapters.removeAll { $0.title == "Second" }
            try ID3Writer.taggedMP3(from: original, podcast: f.audio.podcast).write(to: mp3, options: .atomic)
        }
        try #require(MixOrigin.FileIdentity(mp3) != originalIdentity)
        try #require(MixOrigin.persistedBaseline(for: mp3, sidecar: f.sidecar, defaults: f.defaults) == nil)
        try #require(MixOrigin.chapterSidecar(for: mp3, defaults: f.defaults) == f.sidecar)
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        try #require(f.audio.podcast.chapters.sorted().map { $0.title } == ["Intro", "First"])
        #expect(f.audio.chapterReadComplete == !partialTOC)
        try #require(f.model.chapters.contains { $0.id == f.second })
        let matched = try #require(f.audio.podcast.chapters.first { $0.title == "First" })
        matched.title = "Renamed"
        let request = try f.request(file: mp3)
        #expect(!request.canDeleteChapters)
        f.model.returnChapters(request, artDirectory: dir)
        #expect(f.model.chapters.first { $0.id == f.first }?.title == "Renamed")
        #expect(f.model.chapters.contains { $0.id == f.second })
        #expect(f.model.lastAction?.contains("missing chapters kept") == true)
        // A save of this association still cannot establish that the missing chapters were deleted.
        try f.audio.save(to: mp3, defaults: f.defaults)
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        let first = try #require(f.audio.podcast.chapters.first { $0.title == "Renamed" })
        f.audio.podcast.chapters.removeAll { $0.id == first.id }
        f.model.returnChapters(try f.request(file: mp3), artDirectory: dir)
        #expect(f.model.chapters.contains { $0.id == f.first })
        #expect(f.model.chapters.contains { $0.id == f.second })
    }

    @Test(.timeLimit(.minutes(1))) func unreadMP3ChapterKeepsItsAssociationAfterReturn() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let origin = try #require(MetadataChapterBaseline.forEncoding(f.audio, source: f.mix, defaults: f.defaults))
        let mp3 = try await PodcastEncoder.encode(from: f.mix, to: dir.appendingPathComponent("encoded.mp3"),
            using: .lameInProcess, tagging: f.audio.podcast, bitrateKbps: 64, channels: .mono, sampleRate: .hz44100)
        let full = try Data(contentsOf: mp3)
        try missingLastCHAP(in: full).write(to: mp3, options: .atomic)
        MixOrigin.carry(from: f.mix, to: mp3, defaults: f.defaults, chapters: origin)
        try #require(MixOrigin.canDeleteChapters(for: mp3, sidecar: f.sidecar, complete: true, defaults: f.defaults))
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        try #require(f.audio.podcast.chapters.sorted().map { $0.title } == ["Intro", "First"])
        try #require(!f.audio.chapterReadComplete)
        try #require(f.audio.diskChapterSnapshot?.rows.count == 2)
        let before = try #require(f.model.chapters.first { $0.id == f.second })
        let first = try #require(f.audio.podcast.chapters.first { $0.title == "First" })
        first.title = "Renamed"
        f.model.returnChapters(try f.request(file: mp3), artDirectory: dir)
        #expect(f.model.chapters.first { $0.id == f.first }?.title == "Renamed")
        let persisted = try #require(MixOrigin.persistedBaseline(for: mp3, sidecar: f.sidecar, defaults: f.defaults))
        #expect(persisted.rows.contains { $0.title == "Second" && $0.markID == f.second })
        #expect(persisted.rows.contains { $0.title == "First" && $0.markID == f.first })
        #expect(f.audio.diskChapterSnapshot?.rows.count == 2)
        f.audio.closeDocument()
        // Restore the temporarily unavailable frame and retain the recorded associations.
        try full.write(to: mp3, options: .atomic)
        MixOrigin.record(file: mp3, review: f.review, defaults: f.defaults)
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        try #require(f.audio.podcast.chapters.sorted().map { $0.title } == ["Intro", "First", "Second"])
        try #require(f.audio.chapterReadComplete)
        f.model.returnChapters(try f.request(file: mp3), artDirectory: dir)
        #expect(f.model.chapters.count == 2)
        #expect(f.model.chapters.first { $0.id == f.second } == before)
        #expect(f.model.chapters.first { $0.id == f.first }?.title == "Renamed")
    }

    @Test(.timeLimit(.minutes(1))) func pendingMP3ReturnSurvivesInPlaceSave() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let origin = try #require(MetadataChapterBaseline.forEncoding(f.audio, source: f.mix, defaults: f.defaults))
        let mp3 = try await PodcastEncoder.encode(from: f.mix, to: dir.appendingPathComponent("encoded.mp3"),
            using: .lameInProcess, tagging: f.audio.podcast, bitrateKbps: 64, channels: .mono, sampleRate: .hz44100)
        MixOrigin.carry(from: f.mix, to: mp3, defaults: f.defaults, chapters: origin)
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        let first = try #require(f.audio.podcast.chapters.first { $0.title == "First" })
        first.title = "Saved while restoring"
        f.audio.podcast.chapters.removeAll { $0.title == "Second" }
        let request = try f.request(file: mp3)
        try #require(request.isCurrent && request.canDeleteChapters)
        try #require(f.model.chapters.contains { $0.id == f.second })
        let identity = try #require(f.audio.loadedFileIdentity)
        try f.audio.save(to: mp3, defaults: f.defaults)
        try #require(f.audio.loadedFileIdentity != identity)
        #expect(request.isCurrent)
        f.model.returnChapters(request, artDirectory: dir)
        #expect(f.model.chapters.first { $0.id == f.first }?.title == "Saved while restoring")
        #expect(!f.model.chapters.contains { $0.id == f.second })
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        #expect(!request.isCurrent)
    }

    @Test(.timeLimit(.minutes(1))) func pendingLegacyMP3ReturnSurvivesInPlaceSave() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let mp3 = try await PodcastEncoder.encode(from: f.mix, to: dir.appendingPathComponent("encoded.mp3"),
            using: .lameInProcess, tagging: f.audio.podcast, bitrateKbps: 64, channels: .mono, sampleRate: .hz44100)
        let plan = try #require(f.model.plan)
        let legacy = ChapterSidecar(cues: plan.chapterCues(), sampleRate: plan.sampleRate)
        try legacy.write(to: ChapterSidecar.url(forMix: mp3))
        MixOrigin.record(file: mp3, review: f.review, defaults: f.defaults)
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        let request = try f.request(file: mp3)
        try #require(request.sidecar.timeline == nil && request.sidecar.mixDuration == nil)
        try #require(request.isCurrent && !request.canDeleteChapters)
        let first = try #require(f.audio.podcast.chapters.first { $0.title == "First" })
        first.title = "Saved while restoring"
        let identity = try #require(f.audio.loadedFileIdentity)
        try f.audio.save(to: mp3, defaults: f.defaults)
        let savedSidecar = try #require(MixOrigin.chapterSidecar(for: mp3, defaults: f.defaults))
        try #require(savedSidecar.mixDuration != nil && savedSidecar != legacy)
        try #require(f.audio.loadedFileIdentity != identity)
        #expect(request.isCurrent)
        #expect(request.sidecar == savedSidecar)
        f.model.returnChapters(request, artDirectory: dir)
        #expect(f.model.chapters.first { $0.id == f.first }?.title == "Saved while restoring")
        #expect(MixOrigin.baseline(for: mp3, sidecar: savedSidecar, defaults: f.defaults)?.returned == true)
    }

    @Test(.timeLimit(.minutes(1))) func retriedChapterReturnUsesElementIDsFromInPlaceSave() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let origin = try #require(MetadataChapterBaseline.forEncoding(f.audio, source: f.mix, defaults: f.defaults))
        let mp3 = try await PodcastEncoder.encode(from: f.mix, to: dir.appendingPathComponent("encoded.mp3"),
            using: .lameInProcess, tagging: f.audio.podcast, bitrateKbps: 64, channels: .mono, sampleRate: .hz44100)
        MixOrigin.carry(from: f.mix, to: mp3, defaults: f.defaults, chapters: origin)
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        f.audio.podcast.chapters.append(Chapter(title: "Inserted", startTime: 2000))
        f.model.returnChapters(try f.request(file: mp3), artDirectory: dir)
        let inserted = try #require(f.model.chapters.first { $0.title == "Inserted" })
        try f.audio.save(to: mp3, defaults: f.defaults)
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        try #require(f.audio.podcast.chapters.sorted().map { $0.title } == ["Intro", "Inserted", "First", "Second"])
        let request = try f.request(file: mp3)
        try #require(request.canDeleteChapters)
        let first = try #require(f.audio.podcast.chapters.first { $0.title == "First" })
        let second = try #require(f.audio.podcast.chapters.first { $0.title == "Second" })
        let previousFirstID = try #require(first.sourceIdentity)
        f.audio.podcast.chapters.removeAll { $0.title == "Inserted" }
        f.audio.podcast.chapters.sort()
        let reviews = f.model.reviewsFolder
        let blocked = dir.appendingPathComponent("NotADirectory")
        try Data().write(to: blocked)
        f.model.reviewsFolder = blocked
        f.model.returnChapters(request, artDirectory: dir)
        try #require(f.model.reviewSaveError != nil)
        try #require(!f.model.chapters.contains { $0.id == inserted.id })
        try f.audio.save(to: mp3, defaults: f.defaults)
        try #require(second.sourceIdentity == previousFirstID && first.sourceIdentity != previousFirstID)
        try #require(request.isCurrent)
        f.model.reviewsFolder = reviews
        f.model.saveReviewNow()
        try #require(f.model.reviewSaveError == nil)
        let persisted = try #require(MixOrigin.persistedBaseline(for: mp3, sidecar: f.sidecar, defaults: f.defaults))
        #expect(persisted.rows.first { $0.identity == second.sourceIdentity }?.markID == f.second)
        #expect(f.audio.loadedChapterBaseline?.rows.first { $0.id == second.id }?.identity == second.sourceIdentity)
        await f.audio.loadPodcast(from: mp3, defaults: f.defaults)
        let reloadedRequest = try f.request(file: mp3)
        try #require(reloadedRequest.canDeleteChapters)
        f.audio.podcast.chapters.removeAll { $0.title == "Second" }
        f.model.returnChapters(reloadedRequest, artDirectory: dir)
        #expect(f.model.chapters.contains { $0.id == f.first })
        #expect(!f.model.chapters.contains { $0.id == f.second })
    }

    @Test func persistedChapterAssociationsPreferDocumentUUIDsToElementIDs() throws {
        let sidecar = ChapterSidecar(cues: [], sampleRate: 1000)
        var returned = MetadataChapterBaseline(sidecar: sidecar, mp3: true)
        let first = MetadataChapterBaseline.Row(id: UUID(), identity: .elementID("chp2"),
            start: 5000, title: "First", url: "", markID: UUID(), synthetic: false)
        let second = MetadataChapterBaseline.Row(id: UUID(), identity: .elementID("chp3"),
            start: 12000, title: "Second", url: "", markID: UUID(), synthetic: false)
        returned.rows = [first, second]
        var saved = returned
        saved.rows[0].identity = .elementID("chp1")
        saved.rows[1].identity = .elementID("chp2")
        saved.rows[0].markID = nil
        saved.rows[1].markID = nil
        try #require(saved.rows[1].identity == first.identity && saved.rows[1].id == second.id && first.id != second.id)
        let persisted = saved.persisted(after: returned)
        #expect(persisted.rows.map { $0.markID } == [first.markID, second.markID])
    }

    @Test(.timeLimit(.minutes(1))) func returnWaitsForTheSavedEditAndIgnoresOtherOpenRoutes() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        f.audio.podcast.chapters[1].title = "After restore"
        let review = try #require(f.model.reviewLogURL)
        let saved = MultitrackEditorModel.SavedEdit(url: review, log: try ReviewLog.read(review))
        try #require(saved.log.chapters?.contains { $0.id == f.first && $0.title == "First" } == true)
        try #require(f.model.close())
        let workspace = Workspace(defaults: f.defaults)
        workspace.reviewsFolder = f.model.reviewsFolder
        workspace.importedFolder = dir
        try #require(MultitrackEditorModel.reopenURLs(saved, importedFolder: dir) != nil)
        #if os(iOS)
        workspace.transcribesInBackground = false
        #endif
        try #require(workspace.openHostTracks(f.model.trackURLs, restore: true))
        let ordinary = try #require(workspace.multitrack)
        ordinary.transcribesInBackground = false
        try await waitReady(ordinary)
        #expect(ordinary.chapters.first { $0.id == f.first }?.title == "First")
        workspace.closeMultitrack(confirm: false)
        workspace.backToEdit(saved, audioFile: f.audio, file: f.mix)
        #if os(iOS)
        await workspace.trackReopenTask?.value
        #endif
        let reopened = try #require(workspace.multitrack)
        reopened.transcribesInBackground = false
        let undo = UndoManager()
        undo.groupsByEvent = false
        reopened.undoManager = undo
        try await waitReady(reopened)
        #expect(reopened.reviewLogURL == review)
        #expect(reopened.chapters.first { $0.id == f.first }?.title == "After restore")
        #expect(undo.undoActionName == "Chapter Changes from Metadata")
        workspace.closeMultitrack(confirm: false)
    }

    @Test(.timeLimit(.minutes(1))) func failedAndMismatchedLoadsDoNotReturnDeletions() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        let request = try f.request()
        f.audio.podcast.chapters.removeAll { $0.title == "Second" }
        let before = f.model.chapters
        try #require(before.contains { $0.id == f.second })
        // A delayed save from the fixture's own model must not be mistaken for one by the failing import.
        f.model.savesReviews = false
        let review = try #require(f.model.reviewLogURL)
        let saved = try Data(contentsOf: review)
        let workspace = Workspace(defaults: f.defaults)
        workspace.reviewsFolder = f.model.reviewsFolder
        #if os(iOS)
        workspace.transcribesInBackground = false
        #endif
        try #require(workspace.openHostTracks([dir.appendingPathComponent("missing.wav"), f.model.trackURLs[1]],
                                             restore: true, returning: request))
        let failing = try #require(workspace.multitrack)
        for _ in 0..<200 {
            if case .failed = failing.status { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard case .failed = failing.status else { Issue.record("Expected import failure"); return }
        #expect(try Data(contentsOf: review) == saved)
        f.model.savesReviews = true
        #expect(MixOrigin.baseline(for: f.mix, sidecar: f.sidecar, defaults: f.defaults) == nil)
        f.audio.isLoading = true
        #expect(MetadataChapterReturn(audioFile: f.audio, file: f.mix, review: f.review, defaults: f.defaults) == nil)
        f.audio.isLoading = false
        f.audio.readOnlyReason = "Unavailable"
        #expect(MetadataChapterReturn(audioFile: f.audio, file: f.mix, review: f.review, defaults: f.defaults) == nil)
        f.audio.readOnlyReason = nil
        f.audio.errorMessage = "Failed to read markers"
        #expect(MetadataChapterReturn(audioFile: f.audio, file: f.mix, review: f.review, defaults: f.defaults) == nil)
        f.audio.errorMessage = nil
        #expect(MetadataChapterReturn(audioFile: f.audio, file: f.model.trackURLs[0], review: f.review, defaults: f.defaults) == nil)
        await f.audio.loadPodcast(from: dir.appendingPathComponent("missing.wav"))
        try #require(!f.audio.chapterMetadataLoaded && f.audio.podcast.file == nil)
        #expect(MetadataChapterReturn(audioFile: f.audio, file: f.mix, review: f.review, defaults: f.defaults) == nil)
        await f.audio.loadPodcast(from: f.model.trackURLs[0])
        try #require(!request.isCurrent)
        f.model.returnChapters(request, artDirectory: dir)
        #expect(f.model.chapters == before)
        #expect(!f.undo.canUndo)
        // The same deletion is accepted when the actual mix is loaded.
        await f.audio.loadPodcast(from: f.mix, defaults: f.defaults)
        f.audio.podcast.chapters.removeAll { $0.title == "Second" }
        f.model.returnChapters(try f.request(), artDirectory: dir)
        #expect(!f.model.chapters.contains { $0.id == f.second })
    }

    @Test(.timeLimit(.minutes(1))) func mixingAgainAfterMetadataReturnKeepsOneCopyAndNoMissingNotice() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await returnFixture(dir)
        f.audio.podcast.chapters[1].title = "Changed"
        f.audio.podcast.chapters[1].startTime = 8000
        f.audio.podcast.chapters[1].url = ""
        f.audio.podcast.chapters[1].image = nil
        f.audio.podcast.chapters.removeAll { $0.title == "Second" }
        f.audio.podcast.chapters.append(Chapter(title: "Added", startTime: 14_000))
        f.model.returnChapters(try f.request(), artDirectory: dir)
        try #require(f.model.chapters.map { $0.title } == ["Changed", "Added"])
        let returned = try #require(MixOrigin.baseline(for: f.mix, sidecar: f.sidecar, defaults: f.defaults))
        let snapshot = MixMetadataSnapshot(podcast: f.audio.podcast, previousSidecar: f.sidecar, returnedBaseline: returned)
        let newMix = dir.appendingPathComponent("remix.wav")
        f.model.export(.mix(url: newMix)) { _ in }
        try await waitReady(f.model)
        let next = try ChapterSidecar.read(ChapterSidecar.url(forMix: newMix))
        let audio = AudioFile()
        await audio.loadPodcast(from: newMix)
        let outcome = snapshot.apply(to: audio.podcast, newSidecar: next)
        #expect(audio.podcast.chapters.map { $0.title } == ["Intro", "Changed", "Added"])
        #expect(audio.podcast.chapters.map { $0.startTime } == [0, 8000, 14_000])
        #expect(audio.podcast.chapters[1].url.isEmpty)
        #expect(audio.podcast.chapters[1].image == nil)
        #expect(outcome.note == nil)
    }

    @Test func shortcutsAreDocumented() {
        let text = KeyboardShortcutsHelp.text
        for key in ["⌥⌘]", "⌥⌘[", "⌘↩", "⌥⌘⌫"] { #expect(text.contains(key)) }
        #expect(!text.contains("⌥⌘C"))   // Suggest Chapters left the metadata window
    }

    @Test func metadataInspectorHasNoSuggestPane() {
        #expect(EditorInspector.Pane.allCases.map(\.rawValue) == ["Episode", "Chapter"])
    }

    /// Runs inside the test host: the bundled chapter model loads there.
    @Test func bundledChapterModelLoads() throws {
        let model = try ChapterModel.bundled()
        #expect(model.weights.count == ChapterFeatures.denseCount + model.hashBuckets)
    }

    @Test func chapterFindCardUsesThePassSentence() {
        let message = "2 chapter suggestions: ⌘↩ accept, ⌥⌘⌫ reject, ⌥⌘] next"
        let report = ChapterFindRun.Report.make(pendingCount: 2, message: message, elapsed: 1.24)
        #expect(report.headline == "2 to review")
        #expect(report.message == message)
        #expect(report.elapsedStat == "Find Chapters took 1.2 s")
        let none = ChapterFindRun.Report.make(pendingCount: 0, message: "No new chapters found", elapsed: 0.4)
        #expect(none.headline == "No new chapters")
        #expect(none.elapsedStat == "Find Chapters took 0.4 s")
    }

    /// Find Chapters puts its progress on its own card, distinct from Auto Edit and from a bare
    /// busy footer. Finishing clears busy and keeps the plan, including chapters already accepted.
    @Test(.timeLimit(.minutes(1))) func findChaptersKeepsThePlanUnderItsCard() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir, chapterReviewStyle: .card)
        model.undoManager = nil
        model.matchesTopicsAutomatically = false
        model.useTranscriptForTesting(Transcript(engine: "test", locale: "en-US", tracks: [[], []]))
        model.playhead = 4
        model.addChapterAtPlayhead()
        let kept = model.chapters.map(\.id)
        try #require(!kept.isEmpty)

        model.detectChapters()
        let running = try #require(model.chapterFindRun)
        if case .working(let label) = running.phase {
            #expect(label == "Finding chapters…")
        } else {
            Issue.record("Find Chapters should open on the working card")
        }
        #expect(model.isBusy)
        #expect(model.plan != nil)
        #expect(model.autoEditRun == nil, "chapter finding is not an Auto Edit run")
        model.dismissChapterFindOverlay()
        #expect(model.chapterFindRun != nil, "the card stays up while chapters are being found")
        model.detectChapters()
        #expect(model.isBusy, "a second Find Chapters waits for this card")

        for _ in 0..<400 {
            if case .finished = model.chapterFindRun?.phase { break }
            if case .failed(let message) = model.chapterFindRun?.phase {
                Issue.record("Find Chapters failed: \(message)")
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(model.status == .ready)
        #expect(!model.isBusy)
        #expect(model.plan != nil)
        #expect(model.chapters.map(\.id) == kept, "an accepted chapter stays, and an empty transcript adds none")
        if case .finished(let report) = model.chapterFindRun?.phase {
            #expect(report.pendingCount == 0)
            #expect(report.message == "No new chapters found")
            #expect(report.headline == "No new chapters")
            #expect(model.lastAction == report.message)
        } else {
            Issue.record("the card shows the result")
        }
        model.dismissChapterFindOverlay()
        #expect(model.chapterFindRun == nil)
        #expect(model.plan != nil)
        #expect(model.chapters.map(\.id) == kept)
    }

    @Test(.timeLimit(.minutes(1))) func mixOffersFindForAnEditWithOnlyRejectedChaptersAndNotes() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir, chapterReviewStyle: .card)
        model.undoManager = nil
        model.matchesTopicsAutomatically = false
        model.fetchesArticleTitlesOnAttach = false
        model.useTranscriptForTesting(Transcript(engine: "test", locale: "en-US", tracks: [[], []]))
        let notesURL = dir.appendingPathComponent("notes.md")
        try Data("# Bees\n\n[Article](https://example.org/bees)\n".utf8).write(to: notesURL)
        try #require(model.attachNotes(from: notesURL))
        try #require(model.notes?.topics.isEmpty == false)
        model.addChapterSuggestions([suggestion(model, at: 4, keywords: "Bees")])
        model.rejectChapter(try #require(model.chapters.first?.id))
        try #require(model.chapters.map { $0.status } == [.rejected])
        try #require(model.pendingChapterCount == 0)
        model.inspectorTab = .notes
        var requests: [DialogRequest] = []
        var reviews = 0
        var mixes = 0
        func confirm() {
            model.confirmMixAndFinish(ask: { requests.append($0) }, showInspector: { reviews += 1 }, mix: { mixes += 1 })
        }
        confirm()
        confirm()
        try #require(requests.count == 1)
        #expect(requests[0].title == "This edit has no chapters")
        #expect(requests[0].choices.map { $0.title } == ["Find Chapters", "Mix Without Chapters", "Cancel"])
        #expect(requests[0].message.contains("titles, links and art need chapters"))
        #expect(mixes == 0)
        #expect(reviews == 0)
        requests[0].answer(2)
        #expect(mixes == 0)
        #expect(reviews == 0)
        #expect(model.inspectorTab == .notes)

        confirm()
        try #require(requests.count == 2)
        requests[1].answer(0)
        #expect(model.inspectorTab == .chapters)
        #expect(reviews == 1)
        #expect(mixes == 0)
        #expect(model.chapterFindRun != nil)
        try await waitReady(model)
        model.dismissChapterFindOverlay()
    }

    @Test(.timeLimit(.minutes(1))) func chapterlessMixAnswerCannotMixAReimportedSession() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        try #require(model.chapters.isEmpty)
        let originalSession = try #require(model.session)
        var request: DialogRequest?
        var mixes = 0
        model.confirmMixAndFinish(ask: { request = $0 }, showInspector: {}, mix: { mixes += 1 })
        let waiting = try #require(request)
        #expect(mixes == 0)

        model.importTracks(model.trackURLs, restore: false)
        try await waitReady(model)
        try #require(model.session !== originalSession)
        try #require(model.chapters.isEmpty)
        waiting.answer(1)
        #expect(mixes == 0)
        model.confirmMixAndFinish(ask: { request = $0 }, showInspector: {}, mix: { mixes += 1 })
        let current = try #require(request)
        try #require(current.id != waiting.id)
        current.answer(1)
        #expect(mixes == 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func sidebarFindChaptersShowsSuggestionsWithoutACard(switchTab: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir, chapterReviewStyle: .sidebar)
        model.undoManager = nil
        model.matchesTopicsAutomatically = false
        model.flaggedWordsStore = FlaggedWordsStore(url: dir.appendingPathComponent("FlaggedWords.json"), defaults: freshDefaults())
        try #require(!model.flaggedWords.hasAnything)
        model.contentPassStore = ContentPassStore(url: dir.appendingPathComponent("EditCues.json"), defaults: freshDefaults())
        model.contentPass.longRestarts = false
        model.contentPass.editCues = false
        model.contentPass.sections = false
        model.contentPass.crosstalk = false
        try #require(!model.contentPass.anythingOn)
        model.useTranscriptForTesting(Transcript(engine: "test", locale: "en-US", tracks: [[], []]))
        let mark = suggestion(model, at: 8, keywords: "Bees")
        let player = try #require(model.player)
        let requests = OSAllocatedUnfairLock(initialState: [EditPlayer.PlaybackRequest]())
        player.setPlaybackRequestObserver { request in requests.withLock { $0.append(request) } }
        model.playsAudio = true
        defer { model.stop() }
        try #require(model.status == .ready && model.chapters.isEmpty && model.selectedChapterID == nil)
        try #require(model.inspectorTab == .edits && model.chapterFindRun == nil)
        let revision = model.chapterInspectorRevealRevision

        model.detectChapters { _, _ in [mark] }
        try #require(model.isBusy)
        #expect(model.chapterFindRun == nil && model.autoEditRun == nil)
        #expect(model.status == .busy("Finding chapters…"))
        #expect(model.chapterFindSidebarPhase == .working("Finding chapters…"))
        #expect(model.inspectorTab == .chapters)
        #expect(model.chapterInspectorRevealRevision == revision + 1)
        if switchTab { model.inspectorTab = .edits }
        // Neither a duplicate request nor another pass may replace the running chapter pass.
        model.removeSilence()
        model.detectFlaggedWords()
        model.detectContent()
        #expect(model.status == .busy("Finding chapters…"))
        model.detectChapters { _, _ in [] }
        #expect(model.status == .busy("Finding chapters…"))
        #expect(model.chapterInspectorRevealRevision == revision + 1)

        try await waitReady(model)
        #expect(model.chapterFindRun == nil)
        #expect(!model.isBusy)
        #expect(model.inspectorTab == (switchTab ? .edits : .chapters))
        #expect(model.chapterInspectorRevealRevision == revision + 1)
        #expect(model.chapters.map { $0.id } == [mark.id])
        if case .finished(let report) = model.chapterFindSidebarPhase {
            #expect(report.pendingCount == 1)
            #expect(report.message == "1 chapter suggestion")
            #expect(model.lastAction == report.message)
        } else {
            Issue.record("The Chapters tab should have the result")
        }
        #expect(model.selectedChapterID == (switchTab ? nil : mark.id))
        #expect(!model.isPlaying && requests.withLock { $0.isEmpty })
        if !switchTab {
            try #require(model.selectedChapterID == mark.id && !model.isPlaying)
            try #require(requests.withLock { $0.isEmpty })
            model.tapChapterRow(mark.id)
            #expect(!model.isPlaying && requests.withLock { $0.isEmpty })
            #expect(model.playheadOutput?.frame == model.frame(8))
        }
    }

    @Test(.timeLimit(.minutes(1))) func sidebarFindChaptersReportsNoNewChapters() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir, chapterReviewStyle: .sidebar)
        model.undoManager = nil
        model.useTranscriptForTesting(Transcript(engine: "test", locale: "en-US", tracks: [[], []]))
        model.playhead = 4
        model.addChapterAtPlayhead()
        let kept = try #require(model.selectedChapter)
        try #require(kept.status == .accepted && model.pendingChapterCount == 0)
        model.inspectorTab = .chapters
        let revision = model.chapterInspectorRevealRevision
        model.detectChapters()
        try #require(model.isBusy)
        #expect(model.chapterFindRun == nil)
        #expect(model.chapterInspectorRevealRevision == revision + 1)
        try await waitReady(model)
        #expect(model.chapterFindRun == nil)
        #expect(model.inspectorTab == .chapters)
        #expect(model.chapters == [kept])
        if case .finished(let report) = model.chapterFindSidebarPhase {
            #expect(report.pendingCount == 0)
            #expect(report.message == "No new chapters found")
        } else {
            Issue.record("The Chapters tab should report an empty result")
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aFailedChapterFindClearsBusyAndKeepsThePlan(sidebar: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir, chapterReviewStyle: sidebar ? .sidebar : .card)
        model.undoManager = nil
        model.useTranscriptForTesting(Transcript(engine: "test", locale: "en-US", tracks: [[], []]))
        let before = try encoded(model)
        struct Boom: Error, CustomStringConvertible, Sendable {
            var description: String { "The chapter model could not load." }
        }
        try #require(model.status == .ready && model.chapterFindRun == nil && model.chapterFindSidebarPhase == nil)
        try #require(model.inspectorTab == .edits)
        model.detectChapters { _, _ in throw Boom() }
        try #require(model.isBusy)
        if sidebar {
            #expect(model.chapterFindRun == nil)
            #expect(model.inspectorTab == .chapters)
            model.inspectorTab = .edits
        } else {
            try #require(model.chapterFindRun != nil)
            #expect(model.chapterFindSidebarPhase == nil)
            model.dismissChapterFindOverlay()
            #expect(model.chapterFindRun != nil, "the card stays up while the pass runs")
        }
        #expect(model.plan != nil)

        for _ in 0..<200 where model.isBusy { try await Task.sleep(nanoseconds: 50_000_000) }
        #expect(model.status == .failed(Boom().description))
        #expect(!model.isBusy)
        #expect(try encoded(model) == before)
        if sidebar {
            #expect(model.chapterFindRun == nil)
            #expect(model.inspectorTab == .edits)
            #expect(model.chapterFindSidebarPhase == .failed(Boom().description))
            model.inspectorTab = .chapters
            #expect(model.chapterFindSidebarPhase == .failed(Boom().description))
        } else {
            #expect(model.chapterFindRun?.phase == .failed(Boom().description))
            model.dismissChapterFindOverlay()
            #expect(model.chapterFindRun == nil)
        }
        #expect(try encoded(model) == before)
    }
}
