import CryptoKit
import XCTest
@testable import AutoEditKit

/// Guard for the iPad memory work (plans/ipad/phase1-memory-design.md): `render` will
/// stop building whole-episode arrays and write in chunks, and the tracks will move to
/// mapped storage. Neither change may alter a single output sample.
///
/// - The golden hashes pin today's samples for a synthetic edit plan that uses every
///   layer: silence mutes, a filler mute, a shared cut, tighten cuts, an inserted gap
///   with a moved clip, leveling (with and without the clip guard) and chapter cues.
/// - `render` must write exactly the bytes `writeWAV` writes for the whole-array
///   reference (same header, same samples, same cue chunks).
/// - `renderTrack(range:)` pieces of any size must join into the whole track.
///
/// If a golden hash changes, the output changed. Update it only for a deliberate change
/// to the edit arithmetic, never for a storage or streaming refactor.
final class RenderParityTests: XCTestCase {
    static let rate = 16000.0

    /// Deterministic speech-like tracks: tone bursts with noise, pauses between them.
    static func track(seed: UInt64, seconds: Int, amp: Double, bursts: [(Double, Double)]) -> [Float] {
        var state = seed
        func noise() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53) * 2 - 1
        }
        let n = seconds * Int(rate)
        var x = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / rate
            let on = bursts.contains { t >= $0.0 && t < $0.1 }
            let v = on ? amp * (0.6 * sin(2 * .pi * (180 + 40 * Double(seed % 5)) * t) + 0.4 * noise()) : 0.0005 * noise()
            x[i] = Float(v)
        }
        return x
    }

    func makeSession() throws -> (AutoEditSession, URL) {
        let a = Self.track(seed: 1, seconds: 20, amp: 0.3, bursts: [(0, 3), (5.2, 9), (9.5, 12), (15, 17.5)])
        let b = Self.track(seed: 2, seconds: 20, amp: 0.05, bursts: [(3.1, 5), (12.5, 13.5), (16, 16.6)])
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("render-parity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ua = dir.appendingPathComponent("a.wav"), ub = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(a, rate: Self.rate, to: ua)
        try AutoEditSession.writeWAV(b, rate: Self.rate, to: ub)
        return (try AutoEditSession.forTesting(tracks: [ua, ub]), dir)
    }

    /// Every layer the renderer applies. `levelTracks` switches the mix law.
    func makePlan(_ s: AutoEditSession, levelTracks: Bool, ceilingDB: Double = -1) throws -> EditPlan {
        var settings = AutoEditSettings()
        settings.levelTracks = levelTracks
        settings.levelPeakCeilingDB = ceilingDB
        var p = s.removeSilence(s.rawPlan(settings))
        p.edits = [
            ReviewEdit(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, kind: .filler, scope: .track(0),
                       startFrame: 112_000, endFrame: 118_400, fadeFrames: 800, isEnabled: true),
            ReviewEdit(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, kind: .falseStart, scope: .both,
                       startFrame: 144_000, endFrame: 150_400, fadeFrames: 160, isEnabled: true),
            ReviewEdit(id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!, kind: .filler, scope: .track(1),
                       startFrame: 60_000, endFrame: 62_000, fadeFrames: 100, isEnabled: false),   // off: no effect
        ]
        p.updateSegments()
        // B talks over A at 16.0-16.6 s: make room after A's phrase and move B into it
        guard let r = s.untangle(p, track: 1, start: 256_000, end: 265_600, maxWait: 6) else {
            throw XCTSkip("synthetic crosstalk not found (fixture changed)")
        }
        p = s.tighten(r.plan)
        p.chapters = [
            ChapterMark(id: UUID(uuidString: "00000000-0000-0000-0000-00000000000a")!, anchorFrame: 80_000, title: "Second", status: .accepted),
            ChapterMark(id: UUID(uuidString: "00000000-0000-0000-0000-00000000000b")!, anchorFrame: 200_000, title: "Third", status: .accepted),
            ChapterMark(id: UUID(uuidString: "00000000-0000-0000-0000-00000000000c")!, anchorFrame: 240_000, title: "Rejected", status: .rejected),
        ]
        return p
    }

    static func hash(_ x: [Float]) -> String {
        x.withUnsafeBytes { SHA256.hash(data: $0) }.map { String(format: "%02x", $0) }.joined()
    }

    static func pcmHash(_ url: URL) throws -> String { hash(try AudioIO.decodeMono(url).samples) }

    /// The whole-array mix exactly as `render(.mix)` computes it today.
    static func referenceMix(_ s: AutoEditSession, _ p: EditPlan) -> [Float] {
        var mix = zip(s.renderTrack(0, plan: p), s.renderTrack(1, plan: p)).map { $0 + $1 }
        if p.settings.levelTracks {
            let peak = mix.reduce(Float(0)) { max($0, abs($1)) }
            let ceiling = Float(pow(10, p.settings.levelPeakCeilingDB / 20))
            if peak > ceiling { let k = ceiling / peak; for i in mix.indices { mix[i] *= k } }
        } else {
            for i in mix.indices { mix[i] *= 0.5 }
        }
        return mix
    }

    // Golden SHA-256 of the Float32 samples (macOS, arm64), recorded before the streamed render.
    static let golden: [String: String] = [
        "trackA": "671aaf17f36434a7a1856e0df53a9ecb1ef15dc4ee0e101eabf32a94cf37406c",
        "trackB": "1fd44ad19ce4d1530e3ee83eefb75a0c05f99c7c2b5fd0e00bd76b5618725272",
        "mixPlain": "90a682e46d348a403a0ba69c24aafba0f92ece18612a89841d38d777b790125a",
        "mixLeveled": "e2cfc3beda53fd5d04697b6fda75626a97a3ec929a2a24c8c75ffecafa61fe3d",
        "mixLeveledClipGuard": "964ee843aecc22e5c2af2b66cdd25a1b3cd4d84406e1e8a9ca963de22a2b8ac7",
    ]

    func testPlanUsesEveryLayer() throws {
        let (s, dir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = try makePlan(s, levelTracks: true)
        XCTAssertFalse(p.silenceMutes.isEmpty)
        XCTAssertFalse(p.tightenCuts.isEmpty)
        XCTAssertEqual(p.gaps.count, 1); XCTAssertEqual(p.moves.count, 1)
        XCTAssertGreaterThan(p.cuts.count, 1)
        XCTAssertEqual(p.chapterCues().count, 3)   // Intro + two accepted
        XCTAssertNotEqual(p.trackGainDB, [0, 0])
    }

    func testTwoTrackRenderMatchesGoldenAndWriteWAV() throws {
        let (s, dir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = try makePlan(s, levelTracks: true)
        let out = dir.appendingPathComponent("two")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let report = try s.render(p, to: .twoTracks(directory: out))
        XCTAssertEqual(report.files.count, 2)
        for t in 0..<2 {
            let file = URL(fileURLWithPath: report.files[t])
            let reference = s.renderTrack(t, plan: p)
            XCTAssertEqual(Self.hash(reference), Self.golden[t == 0 ? "trackA" : "trackB"], "track \(t) samples changed")
            XCTAssertEqual(try Self.pcmHash(file), Self.golden[t == 0 ? "trackA" : "trackB"])
            let ref = dir.appendingPathComponent("ref-\(t).wav")
            try AutoEditSession.writeWAV(reference, rate: p.sampleRate, to: ref, cues: p.chapterCues())
            XCTAssertEqual(try Data(contentsOf: file), try Data(contentsOf: ref), "track \(t) file bytes differ from writeWAV")
        }
    }

    func testMixRenderMatchesGoldenAndWriteWAV() throws {
        let (s, dir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        // ceiling -1 dB: the leveled sum stays under it; ceiling -30 dB: the clip guard scales it
        for (name, level, ceiling) in [("mixPlain", false, -1.0), ("mixLeveled", true, -1.0), ("mixLeveledClipGuard", true, -30.0)] {
            let p = try makePlan(s, levelTracks: level, ceilingDB: ceiling)
            let url = dir.appendingPathComponent("\(name).wav")
            _ = try s.render(p, to: .mix(url: url))
            let reference = Self.referenceMix(s, p)
            XCTAssertEqual(Self.hash(reference), Self.golden[name], "\(name): samples changed")
            XCTAssertEqual(try Self.pcmHash(url), Self.golden[name], "\(name): rendered file samples changed")
            let ref = dir.appendingPathComponent("\(name)-ref.wav")
            try AutoEditSession.writeWAV(reference, rate: p.sampleRate, to: ref, cues: p.chapterCues())
            XCTAssertEqual(try Data(contentsOf: url), try Data(contentsOf: ref), "\(name): file bytes differ from writeWAV")
        }
        // the clip guard really scaled (otherwise the third case tests nothing new)
        let guarded = Self.referenceMix(s, try makePlan(s, levelTracks: true, ceilingDB: -30))
        XCTAssertEqual(Double(guarded.map(abs).max()!), pow(10, -30.0 / 20), accuracy: 1e-6)
    }

    /// Pieces of any size (one frame, odd sizes across seams, fades, the gap and the
    /// moved clip) join into exactly the whole track: what a chunked writer relies on.
    func testRangePiecesJoinIntoWholeTrack() throws {
        let (s, dir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = try makePlan(s, levelTracks: true)
        let total = p.outputFrames
        for t in 0..<2 {
            let whole = s.renderTrack(t, plan: p)
            XCTAssertEqual(Int64(whole.count), total)
            for chunk: Int64 in [4097, 16000, 65536] {
                var joined: [Float] = []
                var o: Int64 = 0
                while o < total { let r = o..<min(total, o + chunk); joined += s.renderTrack(t, plan: p, range: r); o = r.upperBound }
                XCTAssertEqual(joined, whole, "track \(t), chunk \(chunk)")
            }
            // single frames around the moved clip and the first seam
            let dest = p.destination(p.moves[0])
            for o in [dest - 1, dest, dest + 1, dest + p.moves[0].lengthFrames - 1, p.segments[1].outputStart] {
                XCTAssertEqual(s.renderTrack(t, plan: p, range: o..<(o + 1)), [whole[Int(o)]], "track \(t), frame \(o)")
            }
        }
    }

    /// A render cancelled part-way leaves no partial file, and leaves an existing file at
    /// the destination untouched; a finished render leaves no temporary file behind.
    func testCancelledRenderLeavesNoPartialFile() throws {
        let (s, dir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        for level in [false, true] {
            let p = try makePlan(s, levelTracks: level)
            let out = dir.appendingPathComponent("out-\(level)")
            try fm.createDirectory(at: out, withIntermediateDirectories: true)
            let mix = out.appendingPathComponent("mix.wav")
            try Data("previous".utf8).write(to: mix)
            // ~20 one-second chunks per pass: before the first chunk, mid-way, just before the
            // move into place, and (leveled mix) during the second, writing pass
            for after in [0, 3, 20, 30] {
                var calls = 0
                XCTAssertThrowsError(try s.render(p, to: .mix(url: mix), cancel: {
                    calls += 1; if calls > (level ? after : min(after, 20)) { throw CancellationError() }
                }))
                calls = 0
                XCTAssertThrowsError(try s.render(p, to: .twoTracks(directory: out), cancel: {
                    calls += 1; if calls > min(after, 20) { throw CancellationError() }
                }))
                XCTAssertEqual(try fm.contentsOfDirectory(atPath: out.path), ["mix.wav"], "cancel after \(after) checks")
                XCTAssertEqual(try Data(contentsOf: mix), Data("previous".utf8))
            }
            _ = try s.render(p, to: .mix(url: mix))
            _ = try s.render(p, to: .twoTracks(directory: out))
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: out.path).sorted(), ["A-a-edited.wav", "B-b-edited.wav", "mix.wav"])
            XCTAssertEqual(try Self.pcmHash(mix), Self.golden[level ? "mixLeveled" : "mixPlain"])
        }
    }
}
