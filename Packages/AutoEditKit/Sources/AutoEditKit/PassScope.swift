import Foundation

/// The part of the episode a detection pass may change: a range of source frames and, for
/// suggestions heard on one track, that track.
public struct PassScope: Sendable, Equatable {
    public var frames: Range<Int64>
    /// The selected track. Nil covers both.
    public var track: Int?
    public init(frames: Range<Int64>, track: Int? = nil) { self.frames = frames; self.track = track }

    /// Suggestions that belong to one track. The others concern both tracks.
    static let perTrack: Set<ReviewEdit.Kind> = [.filler, .flaggedWord, .pop]

    /// The edit lies wholly inside. One that crosses an edge of the range does not.
    public func contains(_ e: ReviewEdit) -> Bool {
        guard !frames.isEmpty, e.startFrame >= frames.lowerBound, e.endFrame <= frames.upperBound else { return false }
        guard let track, Self.perTrack.contains(e.detectedKind) else { return true }
        return e.detectedTrack == track
    }
}

extension ReviewEdit {
    /// What the detector suggested (a proposal without a kind is a filler), or the type of an added edit.
    var detectedKind: Kind {
        guard let proposal else { return kind }
        return proposal.kind.flatMap(Kind.init(rawValue:)) ?? .filler
    }

    /// The track the detector heard, else the edit's own. Nil for a cut that records neither.
    var detectedTrack: Int? {
        if let track = proposal?.track { return track }
        if let flag = proposal?.flags.first(where: { $0.hasPrefix("track") }) { return Int(flag.dropFirst(5)) }
        if case .track(let t) = scope { return t }
        return nil
    }

    /// Added by hand, judged, retyped, or with moved edges.
    var isUserEdited: Bool {
        guard let proposal else { return true }
        return decision != nil || kind != detectedKind
            || startFrame != proposal.startFrame || endFrame != proposal.endFrame
    }

    /// `fresh` suggests what this edit already covers: the same proposed span or, for an edit
    /// added by hand, one of its type whose core it covers (any overlap if there is no core).
    func answers(_ fresh: ReviewEdit, in plan: EditPlan) -> Bool {
        guard detectedKind == fresh.detectedKind else { return false }
        if let a = detectedTrack, let b = fresh.detectedTrack, a != b { return false }
        guard let proposal else {
            if let coreStart = fresh.proposal?.coreStartFrame,
               let coreEnd = fresh.proposal?.coreEndFrame {
                return startFrame <= coreStart && coreEnd <= endFrame
            }
            return startFrame < fresh.endFrame && fresh.startFrame < endFrame
        }
        if isDetectedClick, fresh.isDetectedClick, let track = fresh.detectedTrack ?? detectedTrack,
           plan.sources.indices.contains(track),
           plan.clickTrackBounds(for: self, track: track).start != plan.clickTrackBounds(for: fresh, track: track).start {
            return false
        }
        return proposal.startFrame == fresh.startFrame && proposal.endFrame == fresh.endFrame
    }
}

extension EditPlan {
    /// The edits inside `scope`, or every edit without one.
    public func edits(in scope: PassScope?) -> [ReviewEdit] {
        guard let scope else { return edits }
        return edits.filter { scope.contains($0) }
    }

    /// Current detections in the range with a listed match, even if its edges were moved.
    public func matchingDetections(_ fresh: [ReviewEdit], in scope: PassScope) -> [ReviewEdit] {
        let listed = edits.filter { $0.proposal != nil }
        return fresh.filter { scope.contains($0) }.compactMap { suggestion in
            listed.first { $0.proposal?.modelID == suggestion.proposal?.modelID && $0.answers(suggestion, in: self) }
        }
    }

    /// This plan with the suggestions of a whole-episode `result` taken over inside `scope` only.
    /// Suggestions there that `result` no longer has are removed, and its new ones are inserted
    /// by start time. Edits inside that stay take over only the join warnings of `result`.
    /// Every edit outside, and every other layer, stays as it is.
    public func merging(_ result: EditPlan, in scope: PassScope) -> EditPlan {
        let found = Set(result.edits.map(\.id))
        let listed = Set(edits.map(\.id))
        var p = self
        p.edits.removeAll { scope.contains($0) && !$0.isUserEdited && !found.contains($0.id) }
        let answered = p.edits + deletedEdits
        let fresh = result.edits.filter { e in
            !listed.contains(e.id) && scope.contains(e) && !answered.contains(where: { $0.answers(e, in: self) })
        }
        for e in fresh {
            p.edits.insert(e, at: p.edits.firstIndex(where: { $0.startFrame > e.startFrame }) ?? p.edits.endIndex)
        }
        let checked = Dictionary(result.edits.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for i in p.edits.indices where listed.contains(p.edits[i].id) && scope.contains(p.edits[i]) {
            if let edit = checked[p.edits[i].id] { p.edits[i].adoptJoinWarnings(from: edit) }
        }
        let added = Set(fresh.map(\.id))
        p.promotingMutesOverMutedTracks(only: added)
        // The notes in `result` can name a suggestion that was left out.
        var linked = p
        linked.linkFlaggedWords()
        linked.linkContentEdits()
        for i in p.edits.indices where added.contains(p.edits[i].id) { p.edits[i].note = linked.edits[i].note }
        p.updateSegments()
        return p
    }
}
