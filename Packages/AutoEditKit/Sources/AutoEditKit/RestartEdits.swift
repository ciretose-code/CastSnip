import Foundation

extension AutoEditSession {
    /// 10 ms peak levels of both tracks (for snapping restart edges).
    public func restartPeaks(alignedTo plan: EditPlan? = nil) -> [[Float]] {
        audio.enumerated().map { t, a in
            let peaks = RestartDetector.peaks(a.samples, rate: a.sampleRate)
            guard let plan, plan.shiftFrames(t) != 0 else { return peaks }
            let pad = pyRound(Double(plan.shiftFrames(t)) / a.sampleRate * Double(RestartDetector.fps))
            guard pad > 0 else { return peaks }
            return [Float](repeating: 0, count: pad) + peaks
        }
    }

    /// Suggest false-start and/or repeat edits from a word transcript of the two tracks.
    /// Replaces earlier detector edits of `kinds` (edits of those kinds the user added
    /// stay). Confident repeats start enabled; everything else starts off for review.
    public func detectRestarts(_ plan: EditPlan, transcript: Transcript,
                               kinds: Set<ReviewEdit.Kind> = [.falseStart, .repeatPhrase],
                               detector: RestartDetector = .init(), peaks: [[Float]]? = nil,
                               reporting: ([ReviewEdit]) -> Void = { _ in }) -> EditPlan {
        let proposals = detector.detect(tracks: transcript.aligned(to: plan).tracks,
                                        peaks: peaks ?? restartPeaks(alignedTo: plan))
        return Self.applyRestarts(proposals, to: plan, kinds: kinds, reporting: reporting)
    }

    static func applyRestarts(_ proposals: [RestartDetector.Proposal], to plan: EditPlan,
                              kinds: Set<ReviewEdit.Kind>, reporting: ([ReviewEdit]) -> Void = { _ in }) -> EditPlan {
        var p = plan
        func isDetected(_ e: ReviewEdit) -> Bool { kinds.contains(e.kind) && e.proposal?.modelID == RestartDetector.modelID }
        p.edits.removeAll(where: isDetected)
        p.deletedEdits.removeAll(where: isDetected)
        let fresh = proposals.filter { kinds.contains($0.kind) }.map { ReviewEdit($0, rate: plan.sampleRate) }
        reporting(fresh)
        p.edits += fresh
        p.edits.sort { $0.startFrame < $1.startFrame }
        p.linkFlaggedWords()   // tie suggestions to flagged words they contain
        p.updateSegments()
        return p
    }
}
