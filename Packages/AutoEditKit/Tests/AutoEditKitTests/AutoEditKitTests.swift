import AVFoundation
import XCTest
@_spi(Testing) @testable import AutoEditKit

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

    private func session(_ a: [Float], _ b: [Float], in dir: URL, sampleRate: Double? = nil) throws -> AutoEditSession {
        let ua = dir.appendingPathComponent("a.wav"), ub = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(a, rate: sampleRate ?? rate, to: ua)
        try AutoEditSession.writeWAV(b, rate: sampleRate ?? rate, to: ub)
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

    /// `x` through one limiter, `block` frames at a time.
    private func limited(_ x: [Float], block: Int, sampleRate: Double? = nil) -> [Float] {
        var limiter = PeakLimiter(sampleRate: sampleRate ?? rate)
        var scratch = [Float](repeating: 0, count: block + limiter.lookahead)
        var out: [Float] = []
        while out.count < x.count {
            let start = out.count, count = min(block, x.count - start)
            var window = Array(x[start..<min(x.count, start + count + limiter.lookahead)])
            window.withUnsafeMutableBufferPointer { w in scratch.withUnsafeMutableBufferPointer { s in
                limiter.limit(w, count: count, scratch: s)
            } }
            out += window[0..<count]
        }
        return out
    }

    func testLimiterHoldsTheCeilingWithoutFlatteningAndLeavesTheRestAlone() {
        var x = tone(32000, 0.9)
        for i in 12000..<16000 { x[i] *= 10.0 / 3 }                  // peaks at 3
        XCTAssertGreaterThan(x.map(abs).max()!, 2.9)
        let y = limited(x, block: 4096)
        XCTAssertLessThanOrEqual(y.map(abs).max()!, 1)
        let lookahead = PeakLimiter(sampleRate: rate).lookahead
        XCTAssertEqual(Array(y[..<(12000 - lookahead)]), Array(x[..<(12000 - lookahead)]))
        XCTAssertEqual(Array(y[19200...]), Array(x[19200...]))       // recovered 0.2 s later
        // The waveform keeps its shape as the gain drops.
        XCTAssertLessThan((12100..<15900).map { abs(y[$0] - x[$0] / 3) }.max()!, 0.05)
        for block in [1, 777, 32000] { XCTAssertEqual(limited(x, block: block), y, "block \(block)") }
        let quiet = tone(32000, 1)
        XCTAssertEqual(limited(quiet, block: 4096), quiet)
    }

    func testLimiterPreservesSlowRisingPeaks() {
        let sampleRate = 48000.0
        let x = (0..<2400).map { Float(1.25 * sin(2 * Double.pi * 80 * Double($0) / sampleRate)) }
        XCTAssertGreaterThan(x[109], 1)
        XCTAssertEqual(x[150], 1.25, accuracy: 1e-6)
        XCTAssertGreaterThan(x[150] - x[109], 0.1)

        let y = limited(x, block: 512, sampleRate: sampleRate)
        XCTAssertLessThanOrEqual(y.map(abs).max()!, 1)
        // The rising samples above full scale share the gain of the upcoming crest.
        for i in 109...150 {
            XCTAssertEqual(y[i], x[i] / 1.25, accuracy: 1e-6)
        }
        XCTAssertGreaterThan(y[150] - y[109], 0.08)
        for block in [1, 127, 2400] {
            XCTAssertEqual(limited(x, block: block, sampleRate: sampleRate), y, "block \(block)")
        }
    }

    func testLimiterPreservesBothSidesOfLowFrequencyCrests() {
        let sampleRate = 48000.0
        let x = (0..<4800).map { Float(15 * sin(2 * Double.pi * 20 * Double($0) / sampleRate)) }
        XCTAssertEqual(x[600], 15, accuracy: 1e-5)
        XCTAssertGreaterThan(x[786], 1)
        XCTAssertGreaterThan(x[600] - x[786], 1)

        let y = limited(x, block: 512, sampleRate: sampleRate)
        XCTAssertLessThanOrEqual(y.map(abs).max()!, 1)
        XCTAssertGreaterThan(y[600] - y[786], 0.1)
        // One gain from the first crest's look-ahead on: rising, falling and between crests.
        XCTAssertLessThan((360..<4800).map { abs(y[$0] - x[$0] / 15) }.max()!, 1e-5)
        for block in [1, 127, 4800] {
            XCTAssertEqual(limited(x, block: block, sampleRate: sampleRate), y, "block \(block)")
        }
    }

    func testLimiterHistoryCoversTheHoldAndRelease() {
        var x = [Float](repeating: 0.5, count: 12000)
        x[4000] = 1000
        x[4300] = 500                                                // lower, inside the first one's hold
        let target = 7601, start = target - PeakLimiter(sampleRate: rate).historyFrames
        let y = limited(x, block: 512)
        XCTAssertGreaterThan(start, 4000)                            // the history leaves out the first peak
        XCTAssertLessThan(y[target], x[target] * 0.95)               // still recovering from the second
        let primed = limited(Array(x[start...]), block: 512)
        XCTAssertEqual(Array(primed[(target - start)...]), Array(y[target...]))
    }

    func testLimiterSilencesNonFiniteSamples() {
        for gain in [Float(1), 30] {                                 // no reduction, then active reduction
            var x = tone(4000, 0.1).map { $0 * gain }
            XCTAssertEqual(x.map(abs).max()! > 1, gain > 1)
            x[1000] = Float.nan
            x[2000] = Float.infinity
            x[3000] = -Float.infinity
            XCTAssertEqual(x.filter { !$0.isFinite }.count, 3)
            let clean = x.map { $0.isFinite ? $0 : 0 }
            let expected = limited(clean, block: 512)
            if gain == 1 { XCTAssertEqual(expected, clean) }
            for block in [1, 512, 777] { XCTAssertEqual(limited(x, block: block), expected, "block \(block)") }
        }
    }

    func testLimiterRequiresUniqueOwnership() {
        func isCopyable<T: ~Copyable>(_ value: borrowing T) -> Bool { false }
        func isCopyable<T: Copyable>(_ value: borrowing T) -> Bool { true }

        XCTAssertTrue(isCopyable([Float](repeating: 0, count: 2)))
        let limiter = PeakLimiter(sampleRate: rate)
        XCTAssertFalse(isCopyable(limiter))
    }

    private func writeFile(_ channels: [[Float]], sampleRate: Double = 48000, in dir: URL) throws -> URL {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate,
                                                 channels: AVAudioChannelCount(channels.count)))
        let url = dir.appendingPathComponent("\(UUID().uuidString).wav")
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(channels[0].count)))
        buffer.frameLength = buffer.frameCapacity
        for (c, x) in channels.enumerated() { buffer.floatChannelData![c].update(from: x, count: x.count) }
        try file.write(from: buffer)
        return url
    }

    /// 1 kHz tones one after the other, each at a peak level in dBFS.
    private func tones(_ parts: [(db: Double, seconds: Double)], sampleRate: Double = 48000, phase: Double = 0) -> [Float] {
        parts.flatMap { part -> [Float] in
            let amplitude = pow(10, part.db / 20)
            return (0..<Int(part.seconds * sampleRate)).map {
                Float(amplitude * sin(2 * Double.pi * 1000 * Double($0) / sampleRate + phase))
            }
        }
    }

    func testLoudnessOfKnownTones() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        func measured(_ x: [Float], files: Int = 2, channels: Int? = nil, sampleRate: Double = 48000) throws -> Double? {
            let url = try writeFile([[Float]](repeating: x, count: files), sampleRate: sampleRate, in: dir)
            return try Loudness.measure(url, channels: channels).integrated
        }
        // A 1 kHz stereo tone reads its peak level in dBFS; one channel reads 3 dB less.
        let steady = tones([(-23, 5)])
        XCTAssertEqual(try XCTUnwrap(measured(steady)), -23, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(measured(steady, files: 1)), -26, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(measured(steady, files: 1, channels: 2)), -23, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(measured(steady, channels: 1)), -26, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(measured(tones([(-23, 5)], sampleRate: 44100), sampleRate: 44100)), -23, accuracy: 0.1)

        // The quiet ends are more than 10 LU down: ungated, this file would read about -24.2.
        let ungated = -23 + 10 * log10((60 + 20 * pow(10, -1.3)) / 80)
        XCTAssertLessThan(ungated, -24)
        XCTAssertEqual(try XCTUnwrap(measured(tones([(-36, 10), (-23, 60), (-36, 10)]))), -23, accuracy: 0.1)
        // Nothing above the -70 LUFS gate, and nothing as long as one gating block.
        XCTAssertNil(try measured(tones([(-75, 5)])))
        XCTAssertNil(try measured(tones([(-23, 0.3)])))
    }

    func testKWeightingMatchesThePublishedFilter() {
        let shelf = Biquad.shelf(48000), highPass = Biquad.highPass(48000)
        let actual = [shelf.b0, shelf.b1, shelf.b2, shelf.a1, shelf.a2, highPass.a1, highPass.a2]
        let published = [1.53512485958697, -2.69169618940638, 1.19839281085285, -1.69065929318241, 0.73248077421585,
                         -1.99004745483398, 0.99007225036621]
        for (a, b) in zip(actual, published) { XCTAssertEqual(a, b, accuracy: 1e-6) }
    }

    func testFractionalHopsIncludeTheComplete400MillisecondBlock() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rate = 11025.0
        let x = tones([(-23, 0.4)], sampleRate: rate)
        XCTAssertEqual(x.count, 4410)
        let short = try writeFile([Array(x.dropLast()), Array(x.dropLast())], sampleRate: rate, in: dir)
        XCTAssertNil(try Loudness.measure(short).integrated)
        let complete = try writeFile([x, x], sampleRate: rate, in: dir)
        XCTAssertEqual(try AVAudioFile(forReading: complete).length, 4410)
        XCTAssertEqual(try XCTUnwrap(Loudness.measure(complete).integrated), -23, accuracy: 0.2)
    }

    func testTruePeakIsReadBetweenSamples() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // A quarter of the sample rate, 45 degrees off: every sample is 3 dB under the crest.
        let x = (0..<48000).map { Float(0.5 * sin(Double.pi / 2 * Double($0) + Double.pi / 4)) }
        XCTAssertLessThan(x.map(abs).max()!, 0.354)
        let peak = try Loudness.measure(writeFile([x], in: dir)).truePeak
        XCTAssertEqual(peak, 20 * log10(0.5), accuracy: 0.2)
    }

    /// A Hann-windowed burst of two tones, as fractions of the sample rate, that meet in one
    /// crest of 1.05 at `center`.
    private func burst(_ low: Double, _ high: Double, center: Double) -> [Float] {
        (0..<512).map { i in
            let t = Double(i) - center
            let window = 0.5 * (1 + cos(2 * Double.pi * t / 511))
            return Float(0.525 * window * (cos(2 * Double.pi * low * t) + cos(2 * Double.pi * high * t)))
        }
    }

    /// The level in dB between samples, from the full sinc sum instead of the meter's filter.
    private func reconstructed(_ x: [Float], at time: Double) -> Double {
        let value = x.enumerated().reduce(0.0) { sum, sample in
            let distance = Double.pi * (time - Double(sample.offset))
            return sum + Double(sample.element) * sin(distance) / distance
        }
        return 20 * log10(abs(value))
    }

    func testTruePeakFindsCrestsNearTheTopOfTheBand() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let crest = 20 * log10(1.05)
        // The eighth-sample crests fall between the phases of a 4x interpolator.
        for (rate, low, center) in [(48000.0, 0.05, 255.5), (48000, 0.05, 255.125),
                                    (44100, 0.05, 255.4), (16000, 1.0 / 16, 255.5),
                                    (16000, 0.05, 255.125)] {
            let x = burst(low, 0.5 - low, center: center)
            XCTAssertEqual(reconstructed(x, at: center), crest, accuracy: 0.01)
            XCTAssertLessThan(20 * log10(Double(x.map(abs).max()!)), crest - 0.2)
            let peak = try Loudness.measure(writeFile([x], sampleRate: rate, in: dir)).truePeak
            XCTAssertEqual(peak, crest, accuracy: 0.1, "\(rate) Hz, crest at \(center)")
        }
    }

    func testNormalizingLimitsACrestBetweenSamplesOfAShortBurst() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let x = burst(1.0 / 16, 7.0 / 16, center: 255.5)            // 1 and 7 kHz
        XCTAssertLessThan(20 * log10(Double(x.map(abs).max()!)), -2)
        XCTAssertGreaterThan(reconstructed(x, at: 255.5), 0.4)
        let input = try writeFile([x], sampleRate: 16000, in: dir)
        XCTAssertNil(try Loudness.measure(input).integrated)
        let output = dir.appendingPathComponent("burst.caf")
        XCTAssertTrue(try Loudness.normalize(input, to: output, channels: 1, target: -16))
        let y = try AudioIO.decodeMono(output).samples
        XCTAssertEqual(y.count, x.count)
        XCTAssertEqual(reconstructed(y, at: 255.5), -1, accuracy: 0.1)
    }

    func testNormalizingLimitsAnOffGridCrestAt48kHz() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let center = 255.125
        let x = burst(0.05, 0.45, center: center).map { $0 * 0.87 }
        XCTAssertLessThan(20 * log10(Double(x.map(abs).max()!)), -1)
        XCTAssertGreaterThan(reconstructed(x, at: center), -0.8)
        let input = try writeFile([x], in: dir)
        XCTAssertNil(try Loudness.measure(input).integrated)
        let output = dir.appendingPathComponent("off-grid.caf")
        XCTAssertTrue(try Loudness.normalize(input, to: output, channels: 1, target: -16))
        let y = try AudioIO.decodeMono(output).samples
        XCTAssertEqual(y.count, x.count)
        XCTAssertEqual(reconstructed(y, at: center), -1, accuracy: 0.03)
        XCTAssertLessThanOrEqual(reconstructed(y, at: center), -1)
    }

    func testNormalizingReachesTheTargetAndHoldsTheTruePeakCeiling() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.caf")

        let quiet = tones([(-30, 5)])
        let quietURL = try writeFile([quiet, quiet], in: dir)
        XCTAssertEqual(try XCTUnwrap(Loudness.measure(quietURL).integrated), -30, accuracy: 0.1)
        XCTAssertTrue(try Loudness.normalize(quietURL, to: output, channels: 2, target: -16))
        XCTAssertEqual(try XCTUnwrap(Loudness.measure(output).integrated), -16, accuracy: 0.1)
        XCTAssertEqual(try AVAudioFile(forReading: output).length, AVAudioFramePosition(quiet.count))

        // A short burst whose true peak is 3 dB over its samples, quieter on the right.
        var left = tones([(-32, 20)])
        for i in 0..<2400 { left[480_000 + i] = Float(0.5 * sin(Double.pi / 2 * Double(i) + Double.pi / 4)) }
        let burstURL = try writeFile([left, left.map { $0 * 0.5 }], in: dir)
        let source = try Loudness.measure(burstURL)
        XCTAssertGreaterThan(source.truePeak - 16 - (try XCTUnwrap(source.integrated)), 3)
        XCTAssertTrue(try Loudness.normalize(burstURL, to: output, channels: 2, target: -16))
        let normalized = try Loudness.measure(output)
        XCTAssertEqual(try XCTUnwrap(normalized.integrated), -16, accuracy: 0.1)
        XCTAssertEqual(normalized.truePeak, -1, accuracy: 0.1)
        XCTAssertLessThanOrEqual(normalized.truePeak, -0.999)
        let file = try AVAudioFile(forReading: output)
        XCTAssertEqual(file.length, AVAudioFramePosition(left.count))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 960_000))
        try file.read(into: buffer)
        let y = try XCTUnwrap(buffer.floatChannelData)
        XCTAssertLessThan((0..<Int(buffer.frameLength)).map { abs(y[1][$0] - 0.5 * y[0][$0]) }.max()!, 1e-5)

        let silence = try writeFile([[Float](repeating: 0, count: 48000)], in: dir)
        let unwritten = dir.appendingPathComponent("silence.caf")
        XCTAssertFalse(try Loudness.normalize(silence, to: unwritten, channels: 1, target: -16))
        XCTAssertFalse(FileManager.default.fileExists(atPath: unwritten.path))
    }

    func testNormalizingGatesAgainAfterTheGain() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let x = tones([(-25, 10), (-39, 10), (-72, 10)])
        let input = try writeFile([x, x], in: dir)
        let source = try Loudness.measure(input)
        let integrated = try XCTUnwrap(source.integrated)
        XCTAssertEqual(integrated, -25.06, accuracy: 0.1)
        // The plain difference lifts the last tone over the absolute gate and lands almost 3 LU low.
        let gain = Float(pow(10, (-16 - integrated) / 20))
        let shifted = x.map { $0 * gain }
        XCTAssertEqual(try XCTUnwrap(Loudness.measure(writeFile([shifted, shifted], in: dir)).integrated), -18.78, accuracy: 0.1)

        let output = dir.appendingPathComponent("gated.caf")
        XCTAssertTrue(try Loudness.normalize(input, to: output, channels: 2, target: -16))
        let normalized = try Loudness.measure(output)
        XCTAssertEqual(try XCTUnwrap(normalized.integrated), -16, accuracy: 0.1)
        XCTAssertLessThan(normalized.truePeak, -6)                   // far from needing the limiter
    }

    func testNormalizingUsesTheRepresentableGainAtTheAbsoluteGate() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("rounded-gain.caf")
        // The first quiet tone crosses the gate when the gain rounds to Float. The second
        // crosses only when the individual samples are rounded after applying that gain.
        for (quietest, phase, scaledEstimate) in [(-79.0630015, 0.0, -18.78), (-79.06300172, 0.05, -16)] {
            let x = tones([(-25, 10), (-39, 10)]) + tones([(quietest, 10)], phase: phase)
            let input = try writeFile([x, x], in: dir)
            let source = try Loudness.measure(input)
            let idealGain = -16 - (try XCTUnwrap(source.integrated))
            let gain = Float(pow(10, idealGain / 20))
            let plane = [Float](repeating: 0, count: TruePeak.before) + x + [Float](repeating: 0, count: TruePeak.after)
            var meter = LoudnessMeter(sampleRate: 48000, channels: 2)
            meter.add([plane, plane], count: x.count)
            XCTAssertEqual(try XCTUnwrap(meter.integrated(gainDB: idealGain)), -16, accuracy: 0.01)
            XCTAssertEqual(try XCTUnwrap(meter.integrated(gainDB: 20 * log10(Double(gain)))),
                           scaledEstimate, accuracy: 0.1)
            let shifted = x.map { $0 * gain }
            XCTAssertEqual(try XCTUnwrap(Loudness.measure(writeFile([shifted, shifted], in: dir)).integrated),
                           -18.78, accuracy: 0.1)

            XCTAssertTrue(try Loudness.normalize(input, to: output, channels: 2, target: -16))
            let normalized = try Loudness.measure(output)
            XCTAssertEqual(try XCTUnwrap(normalized.integrated), -16, accuracy: 0.1)
            XCTAssertLessThan(normalized.truePeak, -6)
        }
    }

    func testScaledLoudnessMatchesMeasuringScaledAudio() throws {
        func meter(_ x: [Float]) -> LoudnessMeter {
            var meter = LoudnessMeter(sampleRate: 48000, channels: 2)
            let plane = [Float](repeating: 0, count: TruePeak.before) + x + [Float](repeating: 0, count: TruePeak.after)
            meter.add([plane, plane], count: x.count)
            return meter
        }
        // Up brings the quietest tone over the absolute gate, down takes it below.
        for (quietest, gainDB) in [(-72.0, 9.0), (-69, -3)] {
            let x = tones([(quietest + 47, 10), (quietest + 33, 10), (quietest, 10)])
            let source = meter(x)
            let gain = Float(pow(10, gainDB / 20))
            let expected = try XCTUnwrap(meter(x.map { $0 * gain }).integrated())
            XCTAssertGreaterThan(abs(expected - (try XCTUnwrap(source.integrated()) + gainDB)), 2)
            XCTAssertEqual(try XCTUnwrap(source.integrated(gainDB: gainDB)), expected, accuracy: 0.01)
        }
    }

    func testNormalizingRefusesToWriteOverTheSource() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = try writeFile([tones([(-30, 1)])], in: dir)
        XCTAssertNotNil(try Loudness.measure(input).integrated)
        let original = try Data(contentsOf: input)
        let symlink = dir.appendingPathComponent("symlink.wav"), hardLink = dir.appendingPathComponent("hard-link.wav")
        let alias = dir.appendingPathComponent("alias.wav")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: input)
        try FileManager.default.linkItem(at: input, to: hardLink)
        try URL.writeBookmarkData(input.bookmarkData(options: .suitableForBookmarkFile), to: alias)
        XCTAssertEqual(try URL(resolvingAliasFileAt: alias).lastPathComponent, input.lastPathComponent)

        for output in [input, symlink, hardLink, alias] {
            XCTAssertThrowsError(try Loudness.normalize(input, to: output, channels: 1, target: -16), output.lastPathComponent) {
                XCTAssertTrue("\($0)".contains("source file"), "\($0)")
            }
            XCTAssertEqual(try Data(contentsOf: input), original)
        }
    }

    func testNormalizingRefusesADestinationRedirectedToTheSource() throws {
        let fm = FileManager.default
        // Redirect during measurement, the gain-only render, and the limiting render.
        for (trigger, target) in [(0.25, -16.0), (0.75, -16), (1.0, -16), (0.7, 3), (1.0, 3)] {
            let dir = try tempDir()
            defer { try? fm.removeItem(at: dir) }
            let recordings = dir.appendingPathComponent("recordings")
            let empty = dir.appendingPathComponent("empty")
            let destination = dir.appendingPathComponent("destination")
            try fm.createDirectory(at: recordings, withIntermediateDirectories: true)
            try fm.createDirectory(at: empty, withIntermediateDirectories: true)
            let input = try writeFile([tones([(-30, 1)])], in: recordings)
            let output = destination.appendingPathComponent(input.lastPathComponent)
            let original = try Data(contentsOf: input)
            XCTAssertNotNil(try Loudness.measure(input).integrated)
            try fm.createSymbolicLink(at: destination, withDestinationURL: empty)
            XCTAssertFalse(fm.fileExists(atPath: output.path))
            var redirected = false
            var redirectError: Error?
            XCTAssertThrowsError(try Loudness.normalize(input, to: output, channels: 1, target: target) { progress in
                guard progress >= trigger, !redirected else { return }
                redirected = true
                do {
                    try fm.removeItem(at: destination)
                    try fm.createSymbolicLink(at: destination, withDestinationURL: recordings)
                } catch {
                    redirectError = error
                }
            }) {
                XCTAssertTrue("\($0)".contains("source file"), "\($0)")
            }
            XCTAssertTrue(redirected)
            XCTAssertNil(redirectError)
            XCTAssertEqual(output.resolvingSymlinksInPath().path, input.resolvingSymlinksInPath().path)
            XCTAssertEqual(try Data(contentsOf: input), original)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: recordings.path), [input.lastPathComponent])
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: empty.path).isEmpty)
        }
    }

    func testNormalizingUngatedAudioLimitsOnlyWhenItExceedsTheCeiling() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let loud = tones([(0, 0.3)])
        let input = try writeFile([loud], in: dir)
        let source = try Loudness.measure(input)
        XCTAssertNil(source.integrated)
        XCTAssertGreaterThan(source.truePeak, -0.5)
        let output = dir.appendingPathComponent("limited.caf")
        XCTAssertTrue(try Loudness.normalize(input, to: output, channels: 1, target: -16))
        let limited = try Loudness.measure(output)
        XCTAssertNil(limited.integrated)
        XCTAssertEqual(limited.truePeak, -1, accuracy: 0.1)
        XCTAssertLessThanOrEqual(limited.truePeak, -0.999)
        XCTAssertEqual(try AVAudioFile(forReading: output).length, AVAudioFramePosition(loud.count))

        let quiet = try writeFile([tones([(-20, 0.3)])], in: dir)
        let quietSource = try Loudness.measure(quiet)
        XCTAssertNil(quietSource.integrated)
        XCTAssertLessThan(quietSource.truePeak, -1)
        let unwritten = dir.appendingPathComponent("quiet.caf")
        XCTAssertFalse(try Loudness.normalize(quiet, to: unwritten, channels: 1, target: -16))
        XCTAssertFalse(FileManager.default.fileExists(atPath: unwritten.path))
    }

    func testStartingAndSeekingDuringReleaseMatchExport() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sampleRate = 48000.0
        let peak = 12000, destination = 12480, frames = 512
        var a = [Float](repeating: 0.05, count: 30000)
        a[peak] = 0.5
        let session = try session(a, [Float](repeating: 0, count: a.count), in: dir, sampleRate: sampleRate)
        var settings = AutoEditSettings()
        settings.seamFadeSeconds = 0
        var rawPlan = session.rawPlan(settings)
        rawPlan.setOffsetDB(0, 24)
        var editedPlan = rawPlan
        editedPlan.gaps = [Gap(atFrame: 12100, lengthFrames: 1000)]
        editedPlan.updateSegments()
        let player = try EditPlayer(session: session)
        player.update(editedPlan)
        player.setPlaybackRequestObserver { _ in }

        for original in [false, true] {
            let plan = original ? rawPlan : editedPlan
            let output = Int(plan.outputFrame(ofSource: Int64(destination)))
            let raw = session.renderTrack(0, plan: plan).map { $0 * 0.5 }
            XCTAssertGreaterThan(raw.map(abs).max()!, 3.9)
            XCTAssertGreaterThan(raw[output], 0.39)
            let url = dir.appendingPathComponent("release-\(original).wav")
            _ = try session.render(plan, to: .mix(url: url))
            let exported = try AudioIO.decodeMono(url).samples
            XCTAssertLessThan(exported[output], raw[output] * 0.5)
            let expected = Array(exported[output..<(output + frames)])

            try player.play(from: Int64(destination), original: original)
            XCTAssertEqual(player.renderCurrentForTesting(frames: frames), expected)

            try player.play(from: 0, original: original)
            _ = player.renderCurrentForTesting(frames: frames)
            player.seek(to: Int64(destination))
            XCTAssertEqual(player.position, Int64(destination))
            XCTAssertEqual(player.renderCurrentForTesting(frames: frames), expected)

            if !original {
                try player.play(fromOutput: Int64(output))
                XCTAssertEqual(player.renderCurrentForTesting(frames: frames), expected)
            }
        }
    }

    func testLiveMixChangesRebuildLimiterHistory() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let peak = 4000, destination = 4160, frames = 64
        var a = [Float](repeating: 0.05, count: 10000)
        a[peak] = 0.5
        let b = [Float](repeating: 0.2, count: a.count)
        let session = try session(a, b, in: dir)
        let quiet = session.rawPlan(AutoEditSettings())
        var loud = quiet
        loud.setOffsetDB(0, 24)
        XCTAssertLessThan(zip(a, b).map { 0.5 * ($0 + $1) }.map(abs).max()!, 1)
        let rawLoud = zip(session.renderTrack(0, plan: loud), b).map { 0.5 * ($0 + $1) }
        XCTAssertGreaterThan(rawLoud[peak], 3.9)
        let url = dir.appendingPathComponent("loud.wav")
        _ = try session.render(loud, to: .mix(url: url))
        let exported = try AudioIO.decodeMono(url).samples
        XCTAssertLessThan(exported[destination + frames], rawLoud[destination + frames] * 0.5)

        enum Change: CaseIterable { case levels, solo, plan }
        for change in Change.allCases {
            let player = try EditPlayer(session: session)
            player.update(loud)
            let before = player.renderForTesting(frames: destination)
            XCTAssertEqual(before.last, exported[destination - 1])
            switch change {
            case .levels: player.setLevels(quiet.trackGains)
            case .solo: player.setTrackGains([0, 1])
            case .plan: player.update(quiet)
            }
            XCTAssertEqual(player.position, Int64(destination))
            let quietSample: Float = change == .solo ? 0.5 * b[destination] : 0.5 * (a[destination] + b[destination])
            let expected = [Float](repeating: quietSample, count: frames)
            XCTAssertGreaterThan(quietSample, 0)
            XCTAssertEqual(player.renderCurrentForTesting(frames: frames), expected, "\(change)")

            // Restoring the loud mix must recover its preceding overload, even though
            // quiet playback had no reduction at all.
            switch change {
            case .levels: player.setLevels(loud.trackGains)
            case .solo: player.setTrackGains([1, 1])
            case .plan: player.update(loud)
            }
            XCTAssertEqual(player.position, Int64(destination + frames))
            XCTAssertEqual(player.renderCurrentForTesting(frames: frames),
                           Array(exported[(destination + frames)..<(destination + 2 * frames)]), "\(change)")
        }
    }

    private func boostedPlan(_ session: AutoEditSession, level: Bool) -> EditPlan {
        var settings = AutoEditSettings()
        settings.levelTracks = level
        var plan = session.rawPlan(settings)
        plan.setOffsetDB(0, 24)
        plan.edits = [ReviewEdit(kind: .manual, scope: .both, startFrame: 8000, endFrame: 12000, fadeFrames: 0, isEnabled: true)]
        plan.updateSegments()
        return plan
    }

    func testBoostIsLimitedAlikeInPlaybackAndOriginal() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = tone(32000, 0.5), b = tone(32000, 0.4)
        let session = try session(a, b, in: dir)
        let player = try EditPlayer(session: session)
        for level in [false, true] {
            let plan = boostedPlan(session, level: level)
            let scale: Float = level ? 1 : 0.5, gains = plan.trackGains
            let tracks = (0..<2).map { session.renderTrack($0, plan: plan) }
            let raw = zip(tracks[0], tracks[1]).map { scale * ($0 + $1) }
            let rawOriginal = zip(a, b).map { scale * ($0 * gains[0] + $1 * gains[1]) }
            XCTAssertGreaterThan(raw.map(abs).max()!, 1)
            XCTAssertGreaterThan(rawOriginal.map(abs).max()!, 1)

            player.update(plan)
            let live = player.renderForTesting(frames: raw.count)
            XCTAssertLessThan(zip(live, limited(raw, block: 4096)).map { abs($0 - $1) }.max()!, 1e-5)
            let original = player.renderForTesting(frames: rawOriginal.count, original: true)
            XCTAssertLessThan(zip(original, limited(rawOriginal, block: 4096)).map { abs($0 - $1) }.max()!, 1e-5)
        }
    }

    func testBoostIsLimitedAlikeInMixAndTracks() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try session(tone(32000, 0.5), tone(32000, 0.4), in: dir)
        for level in [false, true] {
            let plan = boostedPlan(session, level: level)
            let scale: Float = level ? 1 : 0.5
            let tracks = (0..<2).map { session.renderTrack($0, plan: plan) }
            let raw = zip(tracks[0], tracks[1]).map { scale * ($0 + $1) }
            XCTAssertGreaterThan(raw.map(abs).max()!, 1)
            XCTAssertGreaterThan(tracks[0].map(abs).max()!, 1)
            XCTAssertLessThan(tracks[1].map(abs).max()!, 1)

            let url = dir.appendingPathComponent("mix-\(level).wav")
            _ = try session.render(plan, to: .mix(url: url))
            XCTAssertEqual(try AudioIO.decodeMono(url).samples, limited(raw, block: 4096))
            let files = try session.render(plan, to: .twoTracks(directory: dir)).files.map {
                try AudioIO.decodeMono(URL(fileURLWithPath: $0)).samples
            }
            XCTAssertEqual(files[0], limited(tracks[0], block: 4096))
            XCTAssertEqual(files[1], tracks[1])                      // never over: unchanged
        }
    }

    func testLeveledMixUnderFullScaleIsUnchanged() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try session(tone(32000, 0.2), tone(32000, 0.2), in: dir)
        var settings = AutoEditSettings()
        settings.levelTracks = true
        var plan = session.rawPlan(settings)
        plan.setOffsetDB(0, 10.5)
        plan.setOffsetDB(1, 10.5)
        let raw = zip(session.renderTrack(0, plan: plan), session.renderTrack(1, plan: plan)).map { $0 + $1 }
        let peak = Double(raw.map(abs).max()!)
        XCTAssertGreaterThan(peak, pow(10, settings.levelPeakCeilingDB / 20))   // over the leveler's ceiling
        XCTAssertLessThan(peak, 1)
        let url = dir.appendingPathComponent("mix.wav")
        _ = try session.render(plan, to: .mix(url: url))
        XCTAssertEqual(try AudioIO.decodeMono(url).samples, raw)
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
}
