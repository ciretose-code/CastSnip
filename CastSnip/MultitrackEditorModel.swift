//
//  MultitrackEditorModel.swift
//  CastSnip
//
//  State and actions for the two-track editor: raw import, edit passes
//  (remove silence, tighten, fillers, false starts and repeats, chapters),
//  per-edit review (jump, audition, toggle, resize), undo, playback, export.
//

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
import os
#endif
import Foundation
import Observation
import AutoEditKit
import AutoEditChapters
import AutoEditTitles
import UniformTypeIdentifiers

/// The Auto Edit card: which pass is running, then the same counts the footer summarizes.
struct AutoEditRun: Equatable {
    /// Shown on the finished card when no filler model is installed.
    static let fillerModelNote = "Remove Fillers was skipped. Install a filler model in Settings → Auto Edit for fillers."

    enum Stage: String, Equatable, Hashable, CaseIterable, Sendable {
        case silence, fillers, find, tighten

        var title: String {
            switch self {
            case .silence: "Remove Silence"
            case .fillers: "Remove Fillers"
            case .find: "Find"
            case .tighten: "Tighten"
            }
        }

        /// The same symbol the Clean Up menu uses for this pass.
        var symbolName: String {
            switch self {
            case .silence: "speaker.slash"
            case .fillers: "waveform.badge.minus"
            case .find: "magnifyingglass"
            case .tighten: "arrow.right.and.line.vertical.and.arrow.left"
            }
        }

        var workingLine: String {
            switch self {
            case .silence: "Muting quiet stretches"
            case .fillers: "Finding ums and uhs"
            case .find: "Listening for false starts, repeats and more (about a minute the first time)"
            case .tighten: "Closing long pauses"
            }
        }
    }

    enum Phase: Equatable, Sendable {
        /// `fraction` is 0...1 for Remove Fillers. Silence and Tighten have no portion to report.
        case working(Stage, fraction: Double?)
        case finished(Report)
        case failed(String)
    }

    /// Counts in the same words as `MultitrackEditorModel.summary`.
    struct Report: Equatable, Sendable {
        var elapsed: TimeInterval
        var silenceCount: Int
        var fillersRemoved: Int
        var fillersFound: Int
        var pausesTightened: Int
        /// False starts, repeats, content and flagged words the Find passes applied, and those left for review.
        var findApplied: Int
        var findToReview: Int
        var silenceStat: String
        var fillerStat: String
        var findStat: String
        var tightenStat: String
        /// Everything applied across the passes, and what still waits for the editor.
        var totalStat: String
        var durationStat: String
        var elapsedStat: String

        @MainActor
        static func make(silenceCount: Int, fillersRemoved: Int, fillersFound: Int, pausesTightened: Int,
                         findApplied: Int = 0, findToReview: Int = 0, fillersToReview: Int = 0,
                         rawSeconds: Double, editedSeconds: Double, elapsed: TimeInterval) -> Report {
            let applied = silenceCount + fillersRemoved + pausesTightened + findApplied
            return Report(
                elapsed: elapsed,
                silenceCount: silenceCount,
                fillersRemoved: fillersRemoved,
                fillersFound: fillersFound,
                pausesTightened: pausesTightened,
                findApplied: findApplied,
                findToReview: findToReview,
                silenceStat: "\(silenceCount) silences",
                fillerStat: "\(fillersRemoved)/\(fillersFound) fillers removed",
                findStat: "\(findApplied) applied, \(findToReview) to review",
                tightenStat: "\(pausesTightened) pauses tightened",
                totalStat: "Applied \(applied) · \(findToReview + fillersToReview) to review",
                durationStat: "Raw \(MultitrackEditorModel.clock(rawSeconds)) → edited \(MultitrackEditorModel.clock(editedSeconds))",
                elapsedStat: String(format: "Auto Edit took %.1f s", elapsed))
        }
    }

    struct Start: Equatable, Sendable {
        var fillersSkipped: Bool
    }

    var phase: Phase
    /// Remove Fillers is on the rail but not run (no model installed).
    var fillersSkipped: Bool
    /// Why Find was skipped (for example, on-device speech is unavailable). The other passes still ran.
    var findFailure: String? = nil

    /// The ring around the running pass's icon.
    enum Ring: Equatable {
        /// Filled to the 0...1 the pass reported.
        case portion(Double)
        /// Running, with no portion to report.
        case activity
    }

    /// Only the running pass has a ring. A skipped Find loses it before the next pass starts.
    func ring(around stage: Stage) -> Ring? {
        guard case .working(let current, let fraction) = phase, current == stage else { return nil }
        if stage == .find && findFailure != nil { return nil }
        return fraction.map(Ring.portion) ?? .activity
    }
}

/// Find Chapters progress and result, presented in the card or the Chapters tab.
struct ChapterFindRun: Equatable {
    enum Phase: Equatable, Sendable {
        /// `label` is the busy line: transcribing, waiting on the background transcript, or scoring.
        case working(String)
        case finished(Report)
        case failed(String)
    }

    struct Report: Equatable, Sendable {
        var pendingCount: Int
        /// The sentence `detectChapters` stores as `lastAction`.
        var message: String
        var elapsed: TimeInterval
        var elapsedStat: String
        /// Short count for the middle of the card. "No new chapters" when nothing was added.
        var headline: String

        static func make(pendingCount: Int, message: String, elapsed: TimeInterval) -> Report {
            Report(
                pendingCount: pendingCount,
                message: message,
                elapsed: elapsed,
                elapsedStat: String(format: "Find Chapters took %.1f s", elapsed),
                headline: pendingCount == 0 ? "No new chapters" : "\(pendingCount) to review")
        }
    }

    var phase: Phase
}

@MainActor
@Observable
final class MultitrackEditorModel {
    enum ChapterReviewStyle: Equatable, Sendable {
        case card, sidebar

        #if os(iOS)
        static let platformDefault: Self = .sidebar
        #else
        static let platformDefault: Self = .card
        #endif
    }

    enum Status: Equatable {
        case empty
        case busy(String)
        case ready
        case failed(String)
    }

    /// One Remove Silence mute, identified by the frames it currently covers.
    struct SilenceSelection: Equatable {
        var track: Int
        var startFrame: Int64
        var endFrame: Int64
    }

    /// One audible stretch of a track (between its mutes and cuts), selected so its edges can be
    /// dragged and the whole clip moved.
    struct AudibleSelection: Equatable {
        var track: Int
        var startFrame: Int64
        var endFrame: Int64
    }

    /// A range the user dragged on a lane (track) or across both lanes (track == nil).
    struct RangeSelection: Equatable {
        var track: Int?
        var start: Double
        var end: Double

        /// Lane a selection drag should use right now. `nil` means both tracks.
        /// Both tracks only while the pointer is on the other lane: start on A and end
        /// on B, or the reverse. Moving back to the lane the drag started on returns to
        /// that one track. The ruler and the space outside the lanes are not the other
        /// track. An Option or ruler drag starts as both (`startLane == nil`) and stays both.
        static func draggingTrack(from startLane: Int?, pointerLane: Int?) -> Int? {
            guard let startLane else { return nil }
            if let pointerLane, pointerLane != startLane { return nil }
            return startLane
        }
    }

    enum PlaybackAudition: Equatable {
        case edit(UUID, sourceFrames: ClosedRange<Int64>)
        case chapter(UUID)
    }

    // Sources
    private(set) var trackURLs: [URL] = []
    private(set) var session: AutoEditSession?
    private(set) var player: EditPlayer?
    private(set) var plan: EditPlan? {
        didSet {
            cachedVisibleEdits = nil
            cachedAlreadySilentIDs = nil
            if oldValue?.segments != plan?.segments || oldValue?.mutes != plan?.mutes ||
                oldValue?.moves != plan?.moves || oldValue?.trackShiftFrames != plan?.trackShiftFrames ||
                oldValue?.sources != plan?.sources {
                invalidateTitleTranscript()
            }
            retainSpokenOptions()
        }
    }
    var status: Status = .empty {
        didSet {
            if case .busy = oldValue, !isBusy, detachesOnClose, !isClosed {
                commitPendingChapterEdits()
                pendingChapterTitle = nil
                pendingChapterURL = nil
            }
            // A scheduled match may have fired while the plan was locked.
            if case .busy = oldValue, !isBusy { scheduleTopicMatch() }
        }
    }
    private(set) var playbackError: String?
    private(set) var reviewSaveError: String?
    /// e.g. "Auto Edit took 14.2 s" (shown in the footer)
    var lastAction: String?
    /// What the last scoped pass reported. The footer shows it until the selection or the plan changes.
    private var scopedResult: (scope: PassScope, message: String)?
    /// The Auto Edit card. Nil once it is dismissed, and while any other pass runs.
    private(set) var autoEditRun: AutoEditRun? {
        didSet { if autoEditRun != nil { showsShortcuts = false } }   // one overlay at a time
    }
    let chapterReviewStyle: ChapterReviewStyle
    private var chapterFindProgress: ChapterFindRun?
    /// The Find Chapters card is only used with card-style chapter review.
    var chapterFindRun: ChapterFindRun? {
        chapterReviewStyle == .card ? chapterFindProgress : nil
    }
    var chapterFindSidebarPhase: ChapterFindRun.Phase? {
        chapterReviewStyle == .sidebar ? chapterFindProgress?.phase : nil
    }
    /// Bumps when a sidebar Find Chapters starts, even if the Chapters tab was already selected.
    private(set) var chapterInspectorRevealRevision = 0
    @ObservationIgnored private var autoEditStarted: Date?
    @ObservationIgnored private var chapterFindStarted: Date?
    /// What the running Auto Edit asked Find for, and which Find edits were already applied before it.
    @ObservationIgnored private var autoEditFindKinds: [ReviewEdit.Kind] = []
    @ObservationIgnored private var autoEditPriorEnabled: Set<String> = []
    /// Set once the user exports; untouched confident edits then count as weak accepts.
    private(set) var exported = false
    private(set) var reviewLogURL: URL?
    /// The parts of a saved edit that count as a change to it.
    private struct SavedContent: Equatable {
        let plan: EditPlan
        let notesSHA256: String?
        let tightenActive: Bool

        /// Playing an edit or a chapter is saved with the review but does not change the edit.
        init(plan: EditPlan, notesSHA256: String?, tightenActive: Bool) {
            var plan = plan
            for i in plan.edits.indices { plan.edits[i].auditioned = false }
            for i in plan.chapters.indices { plan.chapters[i].auditioned = false }
            self.plan = plan
            self.notesSHA256 = notesSHA256
            self.tightenActive = tightenActive
        }
    }
    /// What the last save or restore held, and when that content last changed.
    @ObservationIgnored private var savedContent: SavedContent?
    @ObservationIgnored private var savedContentChanged: Date?
    /// The saved edit's review log file name (MixOrigin links mixes and their MP3s to it).
    var reviewFileName: String? { plan.map { ReviewLog.fileName(for: $0.sources) } }
    private var saveTask: Task<Void, Never>?
    /// On-device word transcript of both tracks (False Starts, Repeats, Chapters), made once per pair of tracks.
    private(set) var transcript: Transcript? {
        didSet {
            if oldValue != transcript {
                invalidateTitleTranscript()
                retainSpokenOptions()
            }
        }
    }
    /// The background transcription started when tracks load (shared by every pass that needs it).
    @ObservationIgnored private var transcriptTask: Task<Transcript, Error>?
    /// The private Flagged Words list (`.shared`; tests set a store on a temporary file).
    @ObservationIgnored var flaggedWordsStore: FlaggedWordsStore?
    /// Content pass settings and the edit-cue list (tests inject one on a temporary file).
    @ObservationIgnored var contentPassStore: ContentPassStore?
    var contentPass: ContentPassStore { contentPassStore ?? .shared }
    /// A preview plan is loaded in the player ("▶ Across the cut", or Play Edit on an unapplied edit); stopping restores the edit.
    @ObservationIgnored var previewingPlan = false {
        willSet {
            #if os(iOS)
            // The player can retain the preview range even if starting the engine fails.
            if newValue { interruptionResume.withLock { $0 = false } }
            #endif
        }
    }
    #if os(iOS)
    private nonisolated let interruptionResume = OSAllocatedUnfairLock(initialState: false)
    /// Whether the last playback request may resume after an audio interruption.
    /// Stopping a preview can restore the edit before the interruption ends.
    nonisolated var allowsInterruptionResume: Bool { interruptionResume.withLock { $0 } }
    #endif
    /// The preview being built for "▶ Across the cut" or Play Edit. Any newer play or stop cancels it.
    @ObservationIgnored var acrossCutTask: Task<Void, Never>?
    var flaggedWords: FlaggedWordsStore { flaggedWordsStore ?? .shared }
    /// Flagged Words ran by itself for these tracks (once, when the transcript was ready).
    @ObservationIgnored private var autoFlagged = false
    /// A scoped pass defers whole-episode automatic flagging until a whole-episode pass runs.
    @ObservationIgnored private var defersAutomaticFlagging = false
    /// Flags added by scoped passes while the automatic run is pending.
    @ObservationIgnored private var scopedFlagIDs: Set<UUID> = []
    /// Shown quietly in the footer while the background transcription runs.
    var backgroundTranscribing = false

    // Tighten was run on this edit (and not cleared).
    private(set) var tightenActive = false

    /// The inputs to a Tighten pass and the pause cuts it produced.
    private struct TightenInputs: Equatable {
        let mutes: [Mute]
        let moves: [Move]
        let gaps: [Gap]
        let cuts: [Cut]
        let tightenCuts: [Cut]
        let tightenOverrides: [TightenOverride]
        let thresholdDB: Double
        let minimumPauseSeconds: Double
        let keptPauseSeconds: Double
        let seamFadeSeconds: Double

        init(_ plan: EditPlan, settings: AutoEditSettings) {
            mutes = plan.mutes
            moves = plan.moves
            gaps = plan.gaps
            cuts = plan.edits.compactMap { edit in
                guard edit.isEnabled, edit.scope == .both else { return nil }
                return Cut(startFrame: edit.startFrame, endFrame: edit.endFrame)
            }
            tightenCuts = plan.tightenCuts
            tightenOverrides = plan.tightenOverrides
            thresholdDB = settings.tightenThresholdDB
            minimumPauseSeconds = settings.minimumPauseSeconds
            keptPauseSeconds = settings.keptPauseSeconds
            seamFadeSeconds = settings.seamFadeSeconds
        }
    }
    /// The edit as the last Tighten pass left it (nil until Tighten runs on these tracks).
    private var lastTighten: TightenInputs?

    // View
    var viewStart: Double = 0 { didSet { scheduleViewSave() } }
    var viewDuration: Double = 30 { didSet { scheduleViewSave() } }
    var playhead: Double = 0
    /// Where playback is on the edited timeline, paired with the `playhead` it was read
    /// with. Inside an inserted gap every output frame maps to one source frame, so the
    /// source playhead alone would park at the gap's end while a moved clip plays there.
    /// Ignored once `playhead` is changed by anything else. Observed: inside a gap
    /// `playhead` doesn't change, and an unchanged value doesn't redraw the view.
    var playheadOutput: (frame: Int64, source: Double)?

    /// The playhead on the displayed timeline (follows playback through inserted gaps).
    var displayPlayhead: Double {
        if collapsed, let o = playheadOutput, o.source == playhead, let p = plan { return Double(o.frame) / p.sampleRate }
        return displayTime(playhead)
    }
    private(set) var isPlaying = false
    /// The listed edit at or nearest the playhead during playback, after a
    /// paused click that places the playhead, and after a paused selection or
    /// step that moves the playhead onto an edit. Changes only when that edit
    /// changes, and clears when playback stops.
    private(set) var playheadEditID: UUID?
    /// Bumps on each paused playhead placement so the edits list scrolls there
    /// again even when the nearest edit did not change.
    private(set) var pausedPlayheadRevision = 0
    /// The followed edit once the playhead is inside its range. Nil in the gap
    /// before that timestamp, during a chapter audition, and after playback stops.
    /// Changes when the playhead enters or leaves that edit so the row can flash.
    private(set) var passingEditID: UUID?
    /// A timeline click while playing moved the followed edit. The list jumps
    /// to that row. Easing across the rows in between collapses the header,
    /// overview, and sidebar chrome until something else lays the window out.
    private(set) var timelineSeekJumpsList = false
    /// Playback ticks until `playheadEditID` is checked again.
    @ObservationIgnored private var playheadEditCountdown = 0
    /// The time-bar landing awaiting gesture recognition in the current playback session.
    @ObservationIgnored private var pendingTimelineSeekID: UUID?
    @ObservationIgnored private var playbackKeepsView = false
    @ObservationIgnored private var userHoldsView = false
    /// A lane pan or scroll is still in progress, even if it hasn't moved since the last tick.
    @ObservationIgnored var isViewportGestureActive = false
    /// A Pencil is moving the playhead along the time bar. Playback ticks leave the playhead and the view alone
    /// until the next `seek(to:)`.
    @ObservationIgnored private(set) var isScrubbing = false
    /// A Pencil on the time bar holds the viewport even before it starts scrubbing.
    @ObservationIgnored var pencilHoldsTimeBar = false
    /// Displayed span from the list audition's lead-in to its end handle.
    @ObservationIgnored private var listAuditionViewSpan: ClosedRange<Double>?
    private var playbackAudition: PlaybackAudition?
    var playbackRevealID: UUID? {
        guard isPlaying else { return nil }
        if case .chapter(let id) = playbackAudition { return id }
        return playheadEditID
    }
    /// Changes on each explicit selection, including a second selection of the same row.
    private(set) var editRevealRevision = 0
    var selectedEditID: UUID? {
        didSet {
            // The selected edit stays listed even when a filter would hide it.
            if selectedEditID != oldValue { cachedVisibleEdits = nil }
            guard selectedEditID != nil else { return }
            if inspectorTab == .chapters { inspectorTab = .edits }
            if selectedEditID != oldValue { editRevealRevision &+= 1 }
            selectedMoveID = nil
            selectedGapID = nil
            selectedSilence = nil
            selectedAudible = nil
            selectedChapterID = nil
            selectedTightenCut = nil
            selectedTightenOverrideID = nil
        }
    }
    /// Selected moved clip or inserted room (mutually exclusive with an edit).
    var selectedMoveID: UUID? {
        didSet {
            guard selectedMoveID != nil else { return }
            selectedGapID = nil
            selectedSilence = nil
            selectedAudible = nil
            selectedChapterID = nil
            selectedTightenCut = nil
            selectedTightenOverrideID = nil
        }
    }
    var selectedGapID: UUID? {
        didSet {
            guard selectedGapID != nil else { return }
            selectedMoveID = nil
            selectedSilence = nil
            selectedAudible = nil
            selectedChapterID = nil
            selectedTightenCut = nil
            selectedTightenOverrideID = nil
        }
    }
    /// A tightened pause (source range) selected on the lanes while Tightened is on.
    var selectedTightenCut: Cut? {
        didSet {
            guard selectedTightenCut != nil else { return }
            selectedTightenOverrideID = nil
            selectedEditID = nil
            selectedMoveID = nil
            selectedGapID = nil
            selectedSilence = nil
            selectedAudible = nil
            selectedChapterID = nil
        }
    }
    /// A pause the user restored, selected so it can be released.
    var selectedTightenOverrideID: UUID? {
        didSet {
            guard selectedTightenOverrideID != nil else { return }
            selectedTightenCut = nil
            selectedEditID = nil
            selectedMoveID = nil
            selectedGapID = nil
            selectedSilence = nil
            selectedAudible = nil
            selectedChapterID = nil
        }
    }
    /// Selected chapter mark (mutually exclusive with an edit, a moved clip or room).
    var selectedChapterID: UUID? {
        didSet {
            if selectedChapterID != nil {
                if inspectorTab == .edits { inspectorTab = .chapters }
                selectedEditID = nil
                selectedMoveID = nil
                selectedGapID = nil
                selectedSilence = nil
                selectedAudible = nil
                selectedTightenCut = nil
                selectedTightenOverrideID = nil
            }
        }
    }
    /// An audible stretch of a track selected on the lanes, so its edges can be dragged and the
    /// clip moved.
    var selectedAudible: AudibleSelection? {
        didSet {
            guard selectedAudible != nil else { return }
            selectedEditID = nil
            selectedMoveID = nil
            selectedGapID = nil
            selectedSilence = nil
            selectedChapterID = nil
            selectedTightenCut = nil
            selectedTightenOverrideID = nil
        }
    }
    /// A Remove Silence mute selected on the lanes, so its edges can be dragged.
    var selectedSilence: SilenceSelection? {
        didSet {
            guard selectedSilence != nil else { return }
            selectedAudible = nil
            selectedEditID = nil
            selectedMoveID = nil
            selectedGapID = nil
            selectedChapterID = nil
            selectedTightenCut = nil
            selectedTightenOverrideID = nil
        }
    }
    /// The selected mute, if it is still in the plan at those frames.
    var selectedSilenceMute: Mute? {
        guard let sel = selectedSilence else { return nil }
        return plan?.silenceMutes.first {
            $0.track == sel.track && $0.startFrame == sel.startFrame && $0.endFrame == sel.endFrame
        }
    }
    /// The ⌘K shortcuts card is showing.
    var showsShortcuts = false
    /// Which list the inspector shows: the edits, the chapters, or the notes' topics.
    enum InspectorTab: String, CaseIterable, Sendable { case edits, chapters, notes }
    var inspectorTab: InspectorTab = .edits

    // Episode notes (topics and article links; saved with the edit)
    private(set) var notes: EpisodeNotes?
    /// Why the last notes file couldn't be attached.
    var notesError: String?
    private(set) var notesProgress: String?
    @ObservationIgnored private(set) var notesAttachmentTask: Task<Void, Never>?
    @ObservationIgnored var googleDocTransport: GoogleDocNotes.Transport = { try await GoogleDocNotes.download($0) }
    /// The sidebar shows the notes' topics instead of the edit list.
    var showsNotesPanel: Bool {
        get { inspectorTab == .notes }
        set { inspectorTab = newValue ? .notes : .edits }
    }
    private(set) var fetchingArticleTitles = false
    /// Spoken title options per chapter, keyed by the chapter's range and topic.
    private let chapterTitleWork = ChapterTitleWork()
    private var titleEditRevision = 0
    @ObservationIgnored var chapterTitleGenerator: ChapterTitleGenerator.Generate = ChapterTitleGenerator.onDevice
    @ObservationIgnored private var editedTranscriptCache: (revision: Int, transcript: ChapterTranscript)?
    private var titleProjection: (revision: Int, transcript: ChapterTranscript)?
    private var titlePreparationRequests: [UUID: String] = [:]
    @ObservationIgnored private var titlePreparationTask: Task<Void, Never>?
    @ObservationIgnored private var matchTask: Task<Void, Never>?
    @ObservationIgnored private var lastMatchKey: String?
    /// Off in tests: attaching notes doesn't fetch the linked articles' titles.
    @ObservationIgnored var fetchesArticleTitlesOnAttach = true
    /// How a page title is fetched (tests replace it; no network in tests).
    @ObservationIgnored var articleTitleFetcher: @Sendable (URL) async -> ArticlePage? = { await ArticleTitles.fetch($0) }
    /// Short chapter title from a cleaned page title and its description (on-device model, else rules).
    @ObservationIgnored var articleTitleShortener: @Sendable (String, String?) async -> String = {
        await ArticleTitleShortener.shorten(title: $0, description: $1).text
    }
    /// Off in tests: the topic match runs only when `matchTopicsNow` is called.
    @ObservationIgnored var matchesTopicsAutomatically = true
    /// While dragging a selection to move it: where it would land (seconds, displayed timeline).
    var moveGhost: (track: Int, start: Double, end: Double)?
    var rangeSelection: RangeSelection?

    /// Where a section being marked from the keyboard starts (`[`), in source seconds. Cleared
    /// when the end is marked (`]`), which turns the section into a both-track selection.
    var sectionMarkStart: Double? { didSet { if sectionMarkStart == nil { sectionMarkOutputFrame = nil } } }
    /// When the start was marked inside an inserted gap: the output frame it was marked at.
    /// `sectionMarkStart` then holds the gap's anchor source time, since a gap has no audio.
    private(set) var sectionMarkOutputFrame: Int64?

    /// The inserted gap the playhead is in right now (collapsed view only), with the output
    /// frame it is at, or nil in audio.
    private var gapAtPlayhead: (segment: Segment, frame: Int64)? {
        guard collapsed, let o = playheadOutput, o.source == playhead, let p = plan,
              let g = p.gapSegment(atOutput: o.frame) else { return nil }
        return (g, o.frame)
    }

    /// Where the saved section start is drawn, in seconds on the displayed timeline.
    var sectionMarkDisplayTime: Double? {
        guard let mark = sectionMarkStart else { return nil }
        if collapsed, let f = sectionMarkOutputFrame, let p = plan { return Double(f) / p.sampleRate }
        return displayTime(mark)
    }

    /// `[`: remember the playhead as the start of a section, so a minute or two can be marked
    /// while it plays. Marking again moves the start.
    func markSectionStart() {
        guard !isBusy, plan != nil else { return }
        rangeSelection = nil
        if let g = gapAtPlayhead, let p = plan {
            // inside inserted room: remember the output position, and use the gap's anchor as the source start
            sectionMarkStart = Double(g.segment.sourceStart) / p.sampleRate
            sectionMarkOutputFrame = g.frame
        } else {
            sectionMarkStart = playhead
        }
    }

    /// `]`: select the span from the marked start to the playhead on both tracks (X cuts it, F or
    /// M mutes it). A mark placed after the playhead still works. Does nothing without a start,
    /// or for a span too short to cut.
    func markSectionEnd() {
        guard !isBusy, plan != nil, let start = sectionMarkStart else { return }
        let lo = min(start, playhead), hi = max(start, playhead)
        // A mark inside inserted room has no source audio of its own: it clamps to the gap's anchor.
        // Both marks in the same gap leave nothing to select, so drop the mark rather than keep a stale one.
        if let from = sectionMarkOutputFrame, let p = plan, let startGap = p.gapSegment(atOutput: from),
           let endGap = gapAtPlayhead?.segment, startGap.outputStart == endGap.outputStart {
            sectionMarkStart = nil
            return
        }
        if hi - lo <= 0.02 {
            if sectionMarkOutputFrame != nil || gapAtPlayhead != nil { sectionMarkStart = nil }
            return
        }
        sectionMarkStart = nil
        // The new range is the selection: clear every other one, so Delete and P can't act on a
        // chapter, clip, gap, silence or pause that was selected before.
        selectedEditID = nil
        selectedChapterID = nil
        selectedMoveID = nil
        selectedGapID = nil
        selectedSilence = nil
        selectedAudible = nil
        selectedTightenCut = nil
        selectedTightenOverrideID = nil
        rangeSelection = .init(track: nil, start: lo, end: hi)
    }
    var kindFilter: Set<ReviewEdit.Kind> = Set(ReviewEdit.Kind.allCases) {
        didSet { if kindFilter != oldValue { cachedVisibleEdits = nil } }
    }

    /// True when every edit kind is shown (the "All" chip is lit).
    var showsAllKinds: Bool { kindFilter.isSuperset(of: ReviewEdit.Kind.allCases) }

    /// A plain click toggles the kind. Option-click shows only that kind,
    /// or restores every kind when it is already the only one shown.
    static func kindFilter(_ filter: Set<ReviewEdit.Kind>, clicking kind: ReviewEdit.Kind,
                           solo: Bool) -> Set<ReviewEdit.Kind> {
        guard solo else { return filter.symmetricDifference([kind]) }
        return filter == [kind] ? Set(ReviewEdit.Kind.allCases) : [kind]
    }

    /// Apply a kind chip click without changing chapter visibility.
    func clickKindChip(_ kind: ReviewEdit.Kind, solo: Bool) {
        kindFilter = Self.kindFilter(kindFilter, clicking: kind, solo: solo)
    }

    /// Show only edits of this kind in the list and on the tracks.
    func showOnlyKind(_ kind: ReviewEdit.Kind) { kindFilter = [kind] }

    /// Restore every edit kind.
    func showAllKinds() { kindFilter = Set(ReviewEdit.Kind.allCases) }

    var showDisabled = true {
        didSet { if showDisabled != oldValue { cachedVisibleEdits = nil } }
    }
    /// Playback speed (1, 1.25, 1.5), pitch preserved; remembered between sessions.
    var playbackRate: Double = UserDefaults.standard.object(forKey: "autoEditPlaybackRate") as? Double ?? 1 {
        didSet {
            UserDefaults.standard.set(playbackRate, forKey: "autoEditPlaybackRate")
            player?.rate = Float(playbackRate)
        }
    }
    /// Draw tightened pauses (red stripes). Off by default: they are rarely needed; remembered.
    /// On: the original timeline with removed pauses striped. Off (default): the edited
    /// timeline, pauses closed up, matching the export. Remembered.
    var showTightened: Bool = UserDefaults.standard.bool(forKey: "autoEditShowTightened") {
        willSet { pendingCenter = sourceTime(viewStart + viewDuration / 2) }
        didSet {
            UserDefaults.standard.set(showTightened, forKey: "autoEditShowTightened")
            // keep the same moment centred when the timeline switches
            viewStart = max(0, min(displayTime(pendingCenter) - viewDuration / 2, max(0, displayDuration - viewDuration)))
        }
    }
    @ObservationIgnored private var pendingCenter: Double = 0

    /// Draw muted spans: the gray wash, the dimmed and black waveform inside them, and the outlines
    /// of mute edits. Off: they disappear, leaving only the audible waveform in each track (the
    /// selected edit stays outlined). Display only, so the timeline and the audio don't change.
    /// On by default; remembered.
    var showMutes: Bool = UserDefaults.standard.object(forKey: "autoEditShowMutes") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showMutes, forKey: "autoEditShowMutes") }
    }

    // MARK: Display timeline (edited or original)

    /// The view shows the edited timeline (cuts collapsed).
    var collapsed: Bool { !showTightened && !((plan?.cuts.isEmpty ?? true) && (plan?.gaps.isEmpty ?? true)) }

    /// Output (edited-timeline) frame → seconds on the displayed timeline.
    func displayTime(ofOutput o: Int64) -> Double {
        guard let p = plan else { return 0 }
        return collapsed ? Double(o) / p.sampleRate : Double(p.sourceFrame(ofOutput: o)) / p.sampleRate
    }

    /// Seconds on the displayed timeline → output frame.
    func outputFrame(ofDisplay d: Double) -> Int64 {
        guard let p = plan else { return 0 }
        let f = Int64((d * p.sampleRate).rounded())
        return collapsed ? f : p.outputFrame(ofSource: f)
    }

    /// Source (original) seconds → seconds on the displayed timeline.
    func displayTime(_ source: Double) -> Double {
        guard collapsed, let p = plan else { return source }
        return p.outputTime(ofSource: source)
    }

    /// Displayed-timeline seconds → source seconds.
    func sourceTime(_ display: Double) -> Double {
        guard collapsed, let p = plan else { return display }
        return Double(p.sourceFrame(ofOutput: Int64((display * p.sampleRate).rounded()))) / p.sampleRate
    }

    var displayDuration: Double { collapsed ? editedDuration : duration }
    var soloA = false
    var soloB = false
    var muteA = false
    var muteB = false

    var undoManager: UndoManager? {
        didSet {
            guard let undoManager, let deferredMetadataUndo else { return }
            self.deferredMetadataUndo = nil
            // The import may have completed before the new editor's view supplied its undo manager.
            undoManager.removeAllActions()
            undoManager.beginUndoGrouping()
            undoManager.registerUndo(withTarget: self) { target in
                target.restore(deferredMetadataUndo.plan, tightenActive: deferredMetadataUndo.tightened,
                               lastTighten: deferredMetadataUndo.lastTighten)
            }
            undoManager.setActionName("Chapter Changes from Metadata")
            undoManager.endUndoGrouping()
        }
    }
    @ObservationIgnored private var deferredMetadataUndo: (plan: EditPlan, tightened: Bool, lastTighten: TightenInputs?)?
    @ObservationIgnored private var pendingMetadataReturn: (request: MetadataChapterReturn, baseline: MetadataChapterBaseline)?
    @ObservationIgnored private var restoredChapterArtKnown = true
    private var timer: Timer?

    @ObservationIgnored var settings: AutoEditSettingsStore

    init(settings: AutoEditSettingsStore = .shared, listDefaults: UserDefaults? = nil,
         chapterReviewStyle: ChapterReviewStyle = .platformDefault) {
        self.settings = settings
        self.listDefaults = listDefaults
        self.chapterReviewStyle = chapterReviewStyle
        guard listDefaults != nil else { return }
        // A write can come from another model using a different instance for the same defaults.
        listDefaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshHideReviewed() }
        }
        refreshHideReviewed()
    }

    isolated deinit {
        notesAttachmentTask?.cancel()
        titlePreparationTask?.cancel()
        chapterTitleWork.retain([:])
        if let listDefaultsObserver { NotificationCenter.default.removeObserver(listDefaultsObserver) }
    }

    // MARK: Derived

    var duration: Double { plan.map { Double($0.totalFrames) / $0.sampleRate } ?? 0 }
    var editedDuration: Double { plan.map { Double($0.outputFrames) / $0.sampleRate } ?? 0 }
    var rate: Double { plan?.sampleRate ?? 48000 }

    /// While busy (a pass, import or render), user edits to the plan are refused: a pass
    /// installs a result built from the plan as it was when it started.
    var isBusy: Bool { if case .busy = status { return true } else { return false } }

    /// Also list detections that Remove Silence already mutes (≥ 90% inside a silence).
    var showAlreadySilent = false {
        didSet { if showAlreadySilent != oldValue { cachedVisibleEdits = nil } }
    }

    /// Leave edits with a decision (accepted, rejected or adjusted) out of the list. The selected
    /// edit stays listed until the selection moves off it.
    var hideReviewed: Bool {
        get { hidesReviewedEdits }
        set {
            guard newValue != hidesReviewedEdits else { return }
            hidesReviewedEdits = newValue
            listDefaults?.set(newValue, forKey: Self.hideReviewedKey)
        }
    }
    private var hidesReviewedEdits = false {
        didSet { cachedVisibleEdits = nil }
    }
    static let hideReviewedKey = "editListHideReviewed"
    /// Where list options are remembered between sessions. Nil keeps them for this model only.
    private let listDefaults: UserDefaults?
    @ObservationIgnored private var listDefaultsObserver: NSObjectProtocol?

    private func refreshHideReviewed() {
        guard let listDefaults else { return }
        let value = listDefaults.bool(forKey: Self.hideReviewedKey)
        if value != hidesReviewedEdits { hidesReviewedEdits = value }
    }

    @ObservationIgnored private var cachedAlreadySilentIDs: Set<UUID>?
    @ObservationIgnored private var cachedVisibleEdits: [ReviewEdit]?

    private var alreadySilentIDs: Set<UUID> {
        guard let plan else { return [] }
        if let cachedAlreadySilentIDs { return cachedAlreadySilentIDs }
        let ids = Set(plan.edits.lazy.filter { $0.proposal != nil && plan.silenceCoverage($0) >= 0.9 }.map(\.id))
        cachedAlreadySilentIDs = ids
        return ids
    }

    var alreadySilentCount: Int { alreadySilentIDs.count }

    /// True when Remove Silence already mutes at least 90% of this detected edit (it's hidden by default).
    func isAlreadySilent(_ e: ReviewEdit) -> Bool { alreadySilentIDs.contains(e.id) }

    /// Names the applied content edit that removes this short edit's audio and gives its start time.
    func coveredNote(_ e: ReviewEdit) -> String? {
        guard let c = plan?.coveringContentEdit(of: e) else { return nil }
        return "covered by the \(c.kind.title.lowercased()) at \(Self.clock(displayTime(seconds(c.startFrame)), tenths: true))"
    }

    var visibleEdits: [ReviewEdit] {
        // Read the inputs before using the cache so observers still track changes to them.
        let plan = plan
        let kindFilter = kindFilter, showDisabled = showDisabled, showAlreadySilent = showAlreadySilent
        let selectedEditID = selectedEditID, hideReviewed = hideReviewed
        if let cachedVisibleEdits { return cachedVisibleEdits }
        let silentIDs = showAlreadySilent ? [] : alreadySilentIDs
        let edits = (plan?.edits ?? []).filter {
            $0.id == selectedEditID
                || (kindFilter.contains($0.kind) && (showDisabled || $0.isEnabled) && !silentIDs.contains($0.id)
                    && (!hideReviewed || $0.decision == nil))
        }
        // Keep edits in time order. Rows mark edits that need a listen.
        .sorted { $0.startFrame < $1.startFrame }
        cachedVisibleEdits = edits
        return edits
    }

    /// The edit's type chip is on, or the edit is selected and stays in view dimmed.
    func showsEdit(_ e: ReviewEdit) -> Bool { kindFilter.contains(e.kind) || e.id == selectedEditID }

    /// The edit passes the type chips, Show Skipped, the already-silent filter and Hide Reviewed.
    /// Checks these filters independently of the selected edit's exception in `visibleEdits`.
    func passesFilters(_ e: ReviewEdit) -> Bool {
        kindFilter.contains(e.kind) && (showDisabled || e.isEnabled)
            && (showAlreadySilent || !alreadySilentIDs.contains(e.id))
            && (!hideReviewed || e.decision == nil)
    }

    /// Both counts follow the type chips and the already-silent filter. Show Skipped affects only
    /// the undecided count, so rejected edits still count as reviewed.
    var listReviewProgress: (reviewed: Int, left: Int) {
        let kinds = kindFilter, showDisabled = showDisabled
        let silentIDs = showAlreadySilent ? [] : alreadySilentIDs
        var reviewed = 0, left = 0
        for e in plan?.edits ?? [] where kinds.contains(e.kind) && !silentIDs.contains(e.id) {
            if e.decision != nil { reviewed += 1 } else if showDisabled || e.isEnabled { left += 1 }
        }
        return (reviewed, left)
    }

    var selectedEdit: ReviewEdit? { plan?.edits.first { $0.id == selectedEditID } }

    /// The footer names what the pointer is doing (a drag, then the type of the edit it lands on),
    /// or what a pass found in the selection.
    var pointerCaption: String? {
        if let ghost = moveGhost {
            // A drag past the start lands at 0, so the length shrinks with it.
            let shift = max(0, -min(ghost.start, ghost.end))
            return Self.selectionCaption(from: ghost.start + shift, to: ghost.end + shift, verb: "moving")
        }
        if let scopedResult, scopedResult.scope == passScope { return scopedResult.message }
        if let sel = rangeSelection {
            let start = displayTime(min(sel.start, sel.end))
            let end = displayTime(max(sel.start, sel.end))
            guard abs(end - start) > 0.02 else { return nil }
            return Self.selectionCaption(from: start, to: end, verb: "selecting")
        }
        return selectedEdit?.kind.title
    }

    /// "selecting 3:34-3:43, 9 seconds". Times are on the timeline the ruler is showing.
    static func selectionCaption(from start: Double, to end: Double, verb: String) -> String {
        let a = min(start, end), b = max(start, end)
        return "\(verb) \(clock(a))-\(clock(b)), \(durationPhrase(b - a))"
    }

    /// A whole number of seconds when the span is that close, otherwise one decimal.
    static func durationPhrase(_ seconds: Double) -> String {
        let whole = Int(seconds.rounded())
        if seconds >= 0.95, abs(seconds - Double(whole)) < 0.05 {
            return "\(whole) second\(whole == 1 ? "" : "s")"
        }
        return String(format: "%.1f seconds", seconds)
    }

    var summary: String {
        guard let plan else { return "" }
        var parts = ["Raw \(Self.clock(duration)) → edited \(Self.clock(editedDuration))"]
        if let lastAction { parts.append(lastAction) }
        if !plan.chapters.isEmpty {
            let accepted = plan.chapters.filter { $0.status == .accepted }.count
            let pending = plan.chapters.filter { $0.status == .pending }.count
            parts.append("\(accepted) chapters" + (pending > 0 ? " (\(pending) to review)" : ""))
        }
        if !plan.silenceMutes.isEmpty { parts.append("\(plan.silenceMutes.count) silences") }
        if !plan.tightenCuts.isEmpty { parts.append("\(plan.tightenCuts.count) pauses tightened") }
        if !plan.tightenOverrides.isEmpty {
            let kept = plan.tightenOverrides.count
            parts.append("\(kept) pause\(kept == 1 ? "" : "s") kept")
        }
        if exportTightensPauses { parts.append("Pauses will be tightened on export (Settings → Auto Edit)") }
        let fillers = plan.edits.filter { $0.kind == .filler }
        if !fillers.isEmpty { parts.append("\(fillers.filter(\.isEnabled).count)/\(fillers.count) fillers removed") }
        let covered = plan.coveredEditIDs
        for kind in [ReviewEdit.Kind.falseStart, .repeatPhrase, .flaggedWord, .restart, .editCue, .contentTrim] {
            let found = plan.edits.filter { $0.kind == kind && $0.proposal != nil }
            if !found.isEmpty {
                parts.append(kind == .flaggedWord
                             ? "\(found.count) flagged word\(found.count == 1 ? "" : "s") (\(found.filter { $0.decision == nil && !covered.contains($0.id) }.count) to review)"
                             : "\(found.filter(\.isEnabled).count)/\(found.count) \(kind.plural.lowercased()) removed")
            }
        }
        let manual = plan.edits.filter { $0.kind == .manual }
        if !manual.isEmpty { parts.append("\(manual.count) manual") }
        let counts = reviewCounts
        let decided = (counts["positive"] ?? 0) + (counts["negative"] ?? 0)
        if decided > 0 { parts.append("\(decided) review decisions saved") }
        return parts.joined(separator: " · ")
    }

    /// Whether Tighten on export is enabled and the current inputs or cuts differ from the last pass.
    var exportTightensPauses: Bool {
        guard let tighten = exportTightenSettings, let plan else { return false }
        return lastTighten != TightenInputs(plan, settings: tighten)
    }

    var exportTightenSettings: AutoEditSettings? {
        settings.tightenOnExport ? settings.settings : nil
    }

    static func clock(_ seconds: Double, tenths: Bool = false) -> String {
        ViewportMath.clock(seconds, tenths: tenths)
    }

    func seconds(_ frame: Int64) -> Double { Double(frame) / rate }
    func frame(_ seconds: Double) -> Int64 { Int64((seconds * rate).rounded()) }

    // MARK: Import

    /// `restore`: nil = ask if a saved edit exists, true = restore it, false = start fresh.
    func importTracks(_ urls: [URL], restore: Bool? = nil, holdsBackgroundTranscript: Bool = false,
                      didRestore: (@MainActor @Sendable (MultitrackEditorModel) -> Void)? = nil) {
        guard !isBusy, urls.count == 2 else { return }
        cancelNotesAttachment()
        stop()
        trackURLs = urls
        status = .busy("Importing tracks…")
        playbackError = nil
        reviewSaveError = nil
        plan = nil
        selectedEditID = nil
        rangeSelection = nil
        sectionMarkStart = nil
        selectedSilence = nil
        selectedAudible = nil
        selectedTightenCut = nil
        selectedTightenOverrideID = nil
        tightenActive = false
        lastTighten = nil
        exported = false
        reviewLogURL = nil
        savedContent = nil
        savedContentChanged = nil
        deferredMetadataUndo = nil
        pendingMetadataReturn = nil
        restoredChapterArtKnown = true
        transcript = nil
        transcriptTask?.cancel()
        transcriptTask = nil
        backgroundTranscribing = false
        autoFlagged = false
        defersAutomaticFlagging = false
        scopedFlagIDs.removeAll()
        selectedChapterID = nil
        chapterFindProgress = nil
        chapterFindStarted = nil
        notes = nil
        notesError = nil
        cancelSpokenOptions()
        editedTranscriptCache = nil
        lastMatchKey = nil
        let settings = settings.settings
        let reviewsFolder = reviewsFolder
        let detachesOnClose = detachesOnClose
        Task.detached(priority: .userInitiated) {
            do {
                let session = try AutoEditSession(tracks: urls)
                var plan = try session.load(settings: settings)
                let player = try EditPlayer(session: session)
                let saved = Self.savedEdit(for: plan.sources, in: reviewsFolder)
                let resume = await MainActor.run { () -> Bool in
                    guard let saved else { return false }
                    if let restore { return restore }
                    guard saved.log.userWork > 0 || !saved.log.records.isEmpty || !(saved.log.chapters ?? []).isEmpty
                            || !(saved.log.moves ?? []).isEmpty || !(saved.log.gaps ?? []).isEmpty
                            || saved.log.silenceApplied == true || saved.log.tightenApplied == true
                            || !(saved.log.tightenOverrides ?? []).isEmpty
                            || saved.log.notes != nil
                            || (saved.log.trackOffsetDB ?? []).contains(where: { $0 != 0 })
                            || (saved.log.trackShiftFrames ?? []).contains(where: { $0 != 0 }) else { return false }
                    return Self.askToContinue(saved.log)
                }
                let reviewToBackUp = !resume && restore == nil ? saved?.url : nil
                if let saved, resume {
                    plan = try session.restore(saved.log, levelTracks: settings.levelTracks)
                } else if !detachesOnClose, let reviewToBackUp {
                    Self.setAside(reviewToBackUp)
                }
                // Legacy reviews without either Tighten field used an implicit Tighten pass.
                let tightened = resume && (saved?.log.tightenApplied ?? (saved?.log.tightenCuts?.isEmpty != true))
                let loadedPlan = plan
                await MainActor.run {
                    if self.isClosed { return }   // closed while the tracks loaded
                    if detachesOnClose, let reviewToBackUp {
                        Self.setAside(reviewToBackUp)
                    }
                    self.session = session
                    self.player = player
                    self.tightenActive = tightened
                    if resume && detachesOnClose, let saved { self.exported = saved.log.exported }
                    self.setPlan(loadedPlan, undoable: false)
                    if tightened { self.markTightened() }
                    if resume {
                        self.reviewLogURL = saved?.url
                        self.restoredChapterArtKnown = saved?.log.chapterArtSaved == true
                        self.notes = saved?.log.notes
                        self.savedContent = SavedContent(plan: loadedPlan, notesSHA256: saved?.log.notes?.sha256,
                                                         tightenActive: tightened)
                        self.savedContentChanged = saved.map { $0.log.changed ?? $0.log.updated }
                        self.makeShortTitles()
                        self.lastAction = "Continued your saved edit"
                        if let v = saved?.log.view {
                            self.viewDuration = max(0.5, min(v.duration, max(1, self.displayDuration)))
                            self.viewStart = max(0, min(v.start, max(0, self.displayDuration - self.viewDuration)))
                            self.playhead = min(max(0, v.playhead), self.duration)
                            self.selectedEditID = v.selectedEdit.flatMap { id in loadedPlan.edits.contains { $0.id == id } ? id : nil }
                            self.restoredView = true
                        } else {
                            self.selectedEditID = self.visibleEdits.first?.id
                        }
                    }
                    if !self.restoredView {
                        self.viewStart = 0
                        self.viewDuration = min(60, self.duration)
                        self.playhead = 0
                    }
                    self.status = .ready
                    self.undoManager?.removeAllActions()
                    if resume { didRestore?(self) }
                    if !holdsBackgroundTranscript { self.startBackgroundTranscript() }
                }
            } catch {
                await MainActor.run { self.status = .failed("\(error)") }
            }
        }
    }

    // MARK: Plan changes (all go through here for undo + playback)

    private func setPlan(_ new: EditPlan, undoable: Bool = true, actionName: String? = nil, undoOrigin: EditPlan? = nil) {
        if undoable, let old = undoOrigin ?? plan {
            let oldTighten = tightenActive
            // Restoring a pause refreshes this after the snapshot is taken.
            let oldSnapshot = lastTighten
            undoManager?.registerUndo(withTarget: self) { target in
                target.restore(old, tightenActive: oldTighten, lastTighten: oldSnapshot)
            }
            if let actionName { undoManager?.setActionName(actionName) }
        }
        scopedResult = nil
        updatePlaybackPlan(new)
        scheduleReviewSave()
        scheduleTopicMatch()
    }

    private func updatePlaybackPlan(_ new: EditPlan) {
        let old = plan
        var stoppedPreview = false
        if previewingPlan || acrossCutTask != nil {
            let preservesPreview = old.map {
                $0.gaps == new.gaps && $0.hasSamePlayback(as: new) && previewEditIsUnchanged(from: $0, to: new)
            } ?? false
            if !preservesPreview {
                stop()
                stoppedPreview = true
            }
        }
        if let position = playheadOutput {
            let gapChanged = old?.gaps != new.gaps && old?.gapSegment(atOutput: position.frame) != nil
            if stoppedPreview || old?.segments != new.segments || gapChanged {
                if position.source == playhead, let old,
                   let output = new.outputFrame(inUnmovedGapAt: position.frame, in: old) {
                    playheadOutput = (output, position.source)
                } else {
                    playheadOutput = nil
                }
            }
        }
        plan = new
        if !previewingPlan { player?.update(new) }
    }

    private func previewEditIsUnchanged(from old: EditPlan, to new: EditPlan) -> Bool {
        guard previewingPlan, case .edit(let id, _) = playbackAudition else { return true }
        guard let before = old.edits.first(where: { $0.id == id }),
              let after = new.edits.first(where: { $0.id == id }) else { return false }
        return Self.hasSamePreviewEdit(before, as: after)
    }

    static func hasSamePreviewEdit(_ a: ReviewEdit, as b: ReviewEdit) -> Bool {
        a.startFrame == b.startFrame && a.endFrame == b.endFrame && a.fadeFrames == b.fadeFrames
            && a.scope == b.scope && a.isEnabled == b.isEnabled && a.isDetectedClick == b.isDetectedClick
            && contentKinds.contains(a.kind) == contentKinds.contains(b.kind)
    }

    /// A pass is running off the main actor. It will install the plan it started from.
    @ObservationIgnored private var passRunning = false
    /// Undo or Redo ran while that pass was running. The pass result is then dropped, because
    /// installing it would put back what the Undo took away.
    @ObservationIgnored private var restoredDuringPass = false

    private func restore(_ old: EditPlan, tightenActive: Bool, lastTighten: TightenInputs?) {
        if passRunning { restoredDuringPass = true }
        // Undo changes the plan the results card describes, so the card closes first.
        dismissAutoEditOverlay()
        dismissChapterFindOverlay()
        let current = plan
        let currentTighten = self.tightenActive
        let currentSnapshot = self.lastTighten
        self.tightenActive = tightenActive
        self.lastTighten = lastTighten
        scopedResult = nil
        updatePlaybackPlan(old)
        // A selected audible section holds frames of the plan it was made on. It stays only while
        // the installed plan has exactly that section on that track.
        if let sel = selectedAudible {
            let section = old.audibleSection(track: sel.track, at: sel.startFrame)
            if section?.lowerBound != sel.startFrame || section?.upperBound != sel.endFrame {
                selectedAudible = nil
            }
        }
        scheduleReviewSave()
        scheduleTopicMatch()
        if let current {
            undoManager?.registerUndo(withTarget: self) {
                $0.restore(current, tightenActive: currentTighten, lastTighten: currentSnapshot)
            }
        }
    }

    /// Relink nested edits and update the timeline, keeping existing Tighten cuts.
    func editsChanged(_ new: EditPlan, actionName: String, changedEditID: UUID? = nil) {
        var p = new
        // A drag's undo snapshot can predate a Content pass that rechecked other edits.
        if let id = changedEditID,
           let old = plan?.edits.first(where: { $0.id == id }),
           let i = p.edits.firstIndex(where: { $0.id == id }),
           old.startFrame != p.edits[i].startFrame || old.endFrame != p.edits[i].endFrame || old.scope != p.edits[i].scope {
            p.edits[i].clearJoinWarnings()
        }
        p.promotingMutesOverMutedTracks()   // a mute over a span the other track mutes is a cut
        p.linkFlaggedWords()   // a flag inside a false start or repeat stays tied to it
        p.linkContentEdits()   // short edits inside a long restart or content trim say so
        p.updateSegments()
        setPlan(p, actionName: actionName)
    }

    // MARK: Passes

    /// What a detection pass may change: the selected range and track. Nil without a selection.
    var passScope: PassScope? {
        guard let sel = rangeSelection else { return nil }
        let start = frame(sel.start)
        return PassScope(frames: start..<max(start, frame(sel.end)), track: sel.track)
    }

    /// The menu item and undo step of a detection pass. `whole` is the menu's wording without a selection.
    func passTitle(_ name: String, whole: String? = nil) -> String {
        passScope == nil ? (whole ?? name) : "\(name) in Selection"
    }

    /// Ends "found" in a pass's message when it covered only the selection.
    static func place(_ scope: PassScope?) -> String { scope == nil ? "" : " in selection" }

    func run(_ label: String, actionName: String, autoEdit start: AutoEditRun.Start? = nil,
             chapterFind: Bool = false,
             scope: PassScope? = nil,
             _ work: @escaping @Sendable (AutoEditSession, EditPlan) async throws -> EditPlan,
             after: @escaping @MainActor (MultitrackEditorModel) -> Void = { _ in }) {
        runReportingDetections(label, actionName: actionName, autoEdit: start, chapterFind: chapterFind, scope: scope) { session, plan in
            (try await work(session, plan), [])
        } after: { model, _ in after(model) }
    }

    /// Runs a pass with its original proposals available for reporting after the scoped merge.
    func runReportingDetections(_ label: String, actionName: String, autoEdit start: AutoEditRun.Start? = nil,
                                chapterFind: Bool = false, scope: PassScope? = nil,
                                _ work: @escaping @Sendable (AutoEditSession, EditPlan) async throws -> (EditPlan, [ReviewEdit]),
                                after: @escaping @MainActor (MultitrackEditorModel, [ReviewEdit]) -> Void) {
        // Another pass would replace the plan under a running pass or results card.
        guard !isBusy, autoEditRun == nil, chapterFindRun == nil else { return }
        endTouchDrag?()
        guard let session, var plan else { return }
        let levelsChanged = plan.settings.levelTracks != settings.settings.levelTracks
            || plan.settings.levelTargetDB != settings.settings.levelTargetDB
            || plan.settings.levelMaxBoostDB != settings.settings.levelMaxBoostDB
            || plan.settings.silenceThresholdDB != settings.settings.silenceThresholdDB
        plan.settings = settings.settings
        if levelsChanged { plan = session.relevel(plan) }
        if let start {
            autoEditStarted = Date()
            autoEditRun = AutoEditRun(phase: .working(.silence, fraction: nil), fillersSkipped: start.fillersSkipped)
        } else if chapterFind {
            chapterFindStarted = Date()
            chapterFindProgress = ChapterFindRun(phase: .working(label))
            showsShortcuts = false
            if chapterReviewStyle == .sidebar {
                inspectorTab = .chapters
                chapterInspectorRevealRevision &+= 1
            }
        }
        let input = plan
        runPass(label, actionName: actionName, scope: scope, work: { try await work(session, input) }, apply: { current, result in
            // Gain undo and redo can change the offsets while the pass runs.
            var result = result.0
            result.trackOffsetDB = current.trackOffsetDB
            result.adoptShift(from: current)
            return result
        }, after: { model, result in after(model, result.1) })
    }

    private func runPass<Result: Sendable>(
        _ label: String, actionName: String, scope: PassScope? = nil,
        work: @escaping @Sendable () async throws -> Result,
        apply: @escaping @MainActor (EditPlan, Result) -> EditPlan,
        after: @escaping @MainActor (MultitrackEditorModel, Result) -> Void
    ) {
        endTouchDrag?()
        defersAutomaticFlagging = scope != nil
        status = .busy(label)
        passRunning = true
        restoredDuringPass = false
        let started = Date()
        let job = tracksBackgroundWork ? backgroundWork.beginUncancellable(label) : nil
        Task.detached(priority: .userInitiated) {
            do {
                let result = try await work()
                await MainActor.run {
                    // The job ends after the result, `after` or the Undo cleanup has run.
                    defer { if let job { self.backgroundWork.end(job) } }
                    if self.dropPassForUndo(actionName, scope: scope) { return }
                    if let current = self.plan {
                        // Remove Silence, fillers and the rest: mutes now over a muted track become cuts.
                        var next = apply(current, result)
                        if let scope {
                            next = current.merging(next, in: scope)
                            if !self.autoFlagged {
                                let listed = Set(current.edits.map(\.id))
                                self.scopedFlagIDs.formUnion(next.edits.filter {
                                    $0.isDetectedFlag && !listed.contains($0.id)
                                }.map(\.id))
                            }
                        } else if next.promotingMutesOverMutedTracks() { next.updateSegments() }
                        self.setPlan(next, actionName: actionName)
                    }
                    self.status = .ready
                    self.lastAction = String(format: "%@ took %.1f s", actionName, Date().timeIntervalSince(started))
                    // Flag words before `after` snapshots the plan for the Auto Edit card.
                    // It covers the whole episode, so it does not follow a pass limited to the selection.
                    if scope == nil { self.autoFlagIfNeeded() }
                    after(self, result)
                    if let scope, let message = self.lastAction { self.scopedResult = (scope, message) }
                }
            } catch {
                await MainActor.run {
                    defer { if let job { self.backgroundWork.end(job, success: false) } }
                    if self.dropPassForUndo(actionName, scope: scope) { return }
                    let message = "\(error)"
                    self.status = .failed(message)
                    if var run = self.autoEditRun {
                        run.phase = .failed(message)
                        self.autoEditRun = run
                    }
                    if var run = self.chapterFindProgress, case .working = run.phase {
                        run.phase = .failed(message)
                        self.chapterFindProgress = run
                    }
                }
            }
        }
    }

    /// The pass is over. If the editor undid or redid while it ran, the Undo stands and the pass is
    /// dropped, whether it finished or failed. Returns true when it was dropped.
    private func dropPassForUndo(_ actionName: String, scope: PassScope?) -> Bool {
        passRunning = false
        if isClosed { return true }   // drop the result if the edit closed during the pass
        guard restoredDuringPass else { return false }
        restoredDuringPass = false
        status = .ready
        lastAction = "\(actionName) canceled by Undo"
        autoEditRun = nil
        autoEditStarted = nil
        chapterFindProgress = nil
        chapterFindStarted = nil
        if scope == nil { autoFlagIfNeeded() }
        return true
    }

    func removeSilence() {
        run("Removing silence…", actionName: "Remove Silence") { session, plan in session.removeSilence(plan) }
    }

    func clearSilence() {
        guard var p = plan else { return }
        p.silenceMutes = []
        selectedSilence = nil
        selectedAudible = nil
        editsChanged(p, actionName: "Clear Silence")
    }

    func tighten() {
        run("Tightening pauses…", actionName: "Tighten") { session, plan in session.tighten(plan) } after: { $0.markTightened() }
    }

    func clearTighten() {
        guard var p = plan else { return }
        p.tightenCuts = []
        p.updateSegments()
        selectedTightenCut = nil
        setPlan(p, actionName: "Clear Tighten")
        tightenActive = false
    }

    /// Put one tightened pause back and remember it, so a later Tighten leaves it alone.
    /// Other tighten cuts stay. One undo step.
    func restoreTightenCut(_ cut: Cut) {
        guard !isBusy, var p = plan, let i = p.tightenCuts.firstIndex(of: cut) else { return }
        p.tightenCuts.remove(at: i)
        let kept = TightenOverride(startFrame: cut.startFrame, endFrame: cut.endFrame)
        p.tightenOverrides.append(kept)
        p.updateSegments()
        setPlan(p, actionName: "Restore Pause")
        selectedTightenOverrideID = kept.id
        refreshTightenSnapshot()
    }

    func restoreSelectedTightenCut() {
        guard let cut = selectedTightenCut else { return }
        restoreTightenCut(cut)
    }

    /// Forget one kept pause. The audio stays until the next Tighten, which may cut it again.
    func removeTightenOverride(_ id: UUID) {
        guard !isBusy, var p = plan, p.tightenOverrides.contains(where: { $0.id == id }) else { return }
        p.tightenOverrides.removeAll { $0.id == id }
        p.updateSegments()
        setPlan(p, actionName: "Remove Kept Pause")
        if selectedTightenOverrideID == id { selectedTightenOverrideID = nil }
        refreshTightenSnapshot()
    }

    /// Forget every kept pause. Active cuts stay until the next Tighten.
    func clearTightenOverrides() {
        guard !isBusy, var p = plan, !p.tightenOverrides.isEmpty else { return }
        p.tightenOverrides = []
        p.updateSegments()
        setPlan(p, actionName: "Clear Kept Pauses")
        selectedTightenOverrideID = nil
        refreshTightenSnapshot()
    }

    /// The export banner compares the plan to the last Tighten. Restoring or releasing
    /// a pause does not change what a new pass would detect, so the snapshot moves with it.
    private func refreshTightenSnapshot() {
        guard tightenActive, let plan else { return }
        lastTighten = TightenInputs(plan, settings: plan.settings)
    }

    /// Record the inputs and cuts after Tighten runs or a tightened review opens.
    private func markTightened() {
        tightenActive = true
        lastTighten = plan.map { TightenInputs($0, settings: $0.settings) }
    }

    func detectFillers() {
        guard !isBusy else { return }
        guard let modelURL = AutoEditModelStore.shared.currentURL else {
            status = .failed("Install a filler model in Settings → Auto Edit.")
            return
        }
        let scope = passScope
        run("Finding fillers…", actionName: passTitle("Remove Fillers"), scope: scope) { session, plan in
            let model = try FillerModel(bundle: modelURL)
            return try session.detectFillers(plan, model: model, forScopedMerge: scope != nil)
        } after: { model in
            model.kindFilter.insert(.filler)
            model.selectFirstVisibleEditIfNeeded(kinds: [.filler], in: scope)
        }
    }

    /// The wand: remove silence → remove fillers → every Find pass → tighten, in one undo step.
    /// Only what is already confident is applied (silence, fillers, Tighten, clear repeats).
    /// False starts, content and flagged words are listed for review.
    /// `fillerModelURL` defaults to the installed model. Tests pass nil to skip fillers.
    func autoEditAll(fillerModelURL: URL? = AutoEditModelStore.shared.currentURL) {
        let modelURL = fillerModelURL
        let content = contentPass.anythingOn ? contentPass.options : nil
        let flagging = flaggedWords.hasAnything ? (terms: flaggedWords.activeTerms, swears: flaggedWords.flagsSwearWords) : nil
        autoEditFindKinds = [.falseStart, .repeatPhrase] + (content == nil ? [] : Self.contentKinds) + (flagging == nil ? [] : [.flaggedWord])
        autoEditPriorEnabled = Set((plan?.edits ?? []).filter { $0.proposal != nil && $0.isEnabled }.map(Self.findKey))
        run("Auto editing…", actionName: "Auto Edit", autoEdit: AutoEditRun.Start(fillersSkipped: modelURL == nil)) { session, plan in
            await self.noteAutoEditStage(.silence)
            var p = session.removeSilence(plan)
            if let modelURL {
                await self.noteAutoEditStage(.fillers)
                p = try session.detectFillers(p, model: FillerModel(bundle: modelURL), progress: { fraction in
                    Task { @MainActor in self.noteAutoEditFraction(.fillers, fraction) }
                })
            }
            await self.noteAutoEditStage(.find)
            do {
                let t = try await self.ensureTranscript(session: session, sources: p.sources)
                p = Self.findAll(session: session, p, transcript: t, content: content, flagging: flagging)
                Self.settleRestarts(&p, keeping: plan.edits, deleted: plan.deletedEdits)
            } catch {
                // No speech, no Find. Silence, fillers and Tighten still go ahead.
                await self.noteAutoEditFindFailure("\(error)")
            }
            await self.noteAutoEditStage(.tighten)
            return session.tighten(p)
        } after: { model in
            model.markTightened()
            model.kindFilter.insert(.filler)
            model.kindFilter.formUnion([.falseStart, .repeatPhrase] + (content == nil ? [] : Self.contentKinds))
            if flagging != nil { model.kindFilter.insert(.flaggedWord) }
            model.selectFirstVisibleEditIfNeeded(kinds: [.filler] + model.autoEditFindKinds)
            model.finishAutoEditOverlay()
        }
    }

    /// A detected edit is the same suggestion when the detector proposed the same span, even if the editor
    /// has since moved its edges.
    nonisolated private static func findKey(_ e: ReviewEdit) -> String {
        let start = e.proposal?.startFrame ?? e.startFrame, end = e.proposal?.endFrame ?? e.endFrame
        // The same span can be suggested on either host's track.
        let track = e.proposal?.flags.first { $0.hasPrefix("track") } ?? ""
        // The detector's own kind: the Type picker can retag the edit without changing what was suggested.
        return "\(e.proposal?.kind ?? e.kind.rawValue):\(start):\(end):\(track)"
    }

    /// A false start or repeat the restart detector suggested, whatever the editor has retagged it as.
    nonisolated private static func isRestartSuggestion(_ e: ReviewEdit) -> Bool {
        guard let proposal = e.proposal, proposal.modelID == RestartDetector.modelID else { return false }
        return proposal.kind == ReviewEdit.Kind.falseStart.rawValue || proposal.kind == ReviewEdit.Kind.repeatPhrase.rawValue
    }

    /// The editor has a verdict on it, retagged it, or moved its edges.
    nonisolated private static func isTouched(_ e: ReviewEdit) -> Bool {
        guard let proposal = e.proposal else { return false }
        return e.decision != nil || e.kind.rawValue != proposal.kind
            || e.startFrame != proposal.startFrame || e.endFrame != proposal.endFrame
    }

    /// After the restart detectors ran again: put back the verdicts the editor already gave the same
    /// spans, and switch on the clear repeats nobody has judged. False starts stay off for review.
    nonisolated static func settleRestarts(_ p: inout EditPlan, keeping old: [ReviewEdit], deleted: [ReviewEdit] = []) {
        let touched = Dictionary(old.filter { isRestartSuggestion($0) && isTouched($0) }
                                    .map { (findKey($0), $0) }, uniquingKeysWith: { first, _ in first })
        // A suggestion the editor deleted stays deleted: the detector forgets those, so put them back.
        let gone = Dictionary(deleted.filter { isRestartSuggestion($0) }
                                 .map { (findKey($0), $0) }, uniquingKeysWith: { first, _ in first })
        if !gone.isEmpty {
            p.edits.removeAll { isRestartSuggestion($0) && gone[findKey($0)] != nil }
            // A retagged deletion is still on the list: add only what is missing.
            p.deletedEdits += gone.values.filter { record in !p.deletedEdits.contains { $0.id == record.id } }
        }
        // The detector leaves an edit alone when the editor retagged it to another kind; it is still in the plan.
        let present = Set(p.edits.map(\.id))
        var settled: [ReviewEdit] = []
        for var e in p.edits {
            if isRestartSuggestion(e) {
                if let before = touched[findKey(e)] {
                    if before.id != e.id && present.contains(before.id) { continue }   // drop the fresh copy
                    e = before   // keeps the verdict, a retag and any moved edges
                } else if e.kind == .repeatPhrase, e.confident, e.decision == nil {
                    e.isEnabled = true
                }
            }
            settled.append(e)
        }
        p.edits = settled
        // Nesting notes were written for the fresh suggestions; write them for what is left.
        p.linkFlaggedWords()
        p.linkContentEdits()
        p.updateSegments()
    }

    private func noteAutoEditFindFailure(_ message: String) {
        guard var run = autoEditRun else { return }
        run.findFailure = message
        autoEditRun = run
    }

    /// Move the Auto Edit card to a pass. Ignored once the card is gone or already showing results.
    func noteAutoEditStage(_ stage: AutoEditRun.Stage) {
        guard var run = autoEditRun, case .working = run.phase else { return }
        run.phase = .working(stage, fraction: nil)
        autoEditRun = run
    }

    /// Remove Fillers reports 0...1. A late callback after Tighten has started is dropped.
    /// Callbacks can arrive out of order, so a pass keeps its largest value.
    func noteAutoEditFraction(_ stage: AutoEditRun.Stage, _ fraction: Double) {
        guard var run = autoEditRun, case .working(let current, let shown) = run.phase, current == stage else { return }
        run.phase = .working(stage, fraction: max(shown ?? 0, min(1, max(0, fraction))))
        autoEditRun = run
    }

    /// Fill the card with the counts the footer is about to show, and keep it up.
    private func finishAutoEditOverlay() {
        guard var run = autoEditRun else { return }
        guard let plan else {
            run.phase = .failed("Auto Edit stopped before it could finish.")
            autoEditRun = run
            return
        }
        let elapsed = autoEditStarted.map { Date().timeIntervalSince($0) } ?? 0
        let fillers = plan.edits.filter { $0.kind == .filler }
        // Only the passes this run asked for, and only edits it switched on.
        let found = run.findFailure != nil ? [] : plan.edits.filter { autoEditFindKinds.contains($0.kind) && $0.proposal != nil }
        let prior = autoEditPriorEnabled
        let covered = plan.coveredEditIDs
        let report = AutoEditRun.Report.make(
            silenceCount: plan.silenceMutes.count,
            fillersRemoved: fillers.filter(\.isEnabled).count,
            fillersFound: fillers.count,
            pausesTightened: plan.tightenCuts.count,
            findApplied: found.filter { $0.isEnabled && !prior.contains(Self.findKey($0)) }.count,
            findToReview: found.filter { !$0.isEnabled && $0.decision == nil && !covered.contains($0.id) }.count,
            fillersToReview: fillers.filter { !$0.isEnabled && $0.decision == nil && !covered.contains($0.id) }.count,
            rawSeconds: duration,
            editedSeconds: editedDuration,
            elapsed: elapsed)
        lastAction = report.elapsedStat
        run.phase = .finished(report)
        autoEditRun = run
    }

    /// Close the card. Ignored while a pass is still running.
    func dismissAutoEditOverlay() {
        guard let run = autoEditRun else { return }
        if case .working = run.phase { return }
        autoEditRun = nil
        autoEditStarted = nil
    }

    /// Move Find Chapters from transcribing to scoring.
    private func noteChapterFindLabel(_ label: String) {
        guard var run = chapterFindProgress, case .working(let current) = run.phase, current != label else { return }
        run.phase = .working(label)
        chapterFindProgress = run
        if chapterReviewStyle == .sidebar { status = .busy(label) }
    }

    /// Record the result in the chapter review interface.
    private func finishChapterFind(pendingCount: Int, message: String) {
        guard var run = chapterFindProgress else { return }
        guard plan != nil else {
            run.phase = .failed("Find Chapters stopped before it could finish.")
            chapterFindProgress = run
            return
        }
        let elapsed = chapterFindStarted.map { Date().timeIntervalSince($0) } ?? 0
        run.phase = .finished(ChapterFindRun.Report.make(pendingCount: pendingCount, message: message, elapsed: elapsed))
        chapterFindProgress = run
    }

    /// Close the Find Chapters card. Ignored while the transcript or chapter model is still running.
    func dismissChapterFindOverlay() {
        guard let run = chapterFindProgress else { return }
        if case .working = run.phase { return }
        chapterFindProgress = nil
        chapterFindStarted = nil
    }

    /// Applied edits in the Clean Up menu (silence, fillers, tighten), for its toolbar label.
    var cleanUpCount: Int {
        guard let plan else { return 0 }
        return plan.silenceMutes.count + plan.edits.filter { $0.kind == .filler }.count + plan.tightenCuts.count
    }

    /// Detected edits in the Find menu (false starts, repeats, flagged words, content), for its toolbar label.
    var findCount: Int {
        guard let plan else { return 0 }
        let transcriptKinds: [ReviewEdit.Kind] = [.falseStart, .repeatPhrase, .flaggedWord]
        return plan.edits.filter {
            (transcriptKinds.contains($0.kind) && $0.proposal != nil) || $0.isDetectedContent
        }.count
    }

    // MARK: False starts and repeats

    /// Suggest false starts or repeats (`kind`) from an on-device transcript of both
    /// tracks (Apple SpeechAnalyzer; no network). The transcript is made once per pair
    /// of tracks (about a minute for an episode) and kept in Application Support.
    /// Re-running replaces only that kind's suggestions; confident repeats start applied.
    func detectRestarts(_ kind: ReviewEdit.Kind) {
        guard let plan, kind == .falseStart || kind == .repeatPhrase else { return }
        let scope = passScope
        let label = transcriptLabel("Finding \(kind.plural.lowercased())…", sources: plan.sources)
        runReportingDetections(label, actionName: passTitle(kind == .falseStart ? "Find False Starts" : "Find Repeats"), scope: scope) { session, plan in
            let t = try await self.ensureTranscript(session: session, sources: plan.sources)
            var fresh: [ReviewEdit] = []
            let result = session.detectRestarts(plan, transcript: t, kinds: [kind]) { fresh = $0 }
            return (result, fresh)
        } after: { model, fresh in
            model.kindFilter.insert(kind)
            let found = model.detections(in: scope, matching: fresh) { $0.kind == kind && $0.proposal != nil }
            if found.isEmpty { model.lastAction = "No \(kind.plural.lowercased()) found\(Self.place(scope))" }
            model.selectFirstVisibleEditIfNeeded(kinds: [kind], in: scope)
        }
    }

    /// Find menu ▸ Run All: False Starts, Repeats, Content and (when the list has words) Flagged
    /// Words in one run, from a single transcript, as one undo step. Content and Flagged Words
    /// are skipped quietly when nothing is switched on for them, so the rest still run.
    func detectAllFindPasses() {
        guard let plan else { return }
        let scope = passScope
        let content = contentPass.anythingOn ? contentPass.options : nil
        let flagging = flaggedWords.hasAnything ? (terms: flaggedWords.activeTerms, swears: flaggedWords.flagsSwearWords) : nil
        let label = transcriptLabel("Finding false starts, repeats and more…", sources: plan.sources)
        runReportingDetections(label, actionName: passTitle("Find All"), scope: scope) { session, plan in
            let t = try await self.ensureTranscript(session: session, sources: plan.sources)
            var fresh: [ReviewEdit] = []
            let result = Self.findAll(session: session, plan, transcript: t, content: content, flagging: flagging) { fresh += $0 }
            return (result, fresh)
        } after: { model, fresh in
            model.kindFilter.formUnion([.falseStart, .repeatPhrase] + (content == nil ? [] : Self.contentKinds))
            if flagging != nil { model.kindFilter.insert(.flaggedWord) }
            let found = scope.map { model.plan?.matchingDetections(fresh, in: $0).count ?? 0 } ?? model.findCount
            model.lastAction = (found == 0 ? "Nothing found" : "\(found) found") + Self.place(scope)
            model.selectFirstVisibleEditIfNeeded(kinds: [.falseStart, .repeatPhrase] + (content == nil ? [] : Self.contentKinds)
                                                 + (flagging == nil ? [] : [.flaggedWord]), in: scope)
        }
    }

    /// False starts, repeats, content and flagged words from one transcript. Find ▸ Run All and Auto Edit share it.
    /// Every suggestion starts off; Auto Edit switches on the clear repeats afterwards. Runs off the main actor.
    nonisolated private static func findAll(session: AutoEditSession, _ plan: EditPlan, transcript t: Transcript,
                                            content: ContentPassOptions?,
                                            flagging: (terms: [FlaggedTerm], swears: Bool)?,
                                            reporting: ([ReviewEdit]) -> Void = { _ in }) -> EditPlan {
        var p = session.detectRestarts(plan, transcript: t, kinds: [.falseStart, .repeatPhrase], reporting: reporting)
        if let content { p = session.detectContent(p, transcript: t, options: content, reporting: reporting) }
        if let flagging {
            p = p.applyingFlaggedWords(transcript: t, terms: flagging.terms, swearWords: flagging.swears, reporting: reporting)
        }
        p.linkContentEdits()   // flags added last can sit inside a content edit found earlier
        return p
    }

    /// Clear the detector's false starts or repeats (edits of that kind you added stay).
    func clearDetected(_ kind: ReviewEdit.Kind) {
        guard var p = plan else { return }
        p.edits.removeAll { $0.kind == kind && $0.proposal != nil }
        if let id = selectedEditID, !p.edits.contains(where: { $0.id == id }) { selectedEditID = nil }
        editsChanged(p, actionName: "Clear \(kind.plural)")
    }

    // MARK: Clicks

    /// Click edits the pass made that are still Pops (for the Find menu).
    var clickCount: Int { plan?.edits.filter { $0.isDetectedClick && $0.kind == .pop }.count ?? 0 }

    /// Find digital clicks in the audio and mute each on its own track as one undo step.
    /// Running again refreshes the pass's undecided Pop edits.
    /// The message gives the clicks this run found and how many it newly muted.
    func detectClicks() {
        guard autoEditRun == nil, chapterFindRun == nil, !isBusy, let session, let plan else { return }
        let scope = passScope
        runPass("Finding clicks…", actionName: passTitle("Find Clicks"), scope: scope, work: {
            // A delayed track's clicks are muted where they play.
            session.clickProposals(on: plan)
        }) { current, proposals in
            current.applyingClicks(proposals)
        } after: { model, proposals in
            model.kindFilter.insert(.pop)
            let found = proposals.filter { scope?.contains($0) ?? true }
            model.lastAction = found.isEmpty ? "No clicks found\(Self.place(scope))" : model.clickCounts(found, in: scope)
            model.selectFirstVisibleEditIfNeeded(kinds: [.pop], in: scope)
        }
    }

    /// How many clicks a run found, and how many of them it added as new mutes. A click
    /// already listed, skipped or deleted counts as found but not as newly muted.
    private func clickCounts(_ proposals: [ReviewEdit], in scope: PassScope?) -> String {
        let added = Set(proposals.map(\.id))
        let muted = plan?.edits.filter { added.contains($0.id) && $0.isEnabled }.count ?? 0
        return "\(proposals.count) click\(proposals.count == 1 ? "" : "s") found\(Self.place(scope)), \(muted) newly muted"
    }

    /// Clear the click pass's edits still listed as Pops.
    func clearClicks() {
        guard let p = plan?.clearingClicks() else { return }
        if let id = selectedEditID, !p.edits.contains(where: { $0.id == id }) { selectedEditID = nil }
        editsChanged(p, actionName: "Clear Clicks")
    }

    // MARK: Flagged words

    /// Flag words from the private Flagged Words list (Settings → Auto Edit) in the shared
    /// two-track transcript, for review. Flags start off: they never mute anything by
    /// themselves. Re-running keeps the flags (and your decisions) that come back.
    func detectFlaggedWords() {
        guard !isBusy, let plan else { return }
        let terms = flaggedWords.activeTerms, swears = flaggedWords.flagsSwearWords
        guard flaggedWords.hasAnything else {
            status = .failed("Add words to flag (or turn on common swear words) in Settings → Auto Edit → Flagged Words.")
            return
        }
        let scope = passScope
        let label = transcriptLabel("Finding flagged words…", sources: plan.sources)
        runReportingDetections(label, actionName: passTitle("Find Flagged Words"), scope: scope) { session, plan in
            let t = try await self.ensureTranscript(session: session, sources: plan.sources)
            var fresh: [ReviewEdit] = []
            let result = plan.applyingFlaggedWords(transcript: t, terms: terms, swearWords: swears) { fresh = $0 }
            return (result, fresh)
        } after: { model, fresh in
            // A run in a selection leaves the rest of the episode for the automatic run.
            if scope == nil { model.autoFlagged = true }
            model.afterFlagging(announceNone: true, in: scope, matching: fresh)
        }
    }

    /// Clear the detector's flagged words (ones you added stay).
    func clearFlaggedWords() {
        guard let p = plan?.clearingFlaggedWords() else { return }
        if let id = selectedEditID, !p.edits.contains(where: { $0.id == id }) { selectedEditID = nil }
        editsChanged(p, actionName: "Clear Flagged Words")
    }

    /// Run Flagged Words once by itself when the transcript is ready and the list has words
    /// (cheap; the user shouldn't have to remember). Waits for a running pass to finish.
    func autoFlagIfNeeded() {
        guard !autoFlagged, !defersAutomaticFlagging, !isBusy, let plan, let transcript else { return }
        guard flaggedWords.hasAnything else { return }
        autoFlagged = true
        let p = plan.applyingFlaggedWords(transcript: transcript, terms: flaggedWords.activeTerms,
                                          swearWords: flaggedWords.flagsSwearWords, preservesDecidedEdits: true,
                                          preservingEditIDs: scopedFlagIDs)
        scopedFlagIDs.removeAll()
        guard p.edits != plan.edits || p.deletedEdits != plan.deletedEdits else { return }
        setPlan(p, undoable: false)
        afterFlagging(announceNone: false)
    }

    /// A scoped pass counts the listed matches of its current proposals; a whole pass uses the plan.
    func detections(in scope: PassScope?, matching fresh: [ReviewEdit],
                    whole predicate: (ReviewEdit) -> Bool) -> [ReviewEdit] {
        guard let plan else { return [] }
        if let scope { return plan.matchingDetections(fresh, in: scope) }
        return plan.edits.filter(predicate)
    }

    private func afterFlagging(announceNone: Bool, in scope: PassScope? = nil, matching fresh: [ReviewEdit] = []) {
        kindFilter.insert(.flaggedWord)
        let found = detections(in: scope, matching: fresh) { $0.kind == .flaggedWord && $0.proposal != nil }
        if found.isEmpty {
            if announceNone { lastAction = "No flagged words found\(Self.place(scope))" }
        } else {
            let covered = plan?.coveredEditIDs ?? []
            let open = found.filter { $0.decision == nil && !covered.contains($0.id) }.count
            lastAction = "\(found.count) flagged word\(found.count == 1 ? "" : "s") found\(Self.place(scope))" + (open < found.count ? " (\(open) to review)" : "")
        }
    }

    /// Which listed term a flagged edit matches, recomputed for display from the local list
    /// and the transcript (never stored). Nil without a transcript or a match.
    func flaggedMatch(for e: ReviewEdit) -> (term: String, heard: String, exact: Bool, swear: Bool)? {
        guard e.kind == .flaggedWord, let t = transcript else { return nil }
        return FlaggedWordDetector.matchedTerm(for: e, rate: rate, transcript: t, terms: flaggedWords.activeTerms,
                                               swearWords: flaggedWords.flagsSwearWords)
    }

    #if os(iOS)
    static let transcribingLabel = "Transcribing both tracks on this iPad (about a minute)…"
    #else
    static let transcribingLabel = "Transcribing both tracks on this Mac (about a minute)…"
    #endif

    /// A transcript is in memory or saved for these sources (no transcription needed).
    func hasTranscript(_ sources: [SourceInfo]) -> Bool {
        transcript != nil || FileManager.default.fileExists(atPath: Self.transcriptURL(for: sources).path)
    }

    /// Off in tests: tracks don't start transcribing when they load.
    @ObservationIgnored var transcribesInBackground = true

    /// Keep the iPad awake and request background time during editor work. Off on the Mac.
    #if os(iOS)
    @ObservationIgnored var tracksBackgroundWork = true
    #else
    @ObservationIgnored var tracksBackgroundWork = false
    #endif
    @ObservationIgnored var backgroundWork: BackgroundWork = .shared

    /// Starts transcribing both tracks as soon as they load, so a pass that needs the
    /// transcript (false starts, repeats, chapters) usually finds it ready. Nothing waits
    /// on it unless such a pass is run.
    func startBackgroundTranscript() {
        guard transcribesInBackground, transcript == nil, transcriptTask == nil,
              let session, let sources = plan?.sources else { return }
        if let saved = Self.savedTranscript(for: sources) {
            transcript = saved
            scheduleTopicMatch()
            autoFlagIfNeeded()
            return
        }
        backgroundTranscribing = true
        let urls = session.urls
        let job = tracksBackgroundWork ? backgroundWork.beginUncancellable(Self.transcribingLabel) : nil
        let task = Task.detached(priority: .utility) {
            let t = try await SpeechTranscription.transcribe(audio: session.audio)
            Self.saveTranscript(t, for: sources)
            return t
        }
        transcriptTask = task
        Task { [weak self, work = backgroundWork] in
            let transcript = try? await task.value
            if let job { work.end(job, success: transcript != nil) }
            guard let self, self.trackURLs == urls else { return }   // other tracks were opened meanwhile
            self.backgroundTranscribing = false
            if let transcript {
                self.transcript = transcript
                self.scheduleTopicMatch()
                self.autoFlagIfNeeded()
            } else { self.transcriptTask = nil }
        }
    }

    /// The two-track word transcript (source seconds) that restarts, repeats and chapters
    /// share: from memory, else the saved copy, else the background transcription (waiting
    /// for it to finish), else transcribed now and saved.
    func ensureTranscript(session: AutoEditSession, sources: [SourceInfo]) async throws -> Transcript {
        if let transcript { return transcript }
        if let saved = Self.savedTranscript(for: sources) {
            transcript = saved
            return saved
        }
        if let task = transcriptTask, trackURLs == session.urls, let t = try? await task.value {
            transcript = t
            return t
        }
        let t = try await SpeechTranscription.transcribe(audio: session.audio)
        Self.saveTranscript(t, for: sources)
        if trackURLs == session.urls { transcript = t }   // not if other tracks were opened meanwhile
        return t
    }

    /// The busy label for a pass that needs the transcript.
    func transcriptLabel(_ working: String, sources: [SourceInfo]) -> String {
        if hasTranscript(sources) { return working }
        return transcriptTask != nil ? "Waiting for the transcription to finish (started when the tracks loaded)…" : Self.transcribingLabel
    }

    /// Application Support/AutoEdit/Transcripts: one word transcript per pair of sources.
    nonisolated static var transcriptsDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AutoEdit/Transcripts", isDirectory: true)
    }

    nonisolated static func transcriptURL(for sources: [SourceInfo]) -> URL {
        transcriptsDirectory.appendingPathComponent("transcript" + ReviewLog.fileName(for: sources).dropFirst("review".count))
    }

    nonisolated static func savedTranscript(for sources: [SourceInfo]) -> Transcript? {
        guard let data = try? Data(contentsOf: transcriptURL(for: sources)) else { return nil }
        return try? JSONDecoder().decode(Transcript.self, from: data)
    }

    nonisolated static func saveTranscript(_ t: Transcript, for sources: [SourceInfo]) {
        try? FileManager.default.createDirectory(at: transcriptsDirectory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(t).write(to: transcriptURL(for: sources), options: .atomic)
    }

    func clearEdits(of kind: ReviewEdit.Kind) {
        guard var p = plan else { return }
        p.edits.removeAll { $0.kind == kind }
        if let id = selectedEditID, !p.edits.contains(where: { $0.id == id }) { selectedEditID = nil }
        editsChanged(p, actionName: "Clear \(kind.title)s")
    }

    // MARK: Chapters

    /// Suggest chapter starts for the edit as it stands: the shared two-track transcript is
    /// mapped to the edited timeline (cut and muted words dropped) and scored by the
    /// on-device chapter model. Suggestions are pending (dashed) until accepted. Running
    /// again replaces pending and rejected suggestions; accepted and added chapters stay,
    /// and new suggestions near them are skipped.
    func detectChapters() {
        detectChapters { transcript, plan in
            try ChapterSuggester(model: ChapterModel.bundled()).suggestMarks(transcript: transcript, plan: plan)
        }
    }

    func detectChapters(suggest: @escaping @Sendable (Transcript, EditPlan) throws -> [ChapterMark]) {
        guard !isBusy, let plan else { return }
        let label = transcriptLabel("Finding chapters…", sources: plan.sources)
        run(label, actionName: "Find Chapters", chapterFind: true) { session, plan in
            let t = try await self.ensureTranscript(session: session, sources: plan.sources)
            await self.noteChapterFindLabel("Finding chapters…")
            let found = try suggest(t, plan)
            return Self.merging(found, into: plan)
        } after: { model in
            let pending = model.chapters.filter { $0.status == .pending }
            let message: String
            if pending.isEmpty {
                message = "No new chapters found"
            } else {
                message = model.chapterReviewStyle == .sidebar
                    ? "\(pending.count) chapter suggestion\(pending.count == 1 ? "" : "s")"
                    : "\(pending.count) chapter suggestions: ⌘↩ accept, ⌥⌘⌫ reject, ⌥⌘] next"
                if model.selectedChapterID == nil,
                   model.chapterReviewStyle == .card || model.inspectorTab == .chapters {
                    model.selectChapter(pending[0].id, audition: false)
                }
            }
            model.lastAction = message
            model.finishChapterFind(pendingCount: pending.count, message: message)
        }
    }

    /// New suggestions replace pending and rejected ones; accepted and added chapters stay,
    /// and suggestions within `chapterSeparation` of them are dropped.
    nonisolated static func merging(_ found: [ChapterMark], into plan: EditPlan) -> EditPlan {
        var p = plan
        let kept = p.chapters.filter { $0.status == .accepted || !$0.isDetected }
        let near = Int64(chapterSeparation * p.sampleRate)
        let fresh = found.filter { m in kept.allSatisfy { abs(p.outputFrame(of: $0) - p.outputFrame(of: m)) >= near } }
        p.chapters = kept + fresh
        return p
    }

    /// Test hook: add suggestions as Find Chapters would (one undo step).
    func addChapterSuggestions(_ found: [ChapterMark]) {
        guard let plan else { return }
        setPlan(Self.merging(found, into: plan), actionName: "Find Chapters")
    }

    /// Remove the detector's pending and rejected suggestions (accepted and added chapters stay).
    func clearChapters() {
        guard var p = plan else { return }
        p.chapters.removeAll { $0.isDetected && $0.status != .accepted }
        if let id = selectedChapterID, !p.chapters.contains(where: { $0.id == id }) { selectedChapterID = nil }
        setPlan(p, actionName: "Clear Chapter Suggestions")
    }

    /// Suggestions closer than this to a kept chapter are skipped on a re-run (seconds).
    nonisolated static let chapterSeparation = 20.0
    nonisolated static let chapterHearBefore = 3.0
    nonisolated static let chapterHearAfter = 5.0

    /// Chapter marks in time order.
    var chapters: [ChapterMark] { plan?.sortedChapters ?? [] }
    var selectedChapter: ChapterMark? { plan?.chapters.first { $0.id == selectedChapterID } }

    /// Output (edited-timeline) seconds of a mark.
    func outputSeconds(_ m: ChapterMark) -> Double { plan.map { Double($0.outputFrame(of: m)) / $0.sampleRate } ?? 0 }
    /// Displayed-timeline seconds of a mark.
    func displayTime(_ m: ChapterMark) -> Double { plan.map { displayTime(ofOutput: $0.outputFrame(of: m)) } ?? 0 }

    private func updateChapter(_ id: UUID, actionName: String?, _ change: (inout ChapterMark, EditPlan) -> Void) {
        guard !isBusy, var p = plan, let i = p.chapters.firstIndex(where: { $0.id == id }) else { return }
        let before = p.chapters[i]
        change(&p.chapters[i], p)
        guard p.chapters[i] != before else { return }
        if let actionName { setPlan(p, actionName: actionName) } else { plan = p; scheduleReviewSave() }
    }

    /// Reconcile all chapter fields in one plan change, after the saved edit has been restored.
    func returnChapters(_ request: MetadataChapterReturn, artDirectory: URL? = nil) {
        guard status == .ready, !isClosed, request.isCurrent,
              reviewLogURL?.lastPathComponent == request.review, var p = plan else { return }
        if pendingMetadataReturn != nil {
            saveReviewNow()
            guard pendingMetadataReturn == nil else { return }
        }
        let before = p.chapters
        var baseline = request.baseline()
        let metadata = request.podcast.chapters
        let matches = baseline.matches(metadata, mp3: AudioFile.isMP3(request.file))
        let artDigests = metadata.map { MetadataChapterBaseline.artDigest($0.image) }
        let canDelete = request.canDeleteChapters
        let metadataChanged = matches.count != metadata.count || (canDelete && baseline.rows.indices.contains {
            !baseline.rows[$0].synthetic && !matches.values.contains($0)
        }) || matches.contains { i, j in
            let row = baseline.rows[j], chapter = metadata[i]
            return row.title != chapter.title || row.url != chapter.url || row.start != chapter.startTime
                || !row.matchesArt(artDigests[i])
        }
        let duration = request.sidecar.mixDuration ?? request.podcast.file.map {
            Double($0.length) / $0.processingFormat.sampleRate
        } ?? 0
        let timeline = request.sidecar.timeline ?? (abs(duration * p.sampleRate - Double(p.outputFrames)) <= 1
            ? ChapterSidecar.Timeline(plan: p) : nil)
        let exported = exportPlan(p)
        var rows: [MetadataChapterBaseline.Row] = []
        var added = 0, removed = 0, changed = 0, unplaced = 0, artFailures = 0, kept = 0

        // Older sidecars can lack mark IDs. Only use an unambiguous accepted mark.
        let knownIDs = Set(baseline.rows.compactMap { $0.markID })
        func markID(for row: MetadataChapterBaseline.Row) -> UUID? {
            if let id = row.markID { return id }
            guard !row.synthetic, !baseline.returned || !row.identityOnly else { return nil }
            let candidates = exported.chapters.filter { mark in
                mark.status == .accepted && mark.displayTitle == row.title && !knownIDs.contains(mark.id)
            }
            if let timeline {
                let anchor = timeline.anchor(at: Double(row.start) / 1000)
                let timed = candidates.filter {
                    abs($0.anchorFrame - anchor.frame) <= Int64(p.sampleRate / 1000) + 1
                        && abs($0.offsetFrames - anchor.offset) <= Int64(p.sampleRate / 1000) + 1
                }
                if timed.count == 1 { return timed[0].id }
            }
            let sameTitle = baseline.rows.filter { !$0.synthetic && $0.markID == nil && $0.title == row.title }
            return candidates.count == 1 && sameTitle.count == 1 ? candidates[0].id : nil
        }

        for j in baseline.rows.indices where !matches.values.contains(j) {
            var row = baseline.rows[j]
            if let id = markID(for: row), let i = p.chapters.firstIndex(where: { $0.id == id }),
               p.chapters[i].status == .accepted {
                if canDelete {
                    p.chapters.remove(at: i)
                    removed += 1
                } else {
                    kept += 1
                    row.markID = id
                    rows.append(row)
                }
            }
        }

        for (i, chapter) in metadata.enumerated() {
            let old = matches[i].map { baseline.rows[$0] }
            let digest = artDigests[i]
            let titleChanged = old.map { $0.title != chapter.title } ?? true
            let linkChanged = old.map { $0.url != chapter.url } ?? true
            let artChanged = old.map { !$0.matchesArt(digest) } ?? true
            let timeChanged = old.map { $0.start != chapter.startTime } ?? true
            var row = MetadataChapterBaseline.Row(id: chapter.id, identity: chapter.sourceIdentity,
                start: chapter.startTime, title: chapter.title, url: chapter.url, art: digest,
                equivalentArt: artChanged ? nil : (old?.art == digest ? old?.equivalentArt : old?.art),
                markID: old.flatMap(markID), editor: old?.editor, editorTitle: old?.editorTitle,
                editorArtHash: old?.editorArtHash,
                synthetic: old?.synthetic ?? false,
                unplaced: old?.unplaced ?? false, identityOnly: true)
            let newMark = old == nil || (row.synthetic && (titleChanged || linkChanged || artChanged))
                || (old?.unplaced == true && row.markID == nil && (titleChanged || linkChanged || artChanged || timeChanged))
            if newMark {
                // An edited synthetic Intro becomes an ordinary, accepted chapter at the start.
                let anchor: (Int64, Int64)? = row.synthetic ? p.anchor(forOutput: 0) : timeline?.anchor(at: Double(chapter.startTime) / 1000, in: p)
                if let anchor {
                    let mark = ChapterMark(anchorFrame: anchor.0, offsetFrames: anchor.1, status: .accepted)
                    p.chapters.append(mark)
                    row.markID = mark.id
                    row.synthetic = false
                    row.unplaced = false
                    added += 1
                } else {
                    row.unplaced = true
                    unplaced += 1
                }
            }
            if let id = row.markID, let j = p.chapters.firstIndex(where: { $0.id == id }),
               p.chapters[j].status == .accepted {
                let original = p.chapters[j]
                var mark = original
                // Compare with the editor at the last successful return, or at export for a first return.
                let editorTitle = exported.chapters.first { $0.id == id }?.displayTitle
                let titleUnchanged = newMark || (editorTitle == (old?.editorTitle ?? old?.title)
                    && (old?.editor.map { $0.title == mark.title && $0.keywords == mark.keywords } ?? true))
                let linkUnchanged = newMark || (old?.editor.map { ($0.url ?? "") == (mark.url ?? "") }
                    ?? ((mark.url ?? "") == old?.url))
                let entry = request.sidecar.chapters.first {
                    $0.markID == id || ($0.markID == nil && MetadataChapterBaseline.millis($0.start) == old?.start)
                }
                let legacyArtUnknown = !newMark && mark.artPath == nil
                    && (!restoredChapterArtKnown || old?.editorArtUnknown == true)
                let artUnchanged = newMark || legacyArtUnknown
                    || ((old?.editor.map { $0.artPath == mark.artPath } ?? (mark.artPath == entry?.image))
                        && (old?.editorArtHash.map { $0 == ChapterSidecar.Entry.hashImage(at: mark.artPath) } ?? true))
                // A successful change refreshes only its own conflict baseline. An edit-side
                // change to another field must still stand on a subsequent return.
                var editorBaseline = old?.editor ?? original
                if let old, old.editor == nil, !newMark {
                    editorBaseline.url = old.url
                    editorBaseline.artPath = entry?.image
                    if let timeline {
                        let anchor = timeline.anchor(at: Double(old.start) / 1000)
                        let tolerance = Int64(p.sampleRate / 1000) + 1
                        if abs(anchor.frame - original.anchorFrame) > tolerance
                            || abs(anchor.offset - original.offsetFrames) > tolerance {
                            editorBaseline.anchorFrame = anchor.frame
                            editorBaseline.offsetFrames = anchor.offset
                        }
                    }
                }
                if (titleChanged || newMark), titleUnchanged {
                    mark.title = chapter.title
                    mark.titleSource = "typed"
                    mark.titleOption = nil
                    editorBaseline.title = mark.title
                    editorBaseline.keywords = mark.keywords
                    row.editorTitle = mark.displayTitle
                }
                if (newMark ? !chapter.url.isEmpty : linkChanged), linkUnchanged {
                    mark.url = chapter.url
                    mark.urlEdited = true
                    editorBaseline.url = mark.url
                }
                if legacyArtUnknown {
                    // Older logs did not save artwork. Keep the unknown state across an
                    // unchanged return; restore the kept image when applying metadata changes.
                    editorBaseline.artPath = nil
                    row.editorArtHash = nil
                    row.editorArtUnknown = true
                    if metadataChanged, !artChanged, let image = entry?.image {
                        mark.artPath = image
                        mark.artSource = old?.editor?.artSource ?? "file"
                        mark.artImageURL = old?.editor?.artImageURL
                        editorBaseline.artPath = image
                        row.editorArtHash = ChapterSidecar.Entry.hashImage(at: image)
                        row.editorArtUnknown = nil
                    }
                }
                if (artChanged || (newMark && chapter.image != nil)), artUnchanged {
                    do {
                        mark.artPath = try chapter.image.map { try ChapterArtModel.keepMetadataImage($0, in: artDirectory ?? ChapterArtModel.shared.chosenDirectory).path }
                        mark.artSource = mark.artPath == nil ? nil : "file"
                        mark.artImageURL = nil
                        editorBaseline.artPath = mark.artPath
                        row.editorArtHash = ChapterSidecar.Entry.hashImage(at: mark.artPath)
                        row.editorArtUnknown = nil
                    } catch {
                        row.art = old?.art
                        row.equivalentArt = old?.equivalentArt
                        artFailures += 1
                    }
                }
                if !newMark, timeChanged, let old {
                    if let timeline {
                        let previous = timeline.anchor(at: Double(old.start) / 1000)
                        let tolerance = Int64(p.sampleRate / 1000) + 1
                        let timeUnchanged = old.editor.map {
                            $0.anchorFrame == mark.anchorFrame && $0.offsetFrames == mark.offsetFrames
                        } ?? (abs(previous.frame - mark.anchorFrame) <= tolerance
                            && abs(previous.offset - mark.offsetFrames) <= tolerance)
                        if timeUnchanged {
                            let anchor = timeline.anchor(at: Double(chapter.startTime) / 1000, in: p)
                            mark.anchorFrame = anchor.frame
                            mark.offsetFrames = anchor.offset
                            editorBaseline.anchorFrame = mark.anchorFrame
                            editorBaseline.offsetFrames = mark.offsetFrames
                        }
                        row.unplaced = false
                    } else {
                        row.unplaced = true
                        unplaced += 1
                    }
                }
                if mark != original {
                    p.chapters[j] = mark
                    if !newMark { changed += 1 }
                }
                row.editor = newMark ? mark : editorBaseline
            }
            rows.append(row)
        }

        // Keep the original marker identities for reloading the old WAV, and the metadata
        // values just compared for the next trip back from that window.
        baseline.rows = rows
        baseline.returned = true
        if p.chapters != before {
            if undoManager == nil, let plan {
                deferredMetadataUndo = (plan, tightenActive, lastTighten)
            }
            undoManager?.beginUndoGrouping()
            setPlan(p, actionName: "Chapter Changes from Metadata")
            undoManager?.endUndoGrouping()
            if let selectedChapterID, !p.chapters.contains(where: { $0.id == selectedChapterID }) {
                self.selectedChapterID = nil
            }
            // Publish the new comparison baseline only with a successful review-log save.
            // A failed save can be retried by the normal save or close action.
            pendingMetadataReturn = (request, baseline)
            saveReviewNow()
        } else if reviewSaveError == nil {
            request.commit(baseline)
        }
        if added + removed + changed + unplaced + artFailures + kept > 0 {
            var parts: [String] = []
            if added > 0 { parts.append("\(added) added") }
            if removed > 0 { parts.append("\(removed) deleted") }
            if kept > 0 { parts.append("missing chapters kept (\(kept))") }
            if changed > 0 { parts.append("\(changed) updated") }
            if unplaced > 0 { parts.append("\(unplaced) could not be placed on the timeline") }
            if artFailures > 0 { parts.append("\(artFailures) pictures could not be kept") }
            lastAction = "Chapter changes from metadata: " + parts.joined(separator: ", ")
        }
    }

    /// ⌘↩: accept the selected suggestion (it will be exported), then go to the next pending one.
    func acceptChapter(_ id: UUID) {
        guard !isBusy else { return }
        updateChapter(id, actionName: "Accept Chapter") { m, _ in m.status = .accepted }
        stepChapter(1, pendingOnly: true)
    }

    /// ⌥⌘⌫: not a chapter start (kept as a label, not exported), then the next pending one.
    func rejectChapter(_ id: UUID) {
        guard !isBusy, let m = plan?.chapters.first(where: { $0.id == id }) else { return }
        guard m.isDetected else { deleteChapter(id); return }   // your own marks are simply removed
        updateChapter(id, actionName: "Reject Chapter") { m, _ in m.status = .rejected }
        stepChapter(1, pendingOnly: true)
    }

    /// Click on the status circle: a suggestion flips between accepted and proposed, without
    /// moving the selection on. Your own marks are always chapters, so they stay as they are.
    func toggleChapterAccepted(_ id: UUID) {
        guard !isBusy, let m = plan?.chapters.first(where: { $0.id == id }), m.isDetected else { return }
        if m.status == .accepted {
            updateChapter(id, actionName: "Undo Chapter Decision") { m, _ in m.status = .pending }
        } else {
            updateChapter(id, actionName: "Accept Chapter") { m, _ in m.status = .accepted }
        }
    }

    var pendingChapterCount: Int { chapters.filter { $0.isDetected && $0.status == .pending }.count }

    /// Accept every suggestion still waiting for a decision, as one undo step.
    func acceptAllPendingChapters() {
        guard !isBusy, var p = plan, pendingChapterCount > 0 else { return }
        for i in p.chapters.indices where p.chapters[i].isDetected && p.chapters[i].status == .pending {
            p.chapters[i].status = .accepted
        }
        setPlan(p, actionName: "Accept All Chapters")
    }

    /// Back to undecided.
    func reopenChapter(_ id: UUID) {
        updateChapter(id, actionName: "Undo Chapter Decision") { m, _ in if m.isDetected { m.status = .pending } }
    }

    func renameChapter(_ id: UUID, to title: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        updateChapter(id, actionName: "Rename Chapter") { m, _ in
            Self.applyChapterTitle(t, to: &m)
        }
    }

    private static func applyChapterTitle(_ t: String, to m: inout ChapterMark) {
        m.title = t
        // an offered option kept as is stays that option; anything else was typed
        if t.isEmpty { m.titleSource = nil } else if t != m.titleOption { m.titleSource = "typed" }
    }

    /// The chapter's picture: a kept JPEG (Chapter Art strip), exported with the mix (undoable).
    func setChapterArt(_ id: UUID, path: String?, source: String?, imageURL: String?) {
        updateChapter(id, actionName: "Chapter Art") { m, _ in
            m.artPath = path; m.artSource = path == nil ? nil : source; m.artImageURL = path == nil ? nil : imageURL
        }
    }

    /// The episode for chapter art labels: the first track's name.
    var episodeLabel: String? { trackURLs.first?.deletingPathExtension().lastPathComponent }

    /// Move a mark to output frame `o` (live while dragging; one undo step via beginDrag/endChapterDrag).
    func moveChapter(_ id: UUID, toOutput o: Int64, commit: Bool) {
        updateChapter(id, actionName: commit ? "Move Chapter" : nil) { m, p in m = p.placing(m, atOutput: o) }
    }

    func nudgeChapter(_ id: UUID, by seconds: Double) {
        guard !isBusy, let p = plan, let m = p.chapters.first(where: { $0.id == id }) else { return }
        moveChapter(id, toOutput: p.outputFrame(of: m) + frame(seconds), commit: true)
        hearChapter(id, before: 1.5)
    }

    func endChapterDrag(_ id: UUID) {
        guard !isBusy, let origin = dragOrigin, let current = plan else { return }
        dragOrigin = nil
        if current.chapters != origin.chapters {
            setPlan(current, actionName: "Move Chapter", undoOrigin: origin)
        } else {
            plan = origin
        }
        hearChapter(id, before: 1.5)
    }

    /// Add an accepted chapter at the playhead (edited timeline).
    func addChapterAtPlayhead() {
        guard !isBusy, var p = plan else { return }
        let m = p.placing(ChapterMark(anchorFrame: 0, status: .accepted), atOutput: p.outputFrame(ofSource: frame(playhead)))
        p.chapters.append(m)
        setPlan(p, actionName: "Add Chapter")
        selectedChapterID = m.id
    }

    /// Remove a mark. A detected suggestion becomes a rejection (kept as a label).
    func deleteChapter(_ id: UUID) {
        guard !isBusy, var p = plan, let i = p.chapters.firstIndex(where: { $0.id == id }) else { return }
        let next = chapterNeighbour(of: id, offset: 1, pendingOnly: false)
        if p.chapters[i].isDetected { p.chapters[i].status = .rejected } else { p.chapters.remove(at: i) }
        setPlan(p, actionName: "Delete Chapter")
        selectedChapterID = next == id ? nil : next
    }

    /// The next/previous chapter after the selection (or the playhead).
    func chapterNeighbour(of id: UUID?, offset: Int, pendingOnly: Bool) -> UUID? {
        let all = chapters
        guard !all.isEmpty, let p = plan else { return nil }
        let eligible = all.filter { !pendingOnly || $0.status == .pending }
        if let id, let i = all.firstIndex(where: { $0.id == id }) {
            let rest = offset > 0 ? Array(all[(i + 1)...]) : Array(all[..<i].reversed())
            return rest.first { m in eligible.contains { $0.id == m.id } }?.id
        }
        let here = p.outputFrame(ofSource: frame(playhead))
        return (offset > 0 ? eligible.first { p.outputFrame(of: $0) > here } : eligible.last { p.outputFrame(of: $0) < here })?.id
    }

    /// ⌥⌘] / ⌥⌘[: select the next / previous chapter and play around it. Sidebar decisions advance silently.
    func stepChapter(_ offset: Int, pendingOnly: Bool = false) {
        guard let next = chapterNeighbour(of: selectedChapterID, offset: offset, pendingOnly: pendingOnly) else {
            if pendingOnly, !chapters.contains(where: { $0.status == .pending }) { note("All chapter suggestions reviewed.") }
            return
        }
        if pendingOnly, chapterReviewStyle == .sidebar, isPlaying {
            // Keep the playhead and viewport following the current playback.
            selectedChapterID = next
        } else {
            selectChapter(next, audition: !pendingOnly || chapterReviewStyle == .card)
            if pendingOnly, chapterReviewStyle == .sidebar, let p = plan, let mark = selectedChapter {
                // A source position alone cannot say where inside inserted room the chapter is.
                playheadOutput = (p.outputFrame(of: mark), playhead)
            }
        }
    }

    func selectChapter(_ id: UUID?, audition: Bool) {
        selectedChapterID = id
        guard let id, let m = selectedChapter else { return }
        revealChapter(m)
        if audition { hearChapter(id) }
    }

    /// In the side panel a row tap goes to the chapter without starting playback. Audio that is
    /// already playing carries on from the chapter. Tapping the selected row goes back to its start.
    func tapChapterRow(_ id: UUID) {
        guard let p = plan, let mark = p.chapters.first(where: { $0.id == id }) else { return }
        if chapterReviewStyle == .card {
            noteListSelection(id)
            selectChapter(id, audition: true)
        } else {
            rangeSelection = nil
            selectedChapterID = id
            if isPlaying {
                playFromChapter(id)
            } else {
                cancelPendingPreview()
            }
            revealChapter(mark)
            playheadOutput = (p.outputFrame(of: mark), playhead)
        }
    }

    /// Scroll so the mark and a few seconds around it are visible; park the playhead on it.
    func revealChapter(_ m: ChapterMark) {
        let t = displayTime(m)
        let want = Self.chapterHearBefore + Self.chapterHearAfter + 4
        if viewDuration > want * 4 || viewDuration < want { viewDuration = want * 1.6 }
        if t - Self.chapterHearBefore < viewStart || t + Self.chapterHearAfter > viewStart + viewDuration {
            viewStart = max(0, min(t - viewDuration / 2, max(0, displayDuration - viewDuration)))
        }
        if let p = plan { playhead = seconds(p.sourceFrame(ofOutput: p.outputFrame(of: m))) }
    }

    /// Play the edited result around a mark (a few seconds before to a few after).
    func hearChapter(_ id: UUID, before: Double = MultitrackEditorModel.chapterHearBefore) {
        guard plan?.chapters.contains(where: { $0.id == id }) == true else { return }
        markChapterAuditioned(id)
        guard let m = plan?.chapters.first(where: { $0.id == id }) else { return }
        let t = outputSeconds(m)
        playOutput(from: t - before, until: t + Self.chapterHearAfter, audition: .chapter(id))
    }

    /// ▶ from the marker: play the edited result from the mark until stopped.
    func playFromChapter(_ id: UUID) {
        markChapterAuditioned(id)
        guard let m = plan?.chapters.first(where: { $0.id == id }) else { return }
        playOutput(from: outputSeconds(m), until: nil)
    }

    private func markChapterAuditioned(_ id: UUID) {
        guard !isBusy, var p = plan, let i = p.chapters.firstIndex(where: { $0.id == id }), !p.chapters[i].auditioned else { return }
        p.chapters[i].auditioned = true
        plan = p   // not an undo step
        scheduleReviewSave()
    }

    // MARK: Episode notes

    /// Attach notes from a local file. A Google Docs link starts an asynchronous attachment.
    /// The result indicates whether notes were installed synchronously.
    @discardableResult
    func attachNotes(from url: URL) -> Bool {
        guard !isBusy, !isClosed else { return false }
        cancelNotesAttachment()
        do {
            let data = try PickedEpisodeNotes.read(url)
            installNotes(try EpisodeNotes.load(data, fileName: url.lastPathComponent))
            return true
        } catch EpisodeNotes.LoadError.googleDoc(let link) {
            let transport = googleDocTransport
            startNotesAttachment("Fetching Google Doc…") {
                try await GoogleDocNotes.fetch(link, fileName: url.lastPathComponent, transport: transport)
            }
            return false
        } catch {
            reportNotesError(error)
            return false
        }
    }

    func attachPickedNotes(from url: URL) {
        guard !isBusy, !isClosed else { return }
        let transport = googleDocTransport
        startNotesAttachment("Reading notes…") { [weak self] in
            try await PickedEpisodeNotes.load(url, transport: transport) {
                self?.notesProgress = "Fetching Google Doc…"
            }
        }
    }

    private func startNotesAttachment(_ progress: String, load: @escaping @MainActor () async throws -> EpisodeNotes) {
        cancelNotesAttachment()
        notesError = nil
        notesProgress = progress
        notesAttachmentTask = Task { [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.notesAttachmentTask = nil
                    self?.notesProgress = nil
                }
            }
            do {
                let parsed = try await load()
                try Task.checkCancellation()
                if self?.isBusy == true {
                    self?.notesProgress = "Waiting for the edit…"
                    while self?.isBusy == true { try await Task.sleep(for: .milliseconds(100)) }
                }
                guard !Task.isCancelled, let self, !self.isClosed else { return }
                self.installNotes(parsed)
            } catch {
                if !Task.isCancelled { self?.reportNotesError(error) }
            }
        }
    }

    private func cancelNotesAttachment() {
        notesAttachmentTask?.cancel()
        notesAttachmentTask = nil
        notesProgress = nil
    }

    private func reportNotesError(_ error: Error) {
        notesError = error.localizedDescription
        note(error.localizedDescription)
    }

    private func installNotes(_ parsed: EpisodeNotes) {
        var n = parsed
        let replacing = notes != nil
        // page titles already fetched for the same links stay
        if let old = notes {
            let urls = Set(n.topics.flatMap { $0.links.map(\.url) })
            func keep(_ d: [String: String]?) -> [String: String]? {
                let kept = (d ?? [:]).filter { urls.contains($0.key) }
                return kept.isEmpty ? nil : kept
            }
            n.articleTitles = keep(old.articleTitles)
            n.articleDescriptions = keep(old.articleDescriptions)
            n.articleShortTitles = keep(old.articleShortTitles)
            n.headingShortTitles = old.headingShortTitles
        }
        notes = n
        makeShortTitles()
        notesError = nil
        if var p = plan {
            // choices that point at topics of the old notes no longer apply
            let ids = Set(n.topics.map(\.id))
            for i in p.chapters.indices {
                if let t = p.chapters[i].topicID, !ids.contains(t) { p.chapters[i].topicID = nil; p.chapters[i].topicSource = nil }
                if let t = p.chapters[i].matchedTopicID, !ids.contains(t) { p.chapters[i].matchedTopicID = nil; p.chapters[i].matchConfidence = nil }
                if p.chapters[i].urlEdited != true { p.chapters[i].url = nil }
            }
            plan = p
        }
        lastMatchKey = nil
        cancelSpokenOptions()
        titleEditRevision += 1
        let links = n.topics.reduce(0) { $0 + $1.links.count }
        showsNotesPanel = true
        note("\(replacing ? "Replaced" : "Attached") notes \(n.fileName): \(n.topics.count) topics, \(links) links.")
        scheduleReviewSave()
        if matchesTopicsAutomatically { matchTopicsNow() }
        if fetchesArticleTitlesOnAttach { fetchArticleTitles() }
    }

    /// Detach the notes (the file is untouched). Titles stay; links that came from a topic go.
    func removeNotes() {
        guard !isBusy else { return }
        cancelNotesAttachment()
        notesError = nil
        guard notes != nil else { return }
        notes = nil
        showsNotesPanel = false
        if var p = plan {
            for i in p.chapters.indices {
                p.chapters[i].topicID = nil; p.chapters[i].topicSource = nil
                p.chapters[i].matchedTopicID = nil; p.chapters[i].matchConfidence = nil
                if p.chapters[i].urlEdited != true { p.chapters[i].url = nil }
            }
            plan = p
        }
        lastMatchKey = nil
        note("Notes removed from this edit.")
        scheduleReviewSave()
    }

    /// NSOpenPanel for a notes file (Attach Notes… / Replace Notes…).
    func chooseNotesFile() {
        guard !isBusy else { return }
        #if os(iOS)
        PlatformFilePicker.openNotes { [weak self] urls in
            if let url = urls.first { self?.attachPickedNotes(from: url) }
        }
        #else
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.notesContentTypes
        panel.allowsMultipleSelection = false
        panel.title = notes == nil ? "Attach Episode Notes" : "Replace Episode Notes"
        panel.message = "Choose a Google Docs link (.gdoc) or notes downloaded as Markdown, Word, Web Page, Rich Text or Plain Text."
        panel.prompt = notes == nil ? "Attach" : "Replace"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        attachPickedNotes(from: url)
        #endif
    }

    nonisolated static var notesContentTypes: [UTType] {
        EpisodeNotes.fileExtensions.compactMap { UTType(filenameExtension: $0) }
    }

    nonisolated static func isNotesFile(_ url: URL) -> Bool {
        EpisodeNotes.fileExtensions.contains(url.pathExtension.lowercased())
    }

    func topic(for m: ChapterMark) -> EpisodeNotes.Topic? { notes?.topic(m.topicID) }

    /// Chapters that are (or may become) chapters, in time order, with their ranges (output seconds).
    var liveChapterRanges: [(mark: ChapterMark, start: Double, end: Double)] {
        let live = chapters.filter { $0.status != .rejected }
        return live.enumerated().map { i, m in
            (m, outputSeconds(m), i + 1 < live.count ? outputSeconds(live[i + 1]) : editedDuration)
        }
    }

    /// The edit's key for cached transcript work (what's cut, muted and moved).
    private var editKey: String {
        guard let p = plan else { return "" }
        return "\(p.outputFrames)-\(p.cuts.count)-\(p.edits.filter(\.isEnabled).count)-\(p.silenceMutes.count)-\(p.moves.count)-\(p.gaps.count)"
    }

    /// Map the two-track transcript onto the current edit.
    private func editedTranscript() -> ChapterTranscript? {
        guard let plan else { return nil }
        if let c = editedTranscriptCache, c.revision == titleEditRevision { return c.transcript }
        guard let t = transcript ?? Self.savedTranscript(for: plan.sources) else { return nil }
        if transcript == nil { transcript = t }
        let edited = ChapterTranscript(edited: t, plan: plan)
        editedTranscriptCache = (titleEditRevision, edited)
        return edited
    }

    /// Test hook: use this transcript (as if transcribed).
    func useTranscriptForTesting(_ t: Transcript) {
        transcript = t
        autoFlagIfNeeded()
    }

    func scheduleTopicMatch() {
        guard !isBusy, matchesTopicsAutomatically, notes != nil, plan != nil else { return }
        matchTask?.cancel()
        matchTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            if let preparation = self.titlePreparationTask {
                await preparation.value
                guard !Task.isCancelled, self.titleProjection?.revision == self.titleEditRevision else { return }
            }
            self.matchTopicsNow()
        }
    }

    /// Match the notes' topics to the chapters (accepted and pending), in order, by what
    /// is said in each chapter. Fills each chapter's suggested topic and confidence; a
    /// topic the user chose stays. Links follow the topic unless typed; when several chapters
    /// match one topic, only the best match gets its link. Not an undo step.
    func matchTopicsNow(force: Bool = false) {
        guard !isBusy, let notes, var p = plan, let edited = editedTranscript() else { return }
        let ranges = liveChapterRanges
        let key = editKey + "|" + notes.sha256 + "|" + ranges.map {
            "\($0.mark.id)@\(Int($0.start * 10))@\($0.mark.topicSource == "user")"
        }.joined(separator: ",")
        guard force || key != lastMatchKey else { return }
        lastMatchKey = key
        let matches = ChapterTitleOptionsBuilder.matchTopics(notes: notes, transcript: edited, starts: ranges.map(\.start))
        var best: [UUID: (chapter: UUID, score: Double)] = [:]   // each topic's best match
        for (r, m) in zip(ranges, matches) where r.mark.topicSource != "user" {
            if let t = m.topicID, m.score > (best[t]?.score ?? 0) { best[t] = (r.mark.id, m.score) }
        }
        for (r, m) in zip(ranges, matches) {
            guard let i = p.chapters.firstIndex(where: { $0.id == r.mark.id }) else { continue }
            var c = p.chapters[i]
            c.matchedTopicID = m.topicID
            c.matchConfidence = m.topicID == nil ? nil : Float(m.confidence)
            if c.topicSource != "user" {
                c.topicID = c.matchedTopicID
                c.topicSource = c.topicID == nil ? nil : "match"
            }
            if c.urlEdited != true {
                let takesLink = c.topicSource == "user" || c.topicID.flatMap { best[$0]?.chapter } == c.id
                c.url = takesLink ? notes.topic(c.topicID)?.links.first?.url : nil
            }
            p.chapters[i] = c
        }
        if p.chapters != plan?.chapters {
            plan = p
            scheduleReviewSave()
        }
    }

    /// Choose the chapter's topic from the popup (nil = none). Undoable; a user label.
    func setTopic(_ id: UUID, to topicID: UUID?) {
        guard !isBusy else { return }
        let link = notes?.topic(topicID)?.links.first?.url
        updateChapter(id, actionName: "Choose Topic") { m, _ in
            m.topicID = topicID
            m.topicSource = "user"
            if m.urlEdited != true { m.url = link }
        }
    }

    /// Type the chapter's link ("" = no link). Undoable.
    func setChapterURL(_ id: UUID, to text: String) {
        updateChapter(id, actionName: "Change Chapter Link") { m, _ in
            Self.applyChapterURL(text, to: &m)
        }
    }

    private static func applyChapterURL(_ text: String, to m: inout ChapterMark) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = t.isEmpty ? "" : (NotesLinks.normalized(t) ?? t)
        guard normalized != (m.url ?? "") else { return }
        m.url = normalized
        m.urlEdited = true
    }

    /// Back to the topic's link.
    func useTopicLink(_ id: UUID) {
        guard let m = plan?.chapters.first(where: { $0.id == id }) else { return }
        let link = topic(for: m)?.links.first?.url
        updateChapter(id, actionName: "Use Topic Link") { m, _ in m.url = link; m.urlEdited = false }
    }

    /// Pick one of the topic's links. Undoable.
    func useLink(_ id: UUID, _ url: String) {
        updateChapter(id, actionName: "Change Chapter Link") { m, _ in m.url = url; m.urlEdited = true }
    }

    private func spokenKey(for range: (mark: ChapterMark, start: Double, end: Double)) -> String {
        "\(range.start)-\(range.end)|\(range.mark.topicID?.uuidString ?? "")|\(spellingContext(for: range.mark))"
    }

    private func spellingContext(for mark: ChapterMark) -> String {
        topic(for: mark).map {
            ChapterTitleOptionsBuilder.spellingContext(topic: $0, articles: notes.map(ChapterTitleArticles.init(notes:)))
        } ?? ""
    }

    private func invalidateTitleTranscript() {
        titleEditRevision += 1
        editedTranscriptCache = nil
        titlePreparationTask?.cancel()
        titlePreparationTask = nil
    }

    private func cancelSpokenOptions() {
        titlePreparationTask?.cancel()
        titlePreparationTask = nil
        titlePreparationRequests = [:]
        titleProjection = nil
        chapterTitleWork.retain([:])
    }

    private func retainSpokenOptions() {
        guard chapterTitleWork.hasWork || !titlePreparationRequests.isEmpty else { return }
        let current = Dictionary(uniqueKeysWithValues: liveChapterRanges.map { ($0.mark.id, spokenKey(for: $0)) })
        chapterTitleWork.retain(current)
        titlePreparationRequests = titlePreparationRequests.filter { current[$0.key] == $0.value }
        if chapterTitleWork.hasWork || !titlePreparationRequests.isEmpty {
            prepareTitleTranscript()
        } else {
            titlePreparationTask?.cancel()
            titlePreparationTask = nil
        }
    }

    /// Changes when the displayed chapter needs its title options refreshed.
    func titleRequestKey(for id: UUID) -> String? {
        liveChapterRanges.first { $0.mark.id == id }.map { "\(id)|\(titleEditRevision)|" + spokenKey(for: $0) }
    }

    func isGeneratingTitles(for id: UUID) -> Bool {
        guard let r = liveChapterRanges.first(where: { $0.mark.id == id }) else { return false }
        return titlePreparationRequests[id] == spokenKey(for: r) || chapterTitleWork.isPending(id, key: spokenKey(for: r))
    }

    private func otherChapterTitles(for id: UUID) -> [String] {
        chapters.filter { $0.id != id && $0.status != .rejected }.map { $0.title }
    }

    /// One-click titles from the edited transcript, the article and the notes topic.
    func titleOptions(for m: ChapterMark) -> [ChapterTitleOption] {
        let spoken = titleProjection?.revision == titleEditRevision
            ? liveChapterRanges.first { $0.mark.id == m.id }.map { chapterTitleWork.options(for: m.id, key: spokenKey(for: $0)) } ?? []
            : []
        return ChapterTitleOptionsBuilder.options(url: m.url, topic: topic(for: m), articles: notes.map(ChapterTitleArticles.init(notes:)),
                                                  spoken: spoken, excluding: otherChapterTitles(for: m.id) + [m.title])
    }

    /// Suggest titles from the chapter's edited transcript (never starts transcribing).
    func computeSpokenOptions(_ id: UUID) {
        guard !isClosed, let r = liveChapterRanges.first(where: { $0.mark.id == id }) else { return }
        if let projection = titleProjection, projection.revision == titleEditRevision {
            computeSpokenOptions(r, transcript: projection.transcript)
        } else {
            titlePreparationRequests[id] = spokenKey(for: r)
            prepareTitleTranscript()
        }
    }

    private func computeSpokenOptions(_ r: (mark: ChapterMark, start: Double, end: Double), transcript: ChapterTranscript) {
        chapterTitleWork.compute(r.mark.id, key: spokenKey(for: r), transcript: transcript, start: r.start, end: r.end,
                                 context: spellingContext(for: r.mark), excluding: otherChapterTitles(for: r.mark.id) + [r.mark.title], generate: chapterTitleGenerator)
    }

    /// Reproject once for the current edit, comparing the timed words in each cached range.
    /// Keep old requests alive until the comparison establishes which ranges changed.
    private func prepareTitleTranscript() {
        guard titlePreparationTask == nil, titleProjection?.revision != titleEditRevision,
              !isClosed, let plan else { return }
        let revision = titleEditRevision
        let source = transcript
        let cached = editedTranscriptCache.flatMap { $0.revision == revision ? $0.transcript : nil }
        let previous = titleProjection?.transcript
        let ranges = liveChapterRanges.filter { chapterTitleWork.hasWork(for: $0.mark.id, key: spokenKey(for: $0)) }
            .map { (id: $0.mark.id, start: $0.start, end: $0.end) }
        titlePreparationTask = Task { [weak self] in
            let result = try? await Self.prepareTitleTranscript(source: source, plan: plan, cached: cached,
                                                               previous: previous, ranges: ranges)
            guard !Task.isCancelled, let self, self.titleEditRevision == revision else { return }
            self.titlePreparationTask = nil
            let requests = self.titlePreparationRequests
            self.titlePreparationRequests = [:]
            guard let result else {
                self.titleProjection = nil
                self.chapterTitleWork.retain([:])
                return
            }
            self.editedTranscriptCache = (revision, result.transcript)
            self.titleProjection = (revision, result.transcript)
            let current = self.liveChapterRanges
            self.chapterTitleWork.retain(Dictionary(uniqueKeysWithValues: current.filter { !result.changed.contains($0.mark.id) }
                .map { ($0.mark.id, self.spokenKey(for: $0)) }))
            for r in current where requests[r.mark.id] == self.spokenKey(for: r) {
                self.computeSpokenOptions(r, transcript: result.transcript)
            }
        }
    }

    @concurrent
    private nonisolated static func prepareTitleTranscript(source: Transcript?, plan: EditPlan, cached: ChapterTranscript?,
                                                          previous: ChapterTranscript?, ranges: [(id: UUID, start: Double, end: Double)])
        async throws -> (transcript: ChapterTranscript, changed: Set<UUID>)? {
        try Task.checkCancellation()
        let edited: ChapterTranscript
        if let cached {
            edited = cached
        } else {
            guard let source = source ?? savedTranscript(for: plan.sources) else { return nil }
            edited = try ChapterTranscript(edited: source, plan: plan, checkCancellation: { try Task.checkCancellation() })
        }
        var changed: Set<UUID> = []
        if let previous {
            for r in ranges {
                try Task.checkCancellation()
                let (oldWords, oldPhrases) = ChapterTitleOptions.words(in: previous, from: r.start, to: r.end)
                let (newWords, newPhrases) = ChapterTitleOptions.words(in: edited, from: r.start, to: r.end)
                // Phrase numbers can shift when an earlier, unrelated phrase is removed.
                let oldBoundaries = oldPhrases.map { $0 - (oldPhrases.first ?? 0) }
                let newBoundaries = newPhrases.map { $0 - (newPhrases.first ?? 0) }
                if oldWords != newWords || oldBoundaries != newBoundaries {
                    changed.insert(r.id)
                }
            }
        }
        try Task.checkCancellation()
        return (edited, changed)
    }

    func spokenWork() async {
        while let task = titlePreparationTask { await task.value }
        await chapterTitleWork.wait()
    }

    /// One click: use an option as the chapter's title (recorded as a label).
    func applyTitleOption(_ id: UUID, _ option: ChapterTitleOption) {
        updateChapter(id, actionName: "Use Title Option") { m, _ in
            m.title = option.text
            m.titleSource = option.source.rawValue
            m.titleOption = option.text
        }
    }

    /// The title an untitled accepted chapter is exported with: its topic's heading if
    /// notes are attached (else the detector's keywords, as before).
    func fallbackTitle(for m: ChapterMark) -> String? {
        guard m.title.trimmingCharacters(in: .whitespaces).isEmpty, let t = topic(for: m) else { return nil }
        return ChapterTitleOptionsBuilder.fallbackTitle(topic: t, articles: notes.map(ChapterTitleArticles.init(notes:)))
    }

    /// What is rendered: untitled accepted chapters get their topic's heading.
    func exportPlan(_ p: EditPlan) -> EditPlan {
        var out = p
        for i in out.chapters.indices where out.chapters[i].status == .accepted {
            if let t = fallbackTitle(for: out.chapters[i]) { out.chapters[i].title = t }
        }
        return out
    }

    /// Run one Tighten pass on a copy of the export plan with the current Tighten settings.
    nonisolated static func tightenedForExport(_ plan: EditPlan, session: AutoEditSession, settings: AutoEditSettings) -> EditPlan {
        var p = plan
        p.settings.tightenThresholdDB = settings.tightenThresholdDB
        p.settings.minimumPauseSeconds = settings.minimumPauseSeconds
        p.settings.keptPauseSeconds = settings.keptPauseSeconds
        p.settings.seamFadeSeconds = settings.seamFadeSeconds
        return session.tighten(p)
    }

    /// Fetch the page titles and descriptions of each topic's first link (and chapters' own
    /// links), once each, and make their short titles.
    func fetchArticleTitles(refetch: Bool = false) {
        guard let notes, !fetchingArticleTitles else { return }
        let urls = ChapterTitleOptionsBuilder.linksToFetch(notes: notes, chapterURLs: chapters.compactMap(\.url),
                                                           known: ChapterTitleArticles(notes: notes), refetch: refetch)
        guard !urls.isEmpty else { note("Article titles are up to date."); return }
        fetchingArticleTitles = true
        let fetch = articleTitleFetcher, shorten = articleTitleShortener
        let sha = notes.sha256
        Task { [weak self] in
            let found = await ChapterTitleOptionsBuilder.fetchArticles(urls, fetch: fetch, shorten: shorten)
            guard let self else { return }
            self.fetchingArticleTitles = false
            guard var n = self.notes, n.sha256 == sha else { return }
            ChapterTitleArticles.merge(found, into: &n, replacingFetchedDescriptions: true)
            self.notes = n
            self.retainSpokenOptions()
            self.note("Fetched \(found.titles.count) of \(urls.count) article titles.")
            self.scheduleReviewSave()
            self.makeShortTitles()
        }
    }

    @ObservationIgnored private var makingShortTitles = false

    /// Short titles (on-device model, else rules) for the topic headings and any fetched
    /// article titles that don't have one yet, e.g. notes saved before short titles existed.
    func makeShortTitles() {
        guard fetchesArticleTitlesOnAttach, !makingShortTitles, let notes else { return }
        let headings = notes.topics.map(\.heading), articles = ChapterTitleArticles(notes: notes)
        guard ChapterTitleOptionsBuilder.needsShortTitles(headings: headings, articles: articles) else { return }
        makingShortTitles = true
        let shorten = articleTitleShortener, sha = notes.sha256
        Task { [weak self] in
            let made = await ChapterTitleOptionsBuilder.makeShortTitles(headings: headings, articles: articles, shorten: shorten)
            guard let self else { return }
            self.makingShortTitles = false
            guard var n = self.notes, n.sha256 == sha else { return }
            ChapterTitleArticles.merge(made, into: &n)
            self.notes = n
            self.scheduleReviewSave()
        }
    }

    // MARK: Individual edits

    func toggle(_ id: UUID) {
        lastRowClick = nil   // a checkbox click between two row clicks is not part of a double-click
        guard !isBusy, var p = plan, let i = p.edits.firstIndex(where: { $0.id == id }) else { return }
        p.edits[i].isEnabled.toggle()
        p.edits[i].decision = p.edits[i].isEnabled ? .accepted : .rejected
        // The other track is already muted here: cut both rather than leave dead air on each.
        let cut = p.cutIfOtherTrackMuted(at: i)
        editsChanged(p, actionName: cut ? "Cut Edit" : p.edits[i].isEnabled ? "Apply Edit" : "Skip Edit")
    }

    /// An explicit verdict (Y / N) saves the decision, applies or skips the edit, and moves the selection.
    /// A rejection clears the selection if it cannot move to another edit.
    /// For a suggested mute Y = "mute it" and the kind is only its label; for false starts and repeats
    /// Y = "remove it".
    func judge(_ id: UUID, isFiller: Bool) {
        guard !isBusy, var p = plan, let i = p.edits.firstIndex(where: { $0.id == id }) else { return }
        p.edits[i].isEnabled = isFiller
        p.edits[i].decision = isFiller ? .accepted : .rejected
        let kind = p.edits[i].kind
        // Restore the detected click's single-track mute for either verdict so it can be re-enabled
        // on its original track.
        if kind == .pop, p.edits[i].isDetectedClick, let proposal = p.edits[i].proposal,
           let track = proposal.track, p.sources.indices.contains(track) {
            let (floor, limit) = p.clickTrackBounds(for: p.edits[i], track: track)
            var start = max(floor, p.edits[i].startFrame)
            var end = min(limit, p.edits[i].endFrame)
            // A time cut outside the click's track falls back to the detector's mute span.
            if start >= end {
                start = proposal.startFrame
                end = proposal.endFrame
            }
            p.edits[i].scope = .track(track)
            p.edits[i].startFrame = start
            p.edits[i].endFrame = end
            p.edits[i].fadeFrames = max(0, min(p.edits[i].fadeFrames, (end - start) / 2 - 1))
        }
        // Y on a mute whose other track is already muted cuts both tracks.
        if isFiller { p.cutIfOtherTrackMuted(at: i) }
        let name = Self.isSuggestedMute(p.edits[i])
            ? (!isFiller ? "Keep Audio" : p.edits[i].scope == .both ? "Cut Edit" : "Mute Audio")
            : kind == .filler ? (isFiller ? "Mark Filler" : "Mark Not a Filler")
            : kind == .flaggedWord ? (isFiller ? "Mute Flagged Word" : "Mark Flagged Word Checked")
            : kind == .pop && p.edits[i].isDetectedClick ? (isFiller ? "Mute Click" : "Keep Audio")
            : (isFiller ? "Remove \(kind.title)" : "Keep (Not a \(kind.title))")
        editsChanged(p, actionName: name, changedEditID: id)
        if let next = nextAfterVerdict(on: id), isFiller || next != id {
            select(next, audition: true)
        } else {
            cancelPendingPreview()
            select(nil, audition: true)
        }
    }

    // MARK: Moving audio

    var selectedMove: Move? { plan?.moves.first { $0.id == selectedMoveID } }
    var selectedGap: Gap? { plan?.gaps.first { $0.id == selectedGapID } }

    /// Move the dragged selection on one track so it starts at output frame `dest`.
    func moveSelection(toOutput dest: Int64) {
        guard !isBusy, var p = plan, let sel = rangeSelection, let track = sel.track, sel.end - sel.start > 0.02 else { return }
        let (anchor, offset) = p.anchor(forOutput: max(0, dest))
        let m = Move(track: track, startFrame: frame(sel.start), endFrame: frame(sel.end), anchorFrame: anchor,
                     offsetFrames: offset, fadeFrames: frame(min(0.01, (sel.end - sel.start) / 4)))
        p.moves.append(m)
        rangeSelection = nil
        editsChanged(p, actionName: "Move Audio")
        selectedEditID = nil
        selectedMoveID = m.id
    }

    /// Reposition a moved clip (live while dragging; one undo step via beginDrag/endDrag).
    func setMoveDestination(_ id: UUID, toOutput dest: Int64, commit: Bool) {
        guard !isBusy, var p = plan, let i = p.moves.firstIndex(where: { $0.id == id }) else { return }
        let (anchor, offset) = p.anchor(forOutput: max(0, dest))
        p.moves[i].anchorFrame = anchor
        p.moves[i].offsetFrames = offset
        if commit { editsChanged(p, actionName: "Move Audio") } else { updatePlaybackPlan(p) }
    }

    func endMoveDrag() {
        guard !isBusy, let origin = dragOrigin, let current = plan else { return }
        dragOrigin = nil
        plan = origin
        editsChanged(current, actionName: "Move Audio")
    }

    /// Insert room in both tracks at the playhead (the selection's length, or 0.5 s).
    func insertGap() {
        guard !isBusy, var p = plan else { return }
        let length = rangeSelection.map { max(0.1, $0.end - $0.start) } ?? 0.5
        let g = Gap(atFrame: frame(playhead), lengthFrames: frame(length))
        p.gaps.append(g)
        editsChanged(p, actionName: "Insert Room")
        selectedEditID = nil
        selectedGapID = g.id
        note(String(format: "Inserted %.1f s of room. Drag audio into it, or press U on an overlap.", length))
    }

    func setGapLength(_ id: UUID, seconds: Double) {
        guard !isBusy, var p = plan, let i = p.gaps.firstIndex(where: { $0.id == id }) else { return }
        p.gaps[i].lengthFrames = frame(max(0.05, seconds))
        editsChanged(p, actionName: "Change Room")
    }

    /// U: the selected phrase talks over the other host → play it after they finish.
    func untangleSelection() {
        guard !isBusy else { return }
        guard let session, let p = plan, let sel = rangeSelection, let track = sel.track else {
            note("Select the interrupting phrase on one track first (drag across it), then press U.")
            return
        }
        guard let r = session.untangle(p, track: track, start: frame(sel.start), end: frame(sel.end)) else {
            note("Nothing to untangle: the other host isn't talking there (or keeps talking for more than 15 s).")
            return
        }
        rangeSelection = nil
        editsChanged(r.plan, actionName: "Untangle")
        selectedEditID = nil
        selectedMoveID = r.move.id
        let names = ["A", "B"]
        note(String(format: "Moved %@'s %.1f s to play after %@ finishes (%.1f s of room inserted).",
                    names[track], seconds(r.move.lengthFrames), names[1 - track], seconds(r.gap.lengthFrames)))
        let start = max(0, Double(r.plan.outputFrame(ofSource: r.move.startFrame)) / rate - auditionContext)
        playOutput(from: start, until: Double(r.plan.destination(r.move) + r.move.lengthFrames) / rate + 1)
    }

    func deleteMove(_ id: UUID) {
        guard !isBusy, var p = plan else { return }
        p.moves.removeAll { $0.id == id }
        selectedMoveID = nil
        editsChanged(p, actionName: "Remove Move")
    }

    func deleteGap(_ id: UUID) {
        guard !isBusy, var p = plan else { return }
        p.gaps.removeAll { $0.id == id }
        selectedGapID = nil
        editsChanged(p, actionName: "Remove Room")
    }

    /// Play a stretch of the edited timeline (seconds of output time; nil = until stopped).
    func playOutput(from start: Double, until end: Double?, audition: PlaybackAudition? = nil) {
        prepareForPlayback()
        guard playsAudio, let player else { return }
        player.setTrackGains(trackGains)
        player.rate = Float(playbackRate)
        do {
            try player.play(fromOutput: frame(max(0, start)), untilOutput: end.map { frame($0) })
        } catch {
            playbackError = "Playback failed: \(error.localizedDescription)"
            stop()
            return
        }
        playbackDidStart(audition: audition)
    }

    /// Hear a moved clip in place (P).
    func auditionMove(_ m: Move) {
        guard let p = plan else { return }
        let dest = Double(p.destination(m)) / rate
        let context = auditionContext
        playOutput(from: max(0, dest - context), until: dest + seconds(m.lengthFrames) + context)
    }

    /// Retag an edit (e.g. a detected "filler" that is really a breath → Other).
    func setKind(_ id: UUID, _ kind: ReviewEdit.Kind) {
        guard !isBusy, var p = plan, let i = p.edits.firstIndex(where: { $0.id == id }), p.edits[i].kind != kind else { return }
        p.edits[i].kind = kind
        // Retagging changes the review and its link notes, while preserving the audio plan.
        p.linkFlaggedWords()
        p.linkContentEdits()
        setPlan(p, actionName: "Change Edit Type")
    }

    func delete(_ id: UUID) {
        guard !isBusy, var p = plan, let i = p.edits.firstIndex(where: { $0.id == id }) else { return }
        let next = neighbour(of: id, offset: 1)
        var removed = p.edits.remove(at: i)
        if removed.proposal != nil {
            removed.isEnabled = false
            removed.decision = .rejected
            p.deletedEdits.append(removed)
        }
        editsChanged(p, actionName: "Delete Edit")
        selectedEditID = next
    }

    /// Resize an edit (seconds, source time). Fades shrink to fit.
    func setBounds(_ id: UUID, start: Double? = nil, end: Double? = nil, commit: Bool) {
        guard !isBusy, var p = plan, let i = p.edits.firstIndex(where: { $0.id == id }) else { return }
        var e = p.edits[i]
        var floor: Int64 = 0
        var limit = p.totalFrames
        if e.isDetectedClick, case .track(let track) = e.scope, p.sources.indices.contains(track) {
            (floor, limit) = p.clickTrackBounds(for: e, track: track)
        }
        guard limit > floor else { return }
        let minLength = e.isDetectedClick ? 1 : min(limit - floor, max(1, frame(0.02)))
        e.startFrame = min(limit - 1, max(floor, e.startFrame))
        e.endFrame = max(e.startFrame + 1, min(limit, e.endFrame))
        if let start { e.startFrame = max(floor, min(frame(start), e.endFrame - minLength)) }
        if let end { e.endFrame = min(limit, max(frame(end), e.startFrame + minLength)) }
        e.fadeFrames = max(0, min(e.fadeFrames, (e.endFrame - e.startFrame) / 2 - 1))
        if commit { e.decision = .adjusted; e.isEnabled = true }
        p.edits[i] = e
        if commit {
            editsChanged(p, actionName: "Adjust Edit", changedEditID: id)
        } else {
            p.updateSegments()
            updatePlaybackPlan(p)   // live while dragging; undo is registered on commit
        }
    }

    private var dragOrigin: EditPlan?
    /// A drag in the lanes holds its undo snapshot until it ends.
    var isDragInProgress: Bool { dragOrigin != nil }

    /// Ends a finger drag in the lanes where it is, as its own undo step. Set by the iPad lanes only while
    /// a finger drags, so a pass or export started meanwhile reads the plan with the drag committed.
    @ObservationIgnored var endTouchDrag: (@MainActor () -> Void)?

    /// Capture the undo snapshot for a drag that starts while editing is available.
    @discardableResult
    func beginDrag() -> Bool {
        guard !isBusy, let plan else { return false }
        dragOrigin = plan
        return true
    }
    /// A drag that didn't move anything (a click).
    func cancelDrag() { dragOrigin = nil }
    /// New bounds for one silence mute. An edge stops one frame short of the other,
    /// and the end stays within `limit` (that track's last timeline frame).
    nonisolated static func adjustedSilence(_ mute: Mute, startFrame: Int64?, endFrame: Int64?, limit: Int64) -> Mute {
        var m = mute
        let minLength: Int64 = 1
        guard limit > minLength else { return m }
        if let startFrame { m.startFrame = max(0, min(startFrame, m.endFrame - minLength)) }
        if let endFrame { m.endFrame = min(limit, max(endFrame, m.startFrame + minLength)) }
        return m
    }

    /// Resize the selected silence mute (seconds, source time). Live while dragging.
    func setSilenceBounds(start: Double? = nil, end: Double? = nil) {
        guard !isBusy, var sel = selectedSilence, var p = plan else { return }
        guard let i = p.silenceMutes.firstIndex(where: {
            $0.track == sel.track && $0.startFrame == sel.startFrame && $0.endFrame == sel.endFrame
        }) else { return }
        let track = p.silenceMutes[i].track
        let frames = p.sources.indices.contains(track) ? p.sources[track].frames : p.totalFrames
        let limit = p.shiftFrames(track) + frames
        let adjusted = Self.adjustedSilence(p.silenceMutes[i], startFrame: start.map(frame), endFrame: end.map(frame), limit: limit)
        guard adjusted.startFrame != p.silenceMutes[i].startFrame || adjusted.endFrame != p.silenceMutes[i].endFrame else { return }
        p.silenceMutes[i] = adjusted
        sel.startFrame = adjusted.startFrame
        sel.endFrame = adjusted.endFrame
        updatePlaybackPlan(p)
        selectedSilence = sel
    }

    /// One undo step for a silence-edge drag. A click that did not move is not undoable.
    func endSilenceDrag() {
        guard !isBusy, let origin = dragOrigin, let current = plan else { return }
        dragOrigin = nil
        guard current.silenceMutes != origin.silenceMutes else { return }
        plan = origin
        editsChanged(current, actionName: "Adjust Silence")
    }

    /// The mute that ends (`atEnd == false`) or starts (`atEnd == true`) exactly at `frame` on
    /// `track`: a Remove Silence mute first, else an enabled mute edit.
    private enum EdgeNeighbour { case silence(Int), edit(Int) }
    private func edgeNeighbour(of p: EditPlan, track: Int, at frame: Int64, startsHere: Bool) -> EdgeNeighbour? {
        if let i = p.silenceMutes.firstIndex(where: { $0.track == track && (startsHere ? $0.startFrame : $0.endFrame) == frame }) {
            return .silence(i)
        }
        if let i = p.edits.firstIndex(where: { e in
            guard e.isEnabled, (startsHere ? e.startFrame : e.endFrame) == frame else { return false }
            return e.scope == .track(track) || e.scope == .muteBoth
        }) { return .edit(i) }
        return nil
    }

    /// Resize the selected audible stretch (seconds, source time) by moving the mute beside the
    /// edge: pulling the edge out shrinks that mute, pushing it in grows it, and where nothing was
    /// muting it adds a Remove Silence mute. An edge with nothing to give way can only move in.
    /// Live while dragging; `endAudibleDrag` makes one undo step.
    func setAudibleBounds(start: Double? = nil, end: Double? = nil) {
        guard !isBusy, var sel = selectedAudible, var p = plan, p.sources.indices.contains(sel.track) else { return }
        let t = sel.track
        let lo = p.shiftFrames(t), hi = min(p.totalFrames, lo + p.sources[t].frames)
        let fade = max(0, Int64((p.settings.silenceFadeSeconds * p.sampleRate).rounded()))

        if let start {
            let near = edgeNeighbour(of: p, track: t, at: sel.startFrame, startsHere: false)
            var newStart = min(max(frame(start), lo), sel.endFrame - 1)
            switch near {
            case .silence(let i)?:
                newStart = max(newStart, p.silenceMutes[i].startFrame)
                if newStart <= p.silenceMutes[i].startFrame { p.silenceMutes.remove(at: i) }   // nothing left of it
                else { p.silenceMutes[i].endFrame = newStart }
            case .edit(let i)?:
                newStart = max(newStart, p.edits[i].startFrame + 1)
                p.edits[i].endFrame = newStart
            case nil:
                newStart = max(newStart, sel.startFrame)
                if newStart > sel.startFrame {
                    p.silenceMutes.append(Mute(track: t, startFrame: sel.startFrame, endFrame: newStart, fadeFrames: fade, kind: "silence"))
                }
            }
            sel.startFrame = newStart
        }
        if let end {
            let near = edgeNeighbour(of: p, track: t, at: sel.endFrame, startsHere: true)
            var newEnd = max(min(frame(end), hi), sel.startFrame + 1)
            switch near {
            case .silence(let i)?:
                newEnd = min(newEnd, p.silenceMutes[i].endFrame)
                if newEnd >= p.silenceMutes[i].endFrame { p.silenceMutes.remove(at: i) }
                else { p.silenceMutes[i].startFrame = newEnd }
            case .edit(let i)?:
                newEnd = min(newEnd, p.edits[i].endFrame - 1)
                p.edits[i].startFrame = newEnd
            case nil:
                newEnd = min(newEnd, sel.endFrame)
                if newEnd < sel.endFrame {
                    p.silenceMutes.append(Mute(track: t, startFrame: newEnd, endFrame: sel.endFrame, fadeFrames: fade, kind: "silence"))
                }
            }
            sel.endFrame = newEnd
        }
        guard sel != selectedAudible else { return }
        updatePlaybackPlan(p)
        selectedAudible = sel
    }

    /// One undo step for an audible-edge drag. A click that did not move is not undoable.
    func endAudibleDrag() {
        guard !isBusy, let origin = dragOrigin, let current = plan else { return }
        dragOrigin = nil
        guard current.silenceMutes != origin.silenceMutes || current.edits != origin.edits else { return }
        let keep = selectedAudible
        plan = origin
        editsChanged(current, actionName: "Adjust Audio Section")
        selectedAudible = keep
    }

    func endDrag(_ id: UUID, enableOnMove: Bool = true) {
        guard !isBusy, let origin = dragOrigin, var current = plan else { return }
        dragOrigin = nil
        if let i = current.edits.firstIndex(where: { $0.id == id }),
           current.edits[i] != origin.edits.first(where: { $0.id == id }),
           enableOnMove || current.edits[i].isEnabled {
            current.edits[i].decision = .adjusted
            current.edits[i].isEnabled = true
        }
        plan = origin
        editsChanged(current, actionName: "Adjust Edit", changedEditID: id)
    }

    /// Kinds offered by "Mute as…" for a selection.
    static let muteAsKinds: [ReviewEdit.Kind] = ReviewEdit.Kind.allCases.filter {
        ![.falseStart, .repeatPhrase, .flaggedWord, .restart, .editCue, .contentTrim].contains($0)
    }

    /// A detector's suggestion reviewed as a mute, with its kind as the label. Includes one that became
    /// a cut because the other track is muted there. A detected click has its own wording.
    static func isSuggestedMute(_ e: ReviewEdit) -> Bool {
        e.proposal != nil && muteAsKinds.contains(e.kind) && !(e.kind == .pop && e.isDetectedClick)
    }

    func acceptingSuggestedMuteWouldCut(_ e: ReviewEdit) -> Bool {
        e.scope == .both || plan?.wouldPromoteMuteToCut(e) == true
    }

    /// The verbs of the Y and N verdicts for this edit, shown on the panel's buttons and a row's swipe hint.
    func verdictVerbs(for e: ReviewEdit) -> (yes: String, no: String) {
        if e.kind == .flaggedWord { return ("Mute", "Fine") }
        if [.falseStart, .repeatPhrase, .restart, .editCue, .contentTrim].contains(e.kind) { return ("Remove", "Keep") }
        if e.kind == .pop && e.isDetectedClick { return ("Mute Click", "Keep Audio") }
        if Self.isSuggestedMute(e) { return (acceptingSuggestedMuteWouldCut(e) ? "Cut" : "Mute", "Keep Audio") }
        return ("Filler", "Not a Filler")
    }

    /// Letters that, with Option, choose a "Mute as…" kind (⌥F, ⌥N, ⌥C, ⌥P, ⌥M). Option keeps
    /// them clear of the plain single-key shortcuts (P plays, N keeps the audio, …).
    static let muteAsKeys: [ReviewEdit.Kind: String] = [.filler: "f", .noise: "n", .cough: "c", .pop: "p", .manual: "m"]

    /// The "Mute as…" kind for a key (case-insensitive), or nil.
    static func muteAsKind(forKey key: String) -> ReviewEdit.Kind? {
        let key = key.lowercased()
        return muteAsKinds.first { muteAsKeys[$0] == key }
    }

    /// Mute the dragged range as `kind` (on both tracks for a both-track selection). With no range, retype the selected edit
    /// (so F then ⌥P turns the new filler into a pop). If neither is selected, do nothing.
    func typeSelection(as kind: ReviewEdit.Kind) {
        if rangeSelection != nil {
            addManual(cut: false, kind: kind)
        } else if let id = selectedEditID {
            setKind(id, kind)
        }
    }

    /// Mute the dragged range (as `kind`) on its track, or on both tracks when the
    /// selection spans both lanes. A cut removes the range from both tracks as one edit.
    /// User-added edits become training labels: a filler mute is a filler the model missed.
    func addManual(cut: Bool, kind: ReviewEdit.Kind = .manual) {
        guard !isBusy, var p = plan, let sel = rangeSelection, sel.end - sel.start > 0.02 else { return }
        let fade = frame(min(0.01, (sel.end - sel.start) / 4))
        let start = frame(sel.start), end = frame(sel.end)
        let scopes: [ReviewEdit.Scope]
        if cut {
            scopes = [.both]
        } else if let track = sel.track {
            scopes = [.track(track)]
        } else {
            scopes = [.track(0), .track(1)]
        }
        let added = scopes.map { scope in
            ReviewEdit(kind: kind, scope: scope, startFrame: start, endFrame: end,
                       fadeFrames: fade, isEnabled: true, note: "added by you")
        }
        p.edits.append(contentsOf: added)
        p.edits.sort { $0.startFrame < $1.startFrame }
        // A one-track mute over a span the other track already mutes becomes a cut of both. A
        // both-lane selection is deliberately left as two mutes: it says "mute A and B", not cut.
        var cutBoth = cut
        if !cut, scopes.count == 1, let i = p.edits.firstIndex(where: { $0.id == added[0].id }) {
            cutBoth = p.cutIfOtherTrackMuted(at: i)
        }
        editsChanged(p, actionName: cutBoth ? "Cut Selection" : "Mute Selection")
        selectedEditID = added.first?.id
        rangeSelection = nil
    }

    /// X: cut the dragged range from both tracks, or, with no range, turn the selected mute into a
    /// cut of both tracks (so a filter, or an auto-filtered item, can become a cut). Skipped
    /// edits are applied. Nothing happens for a cut that is already both-track or a detected click.
    func cutSelection() {
        if rangeSelection != nil { addManual(cut: true); return }
        guard !isBusy, var p = plan, let id = selectedEditID,
              let i = p.edits.firstIndex(where: { $0.id == id }),
              p.edits[i].scope != .both, !p.edits[i].isDetectedClick else { return }
        p.edits[i].scope = .both
        p.edits[i].isEnabled = true
        p.edits[i].decision = .accepted
        editsChanged(p, actionName: "Cut Edit", changedEditID: id)
    }

    // MARK: Navigation and audition

    func neighbour(of id: UUID?, offset: Int) -> UUID? {
        let list = visibleEdits
        guard !list.isEmpty else { return nil }
        guard let id, let i = list.firstIndex(where: { $0.id == id }) else {
            // nearest after the playhead
            let f = frame(playhead)
            return (offset > 0 ? list.first { $0.startFrame >= f } ?? list.last : list.last { $0.startFrame < f } ?? list.first)?.id
        }
        return list[min(max(0, i + offset), list.count - 1)].id
    }

    /// A verdict on a hidden selected edit moves forward to the next edit that passes the filters,
    /// wrapping to the first eligible edit when Hide Reviewed is on. An edit that passes the
    /// filters moves as `neighbour` does.
    func nextAfterVerdict(on id: UUID) -> UUID? {
        let list = visibleEdits
        guard let i = list.firstIndex(where: { $0.id == id }), !passesFilters(list[i]) else {
            return neighbour(of: id, offset: 1)
        }
        if let next = list[(i + 1)...].first(where: passesFilters) { return next.id }
        return hideReviewed ? list[..<i].first(where: passesFilters)?.id : nil
    }

    /// Prefer a listed edit inside its active audition range, then the nearest edit.
    /// When edits are equally near, follow the earlier start.
    static func editToFollow(in edits: [ReviewEdit], at frame: Int64, audition: PlaybackAudition? = nil) -> UUID? {
        if case .edit(let id, let sourceFrames) = audition, sourceFrames.contains(frame),
           edits.contains(where: { $0.id == id }) {
            return id
        }
        func distance(_ edit: ReviewEdit) -> Int64 { max(0, edit.startFrame - frame, frame - edit.endFrame) }
        return edits.min { (distance($0), $0.startFrame) < (distance($1), $1.startFrame) }?.id
    }

    /// The row a paused playhead should show. A click inside the selected edit stays
    /// on that row when another edit overlaps it. Otherwise follow the nearest edit.
    static func pausedEditToReveal(in edits: [ReviewEdit], at frame: Int64, selected: UUID?) -> UUID? {
        if let selected, edits.contains(where: { $0.id == selected && frame >= $0.startFrame && frame < $0.endFrame }) {
            return selected
        }
        return editToFollow(in: edits, at: frame)
    }

    /// The followed edit, once the playhead has reached its timestamp. The end
    /// frame is excluded: the playhead has left that edit. Nil while still in the
    /// gap before it, or when the followed edit is not in the list.
    static func editUnderPlayhead(in edits: [ReviewEdit], at frame: Int64, following: UUID?) -> UUID? {
        guard let following, let edit = edits.first(where: { $0.id == following }),
              frame >= edit.startFrame && frame < edit.endFrame else { return nil }
        return following
    }

    /// The edits list reads this once when a playing seek changes the followed row.
    func consumeTimelineSeekJump() -> Bool {
        let jump = timelineSeekJumpsList
        timelineSeekJumpsList = false
        return jump
    }

    /// Assign only when the followed edit changes so the list scrolls once per edit.
    func updatePlayheadEdit() {
        guard isPlaying else { return }
        if case .chapter = playbackAudition {
            refreshPassingEdit()
            return
        }
        let id = Self.editToFollow(in: visibleEdits, at: frame(playhead), audition: playbackAudition)
        if id != playheadEditID { playheadEditID = id }
        refreshPassingEdit()
    }

    /// The flash target, checked every playback tick so a short edit still lights
    /// up when the playhead enters it. The row to keep in view stays on the slower
    /// `playheadEditID` cadence.
    private func refreshPassingEdit() {
        guard isPlaying else { return }
        let passing: UUID?
        if case .chapter = playbackAudition {
            passing = nil
        } else {
            passing = Self.editUnderPlayhead(in: visibleEdits, at: frame(playhead), following: playheadEditID)
        }
        if passing != passingEditID { passingEditID = passing }
    }

    /// Select an edit and park the playhead before it at the current zoom. The view can scroll
    /// to show the edit and its audition context. Set `keepsView` for clicks on the timeline.
    func select(_ id: UUID?, audition: Bool, keepsView: Bool = false) {
        // Moving to another edit ends any double-click in progress on this one.
        if lastRowClick?.id != id { lastRowClick = nil }
        let reselecting = id != nil && id == selectedEditID
        selectedEditID = id
        if reselecting { editRevealRevision &+= 1 }
        guard let e = selectedEdit else { return }
        let shouldAudition = audition && settings.autoPlayOnJump
        if !keepsView { scrollToShow(e, keepingVisibleLeadIn: shouldAudition) }
        playhead = max(0, seconds(e.startFrame) - auditionContext)
        // A paused selection or step lands on this row. Remember it so a recreated
        // list does not scroll back to an earlier timeline click.
        if !isPlaying { playheadEditID = e.id }
        // Jumping plays the edit as the current plan has it (unchecked edits audible), for every kind.
        guard shouldAudition else { return }
        playSelectedInPlan(original: false, keepsView: keepsView)
        guard isPlaying, !keepsView else { return }
        // Paging starts at 95% of the window and can move a visible handle offscreen.
        if let span = leadInThroughEndHandle(of: e), viewContains(span) { listAuditionViewSpan = span }
    }

    /// Show the initial result of a pass without moving the playhead or starting an audition.
    /// A result is a listed edit of one of `kinds` that a detector proposed. With none listed,
    /// the selection and the view stay as they are.
    func selectFirstVisibleEditIfNeeded(kinds: [ReviewEdit.Kind], in scope: PassScope? = nil) {
        guard selectedEditID == nil,
              let edit = visibleEdits.first(where: { kinds.contains($0.kind) && $0.proposal != nil && (scope?.contains($0) ?? true) }) else { return }
        selectedEditID = edit.id
        scrollToShow(edit)
    }

    /// Jump to an edit and play it with context from the current plan, regardless of auto-play.
    /// Ignore IDs that belong to chapter rows or are missing from the plan.
    /// The last click on an edit row: which row, when, whether it played the edit, and whether the
    /// list's selection binding handled it. A double-click is two of these on the same row.
    @ObservationIgnored private var lastRowClick: (id: UUID, at: Date, played: Bool, viaSelection: Bool)?
    /// Two clicks on a row this close together are a double-click.
    static var doubleClickWindow: TimeInterval {
        #if os(macOS)
        NSEvent.doubleClickInterval
        #else
        0.4
        #endif
    }

    private func isSecondClick(on id: UUID) -> Bool {
        guard let last = lastRowClick, last.id == id else { return false }
        return Date().timeIntervalSince(last.at) < Self.doubleClickWindow
    }

    /// The Edits list calls this when its selection binding fires for a row, so that click is not also
    /// read as a click on a row that was already selected. Auto-play decides whether the click plays.
    func noteListSelection(_ id: UUID?) {
        guard let id else { return }
        lastRowClick = (id, Date(), settings.autoPlayOnJump, true)
    }

    /// A click on an edit row. The list's selection binding stays silent for the row that is already
    /// selected, so a click there jumps and plays here, as clicking another row does. Auto-play on
    /// jump still decides whether it plays.
    func clickEditRow(_ id: UUID, pressedAt: Date) {
        guard id == selectedEditID, plan?.edits.contains(where: { $0.id == id }) == true else { return }
        // This click selected the row and the binding already handled it.
        if let last = lastRowClick, last.id == id, last.viaSelection, last.at >= pressedAt.addingTimeInterval(-0.05) { return }
        // The second click of a double-click on this row: the first click already acted on it.
        if isSecondClick(on: id) { return }
        select(id, audition: true)
        lastRowClick = (id, Date(), settings.autoPlayOnJump, false)
    }

    /// A double-click on a row replays it once, unless the first click of that double-click just played it.
    func replayFromDoubleClick(_ id: UUID) {
        if isSecondClick(on: id), lastRowClick?.played == true { return }
        replay(id)
    }

    func replay(_ id: UUID) {
        guard plan?.edits.contains(where: { $0.id == id }) == true else { return }
        select(id, audition: false)
        playSelectedInPlan(original: false)
    }

    func step(_ offset: Int) {
        select(neighbour(of: selectedEditID, offset: offset), audition: true)
    }

    /// Seconds of audition context, bounded by the loaded source duration.
    var auditionContext: Double {
        let context = settings.auditionSeconds
        guard context.isFinite, context >= 0 else { return 0 }
        return min(context, duration)
    }

    /// Audition bounds in source seconds.
    func auditionRange(for edit: ReviewEdit) -> ClosedRange<Double> {
        let context = auditionContext
        let start = min(duration, max(0, seconds(edit.startFrame) - context))
        let end = min(duration, max(start, seconds(edit.endFrame) + context))
        return start...end
    }

    private func viewContains(_ span: ClosedRange<Double>) -> Bool {
        span.lowerBound >= viewStart && span.upperBound <= viewStart + viewDuration
    }

    /// Displayed span from the edit's audition lead-in to its end handle. Nil when the
    /// lead-in displays after the end handle, as with a restored edit that ends before its context.
    private func leadInThroughEndHandle(of e: ReviewEdit) -> ClosedRange<Double>? {
        let lead = displayTime(auditionRange(for: e).lowerBound), end = displayTime(seconds(e.endFrame))
        return lead <= end ? lead...end : nil
    }

    /// Scroll to show the edit at the current zoom. Autoplay can leave trailing context clipped.
    private func scrollToShow(_ e: ReviewEdit, keepingVisibleLeadIn: Bool = false) {
        let range = auditionRange(for: e)
        let lead = displayTime(range.lowerBound), end = displayTime(seconds(e.endFrame))
        if keepingVisibleLeadIn, let span = leadInThroughEndHandle(of: e), viewContains(span) { return }
        let start = ViewportMath.startShowingEdit(
            start: displayTime(seconds(e.startFrame)), end: end,
            contextStart: lead, contextEnd: displayTime(range.upperBound),
            currentStart: viewStart, viewportDuration: viewDuration, audioDuration: displayDuration)
        if start != viewStart { viewStart = start }
    }

    /// Zoom so the edit and the audition context are visible.
    func reveal(_ e: ReviewEdit) {
        let ctx = auditionContext
        let s = displayTime(seconds(e.startFrame)), t = displayTime(seconds(e.endFrame))
        let want = max(4, (t - s) + 2 * ctx + 1)
        if viewDuration > want * 3 || viewDuration < want { viewDuration = want * 1.6 }
        if s - ctx < viewStart || t + ctx > viewStart + viewDuration {
            viewStart = max(0, (s + t) / 2 - viewDuration / 2)
        }
        playhead = max(0, seconds(e.startFrame) - ctx)
        // A paused selection or step lands here. Remember this row so a recreated
        // list does not scroll back to an earlier timeline click.
        if !isPlaying { playheadEditID = e.id }
    }

    /// The user played this edit (saved with the review).
    func markAuditioned(_ id: UUID) {
        guard !isBusy, var p = plan, let i = p.edits.firstIndex(where: { $0.id == id }), !p.edits[i].auditioned else { return }
        p.edits[i].auditioned = true
        plan = p
        scheduleReviewSave()
    }

    func auditionSelected(original: Bool) {
        guard let e = selectedEdit else { return }
        // long content edits: across the cut as if applied (P), or what's removed (O)
        if Self.contentKinds.contains(e.kind) {
            if original { auditionRemoved(e.id) } else { auditionAcrossCut(e.id) }
            return
        }
        // An applied content edit already removes the covered audio, so P plays it with original context.
        let covered = plan?.coveringContentEdit(of: e) != nil
        // An unapplied edit plays as if applied, on a copy of the plan.
        if !original, !covered, !e.isEnabled {
            auditionAcrossCut(e.id)
            return
        }
        playSelectedInPlan(original: original || covered)
    }

    /// Play the selected edit with context before and after, as the current plan has it
    /// (unchecked edits audible, checked ones applied). A loaded preview is stopped first,
    /// so the committed plan plays.
    private func playSelectedInPlan(original: Bool, keepsView: Bool = false) {
        guard let e = selectedEdit else { return }
        markAuditioned(e.id)
        stop()
        let range = auditionRange(for: e)
        play(from: range.lowerBound, until: range.upperBound, original: original,
             audition: .edit(e.id, sourceFrames: frame(range.lowerBound)...frame(range.upperBound)), keepsView: keepsView)
    }

    // MARK: Playback

    /// Newer playback replaces a preview that is still being built.
    private func cancelPendingPreview() {
        acrossCutTask?.cancel()
        acrossCutTask = nil
    }

    private func prepareForPlayback() {
        // A preview installs its plan with the transport stopped. A new request
        // during a running preview takes over on the committed timeline.
        if previewingPlan && isPlaying {
            stop()
            return
        }
        cancelPendingPreview()
    }

    func togglePlay() {
        if isPlaying { stop(); return }
        // paused inside an inserted gap: resume from there, not from the gap's end
        if let o = playheadOutput, o.source == playhead, let p = plan, p.gapSegment(atOutput: o.frame) != nil {
            playOutput(from: Double(o.frame) / p.sampleRate, until: nil)
        } else {
            play(from: playhead)
        }
    }

    func play(from start: Double, until end: Double? = nil, original: Bool = false,
              audition: PlaybackAudition? = nil, keepsView: Bool = false) {
        prepareForPlayback()
        guard playsAudio, let player else { return }
        player.setTrackGains(trackGains)
        player.rate = Float(playbackRate)
        do {
            try player.play(from: frame(start), until: end.map { frame($0) }, original: original)
        } catch {
            playbackError = "Playback failed: \(error.localizedDescription)"
            stop()
            return
        }
        playbackDidStart(audition: audition, keepsView: keepsView)
    }

    func playbackDidStart(audition: PlaybackAudition?, keepsView: Bool = false) {
        #if os(iOS)
        let canResume = !previewingPlan && !isClosed
        interruptionResume.withLock { $0 = canResume }
        #endif
        playbackError = nil
        playbackAudition = audition
        pendingTimelineSeekID = nil
        playbackKeepsView = keepsView
        userHoldsView = false
        listAuditionViewSpan = nil
        playheadEditCountdown = 0
        if playheadEditID != nil { playheadEditID = nil }
        if passingEditID != nil { passingEditID = nil }
        if previewingPlan, let player { syncPlaybackPosition(player) }
        isPlaying = true
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func stop() {
        cancelPendingPreview()
        player?.pause()
        if previewingPlan {
            if isPlaying, let player {
                syncPlaybackPosition(player)
            } else {
                playheadOutput = nil
            }
            previewingPlan = false
            if let plan { player?.update(plan) }
        }
        isPlaying = false
        timer?.invalidate()
        timer = nil
        playbackAudition = nil
        playbackKeepsView = false
        userHoldsView = false
        listAuditionViewSpan = nil
        playheadEditCountdown = 0
        if playheadEditID != nil { playheadEditID = nil }
        if passingEditID != nil { passingEditID = nil }
    }

    /// Solo wins over mute (as in a DAW): solo A plays only A, even if A is muted.
    var trackGains: [Float] {
        if soloA != soloB { return soloA ? [1, 0] : [0, 1] }
        return [muteA ? 0 : 1, muteB ? 0 : 1]
    }

    func updateSolo() { player?.setTrackGains(trackGains) }

    /// Apply changed level settings now (Settings → Auto Edit → Levels).
    func applyLevelSettings() {
        guard !isBusy, autoEditRun == nil, chapterFindRun == nil, let session, var p = plan else { return }
        let s = settings.settings
        guard p.settings.levelTracks != s.levelTracks || p.settings.levelTargetDB != s.levelTargetDB
                || p.settings.levelMaxBoostDB != s.levelMaxBoostDB else { return }
        p.settings.levelTracks = s.levelTracks
        p.settings.levelTargetDB = s.levelTargetDB
        p.settings.levelMaxBoostDB = s.levelMaxBoostDB
        updatePlaybackPlan(session.relevel(p))
    }

    /// The gain a track plays at (leveling plus the user's offset), as the lane shows it.
    func gainDB(_ track: Int) -> Double { plan?.effectiveGainDB(track) ?? 0 }
    /// The leveling part (Settings → Auto Edit → Levels).
    func levelGainDB(_ track: Int) -> Double { plan?.levelGainDB(track) ?? 0 }
    /// The user's offset for a whole track (added after leveling).
    func offsetDB(_ track: Int) -> Double { plan?.offsetDB(track) ?? 0 }

    /// Set a track's offset in whole dB as one undo step. Wait for any running pass to finish first.
    func setTrackGain(_ track: Int, dB: Double) {
        guard !isBusy, autoEditRun == nil, chapterFindRun == nil else { return }
        applyTrackOffset(track, dB.rounded())
    }

    /// Apply the level in the current playback position and register an inverse for just this track.
    private func applyTrackOffset(_ track: Int, _ dB: Double) {
        guard var p = plan, (0..<2).contains(track) else { return }
        let old = p.offsetDB(track)
        p.setOffsetDB(track, dB)
        guard p.offsetDB(track) != old else { return }
        undoManager?.registerUndo(withTarget: self) { $0.applyTrackOffset(track, old) }
        undoManager?.setActionName("Change Track Gain")
        plan = p
        player?.setLevels(p.trackGains)
        scheduleReviewSave()
    }

    /// How late this raw track starts, in seconds. 0 means sample 0 is timeline zero.
    func trackShiftSeconds(_ track: Int) -> Double {
        guard let p = plan, p.sampleRate > 0 else { return 0 }
        return Double(p.shiftFrames(track)) / p.sampleRate
    }

    /// Raw tracks can slide until the first edit. A running pass has to finish first.
    var canNudgeTracks: Bool {
        guard let plan, !isBusy, autoEditRun == nil, chapterFindRun == nil else { return false }
        return plan.allowsTrackNudge
    }

    /// Move a raw track later (positive) or earlier (negative) by `seconds`.
    /// Earlier stops at the start of the file. One undo step.
    func nudgeTrack(_ track: Int, by seconds: Double) {
        setTrackShift(track, seconds: trackShiftSeconds(track) + seconds)
    }

    /// Put this raw track's sample 0 at `seconds` on the shared timeline.
    func setTrackShift(_ track: Int, seconds: Double) {
        guard canNudgeTracks, var p = plan, (0..<2).contains(track) else { return }
        let frames = Int64((seconds * p.sampleRate).rounded())
        let old = p.shiftFrames(track)
        p.setTrackShift(track, frames)
        guard p.shiftFrames(track) != old else { return }
        let lane = track == 0 ? "A" : "B"
        let direction = p.shiftFrames(track) < old ? "Earlier" : "Later"
        setPlan(p, actionName: "Nudge Track \(lane) \(direction)")
    }

    private func syncPlaybackPosition(_ player: EditPlayer) {
        let position = player.playbackPosition(on: previewingPlan ? plan : nil)
        let source = seconds(position.source)
        playheadOutput = position.output.map { ($0, source) }
        playhead = source
    }

    private func tick() {
        guard let player else { return }
        if isScrubbing || pencilHoldsTimeBar {
            if !player.isPlaying { stop() }
            return
        }
        syncPlaybackPosition(player)
        if !player.isPlaying { stop(); return }
        let displayedPlayhead = displayPlayhead
        if pendingTimelineSeekID == nil, let span = listAuditionViewSpan,
           displayedPlayhead < span.lowerBound - 1.0 / rate || displayedPlayhead > span.upperBound || !viewContains(span) {
            listAuditionViewSpan = nil
        }
        if !isViewportGestureActive {
            let pagedStart = ViewportMath.pagedStart(currentStart: viewStart, playhead: displayedPlayhead,
                                                     viewportDuration: viewDuration)
            if pagedStart == viewStart { userHoldsView = false }
            if !userHoldsView && !playbackKeepsView && listAuditionViewSpan == nil {
                viewStart = pagedStart
            }
        }
        // Check which edit to keep in view about four times per second.
        // The flash updates every tick, so it starts as the playhead enters the row.
        if playheadEditCountdown == 0, pendingTimelineSeekID == nil {
            playheadEditCountdown = 7
            updatePlayheadEdit()
        } else {
            if playheadEditCountdown > 0 { playheadEditCountdown -= 1 }
            refreshPassingEdit()
        }
    }

    /// Moves the playhead without seeking the player or scrolling the edits list. `seek(to:)` finishes the scrub.
    func scrub(to t: Double) {
        isScrubbing = true
        placePlayhead(at: t)
    }

    func placePlayhead(at t: Double) {
        playhead = min(max(0, t), duration)
    }

    /// A finger can move the playing position before it commits to a timeline tap.
    func seek(to t: Double, deferringEffectsFor landingID: UUID? = nil) {
        isScrubbing = false
        pendingTimelineSeekID = nil
        placePlayhead(at: t)
        let replacesPreview = previewingPlan
        if replacesPreview {
            let target = playhead
            let wasPlaying = isPlaying
            stop()
            playhead = target
            playheadOutput = nil
            if wasPlaying { play(from: target) }
        } else {
            cancelPendingPreview()
        }
        if isPlaying {
            if !replacesPreview { player?.seek(to: frame(playhead)) }
            if !replacesPreview, let landingID {
                pendingTimelineSeekID = landingID
            } else {
                finishTimelineSeekDuringPlayback()
            }
            return
        }
        revealPausedPlayheadEdit()
    }

    func resolveTimelineSeek(_ landingID: UUID, tapped: Bool) {
        guard pendingTimelineSeekID == landingID else { return }
        pendingTimelineSeekID = nil
        if tapped, isPlaying { finishTimelineSeekDuringPlayback() }
    }

    private func finishTimelineSeekDuringPlayback() {
        // A timeline click returns viewport paging to ordinary playback.
        playbackKeepsView = false
        userHoldsView = false
        listAuditionViewSpan = nil
        let before = playheadEditID
        updatePlayheadEdit()
        timelineSeekJumpsList = playheadEditID != before
    }

    func revealPausedPlayheadEdit() {
        // Paused: a click on the ruler or an empty stretch still brings the edit
        // at that time into the list. A click inside the selected edit stays on
        // that row when another edit overlaps it.
        let id = Self.pausedEditToReveal(in: visibleEdits, at: frame(playhead), selected: selectedEditID)
        if id != playheadEditID { playheadEditID = id }
        if passingEditID != nil { passingEditID = nil }
        pausedPlayheadRevision &+= 1
    }

    // MARK: Viewport

    func zoom(by factor: Double, around anchor: Double? = nil) {
        let z = ViewportMath.zoomed(start: viewStart, duration: viewDuration, factor: factor,
                                    anchor: anchor ?? displayPlayhead, audioDuration: displayDuration)
        viewDuration = z.duration
        viewStart = z.start
    }

    func pan(by seconds: Double) {
        viewStart = max(0, min(viewStart + seconds, max(0, displayDuration - viewDuration)))
    }

    func holdViewAfterPan() {
        if isPlaying { userHoldsView = true }
    }

    func zoomToFit() {
        let f = ViewportMath.fitted(audioDuration: displayDuration)
        viewStart = f.start; viewDuration = f.duration
    }

    // MARK: Waveform data

    /// Interleaved min/max envelope for `columns` pixel columns of a displayed-time range.
    func peaks(track: Int, columns: Int, start: Double, duration: Double) -> [Float] {
        guard let session, columns > 0 else { return [] }
        let bucket = max(1, Int(duration * rate / Double(columns)))
        let shift = plan?.shiftFrames(track) ?? 0
        let movedFrom = (plan?.moves ?? []).filter { $0.track == track }.map { $0.startFrame..<$0.endFrame }
        guard collapsed else {
            var out = session.peaks(track: track, startFrame: frame(start), bucketFrames: bucket, count: columns, shift: shift)
            if !movedFrom.isEmpty {   // audio that moved away is gone from here
                for c in 0..<columns where movedFrom.contains(where: { $0.contains(frame(start) + Int64(c * bucket)) }) {
                    out[2 * c] = 0; out[2 * c + 1] = 0
                }
            }
            return out
        }
        // edited timeline: each column starts at its own source position; inserted
        // room is silent; moved clips show at their destination
        var out = [Float](repeating: 0, count: 2 * columns)
        guard let plan else { return out }
        let colDur = duration / Double(columns)
        let clips = plan.moves.filter { $0.track == track }.map { ($0, plan.destination($0)) }
        for c in 0..<columns {
            let o = frame(start + Double(c) * colDur)
            if plan.gapSegment(atOutput: o) == nil {
                let s = frame(sourceTime(start + Double(c) * colDur))
                if !movedFrom.contains(where: { $0.contains(s) }) {   // moved-away audio is blank
                    let p = session.peaks(track: track, startFrame: s, bucketFrames: bucket, count: 1, shift: shift)
                    out[2 * c] = p[0]; out[2 * c + 1] = p[1]
                }
            }
            for (m, dest) in clips where o >= dest && o < dest + m.lengthFrames {
                let p = session.peaks(track: track, startFrame: m.startFrame + (o - dest), bucketFrames: bucket, count: 1, shift: shift)
                out[2 * c] = min(out[2 * c], p[0]); out[2 * c + 1] = max(out[2 * c + 1], p[1])
            }
        }
        return out
    }

    /// Informational footer message (replaces the last-action note).
    func note(_ message: String) { lastAction = message }

    // MARK: Closing

    /// Closing on iPad detaches the edit so late work cannot update the review log.
    @ObservationIgnored var detachesOnClose: Bool = {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }()
    /// Set by `close()` when it detaches the edit.
    @ObservationIgnored private(set) var isClosed = false
    @ObservationIgnored var pendingChapterTitle: (id: UUID, text: String)?
    @ObservationIgnored var pendingChapterURL: (id: UUID, text: String)?
    /// An export is rendering, as indicated by the status set by `export`.
    var isRendering: Bool { status == .busy("Rendering…") }

    /// Save and export what is still in the fields without changing a running pass's plan
    /// or adding undo steps while the user types.
    private var planWithPendingChapterEdits: EditPlan? {
        guard detachesOnClose, var copy = plan else { return plan }
        if let pending = pendingChapterTitle, let i = copy.chapters.firstIndex(where: { $0.id == pending.id }) {
            let title = pending.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if title != copy.chapters[i].title { Self.applyChapterTitle(title, to: &copy.chapters[i]) }
        }
        if let pending = pendingChapterURL, let i = copy.chapters.firstIndex(where: { $0.id == pending.id }) {
            Self.applyChapterURL(pending.text, to: &copy.chapters[i])
        }
        return copy
    }

    private func commitPendingChapterEdits() {
        if let pending = pendingChapterTitle,
           let mark = plan?.chapters.first(where: { $0.id == pending.id }),
           mark.title != pending.text.trimmingCharacters(in: .whitespacesAndNewlines) {
            renameChapter(pending.id, to: pending.text)
        }
        if let pending = pendingChapterURL { setChapterURL(pending.id, to: pending.text) }
    }

    /// Save the edit and stop playback. Keep a detaching edit open during a render
    /// or when the final save sets `reviewSaveError`.
    func close() -> Bool {
        guard detachesOnClose else {
            cancelSpokenOptions()
            cancelNotesAttachment()
            saveReviewNow()
            stop()
            return true
        }
        if isRendering { return false }
        reviewSaveError = nil   // only this save decides
        if !isBusy { commitPendingChapterEdits() }
        saveReviewNow()
        if reviewSaveError != nil { return false }
        pendingChapterTitle = nil
        pendingChapterURL = nil
        isClosed = true
        cancelSpokenOptions()
        cancelNotesAttachment()
        #if os(iOS)
        interruptionResume.withLock { $0 = false }
        #endif
        saveTask?.cancel()
        viewSaveTask?.cancel()
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
        terminationObserver = nil
        stop()
        return true
    }

    // MARK: Review labels

    /// Application Support/AutoEdit/Reviews: one file per pair of sources, rewritten on every change.
    nonisolated static var reviewsDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AutoEdit/Reviews", isDirectory: true)
    }

    var reviewCounts: [String: Int] {
        guard let plan else { return [:] }
        return ReviewLog(plan: plan, app: "CastSnip", exported: exported).counts
    }

    @ObservationIgnored private var restoredView = false
    @ObservationIgnored private var viewSaveTask: Task<Void, Never>?
    @ObservationIgnored private var terminationObserver: NSObjectProtocol?

    /// Zoom/scroll changes are saved a moment after they settle (not on every frame).
    private func scheduleViewSave() {
        guard plan != nil, !isClosed else { return }
        viewSaveTask?.cancel()
        viewSaveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if !Task.isCancelled { saveReviewNow() }
        }
        if terminationObserver == nil {   // also save the latest view when the app quits
            #if os(macOS)
            let quit = NSApplication.willTerminateNotification
            #else
            let quit = UIApplication.didEnterBackgroundNotification   // iPad: the app may be ended once in the background
            #endif
            terminationObserver = NotificationCenter.default.addObserver(forName: quit,
                                                                         object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.saveReviewNow() }
            }
        }
    }

    func scheduleReviewSave() {
        guard !isClosed else { return }
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            if !Task.isCancelled { saveReviewNow() }
        }
    }

    /// Off in tests: no audio device is used (starting playback can block in a test host).
    @ObservationIgnored var playsAudio = true

    /// Off in tests: nothing is written to the review folder.
    @ObservationIgnored var savesReviews = true

    #if os(iOS)
    @ObservationIgnored var didSaveReview: ((String, Int64?) -> Void)?
    #endif

    /// Keeps a backup of an existing review log this session did not restore, including an unreadable log.
    @ObservationIgnored var keepsUnrestoredReviewLog: Bool = {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }()

    /// Folder for loading and saving reviews. Tests can use a temporary folder.
    @ObservationIgnored var reviewsFolder: URL = MultitrackEditorModel.reviewsDirectory

    /// Staging folders already swept for files left by an earlier run.
    @ObservationIgnored private static var sweptStagingFolders: Set<String> = []

    func saveReviewNow() {
        guard !isClosed else { return }
        saveReview(planWithPendingChapterEdits)
    }

    private func saveReview(_ plan: EditPlan?) {
        // A session with a review file rewrites it even after the last edits are cleared.
        guard savesReviews, let plan, reviewLogURL != nil || !plan.edits.isEmpty || !plan.deletedEdits.isEmpty
                || !plan.silenceMutes.isEmpty || !plan.chapters.isEmpty || !plan.moves.isEmpty || !plan.gaps.isEmpty
                || notes != nil || plan.trackOffsetDB.contains(where: { $0 != 0 }) || plan.hasTrackShift || tightenActive
                || !plan.tightenOverrides.isEmpty else { return }
        let dir = reviewsFolder
        let url = dir.appendingPathComponent(ReviewLog.fileName(for: plan.sources))
        // The log is written whole into `.staging` and published with one rename.
        let staging = dir.appendingPathComponent(".staging", isDirectory: true)
        let stagingPath = staging.standardizedFileURL.path
        let staged = staging.appendingPathComponent(UUID().uuidString + ".json")
        do {
            if !Self.sweptStagingFolders.contains(stagingPath) {
                do {
                    try FileManager.default.removeItem(at: staging)
                } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                    // Confirm the folder itself is missing before counting the sweep as complete.
                    var info = stat()
                    guard lstat(staging.path, &info) != 0, errno == ENOENT else { throw error }
                }
                Self.sweptStagingFolders.insert(stagingPath)
            }
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            var log = ReviewLog(plan: plan, app: "CastSnip", exported: exported)
            log.tightenApplied = tightenActive   // Tighten ran (and was not cleared), even with no cuts
            log.attach(notes)
            let content = SavedContent(plan: plan, notesSHA256: notes?.sha256, tightenActive: tightenActive)
            log.changed = content == savedContent ? savedContentChanged : log.updated
            log.view = .init(start: viewStart, duration: viewDuration, playhead: playhead, selectedEdit: selectedEditID)
            let marks = trackURLs.compactMap { try? $0.bookmarkData(options: SecurityScopedBookmarkStore.creationOptions, includingResourceValuesForKeys: nil, relativeTo: nil) }
            log.trackBookmarks = marks.count == 2 ? marks : nil
            try log.write(to: staged)
            if keepsUnrestoredReviewLog, reviewLogURL == nil, FileManager.default.fileExists(atPath: url.path) {
                // Keep the original at its restore path until the staged log replaces it.
                let stamp = Int(Date().timeIntervalSince1970)
                let backup = url.deletingPathExtension().appendingPathExtension("\(stamp).bak")
                guard link(url.path, backup.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                note("The earlier saved edit for these tracks was kept as a backup")
            }
            guard rename(staged.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            reviewLogURL = url
            savedContent = content
            savedContentChanged = log.changed
            reviewSaveError = nil
            restoredChapterArtKnown = true
            if let pendingMetadataReturn {
                pendingMetadataReturn.request.commit(pendingMetadataReturn.baseline)
                self.pendingMetadataReturn = nil
            }
            #if os(iOS)
            let outputFrame = playheadOutput.flatMap { position -> Int64? in
                guard position.source == playhead, let room = plan.gapSegment(atOutput: position.frame),
                      seconds(room.sourceStart) == playhead else { return nil }
                return position.frame
            }
            didSaveReview?(url.lastPathComponent, outputFrame)
            #endif
        } catch {
            try? FileManager.default.removeItem(at: staged)
            reviewSaveError = "Could not save review labels: \(error.localizedDescription)"
        }
    }

    /// ⌘S: save now (edits autosave anyway) and confirm in the footer.
    func saveNow() {
        saveReviewNow()
        if reviewLogURL != nil, reviewSaveError == nil {
            lastAction = "Saved " + Date().formatted(date: .omitted, time: .shortened) + ". Reopen these tracks to continue."
        }
    }

    // MARK: Saved edits

    struct SavedEdit: Identifiable, Sendable {
        var url: URL
        var log: ReviewLog
        var id: URL { url }
        var title: String { log.sources.map { URL(fileURLWithPath: $0.path).deletingPathExtension().lastPathComponent }.joined(separator: " + ") }
        var canReopen: Bool { log.trackBookmarks?.count == 2 }

        /// When it was saved and how far the review got, for the start screens.
        var summary: String {
            let reviewed = log.records.filter { $0.decision != nil }.count
            return "Saved \(log.updated.formatted(date: .abbreviated, time: .shortened)) · \(log.records.count.formatted()) edits · \(reviewed.formatted()) reviewed"
        }
    }

    nonisolated static func savedEdit(for sources: [SourceInfo], in folder: URL = reviewsDirectory) -> SavedEdit? {
        let url = folder.appendingPathComponent(ReviewLog.fileName(for: sources))
        guard let log = try? ReviewLog.read(url) else { return nil }
        return SavedEdit(url: url, log: log)
    }

    /// Saved edits, newest first (for the start screen).
    nonisolated static func savedEdits(in folder: URL = reviewsDirectory) -> [SavedEdit] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.lastPathComponent.hasPrefix("review-") && $0.pathExtension == "json" }
            .compactMap { url in (try? ReviewLog.read(url)).map { SavedEdit(url: url, log: $0) } }
            .sorted { $0.log.updated > $1.log.updated }
    }

    /// Both tracks of a saved edit in track order, or nil when either can't be found.
    nonisolated static func reopenURLs(_ saved: SavedEdit, importedFolder: URL? = nil) -> [URL]? {
        resolveReopenTracks(saved, importedFolder: importedFolder)?.urls
    }

    struct ReopenedTracks: Sendable {
        let urls: [URL]
        let scopedURLs: [URL]

        nonisolated func stopAccessing() {
            for url in scopedURLs { url.stopAccessingSecurityScopedResource() }
        }
    }

    /// When there is an Imported folder, both a bookmark and a local copy must match the saved audio.
    nonisolated static func resolveReopenTracks(_ saved: SavedEdit, importedFolder: URL?) -> ReopenedTracks? {
        let marks = saved.log.trackBookmarks.flatMap { $0.count == 2 ? $0 : nil }
        var urls: [URL] = []
        var scopedURLs: [URL] = []
        defer {
            if urls.count != 2 {
                for url in scopedURLs { url.stopAccessingSecurityScopedResource() }
            }
        }
        for track in 0..<2 {
            if importedFolder != nil && Task.isCancelled { return nil }
            var stale = false
            if let mark = marks?[track],
               let u = try? URL(resolvingBookmarkData: mark, options: SecurityScopedBookmarkStore.resolutionOptions, relativeTo: nil,
                                bookmarkDataIsStale: &stale) {
                let scoped = u.startAccessingSecurityScopedResource()
                if importedFolder == nil || matchesSavedTrack(u, track, of: saved.log) {
                    if scoped { scopedURLs.append(u) }
                    urls.append(u)
                    continue
                }
                if scoped { u.stopAccessingSecurityScopedResource() }
            }
            guard let importedFolder, let u = importedTrack(track, of: saved.log, in: importedFolder) else { return nil }
            urls.append(u)
        }
        return ReopenedTracks(urls: urls, scopedURLs: scopedURLs)
    }

    /// The file in `folder` with the saved track's name and contents. A saved edit restores only
    /// onto the audio it was made from, so another recording with the same name doesn't count.
    nonisolated private static func importedTrack(_ track: Int, of log: ReviewLog, in folder: URL) -> URL? {
        guard log.sources.indices.contains(track) else { return nil }
        let url = folder.appendingPathComponent(URL(fileURLWithPath: log.sources[track].path).lastPathComponent)
        return matchesSavedTrack(url, track, of: log) ? url : nil
    }

    nonisolated private static func matchesSavedTrack(_ url: URL, _ track: Int, of log: ReviewLog) -> Bool {
        log.sources.indices.contains(track) && (try? AudioDigest.sha256(url)) == log.sources[track].sha256
    }

    private static func askToContinue(_ log: ReviewLog) -> Bool {
        #if os(iOS)
        return true   // iPad (multitrack editing arrives in Phase 2.6): pick up the saved edit
        #else
        let alert = NSAlert()
        alert.messageText = "Continue your saved edit?"
        let decided = log.records.filter { $0.decision != nil }.count
        alert.informativeText = "Saved \(log.updated.formatted(date: .abbreviated, time: .shortened)): \(log.records.count) edits, \(decided) of them reviewed by you. Start Over keeps the old save as a backup."
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Start Over")
        return alert.runModal() == .alertFirstButtonReturn
        #endif
    }

    nonisolated private static func setAside(_ url: URL) {
        let stamp = Int(Date().timeIntervalSince1970)
        try? FileManager.default.moveItem(at: url, to: url.deletingPathExtension().appendingPathExtension("\(stamp).bak"))
    }

    // MARK: Export

    @ObservationIgnored private var pendingMixConfirmation: UUID?

    /// Review chapter-less edits before mixing. The answer belongs to the session that asked.
    func confirmMixAndFinish(ask: (@MainActor (DialogRequest) -> Void)? = nil,
                             showInspector: @escaping () -> Void, mix: @escaping () -> Void) {
        guard !isClosed, !isBusy, notesProgress == nil, let session, plan != nil,
              autoEditRun == nil, chapterFindRun == nil, !showsShortcuts,
              pendingMixConfirmation == nil else { return }
        if chapters.contains(where: { $0.status == .accepted }) {
            mix()
            return
        }

        let pending = pendingChapterCount
        let message = pending == 0
            ? "Find chapters before mixing, or continue without chapters."
            : "\(pending) chapter suggestion\(pending == 1 ? " is" : "s are") waiting for review."
        let confirmation = UUID()
        pendingMixConfirmation = confirmation
        let request = DialogRequest(
            title: "This edit has no chapters",
            message: message + (notes == nil ? "" : " The attached notes’ titles, links and art need chapters."),
            choices: [.init(title: pending == 0 ? "Find Chapters" : "Review Chapters", role: nil),
                      .init(title: "Mix Without Chapters", role: nil),
                      .init(title: "Cancel", role: .cancel)],
            answer: { [weak self] choice in
                guard let self, self.pendingMixConfirmation == confirmation else { return }
                self.pendingMixConfirmation = nil
                guard !self.isClosed, !self.isBusy, self.notesProgress == nil, self.session === session,
                      self.plan != nil, self.autoEditRun == nil, self.chapterFindRun == nil,
                      !self.showsShortcuts else { return }
                switch choice {
                case 0:
                    self.inspectorTab = .chapters
                    showInspector()
                    if pending == 0 { self.detectChapters() }
                case 1:
                    mix()
                default:
                    break
                }
            }
        )
        if let ask { ask(request) }
        else { PlatformDialog.ask(request.title, message: request.message, choices: request.choices, done: request.answer) }
    }

    func export(_ output: AutoEditSession.Output, then: @escaping (AutoEditSession.RenderReport) -> Void) {
        guard notesProgress == nil else { return }
        endTouchDrag?()
        guard let session, let current = planWithPendingChapterEdits else { return }
        status = .busy("Rendering…")
        renderExport(current, session: session, tighten: exportTightenSettings, to: output, then: then)
    }

    private func renderExport(_ editorPlan: EditPlan, session: AutoEditSession, tighten: AutoEditSettings?, to output: AutoEditSession.Output,
                              then: @escaping (AutoEditSession.RenderReport) -> Void) {
        let plan = exportPlan(editorPlan)
        let sourceTranscript: Transcript?
        if case .mix = output {
            sourceTranscript = transcript ?? Self.savedTranscript(for: plan.sources)
        } else {
            sourceTranscript = nil
        }
        // The finished export writes the notes and Tighten state the export started with.
        let sourceNotes = notes
        let editorTightened = tightenActive
        let job = tracksBackgroundWork ? backgroundWork.beginUncancellable("Rendering…") : nil
        Task.detached(priority: .userInitiated) {
            do {
                let rendered = tighten.map { Self.tightenedForExport(plan, session: session, settings: $0) } ?? plan
                let report = try session.render(rendered, to: output)
                await MainActor.run {
                    self.exported = true
                    self.saveReviewNow()
                    if case .twoTracks(let dir) = output {
                        // Keep the editor's review labels and map chapter times through the rendered pause cuts.
                        var reviewed = editorPlan
                        reviewed.settings = rendered.settings
                        reviewed.tightenCuts = rendered.tightenCuts
                        reviewed.updateSegments()
                        var log = ReviewLog(plan: reviewed, app: "CastSnip", exported: true)
                        log.tightenApplied = tighten != nil || editorTightened
                        log.attach(sourceNotes)
                        try? log.write(to: dir.appendingPathComponent(ReviewLog.fileName(for: reviewed.sources)))
                    }
                    if case .mix(let url) = output {
                        // WAV markers carry only titles: links go in a sidecar the main editor reads on open
                        // with the notes and each chapter's topic, and the transcript on the mix's timeline,
                        // so the main window offers the same title options without notes or transcribing again
                        var sidecar = ChapterSidecar(plan: rendered, cues: rendered.chapterCues(), notes: sourceNotes)
                        sidecar.editorChapters = editorPlan.chapters
                        if (try? sidecar.write(to: ChapterSidecar.url(forMix: url))) != nil,
                           let review = self.reviewFileName {
                            MixOrigin.recordRenderedMix(file: url, review: review, sidecar: sidecar,
                                                       defaults: self.settings.defaults)
                        }
                        let transcriptURL = ChapterSidecar.transcriptURL(forMix: url)
                        try? FileManager.default.removeItem(at: transcriptURL)
                        if let source = sourceTranscript {
                            try? ChapterTranscript(edited: source, plan: rendered).write(to: transcriptURL)
                        }
                    }
                    self.status = .ready
                    if let job { self.backgroundWork.end(job) }
                    then(report)
                }
            } catch {
                await MainActor.run {
                    if let job { self.backgroundWork.end(job, success: false) }
                    self.status = .failed("\(error)")
                }
            }
        }
    }
}
