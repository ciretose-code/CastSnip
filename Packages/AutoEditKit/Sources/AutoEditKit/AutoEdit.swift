import AVFoundation
import CryptoKit
import Foundation

/// User-facing settings. Defaults follow the show's manual Ferrite procedure: strip silence
/// (2% peak threshold ~ RMS -43 dB, min 0.57 s, 0.11 s fades), filler removal
/// (model auto tier), tighten (both tracks quiet > 0.8 s -> keep 0.4 s).
public struct AutoEditSettings: Codable, Sendable, Equatable {
    public var stripSilence = true
    public var silenceThresholdDB: [Double] = [-43, -42.5]  // per track (A, B); 2% peak matched on 468
    public var minimumSilenceSeconds = 0.57
    public var silenceFadeSeconds = 0.11
    /// Mutes start this long after the level drops below the threshold and end this long
    /// before it rises again, so soft word endings ("-cy" in "privacy") and soft onsets
    /// are not faded. A host's track can sit only ~10 dB above the threshold, so tails dip under it.
    public var silenceHoldSeconds = 0.15
    public var silencePrerollSeconds = 0.03
    public var removeFillers = true
    public var tighten = true
    public var tightenThresholdDB = -45.0
    public var minimumPauseSeconds = 0.8
    public var keptPauseSeconds = 0.40
    public var seamFadeSeconds = 0.11
    /// Level each track toward `levelTargetDB` RMS over its speech (playback and export).
    /// Off by default in the library (parity with the verified renders); apps turn it on.
    public var levelTracks = false
    public var levelTargetDB = -20.0
    public var levelMaxBoostDB = 15.0
    public var levelPeakCeilingDB = -1.0
    public init() {}

    // Tolerant decoding: settings saved by an older app version keep their values
    // and pick up defaults for new fields.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AutoEditSettings()
        func v<T: Decodable>(_ k: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? fallback }
        stripSilence = v(.stripSilence, d.stripSilence); silenceThresholdDB = v(.silenceThresholdDB, d.silenceThresholdDB)
        minimumSilenceSeconds = v(.minimumSilenceSeconds, d.minimumSilenceSeconds); silenceFadeSeconds = v(.silenceFadeSeconds, d.silenceFadeSeconds)
        silenceHoldSeconds = v(.silenceHoldSeconds, d.silenceHoldSeconds); silencePrerollSeconds = v(.silencePrerollSeconds, d.silencePrerollSeconds)
        removeFillers = v(.removeFillers, d.removeFillers); tighten = v(.tighten, d.tighten)
        tightenThresholdDB = v(.tightenThresholdDB, d.tightenThresholdDB); minimumPauseSeconds = v(.minimumPauseSeconds, d.minimumPauseSeconds)
        keptPauseSeconds = v(.keptPauseSeconds, d.keptPauseSeconds); seamFadeSeconds = v(.seamFadeSeconds, d.seamFadeSeconds)
        levelTracks = v(.levelTracks, d.levelTracks); levelTargetDB = v(.levelTargetDB, d.levelTargetDB)
        levelMaxBoostDB = v(.levelMaxBoostDB, d.levelMaxBoostDB); levelPeakCeilingDB = v(.levelPeakCeilingDB, d.levelPeakCeilingDB)
    }
}

/// A per-track gain region: 0 inside, linear fades of `fadeFrames` inside both ends
/// (same law as AutoEditorCore.MuteRegion.gain).
public struct Mute: Codable, Sendable, Hashable {
    public var track: Int
    public var startFrame: Int64
    public var endFrame: Int64
    public var fadeFrames: Int64
    public var kind: String   // "silence", "moved", "content", or a ReviewEdit.Kind raw value
    public init(track: Int, startFrame: Int64, endFrame: Int64, fadeFrames: Int64, kind: String) {
        self.track = track; self.startFrame = startFrame; self.endFrame = endFrame; self.fadeFrames = fadeFrames; self.kind = kind
    }
    @inline(__always) func gain(_ frame: Int64) -> Float {
        guard frame >= startFrame, frame < endFrame else { return 1 }
        let fade = min(fadeFrames, (endFrame - startFrame) / 2)
        guard fade > 0 else { return 0 }
        let fromStart = frame - startFrame, fromEnd = endFrame - 1 - frame
        if fromStart < fade { return Float(fade - fromStart) / Float(fade) }
        if fromEnd < fade { return Float(fade - fromEnd) / Float(fade) }
        return 0
    }
}

/// A shared cut (both tracks), source frames [startFrame, endFrame).
public struct Cut: Codable, Sendable, Equatable {
    public var startFrame: Int64; public var endFrame: Int64
    public init(startFrame: Int64, endFrame: Int64) { self.startFrame = startFrame; self.endFrame = endFrame }
}

/// A pause the user put back. Tighten will not cut a range that overlaps it.
public struct TightenOverride: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var startFrame: Int64
    public var endFrame: Int64
    public init(id: UUID = UUID(), startFrame: Int64, endFrame: Int64) {
        self.id = id
        self.startFrame = startFrame
        self.endFrame = endFrame
    }

    /// Half-open ranges overlap. Touching at one frame does not.
    public func overlaps(_ cut: Cut) -> Bool {
        startFrame < cut.endFrame && cut.startFrame < endFrame
    }
}

/// One piece of the output timeline: a span of the sources, or inserted silence
/// (`gapFrames > 0`, with `sourceStart == sourceEnd` = where it was inserted).
public struct Segment: Codable, Sendable, Equatable {
    public var sourceStart: Int64, sourceEnd: Int64, outputStart: Int64
    public var gapFrames: Int64 = 0
    public var isGap: Bool { gapFrames > 0 }
    public var outputEnd: Int64 { outputStart + (isGap ? gapFrames : sourceEnd - sourceStart) }
}

/// Silence inserted into both tracks before source frame `atFrame` (makes room).
public struct Gap: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var atFrame: Int64
    public var lengthFrames: Int64
    public init(id: UUID = UUID(), atFrame: Int64, lengthFrames: Int64) {
        self.id = id; self.atFrame = atFrame; self.lengthFrames = lengthFrames
    }
}

/// A piece of one track moved in time: the source range `startFrame..<endFrame` is
/// muted where it was and played starting at output position
/// `outputPosition(anchorFrame) + offsetFrames` (the offset lets it land inside an
/// inserted gap, where no source position exists).
public struct Move: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var track: Int
    public var startFrame: Int64, endFrame: Int64
    public var anchorFrame: Int64
    public var offsetFrames: Int64
    public var fadeFrames: Int64
    public var lengthFrames: Int64 { endFrame - startFrame }
    public init(id: UUID = UUID(), track: Int, startFrame: Int64, endFrame: Int64, anchorFrame: Int64,
                offsetFrames: Int64, fadeFrames: Int64) {
        self.id = id; self.track = track; self.startFrame = startFrame; self.endFrame = endFrame
        self.anchorFrame = anchorFrame; self.offsetFrames = offsetFrames; self.fadeFrames = fadeFrames
    }
    /// Fade in/out envelope at clip-relative frame `i`.
    @inline(__always) func envelope(_ i: Int64) -> Float {
        let f = min(fadeFrames, lengthFrames / 2)
        guard f > 0 else { return 1 }
        if i < f { return Float(i) / Float(f) }
        if lengthFrames - 1 - i < f { return Float(lengthFrames - 1 - i) / Float(f) }
        return 1
    }
}

public struct SourceInfo: Codable, Sendable, Equatable {
    public var path: String
    public var sha256: String
    public var sampleRate: Double
    public var frames: Int64
}

/// One reviewable edit: something the user can jump to, audition and change.
/// Track-scoped edits mute one host; `.both` edits remove time from both tracks.
public struct ReviewEdit: Codable, Sendable, Identifiable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case filler, falseStart, repeatPhrase, noise, cough, pop, manual
        /// A word from the private Flagged Words list (review only; never a training label).
        case flaggedWord
        /// Content pass (ContentDetector): a long restart, a spoken edit cue, a content section.
        case restart, editCue, contentTrim
        public var title: String {
            switch self {
            case .filler: "Filler"
            case .falseStart: "False start"
            case .repeatPhrase: "Repeat"
            case .noise: "Noise"
            case .cough: "Cough/sneeze"
            case .pop: "Pop"
            case .manual: "Other"
            case .flaggedWord: "Flagged word"
            case .restart: "Long restart"
            case .editCue: "Edit cue"
            case .contentTrim: "Content trim"
            }
        }
        /// Plural for lists and filters.
        public var plural: String {
            switch self {
            case .cough: "Coughs/sneezes"
            case .noise: "Noise"
            case .flaggedWord: "Flagged words"
            default: title + "s"
            }
        }
    }
    /// `.muteBoth`: silence both tracks but keep the time (Tighten then closes the gap).
    public enum Scope: Codable, Sendable, Equatable, Hashable { case track(Int), both, muteBoth }

    public var id: UUID
    public var kind: Kind
    public var scope: Scope
    public var startFrame: Int64
    public var endFrame: Int64
    public var fadeFrames: Int64
    public var isEnabled: Bool
    /// Detector confidence, tier and notes (nil for manual edits).
    public var score: Float?
    public var confident: Bool
    public var note: String

    /// What the detector proposed (nil for edits the user added). Kept so the
    /// user's decision can become a training label.
    public var proposal: Proposal?
    /// The user's explicit decision, if any (see `Decision`).
    public var decision: Decision?
    /// The user played this edit (edited or original) at least once.
    public var auditioned: Bool = false

    public struct Proposal: Codable, Sendable, Equatable {
        public var modelID: String?
        public var startFrame: Int64, endFrame: Int64
        public var coreStartFrame: Int64?, coreEndFrame: Int64?
        public var enabled: Bool
        public var context: String?, role: String?, flags: [String]
        /// What the detector proposed it as (nil in filler-era files: filler).
        public var kind: String? = nil
        /// The original detector track, even if the edit's scope changes.
        public var track: Int? = nil
    }
    public enum Decision: String, Codable, Sendable {
        case accepted   // turned on, or kept on after an explicit apply
        case rejected   // turned off (skip)
        case adjusted   // edges moved (implies accepted with corrected boundaries)
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, scope, startFrame, endFrame, fadeFrames, isEnabled, score, confident, note, proposal, decision, auditioned
    }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id); kind = try c.decode(Kind.self, forKey: .kind)
        scope = try c.decode(Scope.self, forKey: .scope); startFrame = try c.decode(Int64.self, forKey: .startFrame)
        endFrame = try c.decode(Int64.self, forKey: .endFrame); fadeFrames = try c.decode(Int64.self, forKey: .fadeFrames)
        isEnabled = try c.decode(Bool.self, forKey: .isEnabled); score = try c.decodeIfPresent(Float.self, forKey: .score)
        confident = try c.decodeIfPresent(Bool.self, forKey: .confident) ?? false
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        proposal = try c.decodeIfPresent(Proposal.self, forKey: .proposal)
        decision = try c.decodeIfPresent(Decision.self, forKey: .decision)
        auditioned = try c.decodeIfPresent(Bool.self, forKey: .auditioned) ?? false
    }

    public init(id: UUID = UUID(), kind: Kind, scope: Scope, startFrame: Int64, endFrame: Int64, fadeFrames: Int64,
                isEnabled: Bool, score: Float? = nil, confident: Bool = false, note: String = "") {
        self.id = id; self.kind = kind; self.scope = scope; self.startFrame = startFrame; self.endFrame = endFrame
        self.fadeFrames = fadeFrames; self.isEnabled = isEnabled; self.score = score; self.confident = confident; self.note = note
    }

    public init(_ p: FillerProposal) {
        var notes: [String] = []
        if p.context == "in_speech" { notes.append("runs into speech") }
        if p.flags.contains("listener_role") || p.flags.contains("other_host_speech") { notes.append("other host talking") }
        if notes.isEmpty && p.tier == .review { notes.append("lower confidence") }
        self.init(kind: .filler, scope: .track(p.track), startFrame: p.startFrame, endFrame: p.endFrame,
                  fadeFrames: p.fadeFrames, isEnabled: p.isEnabled, score: p.score, confident: p.tier == .auto,
                  note: notes.joined(separator: ", "))
        let rate = p.sampleRate
        proposal = Proposal(modelID: nil, startFrame: p.startFrame, endFrame: p.endFrame,
                            coreStartFrame: Int64((p.coreStartSec * rate).rounded()), coreEndFrame: Int64((p.coreEndSec * rate).rounded()),
                            enabled: p.isEnabled, context: p.context, role: p.role, flags: p.flags)
    }

    /// The same edit, `frames` later on the shared timeline (a raw-track start delay).
    func delayed(by frames: Int64) -> ReviewEdit {
        guard frames != 0 else { return self }
        var edit = self
        edit.startFrame += frames
        edit.endFrame += frames
        if var proposal = edit.proposal {
            proposal.startFrame += frames
            proposal.endFrame += frames
            if let core = proposal.coreStartFrame { proposal.coreStartFrame = core + frames }
            if let core = proposal.coreEndFrame { proposal.coreEndFrame = core + frames }
            edit.proposal = proposal
        }
        return edit
    }
}

/// The editing document: raw sources plus independent edit layers.
/// - `silenceMutes`: Remove Silence (bulk, per track)
/// - `tightenCuts`: Tighten (bulk, shared)
/// - `edits`: individual reviewable edits (fillers, false starts, repeats, manual)
public struct EditPlan: Codable, Sendable, Equatable {
    public var sources: [SourceInfo]
    public var settings: AutoEditSettings
    public var modelID: String?
    public var silenceMutes: [Mute] = []
    public var tightenCuts: [Cut] = []
    /// Pauses the user restored. A later Tighten drops any cut that overlaps one.
    public var tightenOverrides: [TightenOverride] = []
    public var edits: [ReviewEdit] = []
    /// Inserted silence (both tracks) and moved pieces of one track.
    public var gaps: [Gap] = []
    public var moves: [Move] = []
    /// Detector edits the user deleted (kept as rejections for training labels).
    public var deletedEdits: [ReviewEdit] = []
    /// Chapter starts on the edited timeline (detected or added; see `ChapterMark`).
    public var chapters: [ChapterMark] = []
    public private(set) var segments: [Segment] = []
    public var totalFrames: Int64
    /// Per-track gain in dB from leveling (0 when off). Applied to playback and export.
    public var trackGainDB: [Double] = [0, 0]
    /// The user's whole-track gain in dB, added after leveling (0 = none). Applied to playback and export.
    public var trackOffsetDB: [Double] = [0, 0]
    /// The offsets the editor offers (whole dB).
    public static let trackOffsetRangeDB: ClosedRange<Double> = -24...24
    /// How far each file's sample 0 sits after timeline frame 0. 0 means the file starts
    /// at the shared zero (sample 0 of each file). Positive delays that whole raw track.
    public var trackShiftFrames: [Int64] = [0, 0]
    /// How late a raw track may start, in seconds.
    public static let trackShiftRangeSeconds: ClosedRange<Double> = 0...180

    /// Leveling gain of track `t` (a missing entry is 0 dB).
    public func levelGainDB(_ t: Int) -> Double { trackGainDB.indices.contains(t) ? trackGainDB[t] : 0 }
    /// The user's offset for track `t` (a missing entry is 0 dB).
    public func offsetDB(_ t: Int) -> Double { trackOffsetDB.indices.contains(t) ? trackOffsetDB[t] : 0 }
    /// The sum of the leveling gain and the user's offset for track `t`.
    public func effectiveGainDB(_ t: Int) -> Double { levelGainDB(t) + offsetDB(t) }
    /// Linear gain per track (always two entries), as playback and export apply it.
    public var trackGains: [Float] { (0..<2).map { Float(pow(10, effectiveGainDB($0) / 20)) } }

    /// Set track `t`'s offset, clamped to `trackOffsetRangeDB`. Missing entries become 0.
    public mutating func setOffsetDB(_ t: Int, _ dB: Double) {
        guard (0..<2).contains(t) else { return }
        var offsets = (0..<2).map { offsetDB($0) }
        offsets[t] = min(max(dB, Self.trackOffsetRangeDB.lowerBound), Self.trackOffsetRangeDB.upperBound)
        trackOffsetDB = offsets
    }

    /// Start delay of track `t` in frames (a missing or negative entry is 0).
    public func shiftFrames(_ t: Int) -> Int64 {
        guard trackShiftFrames.indices.contains(t) else { return 0 }
        return max(0, trackShiftFrames[t])
    }

    /// True when either raw track starts after timeline zero.
    public var hasTrackShift: Bool { (0..<2).contains { shiftFrames($0) != 0 } }

    /// The raw tracks can slide until the first edit, silence pass, tighten, chapter, gap, or move.
    public var allowsTrackNudge: Bool {
        silenceMutes.isEmpty && tightenCuts.isEmpty && tightenOverrides.isEmpty
            && edits.isEmpty && deletedEdits.isEmpty && gaps.isEmpty && moves.isEmpty
            && chapters.isEmpty
    }

    /// Delay track `t` so its sample 0 lands at `frames` on the shared timeline.
    /// Grows or shrinks `totalFrames` to cover both files. Does not move existing edits.
    public mutating func setTrackShift(_ t: Int, _ frames: Int64) {
        guard (0..<2).contains(t), sources.count >= 2, sampleRate > 0 else { return }
        let cap = Int64((Self.trackShiftRangeSeconds.upperBound * sampleRate).rounded())
        var shifts = (0..<2).map { shiftFrames($0) }
        let clamped = min(max(0, frames), cap)
        guard clamped != shifts[t] else { return }
        shifts[t] = clamped
        trackShiftFrames = shifts
        totalFrames = zip(sources.prefix(2), shifts).map { $0.0.frames + $0.1 }.max() ?? totalFrames
        updateSegments()
    }

    /// Keep a start delay a pass might have dropped, and the timeline length that goes with it.
    public mutating func adoptShift(from other: EditPlan) {
        let shifts = (0..<2).map { other.shiftFrames($0) }
        guard shifts != (0..<2).map({ shiftFrames($0) }) else { return }
        trackShiftFrames = shifts
        guard sources.count >= 2 else { return }
        let span = zip(sources.prefix(2), shifts).map { $0.0.frames + $0.1 }.max() ?? totalFrames
        guard totalFrames != span else { return }
        totalFrames = span
        updateSegments()
    }

    public init(sources: [SourceInfo], settings: AutoEditSettings, totalFrames: Int64) {
        self.sources = sources; self.settings = settings; self.totalFrames = totalFrames
        updateSegments()
    }

    enum CodingKeys: String, CodingKey {
        case sources, settings, modelID, silenceMutes, tightenCuts, tightenOverrides, edits, gaps, moves, deletedEdits, chapters,
             segments, totalFrames, trackGainDB, trackOffsetDB, trackShiftFrames
    }

    /// Missing offsets default to 0 dB. Decoded offsets are clamped to the track offset range.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sources = try c.decode([SourceInfo].self, forKey: .sources)
        settings = try c.decode(AutoEditSettings.self, forKey: .settings)
        modelID = try c.decodeIfPresent(String.self, forKey: .modelID)
        silenceMutes = try c.decode([Mute].self, forKey: .silenceMutes)
        tightenCuts = try c.decode([Cut].self, forKey: .tightenCuts)
        tightenOverrides = try c.decodeIfPresent([TightenOverride].self, forKey: .tightenOverrides) ?? []
        edits = try c.decode([ReviewEdit].self, forKey: .edits)
        gaps = try c.decode([Gap].self, forKey: .gaps)
        moves = try c.decode([Move].self, forKey: .moves)
        deletedEdits = try c.decode([ReviewEdit].self, forKey: .deletedEdits)
        chapters = try c.decode([ChapterMark].self, forKey: .chapters)
        segments = try c.decode([Segment].self, forKey: .segments)
        totalFrames = try c.decode(Int64.self, forKey: .totalFrames)
        trackGainDB = try c.decode([Double].self, forKey: .trackGainDB)
        let offsets = try c.decodeIfPresent([Double].self, forKey: .trackOffsetDB) ?? []
        for t in offsets.indices.prefix(2) { setOffsetDB(t, offsets[t]) }
        let shifts = try c.decodeIfPresent([Int64].self, forKey: .trackShiftFrames) ?? []
        trackShiftFrames = [0, 0]
        for t in shifts.indices.prefix(2) { trackShiftFrames[t] = max(0, shifts[t]) }
    }

    public var sampleRate: Double { sources[0].sampleRate }
    public var outputFrames: Int64 { segments.last?.outputEnd ?? 0 }

    /// Every active per-track gain region.
    public var mutes: [Mute] {
        silenceMutes + edits.compactMap { e in
            guard e.isEnabled, case .track(let t) = e.scope else { return nil }
            return Mute(track: t, startFrame: e.startFrame, endFrame: e.endFrame, fadeFrames: e.fadeFrames, kind: e.kind.rawValue)
        } + edits.flatMap { e -> [Mute] in
            guard e.isEnabled, e.scope == .muteBoth else { return [] }
            return (0..<2).map { Mute(track: $0, startFrame: e.startFrame, endFrame: e.endFrame, fadeFrames: e.fadeFrames, kind: e.kind.rawValue) }
        } + moves.map { Mute(track: $0.track, startFrame: $0.startFrame, endFrame: $0.endFrame, fadeFrames: $0.fadeFrames, kind: "moved") }
    }

    /// Compare the audio and timeline inputs while ignoring review and chapter metadata.
    public func hasSamePlayback(as other: EditPlan) -> Bool {
        guard sources == other.sources, totalFrames == other.totalFrames, segments == other.segments,
              moves == other.moves, trackGains == other.trackGains,
              shiftFrames(0) == other.shiftFrames(0), shiftFrames(1) == other.shiftFrames(1),
              settings.levelTracks == other.settings.levelTracks,
              settings.seamFadeSeconds == other.settings.seamFadeSeconds else { return false }
        let currentMutes = mutes, otherMutes = other.mutes
        if currentMutes == otherMutes { return true }
        func muteRegions(_ mutes: [Mute]) -> Set<Mute> {
            Set(mutes.map { region in
                var region = region
                // Silence and moved audio are treated specially when a preview promotes mutes to cuts.
                if region.kind != "silence" && region.kind != "moved" { region.kind = "" }
                return region
            })
        }
        return muteRegions(currentMutes) == muteRegions(otherMutes)
    }

    /// Output frame where a move's clip starts.
    public func destination(_ m: Move) -> Int64 { outputFrame(ofSource: m.anchorFrame) + m.offsetFrames }

    /// Output frame of a source frame (inserted gaps at that frame come before it;
    /// a removed position maps to the next kept point).
    public func outputFrame(ofSource f: Int64) -> Int64 {
        for s in segments where !s.isGap && f < s.sourceEnd {
            return s.outputStart + max(0, f - s.sourceStart)
        }
        return outputFrames
    }

    /// Anchor + offset for a clip that should start at output frame `o`.
    public func anchor(forOutput o: Int64) -> (anchor: Int64, offset: Int64) {
        let a = sourceFrame(ofOutput: o)
        return (a, o - outputFrame(ofSource: a))
    }

    /// Fraction of a track edit's span already muted by Remove Silence on that track
    /// (1 = fully inside silence: the edit changes nothing audible). 0 for cuts.
    public func silenceCoverage(_ e: ReviewEdit) -> Double {
        guard case .track(let t) = e.scope, e.endFrame > e.startFrame else { return 0 }
        var covered: Int64 = 0
        for m in silenceMutes where m.track == t && m.endFrame > e.startFrame && m.startFrame < e.endFrame {
            covered += min(e.endFrame, m.endFrame) - max(e.startFrame, m.startFrame)
        }
        return Double(covered) / Double(e.endFrame - e.startFrame)
    }

    /// Whether the other track is already muted across all (100%) of a single-track edit's span,
    /// by Remove Silence, another enabled mute or a mute-both edit. Muting this track too would
    /// leave dead air on both, so the span should be cut instead. False for cuts and for edits
    /// too short to judge.
    ///
    /// Fades are audible, so only a mute's silent interior (inside its fades) counts, and it must
    /// cover the edit's own silent interior (inside the edit's fades). A short mute that sits in the
    /// other track's fade is therefore not cut, which would delete that audible fade. Moved clips
    /// do not count as mutes, and a clip moved onto the other track plays over it.
    public func otherTrackMuted(for e: ReviewEdit) -> Bool {
        otherTrackMuted(for: e, among: mutes, ignoringSameSpanMutes: false)
    }

    /// `ignoringSameSpanMutes`: a mute of an edit on exactly the same span doesn't count (not
    /// Remove Silence). Two mutes added together across both lanes stay a pair of mutes.
    func otherTrackMuted(for e: ReviewEdit, among allMutes: [Mute], ignoringSameSpanMutes: Bool) -> Bool {
        guard case .track(let t) = e.scope, e.endFrame > e.startFrame else { return false }
        let other = 1 - t
        // A clip moved onto the other track plays over it (it is added after the mutes), so that
        // span is audible however it is muted. Map the clip's output frames back to source frames.
        for m in moves where m.track == other && m.lengthFrames > 0 {
            let dest = destination(m)
            let from = sourceFrame(ofOutput: dest), to = sourceFrame(ofOutput: dest + m.lengthFrames - 1) + 1
            if to > e.startFrame && from < e.endFrame { return false }
        }
        let fade = min(e.fadeFrames, (e.endFrame - e.startFrame) / 2)
        var lo = e.startFrame + fade, hi = e.endFrame - fade
        if hi <= lo { lo = e.startFrame; hi = e.endFrame }
        let spans: [(Int64, Int64)] = allMutes
            .filter { m in
                guard m.track == other, m.kind != "moved" else { return false }
                return !(ignoringSameSpanMutes && m.kind != "silence" && m.startFrame == e.startFrame && m.endFrame == e.endFrame)
            }
            .compactMap { m in
                let f = min(m.fadeFrames, (m.endFrame - m.startFrame) / 2)
                let s = max(m.startFrame + f, lo), end = min(m.endFrame - f, hi)
                return end > s ? (s, end) : nil
            }
            .sorted { $0.0 < $1.0 }
        var covered: Int64 = 0
        var reach = lo
        for (s, f) in spans where f > reach {
            covered += f - max(s, reach)
            reach = f
        }
        return covered >= hi - lo
    }

    /// The stretch of `track` around source frame `frame` that nothing mutes or cuts: where that
    /// track's audio actually plays. Bounded by the track's own start and end and by every mute
    /// (Remove Silence, enabled edits, the spot a clip was moved from) and cut. Nil when the frame
    /// is inside one of those, or outside the track.
    public func audibleSection(track: Int, at frame: Int64) -> Range<Int64>? {
        guard sources.indices.contains(track) else { return nil }
        let lo = shiftFrames(track), hi = min(totalFrames, lo + sources[track].frames)
        guard frame >= lo, frame < hi else { return nil }
        var spans: [(Int64, Int64)] = mutes.filter { $0.track == track }.map { ($0.startFrame, $0.endFrame) }
        spans += cuts.map { ($0.startFrame, $0.endFrame) }
        var start = lo, end = hi
        for (s, e) in spans where e > s {
            if frame >= s && frame < e { return nil }
            if e <= frame { start = max(start, e) } else if s > frame { end = min(end, s) }
        }
        return start < end ? start..<end : nil
    }

    /// Cut both tracks wherever an enabled single-track mute sits over a span the other track
    /// already mutes (detected clicks excluded). Run when edits or mutes change, so a filler
    /// that Auto Edit finds on A over B's silence is a cut like one you filter yourself, and
    /// Remove Silence or an adjusted silence promotes mutes it now covers. One way: a cut stays
    /// a cut. Returns whether anything changed.
    /// With `only`, no other edit changes.
    @discardableResult
    public mutating func promotingMutesOverMutedTracks(only ids: Set<UUID>? = nil) -> Bool {
        let all = mutes
        var changed = false
        for i in edits.indices where edits[i].isEnabled && !edits[i].isDetectedClick && (ids?.contains(edits[i].id) ?? true) {
            guard case .track = edits[i].scope,
                  otherTrackMuted(for: edits[i], among: all, ignoringSameSpanMutes: true) else { continue }
            promoteMuteToCut(at: i)
            changed = true
        }
        return changed
    }

    /// The plan with its filler edits replaced by `fresh` (a new detection). A filler already cut
    /// from both tracks stays, and a fresh one over it is dropped, so a rerun can't bring it back.
    /// For a scoped merge, retain overlapping suggestions so the merge can check their cores.
    public func replacingFillers(with fresh: [ReviewEdit], forScopedMerge: Bool = false) -> EditPlan {
        var p = self
        let kept = edits.filter { $0.kind == .filler && $0.scope == .both && $0.isEnabled }
        p.edits = edits.filter { $0.kind != .filler || kept.contains($0) }
            + fresh.filter { f in forScopedMerge || !kept.contains { $0.startFrame < f.endFrame && f.startFrame < $0.endFrame } }
        p.deletedEdits.removeAll { $0.kind == .filler }
        p.edits.sort { $0.startFrame < $1.startFrame }
        return p
    }

    /// Turn an enabled single-track edit into a both-track cut when the other track is already
    /// muted over it. Returns whether it did.
    @discardableResult
    public mutating func cutIfOtherTrackMuted(at index: Int) -> Bool {
        guard edits.indices.contains(index), edits[index].isEnabled,
              wouldPromoteMuteToCut(edits[index]) else { return false }
        promoteMuteToCut(at: index)
        return true
    }

    /// Whether applying this mute would promote it, even if it is currently skipped.
    public func wouldPromoteMuteToCut(_ edit: ReviewEdit) -> Bool {
        // A detected click keeps its single-track mute so it can be restored on its own track.
        !edit.isDetectedClick && otherTrackMuted(for: edit)
    }

    private mutating func promoteMuteToCut(at index: Int) {
        if case .track(let track) = edits[index].scope, edits[index].proposal?.track == nil {
            edits[index].proposal?.track = track
        }
        edits[index].scope = .both
    }

    /// Cuts that do not overlap a pause the user asked to keep.
    /// Touching at one frame is not an overlap: ranges are half-open.
    func applyingTightenOverrides(to cuts: [Cut]) -> [Cut] {
        guard !tightenOverrides.isEmpty else { return cuts }
        return cuts.filter { cut in !tightenOverrides.contains { $0.overlaps(cut) } }
    }

    /// Every active shared cut, sorted and merged.
    public var cuts: [Cut] {
        let all = tightenCuts + edits.compactMap { e -> Cut? in
            guard e.isEnabled, e.scope == .both else { return nil }
            return Cut(startFrame: e.startFrame, endFrame: e.endFrame)
        }
        var merged: [Cut] = []
        for c in all.sorted(by: { $0.startFrame < $1.startFrame }) where c.endFrame > c.startFrame {
            if let last = merged.last, c.startFrame <= last.endFrame {
                merged[merged.count - 1].endFrame = max(last.endFrame, c.endFrame)
            } else { merged.append(c) }
        }
        return merged
    }

    /// A gap inside a cut is played where the cut ends. Keep the gap ID for timeline mapping.
    func orderedGaps(around cuts: [Cut]) -> [Gap] {
        gaps.map { g -> Gap in
            var g = g
            if let c = cuts.first(where: { g.atFrame > $0.startFrame && g.atFrame < $0.endFrame }) { g.atFrame = c.endFrame }
            g.atFrame = min(max(0, g.atFrame), totalFrames)
            return g
        }.sorted { $0.atFrame < $1.atFrame }
    }

    /// Recompute the source-to-output time map after any change to cuts.
    public mutating func updateSegments() {
        var segs: [Segment] = []
        var out: Int64 = 0
        let cutList = cuts
        let gapList = orderedGaps(around: cutList)
        var gi = 0
        func emit(_ a: Int64, _ b: Int64) {   // source span [a, b) with any gaps that fall in it
            var a = a
            while gi < gapList.count && gapList[gi].atFrame < b {
                let g = gapList[gi]
                if g.atFrame > a { segs.append(Segment(sourceStart: a, sourceEnd: g.atFrame, outputStart: out)); out += g.atFrame - a; a = g.atFrame }
                segs.append(Segment(sourceStart: g.atFrame, sourceEnd: g.atFrame, outputStart: out, gapFrames: g.lengthFrames))
                out += g.lengthFrames
                gi += 1
            }
            if b > a { segs.append(Segment(sourceStart: a, sourceEnd: b, outputStart: out)); out += b - a }
        }
        var cursor: Int64 = 0
        for c in cutList {
            if c.startFrame > cursor { emit(cursor, c.startFrame) }
            cursor = max(cursor, c.endFrame)
        }
        emit(cursor, totalFrames)
        while gi < gapList.count {      // gaps at the very end
            segs.append(Segment(sourceStart: totalFrames, sourceEnd: totalFrames, outputStart: out, gapFrames: gapList[gi].lengthFrames))
            out += gapList[gi].lengthFrames; gi += 1
        }
        segments = segs
    }

    /// Edited-timeline time of a source time (a removed position maps to the next kept point).
    public func outputTime(ofSource seconds: Double) -> Double {
        Double(outputFrame(ofSource: Int64((seconds * sampleRate).rounded()))) / sampleRate
    }

    /// Source frame for an output frame.
    /// Source frame for an output frame (inside an inserted gap: where it was inserted).
    public func sourceFrame(ofOutput o: Int64) -> Int64 {
        for s in segments where o < s.outputEnd { return s.isGap ? s.sourceStart : s.sourceStart + max(0, o - s.outputStart) }
        return totalFrames
    }

    /// The inserted gap covering output frame `o`, if any.
    public func gapSegment(atOutput o: Int64) -> Segment? {
        segments.first { $0.isGap && o >= $0.outputStart && o < $0.outputEnd }
    }

    /// Map the player's position onto this timeline, keeping its offset within a shared gap.
    func outputFrame(matching output: Int64, source: Int64, in preview: EditPlan) -> Int64 {
        if segments == preview.segments { return output }
        return outputFrame(inMatchingGapAt: output, in: preview, requiresSameSource: false) ?? outputFrame(ofSource: source)
    }

    /// Keep an output position inside the same gap if its source position is unchanged.
    public func outputFrame(inUnmovedGapAt output: Int64, in previous: EditPlan) -> Int64? {
        outputFrame(inMatchingGapAt: output, in: previous, requiresSameSource: true)
    }

    private func outputFrame(inMatchingGapAt output: Int64, in previous: EditPlan, requiresSameSource: Bool) -> Int64? {
        guard !gaps.isEmpty, let segment = previous.gapSegment(atOutput: output) else { return nil }
        let previousGaps = previous.orderedGaps(around: previous.cuts).lazy.filter { $0.lengthFrames > 0 }
        let targetGaps = orderedGaps(around: cuts).lazy.filter { $0.lengthFrames > 0 }
        guard let (gap, _) = zip(previousGaps, previous.segments.lazy.filter { $0.isGap })
                  .first(where: { $0.1 == segment }),
              let (_, target) = zip(targetGaps, segments.lazy.filter { $0.isGap })
                  .first(where: { $0.0.id == gap.id }) else { return nil }
        if requiresSameSource {
            let previousAnchor = previous.gaps.first { $0.id == gap.id }?.atFrame
            let targetAnchor = gaps.first { $0.id == gap.id }?.atFrame
            guard segment.sourceStart == target.sourceStart, previousAnchor == targetAnchor else { return nil }
        }
        return target.outputStart + min(output - segment.outputStart, target.gapFrames - 1)
    }
}

public enum AutoEditError: Error, CustomStringConvertible {
    case trackCount, rateMismatch, sourceChanged(String), cancelled, noModel
    public var description: String {
        switch self {
        case .trackCount: "Exactly two host tracks are required."
        case .rateMismatch: "Both tracks must have the same sample rate."
        case .sourceChanged(let p): "Source changed since analysis: \(p)"
        case .cancelled: "Cancelled."
        case .noModel: "No filler model is installed."
        }
    }
}

/// Holds both decoded tracks for one editing session. Import is raw; each action
/// (remove silence, detect fillers, tighten) fills one layer of the plan.
public final class AutoEditSession: @unchecked Sendable {
    public let urls: [URL]
    public private(set) var audio: [MonoAudio] = []
    public private(set) var classes: [[UInt8]] = []
    private var sources: [SourceInfo] = []

    public struct Timing: Codable, Sendable { public var decode = 0.0, features = 0.0, detection = 0.0, edits = 0.0 }
    public private(set) var timing = Timing()

    public init(tracks: [URL]) throws {
        guard tracks.count == 2 else { throw AutoEditError.trackCount }
        urls = tracks
    }

    /// Test hook: a session with decoded audio (no hashing).
    static func forTesting(tracks: [URL]) throws -> AutoEditSession {
        let s = try AutoEditSession(tracks: tracks)
        s.audio = try tracks.map { try AudioIO.decodeMono($0) }
        s.sources = s.audio.enumerated().map { SourceInfo(path: tracks[$0.offset].path, sha256: "", sampleRate: $0.element.sampleRate, frames: Int64($0.element.samples.count)) }
        return s
    }

    /// Decode both tracks; returns a raw plan with no edits. Stops with `CancellationError`
    /// when the calling task is cancelled; `progress` gets 0...1.
    public func load(settings: AutoEditSettings = .init(), cancel: () throws -> Void = {},
                     progress: (Double) -> Void = { _ in }) throws -> EditPlan {
        let t0 = Date()
        if audio.isEmpty {
            audio = try urls.enumerated().map { i, url in
                try AudioIO.decodeMono(url, cancel: cancel, progress: { progress((Double(i) + $0) * 0.45) })
            }
            guard audio[0].sampleRate == audio[1].sampleRate else { throw AutoEditError.rateMismatch }
            sources = try zip(urls, audio).map { url, a in
                SourceInfo(path: url.path, sha256: try Self.sha256(url, cancel: cancel), sampleRate: a.sampleRate, frames: Int64(a.samples.count))
            }
        }
        progress(1)
        timing.decode = Date().timeIntervalSince(t0)
        return rawPlan(settings)
    }

    /// A raw plan. Timeline frame 0 is sample 0 of each file; `totalFrames` is the longer file.
    func rawPlan(_ settings: AutoEditSettings) -> EditPlan {
        var p = EditPlan(sources: sources, settings: settings, totalFrames: Int64(audio.map(\.samples.count).max()!))
        p.trackGainDB = settings.levelTracks ? levelGainsDB(settings) : [0, 0]
        return p
    }

    /// Rebuild a saved edit from its review file: same sources required. Silence and
    /// Tighten in older reviews are recomputed with the saved settings.
    public func restore(_ log: ReviewLog, levelTracks: Bool? = nil) throws -> EditPlan {
        guard log.sources.map(\.sha256) == sources.map(\.sha256) else {
            throw AutoEditError.sourceChanged("saved edit is for different tracks")
        }
        var settings = log.settings
        if let levelTracks { settings.levelTracks = levelTracks }
        var p = rawPlan(settings)
        let offsets = log.trackOffsetDB ?? []
        for t in 0..<2 { p.setOffsetDB(t, offsets.indices.contains(t) ? offsets[t] : 0) }
        let shifts = log.trackShiftFrames ?? []
        for t in 0..<2 where shifts.indices.contains(t) { p.setTrackShift(t, shifts[t]) }
        p.modelID = log.modelID
        if log.silenceApplied ?? true { p = removeSilence(p) }
        let restored = log.restoredEdits(sampleRate: p.sampleRate)
        p.edits = restored.edits
        p.deletedEdits = restored.deleted
        p.gaps = log.gaps ?? []
        p.moves = log.moves ?? []
        p.chapters = log.restoredChapters()
        p.tightenCuts = log.tightenCuts ?? []
        p.tightenOverrides = log.tightenOverrides ?? []
        p.updateSegments()
        if log.tightenCuts == nil, log.tightenApplied ?? true { p = tighten(p) }
        return p
    }

    /// Re-level after a settings change (no other layer is touched).
    public func relevel(_ plan: EditPlan) -> EditPlan {
        var p = plan
        p.trackGainDB = plan.settings.levelTracks ? levelGainsDB(plan.settings) : [0, 0]
        return p
    }

    /// Per-track gain toward the target RMS over speech (10 ms windows above the track's
    /// silence threshold), capped by the maximum boost and the peak ceiling.
    func levelGainsDB(_ s: AutoEditSettings) -> [Double] {
        (0..<2).map { t in
            let rms = binRMS(t, mutes: [])
            let threshold = pow(10, s.silenceThresholdDB[t] / 20)
            let active = rms.filter { $0 > threshold }
            guard !active.isEmpty else { return 0 }
            let level = 10 * log10(active.reduce(0) { $0 + $1 * $1 } / Double(active.count))
            let peak = Double(audio[t].samples.reduce(Float(0)) { max($0, abs($1)) })
            let peakRoom = peak > 0 ? s.levelPeakCeilingDB - 20 * log10(peak) : s.levelMaxBoostDB
            return min(s.levelTargetDB - level, s.levelMaxBoostDB, peakRoom)
        }
    }

    public var sampleRate: Double { audio.first?.sampleRate ?? 0 }

    // MARK: Actions

    /// Remove Silence: replaces the silence layer using `plan.settings`.
    public func removeSilence(_ plan: EditPlan) -> EditPlan {
        var p = plan
        p.silenceMutes = stripSilence(plan.settings, shifts: (0..<2).map { plan.shiftFrames($0) })
        p.updateSegments()
        return p
    }

    /// The part of `detectFillers`' progress given to preparing the audio; the model gets the rest.
    /// Measured: on a real episode nearly all the time goes to resampling.
    static let extractionShare = 0.95

    /// Detect fillers with `model`; replaces filler edits (keeps other kinds).
    /// Confident fillers start enabled, the rest start disabled for review.
    /// Stops with `CancellationError` when the calling task is cancelled; `progress` gets 0...1.
    /// `progress` can be called from a worker thread, one call at a time, and never goes down.
    public func detectFillers(_ plan: EditPlan, model: FillerModel, forScopedMerge: Bool = false, cancel: () throws -> Void = {},
                              progress: (Double) -> Void = { _ in }) throws -> EditPlan {
        var t0 = Date()
        let decoded = audio
        try cancel(); try Task.checkCancellation()
        nonisolated(unsafe) let results = UnsafeMutableBufferPointer<Result<FillerFeatures, Error>>.allocate(capacity: 2)   // each worker writes its own slot
        defer { results.deallocate() }
        withUnsafeCurrentTask { current in
            // the workers have no task of their own: they check the caller's (alive until this returns)
            nonisolated(unsafe) let task = current
            // resampling dominates; each track streams into its featurizer (no 16 kHz copy)
            withoutActuallyEscaping(progress) { progress in
                nonisolated(unsafe) let report = progress   // `overall` makes one call at a time
                let overall = CombinedProgress(count: 2, report: { report($0 * Self.extractionShare) })
                DispatchQueue.concurrentPerform(iterations: 2) { t in
                    (results.baseAddress! + t).initialize(to: Result { try FillerFeatures.extract(decoded[t],
                        cancel: { if task?.isCancelled == true { throw CancellationError() } },
                        progress: { overall.update(t, $0) }) })
                }
            }
        }
        // both slots are initialized above; release their features with the buffer
        defer { results.deinitialize() }
        let features = try (0..<2).map { try results[$0].get() }
        progress(Self.extractionShare)
        timing.features = Date().timeIntervalSince(t0); t0 = Date()
        let m = model.manifest
        var events: [FillerEvent] = []
        classes = []
        for track in 0..<2 {
            let p = try model.probabilities(track: track, features: features, cancel: cancel,
                                            progress: { progress(Self.extractionShare + (1 - Self.extractionShare) / 2 * (Double(track) + $0)) })
            classes.append((0..<features[track].frames).map { f in
                var best = 0
                for k in 1..<p.count where p[k][f] > p[best][f] { best = k }
                return UInt8(best)
            })
            let d = m.decoding
            events += FillerDecoder.decode(p[d.fillerClass], high: d.high, low: d.low, size: d.smoothFrames,
                                           mergeGap: d.mergeGapFrames, minFrames: d.minFrames, maxFrames: d.maxFrames)
                .map { FillerEvent(track: track, startSec: $0.0, endSec: $0.1, score: $0.2) }
        }
        timing.detection = Date().timeIntervalSince(t0); t0 = Date()
        let rules = EditRules(edges: m.edges, tAuto: m.tiers.tAuto, speechClass: model.speechClass)
        let fillers = events.map { e in
            let shift = plan.shiftFrames(e.track), otherShift = plan.shiftFrames(1 - e.track)
            let rate = audio[e.track].sampleRate
            guard shift != 0 || otherShift != 0 else {
                return rules.plan(e, samples: audio[e.track].samples, rate: rate,
                                  own: classes[e.track], other: classes[1 - e.track])
            }
            var aligned = e
            aligned.startSec += Double(shift) / rate
            aligned.endSec += Double(shift) / rate
            return rules.plan(aligned,
                              samples: Self.pad(audio[e.track].samples, by: Int(shift)),
                              rate: rate,
                              own: Self.pad(classes[e.track], by: Self.classPad(shift, rate: rate)),
                              other: Self.pad(classes[1 - e.track], by: Self.classPad(otherShift, rate: rate)))
        }
        timing.edits = Date().timeIntervalSince(t0)
        progress(1)
        var p = plan.replacingFillers(with: fillers.map { f in
            var e = ReviewEdit(f); e.proposal?.modelID = m.modelID; return e
        }, forScopedMerge: forScopedMerge)
        p.modelID = m.modelID
        p.updateSegments()
        return p
    }

    /// Tighten: replaces the tighten layer from the plan's current mutes.
    /// A pause the user restored stays restored.
    public func tighten(_ plan: EditPlan) -> EditPlan {
        var p = plan
        p.tightenCuts = p.applyingTightenOverrides(to: tightenCuts(plan))
        p.updateSegments()
        return p
    }

    /// Untangle crosstalk: `track` talks over the other host during source frames
    /// `start..<end`. Find where the other host's phrase ends (first 150 ms of quiet on
    /// their track at or after `start`), insert room there and move the interruption
    /// into it, so the two play one after the other. Returns nil when the other host
    /// isn't talking there, or keeps talking for more than `maxWait` seconds.
    public func untangle(_ plan: EditPlan, track: Int, start: Int64, end: Int64,
                         padSeconds: Double = 0.15, maxWait: Double = 15) -> (plan: EditPlan, insertAt: Int64, gap: Gap, move: Move)? {
        guard end > start, track == 0 || track == 1 else { return nil }
        let other = 1 - track
        let rate = plan.sampleRate
        let w = Int64(window(rate))
        let rms = plan.hasTrackShift
            ? binRMS(other, mutes: plan.mutes, shift: plan.shiftFrames(other), timelineFrames: Int(plan.totalFrames))
            : binRMS(other, mutes: plan.mutes)
        let threshold = pow(10, plan.settings.silenceThresholdDB[other] / 20)
        let quietBins = Int((0.15 * rate).rounded()) / Int(w)
        // `end` is exclusive. Truncating division maps ends in -(w-1)...0 to bin 0
        // even though those selections cover no recorded frame.
        guard end > 0 else { return nil }
        // Limit the search to the RMS bins available for the other track.
        let firstBin = max(0, Int(start / w)), endBin = min(rms.count, Int(end / w) + 1)
        guard firstBin < endBin else { return nil }
        let selection = firstBin..<endBin
        // the other host must be talking during the selection; start looking for their
        // pause after the last moment they talk inside it
        guard let lastLoud = selection.last(where: { rms[$0] > threshold }) else { return nil }
        var b = lastLoud + 1
        let last = min(rms.count, lastLoud + Int(maxWait * rate) / Int(w))
        while b < last {
            if b + quietBins <= rms.count && rms[b..<(b + quietBins)].allSatisfy({ $0 <= threshold }) { break }
            b += 1
        }
        guard b < last else { return nil }
        let insertAt = Int64(b) * w
        let pad = Int64((padSeconds * rate).rounded())
        let gap = Gap(atFrame: insertAt, lengthFrames: (end - start) + 2 * pad)
        let fade = min(Int64((0.01 * rate).rounded()), (end - start) / 4)
        var p = plan
        p.gaps.append(gap)
        p.updateSegments()
        // land the clip inside the inserted room (a source frame maps to after any gap
        // inserted there, so anchor via the room's output position)
        guard let room = p.segments.first(where: { $0.isGap && $0.sourceStart == insertAt && $0.gapFrames == gap.lengthFrames }) else { return nil }
        let (anchor, offset) = p.anchor(forOutput: room.outputStart + pad)
        let move = Move(track: track, startFrame: start, endFrame: end, anchorFrame: anchor, offsetFrames: offset, fadeFrames: fade)
        p.moves.append(move)
        p.updateSegments()
        return (p, insertAt, gap, move)
    }

    /// Convenience: the full Ferrite-style pass (raw -> silence -> fillers -> tighten).
    public func analyze(settings: AutoEditSettings = .init(), model: FillerModel, cancel: () throws -> Void = {},
                        progress: (Double) -> Void = { _ in }) throws -> EditPlan {
        let share = settings.removeFillers ? 0.4 : 0.9
        var plan = try load(settings: settings, cancel: cancel, progress: { progress($0 * share) })
        if settings.stripSilence { plan = removeSilence(plan) }
        if settings.removeFillers { plan = try detectFillers(plan, model: model, cancel: cancel, progress: { progress(0.4 + $0 * 0.5) }) }
        try Task.checkCancellation()
        if settings.tighten { plan = tighten(plan) }
        progress(1)
        return plan
    }

    static func sha256(_ url: URL, cancel: () throws -> Void = {}) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        // one pool per block: otherwise every 1 MiB `Data` stays alive until the caller's pool drains
        while try autoreleasepool(invoking: {
            guard let data = try handle.read(upToCount: 1 << 20), !data.isEmpty else { return false }
            try cancel(); try Task.checkCancellation()
            hash.update(data: data)
            return true
        }) {}
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func window(_ rate: Double) -> Int { max(1, Int((0.01 * rate).rounded())) }

    /// Leading zeros so a delayed track's file samples line up with timeline time.
    private static func pad(_ values: [Float], by count: Int) -> [Float] {
        guard count > 0 else { return values }
        return [Float](repeating: 0, count: count) + values
    }

    private static func pad(_ values: [UInt8], by count: Int) -> [UInt8] {
        guard count > 0 else { return values }
        return [UInt8](repeating: 0, count: count) + values
    }

    /// Class frames (100 fps) of silence in front of a delayed track.
    private static func classPad(_ shift: Int64, rate: Double) -> Int {
        guard shift > 0, rate > 0 else { return 0 }
        return max(0, pyRound(Double(shift) / rate * Double(EditRules.fps)))
    }

    /// Quiet ranges per track (RMS per 10 ms window <= threshold, >= minimum length) -> mutes.
    /// `shifts` places those file-time ranges on the shared timeline.
    func stripSilence(_ s: AutoEditSettings, shifts: [Int64] = [0, 0]) -> [Mute] {
        var mutes: [Mute] = []
        for t in 0..<2 {
            let rate = audio[t].sampleRate
            let rms = binRMS(t, mutes: [])
            let w = Int64(window(rate))
            let threshold = pow(10, s.silenceThresholdDB[t] / 20)
            let minFrames = Int64((s.minimumSilenceSeconds * rate).rounded())
            let fade = Int64((s.silenceFadeSeconds * rate).rounded())
            let hold = Int64((max(0, s.silenceHoldSeconds) * rate).rounded())
            let preroll = Int64((max(0, s.silencePrerollSeconds) * rate).rounded())
            let trackEnd = Int64(audio[t].samples.count)
            var runStart: Int64? = nil
            func flush(_ end: Int64) {
                if let a = runStart, end - a >= minFrames, end > a {
                    // No hold at the very start / preroll at the very end of the file.
                    let ms = a == 0 ? a : a + hold, me = end >= trackEnd ? end : end - preroll
                    if me > ms {
                        let shift = shifts.indices.contains(t) ? max(0, shifts[t]) : 0
                        mutes.append(Mute(track: t, startFrame: ms + shift, endFrame: me + shift, fadeFrames: fade, kind: "silence"))
                    }
                }
                runStart = nil
            }
            for (i, r) in rms.enumerated() {
                let start = Int64(i) * w
                if r <= threshold { if runStart == nil { runStart = start } } else { flush(start) }
            }
            flush(Int64(audio[t].samples.count))
        }
        return mutes
    }

    /// 10 ms RMS of a track after applying `mutes` (only that track's mutes are used).
    /// With `shift` / `timelineFrames`, bin 0 is timeline frame 0 and file sample 0 is at `shift`.
    func binRMS(_ t: Int, mutes: [Mute], bins: Range<Int>? = nil, shift: Int64 = 0, timelineFrames: Int? = nil) -> [Double] {
        let x = audio[t].samples
        let w = window(audio[t].sampleRate)
        let onTimeline = shift != 0 || timelineFrames != nil
        let length = onTimeline ? (timelineFrames ?? x.count) : x.count
        let n = (length + w - 1) / w
        let first = bins?.lowerBound ?? 0, last = min(n, bins?.upperBound ?? n)
        guard first < last else { return [] }
        let lo = Int64(first * w), hi = Int64(last * w)
        let mine = mutes.filter { $0.track == t && $0.endFrame > lo && $0.startFrame < hi }
            .sorted { $0.startFrame < $1.startFrame }
        var out = [Double](repeating: 0, count: last - first)
        var mi = 0
        let delay = Int(shift)
        for b in first..<last {
            let s = b * w
            let e = onTimeline ? min(length, s + w) : min(x.count, s + w)
            guard e > s else { continue }
            while mi < mine.count && mine[mi].endFrame <= Int64(s) { mi += 1 }
            var energy = 0.0  // Double, like the native scan
            if mi < mine.count && mine[mi].startFrame < Int64(e) {
                for i in s..<e {
                    var g: Float = 1
                    var j = mi
                    while j < mine.count && mine[j].startFrame <= Int64(i) { g = min(g, mine[j].gain(Int64(i))); j += 1 }
                    let file = i - delay
                    let sample = (file >= 0 && file < x.count) ? Double(x[file]) : 0
                    let v = sample * Double(g)
                    energy += v * v
                }
            } else {
                for i in s..<e {
                    let file = i - delay
                    guard file >= 0, file < x.count else { continue }
                    let v = Double(x[file])
                    energy += v * v
                }
            }
            out[b - first] = (energy / Double(e - s)).squareRoot()
        }
        return out
    }

    /// Shortens an interior quiet stretch [start, end) longer than `minimumPauseSeconds`,
    /// keeping half of `keptPauseSeconds` on either side. The lead-in and tail stay as recorded.
    /// A stretch no longer than the kept pause is left alone.
    static func pauseCut(_ start: Int64, _ end: Int64, plan: EditPlan) -> Cut? {
        let rate = plan.sampleRate
        let minFrames = Int64((plan.settings.minimumPauseSeconds * rate).rounded()) + 1
        let keep = Int64((plan.settings.keptPauseSeconds * rate).rounded())
        // A stretch no longer than the kept pause has nothing to remove (the cut would be empty or reversed).
        guard end - start >= minFrames, end - start > keep, start > 0, end < plan.totalFrames else { return nil }
        return Cut(startFrame: start + keep / 2, endFrame: end - (keep - keep / 2))
    }

    /// Tighten's RMS on the frame-zero grid. Samples past the end of either track are quiet.
    func tightenRMS(_ plan: EditPlan, mutes: [Mute], bins: Range<Int>) -> [[Double]] {
        let shifted = plan.hasTrackShift
        var r = (0..<2).map { t in
            shifted
                ? binRMS(t, mutes: mutes, bins: bins, shift: plan.shiftFrames(t), timelineFrames: Int(plan.totalFrames))
                : binRMS(t, mutes: mutes, bins: bins)
        }
        let w = Int64(window(plan.sampleRate))
        let firstFrame = Int64(bins.lowerBound) * w
        // moved clips make their destination non-silent (unless they sit in an inserted gap)
        for m in plan.moves {
            let destStart = m.anchorFrame + max(0, m.offsetFrames)
            let lastFrame = firstFrame + Int64(r[m.track].count) * w
            let end = min(m.lengthFrames, lastFrame - destStart)
            var i = max(0, firstFrame - destStart)
            guard i < end, plan.gapSegment(atOutput: plan.destination(m)) == nil else { continue }
            let x = audio[m.track].samples
            while i < end {
                let b = Int((destStart + i) / w)
                let binEnd = (Int64(b) + 1) * w - destStart
                var e = 0.0
                while i < min(end, binEnd) {
                    let f = Int(m.startFrame + i) - Int(plan.shiftFrames(m.track))
                    if f >= 0 && f < x.count { let v = Double(x[f]) * Double(m.envelope(i)); e += v * v }
                    i += 1
                }
                let index = b - bins.lowerBound
                let added = e / Double(w)
                r[m.track][index] = (r[m.track][index] * r[m.track][index] + added).squareRoot()
            }
        }
        for t in 0..<2 {
            r[t].append(contentsOf: repeatElement(0, count: bins.count - r[t].count))
        }
        return r
    }

    /// Shared pause cuts where both tracks (after mutes) stay quiet long enough.
    func tightenCuts(_ plan: EditPlan) -> [Cut] {
        let w = window(plan.sampleRate)
        let frames = plan.hasTrackShift
            ? Int(plan.totalFrames)
            : max(audio[0].samples.count, audio[1].samples.count)
        let n = (frames + w - 1) / w
        let r = tightenRMS(plan, mutes: plan.mutes, bins: 0..<n)
        let threshold = pow(10, plan.settings.tightenThresholdDB / 20)
        var cuts: [Cut] = []
        var runStart: Int64? = nil
        func flush(_ end: Int64) {
            if let a = runStart, let c = Self.pauseCut(a, end, plan: plan) { cuts.append(c) }
            runStart = nil
        }
        for b in 0..<n {
            let v = max(r[0][b], r[1][b])
            let start = Int64(b * w)
            if v <= threshold { if runStart == nil { runStart = start } } else { flush(start) }
        }
        flush(plan.totalFrames)
        return cuts
    }

    // MARK: Display

    /// Min/max envelope of a track: `count` buckets of `bucketFrames` from `startFrame`,
    /// interleaved [min0, max0, min1, max1, ...].
    public func peaks(track: Int, startFrame: Int64, bucketFrames: Int, count: Int, shift: Int64 = 0) -> [Float] {
        let x = audio[track].samples
        var out = [Float](repeating: 0, count: 2 * count)
        let delay = Int(shift)
        for b in 0..<count {
            let s = Int(startFrame) + b * bucketFrames - delay
            guard s < x.count else { continue }
            let from = max(0, s)
            let e = min(x.count, s + bucketFrames)
            guard from < e else { continue }
            var lo: Float = 0, hi: Float = 0
            let stride = max(1, (e - from) / 256)   // cap work per bucket when zoomed far out
            var i = from
            while i < e { let v = x[i]; lo = min(lo, v); hi = max(hi, v); i += stride }
            out[2 * b] = lo; out[2 * b + 1] = hi
        }
        return out
    }

    // MARK: Rendering

    /// One edited track: source x mute gains, spliced by the time map with seam fades.
    public func renderTrack(_ t: Int, plan: EditPlan, range: Range<Int64>? = nil) -> [Float] {
        let r = TrackRenderer(audio[t].samples, track: t, plan: plan)
        let outRange = range ?? 0..<plan.outputFrames
        var y = [Float](repeating: 0, count: Int(outRange.count))
        y.withUnsafeMutableBufferPointer { r.render(outRange, into: $0) }
        return y
    }

    /// Renders any output range of one track. Built once per render and reused for every
    /// chunk; any split of the output into ranges joins into exactly the whole track.
    struct TrackRenderer {
        let x: [Float]
        let total: Int64, seamFrames: Int64, gain: Float
        let mutes: [Mute]
        let segments: [Segment]
        let clips: [(move: Move, dest: Int64)]
        let shift: Int64

        init(_ samples: [Float], track t: Int, plan: EditPlan) {
            x = samples
            total = plan.totalFrames
            seamFrames = Int64((plan.settings.seamFadeSeconds * plan.sampleRate).rounded())
            mutes = plan.mutes.filter { $0.track == t }.sorted { $0.startFrame < $1.startFrame }
            gain = plan.trackGains[t]
            segments = plan.segments
            clips = plan.moves.filter { $0.track == t }.map { ($0, plan.destination($0)) }
            shift = plan.shiftFrames(t)
        }

        /// Writes `outRange` into `y` (`y.count == outRange.count`); every frame is written.
        func render(_ outRange: Range<Int64>, into y: UnsafeMutableBufferPointer<Float>) {
            precondition(y.count == outRange.count)
            y.update(repeating: 0)
            var mi = 0
            for s in segments where !s.isGap && s.outputEnd > outRange.lowerBound && s.outputStart < outRange.upperBound {
                let seam = min(seamFrames, s.sourceEnd - s.sourceStart)
                let from = max(s.outputStart, outRange.lowerBound), to = min(s.outputEnd, outRange.upperBound)
                mi = 0
                for o in from..<to {
                    let f = s.sourceStart + (o - s.outputStart)
                    let file = f - shift
                    var v: Float = (file >= 0 && file < Int64(x.count)) ? x[Int(file)] * gain : 0
                    while mi < mutes.count && mutes[mi].endFrame <= f { mi += 1 }
                    var j = mi
                    var g: Float = 1
                    while j < mutes.count && mutes[j].startFrame <= f { g = min(g, mutes[j].gain(f)); j += 1 }
                    v *= g
                    if seam > 0 {
                        var edge: Float = 1
                        if s.sourceStart > 0 { edge = min(edge, Float(f - s.sourceStart) / Float(seam)) }
                        if s.sourceEnd < total { edge = min(edge, Float(s.sourceEnd - 1 - f) / Float(seam)) }
                        v *= edge
                    }
                    y[Int(o - outRange.lowerBound)] = v
                }
            }
            // moved clips play at their destination (their source spot is muted above)
            for (m, dest) in clips {
                let a = max(dest, outRange.lowerBound), b = min(dest + m.lengthFrames, outRange.upperBound)
                guard b > a else { continue }
                for o in a..<b {
                    let i = o - dest, file = m.startFrame + i - shift
                    guard file >= 0 else { continue }
                    let f = Int(file)
                    guard f < x.count else { break }
                    y[Int(o - outRange.lowerBound)] += x[f] * gain * m.envelope(i)
                }
            }
        }
    }

    public enum Output: Sendable { case twoTracks(directory: URL), mix(url: URL) }

    public struct RenderReport: Codable, Sendable {
        public var files: [String]; public var outputSeconds: Double; public var sourceSeconds: Double
        public var editsApplied: Int; public var cuts: Int
    }

    /// Writes 32-bit float WAVs at the source rate. Refuses if a source changed.
    /// Accepted chapters are written into each file as WAV markers (`cue ` + `labl`).
    /// Streams about one second at a time, so memory does not grow with the episode. Each
    /// file is written under a temporary name and moved into place when complete: a
    /// cancelled or failed render leaves no partial file (and an existing file untouched).
    /// Stops with `CancellationError` when the calling task is cancelled; `progress` gets 0...1.
    public func render(_ plan: EditPlan, to output: Output, cancel: () throws -> Void = {},
                       progress: (Double) -> Void = { _ in }) throws -> RenderReport {
        for (src, url) in zip(plan.sources, urls) where !src.sha256.isEmpty {
            if try Self.sha256(url, cancel: cancel) != src.sha256 { throw AutoEditError.sourceChanged(url.lastPathComponent) }
        }
        progress(0.1)
        let renderers = (0..<2).map { TrackRenderer(audio[$0].samples, track: $0, plan: plan) }
        let total = plan.outputFrames
        let chunk = Int64(max(1, Int(plan.sampleRate.rounded())))   // ~1 s
        var a = [Float](repeating: 0, count: Int(min(chunk, total)))
        var b = a
        /// Renders both tracks for `range` into `a` and `b` (first `range.count` frames).
        func renderBoth(_ range: Range<Int64>) {
            a.withUnsafeMutableBufferPointer { renderers[0].render(range, into: UnsafeMutableBufferPointer(rebasing: $0[0..<Int(range.count)])) }
            b.withUnsafeMutableBufferPointer { renderers[1].render(range, into: UnsafeMutableBufferPointer(rebasing: $0[0..<Int(range.count)])) }
        }
        /// Calls `body` for each ~1 s output range, checking for cancellation first.
        func eachChunk(progress share: (Double) -> Void, _ body: (Range<Int64>) throws -> Void) throws {
            var o: Int64 = 0
            while o < total {
                try cancel(); try Task.checkCancellation()
                share(Double(o) / Double(total))
                let r = o..<min(total, o + chunk)
                try body(r)
                o = r.upperBound
            }
            share(1)
        }
        let cues = plan.chapterCues()
        var files: [URL] = []
        switch output {
        case .twoTracks(let dir):
            files = (0..<2).map { t in
                dir.appendingPathComponent("\(["A", "B"][t])-\(urls[t].deletingPathExtension().lastPathComponent)-edited.wav")
            }
            try Self.writeStreamed(files, rate: plan.sampleRate, cues: cues, commit: { try cancel(); try Task.checkCancellation() }) { write in
                try eachChunk(progress: { progress(0.1 + 0.9 * $0) }) { r in
                    renderBoth(r)
                    try write(0, a, Int(r.count))
                    try write(1, b, Int(r.count))
                }
            }
        case .mix(let url):
            // The same arithmetic as summing whole arrays: `a + b` per sample, then either
            // `* 0.5` (unleveled: the native renderer's 0.5 + 0.5 mix) or, leveled, `* k` only
            // when the sum would clip. The clip guard needs the peak of the whole mix, so a
            // leveled mix renders twice: once for the peak, once to write.
            var k: Float? = nil
            if plan.settings.levelTracks {
                var peak: Float = 0
                try eachChunk(progress: { progress(0.1 + 0.3 * $0) }) { r in
                    renderBoth(r)
                    for i in 0..<Int(r.count) { peak = max(peak, abs(a[i] + b[i])) }
                }
                let ceiling = Float(pow(10, plan.settings.levelPeakCeilingDB / 20))
                if peak > ceiling { k = ceiling / peak }
            }
            let level = plan.settings.levelTracks, start = level ? 0.4 : 0.1
            files = [url]
            try Self.writeStreamed(files, rate: plan.sampleRate, cues: cues, commit: { try cancel(); try Task.checkCancellation() }) { write in
                try eachChunk(progress: { progress(start + (1 - start) * $0) }) { r in
                    renderBoth(r)
                    for i in 0..<Int(r.count) {
                        var v = a[i] + b[i]
                        if !level { v *= 0.5 } else if let k { v *= k }
                        a[i] = v
                    }
                    try write(0, a, Int(r.count))
                }
            }
        }
        progress(1)
        return RenderReport(files: files.map(\.path), outputSeconds: Double(plan.outputFrames) / plan.sampleRate,
                            sourceSeconds: Double(plan.totalFrames) / plan.sampleRate,
                            editsApplied: plan.edits.filter(\.isEnabled).count, cuts: plan.cuts.count)
    }

    /// Opens one mono Float32 WAV per URL under a hidden temporary name in the same folder,
    /// lets `body` append frames (`write(file, samples, count)`), closes them, appends the
    /// cue chunks, calls `commit` (which may throw to cancel), then moves each into place. On any error the temporary files are removed.
    private static func writeStreamed(_ urls: [URL], rate: Double, cues: [ChapterCue], commit: () throws -> Void,
                                      _ body: (_ write: (Int, [Float], Int) throws -> Void) throws -> Void) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let temps = urls.map { url in
            let ext = url.pathExtension   // keep it: AVAudioFile picks the file type from it
            let name = ".\(url.deletingPathExtension().lastPathComponent).partial-\(UUID().uuidString)" + (ext.isEmpty ? "" : ".\(ext)")
            return url.deletingLastPathComponent().appendingPathComponent(name)
        }
        var done = false
        defer { if !done { for t in temps { try? FileManager.default.removeItem(at: t) } } }
        do {   // the files close (and flush their headers) at the end of this scope
            let files = try temps.map { try AVAudioFile(forWriting: $0, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false) }
            var buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
            try body { f, samples, n in
                guard n > 0 else { return }
                if buffer.frameCapacity < AVAudioFrameCount(n) {
                    buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
                }
                buffer.frameLength = AVAudioFrameCount(n)
                samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: n) }
                try files[f].write(from: buffer)
            }
        }
        for t in temps { try WAVCueChunks.append(cues, to: t) }
        try commit()   // last chance to stop: nothing has replaced the destination yet
        for (t, url) in zip(temps, urls) where rename(t.path, url.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        done = true
    }

    public static func writeWAV(_ samples: [Float], rate: Double, to url: URL, cues: [ChapterCue] = [],
                                cancel: () throws -> Void = {}, progress: (Double) -> Void = { _ in }) throws {
        try writeSamples(samples, rate: rate, to: url, cancel: cancel, progress: progress)   // the file is closed when this returns
        try WAVCueChunks.append(cues, to: url)
    }

    private static func writeSamples(_ samples: [Float], rate: Double, to url: URL,
                                     cancel: () throws -> Void, progress: (Double) -> Void) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let block = 1 << 16
        var i = 0
        while i < samples.count {
            try cancel(); try Task.checkCancellation()
            progress(Double(i) / Double(samples.count))
            let n = min(block, samples.count - i)
            let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
            buf.frameLength = AVAudioFrameCount(n)
            samples.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress! + i, count: n) }
            try file.write(from: buf)
            i += n
        }
    }
}
