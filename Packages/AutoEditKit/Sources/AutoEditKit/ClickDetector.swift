import Foundation

/// Finds digital clicks: isolated spikes at most 2 ms wide and far louder than the audio
/// around them. The windows after the peak reject ringing and sustained audio.
public enum ClickDetector {
    public static let modelID = "clicks-v1"
    public static let note = "digital click"
    static let timelineFlag = "timeline_positioned"

    /// The peak must reach this (full scale = 1).
    public static let minimumPeak: Float = 0.1
    /// The peak must be this far above the RMS of each window below.
    public static let contrastDB = 30.0
    /// Look back 100 ms, leaving out the 3 ms next to the peak.
    public static let beforeSeconds = 0.100
    public static let beforeGapSeconds = 0.003
    /// Check for ringing close to the peak and for sustained audio farther away.
    public static let nearAfterSeconds: Range<Double> = 0.0015..<0.006
    public static let farAfterSeconds: Range<Double> = 0.005..<0.050
    /// Widest click: the unbroken run of samples at or above half the peak around it.
    public static let maximumWidthSeconds = 0.002
    /// A peak is the largest sample by magnitude within this distance.
    public static let peakRadiusSeconds = 0.003
    /// Padding before and after the part at or above half the peak.
    public static let muteLeadSeconds = 0.004
    public static let muteTailSeconds = 0.006

    public struct Click: Sendable, Equatable {
        public var peakFrame: Int64
        /// First and last sample of the unbroken run at or above half the peak (inclusive).
        public var firstFrame: Int64, lastFrame: Int64
        public var peak: Float
    }

    /// Every click in one track's samples, in order.
    public static func detect(_ samples: [Float], rate: Double) -> [Click] {
        let count = samples.count
        guard count > 0, rate.isFinite, rate > 0 else { return [] }
        func frames(_ seconds: Double) -> Int { Int((seconds * rate).rounded()) }
        let radius = max(1, frames(peakRadiusSeconds))
        let maxWidth = max(1, frames(maximumWidthSeconds))
        let before = frames(beforeSeconds), gap = frames(beforeGapSeconds)
        let near = frames(nearAfterSeconds.lowerBound)..<frames(nearAfterSeconds.upperBound)
        let far = frames(farAfterSeconds.lowerBound)..<frames(farAfterSeconds.upperBound)
        let ratio = Float(pow(10, contrastDB / 20))

        // Empty windows at the edges of the track count as silence.
        func rms(_ start: Int, _ end: Int) -> Float {
            let lo = max(0, start), hi = min(count, end)
            guard hi > lo else { return 0 }
            var energy = 0.0
            for k in lo..<hi { energy += Double(samples[k]) * Double(samples[k]) }
            return Float((energy / Double(hi - lo)).squareRoot())
        }

        var clicks: [Click] = []
        var i = 0
        while i < count {
            guard abs(samples[i]) >= minimumPeak else {
                i += 1
                continue
            }
            // Climb to a sample with nothing larger within `radius` after it.
            var p = i, j = i + 1
            while j < count, j <= p + radius {
                if abs(samples[j]) > abs(samples[p]) { p = j }
                j += 1
            }
            let peak = abs(samples[p])
            let lo = max(0, p - radius)
            // A larger sample just before this one makes it the tail of a bigger event.
            let lastLargerFrame = (lo..<p).last { abs(samples[$0]) > peak }
            let isPeak = lastLargerFrame == nil
            // The click is the unbroken run at or above half the peak that contains it.
            // Each walk stops one sample past the widest click, which is then too wide.
            var first = p, last = p
            if isPeak {
                while first > 0, p - first <= maxWidth, abs(samples[first - 1]) >= peak / 2 { first -= 1 }
                while last < count - 1, last - p <= maxWidth, abs(samples[last + 1]) >= peak / 2 { last += 1 }
            }
            if isPeak, last - first + 1 <= maxWidth {
                // A clipped peak is measured from the middle of its whole flat top.
                var plateauStart = p, plateauEnd = p
                while plateauStart > first, abs(samples[plateauStart - 1]) == peak { plateauStart -= 1 }
                while plateauEnd < last, abs(samples[plateauEnd + 1]) == peak { plateauEnd += 1 }
                let center = plateauStart + (plateauEnd - plateauStart) / 2
                if peak >= ratio * rms(center + near.lowerBound, center + near.upperBound),
                   peak >= ratio * rms(center + far.lowerBound, center + far.upperBound),
                   peak >= ratio * rms(center - before, center - gap) {
                    let click = Click(peakFrame: Int64(center), firstFrame: Int64(first), lastFrame: Int64(last), peak: peak)
                    // A zero crossing can split one transient into two runs. A second run whose peak
                    // is in the fully muted part of the previous click's mute widens that click.
                    let span = clicks.last.map { muteSpan($0, rate: rate, trackFrames: Int64(count)) }
                    if let span, (span.start + span.fade..<span.end - span.fade).contains(click.peakFrame) {
                        let n = clicks.count - 1
                        clicks[n].firstFrame = min(clicks[n].firstFrame, click.firstFrame)
                        clicks[n].lastFrame = max(clicks[n].lastFrame, click.lastFrame)
                    } else {
                        clicks.append(click)
                    }
                    // Another click can fall in the fade of this one's padded mute.
                    i = last + 1
                    continue
                }
            }
            // A smaller sample within `radius` has p in its look-back and can't be a peak.
            // Reconsider p's flat top once the last larger sample leaves the look-back.
            let flatTopLimit = lastLargerFrame.map { min(count, $0 + radius + 1) } ?? count
            var next = p + 1
            while next < flatTopLimit, abs(samples[next]) == peak { next += 1 }
            while next < count, next <= p + radius, abs(samples[next]) < peak { next += 1 }
            i = next
        }
        return clicks
    }

    /// Pad the click and keep the mute inside the track. Shorten the editor's usual fade
    /// at either edge of the track so the entire click is fully silent.
    static func muteSpan(_ click: Click, rate: Double, trackFrames: Int64) -> (start: Int64, end: Int64, fade: Int64) {
        let lead = Int64((muteLeadSeconds * rate).rounded()), tail = Int64((muteTailSeconds * rate).rounded())
        let start = max(0, click.firstFrame - lead), end = min(trackFrames, click.lastFrame + 1 + tail)
        let fade = max(0, min(Int64((0.01 * rate).rounded()), (end - start) / 4,
                              click.firstFrame - start, end - 1 - click.lastFrame))
        return (start, end, fade)
    }
}

extension ReviewEdit {
    /// A click mute on the track it was found on: applied, listed as a Pop, undecided.
    init(click: ClickDetector.Click, track: Int, rate: Double, trackFrames: Int64) {
        let span = ClickDetector.muteSpan(click, rate: rate, trackFrames: trackFrames)
        self.init(kind: .pop, scope: .track(track), startFrame: span.start, endFrame: span.end,
                  fadeFrames: span.fade, isEnabled: true, confident: true, note: ClickDetector.note)
        proposal = Proposal(modelID: ClickDetector.modelID, startFrame: span.start, endFrame: span.end,
                            coreStartFrame: click.firstFrame, coreEndFrame: click.lastFrame + 1, enabled: true,
                            context: "click", role: nil, flags: [], kind: Kind.pop.rawValue, track: track)
    }

    /// An edit made by the click pass, including clicks the user retyped.
    public var isDetectedClick: Bool {
        proposal?.modelID == ClickDetector.modelID && proposal?.kind == Kind.pop.rawValue
    }
}

extension EditPlan {
    /// The bounds of a click's original coordinate space on its track.
    public func clickTrackBounds(for edit: ReviewEdit, track: Int) -> (start: Int64, end: Int64) {
        let length = sources[track].frames
        // An older proposal extending beyond the file end must also be on the timeline.
        let onTimeline = edit.proposal.map { $0.flags.contains(ClickDetector.timelineFlag) || $0.endFrame > length } ?? false
        let start = onTimeline ? shiftFrames(track) : 0
        return (start, min(totalFrames, start + length))
    }

    /// Refresh undecided Pop edits from the click pass. Keep prior edits for clicks that
    /// recur, including the user's decisions, adjustments, retypes and deletions.
    public func applyingClicks(_ fresh: [ReviewEdit]) -> EditPlan {
        struct Key: Hashable {
            let track: Int
            let startFrame: Int64
            let endFrame: Int64
            let trackStart: Int64
        }
        func key(_ edit: ReviewEdit) -> Key? {
            guard let proposal = edit.proposal else { return nil }
            let track: Int
            if let originalTrack = proposal.track {
                track = originalTrack
            } else if case .track(let scopedTrack) = edit.scope {
                track = scopedTrack
            } else {
                // Older proposals with a changed scope can be matched if only one track has this span.
                let tracks = Set(fresh.compactMap { candidate -> Int? in
                    guard let p = candidate.proposal, p.startFrame == proposal.startFrame,
                          p.endFrame == proposal.endFrame else { return nil }
                    return p.track
                })
                guard tracks.count == 1, let matchingTrack = tracks.first else { return nil }
                track = matchingTrack
            }
            guard sources.indices.contains(track) else { return nil }
            // File-relative and timeline proposals at the same frame can refer to different spikes.
            return Key(track: track, startFrame: proposal.startFrame, endFrame: proposal.endFrame,
                       trackStart: clickTrackBounds(for: edit, track: track).start)
        }
        let freshKeys = Set(fresh.compactMap(key))
        var plan = self
        plan.edits.removeAll { edit in
            guard edit.isDetectedClick, edit.kind == .pop, edit.decision == nil else { return false }
            return key(edit).map { !freshKeys.contains($0) } ?? true
        }
        let kept = Set(plan.edits.filter(\.isDetectedClick).compactMap(key))
        let deleted = Set(deletedEdits.filter(\.isDetectedClick).compactMap(key))
        plan.edits += fresh.filter { edit in
            guard let key = key(edit) else { return true }
            return !kept.contains(key) && !deleted.contains(key)
        }
        plan.edits.sort { $0.startFrame < $1.startFrame }
        plan.updateSegments()
        return plan
    }

    /// Remove the click pass's edits still listed as Pops.
    public func clearingClicks() -> EditPlan {
        var plan = self
        plan.edits.removeAll { $0.isDetectedClick && $0.kind == .pop }
        plan.updateSegments()
        return plan
    }
}

extension AutoEditSession {
    /// Find clicks on both tracks and propose an enabled mute for each one.
    public func clickProposals() -> [ReviewEdit] {
        audio.enumerated().flatMap { track, audio in
            let frames = Int64(audio.samples.count)
            return ClickDetector.detect(audio.samples, rate: audio.sampleRate)
                .map { ReviewEdit(click: $0, track: track, rate: audio.sampleRate, trackFrames: frames) }
        }
    }

    /// The click proposals at their timeline positions (a delayed track's clicks move with it).
    public func clickProposals(on plan: EditPlan) -> [ReviewEdit] {
        clickProposals().map { edit -> ReviewEdit in
            guard case .track(let t) = edit.scope else { return edit }
            let shift = plan.shiftFrames(t)
            guard shift != 0 else { return edit }
            var shifted = edit.delayed(by: shift)
            shifted.proposal?.flags.append(ClickDetector.timelineFlag)
            return shifted
        }
    }

    /// Find clicks on both tracks and mute each on its own track.
    public func detectClicks(_ plan: EditPlan) -> EditPlan {
        plan.applyingClicks(clickProposals(on: plan))
    }
}
