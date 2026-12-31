import XCTest
@testable import AutoEditKit

/// A one-track mute turns into a both-track cut only when the other track really is silent there.
final class CutBothTracksPlanTests: XCTestCase {
    let rate = 16000.0

    func plan() -> EditPlan {
        var p = EditPlan(sources: [SourceInfo(path: "a", sha256: "a", sampleRate: rate, frames: 160000),
                                   SourceInfo(path: "b", sha256: "b", sampleRate: rate, frames: 160000)],
                         settings: .init(), totalFrames: 160000)
        p.updateSegments()
        return p
    }

    func filler(_ scope: ReviewEdit.Scope, _ start: Int64, _ end: Int64) -> ReviewEdit {
        ReviewEdit(kind: .filler, scope: scope, startFrame: start, endFrame: end, fadeFrames: 0, isEnabled: true)
    }

    func testOtherTrackMutedOnlyWhenWholeSpanIsCovered() {
        var p = plan()
        p.silenceMutes = [Mute(track: 1, startFrame: 32000, endFrame: 64000, fadeFrames: 0, kind: "silence")]
        XCTAssertTrue(p.otherTrackMuted(for: filler(.track(0), 32000, 64000)))
        XCTAssertFalse(p.otherTrackMuted(for: filler(.track(0), 32000, 64001)))
    }

    func testAClipMovedOntoTheOtherTrackIsAudible() {
        var p = plan()
        p.silenceMutes = [Mute(track: 1, startFrame: 32000, endFrame: 64000, fadeFrames: 0, kind: "silence")]
        let e = filler(.track(0), 32000, 64000)
        p.edits = [e]
        XCTAssertTrue(p.otherTrackMuted(for: e))
        // A clip from elsewhere on B plays at 40000–56000, over the muted stretch.
        p.moves = [Move(track: 1, startFrame: 100000, endFrame: 116000, anchorFrame: 0, offsetFrames: 40000, fadeFrames: 0)]
        XCTAssertFalse(p.otherTrackMuted(for: e))
        XCTAssertFalse(p.cutIfOtherTrackMuted(at: 0))
        XCTAssertEqual(p.edits[0].scope, .track(0))
        // A move that lands elsewhere does not matter.
        p.moves = [Move(track: 1, startFrame: 100000, endFrame: 116000, anchorFrame: 0, offsetFrames: 100000, fadeFrames: 0)]
        XCTAssertTrue(p.cutIfOtherTrackMuted(at: 0))
        XCTAssertEqual(p.edits[0].scope, .both)
    }

    func testAMuteInsideTheOtherTracksFadeIsNotCut() {
        var p = plan()
        // B's silence mute 32000–64000 fades over 1760 frames (0.11 s) at each end.
        p.silenceMutes = [Mute(track: 1, startFrame: 32000, endFrame: 64000, fadeFrames: 1760, kind: "silence")]
        // A short mute entirely inside B's fade-in: B is audible there.
        let inFade = ReviewEdit(kind: .filler, scope: .track(0), startFrame: 32100, endFrame: 32420, fadeFrames: 80, isEnabled: true)
        XCTAssertFalse(p.otherTrackMuted(for: inFade))
        // One inside the silent interior is.
        let inside = ReviewEdit(kind: .filler, scope: .track(0), startFrame: 40000, endFrame: 40320, fadeFrames: 80, isEnabled: true)
        XCTAssertTrue(p.otherTrackMuted(for: inside))
        // A manual mute matching another manual mute (both with the small fade) is.
        p.silenceMutes = []
        p.edits = [ReviewEdit(kind: .filler, scope: .track(1), startFrame: 32000, endFrame: 64000, fadeFrames: 160, isEnabled: true)]
        XCTAssertTrue(p.otherTrackMuted(for: ReviewEdit(kind: .filler, scope: .track(0), startFrame: 32000, endFrame: 64000,
                                                         fadeFrames: 160, isEnabled: true)))
    }
}

/// The plan-wide pass: mutes found or enabled by any pass become cuts over a muted track.
final class PromoteMutesPlanTests: XCTestCase {
    let rate = 16000.0

    func plan() -> EditPlan {
        var p = EditPlan(sources: [SourceInfo(path: "a", sha256: "a", sampleRate: rate, frames: 160000),
                                   SourceInfo(path: "b", sha256: "b", sampleRate: rate, frames: 160000)],
                         settings: .init(), totalFrames: 160000)
        p.updateSegments()
        return p
    }

    func edit(_ scope: ReviewEdit.Scope, _ s: Int64, _ e: Int64, enabled: Bool = true, kind: ReviewEdit.Kind = .filler) -> ReviewEdit {
        ReviewEdit(kind: kind, scope: scope, startFrame: s, endFrame: e, fadeFrames: 0, isEnabled: enabled)
    }

    func testAutoFillerOverTheOtherTracksSilenceBecomesACut() {
        var p = plan()
        p.silenceMutes = [Mute(track: 1, startFrame: 32000, endFrame: 64000, fadeFrames: 0, kind: "silence")]
        p.edits = [edit(.track(0), 40000, 41000), edit(.track(0), 70000, 71000), edit(.track(0), 42000, 43000, enabled: false)]
        XCTAssertTrue(p.promotingMutesOverMutedTracks())
        XCTAssertEqual(p.edits.map(\.scope), [.both, .track(0), .track(0)])   // outside the silence, and skipped: untouched
        XCTAssertFalse(p.promotingMutesOverMutedTracks())                      // idempotent
    }

    func testPromotingARetaggedSuggestionPreservesItsDetectorTrack() throws {
        var p = plan()
        p.silenceMutes = [Mute(track: 0, startFrame: 32000, endFrame: 64000, fadeFrames: 0, kind: "silence")]
        var suggestion = edit(.track(1), 40000, 41000, kind: .cough)
        suggestion.proposal = ReviewEdit.Proposal(modelID: nil, startFrame: 40000, endFrame: 41000,
                                                 coreStartFrame: nil, coreEndFrame: nil, enabled: true,
                                                 context: nil, role: nil, flags: [])
        suggestion.decision = .accepted
        p.edits = [suggestion]
        XCTAssertNil(suggestion.proposal?.track)
        XCTAssertTrue(p.otherTrackMuted(for: suggestion))
        XCTAssertTrue(p.promotingMutesOverMutedTracks())

        let log = ReviewLog(plan: p, app: "CastSnip", exported: true)
        let record = try XCTUnwrap(log.records.first)
        XCTAssertEqual(record.label, "retagged")
        XCTAssertNil(record.track)
        XCTAssertEqual(record.proposal?.track, 1)
        XCTAssertEqual(log.restoredEdits(sampleRate: rate).edits, p.edits)
        XCTAssertEqual(p.edits[0].scope, .both)
    }

    func testRemoveSilenceLaterPromotesAnExistingMute() {
        var p = plan()
        p.edits = [edit(.track(0), 40000, 41000)]
        XCTAssertFalse(p.promotingMutesOverMutedTracks())
        p.silenceMutes = [Mute(track: 1, startFrame: 32000, endFrame: 64000, fadeFrames: 0, kind: "silence")]
        XCTAssertTrue(p.promotingMutesOverMutedTracks())
        XCTAssertEqual(p.edits[0].scope, .both)
    }

    func testABothLanePairStaysTwoMutes() {
        var p = plan()
        p.edits = [edit(.track(0), 40000, 41000), edit(.track(1), 40000, 41000)]
        XCTAssertFalse(p.promotingMutesOverMutedTracks())
        XCTAssertEqual(p.edits.map(\.scope), [.track(0), .track(1)])
    }

    func testDetectedClicksAndMuteBothAreLeftAlone() {
        var p = plan()
        p.silenceMutes = [Mute(track: 1, startFrame: 32000, endFrame: 64000, fadeFrames: 0, kind: "silence")]
        var click = edit(.track(0), 40000, 40100, kind: .pop)
        click.proposal = ReviewEdit.Proposal(modelID: ClickDetector.modelID, startFrame: 40000, endFrame: 40100, coreStartFrame: nil, coreEndFrame: nil,
                                            enabled: true, context: nil, role: nil, flags: [], kind: "pop", track: 0)
        p.edits = [click, edit(.muteBoth, 45000, 46000)]
        p.promotingMutesOverMutedTracks()
        XCTAssertEqual(p.edits.map(\.scope), [.track(0), .muteBoth])
    }

    func testAFillerRerunKeepsAFillerThatWasCut() {
        var p = plan()
        p.edits = [edit(.both, 40000, 41000), edit(.track(0), 50000, 51000), edit(.track(1), 60000, 61000, kind: .noise)]
        // The new detection finds the cut one again (single-track, disabled) and a new one.
        let again = p.replacingFillers(with: [edit(.track(0), 40000, 41000, enabled: false), edit(.track(1), 80000, 81000)])
        XCTAssertEqual(again.edits.map(\.startFrame), [40000, 60000, 80000])
        XCTAssertEqual(again.edits.map(\.scope), [.both, .track(1), .track(1)])
        XCTAssertEqual(again.edits.map(\.kind), [.filler, .noise, .filler])
    }

    /// A filler as the model proposes it.
    func suggested(_ track: Int, _ s: Int64, _ e: Int64, enabled: Bool = true) -> ReviewEdit {
        var f = edit(.track(track), s, e, enabled: enabled)
        f.proposal = .init(modelID: "m", startFrame: s, endFrame: e, enabled: enabled, context: nil, role: nil, flags: [])
        return f
    }

    func testARangeRerunTakesOverOnlyJoinWarnings() {
        func content(_ start: Double, _ end: Double) -> ReviewEdit {
            ReviewEdit(content: ContentProposal(kind: .restart, track: 0, start: start, end: end, score: 1,
                                                reason: "restart"), rate: rate)
        }
        func warned(_ e: ReviewEdit, _ warnings: [JoinCheck.Warning]) -> ReviewEdit {
            var e = e
            e.proposal?.flags += warnings.map { "join:" + $0.rawValue }
            e.note = ([e.note] + warnings.map(\.text)).joined(separator: ", ")
            return e
        }
        let outside = content(0.5, 1.5), undecided = content(3, 3.5), crossing = content(7, 8)
        var decided = content(4, 4.5)
        decided.decision = .rejected
        decided.note += ", covers 1 shorter edit"
        var manual = edit(.muteBoth, 80000, 88000, kind: .restart)
        manual.note = "added by you"
        let clean = content(6, 6.4)
        var same = warned(content(6.5, 6.9), [.gapStays])
        same.note += ", covers 1 shorter edit"

        var p = plan()
        p.edits = [outside, undecided, decided, manual].map { warned($0, [.gapStays]) }
            + [warned(clean, [.gapStays]), same, warned(crossing, [.gapStays])]
        var result = p
        let new: [JoinCheck.Warning] = [.clipsWord, .levelJump]
        result.edits = [outside, undecided, decided, manual].map { warned($0, new) }
            + [clean, same, warned(crossing, new)]
        // Other differences in the result are not taken over.
        result.edits[2].decision = nil
        result.edits[2].note = result.edits[2].note.replacingOccurrences(of: "covers 1 shorter edit", with: "covers 9 shorter edits")
        result.edits[5].note = "restart, covers 1 shorter edit, " + JoinCheck.Warning.gapStays.text

        let scope = PassScope(frames: 40000..<120000)
        XCTAssertEqual(p.edits.filter { scope.contains($0) }.count, 5)
        XCTAssertEqual(p.edits[1].joinWarnings, [.gapStays])
        XCTAssertEqual(result.edits[1].joinWarnings, new)
        let merged = p.merging(result, in: scope)
        XCTAssertEqual(merged.edits, [p.edits[0], warned(undecided, new), warned(decided, new), warned(manual, new),
                                      clean, same, p.edits[6]])
    }

    func testARangeRerunLeavesTheRestAlone() {
        let scope = PassScope(frames: 40000..<80000)
        var p = plan()
        p.silenceMutes = [Mute(track: 1, startFrame: 0, endFrame: p.totalFrames, fadeFrames: 0, kind: "silence")]
        p.tightenCuts = [Cut(startFrame: 140000, endFrame: 145000)]
        p.gaps = [Gap(atFrame: 130000, lengthFrames: 500)]
        p.moves = [Move(track: 0, startFrame: 150000, endFrame: 151000, anchorFrame: 130000, offsetFrames: 0, fadeFrames: 0)]
        var deleted = suggested(0, 70000, 71000, enabled: false)
        deleted.decision = .rejected
        p.deletedEdits = [deleted]
        p.edits = [suggested(0, 10000, 11000), suggested(0, 39000, 40500),
                   suggested(0, 50000, 51000), suggested(0, 100000, 101000)]
        p.updateSegments()

        let fresh = [suggested(0, 20000, 21000), suggested(0, 39900, 40100),
                     suggested(0, 60000, 61000), suggested(0, 70000, 71000),
                     suggested(0, 79000, 80000), suggested(0, 79500, 80500), suggested(0, 120000, 121000)]
        let result = p.replacingFillers(with: fresh)
        XCTAssertFalse(result.edits.contains { $0.startFrame == 10000 })
        var whole = result
        XCTAssertTrue(whole.promotingMutesOverMutedTracks())

        let merged = p.merging(result, in: scope)
        let outside = merged.edits.filter { !scope.contains($0) }
        XCTAssertEqual(outside, [p.edits[0], p.edits[1], p.edits[3]])
        XCTAssertTrue(outside.allSatisfy { $0.scope == .track(0) })
        let inside = merged.edits(in: scope)
        XCTAssertEqual(inside.map(\.startFrame), [60000, 79000])
        XCTAssertTrue(inside.allSatisfy { $0.scope == .both })
        XCTAssertEqual(inside, whole.edits(in: scope).filter { $0.startFrame != 70000 })
        XCTAssertEqual(merged.silenceMutes, p.silenceMutes)
        XCTAssertEqual(merged.tightenCuts, p.tightenCuts)
        XCTAssertEqual(merged.gaps, p.gaps)
        XCTAssertEqual(merged.moves, p.moves)
        XCTAssertEqual(merged.settings, p.settings)
        XCTAssertEqual(merged.deletedEdits, p.deletedEdits)
        XCTAssertEqual(merged.outputFrames, p.outputFrames - 2000)
    }

    func testAOneTrackRangeKeepsToThatTrack() {
        var p = plan()
        let oldB = suggested(1, 45000, 46000)
        p.edits = [oldB]
        let a = suggested(0, 50000, 51000)
        let b = suggested(1, 60000, 61000)
        var restart = edit(.both, 65000, 66000, enabled: false, kind: .falseStart)
        restart.proposal = .init(modelID: "restarts", startFrame: 65000, endFrame: 66000,
                                 enabled: false, context: nil, role: nil, flags: ["track1"], kind: "falseStart")
        var result = p.replacingFillers(with: [a, b])
        result.edits.append(restart)
        XCTAssertFalse(result.edits.contains(oldB))
        XCTAssertEqual(result.edits, [a, b, restart])

        let oneTrack = p.merging(result, in: PassScope(frames: 40000..<80000, track: 0))
        XCTAssertEqual(oneTrack.edits, [oldB, a, restart])
        let bothTracks = p.merging(result, in: PassScope(frames: 40000..<80000))
        XCTAssertEqual(bothTracks.edits, [a, b, restart])
    }

    func testARangeRerunKeepsWhatTheUserDecided() {
        var p = plan()
        var rejected = suggested(0, 42000, 43000, enabled: false)
        rejected.decision = .rejected
        var retyped = suggested(0, 44000, 45000)
        retyped.kind = .noise
        var moved = suggested(0, 48000, 49000)
        moved.startFrame += 100
        var crossing = suggested(0, 75000, 76000)
        crossing.endFrame = 81000
        let manual = edit(.track(0), 55000, 56000)
        let untouched = suggested(0, 62000, 63000)
        p.edits = [rejected, retyped, moved, manual, untouched, crossing]

        let newUntouched = suggested(0, 62000, 63000)
        let otherTrack = suggested(1, 55100, 55900, enabled: false)
        let result = p.replacingFillers(with: [
            suggested(0, 42000, 43000), suggested(0, 44000, 45000),
            suggested(0, 48000, 49000), suggested(0, 75000, 76000),
            suggested(0, 55100, 55900), otherTrack, newUntouched
        ])
        XCTAssertFalse(result.edits.contains(rejected))
        XCTAssertTrue(result.edits.contains(newUntouched))
        let merged = p.merging(result, in: PassScope(frames: 40000..<80000))
        XCTAssertEqual(merged.edits, [rejected, retyped, moved, manual, otherTrack, newUntouched, crossing])
        XCTAssertFalse(merged.edits.contains(untouched))
    }

    func testAManualFillerOverOnlyThePaddingDoesNotAnswerASuggestion() {
        let scope = PassScope(frames: 16000..<24000)
        var fresh = suggested(0, 16000, 22720)
        fresh.proposal?.coreStartFrame = 17760
        fresh.proposal?.coreEndFrame = 20960
        XCTAssertTrue(scope.contains(fresh))
        var p = plan()
        let manual = edit(.track(0), 12800, 16800)
        XCTAssertTrue(manual.endFrame > fresh.startFrame && manual.endFrame < 17760)
        p.edits = [manual]
        XCTAssertEqual(p.merging(p.replacingFillers(with: [fresh]), in: scope).edits, [manual, fresh])

        let covering = edit(.track(0), 12800, 20960)
        p.edits = [covering]
        XCTAssertEqual(p.merging(p.replacingFillers(with: [fresh]), in: scope).edits, [covering])
    }

    func testAScopedFillerRerunKeepsSuggestionsWithUncutCores() {
        let scope = PassScope(frames: 16000..<24000)
        var fresh = suggested(0, 16000, 22720)
        fresh.proposal?.coreStartFrame = 17760
        fresh.proposal?.coreEndFrame = 20960
        XCTAssertTrue(scope.contains(fresh))
        var p = plan()
        let paddingCut = edit(.both, 12800, 16800)
        XCTAssertTrue(paddingCut.endFrame > fresh.startFrame && paddingCut.endFrame < 17760)
        p.edits = [paddingCut]
        XCTAssertEqual(p.replacingFillers(with: [fresh]).edits, [paddingCut])
        let result = p.replacingFillers(with: [fresh], forScopedMerge: true)
        XCTAssertEqual(p.merging(result, in: scope).edits, [paddingCut, fresh])

        let coveringCut = edit(.both, 12800, 20960)
        p.edits = [coveringCut]
        let covered = p.replacingFillers(with: [fresh], forScopedMerge: true)
        XCTAssertTrue(covered.edits.contains(fresh))
        XCTAssertEqual(p.merging(covered, in: scope).edits, [coveringCut])
    }

    func testARangeRerunKeepsTheOrderOfTheOtherEdits() {
        var p = plan()
        let a = suggested(0, 16000, 48000)
        var b = suggested(0, 32000, 64000)
        b.startFrame = 8000
        let later = suggested(0, 144000, 145000)
        p.edits = [a, b, later]
        XCTAssertNotEqual(p.edits.map(\.startFrame), p.edits.map(\.startFrame).sorted())
        let fresh = suggested(0, 129000, 130000)
        let merged = p.merging(p.replacingFillers(with: [fresh]), in: PassScope(frames: 128000..<136000))
        XCTAssertEqual(merged.edits, [a, b, fresh, later])
    }
}
