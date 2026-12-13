import XCTest
@testable import AutoEditKit

/// Content pass: long restarts, edit cues, sections, mute-both + Tighten, join check, nesting,
/// review-log round trips. Synthetic cases shared with the Python reference's tests (keep in step).
final class ContentEditTests: XCTestCase {
    func words(_ spec: [(String, Double, Double)]) -> [TranscriptWord] {
        spec.map { TranscriptWord(text: $0.0, start: $0.1, end: $0.2) }
    }

    func peaks(_ w: [TranscriptWord], seconds: Double = 20, level: Float = 0.3) -> [Float] {
        var p = [Float](repeating: 0.001, count: Int(seconds * 100))
        for x in w { for f in pyRound(x.start * 100)..<min(p.count, pyRound(x.end * 100)) { p[f] = level } }
        return p
    }

    /// A: "We were going to talk about the release," (abandoned), um, then B says it again and finishes.
    lazy var restartPair = words([
        (" We", 1.0, 1.2), (" were", 1.2, 1.4), (" going", 1.4, 1.6), (" to", 1.6, 1.7), (" talk", 1.7, 2.0),
        (" about", 2.0, 2.3), (" the", 2.3, 2.4), (" release,", 2.4, 2.9), (" um,", 3.6, 3.9),
        (" We", 4.6, 4.8), (" were", 4.8, 5.0), (" going", 5.0, 5.2), (" to", 5.2, 5.3), (" talk", 5.3, 5.6),
        (" about", 5.6, 5.9), (" the", 5.9, 6.0), (" new", 6.0, 6.2), (" release", 6.2, 6.6), (" today.", 6.6, 7.0),
    ])

    func testRestartCandidateFeatures() {
        let d = ContentDetector()
        let silent = [Float](repeating: 0.001, count: 2000)
        let c = d.candidates(tracks: [restartPair, []], peaks: [peaks(restartPair), silent])
        // A = "We ... release, um," (words 0..<9), B from word 9
        let pair = c.first { $0.track == 0 && $0.first == 0 && $0.kept == 9 }
        XCTAssertNotNil(pair)
        let f = pair!.features
        XCTAssertEqual(f["lcsFrac"]!, 1.0, accuracy: 1e-9)             // all 8 of A's opening words recur in B, in order
        XCTAssertEqual(f["firstMatch"]!, 0)                               // "we" is a stop word
        XCTAssertEqual(f["fillerBeforeB"]!, 1)
        XCTAssertEqual(f["aNoEnd"]!, 1)
        XCTAssertEqual(f["gapB"]!, 0.7, accuracy: 1e-9)
        XCTAssertEqual(f["startsFiller"]!, 0)
        XCTAssertEqual(f["otherFrac"]!, 0)
        XCTAssertEqual(ContentDetector.reason(f, seconds: 3.6), "restart · 4 s · B repeats A's opening")
        // the filler after a pause starts a phrase too
        XCTAssertTrue(c.contains { $0.first == 8 && $0.kept == 9 } == false, "um -> We is 1.0 s: under the 1.5 s minimum")
        XCTAssertTrue(d.phraseStarts(restartPair, restartPair.map { RestartDetector.norm($0.text) }).contains(8))
    }

    func testDetectProposesNonOverlappingSnappedEdits() {
        // The same restart on each track, 10 s apart: one proposal per track.
        let later = restartPair.map { TranscriptWord(text: $0.text, start: $0.start + 10, end: $0.end + 10) }
        let r = ContentDetector().detect(tracks: [restartPair, later], peaks: [peaks(restartPair), peaks(later)])
        XCTAssertEqual(r.count, 2, "the fixture must yield a proposal on each track")
        XCTAssertEqual(r.map(\.track), [0, 1])
        for (a, b) in zip(r, r.dropFirst()) { XCTAssertLessThanOrEqual(a.end, b.start) }
        for p in r { XCTAssertTrue(p.reason.hasPrefix("restart · ")); XCTAssertGreaterThan(p.end, p.start) }
    }

    func testDetectChecksRestartOverlapAfterSnapping() throws {
        // Contiguous words with no punctuation: a phrase starts only at `from`.
        func run(_ text: String, from: Double) -> [TranscriptWord] {
            text.split(separator: " ").enumerated().map { i, t in
                TranscriptWord(text: " \(t)", start: from + 0.3 * Double(i), end: from + 0.3 * Double(i + 1))
            }
        }
        let opening = "we were going to talk about the new release and then", again = "we were going to talk about the release"
        // Track 0 starts phrases at 1 s and 5 s, and track 1 at 5 s and 9 s. The candidates touch at 5 s.
        let a = run(opening, from: 1) + run(again, from: 5)
        let b = run(opening, from: 5) + run(again, from: 9)
        let d = ContentDetector()
        XCTAssertEqual(d.candidates(tracks: [a, b], peaks: [peaks(a), peaks(b)]).count, 2, "the fixture must have one candidate per track")

        // With the original onsets, both edges at 5 s snap to 4.88 s and the edits only touch.
        let aligned = d.detect(tracks: [a, b], peaks: [peaks(a), peaks(b)])
        XCTAssertEqual(aligned.map(\.track), [0, 1])
        if aligned.count == 2 {
            XCTAssertEqual(aligned[0].end, 4.88, accuracy: 1e-9)
            XCTAssertEqual(aligned[1].start, 4.88, accuracy: 1e-9)
        }

        // The word spans overlap by 50 ms, but delaying track 1's onset leaves a 150 ms gap after snapping.
        let shiftedB = run(opening, from: 4.95) + run(again, from: 9)
        var delayedPeaks = peaks(shiftedB)
        for f in 495..<515 { delayedPeaks[f] = 0.001 }
        let separated = d.detect(tracks: [a, shiftedB], peaks: [peaks(a), delayedPeaks])
        XCTAssertEqual(separated.map(\.track), [0, 1])
        if separated.count == 2 {
            XCTAssertEqual(separated[0].end, 4.88, accuracy: 1e-9)
            XCTAssertEqual(separated[1].start, 5.03, accuracy: 1e-9)
        }

        // Delaying track 0's onset and advancing track 1's onset makes the edits overlap.
        var pa = peaks(a), pb = peaks(b)
        for f in 500..<520 { pa[f] = 0.001 }
        for f in 470..<500 { pb[f] = 0.3 }
        let r = d.detect(tracks: [a, b], peaks: [pa, pb])
        XCTAssertEqual(r.count, 1)
        for (x, y) in zip(r, r.dropFirst()) { XCTAssertLessThanOrEqual(x.end, y.start) }
        let kept = try XCTUnwrap(r.first)
        let spans: [(Int, Double, Double)] = [(0, 0.88, 5.08), (1, 4.68, 8.88)]
        XCTAssertTrue(spans.contains { $0.0 == kept.track && abs($0.1 - kept.start) < 1e-9 && abs($0.2 - kept.end) < 1e-9 },
                      "the kept edit is one of the two snapped spans: \(r)")
    }

    func testDetectDropsARestartWhoseSnappedSpanIsEmpty() {
        // Both search windows include the lowest peak at 1.07 s, and neither has a quiet frame.
        let w = words([(" We", 1.0, 1.1), (" We", 3.0, 3.3)])
        var level = [Float](repeating: 0.3, count: 2000)
        level[107] = 0.1
        let silent = [Float](repeating: 0.001, count: 2000)
        let d = ContentDetector()
        XCTAssertEqual(d.candidates(tracks: [w, []], peaks: [level, silent]).count, 1, "the fixture must have a candidate")
        XCTAssertTrue(d.detect(tracks: [w, []], peaks: [level, silent]).isEmpty)
    }

    func testEditCueStartsAfterTheLastLongPause() {
        let w = words([(" Okay.", 0.5, 0.9), (" So", 3.0, 3.2), (" the", 3.2, 3.4), (" thing", 3.4, 3.8), (" is", 3.8, 4.0),
                       (" let", 4.3, 4.5), (" me", 4.5, 4.6), (" start", 4.6, 4.9), (" over.", 4.9, 5.3), (" The", 6.0, 6.2)])
        let pats = EditCueList(phrases: ["let me start over"]).patterns
        let m = EditCueDetector.detect(tracks: [w, []], patterns: pats)
        XCTAssertEqual(m.count, 1)
        XCTAssertEqual(m[0].startWord, 1); XCTAssertEqual(m[0].start, 3.0); XCTAssertEqual(m[0].end, 5.3)
        XCTAssertFalse(m[0].checkStart)
        // no long pause before the cue: falls back and asks to check the start
        let run = words((0..<20).map { (" word", Double($0) * 0.4, Double($0) * 0.4 + 0.35) } + [(" scratch", 8.0, 8.3), (" that.", 8.3, 8.6)])
        let m2 = EditCueDetector.detect(tracks: [run, []], patterns: EditCueList(phrases: ["scratch that"]).patterns)
        XCTAssertEqual(m2.count, 1); XCTAssertTrue(m2[0].checkStart)
        XCTAssertEqual(m2[0].start, 0.0, accuracy: 1e-9)
        // the list starts empty: nothing is found
        XCTAssertTrue(EditCueDetector.detect(tracks: [w, []], patterns: EditCueList().patterns).isEmpty)
        XCTAssertTrue(EditCueList().phrases.isEmpty)
        XCTAssertEqual(EditCueList.examples.count, 9)
    }

    func testEditCueUsesTheLongestMatchingPhrase() throws {
        let w = words([(" Okay.", 0.5, 0.9), (" So", 3.0, 3.2), (" the", 3.2, 3.4), (" thing", 3.4, 3.8),
                       (" cut", 4.3, 4.5), (" that", 4.5, 4.7), (" out.", 4.7, 5.0), (" The", 6.0, 6.2)])
        // a shorter phrase that is a prefix of a longer one, in either order
        for phrases in [["cut that", "cut that out"], ["cut that out", "cut that"]] {
            let matches = EditCueDetector.detect(tracks: [w, []], patterns: EditCueList(phrases: phrases).patterns)
            XCTAssertEqual(matches.count, 1, "\(phrases)")
            let match = try XCTUnwrap(matches.first, "\(phrases)")
            XCTAssertEqual(match.cueFirst, 4, "\(phrases)")
            XCTAssertEqual(match.cueLast, 6, "\(phrases)")        // through "out."
            XCTAssertEqual(match.end, 5.0, "\(phrases)")
            XCTAssertEqual(match.startWord, 1, "\(phrases)")      // after the long pause
        }
        // the shorter phrase still matches on its own
        let short = words([(" Okay.", 0.5, 0.9), (" So", 3.0, 3.2), (" cut", 4.3, 4.5), (" that.", 4.5, 4.7), (" The", 6.0, 6.2)])
        let matches = EditCueDetector.detect(tracks: [short, []], patterns: EditCueList(phrases: ["cut that", "cut that out"]).patterns)
        XCTAssertEqual(matches.count, 1)
        let match = try XCTUnwrap(matches.first)
        XCTAssertEqual(match.cueLast, 3)
        XCTAssertEqual(match.end, 4.7)
    }

    func testCrosstalkNeedsTwoSecondsWithoutASentenceEnd() {
        var a = [Float](repeating: 0.001, count: 1000), b = a
        for f in 100..<500 { a[f] = 0.3 }
        for f in 200..<480 { b[f] = 0.3 }          // both voiced 2.0-4.8 s
        let quiet = words([(" and", 2.1, 2.3), (" then", 2.3, 2.6)])
        let s = ContentSections.crosstalk(tracks: [quiet, []], peaks: [a, b])
        XCTAssertEqual(s.count, 1)
        XCTAssertEqual(s[0].start, 2.0, accuracy: 1e-9); XCTAssertEqual(s[0].end, 4.8, accuracy: 1e-9)
        let finished = words([(" done.", 3.0, 3.4)])
        XCTAssertTrue(ContentSections.crosstalk(tracks: [finished, []], peaks: [a, b]).isEmpty)
    }

    func testMetaTalkTakesTheSentence() {
        let w = words([(" Right.", 0.5, 0.8), (" Hang", 1.0, 1.2), (" on,", 1.2, 1.4), (" let", 1.5, 1.6), (" me", 1.6, 1.7),
                       (" check.", 1.7, 2.0), (" So", 3.5, 3.7)])
        let s = ContentSections.meta(tracks: [w, []])
        XCTAssertEqual(s.count, 1)
        XCTAssertEqual(s[0].start, 1.0); XCTAssertEqual(s[0].end, 2.2, accuracy: 1e-9)
        XCTAssertEqual(s[0].reason, "meta talk · 1 s")
    }

    func testMetaPhraseNeedsItsWordsTogether() {
        // The other host speaks between "Hold," and "On a different topic."
        for gap in [10.0, 60.0] {
            let a = words([(" Hold,", 1.0, 1.3), (" On", 1.3 + gap, 1.5 + gap), (" a", 1.5 + gap, 1.6 + gap),
                           (" different", 1.6 + gap, 2.0 + gap), (" topic.", 2.0 + gap, 2.4 + gap)])
            let b = words((0..<Int(gap * 2)).map { (" word", 1.5 + Double($0) * 0.5, 1.5 + Double($0) * 0.5 + 0.45) })
            XCTAssertTrue(ContentSections.meta(tracks: [a, b]).isEmpty, "gap \(gap)")
        }
        // A short pause inside the phrase still matches.
        let close = words([(" Hold,", 1.0, 1.3), (" on,", 1.6, 1.8), (" sorry.", 1.8, 2.2)])
        let s = ContentSections.meta(tracks: [close, []])
        XCTAssertEqual(s.count, 1)
        XCTAssertEqual(s.first?.start, 1.0)
        XCTAssertEqual(s.first?.end ?? 0, 2.4, accuracy: 1e-9)
    }

    func testMetaSectionStaysWithinMaxSeconds() {
        // After nearly 30 s of unbroken speech, the next word starts 0.55 s later, past the limit.
        let run = (0..<74).map { index -> (String, Double, Double) in
            let start = 0.4 + Double(index) * 0.4
            return (" word", start, start + 0.35)
        }
        let w = words([(" Hold", 0.0, 0.2), (" on", 0.2, 0.4)] + run + [(" more.", 30.5, 30.9)])
        let s = ContentSections.meta(tracks: [w, []])
        XCTAssertEqual(s.count, 1)
        XCTAssertEqual(s.first?.start, 0.0)
        XCTAssertEqual(s.first?.end ?? 0, 30.0, accuracy: 1e-9)
        XCTAssertEqual(s.first?.reason, "meta talk · 30 s")
    }

    func testMetaPhraseLongerThanMaxSecondsIsSkipped() {
        let w = words([(" Can", 1.0, 1.3), (" you", 1.3, 1.6), (" hear", 1.6, 1.9), (" me?", 1.9, 2.2)])
        let phrases = ["can you hear me"]
        XCTAssertEqual(ContentSections.meta(tracks: [w, []], phrases: phrases).count, 1, "the fixture must match at the default limit")
        XCTAssertTrue(ContentSections.meta(tracks: [w, []], phrases: phrases, maxSeconds: 1).isEmpty)
    }

    func testMetaPhraseFallsBackToShorterMatchWithinMaxSeconds() throws {
        let w = words([(" Can", 1.0, 1.3), (" you", 1.3, 1.6), (" hear", 1.6, 1.9), (" me?", 1.9, 2.2)])
        let sections = ContentSections.meta(tracks: [w, []], maxSeconds: 1)
        XCTAssertEqual(sections.count, 1)
        let section = try XCTUnwrap(sections.first)
        XCTAssertEqual(section.start, 1.0)
        XCTAssertEqual(section.end, 1.9)
    }

    func testMetaPhraseAtMaxSecondsSkipsLeadingContext() throws {
        let w = words([(" Please", 0.0, 0.25), (" hold", 0.25, 0.75), (" on", 0.75, 1.25)])
        let sections = ContentSections.meta(tracks: [w, []], maxSeconds: 1)
        XCTAssertEqual(sections.count, 1)
        let section = try XCTUnwrap(sections.first)
        XCTAssertEqual(section.start, 0.25)
        XCTAssertEqual(section.end, 1.25)
    }

    // MARK: Plan

    func plan(seconds: Double = 20, rate: Double = 1000) -> EditPlan {
        let src = SourceInfo(path: "a", sha256: "x", sampleRate: rate, frames: Int64(seconds * rate))
        return EditPlan(sources: [src, src], settings: .init(), totalFrames: Int64(seconds * rate))
    }

    func testMuteBothMutesBothTracksAndKeepsTime() {
        var p = plan()
        var e = ReviewEdit(content: ContentProposal(kind: .restart, track: 0, start: 2, end: 5, score: 1, reason: "restart · 3 s"), rate: 1000)
        XCTAssertEqual(e.scope, .muteBoth); XCTAssertFalse(e.isEnabled)
        e.isEnabled = true
        p.edits = [e]
        p.updateSegments()
        XCTAssertEqual(p.mutes.map(\.track).sorted(), [0, 1])
        XCTAssertTrue(p.cuts.isEmpty)
        XCTAssertEqual(p.outputFrames, 20_000)
        let cut = p.settingContentCut(e.id, cut: true)
        XCTAssertEqual(cut.cuts.count, 1); XCTAssertEqual(cut.outputFrames, 17_000)
    }

    func testShortEditsNestUnderAContentEdit() {
        var p = plan()
        let long = ReviewEdit(content: ContentProposal(kind: .restart, track: 0, start: 2, end: 8, score: 1, reason: "restart · 6 s"), rate: 1000)
        let inside = ReviewEdit(kind: .repeatPhrase, scope: .both, startFrame: 3000, endFrame: 3500, fadeFrames: 10, isEnabled: false, note: "word said twice")
        let outside = ReviewEdit(kind: .filler, scope: .track(0), startFrame: 9000, endFrame: 9300, fadeFrames: 10, isEnabled: true)
        p.edits = [long, inside, outside]
        p.linkContentEdits()
        XCTAssertEqual(p.contentParent(of: inside)?.id, long.id)
        XCTAssertNil(p.contentParent(of: outside))
        XCTAssertEqual(p.contentChildren(of: long).map(\.id), [inside.id])
        XCTAssertEqual(p.edits[0].note, "restart · 6 s, covers 1 shorter edit")
        XCTAssertEqual(p.edits[1].note, "word said twice, inside a suggested content edit")
        p.linkContentEdits()   // idempotent
        XCTAssertEqual(p.edits[1].note, "word said twice, inside a suggested content edit")
    }

    func testAnAppliedContentEditCoversTheShortEditsInside() {
        var p = plan()
        let long = ReviewEdit(content: ContentProposal(kind: .restart, track: 0, start: 2, end: 8, score: 1, reason: "restart · 6 s"), rate: 1000)
        let inside = ReviewEdit(kind: .repeatPhrase, scope: .both, startFrame: 3000, endFrame: 3500, fadeFrames: 10, isEnabled: false)
        let outside = ReviewEdit(kind: .filler, scope: .track(0), startFrame: 9000, endFrame: 9300, fadeFrames: 10, isEnabled: true)
        p.edits = [long, inside, outside]
        XCTAssertNil(p.coveringContentEdit(of: inside), "a suggestion left off covers nothing")
        XCTAssertEqual(p.coveredEditIDs, [])

        p.edits[0].isEnabled = true
        XCTAssertEqual(p.coveringContentEdit(of: inside)?.id, long.id)
        XCTAssertNil(p.coveringContentEdit(of: outside))
        XCTAssertNil(p.coveringContentEdit(of: p.edits[0]), "a content edit does not cover itself")
        XCTAssertEqual(p.coveredEditIDs, [inside.id])

        p.edits[0].endFrame = 3200
        XCTAssertNil(p.coveringContentEdit(of: inside), "shortening the content edit ends coverage")
        XCTAssertEqual(p.coveredEditIDs, [])

        p.edits[0].endFrame = 8000
        p.edits[0].isEnabled = false
        XCTAssertNil(p.coveringContentEdit(of: inside), "skipping the content edit ends coverage")

        let offSection = ReviewEdit(content: ContentProposal(kind: .contentTrim, track: nil, start: 1, end: 9, score: 1, reason: "crosstalk"), rate: 1000)
        var applied = long
        applied.isEnabled = true
        p.edits = [offSection, applied, inside]
        XCTAssertEqual(p.contentParent(of: inside)?.id, offSection.id)
        XCTAssertEqual(p.coveringContentEdit(of: inside)?.id, applied.id, "coverage skips the earlier unapplied suggestion")
        XCTAssertEqual(p.coveredEditIDs, [inside.id])
    }

    func testSingleTrackContentEditOnlyCoversShortEditsOnThatTrack() {
        var p = plan()
        let restart = ReviewEdit(kind: .restart, scope: .track(0), startFrame: 2000, endFrame: 8000,
                                 fadeFrames: 10, isEnabled: true)
        let sameTrack = ReviewEdit(kind: .flaggedWord, scope: .track(0), startFrame: 3000, endFrame: 3300,
                                   fadeFrames: 0, isEnabled: false)
        let otherTrack = ReviewEdit(kind: .flaggedWord, scope: .track(1), startFrame: 4000, endFrame: 4300,
                                    fadeFrames: 0, isEnabled: false)
        let bothTracks = ReviewEdit(kind: .repeatPhrase, scope: .both, startFrame: 5000, endFrame: 5300,
                                    fadeFrames: 10, isEnabled: false)
        p.edits = [restart, sameTrack, otherTrack, bothTracks]

        XCTAssertEqual(p.coveringContentEdit(of: sameTrack)?.id, restart.id)
        XCTAssertNil(p.coveringContentEdit(of: otherTrack))
        XCTAssertNil(p.coveringContentEdit(of: bothTracks))
        XCTAssertEqual(p.coveredEditIDs, [sameTrack.id])

        p.edits[0].scope = .both
        XCTAssertEqual(p.coveringContentEdit(of: otherTrack)?.id, restart.id)
        XCTAssertEqual(p.coveredEditIDs, [sameTrack.id, otherTrack.id, bothTracks.id])
    }

    func testCoveredEditsAreUnreviewedUntilJudged() {
        var p = plan()
        var long = ReviewEdit(content: ContentProposal(kind: .restart, track: 0, start: 2, end: 8, score: 1, reason: "restart · 6 s"), rate: 1000)
        long.isEnabled = true
        long.decision = .accepted
        func detected(_ kind: ReviewEdit.Kind, _ start: Int64, on: Bool) -> ReviewEdit {
            var e = ReviewEdit(kind: kind, scope: .track(0), startFrame: start, endFrame: start + 300, fadeFrames: 10,
                               isEnabled: on, score: 0.9, confident: true)
            e.proposal = .init(modelID: "m", startFrame: start, endFrame: start + 300, coreStartFrame: nil, coreEndFrame: nil,
                               enabled: on, context: nil, role: nil, flags: [], kind: kind.rawValue)
            return e
        }
        let leftOn = detected(.filler, 3000, on: true)
        let leftOff = detected(.repeatPhrase, 4000, on: false)
        var yes = detected(.filler, 5000, on: true)
        yes.decision = .accepted
        var no = detected(.falseStart, 6000, on: false)
        no.decision = .rejected
        let outside = detected(.filler, 9000, on: true)
        p.edits = [long, leftOn, leftOff, yes, no, outside]

        func label(_ plan: EditPlan, _ e: ReviewEdit) -> String? {
            ReviewLog(plan: plan, app: "test", exported: true).records.first { $0.id == e.id }?.label
        }
        XCTAssertEqual(label(p, leftOn), "unreviewed", "the applied restart already removes the audio")
        XCTAssertEqual(label(p, leftOff), "unreviewed")
        XCTAssertEqual(label(p, yes), "positive", "accepting a covered edit is still an explicit verdict")
        XCTAssertEqual(label(p, no), "negative", "rejecting a covered edit is still an explicit verdict")
        XCTAssertEqual(label(p, outside), "implicit_positive")

        var gone = p
        gone.deletedEdits = [gone.edits.remove(at: 2)]
        XCTAssertEqual(label(gone, leftOff), "negative", "deleting a covered edit is still an explicit verdict")

        p.edits[0].isEnabled = false
        XCTAssertEqual(label(p, leftOn), "implicit_positive", "the untouched confident filler is a weak accept again")
    }

    func testApplyingContentKeepsDecisionsAndDeletions() {
        let a = ReviewEdit(content: ContentProposal(kind: .restart, track: 0, start: 2, end: 5, score: 1, reason: "r"), rate: 1000)
        let b = ReviewEdit(content: ContentProposal(kind: .restart, track: 1, start: 9, end: 12, score: 1, reason: "r"), rate: 1000)
        var p = plan().applyingContent([a, b])
        p.edits[0].isEnabled = true; p.edits[0].decision = .accepted
        p.deletedEdits = [p.edits.remove(at: 1)]
        let again = p.applyingContent([
            ReviewEdit(content: ContentProposal(kind: .restart, track: 0, start: 2, end: 5, score: 1, reason: "r"), rate: 1000),
            ReviewEdit(content: ContentProposal(kind: .restart, track: 1, start: 9, end: 12, score: 1, reason: "r"), rate: 1000),
        ])
        XCTAssertEqual(again.edits.count, 1)
        XCTAssertEqual(again.edits[0].decision, .accepted)
        XCTAssertEqual(again.clearingContent().edits.count, 0)
    }

    func testRerunMatchesAnEditByWhatTheDetectorProposed() {
        func restart() -> ReviewEdit {
            ReviewEdit(content: ContentProposal(kind: .restart, track: 0, start: 2, end: 5, score: 1, reason: "r"), rate: 1000)
        }

        // An accepted cough keeps its identity and decision when the restart is found again.
        var p = plan().applyingContent([restart()])
        let id = p.edits[0].id
        p.edits[0].kind = .cough
        p.edits[0].isEnabled = true
        p.edits[0].decision = .accepted
        let again = p.applyingContent([restart()])
        XCTAssertEqual(again.edits.map(\.id), [id], "no new Long restart over the same span")
        XCTAssertEqual(again.edits.first?.kind, .cough)
        XCTAssertEqual(again.edits.first?.decision, .accepted)
        XCTAssertEqual(p.applyingContent([]).edits.map(\.id), [id])

        // An edit changed to another content type also survives with its decision.
        var cue = plan().applyingContent([restart()])
        let cueID = cue.edits[0].id
        cue.edits[0].kind = .editCue
        cue.edits[0].decision = .accepted
        let cueAgain = cue.applyingContent([restart()])
        XCTAssertEqual(cueAgain.edits.map(\.id), [cueID])
        XCTAssertEqual(cueAgain.edits.first?.kind, .editCue)
        XCTAssertEqual(cueAgain.edits.first?.decision, .accepted)
        XCTAssertEqual(cue.applyingContent([]).edits.map(\.id), [cueID])

        // Deleting an edit after changing its type suppresses the original suggestion.
        var gone = plan().applyingContent([restart()])
        gone.edits[0].kind = .cough
        gone.deletedEdits = [gone.edits.remove(at: 0)]
        let goneAgain = gone.applyingContent([restart()])
        XCTAssertTrue(goneAgain.edits.isEmpty)
        XCTAssertEqual(goneAgain.deletedEdits.count, 1)
    }

    func testARunLeavesTheSectionsOfADetectorThatIsOffAlone() {
        func trim(_ what: String, _ start: Double, _ end: Double) -> ReviewEdit {
            ReviewEdit(content: ContentProposal(kind: .contentTrim, track: what == "meta" ? 0 : nil, start: start, end: end, score: 1,
                                                reason: what, flags: [what]), rate: 1000)
        }
        // a first run with both on: one meta section, two crosstalk sections; one crosstalk is accepted, one deleted
        var p = plan().applyingContent([trim("meta", 1, 2), trim("crosstalk", 5, 8), trim("crosstalk", 12, 15)],
                                       kinds: [.contentTrim], sections: ["meta", "crosstalk"])
        let accepted = p.edits.firstIndex { $0.proposal?.startFrame == 5000 }!
        p.edits[accepted].isEnabled = true; p.edits[accepted].decision = .accepted
        p.deletedEdits = [p.edits.remove(at: p.edits.firstIndex { $0.proposal?.startFrame == 12000 }!)]

        // crosstalk switched off: the run looks for meta talk only and finds a different section
        let metaOnly = p.applyingContent([trim("meta", 3, 4)], kinds: [.contentTrim], sections: ["meta"])
        XCTAssertEqual(metaOnly.edits.map { $0.proposal?.startFrame }, [3000, 5000], "new meta in, old meta out, crosstalk stays")
        XCTAssertEqual(metaOnly.edits.last?.decision, .accepted)
        XCTAssertEqual(metaOnly.edits.last?.isEnabled, true)
        XCTAssertEqual(metaOnly.deletedEdits.count, 1, "a crosstalk section you deleted stays deleted")

        // crosstalk back on and found again: the accepted one keeps its decision, the deleted one does not come back
        let both = metaOnly.applyingContent([trim("meta", 3, 4), trim("crosstalk", 5, 8), trim("crosstalk", 12, 15)],
                                            kinds: [.contentTrim], sections: ["meta", "crosstalk"])
        XCTAssertEqual(both.edits.map { $0.proposal?.startFrame }, [3000, 5000])
        XCTAssertEqual(both.edits.last?.decision, .accepted)

        // crosstalk only, nothing found: its sections go, meta stays
        let crosstalkOnly = both.applyingContent([], kinds: [.contentTrim], sections: ["crosstalk"])
        XCTAssertEqual(crosstalkOnly.edits.map { $0.proposal?.startFrame }, [3000])

        // no `sections`: both sorts are replaced, as before
        XCTAssertEqual(both.applyingContent([], kinds: [.contentTrim]).edits.count, 0)
    }

    func testReviewLogRoundTripsNewKindsAndMuteBoth() throws {
        var p = plan()
        var e = ReviewEdit(content: ContentProposal(kind: .editCue, track: 1, start: 2, end: 5, score: 1, reason: "edit cue · 3 s"), rate: 1000)
        e.isEnabled = true; e.decision = .adjusted; e.startFrame = 2100
        let trim = ReviewEdit(content: ContentProposal(kind: .contentTrim, track: nil, start: 7, end: 9, score: 1, reason: "crosstalk · 2 s"), rate: 1000, cut: true)
        p.edits = [e, trim]
        let log = ReviewLog(plan: p, app: "test", exported: true)
        let data = try JSONEncoder().encode(log)
        let back = try JSONDecoder().decode(ReviewLog.self, from: data).restoredEdits(sampleRate: 1000).edits
        XCTAssertEqual(back.map(\.kind), [.editCue, .contentTrim])
        XCTAssertEqual(back.map(\.scope), [.muteBoth, .both])
        XCTAssertEqual(back[0].startFrame, 2100); XCTAssertEqual(back[0].decision, .adjusted)
        XCTAssertEqual(back[0].proposal?.kind, "editCue")
        XCTAssertEqual(log.records[0].label, "positive")
        // an older record (no muteBoth field, track nil) is still a cut
        var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        var recs = json["records"] as! [[String: Any]]
        recs[0].removeValue(forKey: "muteBoth")
        json["records"] = recs
        let old = try JSONDecoder().decode(ReviewLog.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(old.restoredEdits(sampleRate: 1000).edits[0].scope, .both)
        // ReviewEdit itself round-trips the new scope
        let one = try JSONDecoder().decode(ReviewEdit.self, from: JSONEncoder().encode(e))
        XCTAssertEqual(one.scope, .muteBoth); XCTAssertEqual(one.kind, .editCue)
    }

    func testOldReviewEditStillDecodes() throws {
        let json = """
        {"id":"\(UUID().uuidString)","kind":"falseStart","scope":{"both":{}},"startFrame":10,"endFrame":20,"fadeFrames":1,"isEnabled":false}
        """
        let e = try JSONDecoder().decode(ReviewEdit.self, from: Data(json.utf8))
        XCTAssertEqual(e.scope, .both); XCTAssertEqual(e.kind, .falseStart)
    }

    // MARK: Join check (real audio: tone bursts as speech)

    func testClearingJoinWarningsKeepsOtherFlagsAndTheReason() {
        var e = ReviewEdit(content: ContentProposal(kind: .restart, track: 0, start: 2, end: 5, score: 1,
                                                    reason: "restart · 3 s", flags: ["meta"]), rate: 1000)
        e.proposal?.flags += ["join:gapStays", "join:clipsWord"]
        e.note += ", " + JoinCheck.Warning.gapStays.text + ", " + JoinCheck.Warning.clipsWord.text
        XCTAssertEqual(e.joinWarnings, [.gapStays, .clipsWord])
        e.clearJoinWarnings()
        XCTAssertTrue(e.joinWarnings.isEmpty)
        XCTAssertEqual(e.proposal?.flags, ["meta", "track0"])
        XCTAssertEqual(e.note, "restart · 3 s")
        var plain = ReviewEdit(kind: .filler, scope: .track(0), startFrame: 0, endFrame: 100, fadeFrames: 10,
                               isEnabled: true, note: "a, , b")
        plain.clearJoinWarnings()
        XCTAssertEqual(plain.note, "a, , b", "edits without warnings are left alone")
    }

    func testClearingJoinWarningsFromAnEditWithoutAProposal() {
        let warning = JoinCheck.Warning.gapStays.text
        var edit = ReviewEdit(kind: .restart, scope: .muteBoth, startFrame: 0, endFrame: 100, fadeFrames: 10,
                              isEnabled: true, note: "added manually, \(warning), may clip a word here")
        edit.clearJoinWarnings()
        XCTAssertNil(edit.proposal)
        XCTAssertEqual(edit.note, "added manually, may clip a word here")
    }

    let rate = 16_000.0
    lazy var dir: URL = {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("content-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    func track(_ name: String, seconds: Double, bursts: [(Double, Double)], level: Float = 0.2,
               pulse: (start: Double, end: Double, level: Float)? = nil) throws -> URL {
        var x = [Float](repeating: 0, count: Int(seconds * rate))
        for i in x.indices { x[i] = Float.random(in: -0.0003...0.0003) }   // room tone
        for (a, b) in bursts {
            for i in Int(a * rate)..<Int(b * rate) { x[i] = level * Float(sin(2 * Double.pi * 220 * Double(i) / rate)) }
        }
        if let pulse {
            for i in Int(pulse.start * rate)..<Int(pulse.end * rate) { x[i] = pulse.level }
        }
        let url = dir.appendingPathComponent(name)
        try AutoEditSession.writeWAV(x, rate: rate, to: url)
        return url
    }

    func testJoinCheck() throws {
        // First host: speech 0-2 s, abandoned A 3-5 s, B 6.5-9 s. Second host: quiet, or a backchannel across B's start.
        let a = try track("a.wav", seconds: 12, bursts: [(0, 2), (3, 5), (6.5, 9)])
        let quiet = try track("b.wav", seconds: 12, bursts: [])
        let session = try AutoEditSession(tracks: [a, quiet])
        let p = try session.load()
        func f(_ s: Double) -> Int64 { Int64(s * rate) }
        // clean: from the pause before A to just before B
        let clean = session.joinCheck(p, start: f(2.6), end: f(6.3), speaker: 0)
        XCTAssertEqual(clean.warnings, [])
        XCTAssertNotNil(clean.tightenStart)
        XCTAssertLessThanOrEqual(clean.tightenStart!, f(2.6)); XCTAssertGreaterThanOrEqual(clean.tightenEnd!, f(6.3))
        // the edge lands inside A: a word is clipped
        XCTAssertTrue(session.joinCheck(p, start: f(4.0), end: f(6.3), speaker: 0).warnings.contains(.clipsWord))
        // the other host talks across B's edge
        let busy = try track("c.wav", seconds: 12, bursts: [(6.0, 6.8)])
        let s2 = try AutoEditSession(tracks: [a, busy])
        let p2 = try s2.load()
        let w = s2.joinCheck(p2, start: f(2.6), end: f(6.3), speaker: 0).warnings
        XCTAssertTrue(w.contains(.otherHostCut))
        // checkingJoins writes the warnings into the edit (flags and note)
        var plan = p2
        plan.edits = [ReviewEdit(content: ContentProposal(kind: .restart, track: 0, start: 2.6, end: 6.3, score: 1, reason: "restart · 4 s"), rate: rate)]
        let checked = s2.checkingJoins(plan)
        XCTAssertTrue(checked.edits[0].joinWarnings.contains(.otherHostCut))
        XCTAssertTrue(checked.edits[0].note.hasPrefix("restart · 4 s, "))
        // Tighten closes the muted gap once the edit is on
        var on = p
        var e = ReviewEdit(content: ContentProposal(kind: .restart, track: 0, start: 2.6, end: 6.3, score: 1, reason: "r"), rate: rate)
        e.isEnabled = true
        on.edits = [e]
        let tight = session.tighten(on)
        XCTAssertLessThan(Double(tight.outputFrames) / rate, 12 - 3.5)
    }

    // MARK: Edges of the recording, incomplete transcripts

    func testMetaPhraseThatEndsTheRecordingStaysInsideIt() throws {
        // "are we recording?" is the last thing said, 50 ms before the audio stops, after a quiet stretch.
        // The section's end is padded 200 ms past the last word, which is past the end of the audio.
        let a = try track("end-a.wav", seconds: 12, bursts: [(0, 2), (10.7, 11.95)])
        let quiet = try track("end-b.wav", seconds: 12, bursts: [])
        let session = try AutoEditSession(tracks: [a, quiet])
        let plan = try session.load()
        let w = words([(" So", 0.2, 0.5), (" that's", 0.6, 0.9), (" it.", 1.0, 1.6), (" Hold", 10.7, 11.0), (" on,", 11.0, 11.3),
                       (" are", 11.3, 11.5), (" we", 11.5, 11.7), (" recording?", 11.7, 11.95)])
        XCTAssertGreaterThan(try XCTUnwrap(ContentSections.meta(tracks: [w, []]).first).end, 12, "the fixture must reach past the audio")
        var options = ContentPassOptions()
        options.longRestarts = false
        let out = session.detectContent(plan, transcript: Transcript(engine: "test", locale: "en_US", tracks: [w, []]), options: options)
        let trims = out.edits.filter { $0.kind == .contentTrim }
        XCTAssertEqual(trims.count, 1)
        XCTAssertEqual(trims.first?.endFrame, plan.totalFrames)
        XCTAssertEqual(trims.first?.proposal?.endFrame, plan.totalFrames)
        XCTAssertEqual(trims.first?.startFrame, Int64(10.7 * rate))
    }

    func testJoinCheckAcceptsARangeThatReachesOutsideTheRecording() throws {
        let a = try track("out-a.wav", seconds: 12, bursts: [(0, 2), (10.7, 11.95)])
        let quiet = try track("out-b.wav", seconds: 12, bursts: [])
        let session = try AutoEditSession(tracks: [a, quiet])
        let plan = try session.load()
        func f(_ s: Double) -> Int64 { Int64(s * rate) }
        let inside = session.joinCheck(plan, start: f(10.5), end: plan.totalFrames, speaker: 0)
        XCTAssertEqual(session.joinCheck(plan, start: f(10.5), end: f(12.15), speaker: 0), inside)
        XCTAssertEqual(session.joinCheck(plan, start: f(10.5), end: f(40), speaker: nil),
                       session.joinCheck(plan, start: f(10.5), end: plan.totalFrames, speaker: nil))
        _ = session.joinCheck(plan, start: f(-3), end: f(1), speaker: 0)
        _ = session.joinCheck(plan, start: f(30), end: f(31), speaker: 0)
    }

    func testJoinCheckSeesThatTightenLeavesTheLeadInAndTail() throws {
        func f(_ s: Double) -> Int64 { Int64(s * rate) }
        let quiet = try track("edge-b.wav", seconds: 12, bursts: [])
        // The quiet across each edit reaches the start or end of the recording.
        let cases: [([(Double, Double)], Double, Double)] = [
            ([(0.5, 2.0), (3.0, 9.0)], 0, 2.3),      // lead-in inside the window (a cue whose start fell back to 0)
            ([(4.5, 6.0), (7.0, 9.0)], 4.2, 6.3),    // lead-in longer than the 3 s window
            ([(0, 9.0), (9.5, 11.0)], 9.2, 11.2),    // tail inside the window
            ([(0, 5.0), (5.5, 7.0)], 5.2, 7.2),      // tail longer than the 3 s window
        ]
        for (i, (bursts, s, e)) in cases.enumerated() {
            let a = try track("edge-a\(i).wav", seconds: 12, bursts: bursts)
            let session = try AutoEditSession(tracks: [a, quiet])
            let plan = try session.load()
            let check = session.joinCheck(plan, start: f(s), end: f(e), speaker: 0)
            XCTAssertEqual(check.warnings, [.gapStays], "case \(i)")
            XCTAssertNil(check.tightenStart, "case \(i)")
            XCTAssertNil(check.tightenEnd, "case \(i)")
            // Tighten itself leaves the gap once the edit is on.
            var on = plan
            var edit = ReviewEdit(content: ContentProposal(kind: .editCue, track: 0, start: s, end: e, score: 1, reason: "edit cue"), rate: rate)
            edit.isEnabled = true
            on.edits = [edit]
            XCTAssertEqual(session.tighten(on).tightenCuts, [], "case \(i)")
        }
    }

    func testJoinCheckMeasuresTheLeadInOnTightensRMSGrid() throws {
        let settings = AutoEditSettings()
        let pulseLevel = 1.2 * Float(pow(10, settings.tightenThresholdDB / 20))
        // The pulse straddles two bins, so neither bin exceeds the Tighten threshold.
        let a = try track("grid-a.wav", seconds: 10, bursts: [(4.5, 5.5), (7, 10)], pulse: (0.995, 1.005, pulseLevel))
        let b = try track("grid-b.wav", seconds: 10, bursts: [])
        let session = try AutoEditSession(tracks: [a, b])
        let plan = try session.load(settings: settings)
        assertJoinTighten(session, plan, edit: 4.005..<6.005, cut: nil)
    }

    func testJoinCheckUsesTheFirstLoudBinAtTheEndOfTheRecording() throws {
        let cases = [(seconds: 9.010, loudStart: 9.005, cutEnd: 8.8),
                     (seconds: 9.009, loudStart: 9.005, cutEnd: 8.8),
                     (seconds: 10.205, loudStart: 10.200, cutEnd: 10.0)]
        for (seconds, loudStart, cutEnd) in cases {
            let a = try track("last-bin-a.wav", seconds: seconds, bursts: [(0, 2), (4.5, 5.5), (loudStart, seconds)])
            let b = try track("last-bin-b.wav", seconds: seconds, bursts: [])
            let session = try AutoEditSession(tracks: [a, b])
            let plan = try session.load()
            assertJoinTighten(session, plan, edit: 4..<6.005, cut: 2.2..<cutEnd)
        }
    }

    func testKeptPauseLongerThanTheQuietRunMakesNoCut() throws {
        // The first and last 10 ms are loud. The 0.99 s quiet run exceeds the minimum pause.
        var settings = AutoEditSettings()
        settings.minimumPauseSeconds = 0.8
        settings.keptPauseSeconds = 2.4
        let a = try track("kept-a.wav", seconds: 1.01, bursts: [(0, 0.01), (1.0, 1.01)])
        let b = try track("kept-b.wav", seconds: 1.01, bursts: [])
        let session = try AutoEditSession(tracks: [a, b])
        let plan = try session.load(settings: settings)
        assertJoinTighten(session, plan, edit: 0.2..<0.9, cut: nil)

        // A run exactly as long as the kept pause stays intact. One extra frame can be removed.
        var p = plan
        p.settings.minimumPauseSeconds = 0.5
        p.settings.keptPauseSeconds = 0.99        // 15840 frames, the run 160..<16000
        XCTAssertNil(AutoEditSession.pauseCut(160, 16_000, plan: p))
        XCTAssertEqual(AutoEditSession.pauseCut(160, 16_001, plan: p), Cut(startFrame: 8_080, endFrame: 8_081))
    }

    func testJoinCheckCountsMovedAudioInTheLeadIn() throws {
        let a = try track("move-a.wav", seconds: 12, bursts: [(6.4, 7.6), (9, 12)])
        let b = try track("move-b.wav", seconds: 12, bursts: [(11, 12)])
        let session = try AutoEditSession(tracks: [a, b])
        var plan = try session.load()
        plan.moves = [Move(track: 1, startFrame: 176_000, endFrame: 192_000, anchorFrame: 16_000,
                           offsetFrames: 0, fadeFrames: 0)]
        assertJoinTighten(session, plan, edit: 6..<8, cut: 2.2..<8.8)

        // A clip moved into inserted silence does not interrupt the source-frame quiet run.
        plan.gaps = [Gap(atFrame: 16_000, lengthFrames: 16_000)]
        plan.moves[0].offsetFrames = -16_000
        plan.updateSegments()
        assertJoinTighten(session, plan, edit: 6..<8, cut: nil)
    }

    private func assertJoinTighten(_ session: AutoEditSession, _ plan: EditPlan, edit: Range<Double>, cut: Range<Double>?,
                                   file: StaticString = #filePath, line: UInt = #line) {
        func frame(_ seconds: Double) -> Int64 { Int64((seconds * rate).rounded()) }
        let expected = cut.map { Cut(startFrame: frame($0.lowerBound), endFrame: frame($0.upperBound)) }
        let check = session.joinCheck(plan, start: frame(edit.lowerBound), end: frame(edit.upperBound), speaker: 0)
        XCTAssertEqual(check.warnings, expected == nil ? [.gapStays] : [], file: file, line: line)
        XCTAssertEqual(check.tightenStart, expected?.startFrame, file: file, line: line)
        XCTAssertEqual(check.tightenEnd, expected?.endFrame, file: file, line: line)

        var on = plan
        let proposal = ContentProposal(kind: .editCue, track: 0, start: edit.lowerBound, end: edit.upperBound,
                                       score: 1, reason: "edit cue")
        var enabled = ReviewEdit(content: proposal, rate: rate)
        enabled.isEnabled = true
        on.edits.append(enabled)
        XCTAssertEqual(session.tighten(on).tightenCuts, expected.map { [$0] } ?? [], file: file, line: line)
    }

    func testProposalClampedToTheRecording() {
        let p = ContentProposal(kind: .contentTrim, track: 0, start: 10.7, end: 12.15, score: 1, reason: "meta talk · 1 s")
        XCTAssertEqual(p.clamped(to: 12)?.end, 12)
        XCTAssertEqual(p.clamped(to: 12)?.start, 10.7)
        XCTAssertEqual(p.clamped(to: 20), p)
        XCTAssertNil(p.clamped(to: 10.7))
        XCTAssertNil(p.clamped(to: 5))
    }

    func testRestartDetectionWithoutBothTracksProposesNothing() {
        // A transcript or level data for one track only (a damaged cache): no candidates, no crash.
        let level = peaks(restartPair)
        XCTAssertFalse(ContentDetector().candidates(tracks: [restartPair, []], peaks: [level, level]).isEmpty)
        XCTAssertEqual(ContentDetector().candidates(tracks: [restartPair], peaks: [level]).count, 0)
        XCTAssertEqual(ContentDetector().candidates(tracks: [restartPair, []], peaks: [level]).count, 0)
        XCTAssertEqual(ContentDetector().detect(tracks: [restartPair], peaks: [level, level]).count, 0)
        var options = ContentPassOptions()
        options.sections = false
        XCTAssertEqual(ContentPass.proposals(transcript: Transcript(engine: "test", locale: "en_US", tracks: [restartPair]),
                                             peaks: [level], options: options), [])
    }

    func testSectionsTakeThePlacesRestartsLeave() {
        // Five separate meta talk sentences on the second track, 2 s apart (each section ends 0.2 s after its last word).
        let meta = words([(" Hang", 10.0, 10.2), (" on.", 10.2, 10.5),
                          (" Hold", 12.0, 12.2), (" on.", 12.2, 12.5),
                          (" Can", 14.0, 14.2), (" you", 14.2, 14.3), (" hear", 14.3, 14.5), (" me?", 14.5, 14.8),
                          (" My", 16.0, 16.2), (" dog.", 16.2, 16.6),
                          (" One", 18.0, 18.2), (" second.", 18.2, 18.7)])
        let transcript = Transcript(engine: "test", locale: "en_US", tracks: [restartPair, meta])
        let level = [peaks(restartPair), peaks(meta)]
        XCTAssertEqual(ContentSections.meta(tracks: [restartPair, meta]).count, 5, "the fixture must have five sections")
        XCTAssertFalse(ContentDetector().detect(tracks: [restartPair, meta], peaks: level).isEmpty, "the fixture must have restarts")

        // long restarts off: sections take every place, not just two
        var off = ContentPassOptions()
        off.longRestarts = false
        let all = ContentPass.proposals(transcript: transcript, peaks: level, options: off)
        XCTAssertEqual(off.maxPerEpisode, 10)
        XCTAssertEqual(all.map(\.kind), Array(repeating: .contentTrim, count: 5))
        XCTAssertEqual(all.map(\.start), [10, 12, 14, 16, 18])
        XCTAssertTrue(all.allSatisfy { $0.flags == ["meta"] })

        // long restarts on: restarts leave two places for sections and take the rest
        var on = ContentPassOptions()
        on.maxPerEpisode = 3
        let mixed = ContentPass.proposals(transcript: transcript, peaks: level, options: on)
        XCTAssertEqual(mixed.filter { $0.kind == .restart }.count, 1)
        XCTAssertEqual(mixed.filter { $0.kind == .contentTrim }.count, 2)

        // a budget of two goes to sections entirely
        on.maxPerEpisode = 2
        let tight = ContentPass.proposals(transcript: transcript, peaks: level, options: on)
        XCTAssertEqual(tight.filter { $0.kind == .restart }.count, 0)
        XCTAssertEqual(tight.filter { $0.kind == .contentTrim }.count, 2)
    }
}
