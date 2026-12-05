//
//  MultitrackChapterTests.swift
//  CastSnipTests
//
//  Chapters in the multitrack editor: marks follow edits, review actions and undo,
//  and exported WAV markers come back as chapters on Mix & Open. Nothing is written
//  to the review folder (savesReviews is off) and no audio plays (playsAudio is off).
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Foundation
import Testing
import AutoEditKit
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

    private func suggestion(_ model: MultitrackEditorModel, at seconds: Double, keywords: String) -> ChapterMark {
        var m = model.plan!.placing(ChapterMark(anchorFrame: 0, keywords: keywords, status: .pending, score: 0.8, modelID: "test"),
                                    atOutput: model.frame(seconds))
        m.markProposed()
        return m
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

    /// The export writes accepted chapters as WAV markers; Mix & Open reads them back as chapters.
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
}
