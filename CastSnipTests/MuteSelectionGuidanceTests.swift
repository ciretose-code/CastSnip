//
//  MuteSelectionGuidanceTests.swift
//  CastSnipTests
//
//  A mute or filter on a both-track selection is guidance, not a stuck error.
//  The footer keeps showing the edit summary; the next ordinary action replaces the tip.
//

import Foundation
import Testing
import AutoEditKit
@testable import CastSnip

@MainActor
struct MuteSelectionGuidanceTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mute-guidance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// An editor with two 20 s tone tracks loaded (nothing saved, no audio played).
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
            if case .failed(let m) = model.status { Issue.record("import failed: \(m)"); break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
        return model
    }

    @Test(.timeLimit(.minutes(1))) func bothTrackMuteStaysInTheSummary() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let before = model.plan?.edits.count ?? 0

        model.rangeSelection = .init(track: nil, start: 2, end: 4)
        model.addManual(cut: false)

        #expect(model.status == .ready)
        #expect(model.summary.contains("Drag on one track to mute"))
        #expect(model.summary.contains("Raw"))
        #expect(model.plan?.edits.count == before)

        model.playhead = 6
        model.rangeSelection = nil
        model.insertGap()

        #expect(model.status == .ready)
        #expect(!model.summary.contains("Drag on one track to mute"))
        #expect(model.summary.contains("Inserted"))
    }
}
