//
//  EditListFollowTests.swift
//  CastSnipTests
//
//  The multitrack editor's edit list follows the playhead during playback. Tests
//  choose which listed edit to follow and check that stopping clears it.
//

import Foundation
import Testing
import AutoEditKit
@testable import CastSnip

@MainActor
struct EditListFollowTests {
    private func edit(_ start: Int64, _ end: Int64) -> ReviewEdit {
        ReviewEdit(kind: .filler, scope: .track(0), startFrame: start, endFrame: end, fadeFrames: 0, isEnabled: true)
    }

    private func follow(_ edits: [ReviewEdit], at frame: Int64, selected: UUID? = nil, context: Int64 = 0) -> UUID? {
        MultitrackEditorModel.editToFollow(in: edits, at: frame, selected: selected, context: context)
    }

    @Test func followsTheEditAtOrNearestThePlayhead() {
        let a = edit(100, 200), b = edit(400, 500), c = edit(450, 900)
        let list = [a, b, c]
        #expect(follow(list, at: 150) == a.id)   // inside a
        #expect(follow(list, at: 460) == b.id)   // inside b and c, with b starting earlier
        #expect(follow(list, at: 250) == a.id)   // 50 after a, 150 before b
        #expect(follow(list, at: 350) == b.id)   // 150 after a, 50 before b
        #expect(follow(list, at: 300) == a.id)   // halfway, with a starting earlier
        #expect(follow(list, at: 0) == a.id)     // before every edit
        #expect(follow(list, at: 5000) == c.id)  // after every edit
        #expect(follow([], at: 10) == nil)
    }

    @Test func prefersTheSelectedEditWithinItsAuditionContext() {
        let a = edit(600, 650), b = edit(1000, 1100)
        #expect(follow([a, b], at: 640) == a.id)
        // Prefer b while auditioning its lead-in, even when the playhead is inside a.
        #expect(follow([a, b], at: 640, selected: b.id, context: 500) == b.id)
        // Beyond b's context, follow the edit at the playhead.
        #expect(follow([a, b], at: 640, selected: b.id, context: 100) == a.id)
        // Ignore hidden selections.
        #expect(follow([a], at: 640, selected: b.id, context: 500) == a.id)
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("edit-follow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Load two 20-second tone tracks with review saving and playback disabled.
    private func loadedModel(_ dir: URL) async throws -> MultitrackEditorModel {
        let rate = 8000.0
        let tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        let model = MultitrackEditorModel()
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        model.importTracks([a, b], restore: false)
        for _ in 0..<200 where model.status != .ready {
            if case .failed(let message) = model.status {
                Issue.record("import failed: \(message)")
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
        return model
    }

    @Test(.timeLimit(.minutes(1))) func playheadEditFollowsListedEditsAndClearsOnStop() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)

        model.rangeSelection = .init(track: 0, start: 2, end: 3)
        model.addManual(cut: false, kind: .filler)
        let filler = try #require(model.selectedEditID)
        #expect(model.visibleEdits.contains { $0.id == filler })
        model.rangeSelection = .init(track: nil, start: 10, end: 11)
        model.addManual(cut: true)
        let cut = try #require(model.selectedEditID)
        #expect(model.visibleEdits.contains { $0.id == cut })

        model.selectedEditID = nil
        #expect(model.playheadEditID == nil)
        model.playhead = 2.5
        model.updatePlayheadEdit()
        #expect(model.playheadEditID == filler)
        model.kindFilter.remove(.filler)
        model.updatePlayheadEdit()
        #expect(model.playheadEditID == cut)
        model.stop()
        #expect(model.playheadEditID == nil)
    }
}
