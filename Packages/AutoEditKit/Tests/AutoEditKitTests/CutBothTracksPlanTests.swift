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
