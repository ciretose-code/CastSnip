//
//  RestartSuggestionTests.swift
//  CastSnipTests
//
//  False Starts / Repeats wiring: the transcript cache location and the edits the
//  detector layer adds (no files are written; the detector itself is tested in AutoEditKit).
//

import Foundation
import Testing
import AutoEditKit
@testable import CastSnip

struct RestartSuggestionTests {
    // SourceInfo has no public memberwise initializer; decode it like a saved review does
    private let sources = try! JSONDecoder().decode([SourceInfo].self, from: Data("""
        [{"path": "/x/jon_episode_1.mp3", "sha256": "0123456789abcdef0123", "sampleRate": 16000, "frames": 96000},
         {"path": "/x/mostly_eric_1.mp3", "sha256": "fedcba9876543210fedc", "sampleRate": 16000, "frames": 96000}]
        """.utf8))

    @Test func transcriptCacheSitsBesideReviewsPerPairOfTracks() {
        let url = MultitrackEditorModel.transcriptURL(for: sources)
        #expect(url.lastPathComponent == "transcript-0123456789abcdef-fedcba9876543210.json")
        #expect(url.deletingLastPathComponent().lastPathComponent == "Transcripts")
        #expect(url.deletingLastPathComponent().deletingLastPathComponent() == MultitrackEditorModel.reviewsDirectory.deletingLastPathComponent())
    }

    @Test func suggestionsAreReviewableEditsWithTheirOwnKinds() {
        func w(_ t: String, _ s: Double, _ e: Double) -> TranscriptWord { TranscriptWord(text: t, start: s, end: e) }
        let words = [w(" So", 0.5, 0.8), w(" the", 1.2, 1.4), w(" the", 1.9, 2.1), w(" cat", 2.15, 2.6)]
        var peaks = [Float](repeating: 0.001, count: 600)
        for x in words { for f in Int(x.start * 100)..<Int(x.end * 100) { peaks[f] = 0.3 } }
        let proposals = RestartDetector().detect(tracks: [words, []], peaks: [peaks, [Float](repeating: 0.001, count: 600)])
        let edits = proposals.map { ReviewEdit($0, rate: 16000) }
        #expect(edits.count == 1)
        #expect(edits[0].kind == .repeatPhrase && edits[0].scope == .both && !edits[0].isEnabled && edits[0].confident)  // suggestions start off (review)
        #expect(edits[0].proposal?.modelID == RestartDetector.modelID)
        #expect(edits[0].proposal?.flags.contains("track0") == true)
    }
}
