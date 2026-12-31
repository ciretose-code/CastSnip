import Foundation

/// What the Content pass looks for.
public struct ContentPassOptions: Sendable, Equatable {
    public var longRestarts = true
    public var editCues = true
    /// Meta talk sections.
    public var sections = true
    /// Crosstalk sections (off by default: crosstalk is usually untangled by hand rather than cut;
    /// historical cuts match it no better than chance).
    public var crosstalk = false
    /// Spoken edit-cue phrases (the user's list; empty by default).
    public var cuePhrases: [String] = []
    /// Most restart + section suggestions per episode (review stays fast).
    public var maxPerEpisode = 10
    public init() {}
}

extension AutoEditSession {
    /// Content pass: long restarts, edit cues and content sections as review edits (all
    /// start off), each with a join check. Replaces earlier detector content edits; an edit
    /// whose range comes back keeps your decision.
    public func detectContent(_ plan: EditPlan, transcript: Transcript, options: ContentPassOptions = .init(),
                              peaks: [[Float]]? = nil, reporting: ([ReviewEdit]) -> Void = { _ in }) -> EditPlan {
        let proposals = ContentPass.proposals(transcript: transcript.aligned(to: plan),
                                             peaks: peaks ?? restartPeaks(alignedTo: plan), options: options)
        let duration = Double(plan.totalFrames) / plan.sampleRate
        let fresh = proposals.compactMap { $0.clamped(to: duration) }.map { ReviewEdit(content: $0, rate: plan.sampleRate) }
        reporting(fresh)
        var kinds: Set<ReviewEdit.Kind> = []
        if options.longRestarts { kinds.insert(.restart) }
        if options.editCues { kinds.insert(.editCue) }
        if options.sections || options.crosstalk { kinds.insert(.contentTrim) }
        // meta talk and crosstalk are both content trims: replace only the sort this run looked for
        var sections: Set<String> = []
        if options.sections { sections.insert("meta") }
        if options.crosstalk { sections.insert("crosstalk") }
        let applied = plan.applyingContent(fresh, kinds: kinds, sections: sections)
        return checkingJoins(applied)
    }
}

public enum ContentPass {
    /// Proposals in time order. Restarts + sections are capped at `maxPerEpisode`.
    /// Restarts are ranked by the model and leave up to 2 places for sections (fewer when
    /// fewer sections are found); sections then take every place the restarts did not use,
    /// shortest first, so with long restarts off they can fill all of them. Sections that
    /// overlap a restart are dropped. Edit cues are extra (only when the list has phrases).
    public static func proposals(transcript: Transcript, peaks: [[Float]], options o: ContentPassOptions) -> [ContentProposal] {
        let tracks = transcript.tracks
        var detector = ContentDetector()
        var sections: [ContentSections.Section] = []
        if o.sections { sections += ContentSections.meta(tracks: tracks) }
        if o.crosstalk { sections += ContentSections.crosstalk(tracks: tracks, peaks: peaks) }
        // restarts are listed when on, and then also place an edit cue's start
        let restarts = o.longRestarts ? { () -> [ContentDetector.Proposal] in
            detector.params.maxPerEpisode = max(0, o.maxPerEpisode - min(2, sections.count))
            return detector.detect(tracks: tracks, peaks: peaks)
        }() : []
        var out: [ContentProposal] = []
        if o.longRestarts {
            out += restarts.map { ContentProposal(kind: .restart, track: $0.track, start: $0.start, end: $0.end, score: $0.score, reason: $0.reason) }
        }
        let room = max(0, o.maxPerEpisode - out.count)
        let kept = sections.filter { s in !out.contains { min(s.end, $0.end) > max(s.start, $0.start) } }
            .sorted { ($0.end - $0.start, $0.start) < ($1.end - $1.start, $1.start) }
            .prefix(room)
        out += kept.map { ContentProposal(kind: .contentTrim, track: $0.track, start: $0.start, end: $0.end, score: $0.score,
                                          reason: $0.reason, flags: [$0.what]) }
        if o.editCues, !o.cuePhrases.isEmpty {
            let patterns = EditCueList(phrases: o.cuePhrases).patterns
            let starts = restarts.map { (track: $0.track, start: $0.start, end: $0.end) }
            for m in EditCueDetector.detect(tracks: tracks, patterns: patterns, restartStarts: starts) {
                out.append(ContentProposal(kind: .editCue, track: m.track, start: m.start, end: m.end, score: 1,
                                           reason: "edit cue · \(Int((m.end - m.start).rounded())) s" + (m.checkStart ? " · check start" : ""),
                                           flags: m.checkStart ? ["check_start"] : []))
            }
        }
        return out.sorted { ($0.start, $0.track ?? -1) < ($1.start, $1.track ?? -1) }
    }
}
