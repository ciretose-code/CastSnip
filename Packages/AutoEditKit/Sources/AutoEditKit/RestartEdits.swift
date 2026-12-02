import Foundation

extension AutoEditSession {
    /// 10 ms peak levels of both tracks (for snapping restart edges).
    public func restartPeaks() -> [[Float]] {
        audio.map { RestartDetector.peaks($0.samples, rate: $0.sampleRate) }
    }

    /// Suggest false-start and/or repeat edits from a word transcript of the two tracks.
    /// Replaces earlier detector edits of `kinds` (edits of those kinds the user added
    /// stay). Confident repeats start enabled; everything else starts off for review.
    public func detectRestarts(_ plan: EditPlan, transcript: Transcript,
                               kinds: Set<ReviewEdit.Kind> = [.falseStart, .repeatPhrase],
                               detector: RestartDetector = .init(), peaks: [[Float]]? = nil) -> EditPlan {
        let proposals = detector.detect(tracks: transcript.tracks, peaks: peaks ?? restartPeaks())
        return Self.applyRestarts(proposals, to: plan, kinds: kinds)
    }

    static func applyRestarts(_ proposals: [RestartDetector.Proposal], to plan: EditPlan,
                              kinds: Set<ReviewEdit.Kind>) -> EditPlan {
        var p = plan
        func isDetected(_ e: ReviewEdit) -> Bool { kinds.contains(e.kind) && e.proposal?.modelID == RestartDetector.modelID }
        p.edits.removeAll(where: isDetected)
        p.deletedEdits.removeAll(where: isDetected)
        p.edits += proposals.filter { kinds.contains($0.kind) }.map { ReviewEdit($0, rate: plan.sampleRate) }
        p.edits.sort { $0.startFrame < $1.startFrame }
        p.linkFlaggedWords()   // tie suggestions to flagged words they contain
        p.updateSegments()
        return p
    }
}
