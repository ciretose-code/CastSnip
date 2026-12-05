import XCTest
@testable import AutoEditKit

/// Restoring one tightened pause keeps that stretch of source audio, and a later
/// Tighten does not cut it again. Other pauses stay cut.
final class TightenOverrideTests: XCTestCase {
    func testAnOverlappingCandidateIsSuppressedAndATouchingCutIsNot() throws {
        let session = try session(seconds: 1)
        var plan = session.rawPlan(AutoEditSettings())
        plan.tightenOverrides = [TightenOverride(startFrame: 100, endFrame: 200)]
        let kept = plan.applyingTightenOverrides(to: [
            Cut(startFrame: 100, endFrame: 200),
            Cut(startFrame: 150, endFrame: 180),
            Cut(startFrame: 50, endFrame: 120),
            Cut(startFrame: 190, endFrame: 250),
            Cut(startFrame: 200, endFrame: 300),
            Cut(startFrame: 300, endFrame: 400),
        ])
        XCTAssertEqual(kept, [
            Cut(startFrame: 200, endFrame: 300),
            Cut(startFrame: 300, endFrame: 400),
        ])
    }

    func testRestoringOnePauseSurvivesAnotherTightenAndASavedReview() throws {
        let session = try session(seconds: 7, bursts: [(0, 1), (3, 4), (6, 7)])
        let tightened = session.tighten(session.rawPlan(AutoEditSettings()))
        XCTAssertEqual(tightened.tightenCuts.count, 2, "two quiet stretches between the three phrases")
        let first = tightened.tightenCuts[0]
        let second = tightened.tightenCuts[1]
        XCTAssertLessThan(first.endFrame, second.startFrame)

        // Inside the cut, not equal to it: a later pass whose edges drift still overlaps.
        var kept = tightened
        kept.tightenOverrides = [TightenOverride(startFrame: first.startFrame + 10, endFrame: first.endFrame - 10)]
        let again = session.tighten(kept)
        XCTAssertEqual(again.tightenOverrides, kept.tightenOverrides)
        XCTAssertFalse(again.tightenCuts.contains { kept.tightenOverrides[0].overlaps($0) })
        XCTAssertEqual(again.tightenCuts, [second])

        let mid = (first.startFrame + first.endFrame) / 2
        XCTAssertLessThan(again.outputFrame(ofSource: mid), again.outputFrame(ofSource: first.endFrame),
                          "the restored stretch is on the timeline again")
        XCTAssertEqual(session.renderTrack(0, plan: again), session.renderTrack(0, plan: {
            var onlySecond = tightened
            onlySecond.tightenCuts = [second]
            onlySecond.updateSegments()
            return onlySecond
        }()))

        let url = dir.appendingPathComponent("review.json")
        try ReviewLog(plan: again, app: "test", exported: false).write(to: url)
        let restored = try session.restore(ReviewLog.read(url))
        XCTAssertEqual(restored.tightenOverrides, again.tightenOverrides)
        XCTAssertEqual(restored.tightenCuts, again.tightenCuts)
        XCTAssertEqual(session.renderTrack(0, plan: restored), session.renderTrack(0, plan: again))

        var released = restored
        released.tightenOverrides = []
        let recut = session.tighten(released)
        XCTAssertEqual(recut.tightenCuts, [first, second])
    }

    func testAnOlderPlanWithoutOverridesDecodesAsNone() throws {
        let session = try session(seconds: 1)
        var plan = session.rawPlan(AutoEditSettings())
        plan.tightenOverrides = [TightenOverride(startFrame: 10, endFrame: 20)]
        let encoded = try JSONEncoder().encode(plan)
        var object = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        XCTAssertNotNil(object["tightenOverrides"] as? [Any], "a saved plan stores the kept pauses")
        object.removeValue(forKey: "tightenOverrides")
        let older = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(EditPlan.self, from: older)
        XCTAssertEqual(decoded.tightenOverrides, [])
        XCTAssertEqual(decoded.tightenCuts, plan.tightenCuts)
    }

    private let rate = 16_000.0
    private lazy var dir: URL = {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("tighten-override-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private func session(seconds: Double, bursts: [(Double, Double)] = []) throws -> AutoEditSession {
        var x = [Float](repeating: 0, count: Int(seconds * rate))
        for i in x.indices { x[i] = Float.random(in: -0.0003...0.0003) }
        for (a, b) in bursts {
            for i in Int(a * rate)..<Int(b * rate) {
                x[i] = 0.2 * Float(sin(2 * Double.pi * 220 * Double(i) / rate))
            }
        }
        let quiet = [Float](repeating: 0, count: x.count)
        let a = dir.appendingPathComponent("a-\(UUID().uuidString).wav")
        let b = dir.appendingPathComponent("b-\(UUID().uuidString).wav")
        try AutoEditSession.writeWAV(x, rate: rate, to: a)
        try AutoEditSession.writeWAV(quiet, rate: rate, to: b)
        return try AutoEditSession.forTesting(tracks: [a, b])
    }
}
