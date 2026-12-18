//
//  MarkSectionTests.swift
//  CastSnipTests
//
//  [ marks the start of a section at the playhead and ] marks its end while the audio plays.
//  The span becomes a both-track selection that X cuts, instead of a click-and-drag.
//

import Foundation
import Testing
@_spi(Testing) import AutoEditKit
@testable import CastSnip

@MainActor
struct MarkSectionTests {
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

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mark-section-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test(.timeLimit(.minutes(1))) func startThenEndSelectsTheSectionOnBothTracksAndXCutsIt() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)

        model.playhead = 3
        model.markSectionStart()
        #expect(model.sectionMarkStart == 3)
        #expect(model.rangeSelection == nil)

        model.playhead = 9      // the audio keeps playing
        model.markSectionEnd()
        #expect(model.sectionMarkStart == nil)
        #expect(model.rangeSelection == .init(track: nil, start: 3, end: 9))

        model.addManual(cut: true)
        let cut = try #require(model.plan?.edits.first { $0.scope == .both })
        #expect(Double(cut.startFrame) / (model.plan?.sampleRate ?? 1) == 3)
        #expect(Double(cut.endFrame) / (model.plan?.sampleRate ?? 1) == 9)
    }

    @Test(.timeLimit(.minutes(1))) func endBeforeStartStillSelectsTheSpan() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.playhead = 12
        model.markSectionStart()
        model.playhead = 10
        model.markSectionEnd()
        #expect(model.rangeSelection == .init(track: nil, start: 10, end: 12))
    }

    @Test(.timeLimit(.minutes(1))) func endWithoutAStartOrOnTheSameSpotDoesNothing() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.playhead = 5
        model.markSectionEnd()
        #expect(model.rangeSelection == nil)

        model.markSectionStart()
        model.markSectionEnd()          // nothing between the marks
        #expect(model.rangeSelection == nil)
        #expect(model.sectionMarkStart == 5)   // still waiting for a real end
    }

    @Test(.timeLimit(.minutes(1))) func startingAgainMovesTheStart() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.playhead = 2
        model.markSectionStart()
        model.playhead = 4
        model.markSectionStart()
        #expect(model.sectionMarkStart == 4)
    }
}

@MainActor
struct MarkSectionSelectionTests {
    @Test(.timeLimit(.minutes(1))) func markingTheEndClearsOtherSelections() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mark-sel-\(UUID().uuidString)", isDirectory: true)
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

        model.playhead = 4
        model.addChapterAtPlayhead()
        let chapterID = try #require(model.selectedChapterID)
        model.playhead = 6
        model.markSectionStart()
        model.playhead = 8
        model.markSectionEnd()
        #expect(model.rangeSelection != nil)
        #expect(model.selectedChapterID == nil)
        #expect(model.plan?.chapters.contains { $0.id == chapterID } == true)   // still there, just not selected
        #expect(model.selectedMoveID == nil && model.selectedGapID == nil && model.selectedTightenCut == nil)
    }
}
