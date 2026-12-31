import Foundation

/// A content-level suggestion: a long restart, a spoken edit cue, or a content section
/// (meta talk, crosstalk). Always reviewed; nothing is applied automatically.
///
/// Applied by default as a **mute of both tracks** over the span (`ReviewEdit.Scope.muteBoth`),
/// so Tighten closes the gap to the kept pause, the way a hand edit does. A time cut
/// (`.both`) is the per-edit alternative.
public struct ContentProposal: Codable, Sendable, Equatable {
    public var kind: ReviewEdit.Kind         // .restart, .editCue or .contentTrim
    public var track: Int?                   // the speaker (nil: both, e.g. crosstalk)
    public var start: Double, end: Double    // seconds
    public var score: Double
    /// One line without transcript text ("restart · 14 s · B repeats A's opening").
    public var reason: String
    public var flags: [String]
    public init(kind: ReviewEdit.Kind, track: Int?, start: Double, end: Double, score: Double, reason: String, flags: [String] = []) {
        self.kind = kind; self.track = track; self.start = start; self.end = end; self.score = score
        self.reason = reason; self.flags = flags
    }

    /// The proposal kept inside a recording `duration` seconds long, or nil when nothing of it
    /// is left. A section's end is padded past its last word, so a phrase that ends the
    /// recording would otherwise reach beyond the audio.
    public func clamped(to duration: Double) -> ContentProposal? {
        var p = self
        p.start = max(0, start)
        p.end = min(duration, end)
        return p.end > p.start ? p : nil
    }
}

/// What the join check found for one content edit (simulated mute + Tighten).
public struct JoinCheck: Codable, Sendable, Equatable {
    public enum Warning: String, Codable, Sendable, CaseIterable {
        case clipsWord          // voiced energy within ~60 ms of an edge
        case levelJump          // speech level or room tone differs > 6 dB across the join
        case otherHostCut       // the other host's speech crosses an edge
        case breathInPause      // the kept pause lands on a breath
        case gapStays           // Tighten can't close the gap (e.g. a track is loud or the quiet reaches a recording edge)
        public var text: String {
            switch self {
            case .clipsWord: "may clip a word"
            case .levelJump: "level changes across the cut"
            case .otherHostCut: "cuts the other host mid-word"
            case .breathInPause: "breath in the kept pause"
            case .gapStays: "gap stays (not all quiet)"
            }
        }
    }
    public var warnings: [Warning]
    /// Source frames of the shared cut Tighten would make across the edit (nil: none).
    public var tightenStart: Int64?, tightenEnd: Int64?
    public var isClean: Bool { warnings.isEmpty }
}

public enum ContentEdits {
    public static let modelID = "content-v1"
    public static let kinds: Set<ReviewEdit.Kind> = [.restart, .editCue, .contentTrim]
    /// Short edits that nest under a content edit covering them.
    public static let nestable: Set<ReviewEdit.Kind> = [.falseStart, .repeatPhrase, .flaggedWord, .filler]
    static let nestedNote = "inside a suggested content edit"
    static func containsNote(_ n: Int) -> String { "covers \(n) shorter edit\(n == 1 ? "" : "s")" }
}

extension ReviewEdit {
    /// A reviewable content edit (starts off; mute both tracks by default).
    public init(content p: ContentProposal, rate: Double, cut: Bool = false) {
        let start = Int64((p.start * rate).rounded()), end = Int64((p.end * rate).rounded())
        let fade = min(Int64((0.01 * rate).rounded()), (end - start) / 4)
        self.init(kind: p.kind, scope: cut ? .both : .muteBoth, startFrame: start, endFrame: end, fadeFrames: fade,
                  isEnabled: false, score: Float(p.score), confident: false, note: p.reason)
        proposal = Proposal(modelID: ContentEdits.modelID, startFrame: start, endFrame: end, coreStartFrame: nil, coreEndFrame: nil,
                            enabled: false, context: p.reason, role: nil,
                            flags: p.flags + (p.track.map { ["track\($0)"] } ?? []), kind: p.kind.rawValue)
    }

    /// A content-pass edit made by the detector (not one the user added).
    public var isDetectedContent: Bool { ContentEdits.kinds.contains(kind) && proposal?.modelID == ContentEdits.modelID }

    /// Join-check warnings stored in the proposal flags ("join:<warning>").
    public var joinWarnings: [JoinCheck.Warning] {
        (proposal?.flags ?? []).compactMap { $0.hasPrefix("join:") ? JoinCheck.Warning(rawValue: String($0.dropFirst(5))) : nil }
    }

    /// Remove the join-check warnings from the proposal flags and note text.
    public mutating func clearJoinWarnings() {
        proposal?.flags.removeAll { $0.hasPrefix("join:") }
        let texts = JoinCheck.Warning.allCases.map(\.text)
        note = note.components(separatedBy: ", ").filter { !texts.contains($0) }.joined(separator: ", ")
    }

    /// Take over the join-check warnings of `checked`, the same edit after a join check.
    /// Every other proposal flag and part of the note stays as it is.
    mutating func adoptJoinWarnings(from checked: ReviewEdit) {
        let texts = JoinCheck.Warning.allCases.map(\.text)
        func flags(_ e: ReviewEdit) -> [String] { (e.proposal?.flags ?? []).filter { $0.hasPrefix("join:") } }
        // An edit added by hand has no proposal, so its warnings are only in the note.
        func parts(_ e: ReviewEdit) -> [String] { e.note.components(separatedBy: ", ").filter { texts.contains($0) } }
        let newFlags = flags(checked), newParts = parts(checked)
        guard newFlags != flags(self) || newParts != parts(self) else { return }
        clearJoinWarnings()
        proposal?.flags += newFlags
        note = ([note] + newParts).filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

extension EditPlan {
    /// The content edit (restart, cue, section) that covers `e`, if `e` is a short edit nested in one.
    public func contentParent(of e: ReviewEdit) -> ReviewEdit? {
        guard ContentEdits.nestable.contains(e.kind) else { return nil }
        return edits.first { c in
            ContentEdits.kinds.contains(c.kind) && c.id != e.id && c.startFrame <= e.startFrame && e.endFrame <= c.endFrame
        }
    }

    /// Short edits covered by content edit `c` (accepting `c` covers them).
    public func contentChildren(of c: ReviewEdit) -> [ReviewEdit] {
        guard ContentEdits.kinds.contains(c.kind) else { return [] }
        return edits.filter { e in
            e.id != c.id && ContentEdits.nestable.contains(e.kind) && c.startFrame <= e.startFrame && e.endFrame <= c.endFrame
        }
    }

    /// The first applied content edit that spans the full range and all tracks of short edit `e`.
    public func coveringContentEdit(of e: ReviewEdit) -> ReviewEdit? {
        guard ContentEdits.nestable.contains(e.kind) else { return nil }
        return edits.first { c in c.isEnabled && Self.holds(c, e) }
    }

    /// IDs of short edits covered by an applied content edit.
    public var coveredEditIDs: Set<UUID> {
        let applied = edits.filter { $0.isEnabled && ContentEdits.kinds.contains($0.kind) }
        guard !applied.isEmpty else { return [] }
        return Set(edits.lazy.filter { e in
            ContentEdits.nestable.contains(e.kind) && applied.contains { Self.holds($0, e) }
        }.map(\.id))
    }

    /// Content edit `c` spans the full range and all tracks of short edit `e`.
    private static func holds(_ c: ReviewEdit, _ e: ReviewEdit) -> Bool {
        guard ContentEdits.kinds.contains(c.kind), c.id != e.id, c.startFrame <= e.startFrame, e.endFrame <= c.endFrame else {
            return false
        }
        if case .track = c.scope { return c.scope == e.scope }
        return true
    }

    /// Rewrite nesting notes: a short edit inside a content edit says so; the content edit
    /// says how many it covers. Generic text only.
    public mutating func linkContentEdits() {
        let suffix = ContentEdits.nestedNote
        func strip(_ note: String) -> [String] {
            note.components(separatedBy: ", ").filter { !$0.isEmpty && $0 != suffix && !($0.hasPrefix("covers ") && $0.contains("shorter edit")) }
        }
        let snapshot = self
        for i in edits.indices {
            let e = edits[i]
            if ContentEdits.kinds.contains(e.kind) {
                var parts = strip(e.note)
                let n = snapshot.contentChildren(of: e).count
                if n > 0 { parts.append(ContentEdits.containsNote(n)) }
                edits[i].note = parts.joined(separator: ", ")
            } else if ContentEdits.nestable.contains(e.kind) {
                var parts = strip(e.note)
                if snapshot.contentParent(of: e) != nil { parts.append(suffix) }
                let joined = parts.joined(separator: ", ")
                if joined != e.note { edits[i].note = joined }
            }
        }
    }

    /// Replace the detector's content edits of `kinds` with `fresh` ones. An edit whose
    /// range comes back keeps your decision; edits you added or deleted stay as they were.
    /// Matching uses the original proposal kind and bounds, preserving type changes and
    /// suppressing duplicate suggestions.
    /// Meta talk and crosstalk share one kind, so `sections` says which of them this run
    /// looked for ("meta", "crosstalk"); sections of the other sort are left alone, as the
    /// edits of any detector that is switched off are. Nil replaces both.
    public func applyingContent(_ fresh: [ReviewEdit], kinds: Set<ReviewEdit.Kind> = ContentEdits.kinds,
                                sections: Set<String>? = nil) -> EditPlan {
        // The proposal keeps the detector's original kind when the Type picker changes `kind`.
        func proposed(_ e: ReviewEdit) -> ReviewEdit.Kind {
            e.proposal?.kind.flatMap(ReviewEdit.Kind.init(rawValue:)) ?? e.kind
        }
        func key(_ e: ReviewEdit) -> String {
            "\(proposed(e).rawValue)-\(e.proposal?.startFrame ?? -1)-\(e.proposal?.endFrame ?? -1)"
        }
        let found = { (e: ReviewEdit) -> Bool in
            let kind = proposed(e)
            guard e.proposal?.modelID == ContentEdits.modelID, kinds.contains(kind) else { return false }
            guard kind == .contentTrim, let sections else { return true }
            return !sections.isDisjoint(with: e.proposal?.flags ?? [])
        }
        // Only edits with their original type are eligible for removal.
        let mine = { (e: ReviewEdit) -> Bool in found(e) && e.kind == proposed(e) }
        let freshKeys = Set(fresh.map(key))
        let kept = Set(edits.filter { found($0) && freshKeys.contains(key($0)) }.map(key))
        let deleted = Set(deletedEdits.filter(found).map(key))
        var p = self
        p.edits.removeAll { mine($0) && !freshKeys.contains(key($0)) }
        p.deletedEdits.removeAll { mine($0) && !freshKeys.contains(key($0)) }
        p.edits += fresh.filter { !kept.contains(key($0)) && !deleted.contains(key($0)) }
        p.edits.sort { $0.startFrame < $1.startFrame }
        p.linkContentEdits()
        p.updateSegments()
        return p
    }

    /// Remove the detector's content edits of `kinds` (ones you added stay).
    public func clearingContent(_ kinds: Set<ReviewEdit.Kind> = ContentEdits.kinds) -> EditPlan {
        var p = self
        p.edits.removeAll { $0.isDetectedContent && kinds.contains($0.kind) }
        p.linkContentEdits()
        p.updateSegments()
        return p
    }

    /// Switch a content edit between "mute both" (default) and a time cut.
    public func settingContentCut(_ id: UUID, cut: Bool) -> EditPlan {
        var p = self
        guard let i = p.edits.firstIndex(where: { $0.id == id }), ContentEdits.kinds.contains(p.edits[i].kind) else { return self }
        if p.edits[i].isDetectedClick, p.edits[i].proposal?.track == nil, case .track(let track) = p.edits[i].scope {
            p.edits[i].proposal?.track = track
        }
        p.edits[i].scope = cut ? .both : .muteBoth
        p.updateSegments()
        return p
    }
}

extension AutoEditSession {
    /// Simulate the edit (mute both tracks over it, then Tighten locally) and check the join.
    ///
    /// Warnings: voiced energy within `edgeSeconds` of an edge on the kept side (half that
    /// after the end; a word may be clipped); a speech level change over `levelDB` across the
    /// join (3 s either side; room tone too when Remove Silence is off); the other host's
    /// speech crossing an edge; a breath in the kept pause; Tighten not closing the gap.
    public func joinCheck(_ plan: EditPlan, start requestedStart: Int64, end requestedEnd: Int64, speaker: Int?,
                          edgeSeconds: Double = 0.06, levelDB: Double = 6) -> JoinCheck {
        // An edit can't reach outside the recording; a range that does would index past the level buffers below.
        let start = min(max(0, requestedStart), plan.totalFrames)
        let end = min(max(start, requestedEnd), plan.totalFrames)
        let rate = plan.sampleRate
        let w = window(rate)
        let pad = Int64((3.0 * rate).rounded())
        let lo = max(0, start - pad), hi = min(plan.totalFrames, end + pad)
        let fade = min(Int64((0.01 * rate).rounded()), (end - start) / 4)
        let mutes = plan.mutes + (0..<2).map { Mute(track: $0, startFrame: start, endFrame: end, fadeFrames: fade, kind: "content") }
        // the unedited audio (no Remove Silence mutes): speech near the edges, real room tone
        let raw = (0..<2).map { localRMS($0, lo: lo, hi: hi, mutes: [], window: w, shift: plan.shiftFrames($0)) }
        func bin(_ f: Int64) -> Int { Int((f - lo) / Int64(w)) }
        func db(_ x: Double) -> Double { 20 * log10(max(x, 1e-9)) }
        var warnings: [JoinCheck.Warning] = []

        // 1. voiced energy at an edge (before muting): the speaker's (or either) track
        let tracks = speaker.map { [$0] } ?? [0, 1]
        let edge = max(1, Int((edgeSeconds * rate).rounded()) / w)
        for t in tracks {
            let thr = pow(10, plan.settings.silenceThresholdDB[t] / 20)
            let r = raw[t]
            // nothing is loud in a span that lies outside the buffer (an edge at the very start or end)
            func loud(_ a: Int, _ b: Int) -> Bool {
                let from = max(0, a), to = min(r.count, b)
                return from < to && (from..<to).contains { r[$0] > thr }
            }
            let s = bin(start), e = bin(end)
            // on the kept side of each edge: the previous word's tail runs up to the start, or
            // B's onset starts right at the end (the edge fade would clip it)
            // (B's side: half the window; the edge fade is 10 ms and edges keep up to 120 ms of lead)
            if loud(s - edge, s) || loud(e, e + max(1, edge / 2)) { warnings.append(.clipsWord); break }
        }

        // 2. level / room tone across the join (speaker track; raw audio outside the mute)
        for t in tracks {
            let r = raw[t]
            // 3 s either side (the window is the edit ± 3 s); random points in an episode differ
            // by more than 6 dB about 10-12% of the time
            let before = Array(r[max(0, bin(start) - 300)..<max(0, bin(start))])
            let after = Array(r[min(r.count, bin(end))..<min(r.count, bin(end) + 300)])
            guard before.count > 20, after.count > 20 else { continue }
            func pct(_ x: [Double], _ q: Double) -> Double { let s = x.sorted(); return s[min(s.count - 1, Int(Double(s.count) * q))] }
            let thr = pow(10, plan.settings.silenceThresholdDB[t] / 20)
            // room tone: the quiet bins either side; speech level: the median voiced bin either side
            // Room tone only matters when Remove Silence is off (otherwise the kept pause is muted):
            // the quiet bins in the 0.5 s next to each edge (digital silence is not room tone).
            let roomTone = plan.silenceMutes.isEmpty
            let qb = before.suffix(50).filter { $0 <= thr && $0 > 1e-5 }, qa = after.prefix(50).filter { $0 <= thr && $0 > 1e-5 }
            let vb = before.filter { $0 > thr }, va = after.filter { $0 > thr }
            let floorJump = roomTone && qb.count >= 10 && qa.count >= 10 ? abs(db(pct(qb, 0.5)) - db(pct(qa, 0.5))) : 0
            let speechJump = vb.count >= 20 && va.count >= 20 ? abs(db(pct(vb, 0.5)) - db(pct(va, 0.5))) : 0
            if floorJump > levelDB || speechJump > levelDB { warnings.append(.levelJump); break }
        }

        // 3. the other host's speech crossing an edge
        let others = speaker.map { [1 - $0] } ?? []
        for o in others {
            let thr = pow(10, plan.settings.silenceThresholdDB[o] / 20)
            let r = raw[o]
            func loudAt(_ b: Int) -> Bool { b >= 0 && b < r.count && r[b] > thr }
            for f in [start, end] {
                let b = bin(f)
                if (1...5).contains(where: { loudAt(b - $0) }) && (0..<5).contains(where: { loudAt(b + $0) }) {
                    warnings.append(.otherHostCut); break
                }
            }
        }

        // 4/5. local Tighten over the muted span
        let threshold = pow(10, plan.settings.tightenThresholdDB / 20)
        let width = Int64(w)
        func sourceBin(_ frame: Int64) -> Int { Int(frame / width) }
        let firstBin = sourceBin(lo), pastLastBin = sourceBin(hi + width - 1)
        let recordingBins = sourceBin(plan.totalFrames + width - 1)
        let n = pastLastBin - firstBin
        func sourceRMS(_ bins: Range<Int>) -> [[Double]] { tightenRMS(plan, mutes: mutes, bins: bins) }
        func isQuiet(_ rms: [[Double]], at i: Int) -> Bool { max(rms[0][i], rms[1][i]) <= threshold }
        let rms = sourceRMS(firstBin..<pastLastBin)

        // Continue an open run in 100-bin chunks, stopping at the nearest loud bin.
        func quietRunBoundary(from bin: Int, towardStart: Bool) -> Int64 {
            var cursor = bin
            while towardStart ? cursor > 0 : cursor < recordingBins {
                let range = towardStart ? max(0, cursor - 100)..<cursor : cursor..<min(recordingBins, cursor + 100)
                let levels = sourceRMS(range)
                func loud(_ i: Int) -> Bool { !isQuiet(levels, at: i) }
                let indices = levels[0].indices
                let nearest = towardStart ? indices.last(where: loud) : indices.first(where: loud)
                if let nearest {
                    let boundary = range.lowerBound + nearest + (towardStart ? 1 : 0)
                    return Int64(boundary) * width
                }
                cursor = towardStart ? range.lowerBound : range.upperBound
            }
            return towardStart ? 0 : plan.totalFrames
        }

        var run: Int? = nil
        var cut: Cut? = nil
        for b in 0...n {
            let quiet = b < n && isQuiet(rms, at: b)
            if quiet { if run == nil { run = b } } else if let a = run {
                let fa = Int64(firstBin + a) * width
                let fb = min(plan.totalFrames, Int64(firstBin + b) * width)
                if fa <= start + width && fb >= end - width {
                    let first = a == 0 ? quietRunBoundary(from: firstBin, towardStart: true) : fa
                    let last = b == n ? quietRunBoundary(from: pastLastBin, towardStart: false) : fb
                    if let c = Self.pauseCut(first, last, plan: plan) { cut = c }
                }
                run = nil
            }
        }
        if let c = cut {
            // kept pause: the unmuted audio either side of the tighten cut, inside the quiet run
            // breath: 100 ms or more within 6 dB under the tighten threshold, away from the
            // 60 ms next to the speech on either side (word tails and onsets)
            let keep = Int64((plan.settings.keptPauseSeconds * rate).rounded())
            let near = Int(0.06 * rate) / w
            let level = pow(10, (plan.settings.tightenThresholdDB - 6) / 20)
            func sustained(_ x: [Double]) -> Bool {
                var run = 0
                for v in x { run = v > level ? run + 1 : 0; if run >= 10 { return true } }
                return false
            }
            let a0 = sourceBin(c.startFrame - keep / 2) + near, a1 = sourceBin(c.startFrame)
            let b0 = sourceBin(c.endFrame), b1 = sourceBin(c.endFrame + (keep - keep / 2)) - near
            for (from, to) in [(a0, a1), (b0, b1)] where from < to {
                if sourceRMS(from..<to).contains(where: sustained) { warnings.append(.breathInPause); break }
            }
        } else {
            warnings.append(.gapStays)
        }
        return JoinCheck(warnings: warnings, tightenStart: cut?.startFrame, tightenEnd: cut?.endFrame)
    }

    /// 10 ms RMS of `track` over source frames [lo, hi) after `mutes`.
    func localRMS(_ track: Int, lo: Int64, hi: Int64, mutes: [Mute], window w: Int, shift: Int64 = 0) -> [Double] {
        let x = audio[track].samples
        let mine = mutes.filter { $0.track == track && $0.endFrame > lo && $0.startFrame < hi }
        let count = max(0, Int((hi - lo + Int64(w) - 1) / Int64(w)))
        var out = [Double](repeating: 0, count: count)
        let delay = Int(shift)
        for b in 0..<count {
            let s = Int(lo) + b * w
            let e = delay == 0 ? min(x.count, s + w, Int(hi)) : min(s + w, Int(hi))
            guard e > s else { continue }
            var energy = 0.0
            let active = mine.filter { $0.startFrame < Int64(e) && $0.endFrame > Int64(s) }
            for i in s..<e {
                var g: Float = 1
                for m in active { g = min(g, m.gain(Int64(i))) }
                let file = i - delay
                let sample = (file >= 0 && file < x.count) ? Double(x[file]) : 0
                let v = sample * Double(g)
                energy += v * v
            }
            out[b] = (energy / Double(e - s)).squareRoot()
        }
        return out
    }

    /// Add join-check warnings to content edits (as proposal flags and in the note), so
    /// the review list can sort warnings to the top. Generic text only.
    public func checkingJoins(_ plan: EditPlan) -> EditPlan {
        var p = plan
        for i in p.edits.indices where ContentEdits.kinds.contains(p.edits[i].kind) && p.edits[i].scope == .muteBoth {
            let e = p.edits[i]
            let speaker = e.proposal?.flags.contains("track0") == true ? 0 : (e.proposal?.flags.contains("track1") == true ? 1 : nil)
            var base = plan   // the audio around the edit without it (it may already be applied)
            base.edits.removeAll { $0.id == e.id }
            let check = joinCheck(base, start: e.startFrame, end: e.endFrame, speaker: speaker)
            var flags = (e.proposal?.flags ?? []).filter { !$0.hasPrefix("join:") }
            flags += check.warnings.map { "join:" + $0.rawValue }
            p.edits[i].proposal?.flags = flags
            let texts = JoinCheck.Warning.allCases.map(\.text)
            var parts = e.note.components(separatedBy: ", ").filter { !$0.isEmpty && !texts.contains($0) }
            parts += check.warnings.map(\.text)
            p.edits[i].note = parts.joined(separator: ", ")
        }
        return p
    }
}
