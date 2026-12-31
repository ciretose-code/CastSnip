import XCTest
@testable import AutoEditKit

final class ClickDetectorTests: XCTestCase {
    private let rate = 48_000.0
    private let spikeFrame = 24_000

    /// Uniform noise at the given RMS, with a fixed seed.
    private func noise(_ count: Int, rms: Float, seed: UInt64 = 1) -> [Float] {
        var state = seed
        let amplitude = rms * Float(3).squareRoot()
        return (0..<count).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return amplitude * (Float(state >> 40) / Float(1 << 24) * 2 - 1)
        }
    }

    private func session(_ a: [Float], _ b: [Float]) throws -> AutoEditSession {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("click-detector-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let aURL = dir.appendingPathComponent("a.wav"), bURL = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(a, rate: rate, to: aURL)
        try AutoEditSession.writeWAV(b, rate: rate, to: bURL)
        return try AutoEditSession.forTesting(tracks: [aURL, bURL])
    }

    func testFindsAOneOrTwoSampleFullScaleSpikeInNearSilence() throws {
        for spike: [Float] in [[1], [1, -0.9]] {
            var samples = noise(Int(rate), rms: 1e-4)
            samples.replaceSubrange(spikeFrame..<(spikeFrame + spike.count), with: spike)
            let clicks = ClickDetector.detect(samples, rate: rate)
            XCTAssertEqual(clicks.count, 1)
            let click = try XCTUnwrap(clicks.first)
            XCTAssertEqual(Double(click.peakFrame - Int64(spikeFrame)) / rate, 0, accuracy: 0.001)
        }
    }

    func testFindsASpikeInLowBackgroundNoise() throws {
        var samples = noise(Int(rate), rms: 0.001)
        samples[spikeFrame] += 1
        let clicks = ClickDetector.detect(samples, rate: rate)
        XCTAssertEqual(clicks.count, 1)
        let click = try XCTUnwrap(clicks.first)
        XCTAssertEqual(Double(click.peakFrame - Int64(spikeFrame)) / rate, 0, accuracy: 0.001)
    }

    func testFindsASpikeAtFifteenPercentOfFullScale() throws {
        var samples = noise(Int(rate), rms: 1e-4)
        samples[spikeFrame] = 0.15
        let clicks = ClickDetector.detect(samples, rate: rate)
        XCTAssertEqual(clicks.count, 1)
        let click = try XCTUnwrap(clicks.first)
        XCTAssertEqual(Double(click.peakFrame - Int64(spikeFrame)) / rate, 0, accuracy: 0.001)
        XCTAssertEqual(click.peak, 0.15, accuracy: 0.001)
    }

    func testFindsAndMutesTwoClicksSixMillisecondsApart() throws {
        let silence = [Float](repeating: 0, count: Int(rate))
        let secondFrame = spikeFrame + 288
        var samples = silence
        samples[spikeFrame] = 1
        samples[secondFrame] = 1
        let session = try session(samples, silence)
        let plan = session.detectClicks(session.rawPlan(AutoEditSettings()))
        XCTAssertEqual(plan.edits.compactMap { $0.proposal?.coreStartFrame }, [Int64(spikeFrame), Int64(secondFrame)])
        let rendered = session.renderTrack(0, plan: plan)
        XCTAssertEqual(rendered[spikeFrame], 0)
        XCTAssertEqual(rendered[secondFrame], 0)
    }

    func testATransientSplitByAZeroCrossingIsOneClick() throws {
        var samples = [Float](repeating: 0, count: Int(rate))
        samples.replaceSubrange(spikeFrame..<(spikeFrame + 3), with: [1, 0, -1])
        let clicks = ClickDetector.detect(samples, rate: rate)
        XCTAssertEqual(clicks.count, 1)
        let click = try XCTUnwrap(clicks.first)
        XCTAssertEqual(click.firstFrame, Int64(spikeFrame))
        XCTAssertEqual(click.lastFrame, Int64(spikeFrame + 2))

        let session = try session(samples, [Float](repeating: 0, count: samples.count))
        let plan = session.detectClicks(session.rawPlan(AutoEditSettings()))
        XCTAssertEqual(plan.edits.count, 1)
        let rendered = session.renderTrack(0, plan: plan)
        XCTAssertEqual(rendered[spikeFrame], 0)
        XCTAssertEqual(rendered[spikeFrame + 2], 0)
    }

    func testARejectedPeakDoesNotHideAClickJustAfterIt() {
        // The second spike is in the first spike's near-after window, so the first fails.
        // The first is inside the second spike's 3 ms look-back gap, so the second passes.
        var samples = [Float](repeating: 0, count: Int(rate))
        samples[spikeFrame] = 1
        samples[spikeFrame + 84] = 1
        let clicks = ClickDetector.detect(samples, rate: rate)
        XCTAssertEqual(clicks.map(\.peakFrame), [Int64(spikeFrame + 84)])
    }

    func testReconsidersAPlateauAfterTheLastLargerSampleLeavesLookBack() {
        var samples = [Float](repeating: 0, count: Int(rate))
        samples[spikeFrame - 144] = 1
        samples[spikeFrame] = 1
        samples[spikeFrame + 1] = 1
        let plateau = (spikeFrame + 145)...(spikeFrame + 151)
        for frame in plateau { samples[frame] = 0.9 }

        // The first plateau sample sees the larger sample 144 frames back. The next sample
        // clears that look-back check, and contrast is measured from the whole plateau's center.
        let clicks = ClickDetector.detect(samples, rate: rate)
        XCTAssertEqual(clicks, [.init(peakFrame: Int64(spikeFrame + 148),
                                      firstFrame: Int64(plateau.lowerBound),
                                      lastFrame: Int64(plateau.upperBound), peak: 0.9)])
    }

    func testMeasuresContrastFromTheMiddleOfAClippedPeak() throws {
        var samples = [Float](repeating: 0, count: Int(rate))
        let plateau = spikeFrame..<(spikeFrame + 84)
        samples.replaceSubrange(plateau, with: repeatElement(1, count: plateau.count))
        let clicks = ClickDetector.detect(samples, rate: rate)
        XCTAssertEqual(clicks.count, 1)
        let click = try XCTUnwrap(clicks.first)
        XCTAssertEqual(click.peakFrame, Int64(spikeFrame + 41))
        XCTAssertEqual(click.firstFrame, Int64(plateau.lowerBound))
        XCTAssertEqual(click.lastFrame, Int64(plateau.upperBound - 1))
    }

    func testMeasuresContrastFromTheMiddleOfAPlateauEnteredPartWay() throws {
        // A lone spike 2.6 ms before a clipped plateau of the same height. The spike fails
        // (the plateau is in its after window), and the scan resumes at the plateau.
        // A 0.6 sample 6.1 ms after the plateau's middle is just past the near-after window
        // measured from the middle, but 5.6 ms after the plateau's end, inside a window
        // measured from there, where it would bring the contrast under 30 dB.
        var samples = [Float](repeating: 0, count: Int(rate))
        samples[spikeFrame] = 1
        let plateau = (spikeFrame + 125)...(spikeFrame + 175)
        for k in plateau { samples[k] = 1 }
        samples[spikeFrame + 443] = 0.6
        let clicks = ClickDetector.detect(samples, rate: rate)
        XCTAssertEqual(clicks.count, 1)
        let click = try XCTUnwrap(clicks.first)
        XCTAssertEqual(click.firstFrame, Int64(plateau.lowerBound))
        XCTAssertEqual(click.lastFrame, Int64(plateau.upperBound))
        XCTAssertEqual(click.peakFrame, Int64(spikeFrame + 150))
    }

    func testWidthIsTheUnbrokenRunAroundThePeak() throws {
        // A separate half-peak sample 2.5 ms before the spike: not part of the click.
        var before = noise(Int(rate), rms: 1e-4)
        before[spikeFrame] = 1
        before[spikeFrame - 120] = 0.6
        let clicks = ClickDetector.detect(before, rate: rate)
        XCTAssertEqual(clicks.count, 1)
        let click = try XCTUnwrap(clicks.first)
        XCTAssertEqual(click.peakFrame, Int64(spikeFrame))
        XCTAssertEqual(click.firstFrame, Int64(spikeFrame))
        XCTAssertEqual(click.lastFrame, Int64(spikeFrame))

        // A separate half-peak sample 1.2 ms after: still one click, ending at the spike.
        var after = noise(Int(rate), rms: 1e-4)
        after[spikeFrame] = 1
        after[spikeFrame + 58] = 0.6
        let later = ClickDetector.detect(after, rate: rate)
        XCTAssertEqual(later.count, 1)
        XCTAssertEqual(later.first?.firstFrame, Int64(spikeFrame))
        XCTAssertEqual(later.first?.lastFrame, Int64(spikeFrame))
    }

    func testIgnoresAMouthClick() {
        for frequency in [2_000.0, 3_000.0, 4_000.0] {
            var samples = noise(Int(rate), rms: 1e-4)
            for i in 0..<Int(0.005 * rate) {
                let t = Double(i) / rate
                samples[spikeFrame + i] += Float(0.6 * exp(-t / 0.0015) * sin(2 * .pi * frequency * t))
            }
            XCTAssertEqual(ClickDetector.detect(samples, rate: rate), [], "\(frequency) Hz mouth click")
        }
    }

    func testIgnoresAnAbruptVoicedOnset() {
        var samples = noise(Int(rate), rms: 1e-4)
        for i in spikeFrame..<samples.count {
            let phase = 2 * Double.pi * 120 * Double(i - spikeFrame) / rate
            var voice = 0.0
            for k in 1...5 { voice += cos(phase * Double(k)) / Double(k) }
            samples[i] += Float(0.9 / 2.2833 * voice)
        }
        XCTAssertEqual(ClickDetector.detect(samples, rate: rate), [])
    }

    func testIgnoresAPlosiveThump() {
        var samples = noise(Int(rate), rms: 1e-4)
        let duration = 0.040
        for i in 0..<Int(duration * rate) {
            let t = Double(i) / rate
            let hann = 0.5 - 0.5 * cos(2 * .pi * t / duration)
            samples[spikeFrame + i] += Float(0.8 * hann * sin(2 * .pi * 60 * t))
        }
        XCTAssertEqual(ClickDetector.detect(samples, rate: rate), [])
    }

    func testIgnoresLoudContinuousSpeechLikeSignal() {
        let duration = 2.0
        var samples = noise(Int(duration * rate), rms: 0.003)
        for i in samples.indices {
            let t = Double(i) / rate
            let phase = 2 * Double.pi * (120 * t + 0.5 * (180 - 120) / duration * t * t)
            var voice = 0.0
            for k in 1...6 { voice += cos(phase * Double(k)) / Double(k) }
            let envelope = 0.3 + 0.7 * abs(sin(2 * .pi * 3 * t))
            samples[i] += Float(0.7 / 2.45 * envelope * voice)
        }
        XCTAssertEqual(ClickDetector.detect(samples, rate: rate), [])
    }

    func testClicksNearTheEdgesAreFoundAndClampedToTheFile() throws {
        let count = Int(rate)
        let background = noise(count, rms: 1e-4)
        for position in [0, 48, 2_400, count - 3_360, count - 49, count - 1] {
            var samples = background
            samples[position] = 1
            let session = try session(samples, background)
            let plan = session.detectClicks(session.rawPlan(AutoEditSettings()))
            XCTAssertEqual(plan.edits.count, 1)
            let edit = try XCTUnwrap(plan.edits.first)
            XCTAssertEqual(edit.scope, .track(0))
            XCTAssertTrue((edit.startFrame..<edit.endFrame).contains(Int64(position)))
            if position <= 48 { XCTAssertEqual(edit.startFrame, 0) }
            if position >= count - 49 { XCTAssertEqual(edit.endFrame, Int64(count)) }
            if position == 0 || position == count - 1 { XCTAssertEqual(edit.fadeFrames, 0) }
            XCTAssertEqual(session.renderTrack(0, plan: plan)[position], 0)
        }
    }

    func testAClickIsMutedOnItsTrackOnly() throws {
        var a = noise(Int(rate), rms: 1e-4)
        a[spikeFrame] = 1
        let b = a.indices.map { Float(0.2 * sin(2 * .pi * 220 * Double($0) / rate)) }
        let session = try session(a, b)
        let plan = session.detectClicks(session.rawPlan(AutoEditSettings()))
        XCTAssertEqual(plan.edits.count, 1)
        let edit = try XCTUnwrap(plan.edits.first)
        XCTAssertEqual(edit.kind, .pop)
        XCTAssertEqual(edit.scope, .track(0))
        XCTAssertTrue(edit.isEnabled)
        XCTAssertNil(edit.decision)
        XCTAssertTrue(edit.confident)
        XCTAssertNil(edit.score)
        XCTAssertEqual(edit.note, "digital click")
        XCTAssertEqual(edit.proposal?.modelID, ClickDetector.modelID)
        XCTAssertEqual(edit.proposal?.kind, "pop")
        XCTAssertEqual(Double(edit.endFrame - edit.startFrame) / rate, 0.010, accuracy: 0.001)
        XCTAssertEqual(edit.fadeFrames, 120)
        XCTAssertTrue(plan.mutes.contains { $0.track == 0 && $0.kind == "pop" })
        XCTAssertEqual(plan.outputFrames, plan.totalFrames)

        let rendered = session.renderTrack(0, plan: plan)
        let span = Int(edit.startFrame)..<Int(edit.endFrame)
        let silent = Int(edit.startFrame + edit.fadeFrames)..<Int(edit.endFrame - edit.fadeFrames)
        XCTAssertTrue(silent.contains(spikeFrame))
        XCTAssertTrue(rendered[silent].allSatisfy { $0 == 0 })
        XCTAssertEqual(rendered[..<span.lowerBound], a[..<span.lowerBound])
        XCTAssertEqual(rendered[span.upperBound...], a[span.upperBound...])
        XCTAssertEqual(session.renderTrack(1, plan: plan), b)
    }

    func testRunningAgainReplacesOnlyItsOwnUndecidedEdits() throws {
        var a = noise(Int(2 * rate), rms: 1e-4)
        var b = noise(a.count, rms: 1e-4)
        for time in [0.3, 0.6, 0.9, 1.2] { a[Int(time * rate)] = 1 }
        b[Int(0.45 * rate)] = 1
        let session = try session(a, b)
        let first = session.detectClicks(session.rawPlan(AutoEditSettings()))
        let aClicks = first.edits.filter { $0.scope == .track(0) }
        let bClicks = first.edits.filter { $0.scope == .track(1) }
        XCTAssertEqual(first.edits.filter(\.isDetectedClick).count, 5)
        XCTAssertEqual(aClicks.count, 4)
        XCTAssertEqual(bClicks.count, 1)
        guard aClicks.count == 4, bClicks.count == 1 else { return }
        XCTAssertEqual(session.detectClicks(first).edits, first.edits)

        var rejected = aClicks[0]
        rejected.isEnabled = false
        rejected.decision = .rejected
        var adjusted = aClicks[1]
        adjusted.startFrame -= 96
        adjusted.decision = .adjusted
        var retyped = aClicks[2]
        retyped.kind = .noise
        var deleted = aClicks[3]
        deleted.isEnabled = false
        deleted.decision = .rejected
        var auditioned = bClicks[0]
        auditioned.auditioned = true

        let manual = ReviewEdit(kind: .pop, scope: .track(1), startFrame: 72_000, endFrame: 76_800,
                                fadeFrames: 480, isEnabled: true, note: "added by you")
        var stale = aClicks[0]
        stale.id = UUID()
        let shift = Int64(((1.7 - 0.3) * rate).rounded())
        stale.startFrame += shift
        stale.endFrame += shift
        stale.proposal?.startFrame = stale.startFrame
        stale.proposal?.endFrame = stale.endFrame
        stale.proposal?.coreStartFrame = aClicks[0].proposal?.coreStartFrame.map { $0 + shift }
        stale.proposal?.coreEndFrame = aClicks[0].proposal?.coreEndFrame.map { $0 + shift }

        var edited = first
        edited.edits = [rejected, auditioned, adjusted, retyped, manual, stale]
        edited.deletedEdits = [deleted]
        let again = session.detectClicks(edited)
        for edit in [rejected, adjusted, retyped, auditioned, manual] {
            XCTAssertEqual(again.edits.first { $0.id == edit.id }, edit)
        }
        XCTAssertFalse(again.edits.contains { $0.id == stale.id })
        XCTAssertFalse(again.edits.contains {
            $0.id == deleted.id || ($0.scope == deleted.scope
                && $0.proposal?.startFrame == deleted.proposal?.startFrame
                && $0.proposal?.endFrame == deleted.proposal?.endFrame)
        })
        XCTAssertEqual(again.deletedEdits, edited.deletedEdits)
        XCTAssertEqual(again.edits.filter(\.isDetectedClick).count, 4)
        XCTAssertEqual(again.edits.count, 5)

        let cleared = again.clearingClicks()
        XCTAssertFalse(cleared.edits.contains { $0.isDetectedClick && $0.kind == .pop })
        XCTAssertTrue(cleared.edits.contains(manual))
        XCTAssertTrue(cleared.edits.contains(retyped))
        XCTAssertEqual(cleared.deletedEdits, again.deletedEdits)

        let encoded = try JSONEncoder().encode(ReviewLog(plan: first, app: "test", exported: false))
        let log = try JSONDecoder().decode(ReviewLog.self, from: encoded)
        XCTAssertEqual(log.restoredEdits(sampleRate: rate).edits, first.edits.sorted { $0.startFrame < $1.startFrame })
        XCTAssertTrue(log.records.allSatisfy { $0.label == "unreviewed" && $0.kind == "pop" })
        let exported = ReviewLog(plan: first, app: "test", exported: true)
        XCTAssertTrue(exported.records.allSatisfy { $0.label == "implicit_positive" && $0.kind == "pop" })
    }

    func testRerunUsesTheOriginalTrackOfRetypedAndDeletedClicks() throws {
        var samples = [Float](repeating: 0, count: Int(rate))
        samples[spikeFrame] = 1
        let session = try session(samples, samples)
        let first = session.detectClicks(session.rawPlan(AutoEditSettings()))
        for legacy in [false, true] {
            var plan = first
            var edit = try XCTUnwrap(plan.edits.first { $0.scope == .track(0) })
            edit.kind = .restart
            if legacy { edit.proposal?.track = nil }
            plan.edits = [edit]
            plan = plan.settingContentCut(edit.id, cut: true)
            edit = try XCTUnwrap(plan.edits.first)
            XCTAssertEqual(edit.proposal?.track, 0)
            edit.isEnabled = false
            edit.decision = .rejected

            plan.edits = [edit]
            let rerun = session.detectClicks(plan)
            XCTAssertEqual(rerun.edits.count, 2)
            XCTAssertEqual(rerun.edits.first { $0.scope == .both }, edit)
            XCTAssertEqual(rerun.edits.filter { $0.scope == .track(1) }.count, 1)
            XCTAssertFalse(rerun.edits.contains { $0.scope == .track(0) })

            plan.edits = []
            plan.deletedEdits = [edit]
            let afterDeletion = session.detectClicks(plan)
            XCTAssertEqual(afterDeletion.edits.map(\.scope), [.track(1)])
            XCTAssertEqual(afterDeletion.deletedEdits, [edit])
        }
    }

    func testOnlyAMuteAtTheDelayedPositionSilencesADelayedClick() throws {
        var samples = [Float](repeating: 0, count: Int(rate))
        samples[spikeFrame] = 1
        let session = try session([Float](repeating: 0, count: samples.count), samples)
        var plan = session.rawPlan(AutoEditSettings())
        plan.setTrackShift(1, 4800)
        let heard = spikeFrame + 4800
        XCTAssertGreaterThan(abs(session.renderTrack(1, plan: plan)[heard]), 0.5)
        let unshifted = plan.applyingClicks(session.clickProposals())
        XCTAssertGreaterThan(abs(session.renderTrack(1, plan: unshifted)[heard]), 0.5)
        let shifted = plan.applyingClicks(session.clickProposals(on: plan))
        XCTAssertEqual(session.renderTrack(1, plan: shifted)[heard], 0)
    }

    func testProposalsOnThePlanFollowADelayedTrack() throws {
        var samples = [Float](repeating: 0, count: Int(rate))
        samples[spikeFrame] = 1
        let session = try session([Float](repeating: 0, count: samples.count), samples)
        var plan = session.rawPlan(AutoEditSettings())
        plan.setTrackShift(1, 4800)
        let raw = session.clickProposals()
        XCTAssertEqual(raw.count, 1)
        let click = try XCTUnwrap(raw.first)
        XCTAssertEqual(click.scope, .track(1))
        XCTAssertEqual(click.proposal?.coreStartFrame, Int64(spikeFrame))
        let shifted = session.clickProposals(on: plan)
        XCTAssertEqual(shifted.count, 1)
        let delayed = try XCTUnwrap(shifted.first)
        XCTAssertEqual(delayed.startFrame, click.startFrame + 4800)
        XCTAssertEqual(delayed.endFrame, click.endFrame + 4800)
        XCTAssertEqual(delayed.proposal?.startFrame, click.startFrame + 4800)
        XCTAssertEqual(delayed.proposal?.endFrame, click.endFrame + 4800)
        XCTAssertEqual(delayed.proposal?.coreStartFrame, Int64(spikeFrame) + 4800)
        func keys(_ edit: ReviewEdit) throws -> Set<String> {
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(XCTUnwrap(edit.proposal)))
            return Set(try XCTUnwrap(json as? [String: Any]).keys)
        }
        XCTAssertEqual(try keys(delayed), try keys(click), "a delayed click saves no extra field")
        let saved = plan.applyingClicks(shifted + raw)
        let log = ReviewLog(plan: saved, app: "test", exported: false)
        let restored = try JSONDecoder().decode(ReviewLog.self, from: JSONEncoder().encode(log))
        let restoredEdits = restored.restoredEdits(sampleRate: rate).edits
        XCTAssertEqual(restoredEdits, saved.edits)
        let rawEdit = try XCTUnwrap(restoredEdits.first { $0.id == click.id })
        let delayedEdit = try XCTUnwrap(restoredEdits.first { $0.id == delayed.id })
        let fileEnd = Int64(samples.count)
        XCTAssertGreaterThan(rawEdit.startFrame, plan.shiftFrames(1))
        XCTAssertLessThan(delayedEdit.endFrame, fileEnd)
        let rawBounds = plan.clickTrackBounds(for: rawEdit, track: 1)
        XCTAssertEqual(rawBounds.start, 0)
        XCTAssertEqual(rawBounds.end, fileEnd)
        let delayedBounds = plan.clickTrackBounds(for: delayedEdit, track: 1)
        XCTAssertEqual(delayedBounds.start, 4800)
        XCTAssertEqual(delayedBounds.end, fileEnd + 4800)
    }

    func testRefreshingClicksDistinguishesLegacyAndTimelinePositions() throws {
        var samples = [Float](repeating: 0, count: Int(3 * rate))
        samples[Int(2 * rate)] = 1
        samples[Int(2.5 * rate)] = 1
        let session = try session(samples, [Float](repeating: 0, count: samples.count))
        var plan = session.rawPlan(AutoEditSettings())
        plan.setTrackShift(0, Int64(0.5 * rate))
        let older = session.clickProposals()
        let timeline = session.clickProposals(on: plan)
        XCTAssertEqual(older.count, 2)
        XCTAssertEqual(timeline.count, 2)
        var collision = try XCTUnwrap(older.last)
        let shifted = try XCTUnwrap(timeline.first)
        XCTAssertEqual(collision.startFrame, shifted.startFrame)
        XCTAssertEqual(collision.endFrame, shifted.endFrame)
        XCTAssertNotEqual(plan.clickTrackBounds(for: collision, track: 0).start,
                          plan.clickTrackBounds(for: shifted, track: 0).start)

        let scope = PassScope(frames: Int64(rate * 1.8)..<Int64(rate * 3.3), track: 0)
        for decided in [false, true] {
            collision.decision = decided ? .rejected : nil
            collision.isEnabled = !decided
            plan.edits = [older[0], collision]
            let refreshed = plan.applyingClicks(timeline)
            let scoped = plan.merging(refreshed, in: scope)
            for result in [refreshed, scoped] {
                XCTAssertEqual(Set(result.edits.map(\.id)), Set(timeline.map(\.id) + (decided ? [collision.id] : [])))
                XCTAssertEqual(result.edits.first { $0.id == collision.id }, decided ? collision : nil)
                XCTAssertEqual(result.matchingDetections(timeline, in: scope), timeline)
                XCTAssertEqual(session.renderTrack(0, plan: result)[Int(2.5 * rate)], 0)
                XCTAssertEqual(session.renderTrack(0, plan: result)[Int(3 * rate)], 0)
            }
        }
    }

    func testScopedClickIsNotAnsweredByAManualMuteOverItsPadding() throws {
        var samples = [Float](repeating: 0, count: Int(rate * 2))
        let spike = Int64(rate * 1.002)
        samples[Int(spike)] = 1
        let session = try session(samples, [Float](repeating: 0, count: samples.count))
        var plan = session.rawPlan(AutoEditSettings())
        let mute = ReviewEdit(kind: .pop, scope: .track(0), startFrame: Int64(rate * 0.95),
                              endFrame: Int64(rate), fadeFrames: 0, isEnabled: true)
        plan.edits = [mute]
        plan.updateSegments()
        let scope = PassScope(frames: Int64(rate * 0.9)..<Int64(rate * 1.1), track: 0)
        let proposals = session.clickProposals()
        XCTAssertEqual(proposals.count, 1)
        let click = try XCTUnwrap(proposals.first)
        XCTAssertTrue(scope.contains(click))
        XCTAssertLessThan(click.startFrame, mute.endFrame)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(click.proposal?.coreStartFrame), mute.endFrame)

        let merged = plan.merging(plan.applyingClicks(proposals), in: scope)
        XCTAssertEqual(merged.edits, [mute, click])
        XCTAssertEqual(session.renderTrack(0, plan: merged)[Int(spike)], 0)

        var covering = mute
        covering.endFrame = try XCTUnwrap(click.proposal?.coreEndFrame)
        plan.edits = [covering]
        plan.updateSegments()
        XCTAssertEqual(plan.merging(plan.applyingClicks(proposals), in: scope).edits, [covering])
    }
}
