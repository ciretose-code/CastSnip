import XCTest
@testable import AutoEditKit

/// Flagged Words: matching, the plan layer, links to restarts, privacy of the notes and
/// the review log. Made-up words only.
final class FlaggedWordTests: XCTestCase {
    /// Words spaced 0.4 s apart from `start`, each 0.3 s long.
    func words(_ text: String, from start: Double = 1) -> [TranscriptWord] {
        text.split(separator: " ").enumerated().map { i, w in
            TranscriptWord(text: " " + w, start: start + Double(i) * 0.4, end: start + Double(i) * 0.4 + 0.3)
        }
    }

    let zorblax = FlaggedTerm(term: "Zorblax")
    let rate = 16000.0

    func plan(_ edits: [ReviewEdit] = []) -> EditPlan {
        var p = EditPlan(sources: [SourceInfo(path: "a", sha256: "a", sampleRate: rate, frames: 160000),
                                   SourceInfo(path: "b", sha256: "b", sampleRate: rate, frames: 160000)],
                         settings: .init(), totalFrames: 160000)
        p.edits = edits
        return p
    }

    // MARK: Normalizing and matching

    func testNormalize() {
        XCTAssertEqual(FlaggedWordDetector.normalize(" Zorblax's,"), "zorblax")
        XCTAssertEqual(FlaggedWordDetector.normalize("Zorblax\u{2019}s"), "zorblax")
        XCTAssertEqual(FlaggedWordDetector.normalize("Quindles'"), "quindles")
        XCTAssertEqual(FlaggedWordDetector.normalize("Zörbläx!"), "zorblax")
        XCTAssertEqual(FlaggedWordDetector.normalize("\"O'Vrell.\""), "ovrell")
        XCTAssertEqual(FlaggedWordDetector.tokens(" Mirt-Vandel  Pox "), ["mirt", "vandel", "pox"])
    }

    func testExactMatchIsCaseAndPunctuationBlind() {
        let w = words("and then Zorblax's bike was")
        let m = FlaggedWordDetector.detect(tracks: [[], w], terms: [zorblax])
        XCTAssertEqual(m.count, 1)
        XCTAssertEqual(m[0].track, 1); XCTAssertTrue(m[0].exact); XCTAssertEqual(m[0].score, 1)
        XCTAssertEqual(m[0].firstWord, 2); XCTAssertEqual(m[0].lastWord, 2)
        XCTAssertEqual(m[0].start, w[2].start); XCTAssertEqual(m[0].end, w[2].end)
    }

    func testMultiWordTermNeedsContiguousWordsOnOneTrack() {
        let term = FlaggedTerm(term: "Mirt Vandel")
        XCTAssertEqual(FlaggedWordDetector.detect(tracks: [words("so Mirt Vandel said")], terms: [term]).map(\.firstWord), [1])
        XCTAssertTrue(FlaggedWordDetector.detect(tracks: [words("so Mirt and Vandel said")], terms: [term]).isEmpty)
        // split across the two tracks: no match
        XCTAssertTrue(FlaggedWordDetector.detect(tracks: [words("so Mirt"), words("Vandel said", from: 2)], terms: [term]).isEmpty)
        // joined or split differently by the transcriber
        let joined = FlaggedWordDetector.detect(tracks: [words("so Mirtvandel said")], terms: [term])
        XCTAssertEqual(joined.count, 1); XCTAssertTrue(joined[0].exact)
        let split = FlaggedWordDetector.detect(tracks: [words("hi Zorb lax there")], terms: [zorblax])
        XCTAssertEqual(split.map(\.firstWord), [1]); XCTAssertEqual(split.map(\.lastWord), [2])
    }

    func testVariantsAreExtraTerms() {
        let term = FlaggedTerm(term: "Zorblax", variants: ["Sorblocks", "Zee Bee"])
        let m = FlaggedWordDetector.detect(tracks: [words("Sorblocks and zee bee")], terms: [term])
        XCTAssertEqual(m.count, 2)
        XCTAssertTrue(m.allSatisfy(\.exact)); XCTAssertTrue(m.allSatisfy { $0.termIndex == 0 })
        var t = FlaggedTerm(term: "Zorblax")
        t.variantsText = " Sorblocks,, Zee Bee ,"
        XCTAssertEqual(t.variants, ["Sorblocks", "Zee Bee"])
        XCTAssertEqual(t.variantsText, "Sorblocks, Zee Bee")
    }

    func testFuzzyIsConservative() {
        XCTAssertEqual(FlaggedWordDetector.allowedDistance(letters: 4), 0)
        XCTAssertEqual(FlaggedWordDetector.allowedDistance(letters: 5), 1)
        XCTAssertEqual(FlaggedWordDetector.allowedDistance(letters: 7), 1)
        XCTAssertEqual(FlaggedWordDetector.allowedDistance(letters: 8), 2)
        // short term: exact only
        XCTAssertTrue(FlaggedWordDetector.detect(tracks: [words("the Quib went")], terms: [FlaggedTerm(term: "Quif")]).isEmpty)
        // 7 letters: one edit is a close match, two are not
        let close = FlaggedWordDetector.detect(tracks: [words("met Zorblix today")], terms: [zorblax])
        XCTAssertEqual(close.count, 1)
        XCTAssertFalse(close[0].exact); XCTAssertEqual(close[0].distance, 1)
        XCTAssertEqual(close[0].score, 1 - 1 / 7, accuracy: 1e-6)
        XCTAssertTrue(FlaggedWordDetector.detect(tracks: [words("met Zarblix today")], terms: [zorblax]).isEmpty)
        // 8+ letters: two edits
        let long = FlaggedTerm(term: "Quindlewort")
        XCTAssertEqual(FlaggedWordDetector.detect(tracks: [words("a Quindelwort b")], terms: [long]).count, 1)
        XCTAssertTrue(FlaggedWordDetector.detect(tracks: [words("a Quindelwart b")], terms: [long]).isEmpty)
        // first letter must agree
        XCTAssertTrue(FlaggedWordDetector.detect(tracks: [words("met Xorblax today")], terms: [zorblax]).isEmpty)
    }

    func testExactBeatsOverlappingCloseMatch() {
        let terms = [FlaggedTerm(term: "Zorblix"), zorblax]
        let m = FlaggedWordDetector.detect(tracks: [words("hello Zorblax")], terms: terms)
        XCTAssertEqual(m.count, 1)
        XCTAssertTrue(m[0].exact); XCTAssertEqual(m[0].termIndex, 1)
    }

    // MARK: Plan layer

    func testFlaggedEditIsOffPaddedOnTheSpeakersTrackWithAGenericNote() {
        let w = words("hi Zorblax there", from: 0.05)
        let t = Transcript(engine: "test", locale: "en-US", tracks: [[], w])
        let p = plan().applyingFlaggedWords(transcript: t, terms: [zorblax])
        XCTAssertEqual(p.edits.count, 1)
        let e = p.edits[0]
        XCTAssertEqual(e.kind, .flaggedWord); XCTAssertEqual(e.scope, .track(1))
        XCTAssertFalse(e.isEnabled); XCTAssertNil(e.decision)
        XCTAssertEqual(e.proposal?.modelID, "flagged-words-v1"); XCTAssertEqual(e.proposal?.kind, "flaggedWord")
        XCTAssertEqual(e.note, "Flagged word")
        XCTAssertEqual(e.startFrame, Int64(((w[1].start - 0.15) * rate).rounded()))
        XCTAssertEqual(e.endFrame, Int64(((w[1].end + 0.15) * rate).rounded()))
        XCTAssertTrue(p.mutes.isEmpty, "a flag never mutes on its own")
        // clamped at the start of the audio
        let early = plan().applyingFlaggedWords(transcript: Transcript(engine: "t", locale: "en", tracks: [words("Zorblax", from: 0.05)]),
                                                terms: [zorblax])
        XCTAssertEqual(early.edits[0].startFrame, 0)
        // and at the end
        let late = plan().applyingFlaggedWords(transcript: Transcript(engine: "t", locale: "en", tracks: [words("Zorblax", from: 9.6)]),
                                               terms: [zorblax])
        XCTAssertEqual(late.edits[0].endFrame, 160000)
    }

    func testCloseMatchSaysSoButNotTheTerm() {
        let t = Transcript(engine: "test", locale: "en-US", tracks: [words("met Zorblix today")])
        let e = plan().applyingFlaggedWords(transcript: t, terms: [zorblax]).edits[0]
        XCTAssertEqual(e.note, "Flagged word, close match")
        XCTAssertFalse(e.confident)
        XCTAssertFalse(e.note.lowercased().contains("zorbl"))
    }

    func testRerunKeepsDecisionsDeletionsAndUserEdits() {
        let t = Transcript(engine: "test", locale: "en-US", tracks: [words("Zorblax one two three four Zorblax five"), []])
        let mine = ReviewEdit(kind: .flaggedWord, scope: .track(1), startFrame: 100, endFrame: 900, fadeFrames: 10, isEnabled: false)
        var p = plan([mine]).applyingFlaggedWords(transcript: t, terms: [zorblax])
        XCTAssertEqual(p.edits.filter(\.isDetectedFlag).count, 2)
        let first = p.edits.first(where: \.isDetectedFlag)!
        p.edits[p.edits.firstIndex { $0.id == first.id }!].isEnabled = true
        p.edits[p.edits.firstIndex { $0.id == first.id }!].decision = .accepted
        let second = p.edits.filter(\.isDetectedFlag)[1]
        p.edits.removeAll { $0.id == second.id }
        p.deletedEdits.append(second)

        let again = p.applyingFlaggedWords(transcript: t, terms: [zorblax])
        XCTAssertTrue(again.edits.contains(mine))
        let kept = again.edits.filter(\.isDetectedFlag)
        XCTAssertEqual(kept.map(\.id), [first.id])
        XCTAssertEqual(kept[0].decision, .accepted); XCTAssertTrue(kept[0].isEnabled)
        XCTAssertEqual(again.deletedEdits.map(\.id), [second.id], "a deleted flag stays deleted")

        // a term removed from the list: its detector edits go, yours stay
        let none = again.applyingFlaggedWords(transcript: t, terms: [])
        XCTAssertEqual(none.edits.map(\.id), [mine.id])
        XCTAssertTrue(none.deletedEdits.isEmpty)
        XCTAssertEqual(again.clearingFlaggedWords().edits.map(\.id), [mine.id])
    }

    func testRerunKeepsAFlagTurnedIntoABothTrackCut() {
        let t = Transcript(engine: "t", locale: "en", tracks: [[], words("and then Zorblax said")])
        var p = plan().applyingFlaggedWords(transcript: t, terms: [zorblax])
        XCTAssertEqual(p.edits.count, 1)
        // X on the flag: cut it from both tracks.
        p.edits[0].scope = .both
        p.edits[0].isEnabled = true
        p.edits[0].decision = .accepted
        let again = p.applyingFlaggedWords(transcript: t, terms: [zorblax])
        XCTAssertEqual(again.edits.count, 1)
        XCTAssertEqual(again.edits[0].scope, .both)
        XCTAssertTrue(again.edits[0].isEnabled)
        // The inspector still shows which term it matched.
        XCTAssertNotNil(FlaggedWordDetector.matchedTerm(for: again.edits[0], rate: rate, transcript: t, terms: [zorblax]))
    }

    func testPreservingADecidedMergedFlagDoesNotRedetectPartOfIt() throws {
        let quib = FlaggedTerm(term: "Quib")
        let t = Transcript(engine: "test", locale: "en", tracks: [words("Zorblax Quib"), []])
        var p = plan().applyingFlaggedWords(transcript: t, terms: [zorblax, quib])
        let merged = try XCTUnwrap(p.edits.first)
        XCTAssertEqual(p.edits.count, 1)
        p.edits[0].scope = .both
        p.edits[0].isEnabled = true
        p.edits[0].decision = .accepted
        p.edits[0].note = "Flagged word, inside a suggested repeat"
        p.updateSegments()
        let decided = p.edits[0]

        let explicit = p.applyingFlaggedWords(transcript: t, terms: [quib])
        let quibOnly = try XCTUnwrap(explicit.edits.first)
        XCTAssertEqual(explicit.edits.count, 1)
        XCTAssertGreaterThan(quibOnly.startFrame, merged.startFrame)
        XCTAssertEqual(quibOnly.endFrame, merged.endFrame)
        XCTAssertFalse(p.hasSamePlayback(as: explicit))

        let automatic = p.applyingFlaggedWords(transcript: t, terms: [quib], preservesDecidedEdits: true)
        XCTAssertEqual(automatic.edits, [decided])
        XCTAssertTrue(automatic.hasSamePlayback(as: p))
    }

    func testPreservingAnUndecidedFlagKeepsAdjacentMatchesSeparate() throws {
        let quib = FlaggedTerm(term: "Quib")
        let t = Transcript(engine: "test", locale: "en", tracks: [words("Zorblax Quib"), []])
        var p = plan().applyingFlaggedWords(transcript: t, terms: [zorblax])
        var kept = try XCTUnwrap(p.edits.first)
        XCTAssertEqual(p.edits.count, 1)
        kept.kind = .noise
        XCTAssertNil(kept.decision)
        p.edits = [kept]
        let unprotected = p.applyingFlaggedWords(transcript: t, terms: [zorblax, quib], preservesDecidedEdits: true)
        XCTAssertEqual(unprotected.edits.count, 1)
        XCTAssertEqual(unprotected.edits.first?.startFrame, kept.startFrame)
        XCTAssertGreaterThan(try XCTUnwrap(unprotected.edits.first?.endFrame), kept.endFrame)
        XCTAssertFalse(unprotected.edits.contains { $0.id == kept.id })

        let adjacent = try XCTUnwrap(plan().applyingFlaggedWords(transcript: t, terms: [quib]).edits.first)
        let refreshed = p.applyingFlaggedWords(transcript: t, terms: [zorblax, quib], preservesDecidedEdits: true,
                                               preservingEditIDs: [kept.id])
        XCTAssertEqual(refreshed.edits.count, 2)
        XCTAssertEqual(refreshed.edits.first, kept)
        XCTAssertEqual(refreshed.edits.last?.proposal, adjacent.proposal)
    }

    func testAutomaticRefreshKeepsARetaggedDecidedFlag() throws {
        let quib = FlaggedTerm(term: "Quib")
        let t = Transcript(engine: "test", locale: "en", tracks: [words("Zorblax Quib"), []])
        var p = plan().applyingFlaggedWords(transcript: t, terms: [zorblax, quib])
        var retagged = try XCTUnwrap(p.edits.first)
        XCTAssertEqual(p.edits.count, 1)
        retagged.kind = .manual
        retagged.decision = .accepted
        retagged.isEnabled = true
        XCTAssertTrue(retagged.isDetectedFlag)
        p.edits = [retagged]
        p.updateSegments()

        let refreshed = p.applyingFlaggedWords(transcript: t, terms: [quib], preservesDecidedEdits: true)
        XCTAssertEqual(refreshed.edits, [retagged])
        XCTAssertTrue(refreshed.hasSamePlayback(as: p))
    }

    func testAutomaticRefreshKeepsADeletedFlagWhenItsTermReturns() throws {
        let t = Transcript(engine: "test", locale: "en", tracks: [words("Zorblax"), []])
        var p = plan().applyingFlaggedWords(transcript: t, terms: [zorblax])
        var deleted = try XCTUnwrap(p.edits.first)
        XCTAssertEqual(p.edits.count, 1)
        XCTAssertTrue(deleted.isDetectedFlag)
        deleted.decision = .rejected
        p.edits = []
        p.deletedEdits = [deleted]

        let otherTerms = [FlaggedTerm(term: "Quib")]
        let removed = p.applyingFlaggedWords(transcript: t, terms: otherTerms, preservesDecidedEdits: true)
        XCTAssertEqual(removed.deletedEdits, [deleted])
        let restored = removed.applyingFlaggedWords(transcript: t, terms: otherTerms + [zorblax], preservesDecidedEdits: true)
        XCTAssertTrue(restored.edits.isEmpty)
        XCTAssertEqual(restored.deletedEdits, [deleted])
        XCTAssertTrue(p.applyingFlaggedWords(transcript: t, terms: otherTerms).deletedEdits.isEmpty)
    }

    func testAutomaticRefreshDoesNotMergeAdjacentDeletedFlags() throws {
        let terms = [zorblax, FlaggedTerm(term: "Quib")]
        let transcript = Transcript(engine: "test", locale: "en", tracks: [words("Zorblax Quib"), []])
        var p = plan()
        p.deletedEdits = try terms.map { term in
            let edits = plan().applyingFlaggedWords(transcript: transcript, terms: [term]).edits
            XCTAssertEqual(edits.count, 1)
            var deleted = try XCTUnwrap(edits.first)
            XCTAssertTrue(deleted.isDetectedFlag)
            deleted.decision = .rejected
            return deleted
        }

        let explicit = p.applyingFlaggedWords(transcript: transcript, terms: terms)
        let merged = try XCTUnwrap(explicit.edits.first)
        XCTAssertEqual(explicit.edits.count, 1)
        XCTAssertEqual(merged.startFrame, p.deletedEdits[0].startFrame)
        XCTAssertEqual(merged.endFrame, p.deletedEdits[1].endFrame)
        XCTAssertTrue(explicit.deletedEdits.isEmpty)

        let automatic = p.applyingFlaggedWords(transcript: transcript, terms: terms, preservesDecidedEdits: true)
        XCTAssertTrue(automatic.edits.isEmpty)
        XCTAssertEqual(automatic.deletedEdits, p.deletedEdits)
    }

    func testAdjacentFlagsOnOneTrackMerge() {
        let t = Transcript(engine: "test", locale: "en-US", tracks: [words("Zorblax Zorblax hi")])
        let p = plan().applyingFlaggedWords(transcript: t, terms: [zorblax])
        XCTAssertEqual(p.edits.count, 1)
    }

    // MARK: Links to false starts and repeats

    func testFlagInsideRestartIsLinkedBothWays() {
        // "I saw Zorblax, I saw the ..." on track A: restart cut over the first "I saw Zorblax"
        let w = words("I saw Zorblax I saw the dog", from: 1)
        let t = Transcript(engine: "test", locale: "en-US", tracks: [w, []])
        var restart = ReviewEdit(kind: .falseStart, scope: .both, startFrame: Int64(0.9 * rate), endFrame: Int64(2.15 * rate),
                                 fadeFrames: 10, isEnabled: false, note: "restarted after 3 words")
        restart.proposal = .init(modelID: RestartDetector.modelID, startFrame: restart.startFrame, endFrame: restart.endFrame,
                                 coreStartFrame: nil, coreEndFrame: nil, enabled: false, context: "restart", role: nil,
                                 flags: ["track0"], kind: "falseStart")
        let otherTrack = ReviewEdit(kind: .repeatPhrase, scope: .track(1), startFrame: Int64(0.9 * rate), endFrame: Int64(2.15 * rate),
                                    fadeFrames: 10, isEnabled: false, note: "word said twice")
        var p = plan([restart, otherTrack]).applyingFlaggedWords(transcript: t, terms: [zorblax])
        let flag = p.edits.first { $0.kind == .flaggedWord }!
        XCTAssertEqual(flag.note, "Flagged word, inside a suggested false start")
        XCTAssertEqual(p.edits.first { $0.id == restart.id }!.note, "restarted after 3 words, contains a flagged word")
        XCTAssertEqual(p.edits.first { $0.id == otherTrack.id }!.note, "word said twice", "other speaker: not linked")
        XCTAssertEqual(p.flaggedLinks(flag).map(\.id), [restart.id])

        // linking is idempotent, and clearing the flags clears the link
        p.linkFlaggedWords()
        XCTAssertEqual(p.edits.first { $0.id == restart.id }!.note, "restarted after 3 words, contains a flagged word")
        p = p.clearingFlaggedWords()
        XCTAssertEqual(p.edits.first { $0.id == restart.id }!.note, "restarted after 3 words")
    }

    func testARangeRunDoesNotLinkToASuggestionItLeftOut() throws {
        let w = words("I saw Zorblax I saw the dog", from: 1)
        let t = Transcript(engine: "test", locale: "en-US", tracks: [w, []])
        var restart = ReviewEdit(kind: .falseStart, scope: .both, startFrame: Int64(0.9 * rate), endFrame: Int64(2.15 * rate),
                                 fadeFrames: 10, isEnabled: false, note: "restarted after 3 words")
        restart.proposal = .init(modelID: RestartDetector.modelID, startFrame: restart.startFrame, endFrame: restart.endFrame,
                                 enabled: false, context: "restart", role: nil, flags: ["track0"], kind: "falseStart")
        let whole = plan([restart]).applyingFlaggedWords(transcript: t, terms: [zorblax])
        let flag = try XCTUnwrap(whole.edits.first { $0.kind == .flaggedWord })
        XCTAssertEqual(flag.note, "Flagged word, inside a suggested false start")
        let scope = PassScope(frames: flag.startFrame..<flag.endFrame)
        XCTAssertFalse(scope.contains(restart))

        let merged = plan().merging(whole, in: scope)
        var expected = flag
        expected.note = "Flagged word"
        XCTAssertEqual(merged.edits, [expected])
    }

    func testARangeRunWritesNotesOnlyOnWhatItAdded() throws {
        let scope = PassScope(frames: 0..<160000)
        // A pass that finds nothing leaves edits with missing links as they are.
        let content = ReviewEdit(content: ContentProposal(kind: .contentTrim, track: 0, start: 0.5, end: 4,
                                                          score: 1, reason: "section"), rate: rate)
        let nested = Transcript(engine: "test", locale: "en-US", tracks: [words("hi Zorblax there"), []])
        let p = plan([content]).applyingFlaggedWords(transcript: nested, terms: [zorblax])
        XCTAssertEqual(p.edits.count, 2)
        var linked = p
        linked.linkContentEdits()
        XCTAssertNotEqual(linked.edits, p.edits)
        XCTAssertEqual(p.merging(p.applyingClicks([]), in: scope).edits, p.edits)

        // A new flag names the false start around it. The false start keeps its own note.
        let t = Transcript(engine: "test", locale: "en-US", tracks: [words("I saw Zorblax I saw the dog"), []])
        var restart = ReviewEdit(kind: .falseStart, scope: .both, startFrame: Int64(0.9 * rate), endFrame: Int64(2.15 * rate),
                                 fadeFrames: 10, isEnabled: false, note: "restarted after 3 words")
        restart.proposal = .init(modelID: RestartDetector.modelID, startFrame: restart.startFrame, endFrame: restart.endFrame,
                                 enabled: false, context: "restart", role: nil, flags: ["track0"], kind: "falseStart")
        let current = plan([restart])
        let whole = current.applyingFlaggedWords(transcript: t, terms: [zorblax])
        XCTAssertNotEqual(whole.edits.first { $0.id == restart.id }, restart)
        let merged = current.merging(whole, in: scope)
        XCTAssertEqual(merged.edits.count, 2)
        XCTAssertEqual(merged.edits.first { $0.id == restart.id }, restart)
        XCTAssertEqual(merged.edits.first { $0.kind == .flaggedWord }?.note, "Flagged word, inside a suggested false start")
    }

    func testScopedMatchesCountARetainedDecisionOnlyWhenItComesBack() throws {
        let t = Transcript(engine: "test", locale: "en-US", tracks: [words("hi Zorblax there"), []])
        var current = plan().applyingFlaggedWords(transcript: t, terms: [zorblax])
        XCTAssertEqual(current.edits.count, 1)
        current.edits[0].decision = .rejected
        let rejected = try XCTUnwrap(current.edits.first)
        let scope = PassScope(frames: rejected.startFrame..<rejected.endFrame, track: 0)
        var fresh: [ReviewEdit] = []
        let recurring = current.applyingFlaggedWords(transcript: t, terms: [zorblax]) { fresh = $0 }
        XCTAssertEqual(fresh.count, 1)
        XCTAssertEqual(current.merging(recurring, in: scope).matchingDetections(fresh, in: scope), [rejected])
        var moved = current
        moved.edits[0].endFrame += 1
        XCTAssertFalse(scope.contains(moved.edits[0]))
        XCTAssertEqual(moved.matchingDetections(fresh, in: scope), moved.edits)

        let obsolete = current.applyingFlaggedWords(transcript: t, terms: [FlaggedTerm(term: "quasarific")]) { fresh = $0 }
        XCTAssertTrue(obsolete.edits.isEmpty)
        XCTAssertTrue(fresh.isEmpty)
        let merged = current.merging(obsolete, in: scope)
        XCTAssertEqual(merged.edits, [rejected])
        XCTAssertTrue(merged.matchingDetections(fresh, in: scope).isEmpty)
    }

    func testRestartPassLinksExistingFlags() {
        let restart = words("We were, we decided", from: 0.5)
        // flag "were" as a made-up name on track A, then run the restart layer
        let t = Transcript(engine: "test", locale: "en-US", tracks: [restart, []])
        var p = plan().applyingFlaggedWords(transcript: t, terms: [FlaggedTerm(term: "were")])
        XCTAssertEqual(p.edits.first?.note, "Flagged word")
        var peaks = [Float](repeating: 0.001, count: 1000)
        for x in restart { for f in pyRound(x.start * 100)..<pyRound(x.end * 100) { peaks[f] = 0.3 } }
        let props = RestartDetector().detect(tracks: t.tracks, peaks: [peaks, [Float](repeating: 0.001, count: 1000)])
        XCTAssertEqual(props.first?.kind, .falseStart)
        p = AutoEditSession.applyRestarts(props, to: p, kinds: [.falseStart])
        XCTAssertEqual(p.edits.first { $0.kind == .flaggedWord }?.note, "Flagged word, inside a suggested false start")
        XCTAssertTrue(p.edits.first { $0.kind == .falseStart }!.note.hasSuffix(", contains a flagged word"))
    }

    // MARK: Privacy and files

    func testReviewLogNeverHoldsTheTerm() throws {
        let t = Transcript(engine: "test", locale: "en-US", tracks: [words("hi Zorblax and Zorblix"), []])
        let p = plan().applyingFlaggedWords(transcript: t, terms: [zorblax])
        XCTAssertEqual(p.edits.count, 2)
        let log = ReviewLog(plan: p, app: "test", exported: true)
        let data = try JSONEncoder().encode(log)
        let text = String(decoding: data, as: UTF8.self).lowercased()
        XCTAssertFalse(text.contains("zorbl"))
        XCTAssertTrue(log.records.allSatisfy { $0.kind == "flaggedWord" && $0.label == "unreviewed" })
        // round trip restores the kind
        let back = try JSONDecoder().decode(ReviewLog.self, from: data).restoredEdits(sampleRate: rate).edits
        XCTAssertEqual(back.map(\.kind), [.flaggedWord, .flaggedWord])
    }

    func testOldReviewLogStillDecodes() throws {
        // a review file written before flagged words (no new kind, no new fields)
        let json = """
        {"format":"autoedit-review","formatVersion":1,"app":"CastSnip","updated":"2026-11-20T10:00:00Z","exported":false,
         "sources":[{"path":"a.wav","sha256":"aa","sampleRate":16000,"frames":160000},
                    {"path":"b.wav","sha256":"bb","sampleRate":16000,"frames":160000}],
         "sampleRate":16000,"modelID":"m1",
         "settings":\(String(decoding: try JSONEncoder().encode(AutoEditSettings()), as: UTF8.self)),
         "records":[{"id":"8C1A8E8C-3B8B-4C1F-9E0B-6F0B4E3A1D11","kind":"falseStart","track":null,"label":"negative",
                     "decision":"rejected","auditioned":true,"confident":false,
                     "finalStartFrame":16000,"finalEndFrame":24000,"finalEnabled":false,"deleted":false,
                     "proposal":{"modelID":"restarts-v1","startFrame":16000,"endFrame":24000,"enabled":false,
                                 "context":"restart","flags":["track0"],"kind":"falseStart"}}]}
        """
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let log = try dec.decode(ReviewLog.self, from: Data(json.utf8))
        let edits = log.restoredEdits(sampleRate: 16000).edits
        XCTAssertEqual(edits.map(\.kind), [.falseStart])
        XCTAssertEqual(edits[0].decision, .rejected)
    }

    func testListSavesAndLoads() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("flagged-\(UUID().uuidString)/FlaggedWords.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        XCTAssertEqual(FlaggedWordList.load(from: url), FlaggedWordList())
        let list = FlaggedWordList(terms: [zorblax, FlaggedTerm(term: "  "), FlaggedTerm(term: "Mirt Vandel", variants: ["Mert"])])
        try list.save(to: url)
        let back = FlaggedWordList.load(from: url)
        XCTAssertEqual(back, list)
        XCTAssertEqual(back.activeTerms.count, 2)
        XCTAssertTrue(FlaggedWordList.defaultURL.path.hasSuffix("Application Support/AutoEdit/FlaggedWords.json"))
    }

    func testMatchedTermIsRecomputedForDisplay() {
        let t = Transcript(engine: "test", locale: "en-US", tracks: [[], words("hey Zorblix there")])
        let terms = [FlaggedTerm(term: "Mirt"), zorblax]
        let e = plan().applyingFlaggedWords(transcript: t, terms: terms).edits[0]
        let m = FlaggedWordDetector.matchedTerm(for: e, rate: rate, transcript: t, terms: terms)
        XCTAssertEqual(m?.term, "Zorblax"); XCTAssertEqual(m?.heard, "Zorblix"); XCTAssertEqual(m?.exact, false)
        XCTAssertEqual(m?.swear, false)
    }

    // MARK: Built-in swear words

    func testSwearWordsOnlyWhenTurnedOn() {
        let t = Transcript(engine: "test", locale: "en-US", tracks: [words("well shit that broke"), []])
        XCTAssertTrue(plan().applyingFlaggedWords(transcript: t, terms: []).edits.isEmpty)
        let p = plan().applyingFlaggedWords(transcript: t, terms: [], swearWords: true)
        XCTAssertEqual(p.edits.count, 1)
        let e = p.edits[0]
        XCTAssertEqual(e.kind, .flaggedWord); XCTAssertFalse(e.isEnabled); XCTAssertEqual(e.scope, .track(0))
        XCTAssertEqual(e.note, "Flagged word (swear)")
        XCTAssertEqual(e.proposal?.modelID, "flagged-words-v1"); XCTAssertTrue(e.proposal!.flags.contains("swear"))
        XCTAssertTrue(p.mutes.isEmpty)
        // turning it off again: re-running removes them
        XCTAssertTrue(p.applyingFlaggedWords(transcript: t, terms: []).edits.isEmpty)
        let m = FlaggedWordDetector.matchedTerm(for: e, rate: rate, transcript: t, terms: [], swearWords: true)
        XCTAssertEqual(m?.term, "shit"); XCTAssertEqual(m?.swear, true)
    }

    func testSwearEndingsCompoundsAndPrefixes() {
        for w in ["Fucking", "fuckin'", "shitty", "pissed", "bitches", "Shithead", "assholes", "Motherfucker", "bullshit",
                  "crapper", "dumbass", "goddamn", "batshit", "shitshow"] {
            XCTAssertEqual(FlaggedWordDetector.detect(tracks: [words("oh \(w) no")], terms: [], swearWords: true).count, 1, w)
        }
        // said as two words: one flag over both
        let two = FlaggedWordDetector.detect(tracks: [words("that's bull shit man")], terms: [], swearWords: true)
        XCTAssertEqual(two.count, 1); XCTAssertEqual(two[0].firstWord, 1); XCTAssertEqual(two[0].lastWord, 2)
    }

    func testOrdinaryLookalikesNeverHit() {
        let text = "class passing assess assistant bass scrapped crepes cocktail therapist shiitake hello Dickens " +
                   "Scunthorpe glasses passed shift shirt pitch witch bitcoin cunning title pistol fuchsia"
        XCTAssertTrue(FlaggedWordDetector.detect(tracks: [words(text)], terms: [], swearWords: true).isEmpty)
        // no close matches for built-in words
        XCTAssertTrue(FlaggedWordDetector.detect(tracks: [words("shot shut fock")], terms: [], swearWords: true).isEmpty)
    }

    func testSwearWordsMergeWithYourList() {
        let t = Transcript(engine: "test", locale: "en-US", tracks: [words("Zorblax is a fucking legend"), words("damn right", from: 5)])
        let p = plan().applyingFlaggedWords(transcript: t, terms: [zorblax], swearWords: true)
        XCTAssertEqual(p.edits.map(\.note), ["Flagged word", "Flagged word (swear)", "Flagged word (swear)"])
        XCTAssertEqual(p.edits.map(\.scope), [.track(0), .track(0), .track(1)])
        // a word on your list that is also a swear: yours wins (generic note)
        let mine = FlaggedWordDetector.detect(tracks: [words("oh crap")], terms: [FlaggedTerm(term: "crap")], swearWords: true)
        XCTAssertEqual(mine.count, 1); XCTAssertFalse(mine[0].swear)
        // a swear right next to your word: one edit with your note
        let near = plan().applyingFlaggedWords(transcript: Transcript(engine: "t", locale: "en", tracks: [words("Zorblax shit")]),
                                               terms: [zorblax], swearWords: true)
        XCTAssertEqual(near.edits.map(\.note), ["Flagged word"])
        XCTAssertFalse(near.edits[0].proposal!.flags.contains("swear"))
    }
}
