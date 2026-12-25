import XCTest
@testable import AutoEditKit

/// Shared cases with restarts/test_restarts.py (keep in step).
final class RestartDetectorTests: XCTestCase {
    func words(_ spec: [(String, Double, Double)]) -> [TranscriptWord] {
        spec.map { TranscriptWord(text: $0.0, start: $0.1, end: $0.2) }
    }

    func peaks(_ w: [TranscriptWord], seconds: Double = 6, level: Float = 0.3) -> [Float] {
        var p = [Float](repeating: 0.001, count: Int(seconds * 100))
        for x in w { for f in pyRound(x.start * 100)..<pyRound(x.end * 100) { p[f] = level } }
        return p
    }

    let silent = [Float](repeating: 0.001, count: 600)
    lazy var stumble = words([(" So", 0.5, 0.8), (" the", 1.2, 1.4), (" the", 1.9, 2.1), (" cat", 2.15, 2.6)])
    lazy var restart = words([(" We", 0.5, 0.7), (" were,", 0.75, 1.0), (" we", 1.5, 1.7), (" decided", 1.75, 2.3)])
    let detector = RestartDetector()

    func testNorm() {
        XCTAssertEqual(RestartDetector.norm(" It\u{2019}s,"), "it's")
        XCTAssertEqual(RestartDetector.norm("'Hello!'"), "hello")
        XCTAssertEqual(RestartDetector.norm(" Mm-hmm."), "mmhmm")
    }

    func testRepeatIsConfidentCutOnsetToOnset() {
        let r = detector.detect(tracks: [stumble, []], peaks: [peaks(stumble), silent])
        XCTAssertEqual(r.count, 1)
        let p = r[0]
        XCTAssertEqual(p.kind, .repeatPhrase); XCTAssertTrue(p.both); XCTAssertTrue(p.confident)
        XCTAssertEqual(p.matched, 1); XCTAssertEqual(p.words, 1)
        XCTAssertEqual(p.start, 1.08, accuracy: 1e-9); XCTAssertEqual(p.end, 1.78, accuracy: 1e-9)
    }

    func testRepeatFindsNearestEarlierQuietBeforeKeptWord() throws {
        let w = words([(" So", 0.2, 0.5), (" the", 0.8, 1.4), (" the", 1.4, 1.7)])
        var level = peaks(w)
        let fallback = try XCTUnwrap(detector.detect(tracks: [w, []], peaks: [level, silent]).first)
        XCTAssertEqual(fallback.end, 1.35, accuracy: 1e-9)
        XCTAssertEqual(fallback.flags, ["no_quiet_end"])

        // Both pauses precede the original window, and the nearer one is shorter.
        for f in 115..<125 { level[f] = 0.001 }
        for f in 126..<134 { level[f] = 0.001 }
        let p = try XCTUnwrap(detector.detect(tracks: [w, []], peaks: [level, silent]).first)
        XCTAssertEqual(p.start, fallback.start, accuracy: 1e-9)
        XCTAssertEqual(p.end, 1.30, accuracy: 1e-9)
        XCTAssertTrue(p.flags.isEmpty)
        XCTAssertTrue(p.both)
        XCTAssertFalse(p.confident) // even eight earlier quiet frames do not grant confidence
        XCTAssertFalse(ReviewEdit(p, rate: 16000).isEnabled)

        // Quiet in the original window still takes priority over both earlier runs.
        for f in 135..<143 { level[f] = 0.001 }
        let original = try XCTUnwrap(detector.detect(tracks: [w, []], peaks: [level, silent]).first)
        XCTAssertEqual(original.end, 1.39, accuracy: 1e-9)
        XCTAssertTrue(original.confident)
    }

    func testRepeatFindsEarlierQuietBeforeRemovedWord() throws {
        let w = words([(" So", 0.5, 0.9), (" the", 0.9, 1.2), (" the", 1.5, 1.8)])
        var level = peaks(w)
        let fallback = try XCTUnwrap(detector.detect(tracks: [w, []], peaks: [level, silent]).first)
        XCTAssertEqual(fallback.start, 0.85, accuracy: 1e-9)
        XCTAssertEqual(fallback.flags, ["no_quiet_start"])

        for f in 72..<82 { level[f] = 0.001 }
        let p = try XCTUnwrap(detector.detect(tracks: [w, []], peaks: [level, silent]).first)
        XCTAssertEqual(p.start, 0.77, accuracy: 1e-9)
        XCTAssertEqual(p.end, fallback.end, accuracy: 1e-9)
        XCTAssertTrue(p.flags.isEmpty)
        XCTAssertFalse(p.confident)
    }

    func testEarlierQuietMustBeWithinSearchAndPreviousWordHalf() {
        for (previousStart, outside) in [(1.1, 116..<124), (0.8, 111..<114), (1.109, 123..<128)] {
            let w = words([(" the", previousStart, 1.4), (" the", 1.4, 1.7)])
            var level = [Float](repeating: 0.3, count: 600)
            level[140] = 0.1
            for f in outside { level[f] = 0.001 }
            for f in 133..<135 { level[f] = 0.001 } // too short
            let fallback = detector.boundary(w, 1, peaks: level, loud: level.map { $0 >= detector.params.threshold })
            XCTAssertEqual(fallback.frame, 140)
            XCTAssertEqual(fallback.quiet, 0)

            for f in 129..<132 { level[f] = 0.001 }
            let recovered = detector.boundary(w, 1, peaks: level, loud: level.map { $0 >= detector.params.threshold })
            XCTAssertEqual(recovered.frame, 131)
            XCTAssertEqual(recovered.quiet, 3)
        }
    }

    func testEarlierQuietIncludesIntegralMidpointFrame() throws {
        let w = words([(" the", 0.90, 1.30), (" the", 1.30, 1.60)])
        var level = peaks(w)
        let midpointFrame = (w[0].start + w[0].end) / 2 * Double(RestartDetector.fps)
        XCTAssertGreaterThan(midpointFrame, 110)
        XCTAssertEqual(midpointFrame.rounded(.up), 111)
        let fallback = try XCTUnwrap(detector.detect(tracks: [w, []], peaks: [level, silent]).first)
        XCTAssertEqual(fallback.end, 1.25, accuracy: 1e-9)
        XCTAssertEqual(fallback.flags, ["no_quiet_end"])

        for f in 110..<113 { level[f] = 0.001 }
        let recovered = try XCTUnwrap(detector.detect(tracks: [w, []], peaks: [level, silent]).first)
        XCTAssertEqual(recovered.end, 1.12, accuracy: 1e-9)
        XCTAssertTrue(recovered.flags.isEmpty)
        XCTAssertFalse(recovered.confident)
    }

    func testEarlierQuietRecoversWhenOriginalWindowIsPastPeaks() throws {
        for keptStart in [1.55, 1.56] {
            let w = words([(" the", 0.80, keptStart), (" the", keptStart, 1.75)])
            var level = [Float](repeating: 0.001, count: 150)
            for f in 80..<150 { level[f] = 0.3 }
            XCTAssertGreaterThanOrEqual(RestartDetector.frame(w[0].end - 0.05), level.count)
            let fallback = try XCTUnwrap(detector.detect(tracks: [w, []], peaks: [level, silent]).first)
            XCTAssertEqual(fallback.end, 1.50, accuracy: 1e-9)
            XCTAssertEqual(fallback.flags, ["no_quiet_end"])

            for f in 134..<142 { level[f] = 0.001 }
            let recovered = try XCTUnwrap(detector.detect(tracks: [w, []], peaks: [level, silent]).first)
            XCTAssertEqual(recovered.end, 1.38, accuracy: 1e-9)
            XCTAssertTrue(recovered.flags.isEmpty)
            XCTAssertFalse(recovered.confident)
        }
    }

    func testEarlierQuietCannotProduceAnEmptyRepeatCut() {
        let w = words([(" the", 1.0, 1.4), (" the", 1.4, 1.7)])
        var level = [Float](repeating: 0.3, count: 600)
        for f in 120..<125 { level[f] = 0.001 }
        XCTAssertEqual(detector.candidates(w).count, 1)
        let start = detector.boundary(w, 0, peaks: level, loud: level.map { $0 >= detector.params.threshold })
        XCTAssertEqual(start.frame, 123)
        XCTAssertEqual(start.quiet, 5)
        XCTAssertTrue(detector.detect(tracks: [w, []], peaks: [level, silent]).isEmpty)
    }

    func testRestartNeedsABreakAndIsReviewOnly() {
        let r = detector.detect(tracks: [restart, []], peaks: [peaks(restart), silent])
        XCTAssertEqual(r.count, 1)
        XCTAssertEqual(r[0].kind, .falseStart); XCTAssertFalse(r[0].confident)
        XCTAssertEqual(r[0].matched, 1); XCTAssertEqual(r[0].words, 2)
        XCTAssertEqual(r[0].start, 0.38, accuracy: 1e-9); XCTAssertEqual(r[0].end, 1.38, accuracy: 1e-9)
        let runOn = words([(" We", 0.5, 0.7), (" were", 0.75, 1.0), (" we", 1.02, 1.2), (" decided", 1.25, 1.8)])
        XCTAssertTrue(detector.candidates(runOn).isEmpty)
    }

    func testFalseStartDoesNotClipLateKeptWord() throws {
        let w = words([(" would", 0.5, 0.8), (" have", 0.8, 1.1), (" been,", 1.1, 1.58),
                       (" would", 1.58, 1.84), (" be", 1.84, 2.1)])
        var level = peaks(w)
        let fallback = try XCTUnwrap(detector.detect(tracks: [w, []], peaks: [level, silent]).first)
        XCTAssertEqual(fallback.kind, .falseStart)
        XCTAssertEqual(fallback.end, 1.53, accuracy: 1e-9)
        XCTAssertTrue(fallback.flags.contains("no_quiet_end"))

        // The kept word actually starts at 1.45 s, before its transcript onset.
        for f in 136..<145 { level[f] = 0.001 }
        let p = try XCTUnwrap(detector.detect(tracks: [w, []], peaks: [level, silent]).first)
        XCTAssertEqual(p.start, fallback.start, accuracy: 1e-9)
        XCTAssertEqual(p.end, 1.41, accuracy: 1e-9)
        XCTAssertEqual(p.flags, ["one_word_match"])
        XCTAssertFalse(p.confident)
    }

    func testLegitDoublesAndDiscourseAreIgnored() {
        XCTAssertTrue(detector.candidates(words([(" had", 0.5, 0.7), (" had", 0.8, 1.0), (" left", 1.1, 1.4)])).isEmpty)
        XCTAssertTrue(detector.candidates(words([(" you", 0.5, 0.6), (" know,", 0.6, 0.8), (" you", 1.3, 1.4), (" know", 1.4, 1.6)])).isEmpty)
    }

    func testOtherHostTalkingMutesInstead() {
        let r = detector.detect(tracks: [stumble, []], peaks: [peaks(stumble), [Float](repeating: 0.3, count: 600)])
        XCTAssertEqual(r.count, 1)
        XCTAssertFalse(r[0].both); XCTAssertFalse(r[0].confident)
        XCTAssertTrue(r[0].flags.contains("other_host_speech"))
    }

    func testTripleMergesIntoOne() {
        let w = words([(" I", 0.5, 0.6), (" I", 1.0, 1.1), (" I", 1.5, 1.6), (" think", 1.65, 2.0)])
        let r = detector.detect(tracks: [w, []], peaks: [peaks(w), silent])
        XCTAssertEqual(r.count, 1)
        XCTAssertEqual(r[0].first, 0); XCTAssertEqual(r[0].kept, 2); XCTAssertEqual(r[0].words, 2)
    }

    func testShortenedRepeatCannotGrantNeighborConfidence() throws {
        let w = words([(" the", 0.50, 1.00), (" the", 1.00, 1.35), (" the", 1.35, 1.70)])
        var level = peaks(w)
        for f in 118..<126 { level[f] = 0.001 }
        XCTAssertEqual(detector.candidates(w).count, 2)
        let first = try XCTUnwrap(detector.detect(tracks: [Array(w.prefix(2)), []], peaks: [level, silent]).first)
        XCTAssertEqual(first.start, 0.38, accuracy: 1e-9)
        XCTAssertEqual(first.end, 1.22, accuracy: 1e-9)
        XCTAssertTrue(first.confident)

        let loud = level.map { $0 >= detector.params.threshold }
        XCTAssertTrue(loud[130...160].allSatisfy { $0 })
        let shared = detector.boundary(w, 1, peaks: level, loud: loud)
        let shortened = detector.boundary(w, 2, peaks: level, loud: loud)
        XCTAssertEqual(shared.frame, 122)
        XCTAssertEqual(shortened.frame, shared.frame)
        XCTAssertTrue(shortened.extended)

        let proposals = detector.detect(tracks: [w, []], peaks: [level, silent])
        XCTAssertEqual(proposals.count, 1)
        let surviving = try XCTUnwrap(proposals.first)
        XCTAssertEqual(surviving.start, first.start, accuracy: 1e-9)
        XCTAssertEqual(surviving.end, first.end, accuracy: 1e-9)
        XCTAssertEqual(surviving.kept, 1)
        XCTAssertFalse(surviving.confident)
        XCTAssertFalse(ReviewEdit(surviving, rate: 16000).isEnabled)
    }

    // MARK: Plan layer and labels

    func plan(_ edits: [ReviewEdit] = []) -> EditPlan {
        var p = EditPlan(sources: [SourceInfo(path: "a", sha256: "a", sampleRate: 16000, frames: 96000),
                                   SourceInfo(path: "b", sha256: "b", sampleRate: 16000, frames: 96000)],
                         settings: .init(), totalFrames: 96000)
        p.edits = edits
        return p
    }

    func testLayerReplacesOnlyDetectorEditsOfItsKinds() {
        let later = restart.map { var w = $0; w.start += 3; w.end += 3; return w }
        let props = detector.detect(tracks: [stumble, later], peaks: [peaks(stumble), peaks(later)])
        let mine = ReviewEdit(kind: .falseStart, scope: .both, startFrame: 100, endFrame: 900, fadeFrames: 10, isEnabled: true)
        var p = AutoEditSession.applyRestarts(props, to: plan([mine]), kinds: [.falseStart, .repeatPhrase])
        XCTAssertEqual(p.edits.filter { $0.proposal != nil }.count, 2)
        let repeatEdit = p.edits.first { $0.kind == .repeatPhrase }!
        XCTAssertEqual(repeatEdit.scope, .both); XCTAssertFalse(repeatEdit.isEnabled)   // suggestions start off
        XCTAssertEqual(repeatEdit.startFrame, 17280); XCTAssertEqual(repeatEdit.endFrame, 28480)
        XCTAssertEqual(repeatEdit.proposal?.kind, "repeatPhrase")
        XCTAssertEqual(p.cuts.count, 1)   // only the user's cut removes time until a suggestion is applied
        if let i = p.edits.firstIndex(where: { $0.kind == .repeatPhrase }) { p.edits[i].isEnabled = true; p.updateSegments() }
        XCTAssertEqual(p.cuts.count, 2)   // applying the repeat removes its time
        // re-running just repeats keeps the false start and the user's edit
        p = AutoEditSession.applyRestarts(props, to: p, kinds: [.repeatPhrase])
        XCTAssertEqual(p.edits.count, 3)
        p = AutoEditSession.applyRestarts([], to: p, kinds: [.falseStart, .repeatPhrase])
        XCTAssertEqual(p.edits.map(\.id), [mine.id])
    }

    func testReviewLabelsForRestartEdits() {
        let props = detector.detect(tracks: [stumble, []], peaks: [peaks(stumble), silent])
        var accepted = ReviewEdit(props[0], rate: 16000); accepted.decision = .accepted
        var retagged = ReviewEdit(props[0], rate: 16000); retagged.kind = .manual
        var rejected = ReviewEdit(props[0], rate: 16000); rejected.decision = .rejected; rejected.isEnabled = false
        let log = ReviewLog(plan: plan([accepted, retagged, rejected]), app: "test", exported: false)
        XCTAssertEqual(log.records.map(\.label), ["positive", "retagged", "negative"])
        XCTAssertEqual(log.records[0].proposal?.kind, "repeatPhrase")
        // filler-era proposals (no kind) still read as fillers
        var filler = ReviewEdit(kind: .filler, scope: .track(0), startFrame: 0, endFrame: 10, fadeFrames: 1, isEnabled: true)
        filler.proposal = .init(modelID: "m", startFrame: 0, endFrame: 10, enabled: true, context: nil, role: nil, flags: [])
        XCTAssertEqual(ReviewLog(plan: plan([filler]), app: "t", exported: false).records[0].label, "unreviewed")
        let old = #"{"modelID":"m","startFrame":0,"endFrame":10,"enabled":true,"flags":[]}"#
        XCTAssertNil(try JSONDecoder().decode(ReviewEdit.Proposal.self, from: Data(old.utf8)).kind)
    }
}
