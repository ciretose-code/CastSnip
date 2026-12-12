import XCTest
@testable import AutoEditKit

/// Timeline frame 0 is sample 0 of each file. A nudge delays one raw track on that clock.
final class TrackShiftTests: XCTestCase {
    /// AVAudioFile stores a requested rate below 8 kHz as 8 kHz. Pass 16 kHz when a test depends on duration.
    private func loaded(_ a: [Float], _ b: [Float], rate: Double = 1000) throws -> (AutoEditSession, EditPlan) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ua = dir.appendingPathComponent("a.wav"), ub = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(a, rate: rate, to: ua)
        try AutoEditSession.writeWAV(b, rate: rate, to: ub)
        let session = try AutoEditSession.forTesting(tracks: [ua, ub])
        return (session, session.rawPlan(.init()))
    }

    func testZeroIsTheFirstSampleOfEachFile() throws {
        var a = [Float](repeating: 0, count: 2000), b = a
        a[0] = 1
        b[0] = 0.5
        let (session, plan) = try loaded(a, b)
        XCTAssertEqual(plan.totalFrames, 2000)
        XCTAssertFalse(plan.hasTrackShift)
        XCTAssertEqual(session.renderTrack(0, plan: plan)[0], 1, accuracy: 1e-5)
        XCTAssertEqual(session.renderTrack(1, plan: plan)[0], 0.5, accuracy: 1e-5)
    }

    func testDelayingTrackBLinesItsStartUpWithALaterSample() throws {
        var a = [Float](repeating: 0, count: 2000), b = a
        a[400] = 1          // A's clap, 400 samples into the file
        b[0] = 1            // B started at the clap
        let (session, raw) = try loaded(a, b)
        var plan = raw
        plan.setTrackShift(1, 400)
        XCTAssertEqual(plan.shiftFrames(0), 0)
        XCTAssertEqual(plan.shiftFrames(1), 400)
        XCTAssertEqual(plan.totalFrames, 2400)
        let renderedA = session.renderTrack(0, plan: plan)
        let renderedB = session.renderTrack(1, plan: plan)
        XCTAssertEqual(renderedA[400], 1, accuracy: 1e-5)
        XCTAssertEqual(renderedB[400], 1, accuracy: 1e-5)
        XCTAssertEqual(renderedB[0], 0, accuracy: 1e-6)
        let envelope = session.peaks(track: 1, startFrame: 0, bucketFrames: 1, count: 401, shift: plan.shiftFrames(1))
        XCTAssertEqual(envelope[0], 0)
        XCTAssertEqual(envelope[2 * 400 + 1], 1, accuracy: 1e-5)

        let player = try EditPlayer(session: session)
        player.update(plan)
        let live = player.renderForTesting(frames: Int(plan.outputFrames))
        let offline = zip(renderedA, renderedB).map { 0.5 * ($0 + $1) }
        let maxDiff = zip(live, offline).map { abs($0 - $1) }.max() ?? 0
        XCTAssertLessThan(maxDiff, 1e-5)
    }

    func testEarlierStopsAtTheFileStartAndTheDelayIsCapped() throws {
        let (session, raw) = try loaded([Float](repeating: 0, count: 100), [Float](repeating: 0, count: 100))
        var plan = raw
        plan.setTrackShift(1, -50)
        XCTAssertEqual(plan.shiftFrames(1), 0)
        XCTAssertEqual(plan.totalFrames, 100)
        plan.setTrackShift(0, Int64(plan.sampleRate) * 1000)
        XCTAssertEqual(plan.shiftFrames(0), Int64(EditPlan.trackShiftRangeSeconds.upperBound * plan.sampleRate))
        XCTAssertTrue(plan.allowsTrackNudge)
        plan.edits = [ReviewEdit(kind: .manual, scope: .track(0), startFrame: 0, endFrame: 10, fadeFrames: 0, isEnabled: true)]
        XCTAssertFalse(plan.allowsTrackNudge)
        _ = session
    }

    func testSilenceOnADelayedTrackKeepsItsPlaceInTheFile() throws {
        // 16 kHz is a rate AVAudioFile keeps. One second is longer than the 0.57 s minimum.
        let rate = 16000.0
        let n = 16000
        let (session, raw) = try loaded([Float](repeating: 0, count: n), [Float](repeating: 0, count: n), rate: rate)
        XCTAssertEqual(session.audio[0].sampleRate, rate)
        var plan = raw
        let shift: Int64 = 4000
        plan.setTrackShift(1, shift)
        plan = session.removeSilence(plan)
        let delayed = try XCTUnwrap(plan.silenceMutes.first { $0.track == 1 })
        XCTAssertEqual(delayed.startFrame, shift)
        XCTAssertEqual(delayed.endFrame, Int64(n) + shift)
        let unshifted = try XCTUnwrap(plan.silenceMutes.first { $0.track == 0 })
        XCTAssertEqual(unshifted.startFrame, 0)
        XCTAssertEqual(unshifted.endFrame, Int64(n))
        XCTAssertFalse(plan.allowsTrackNudge)
    }

    func testSavedDelayRestoresAndOlderPlansStayAtZero() throws {
        let (session, raw) = try loaded([Float](repeating: 0, count: 500), [Float](repeating: 0, count: 500))
        var plan = raw
        plan.setTrackShift(1, 120)
        let log = ReviewLog(plan: plan, app: "test", exported: false)
        let data = try JSONEncoder().encode(log)
        let decoded = try JSONDecoder().decode(ReviewLog.self, from: data)
        XCTAssertEqual(decoded.trackShiftFrames, [0, 120])
        let restored = try session.restore(decoded)
        XCTAssertEqual(restored.shiftFrames(1), 120)
        XCTAssertEqual(restored.totalFrames, 620)

        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: try JSONEncoder().encode(plan)) as? [String: Any])
        json.removeValue(forKey: "trackShiftFrames")
        let older = try JSONDecoder().decode(EditPlan.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(older.shiftFrames(0), 0)
        XCTAssertEqual(older.shiftFrames(1), 0)
        XCTAssertEqual(older.totalFrames, plan.totalFrames)
    }
}
