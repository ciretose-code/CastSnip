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
    private func loadedModel(_ dir: URL, chapterReviewStyle: MultitrackEditorModel.ChapterReviewStyle = .platformDefault) async throws -> (MultitrackEditorModel, UndoManager) {
        let rate = 8000.0
        let tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        let model = MultitrackEditorModel(chapterReviewStyle: chapterReviewStyle)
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

    @Test(.timeLimit(.minutes(1))) func sidebarChapterTapsPlayFromTheMarkerEveryTime() async throws {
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
        #expect(model.isPlaying)
        #expect(model.playhead == model.seconds(source))
        #expect(model.displayTime(pending) >= model.viewStart && model.displayTime(pending) <= model.viewStart + model.viewDuration)
        #expect(player.outputPosition == output)

        model.stop()
        model.seek(to: 14)
        player.seek(to: model.frame(14))
        try #require(model.selectedChapterID == pending.id && !model.isPlaying && player.outputPosition != output)
        model.tapChapterRow(pending.id)
        #expect(model.isPlaying && player.outputPosition == output)

        player.seek(to: model.frame(13))
        try #require(model.isPlaying && model.selectedChapterID == pending.id && player.outputPosition != output)
        model.tapChapterRow(pending.id)
        #expect(model.isPlaying && player.outputPosition == output)
        #expect(model.playhead == model.seconds(source))

        model.tapChapterRow(accepted.id)
        #expect(model.isPlaying && model.selectedChapterID == accepted.id)
        #expect(player.outputPosition == plan.outputFrame(of: accepted))
        let played = requests.withLock { $0 }
        #expect(played.map { $0.startFrame } == [output, output, output, plan.outputFrame(of: accepted)])
        #expect(played.allSatisfy { $0.endFrame == nil && !$0.original })

        model.stop()
        model.status = .busy("Finding chapters…")
        try #require(model.selectedChapterID == accepted.id && !model.isPlaying)
        model.tapChapterRow(pending.id)
        #expect(model.selectedChapterID == pending.id && !model.isPlaying)
        #expect(requests.withLock { $0.count } == played.count)
        model.status = .ready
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
        try #require(model.isPlaying && player.outputPosition == model.frame(4))
        player.seek(to: model.frame(6))
        try #require(player.outputPosition == model.frame(6) && requests.withLock { $0.count } == 1)
        model.toggleChapterAccepted(mark.id)
        #expect(model.chapters.first?.status == .accepted)
        #expect(model.isPlaying && player.outputPosition == model.frame(6))
        #expect(requests.withLock { $0.count } == 1)
        model.stop()
        try #require(requests.withLock { $0.count } == 1)
        model.toggleChapterAccepted(mark.id)
        #expect(model.chapters.first?.status == .pending)
        #expect(model.selectedChapterID == mark.id)
        #expect(!model.isPlaying && requests.withLock { $0.count } == 1)
        model.selectedChapterID = nil
        model.toggleChapterAccepted(mark.id)
        #expect(model.chapters.first?.status == .accepted)
        #expect(model.selectedChapterID == nil)
        #expect(!model.isPlaying && requests.withLock { $0.count } == 1)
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

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func sidebarFindChaptersShowsSuggestionsWithoutACard(switchTab: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir, chapterReviewStyle: .sidebar)
        model.undoManager = nil
        model.matchesTopicsAutomatically = false
        model.flaggedWordsStore = FlaggedWordsStore(url: dir.appendingPathComponent("FlaggedWords.json"), defaults: freshDefaults())
        try #require(!model.flaggedWords.hasAnything)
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
        model.detectChapters { _, _ in [] }
        model.removeSilence()
        model.detectFlaggedWords()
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
            #expect(model.isPlaying && player.outputPosition == model.frame(8))
            #expect(requests.withLock { $0.count } == 1)
            #expect(requests.withLock { $0.first?.endFrame } == nil)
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
