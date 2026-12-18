import XCTest
@testable import AutoEditKit

/// `audibleSection`: the stretch of a track that nothing mutes or cuts.
final class AudibleSectionTests: XCTestCase {
    let rate = 16000.0

    func plan() -> EditPlan {
        var p = EditPlan(sources: [SourceInfo(path: "a", sha256: "a", sampleRate: rate, frames: 160000),
                                   SourceInfo(path: "b", sha256: "b", sampleRate: rate, frames: 160000)],
                         settings: .init(), totalFrames: 160000)
        p.updateSegments()
        return p
    }

    func testSectionsRunBetweenMutesAndTheTrackEnds() {
        var p = plan()
        p.silenceMutes = [Mute(track: 0, startFrame: 32000, endFrame: 64000, fadeFrames: 0, kind: "silence"),
                          Mute(track: 0, startFrame: 96000, endFrame: 112000, fadeFrames: 0, kind: "silence")]
        XCTAssertEqual(p.audibleSection(track: 0, at: 10000), 0..<32000)
        XCTAssertEqual(p.audibleSection(track: 0, at: 70000), 64000..<96000)
        XCTAssertEqual(p.audibleSection(track: 0, at: 64000), 64000..<96000)    // a mute's end frame is audible
        XCTAssertEqual(p.audibleSection(track: 0, at: 120000), 112000..<160000)
        XCTAssertNil(p.audibleSection(track: 0, at: 40000))                     // inside a mute
        XCTAssertNil(p.audibleSection(track: 0, at: 160000))                    // past the track
        // The other track is untouched.
        XCTAssertEqual(p.audibleSection(track: 1, at: 40000), 0..<160000)
    }

    func testEnabledMutesCutsAndMovedSpotsBoundASection() {
        var p = plan()
        p.edits = [ReviewEdit(kind: .filler, scope: .track(0), startFrame: 20000, endFrame: 22000, fadeFrames: 0, isEnabled: true),
                   ReviewEdit(kind: .filler, scope: .track(0), startFrame: 50000, endFrame: 52000, fadeFrames: 0, isEnabled: false),
                   ReviewEdit(kind: .manual, scope: .both, startFrame: 80000, endFrame: 81000, fadeFrames: 0, isEnabled: true)]
        p.updateSegments()
        XCTAssertEqual(p.audibleSection(track: 0, at: 30000), 22000..<80000)     // the skipped mute doesn't bound it; the cut does
        XCTAssertEqual(p.audibleSection(track: 1, at: 30000), 0..<80000)         // the track-0 mute is not track 1's
        p.moves = [Move(track: 0, startFrame: 40000, endFrame: 44000, anchorFrame: 0, offsetFrames: 100000, fadeFrames: 0)]
        XCTAssertEqual(p.audibleSection(track: 0, at: 30000), 22000..<40000)     // where the clip was moved from is blank
    }
}
