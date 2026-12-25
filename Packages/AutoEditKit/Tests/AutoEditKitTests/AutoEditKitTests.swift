import XCTest
@testable import AutoEditKit

final class DecoderTests: XCTestCase {
    func testMergesGapsAndRejectsLongEvents() {
        // mirrors filler_model/test_detector.py::test_decode_merges_gaps_and_rejects_long_events
        var x = [Float](repeating: 0, count: 400)
        for i in 20..<32 { x[i] = 0.9 }
        for i in 35..<52 { x[i] = 0.9 }
        for i in 100..<300 { x[i] = 0.9 }
        let r = FillerDecoder.decode(x, high: 0.7, low: 0.4)
        XCTAssertEqual(r.count, 1)
        XCTAssertEqual(r[0].0, 0.2, accuracy: 1e-9)
        XCTAssertEqual(r[0].1, 0.52, accuracy: 1e-9)
    }
}

final class EditRuleTests: XCTestCase {
    let rules = EditRules(edges: .init(threshold: 0.02, fade: 0.11, guard: 0.03, bridge: 5, flicker: 3, isolationGap: 0.10,
                                       otherSpeechFraction: 0.5, roleWindow: 5, minimumFade: 0.01),
                          tAuto: 0.9, speechClass: 1)

    func testIsolatedFillerIsWidenedAndAuto() {
        // mirrors test_plan_widens_isolated_filler_and_detects_run_in (first case)
        let rate = 16000.0
        var x = [Float](repeating: 0, count: 3 * 16000)
        for i in 0..<6400 { x[16000 + i] = 0.3 * sin(2 * .pi * 150 * Float(i) / 16000) }
        let p = rules.plan(FillerEvent(track: 0, startSec: 1.05, endSec: 1.35, score: 0.95), samples: x, rate: rate,
                           own: [UInt8](repeating: 0, count: 300), other: [UInt8](repeating: 0, count: 300))
        XCTAssertEqual(p.context, "isolated"); XCTAssertEqual(p.tier, .auto); XCTAssertTrue(p.flags.isEmpty)
        XCTAssertEqual(p.startSec, 0.89, accuracy: 1e-9); XCTAssertEqual(p.endSec, 1.51, accuracy: 1e-9)
        XCTAssertEqual(p.fadeFrames, Int64(0.11 * rate))
        XCTAssertTrue(p.isEnabled)
    }

    func testListenerRoleIsReviewOnly() {
        var x = [Float](repeating: 0, count: 3 * 16000)
        for i in 0..<6400 { x[16000 + i] = 0.3 }
        var other = [UInt8](repeating: 0, count: 300)
        for i in 0..<80 { other[i] = 1 }
        for i in 180..<300 { other[i] = 1 }
        let p = rules.plan(FillerEvent(track: 0, startSec: 1.05, endSec: 1.35, score: 0.95), samples: x, rate: 16000,
                           own: [UInt8](repeating: 0, count: 300), other: other)
        XCTAssertEqual(p.role, "listener"); XCTAssertEqual(p.tier, .review); XCTAssertFalse(p.isEnabled)
    }
}

final class FeatureTests: XCTestCase {
    func testSinePeaksInExpectedMelBin() {
        let x = (0..<16000).map { Float(0.5 * sin(2 * Double.pi * 1000 * Double($0) / 16000)) }
        let f = FillerFeatures.compute(MonoAudio(samples: x, sampleRate: 16000))
        XCTAssertEqual(f.frames, (16000 - 1) / 160 + 1)
        let row = Array(f.mel[(50 * 64)..<(51 * 64)])
        let peak = row.indices.max { row[$0] < row[$1] }!
        // 1 kHz on a 64-band HTK scale to 8 kHz sits near band 20
        XCTAssertTrue((18...22).contains(peak), "peak band \(peak)")
    }
}

final class SessionTests: XCTestCase {
    /// Two synthetic tracks: talk / long shared pause / talk. Strip silence mutes the
    /// pause, tightening shortens it to the kept length, and audio outside edits is untouched.
    func testStripTightenRenderOnSyntheticPair() throws {
        let rate = 16000.0
        func tone(_ n: Int) -> [Float] { (0..<n).map { Float(0.3 * sin(2 * Double.pi * 200 * Double($0) / rate)) } }
        let a = tone(16000) + [Float](repeating: 0, count: 32000) + tone(16000)
        let b = [Float](repeating: 0, count: 64000)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ua = dir.appendingPathComponent("a.wav"), ub = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(a, rate: rate, to: ua)
        try AutoEditSession.writeWAV(b, rate: rate, to: ub)
        let session = try AutoEditSession.forTesting(tracks: [ua, ub])
        let plan = session.tighten(session.removeSilence(session.rawPlan(AutoEditSettings())))
        XCTAssertEqual(plan.cuts.count, 1)
        // 2 s pause -> 0.4 s kept
        XCTAssertEqual(Double(plan.outputFrames) / rate, 4.0 - 2.0 + 0.4, accuracy: 0.02)
        let y = session.renderTrack(0, plan: plan)
        // the first second (before the seam) is untouched
        XCTAssertEqual(Array(y[0..<14000]), Array(a[0..<14000]))
    }

    /// A soft word ending below the threshold (like the "-cy" of "privacy") is not muted:
    /// the mute starts `silenceHoldSeconds` after the level drops, ends `silencePrerollSeconds`
    /// before it rises, and old settings without the fields decode to the defaults.
    func testSilenceHoldKeepsSoftTail() throws {
        let rate = 16000.0
        func tone(_ n: Int, _ amp: Double) -> [Float] { (0..<n).map { Float(amp * sin(2 * Double.pi * 200 * Double($0) / rate)) } }
        // 1 s speech, 0.1 s tail at ~-50 dBFS RMS (under -43), 1.5 s silence, 1 s speech
        let a = tone(16000, 0.3) + tone(1600, 0.0045) + [Float](repeating: 0, count: 24000) + tone(16000, 0.3)
        let b = [Float](repeating: 0, count: a.count)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ua = dir.appendingPathComponent("a.wav"), ub = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(a, rate: rate, to: ua)
        try AutoEditSession.writeWAV(b, rate: rate, to: ub)
        let session = try AutoEditSession.forTesting(tracks: [ua, ub])
        let plan = session.removeSilence(session.rawPlan(AutoEditSettings()))
        let mute = try XCTUnwrap(plan.silenceMutes.first { $0.track == 0 })
        XCTAssertEqual(Double(mute.startFrame) / rate, 1.0 + 0.15, accuracy: 0.011)   // tail kept
        XCTAssertEqual(Double(mute.endFrame) / rate, 2.6 - 0.03, accuracy: 0.011)
        let y = session.renderTrack(0, plan: plan)
        XCTAssertEqual(Array(y[16000..<17600]), Array(a[16000..<17600]))

        let old = try JSONDecoder().decode(AutoEditSettings.self, from: Data(#"{"minimumSilenceSeconds":0.57}"#.utf8))
        XCTAssertEqual(old.silenceHoldSeconds, 0.15); XCTAssertEqual(old.silencePrerollSeconds, 0.03)
    }
}


final class LayerTests: XCTestCase {
    func testCutsMergeAndManualCutsRemoveTime() {
        var plan = EditPlan(sources: [SourceInfo(path: "a", sha256: "", sampleRate: 1000, frames: 10_000),
                                      SourceInfo(path: "b", sha256: "", sampleRate: 1000, frames: 10_000)],
                            settings: AutoEditSettings(), totalFrames: 10_000)
        plan.tightenCuts = [Cut(startFrame: 1000, endFrame: 2000)]
        plan.edits = [ReviewEdit(kind: .falseStart, scope: .both, startFrame: 1500, endFrame: 3000, fadeFrames: 10, isEnabled: true),
                      ReviewEdit(kind: .filler, scope: .track(0), startFrame: 5000, endFrame: 5400, fadeFrames: 10, isEnabled: false)]
        plan.updateSegments()
        XCTAssertEqual(plan.cuts, [Cut(startFrame: 1000, endFrame: 3000)])
        XCTAssertEqual(plan.outputFrames, 8000)
        XCTAssertTrue(plan.mutes.isEmpty)               // disabled filler is not applied
        plan.edits[1].isEnabled = true
        XCTAssertEqual(plan.mutes.count, 1)
        XCTAssertEqual(plan.sourceFrame(ofOutput: 1000), 3000)
    }
}

final class PlayerTests: XCTestCase {
    /// The live player must produce exactly what the offline renderer writes (as a 0.5 mix).
    func testPlayerMatchesOfflineRender() throws {
        let rate = 16000.0
        func tone(_ n: Int, _ f: Double) -> [Float] { (0..<n).map { Float(0.3 * sin(2 * Double.pi * f * Double($0) / rate)) } }
        let a = tone(16000, 200) + [Float](repeating: 0, count: 32000) + tone(16000, 300)
        let b = [Float](repeating: 0, count: 20000) + tone(8000, 250) + [Float](repeating: 0, count: 36000)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ua = dir.appendingPathComponent("a.wav"), ub = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(a, rate: rate, to: ua)
        try AutoEditSession.writeWAV(b, rate: rate, to: ub)
        let session = try AutoEditSession.forTesting(tracks: [ua, ub])
        var plan = session.tighten(session.removeSilence(session.rawPlan(AutoEditSettings())))
        plan.edits = [ReviewEdit(kind: .filler, scope: .track(0), startFrame: 4000, endFrame: 6000, fadeFrames: 160, isEnabled: true)]
        plan.updateSegments()
        let offline = zip(session.renderTrack(0, plan: plan), session.renderTrack(1, plan: plan)).map { 0.5 * ($0 + $1) }
        let player = try EditPlayer(session: session)
        player.update(plan)
        let live = player.renderForTesting(frames: offline.count)
        XCTAssertEqual(live.count, offline.count)
        let maxDiff = zip(live, offline).map { abs($0 - $1) }.max() ?? 0
        XCTAssertLessThan(maxDiff, 1e-6)
    }
}

final class ReviewLogTests: XCTestCase {
    func testChangeDateRoundTripsAndIsNilInOlderFiles() throws {
        let plan = EditPlan(sources: [SourceInfo(path: "/x/a.wav", sha256: "aa", sampleRate: 1000, frames: 10_000),
                                      SourceInfo(path: "/x/b.wav", sha256: "bb", sampleRate: 1000, frames: 10_000)],
                            settings: AutoEditSettings(), totalFrames: 10_000)
        var log = ReviewLog(plan: plan, app: "test", exported: false, now: Date(timeIntervalSince1970: 2000))
        let changed = Date(timeIntervalSince1970: 1000.1234567)
        XCTAssertGreaterThan(changed, Date(timeIntervalSince1970: 1000))
        log.changed = changed
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("review-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try log.write(to: url)
        XCTAssertEqual(try ReviewLog.read(url).changed, changed)

        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertNotNil(json.removeValue(forKey: "changed"))
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        XCTAssertNil(try ReviewLog.read(url).changed)
        json["changed"] = "1970-01-01T00:16:40Z"
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        XCTAssertEqual(try ReviewLog.read(url).changed, Date(timeIntervalSince1970: 1000))
    }

    func testDecisionsBecomeLabels() throws {
        var plan = EditPlan(sources: [SourceInfo(path: "/x/jon_episode_1.mp3", sha256: "aa", sampleRate: 1000, frames: 10_000),
                                      SourceInfo(path: "/x/mostly_eric_1.mp3", sha256: "bb", sampleRate: 1000, frames: 10_000)],
                            settings: AutoEditSettings(), totalFrames: 10_000)
        func detected(_ start: Int64, confident: Bool) -> ReviewEdit {
            var e = ReviewEdit(kind: .filler, scope: .track(0), startFrame: start, endFrame: start + 300, fadeFrames: 10,
                               isEnabled: confident, score: 0.9, confident: confident)
            e.proposal = .init(modelID: "m", startFrame: start, endFrame: start + 300, coreStartFrame: start + 100,
                               coreEndFrame: start + 200, enabled: confident, context: "isolated", role: "speaker", flags: [])
            return e
        }
        var kept = detected(1000, confident: true)              // untouched, on
        var skipped = detected(2000, confident: true); skipped.isEnabled = false; skipped.decision = .rejected
        var applied = detected(3000, confident: false); applied.isEnabled = true; applied.decision = .accepted
        var resized = detected(4000, confident: true); resized.endFrame = 4250; resized.decision = .adjusted
        let untouchedOff = detected(5000, confident: false)
        var deleted = detected(6000, confident: true); deleted.isEnabled = false
        let manual = ReviewEdit(kind: .manual, scope: .both, startFrame: 7000, endFrame: 7500, fadeFrames: 10, isEnabled: true)
        plan.edits = [kept, skipped, applied, resized, untouchedOff, manual]
        plan.deletedEdits = [deleted]
        kept.auditioned = true
        let notExported = ReviewLog(plan: plan, app: "test", exported: false)
        XCTAssertEqual(notExported.counts, ["positive": 2, "negative": 2, "unreviewed": 2, "user_cut": 1])
        let exported = ReviewLog(plan: plan, app: "test", exported: true)
        XCTAssertEqual(exported.counts["implicit_positive"], 1)
        let r = exported.records.first { $0.decision == "adjusted" }!
        XCTAssertEqual(r.finalEndFrame, 4250); XCTAssertEqual(r.proposal?.endFrame, 4300)
        // round trip
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(ReviewLog.fileName(for: plan.sources))
        try exported.write(to: url)
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try dec.decode(ReviewLog.self, from: Data(contentsOf: url)).records.count, 7)
    }

    func testPopIsItsOwnKindAndLabel() throws {
        XCTAssertEqual(ReviewEdit.Kind(rawValue: "pop"), .pop)
        XCTAssertEqual(ReviewEdit.Kind.pop.title, "Pop")
        XCTAssertEqual(ReviewEdit.Kind.pop.plural, "Pops")
        XCTAssertEqual(ReviewEdit.Kind.allCases, [.filler, .falseStart, .repeatPhrase, .noise, .cough, .pop, .manual,
                                                  .flaggedWord, .restart, .editCue, .contentTrim])

        var plan = EditPlan(sources: [SourceInfo(path: "/x/a.wav", sha256: "aa", sampleRate: 1000, frames: 10_000),
                                      SourceInfo(path: "/x/b.wav", sha256: "bb", sampleRate: 1000, frames: 10_000)],
                            settings: AutoEditSettings(), totalFrames: 10_000)
        let marked = ReviewEdit(kind: .pop, scope: .track(1), startFrame: 2000, endFrame: 2080, fadeFrames: 10,
                                isEnabled: true, note: "added by you")
        var retagged = ReviewEdit(kind: .filler, scope: .track(0), startFrame: 5000, endFrame: 5300, fadeFrames: 10,
                                  isEnabled: true, score: 0.7, confident: false)
        retagged.proposal = .init(modelID: "m", startFrame: 5000, endFrame: 5300, coreStartFrame: 5100,
                                  coreEndFrame: 5200, enabled: true, context: "isolated", role: "speaker", flags: [])
        retagged.kind = .pop
        plan.edits = [marked, retagged]

        let log = ReviewLog(plan: plan, app: "test", exported: false)
        XCTAssertEqual(log.records.map(\.kind), ["pop", "pop"])
        XCTAssertEqual(log.records.map(\.label), ["user_mute", "retagged"])
        XCTAssertEqual(log.records[1].proposal, retagged.proposal)
        XCTAssertNil(log.records[1].proposal?.kind)   // nil identifies a filler proposal

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("review-pop-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try log.write(to: url)
        let back = try ReviewLog.read(url).restoredEdits(sampleRate: 1000).edits
        XCTAssertEqual(back.map(\.kind), [.pop, .pop])
        XCTAssertEqual(back.map(\.scope), [.track(1), .track(0)])
        XCTAssertEqual(back.map(\.startFrame), [2000, 5000])
    }

    func testUnknownKindRestoresAsOther() {
        var plan = EditPlan(sources: [SourceInfo(path: "/x/a.wav", sha256: "aa", sampleRate: 1000, frames: 10_000),
                                      SourceInfo(path: "/x/b.wav", sha256: "bb", sampleRate: 1000, frames: 10_000)],
                            settings: AutoEditSettings(), totalFrames: 10_000)
        plan.edits = [ReviewEdit(kind: .pop, scope: .track(0), startFrame: 1000, endFrame: 1100, fadeFrames: 10, isEnabled: true)]
        var log = ReviewLog(plan: plan, app: "test", exported: false)
        log.records[0].kind = "notAKindYet"
        let back = log.restoredEdits(sampleRate: 1000).edits
        XCTAssertEqual(back.map(\.kind), [.manual])
        XCTAssertEqual(back[0].startFrame, 1000)
        XCTAssertTrue(back[0].isEnabled)
    }
}

final class LevelingTests: XCTestCase {
    func testQuietTrackIsBoostedWithinCapsAndPlayerMatchesRender() throws {
        let rate = 16000.0
        func tone(_ n: Int, _ amp: Double) -> [Float] { (0..<n).map { Float(amp * sin(2 * Double.pi * 220 * Double($0) / rate)) } }
        let a = tone(32000, 0.02)                 // quiet host: RMS ~ -37 dBFS
        let b = tone(32000, 0.2)                  // normal host: RMS ~ -17 dBFS
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ua = dir.appendingPathComponent("a.wav"), ub = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(a, rate: rate, to: ua)
        try AutoEditSession.writeWAV(b, rate: rate, to: ub)
        let session = try AutoEditSession.forTesting(tracks: [ua, ub])
        var s = AutoEditSettings(); s.levelTracks = true
        let plan = session.rawPlan(s)
        XCTAssertEqual(plan.trackGainDB[0], 15, accuracy: 0.01)          // capped at +15 dB
        XCTAssertEqual(plan.trackGainDB[1], -3, accuracy: 0.2)           // turned down toward -20 dB
        let offline = zip(session.renderTrack(0, plan: plan), session.renderTrack(1, plan: plan)).map { $0 + $1 }
        let player = try EditPlayer(session: session)
        player.update(plan)
        let live = player.renderForTesting(frames: offline.count)
        XCTAssertLessThan(zip(live, offline).map { abs($0 - $1) }.max()!, 1e-5)
        XCTAssertEqual(session.rawPlan(AutoEditSettings()).trackGainDB, [0, 0])  // off by default in the library
    }
}

final class TrackGainTests: XCTestCase {
    private let rate = 16000.0

    private func tone(_ n: Int, _ amp: Double) -> [Float] {
        (0..<n).map { Float(amp * sin(2 * Double.pi * 220 * Double($0) / rate)) }
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func session(_ a: [Float], _ b: [Float], in dir: URL) throws -> AutoEditSession {
        let ua = dir.appendingPathComponent("a.wav"), ub = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(a, rate: rate, to: ua)
        try AutoEditSession.writeWAV(b, rate: rate, to: ub)
        return try AutoEditSession.forTesting(tracks: [ua, ub])
    }

    func testOffsetIsAddedAfterLevelingInTheRenderedMix() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = tone(32000, 0.02), b = tone(32000, 0.2)
        let session = try session(a, b, in: dir)
        var settings = AutoEditSettings()
        settings.levelTracks = true
        var plan = session.rawPlan(settings)
        let auto = plan.trackGainDB
        plan.setOffsetDB(0, 6)
        plan.setOffsetDB(1, -6)

        XCTAssertEqual(plan.trackGainDB, auto)
        XCTAssertEqual(plan.effectiveGainDB(0), auto[0] + 6, accuracy: 1e-12)
        let gainA = Float(pow(10, (auto[0] + 6) / 20))
        let gainB = Float(pow(10, (auto[1] - 6) / 20))
        let leveledURL = dir.appendingPathComponent("leveled.wav")
        _ = try session.render(plan, to: .mix(url: leveledURL))
        let leveledMix = try AudioIO.decodeMono(leveledURL).samples
        for i in [401, 1203, 20017] {
            XCTAssertEqual(leveledMix[i], a[i] * gainA + b[i] * gainB, accuracy: 1e-6)
        }
        XCTAssertEqual(session.renderTrack(0, plan: plan)[401], a[401] * gainA, accuracy: 1e-7)

        var unleveled = session.rawPlan(AutoEditSettings())
        unleveled.setOffsetDB(0, 6)
        XCTAssertEqual(unleveled.trackGainDB, [0, 0])
        let unleveledURL = dir.appendingPathComponent("unleveled.wav")
        _ = try session.render(unleveled, to: .mix(url: unleveledURL))
        let unleveledMix = try AudioIO.decodeMono(unleveledURL).samples
        let offsetGain = Float(pow(10, 6.0 / 20))
        for i in [401, 1203, 20017] {
            XCTAssertEqual(unleveledMix[i], 0.5 * (a[i] * offsetGain + b[i]), accuracy: 1e-6)
        }
        XCTAssertEqual(session.relevel(plan).trackOffsetDB, [6, -6])

        plan.trackGainDB = [3]
        plan.trackOffsetDB = []
        XCTAssertEqual(session.renderTrack(1, plan: plan).count, Int(plan.outputFrames))
    }

    func testPlayerMatchesRenderWithOffsets() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = tone(32000, 0.02), b = tone(32000, 0.2)
        let session = try session(a, b, in: dir)
        let player = try EditPlayer(session: session)
        for level in [false, true] {
            var settings = AutoEditSettings()
            settings.levelTracks = level
            var plan = session.rawPlan(settings)
            plan.setOffsetDB(0, 6)
            plan.setOffsetDB(1, -6)
            let scale: Float = level ? 1 : 0.5
            let offline = zip(session.renderTrack(0, plan: plan), session.renderTrack(1, plan: plan))
                .map { scale * ($0 + $1) }
            player.update(plan)
            let live = player.renderForTesting(frames: offline.count)
            XCTAssertLessThan(try XCTUnwrap(zip(live, offline).map { abs($0 - $1) }.max()), 1e-5)

            let gains = plan.trackGains
            let rawMix = zip(a, b).map { scale * ($0 * gains[0] + $1 * gains[1]) }
            let original = player.renderForTesting(frames: rawMix.count, original: true)
            XCTAssertLessThan(try XCTUnwrap(zip(original, rawMix).map { abs($0 - $1) }.max()), 1e-5)
        }
    }

    func testSetLevelsKeepsPositionAndLoadedPlan() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try session(tone(16000, 0.02), tone(16000, 0.2), in: dir)
        var plan = session.rawPlan(AutoEditSettings())
        plan.gaps = [Gap(atFrame: 4000, lengthFrames: 2000)]
        plan.updateSegments()
        let player = try EditPlayer(session: session)
        player.update(plan)
        _ = player.renderForTesting(frames: 4512)

        var louder = plan
        louder.setOffsetDB(0, 6)
        player.setLevels(louder.trackGains)
        XCTAssertEqual(player.position, 4000)
        XCTAssertEqual(player.outputPosition, 4512)

        let offline = zip(session.renderTrack(0, plan: louder), session.renderTrack(1, plan: louder))
            .map { 0.5 * ($0 + $1) }
        let live = player.renderForTesting(frames: Int(louder.outputFrames))
        XCTAssertLessThan(try XCTUnwrap(zip(live, offline).map { abs($0 - $1) }.max()), 1e-5)
        player.setLevels([1])
        XCTAssertEqual(player.renderForTesting(frames: live.count), live)
    }

    func testPlanWithoutOffsetDecodesAtZeroAndShortArraysAreSafe() throws {
        var plan = EditPlan(sources: [SourceInfo(path: "a", sha256: "", sampleRate: 1000, frames: 10_000),
                                      SourceInfo(path: "b", sha256: "", sampleRate: 1000, frames: 10_000)],
                            settings: AutoEditSettings(), totalFrames: 10_000)
        plan.setOffsetDB(0, 6)
        plan.setOffsetDB(1, -3)
        let data = try JSONEncoder().encode(plan)
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(EditPlan.self, from: data).trackOffsetDB, [6, -3])

        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "trackOffsetDB")
        let older = try decoder.decode(EditPlan.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(older.trackOffsetDB, [0, 0])
        XCTAssertEqual(older.trackGains, [1, 1])
        XCTAssertEqual(older.segments, plan.segments)
        XCTAssertEqual(older.outputFrames, plan.outputFrames)
        json["trackOffsetDB"] = [4.0]
        let short = try decoder.decode(EditPlan.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(short.trackOffsetDB, [4, 0])

        plan.trackGainDB = [3]
        plan.trackOffsetDB = []
        XCTAssertEqual(plan.trackGains.count, 2)
        XCTAssertEqual(plan.effectiveGainDB(0), 3)
        XCTAssertEqual(plan.effectiveGainDB(1), 0)
        plan.setOffsetDB(1, 40)
        XCTAssertEqual(plan.trackOffsetDB, [0, 24])
        plan.setOffsetDB(2, 5)
        XCTAssertEqual(plan.trackOffsetDB, [0, 24])
    }

    func testDecodingClampsTrackOffsetsBeforeRendering() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = tone(16000, 0.02), b = tone(16000, 0.2)
        let session = try session(a, b, in: dir)
        var encoded = session.rawPlan(AutoEditSettings())
        encoded.trackOffsetDB = [800, -800]
        let plan = try JSONDecoder().decode(EditPlan.self, from: JSONEncoder().encode(encoded))

        XCTAssertEqual(plan.trackOffsetDB, [24, -24])
        let rendered = session.renderTrack(0, plan: plan)
        XCTAssertTrue(rendered.allSatisfy(\.isFinite))
        XCTAssertEqual(rendered[401], a[401] * Float(pow(10, 24.0 / 20)), accuracy: 1e-6)
    }

    func testReviewKeepsOffsetsAndOlderReviewsRestoreAtZero() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try session(tone(32000, 0.02), tone(32000, 0.2), in: dir)
        var settings = AutoEditSettings()
        settings.levelTracks = true
        var plan = session.rawPlan(settings)
        plan.setOffsetDB(0, 6)
        plan.setOffsetDB(1, -3)
        let log = ReviewLog(plan: plan, app: "test", exported: false)
        let url = dir.appendingPathComponent("review.json")
        try log.write(to: url)
        let restored = try session.restore(ReviewLog.read(url))
        XCTAssertEqual(restored.trackOffsetDB, [6, -3])
        XCTAssertEqual(restored.trackGainDB, plan.trackGainDB)
        XCTAssertEqual(session.renderTrack(0, plan: restored), session.renderTrack(0, plan: plan))

        let data = try JSONEncoder().encode(log)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "trackOffsetDB")
        var older = try JSONDecoder().decode(ReviewLog.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(older.trackOffsetDB)
        XCTAssertEqual(try session.restore(older).trackOffsetDB, [0, 0])
        older.trackOffsetDB = [4.0]
        XCTAssertEqual(try session.restore(older).trackOffsetDB, [4, 0])
        older.trackOffsetDB = [100.0, -100.0]
        XCTAssertEqual(try session.restore(older).trackOffsetDB, [24, -24])
    }
}

final class RestoreTests: XCTestCase {
    func testSavedEditRestoresExactly() throws {
        let rate = 16000.0
        func tone(_ n: Int) -> [Float] { (0..<n).map { Float(0.3 * sin(2 * Double.pi * 200 * Double($0) / rate)) } }
        let a = tone(16000) + [Float](repeating: 0, count: 32000) + tone(16000)
        let b = [Float](repeating: 0, count: 64000)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ua = dir.appendingPathComponent("a.wav"), ub = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(a, rate: rate, to: ua)
        try AutoEditSession.writeWAV(b, rate: rate, to: ub)
        let session = try AutoEditSession.forTesting(tracks: [ua, ub])
        var plan = session.removeSilence(session.rawPlan(AutoEditSettings()))
        var accepted = ReviewEdit(kind: .filler, scope: .track(0), startFrame: 4000, endFrame: 6000, fadeFrames: 300, isEnabled: true, score: 0.8)
        accepted.proposal = .init(modelID: "m", startFrame: 4000, endFrame: 6400, coreStartFrame: 4300, coreEndFrame: 6100, enabled: false, context: "isolated", role: "speaker", flags: [])
        accepted.decision = .adjusted
        let added = ReviewEdit(kind: .falseStart, scope: .both, startFrame: 10000, endFrame: 12000, fadeFrames: 160, isEnabled: true)
        var gone = ReviewEdit(kind: .filler, scope: .track(1), startFrame: 20000, endFrame: 21000, fadeFrames: 100, isEnabled: false, score: 0.95, confident: true)
        gone.proposal = .init(modelID: "m", startFrame: 20000, endFrame: 21000, coreStartFrame: 20100, coreEndFrame: 20900, enabled: true, context: "isolated", role: "speaker", flags: [])
        gone.decision = .rejected
        plan.edits = [accepted, added]
        plan.deletedEdits = [gone]
        plan = session.tighten(plan)
        let log = ReviewLog(plan: plan, app: "test", exported: false)
        let url = dir.appendingPathComponent("review.json")
        try log.write(to: url)
        let restored = try session.restore(ReviewLog.read(url))
        XCTAssertEqual(restored.edits, plan.edits)
        XCTAssertEqual(restored.deletedEdits, plan.deletedEdits)
        XCTAssertEqual(restored.silenceMutes, plan.silenceMutes)
        XCTAssertEqual(restored.tightenCuts, plan.tightenCuts)
        XCTAssertEqual(restored.outputFrames, plan.outputFrames)
        XCTAssertEqual(session.renderTrack(0, plan: restored), session.renderTrack(0, plan: plan))
    }
}

final class MoveTests: XCTestCase {
    let rate = 16000.0
    func tone(_ n: Int, _ f: Double, _ amp: Double = 0.3) -> [Float] {
        (0..<n).map { Float(amp * sin(2 * Double.pi * f * Double($0) / rate)) }
    }
    func session(_ a: [Float], _ b: [Float]) throws -> AutoEditSession {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ua = dir.appendingPathComponent("a.wav"), ub = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(a, rate: rate, to: ua)
        try AutoEditSession.writeWAV(b, rate: rate, to: ub)
        return try AutoEditSession.forTesting(tracks: [ua, ub])
    }

    /// The editor's playhead follows `outputPosition` through an inserted gap (where a moved
    /// clip plays); the source `position` stays at the insertion point there.
    func testOutputPositionMovesThroughGap() throws {
        let s = try session(tone(16000, 200), tone(16000, 300))
        var plan = s.rawPlan(AutoEditSettings())
        plan.gaps = [Gap(atFrame: 4000, lengthFrames: 2000)]
        plan.updateSegments()
        let player = try EditPlayer(session: s)
        player.update(plan)
        _ = player.renderForTesting(frames: 4512)              // 512 frames into the gap
        XCTAssertEqual(player.position, 4000)
        XCTAssertEqual(player.outputPosition, 4512)
        _ = player.renderForTesting(frames: 7000)              // past the gap
        XCTAssertEqual(player.outputPosition, 7000)
        XCTAssertEqual(player.position, 5000)
    }

    func testGapShiftsTimelineAndPlaysSilence() throws {
        let s = try session(tone(16000, 200), tone(16000, 300))
        var plan = s.rawPlan(AutoEditSettings())
        plan.gaps = [Gap(atFrame: 4000, lengthFrames: 2000)]
        plan.updateSegments()
        XCTAssertEqual(plan.outputFrames, 18000)
        XCTAssertEqual(plan.outputFrame(ofSource: 5000), 7000)
        XCTAssertEqual(plan.sourceFrame(ofOutput: 4500), 4000)        // inside the gap
        XCTAssertNotNil(plan.gapSegment(atOutput: 4500))
        var settings = plan.settings; settings.seamFadeSeconds = 0; plan.settings = settings
        let y = s.renderTrack(0, plan: plan)
        XCTAssertEqual(y[4000..<6000].map(abs).max(), 0)
    }

    func testUntangleSequencesCrosstalkAndPlayerMatchesRender() throws {
        // A talks 0-2 s; B interrupts 1.0-1.5 s; both quiet afterwards
        let a = tone(32000, 200) + [Float](repeating: 0, count: 32000)
        let b = [Float](repeating: 0, count: 16000) + tone(8000, 500) + [Float](repeating: 0, count: 40000)
        let s = try session(a, b)
        let plan = s.rawPlan(AutoEditSettings())
        guard let r = s.untangle(plan, track: 1, start: 16000, end: 24000) else { return XCTFail("no untangle") }
        XCTAssertEqual(Double(r.insertAt) / rate, 2.0, accuracy: 0.02)  // where A stops
        XCTAssertEqual(r.plan.outputFrames, 64000 + r.gap.lengthFrames)
        let yb = s.renderTrack(1, plan: r.plan)
        XCTAssertLessThan(yb[16200..<23800].map(abs).max()!, 1e-6)      // B no longer over A (outside the 10 ms fades)
        let dest = Int(r.plan.destination(r.move))
        XCTAssertGreaterThan(yb[(dest + 400)..<(dest + 7600)].map(abs).max()!, 0.2)  // B plays in the room
        let room = r.plan.segments.first { $0.isGap }!
        XCTAssertGreaterThanOrEqual(Int64(dest), room.outputStart)                    // inside the inserted room
        XCTAssertLessThanOrEqual(Int64(dest) + r.move.lengthFrames, room.outputEnd)
        // A is never playing while the moved clip plays
        let ya = s.renderTrack(0, plan: r.plan)
        XCTAssertLessThan(ya[(dest + 200)..<(dest + 7800)].map(abs).max()!, 1e-6)
        let offline = zip(s.renderTrack(0, plan: r.plan), yb).map { 0.5 * ($0 + $1) }
        let player = try EditPlayer(session: s)
        player.update(r.plan)
        XCTAssertLessThan(zip(player.renderForTesting(frames: offline.count), offline).map { abs($0 - $1) }.max()!, 1e-6)
        // nothing to untangle where A is silent
        XCTAssertNil(s.untangle(plan, track: 1, start: 40000, end: 44000))
        // selection starts before A talks: the room still goes where A finishes
        let late = try session([Float](repeating: 0, count: 8000) + tone(24000, 200) + [Float](repeating: 0, count: 32000), b)
        let r2 = late.untangle(late.rawPlan(AutoEditSettings()), track: 1, start: 4000, end: 24000)!
        XCTAssertEqual(Double(r2.insertAt) / rate, 2.0, accuracy: 0.02)
        // saved and restored
        let log = ReviewLog(plan: r.plan, app: "test", exported: false)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try log.write(to: url)
        let back = try s.restore(ReviewLog.read(url))
        XCTAssertEqual(back.moves, r.plan.moves); XCTAssertEqual(back.gaps, r.plan.gaps)
        XCTAssertEqual(back.outputFrames, r.plan.outputFrames)
    }

    /// A talks from 0 to 0.75 s and ends at 1.5 s. B talks from 1 to 2 s and ends at 4 s.
    private func unequalSession() throws -> AutoEditSession {
        let a = tone(12000, 200) + [Float](repeating: 0, count: 12000)
        let b = [Float](repeating: 0, count: 16000) + tone(16000, 500) + [Float](repeating: 0, count: 32000)
        return try session(a, b)
    }

    func testUntangleSelectionPastOtherTrackEnd() throws {
        let s = try unequalSession()
        let plan = s.rawPlan(AutoEditSettings())
        let w = Int64(s.window(rate))
        let bins = s.binRMS(0, mutes: plan.mutes).count
        XCTAssertFalse(plan.hasTrackShift)
        XCTAssertEqual(plan.totalFrames, 64000)
        XCTAssertEqual(bins, 150)

        let start: Int64 = 32000, end: Int64 = 40000
        XCTAssertGreaterThan(Int(start / w), bins)
        XCTAssertNil(s.untangle(plan, track: 1, start: start, end: end))

        // Partial overlap finds the same pause and moves the full selection.
        let inside: Int64 = 8000
        XCTAssertLessThan(Int(inside / w), bins)
        XCTAssertGreaterThan(Int(end / w) + 1, bins)
        let clamped = try XCTUnwrap(s.untangle(plan, track: 1, start: inside, end: 24000))
        let r = try XCTUnwrap(s.untangle(plan, track: 1, start: inside, end: end))
        XCTAssertEqual(Double(r.insertAt) / rate, 0.75, accuracy: 0.02)
        XCTAssertEqual(r.insertAt, clamped.insertAt)
        XCTAssertEqual(r.gap.atFrame, clamped.gap.atFrame)
        XCTAssertEqual(r.move.startFrame, inside)
        XCTAssertEqual(r.move.endFrame, end)
    }

    func testUntangleSelectionBeforeTimelineStart() throws {
        let s = try unequalSession()
        let plan = s.rawPlan(AutoEditSettings())
        let w = Int64(s.window(rate))
        let start: Int64 = -1600, end: Int64 = 4000
        let rms = s.binRMS(1, mutes: plan.mutes)
        let endBin = Int(end / w) + 1
        let threshold = pow(10, plan.settings.silenceThresholdDB[1] / 20)
        XCTAssertFalse(plan.hasTrackShift)
        XCTAssertLessThan(Int(start / w), 0)
        XCTAssertLessThanOrEqual(endBin, rms.count)
        // The search reaches the lowest bin because B is quiet throughout the selection.
        XCTAssertTrue(rms.prefix(endBin).allSatisfy { $0 <= threshold })
        XCTAssertNil(s.untangle(plan, track: 0, start: start, end: end))
    }

    func testUntangleSelectionEndingJustBeforeTimelineStart() throws {
        let s = try unequalSession()
        let plan = s.rawPlan(AutoEditSettings())
        let w = Int64(s.window(rate))
        let start: Int64 = -1600, end: Int64 = -80
        let rms = s.binRMS(0, mutes: plan.mutes)
        let threshold = pow(10, plan.settings.silenceThresholdDB[0] / 20)
        XCTAssertFalse(plan.hasTrackShift)
        XCTAssertEqual(rms.count, 150)
        // Truncating division maps these ends to bin 0, leaving a nonempty search range.
        for selectionEnd in [end, 0] {
            let firstBin = max(0, Int(start / w)), endBin = min(rms.count, Int(selectionEnd / w) + 1)
            XCTAssertEqual(firstBin, 0)
            XCTAssertEqual(endBin, 1)
        }
        // A is loud in bin 0 and pauses at 0.75 s, so a search over bin 0 would find a pause.
        let firstRMS = try XCTUnwrap(rms.first)
        XCTAssertGreaterThan(firstRMS, threshold)
        XCTAssertTrue(rms.dropFirst(75).allSatisfy { $0 <= threshold })
        // A selection that overlaps frame 0 by one frame still untangles to A's pause.
        let touching = try XCTUnwrap(s.untangle(plan, track: 1, start: start, end: 1))
        XCTAssertEqual(Double(touching.insertAt) / rate, 0.75, accuracy: 0.02)
        // Ending before or at frame 0 covers no recorded frame.
        XCTAssertNil(s.untangle(plan, track: 1, start: start, end: end))
        XCTAssertNil(s.untangle(plan, track: 1, start: start, end: 0))
    }
}
