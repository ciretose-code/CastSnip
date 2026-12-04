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
        let silent = [Float](repeating: 0.001, count: 2000)
        let r = ContentDetector().detect(tracks: [restartPair, []], peaks: [peaks(restartPair), silent])
        XCTAssertFalse(r.isEmpty)
        for (a, b) in zip(r, r.dropFirst()) { XCTAssertLessThanOrEqual(a.end, b.start) }
        for p in r { XCTAssertTrue(p.reason.hasPrefix("restart · ")); XCTAssertGreaterThan(p.end, p.start) }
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

    let rate = 16_000.0
    lazy var dir: URL = {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("content-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    func track(_ name: String, seconds: Double, bursts: [(Double, Double)], level: Float = 0.2) throws -> URL {
        var x = [Float](repeating: 0, count: Int(seconds * rate))
        for i in x.indices { x[i] = Float.random(in: -0.0003...0.0003) }   // room tone
        for (a, b) in bursts {
            for i in Int(a * rate)..<Int(b * rate) { x[i] = level * Float(sin(2 * Double.pi * 220 * Double(i) / rate)) }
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
}
