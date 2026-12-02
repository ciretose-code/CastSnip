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

    func testRestartNeedsABreakAndIsReviewOnly() {
        let r = detector.detect(tracks: [restart, []], peaks: [peaks(restart), silent])
        XCTAssertEqual(r.count, 1)
        XCTAssertEqual(r[0].kind, .falseStart); XCTAssertFalse(r[0].confident)
        XCTAssertEqual(r[0].matched, 1); XCTAssertEqual(r[0].words, 2)
        XCTAssertEqual(r[0].start, 0.38, accuracy: 1e-9); XCTAssertEqual(r[0].end, 1.38, accuracy: 1e-9)
        let runOn = words([(" We", 0.5, 0.7), (" were", 0.75, 1.0), (" we", 1.02, 1.2), (" decided", 1.25, 1.8)])
        XCTAssertTrue(detector.candidates(runOn).isEmpty)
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
