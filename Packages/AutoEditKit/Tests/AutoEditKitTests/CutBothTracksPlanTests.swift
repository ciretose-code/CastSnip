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
}
