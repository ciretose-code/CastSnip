import XCTest
#if canImport(FoundationModels)
import FoundationModels
#endif
@testable import AutoEditKit

/// The long passes stop when their task is cancelled, and report progress.
final class CancellationTests: XCTestCase {
    let rate = 48_000.0
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("autoedit-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// `seconds` of a quiet tone, as a float WAV.
    func wav(_ name: String, seconds: Double) throws -> URL {
        let n = Int(seconds * rate)
        let x = (0..<n).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let url = dir.appendingPathComponent(name)
        try AutoEditSession.writeWAV(x, rate: rate, to: url)
        return url
    }

    /// Runs `body` in a task; `cancelNow()` inside it cancels that task (deterministically,
    /// from the pass's own progress callback).
    func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async -> Result<T, Error> {
        await Task { Result { try body() } }.value
    }
    static func cancelNow() { withUnsafeCurrentTask { $0?.cancel() } }

    func testDecodeStopsAfterCancelAndReportsProgress() async throws {
        let url = try wav("a.wav", seconds: 10)   // ~8 read blocks
        // uncancelled: progress rises to 1
        let reports = Box<[Double]>([])
        let full = await run { try AudioIO.decodeMono(url, progress: { p in reports.mutate { $0.append(p) } }) }
        XCTAssertEqual(try full.get().samples.count, Int(10 * rate))
        XCTAssertEqual(reports.value.last, 1)
        XCTAssertEqual(reports.value, reports.value.sorted())
        XCTAssertGreaterThan(reports.value.count, 4)

        // cancelled at the first report: stops before reading the rest
        let calls = Box(0)
        let stopped = await run {
            try AudioIO.decodeMono(url, progress: { _ in calls.mutate { $0 += 1 }; Self.cancelNow() })
        }
        XCTAssertThrowsError(try stopped.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertEqual(calls.value, 1)
    }

    func testResampleStopsWhenCancelled() async throws {
        let audio = MonoAudio(samples: [Float](repeating: 0.1, count: Int(5 * rate)), sampleRate: rate)
        let done = await run { try AudioIO.resample(audio, to: 16_000) }
        XCTAssertNoThrow(try done.get())
        let stopped = await run { Self.cancelNow(); return try AudioIO.resample(audio, to: 16_000) }
        XCTAssertThrowsError(try stopped.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        // the caller's own check works off-task too (filler detection's workers use it)
        XCTAssertThrowsError(try AudioIO.resample(audio, to: 16_000, cancel: { throw AutoEditError.cancelled }))
    }

    /// The app's filler model, read from the repository.
    static let builtInModel = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        .appendingPathComponent("Models/pu-all23.autoeditmodel")

    func testResampleReportsOncePerBlock() throws {
        for source in [48_000.0, 16_000.0] {   // converted, and passed straight through
            let audio = MonoAudio(samples: [Float](repeating: 0.1, count: Int(20 * source)), sampleRate: source)
            var blocks = 0
            var reports: [Double] = []
            try AudioIO.resample(audio, to: 16_000, progress: { reports.append($0) }) { _ in blocks += 1 }
            XCTAssertGreaterThan(blocks, 3)
            XCTAssertEqual(reports.count, blocks)
            XCTAssertEqual(reports, reports.sorted())
            XCTAssertEqual(reports.last, 1)
        }
    }

    /// Preparing either track moves the progress, one call at a time, before the model starts.
    func testDetectFillersReportsWhilePreparingBothTracks() throws {
        let model = try FillerModel(bundle: Self.builtInModel)
        let share = AutoEditSession.extractionShare
        for (i, seconds) in [(30.0, 30.0), (30.0, 14.0), (14.0, 30.0)].enumerated() {
            let a = try wav("a\(i).wav", seconds: seconds.0), b = try wav("b\(i).wav", seconds: seconds.1)
            let session = try AutoEditSession.forTesting(tracks: [a, b])
            for track in session.audio {
                XCTAssertGreaterThan(track.duration * FillerFeatures.rate / 65_536, 3, "the signal spans several converted blocks")
            }
            let reports = Box<[Double]>([]), overlaps = Box(0), busy = NSLock()
            _ = try session.detectFillers(session.rawPlan(AutoEditSettings()), model: model, progress: { p in
                let alone = busy.try()
                if !alone { overlaps.mutate { $0 += 1 } }
                reports.mutate { $0.append(p) }
                Thread.sleep(forTimeInterval: 0.02)   // long enough for the other worker to finish a block
                if alone { busy.unlock() }
            })
            let values = reports.value
            XCTAssertGreaterThan(values.filter { $0 < share }.count, 4, "\(seconds)")
            XCTAssertEqual(values, values.sorted(), "\(seconds)")
            XCTAssertEqual(values.last, 1, "\(seconds)")
            XCTAssertEqual(overlaps.value, 0, "\(seconds)")
            // with one track unreported, the progress would jump by half the share
            let steps = zip([0] + values, values).map { $1 - $0 }
            XCTAssertLessThan(steps.max() ?? 1, share / 3, "\(seconds)")
        }
    }

    func testSessionLoadStopsWhenCancelled() async throws {
        let a = try wav("a.wav", seconds: 6), b = try wav("b.wav", seconds: 6)
        let session = try AutoEditSession(tracks: [a, b])
        let stopped = await run { _ = try session.load(progress: { _ in Self.cancelNow() }) }
        XCTAssertThrowsError(try stopped.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertTrue(session.audio.isEmpty, "a cancelled load keeps nothing")

        let reports = Box<[Double]>([])
        let loaded = await run { try session.load(progress: { p in reports.mutate { $0.append(p) } }) }
        XCTAssertEqual(try loaded.get().totalFrames, Int64(6 * rate))
        XCTAssertEqual(reports.value.last, 1)
        XCTAssertEqual(reports.value, reports.value.sorted())
    }

    func testRenderStopsWhenCancelledAndReportsProgress() async throws {
        let a = try wav("a.wav", seconds: 4), b = try wav("b.wav", seconds: 4)
        let session = try AutoEditSession.forTesting(tracks: [a, b])
        let plan = session.rawPlan(AutoEditSettings())
        let out = dir.appendingPathComponent("mix.wav")

        let stopped = await run { _ = try session.render(plan, to: .mix(url: out), progress: { _ in Self.cancelNow() }) }
        XCTAssertThrowsError(try stopped.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }

        let reports = Box<[Double]>([])
        let done = await run { try session.render(plan, to: .mix(url: out), progress: { p in reports.mutate { $0.append(p) } }) }
        XCTAssertEqual(try done.get().files, [out.path])
        XCTAssertEqual(reports.value.first, 0.1)
        XCTAssertEqual(reports.value.last, 1)
        XCTAssertEqual(reports.value, reports.value.sorted())
        XCTAssertEqual(try AudioIO.decodeMono(out).samples.count, Int(4 * rate))
    }

    func testRenderTwoTracksStopsWhenCallerCancels() throws {
        let a = try wav("a.wav", seconds: 2), b = try wav("b.wav", seconds: 2)
        let session = try AutoEditSession.forTesting(tracks: [a, b])
        let plan = session.rawPlan(AutoEditSettings())
        var checks = 0
        XCTAssertThrowsError(try session.render(plan, to: .twoTracks(directory: dir), cancel: {
            checks += 1
            if checks > 2 { throw AutoEditError.cancelled }
        }))
    }
}

/// Capability checks: each answers available, or unavailable with a reason.
final class CapabilityTests: XCTestCase {
    func testFillerModelReasons() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cap-\(UUID().uuidString).autoeditmodel")
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(Capabilities.fillerModel(at: nil).reason, .modelMissing("(no location set)"))
        XCTAssertEqual(Capabilities.fillerModel(at: dir), .unavailable(.modelMissing(dir.path)))

        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard case .unavailable(.modelInvalid) = Capabilities.fillerModel(at: dir) else { return XCTFail("no manifest") }

        var manifest: [String: Any] = ["format": "something-else", "formatVersion": 1]
        func writeManifest() throws {
            var m = manifest
            // a complete manifest, so only the fields under test decide the answer
            m["modelID"] = "test"; m["checkpointSha256"] = ""; m["trainingEpisodes"] = [Int](); m["classes"] = ["other", "speech", "filler"]
            m["input"] = ["name": "x", "paired": true, "melBins": 4, "otherTrackPadValue": 0]
            m["output"] = ["name": "y", "softmax": true]
            m["chunking"] = ["chunk": 10, "context": 2, "maxFrames": 100]
            m["decoding"] = ["fillerClass": 2, "high": 0.7, "low": 0.4, "smoothFrames": 1, "mergeGapFrames": 1,
                             "minFrames": 1, "maxFrames": 10, "framesPerSecond": 100]
            m["tiers"] = ["tAuto": 0.9]
            m["edges"] = ["threshold": 0.02, "fade": 0.11, "guard": 0.03, "bridge": 5, "flicker": 3, "isolationGap": 0.1,
                          "otherSpeechFraction": 0.5, "roleWindow": 5, "minimumFade": 0.01]
            try JSONSerialization.data(withJSONObject: m).write(to: dir.appendingPathComponent("manifest.json"))
        }
        try writeManifest()
        guard case .unavailable(.modelInvalid(let why)) = Capabilities.fillerModel(at: dir) else { return XCTFail("wrong format") }
        XCTAssertTrue(why.contains("something-else"), why)

        manifest["format"] = "autoeditmodel"
        try writeManifest()
        XCTAssertEqual(Capabilities.fillerModel(at: dir), .unavailable(.modelInvalid("Detector.mlmodelc is missing")))

        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Detector.mlmodelc"), withIntermediateDirectories: true)
        XCTAssertEqual(Capabilities.fillerModel(at: dir), .available)
        // loading an empty compiled model fails, and says so
        guard case .unavailable(.modelInvalid) = Capabilities.fillerModel(at: dir, load: true) else { return XCTFail("empty model loaded") }
    }

    func testReasonsHaveMessages() {
        let reasons: [UnavailableReason] = [.osTooOld, .deviceNotEligible, .appleIntelligenceNotEnabled, .modelNotReady,
                                            .speechUnavailable, .unsupportedLocale("xx"), .assetsNotInstalled("en_US"),
                                            .modelMissing("/m"), .modelInvalid("bad"), .other("why")]
        for r in reasons { XCTAssertFalse(r.description.isEmpty) }
        XCTAssertTrue(FeatureAvailability.available.isAvailable)
        XCTAssertNil(FeatureAvailability.available.reason)
        XCTAssertFalse(FeatureAvailability.unavailable(.osTooOld).isAvailable)
    }

    func testMissingSpeechModelCanStillRun() {
        // starting transcription downloads the speech model, so that state can run
        XCTAssertTrue(FeatureAvailability.available.canRun)
        XCTAssertTrue(FeatureAvailability.unavailable(.assetsNotInstalled("en_US")).canRun)
        XCTAssertFalse(FeatureAvailability.unavailable(.assetsNotInstalled("en_US")).isAvailable)
        // nothing the app can start fixes these
        let blocked: [UnavailableReason] = [.osTooOld, .deviceNotEligible, .appleIntelligenceNotEnabled, .modelNotReady,
                                            .speechUnavailable, .unsupportedLocale("xx"),
                                            .modelMissing("/m"), .modelInvalid("bad"), .other("why")]
        for r in blocked { XCTAssertFalse(FeatureAvailability.unavailable(r).canRun, "\(r)") }
        XCTAssertTrue(UnavailableReason.assetsNotInstalled("en_US").description.contains("first time you transcribe"))
    }

    func testLanguageModelReasonMapping() throws {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, iOS 26.0, *) else { throw XCTSkip("needs macOS 26") }
        XCTAssertEqual(Capabilities.languageModel(.available), .available)
        XCTAssertEqual(Capabilities.languageModel(.unavailable(.deviceNotEligible)), .unavailable(.deviceNotEligible))
        XCTAssertEqual(Capabilities.languageModel(.unavailable(.appleIntelligenceNotEnabled)), .unavailable(.appleIntelligenceNotEnabled))
        XCTAssertEqual(Capabilities.languageModel(.unavailable(.modelNotReady)), .unavailable(.modelNotReady))
        // the live answer is one of these (whatever this Mac has)
        let live = Capabilities.languageModel()
        XCTAssertNotEqual(live, .unavailable(.osTooOld))
        #else
        throw XCTSkip("no FoundationModels")
        #endif
    }

    func testSpeechTranscriptionAnswersWithoutDownloading() async throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { throw XCTSkip("needs macOS 26") }
        let live = await Capabilities.speechTranscription()
        XCTAssertNotEqual(live, .unavailable(.osTooOld))
        let made = await Capabilities.speechTranscription(locale: Locale(identifier: "zz-ZZ"))
        XCTAssertFalse(made.isAvailable)
    }
}

/// A tiny lock-protected box for collecting values from callbacks.
final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T { lock.withLock { v } }
    func mutate(_ f: (inout T) -> Void) { lock.withLock { f(&v) } }
}
