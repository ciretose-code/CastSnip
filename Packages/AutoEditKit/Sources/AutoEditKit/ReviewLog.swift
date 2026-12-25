import Foundation

/// The user's review of detector edits, as training labels.
///
/// One record per detector edit (kept, skipped, resized or deleted) and per edit
/// the user added. Written by the editor next to exports and in Application
/// Support; `filler_model/app_reviews.py` imports it into the training labels.
///
/// Label meaning (`label`):
/// - `positive`: the user explicitly applied or resized it (resized edges are the
///   corrected boundaries)
/// - `negative`: the user skipped or deleted it
/// - `implicit_positive`: a confident, uncovered edit left on and exported without an explicit verdict
///   (a weak label the importer keeps separate)
/// - `unreviewed`: left off and never touched, never exported, or untouched inside an
///   applied content edit (no label)
/// - `user_mute` / `user_cut`: the user added it; `kind` says what it is
///   (a user-added `filler` mute is a filler the model missed)
/// - `retagged`: a detector edit the user retagged to another kind (`kind`): not what
///   the detector proposed (`proposal.kind`, nil = filler)
///
/// `kind` is a `ReviewEdit.Kind` raw value such as `filler`, `noise`, `cough`, `pop`, or
/// `manual`. `restoredEdits` reads unknown kinds as Other. Saving the restored edits
/// writes those kinds as `manual`.
public struct ReviewLog: Codable, Sendable {
    public struct Record: Codable, Sendable {
        public var id: UUID
        public var kind: String
        public var track: Int?          // nil = both tracks (cut)
        public var label: String
        public var decision: String?
        public var auditioned: Bool
        public var proposal: ReviewEdit.Proposal?
        public var score: Float?
        public var confident: Bool
        public var finalStartFrame: Int64, finalEndFrame: Int64
        public var finalEnabled: Bool
        public var deleted: Bool
        /// Mute fade (format 1 files written before this field: recomputed on restore).
        public var fadeFrames: Int64?
        public var note: String?
        /// The edit mutes both tracks and keeps the time (`ReviewEdit.Scope.muteBoth`; `track` is nil).
        /// nil in older files and for every other scope.
        public var muteBoth: Bool? = nil
    }
    public var format = "autoedit-review"
    public var formatVersion = 1
    public var app: String
    public var updated: Date
    /// When the edit itself last changed. `updated` also moves when an unchanged edit is saved again.
    /// Nil in older files. Written as seconds since the Foundation reference date to retain full precision.
    public var changed: Date?
    public var exported: Bool
    public var sources: [SourceInfo]
    public var sampleRate: Double
    public var modelID: String?
    public var settings: AutoEditSettings
    public var records: [Record]
    /// Which bulk passes were applied (nil in early files: assume both, as Auto Edit does).
    public var silenceApplied: Bool?
    public var tightenApplied: Bool?
    /// Saved Tighten cuts, empty when none were made and nil in older files.
    public var tightenCuts: [Cut]?
    /// Pauses the user restored. Nil in older files.
    public var tightenOverrides: [TightenOverride]?
    /// Security-scoped bookmarks to the two tracks (set by the app), so a saved
    /// edit can be reopened without choosing the files again.
    public var trackBookmarks: [Data]?
    /// Inserted room and moved pieces (structural edits; not labels).
    public var gaps: [Gap]?
    public var moves: [Move]?
    /// Where the editor was (restored with the edit): visible range in displayed
    /// seconds, playhead in source seconds, selected edit.
    public var view: ViewState?
    /// Chapter starts (detected and added) with the user's decisions; nil in older files.
    /// `chapter_reviews.py` imports them as chapter labels.
    public var chapters: [ChapterRecord]?
    /// Older chapter records did not save art. This distinguishes those from chapters with no art.
    public var chapterArtSaved: Bool?
    /// The attached episode notes (topics and links; file name and SHA-256), nil if none.
    public var notes: EpisodeNotes?
    /// The user's per-track gain offsets in dB, applied after leveling. Older files default to 0 dB on both tracks.
    public var trackOffsetDB: [Double]?
    /// How many frames after timeline zero each raw track starts. Nil in older files (both start at 0).
    public var trackShiftFrames: [Int64]?

    /// One chapter mark as a label. `label`:
    /// - `accepted`: a real chapter start (where the user left it; `moved` = timing corrected)
    /// - `rejected`: the detector's suggestion is not a chapter start
    /// - `pending`: not reviewed (no label)
    /// - `user_added`: a chapter start the detector missed
    /// Times are on the edited timeline when the file was written (`outputSeconds`).
    public struct ChapterRecord: Codable, Sendable, Equatable {
        public var id: UUID
        public var label: String
        public var status: ChapterMark.Status
        public var title: String
        public var keywords: String
        public var score: Float?
        public var modelID: String?
        public var auditioned: Bool
        public var anchorFrame: Int64
        public var offsetFrames: Int64
        public var proposedAnchorFrame: Int64?
        public var proposedOffsetFrames: Int64?
        public var outputSeconds: Double
        public var proposedOutputSeconds: Double?
        public var moved: Bool
        // Episode notes (nil without notes and in older files): the chapter's link, the
        // topic chosen (`topicSource` "match"/"user") beside the matcher's pick, and where
        // the title came from ("topic", "article", "spoken", "typed") with the option text.
        public var url: String?
        public var urlEdited: Bool?
        public var topicID: UUID?
        public var topicHeading: String?
        public var topicSource: String?
        public var matchedTopicID: UUID?
        public var matchConfidence: Float?
        public var titleSource: String?
        public var titleOption: String?
        /// Kept chapter art (nil in older reviews).
        public var artPath: String?
        public var artSource: String?
        public var artImageURL: String?
    }

    public struct ViewState: Codable, Sendable, Equatable {
        public var start: Double
        public var duration: Double
        public var playhead: Double
        public var selectedEdit: UUID?
        public init(start: Double, duration: Double, playhead: Double, selectedEdit: UUID?) {
            self.start = start; self.duration = duration; self.playhead = playhead; self.selectedEdit = selectedEdit
        }
    }

    public init(plan: EditPlan, app: String, exported: Bool, now: Date = Date()) {
        self.app = app; self.updated = now; self.exported = exported
        sources = plan.sources; sampleRate = plan.sampleRate; modelID = plan.modelID; settings = plan.settings
        let covered = plan.coveredEditIDs
        func record(_ e: ReviewEdit, deleted: Bool) -> Record {
            let track: Int? = { if case .track(let t) = e.scope { return t } else { return nil } }()
            let label: String
            if e.proposal == nil {
                label = e.scope == .both || e.scope == .muteBoth ? "user_cut" : "user_mute"
            } else if e.kind.rawValue != (e.proposal?.kind ?? ReviewEdit.Kind.filler.rawValue) && !deleted {
                label = "retagged"
            } else if deleted || e.decision == .rejected {
                label = "negative"
            } else if e.decision == .accepted || e.decision == .adjusted {
                label = "positive"
            } else if e.isEnabled && e.confident && exported && !covered.contains(e.id) {
                label = "implicit_positive"
            } else {
                label = "unreviewed"
            }
            return Record(id: e.id, kind: e.kind.rawValue, track: track, label: label, decision: e.decision?.rawValue,
                          auditioned: e.auditioned, proposal: e.proposal, score: e.score, confident: e.confident,
                          finalStartFrame: e.startFrame, finalEndFrame: e.endFrame, finalEnabled: e.isEnabled && !deleted,
                          deleted: deleted, fadeFrames: e.fadeFrames, note: e.note,
                          muteBoth: e.scope == .muteBoth ? true : nil)
        }
        records = plan.edits.map { record($0, deleted: false) } + plan.deletedEdits.map { record($0, deleted: true) }
        silenceApplied = !plan.silenceMutes.isEmpty
        tightenApplied = !plan.tightenCuts.isEmpty
        tightenCuts = plan.tightenCuts
        tightenOverrides = plan.tightenOverrides.isEmpty ? nil : plan.tightenOverrides
        gaps = plan.gaps
        moves = plan.moves
        trackOffsetDB = plan.trackOffsetDB
        trackShiftFrames = plan.hasTrackShift ? (0..<2).map { plan.shiftFrames($0) } : nil
        chapterArtSaved = true
        chapters = plan.sortedChapters.map { m in
            let out = Double(plan.outputFrame(of: m)) / plan.sampleRate
            let proposed = plan.proposedOutputFrame(of: m).map { Double($0) / plan.sampleRate }
            let label = m.isDetected ? m.status.rawValue : "user_added"
            return ChapterRecord(id: m.id, label: label, status: m.status, title: m.title, keywords: m.keywords, score: m.score,
                                 modelID: m.modelID, auditioned: m.auditioned, anchorFrame: m.anchorFrame, offsetFrames: m.offsetFrames,
                                 proposedAnchorFrame: m.proposedAnchorFrame, proposedOffsetFrames: m.proposedOffsetFrames,
                                 outputSeconds: out, proposedOutputSeconds: proposed,
                                 moved: proposed.map { abs($0 - out) >= 0.05 } ?? false,
                                 url: m.url, urlEdited: m.urlEdited, topicID: m.topicID, topicHeading: nil, topicSource: m.topicSource,
                                 matchedTopicID: m.matchedTopicID, matchConfidence: m.matchConfidence,
                                 titleSource: m.titleSource, titleOption: m.titleOption,
                                 artPath: m.artPath, artSource: m.artSource, artImageURL: m.artImageURL)
        }
    }

    /// The chapter marks as they were (empty for files written before chapters).
    public func restoredChapters() -> [ChapterMark] {
        let records = chapters ?? []
        var remainingIDs = Set(records.map(\.id))
        var usedIDs = remainingIDs
        return records.map { r in
            var m = ChapterMark(id: r.id, anchorFrame: r.anchorFrame, offsetFrames: r.offsetFrames, title: r.title,
                                keywords: r.keywords, status: r.status, score: r.score, modelID: r.modelID, auditioned: r.auditioned)
            // Keep the first occurrence of each saved ID and give later occurrences their own identity.
            // The new ID is derived from the saved one, so every read of the same file gives the same marks.
            if remainingIDs.remove(r.id) == nil {
                var bytes = r.id.uuid
                repeat {
                    bytes.15 &+= 1
                    if bytes.15 == 0 { bytes.14 &+= 1 }
                    m.id = UUID(uuid: bytes)
                } while !usedIDs.insert(m.id).inserted
            }
            m.proposedAnchorFrame = r.proposedAnchorFrame
            m.proposedOffsetFrames = r.proposedOffsetFrames
            m.url = r.url; m.urlEdited = r.urlEdited
            m.topicID = r.topicID; m.topicSource = r.topicSource
            m.matchedTopicID = r.matchedTopicID; m.matchConfidence = r.matchConfidence
            m.titleSource = r.titleSource; m.titleOption = r.titleOption
            m.artPath = r.artPath; m.artSource = r.artSource; m.artImageURL = r.artImageURL
            return m
        }
    }

    /// Attach notes: also writes each chapter's topic heading into its record (readable labels).
    public mutating func attach(_ notes: EpisodeNotes?) {
        self.notes = notes
        guard let notes, var cs = chapters else { return }
        for i in cs.indices { cs[i].topicHeading = notes.topic(cs[i].topicID)?.heading }
        chapters = cs
    }

    public static func read(_ url: URL) throws -> ReviewLog {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer()
            if decoder.codingPath.last?.stringValue == "changed", let seconds = try? value.decode(Double.self) {
                return Date(timeIntervalSinceReferenceDate: seconds)
            }
            let string = try value.decode(String.self)
            guard let date = ISO8601DateFormatter().date(from: string) else {
                throw DecodingError.dataCorruptedError(in: value, debugDescription: "Expected an ISO 8601 date")
            }
            return date
        }
        return try dec.decode(ReviewLog.self, from: Data(contentsOf: url))
    }

    /// Number of explicit decisions and user-added edits (what restoring would bring back).
    public var userWork: Int { records.filter { $0.decision != nil || $0.proposal == nil || $0.deleted }.count }

    /// The edits as they were: kept, skipped, resized, added and deleted.
    public func restoredEdits(sampleRate rate: Double) -> (edits: [ReviewEdit], deleted: [ReviewEdit]) {
        var edits: [ReviewEdit] = [], deleted: [ReviewEdit] = []
        for r in records {
            let scope: ReviewEdit.Scope = r.track.map { .track($0) } ?? (r.muteBoth == true ? .muteBoth : .both)
            let fade: Int64 = r.fadeFrames ?? {
                // early files: soft fade across the widened edge (detector) or 10 ms (user edits)
                if let p = r.proposal, let cs = p.coreStartFrame, let ce = p.coreEndFrame {
                    return max(Int64((0.01 * rate).rounded()), min(cs - p.startFrame, p.endFrame - ce))
                }
                return min(Int64((0.01 * rate).rounded()), (r.finalEndFrame - r.finalStartFrame) / 4)
            }()
            var e = ReviewEdit(id: r.id, kind: ReviewEdit.Kind(rawValue: r.kind) ?? .manual, scope: scope,
                               startFrame: r.finalStartFrame, endFrame: r.finalEndFrame,
                               fadeFrames: min(fade, max(1, (r.finalEndFrame - r.finalStartFrame) / 2 - 1)),
                               isEnabled: r.finalEnabled, score: r.score, confident: r.confident,
                               note: r.note ?? Self.note(r))
            e.proposal = r.proposal
            e.decision = r.decision.flatMap(ReviewEdit.Decision.init(rawValue:))
            e.auditioned = r.auditioned
            if r.deleted { e.isEnabled = false; deleted.append(e) } else { edits.append(e) }
        }
        return (edits.sorted { $0.startFrame < $1.startFrame }, deleted)
    }

    private static func note(_ r: Record) -> String {
        guard let p = r.proposal else { return "added by you" }
        var notes: [String] = []
        if p.context == "in_speech" { notes.append("runs into speech") }
        if p.flags.contains("listener_role") || p.flags.contains("other_host_speech") { notes.append("other host talking") }
        if notes.isEmpty && !r.confident { notes.append("lower confidence") }
        return notes.joined(separator: ", ")
    }

    /// Stable file name for a pair of sources.
    public static func fileName(for sources: [SourceInfo]) -> String {
        let key = sources.map { $0.sha256.isEmpty ? URL(fileURLWithPath: $0.path).lastPathComponent : String($0.sha256.prefix(16)) }
        return "review-\(key.joined(separator: "-")).json"
    }

    public func write(to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .custom { date, encoder in
            var value = encoder.singleValueContainer()
            // Preserve the full change date for comparison against filesystem timestamps.
            // Other dates retain their existing ISO 8601 representation.
            if encoder.codingPath.last?.stringValue == "changed" {
                try value.encode(date.timeIntervalSinceReferenceDate)
            } else {
                try value.encode(ISO8601DateFormatter().string(from: date))
            }
        }
        try enc.encode(self).write(to: url, options: .atomic)
    }

    public var counts: [String: Int] { Dictionary(grouping: records, by: \.label).mapValues(\.count) }
}
