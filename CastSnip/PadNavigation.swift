//
//  PadNavigation.swift
//  CastSnip
//
//  iPad navigation decisions, kept apart from the views so they can be tested:
//  what an incoming file (Open in… / Share) does, whether the last episode is restored
//  at launch, what tapping a row in the Imported list does, and what a Save that has to
//  encode waits for.
//

import AutoEditKit
import Foundation
import Observation

enum PadNavigation {
    /// What happens to a file that arrives from another app, after it's copied into Imported.
    enum Incoming: Equatable {
        /// An MP3: open it in the metadata editor (switching from any open episode).
        case openInEditor(URL)
        /// Anything else (a WAV/M4A/AIFF host track): show the Imported list with it highlighted.
        case showInImported(URL)
    }

    static func incoming(_ imported: URL) -> Incoming {
        AudioFile.isMP3(imported) ? .openInEditor(imported) : .showInImported(imported)
    }

    /// Steps to leave the open episode (to switch files or go back to the Imported list).
    enum LeaveStep: Equatable {
        /// Write the edits into the app's own MP3 copy (as when the app goes to the background).
        case autosave
        /// Keep the edits in the episode's draft.
        case keepDraft
        /// Ask Save / Don't Save / Cancel when keeping the edits failed.
        case ask
        case leave
    }

    static func leave(hasUnsavedChanges: Bool, canAutosave: Bool) -> [LeaveStep] {
        guard hasUnsavedChanges else { return [.leave] }
        return canAutosave ? [.autosave, .leave] : [.keepDraft, .leave]
    }

    /// Continue with the remaining steps after a successful autosave.
    /// If the file write failed, try keeping a draft.
    static func afterAutosave(written: Bool, remaining: [LeaveStep]) -> [LeaveStep] {
        written ? remaining : [.keepDraft, .leave]
    }

    static func afterKeepingDraft(written: Bool, remaining: [LeaveStep]) -> [LeaveStep] {
        written ? remaining : [.ask]
    }

    /// Where an autosave may write: the file the loaded episode came from, and only while that
    /// is also the file the window is on. Right after another file is opened the window already
    /// names the new file while the old episode is still loaded; writing then would put the old
    /// episode's audio and tags into the new file, so there is no target until the load is done.
    static func autosaveTarget(window: URL?, loaded: URL?) -> URL? {
        guard let loaded else { return nil }
        guard let window else { return loaded }
        return window.standardizedFileURL == loaded.standardizedFileURL ? loaded : nil
    }

    private static let dropAudioFormats: [(identifier: String, preferredExtension: String, extensions: Set<String>)] = [
        ("public.mp3", "mp3", ["mp3"]),
        ("com.microsoft.waveform-audio", "wav", ["wav", "wave"]),
        ("public.aiff-audio", "aiff", ["aiff", "aif"]),
        ("public.aifc-audio", "aifc", ["aifc"]),
        ("public.mpeg-4-audio", "m4a", ["m4a"]),
    ]

    static let dropAudioTypeIdentifiers = dropAudioFormats.map(\.identifier) + ["public.audio"]

    /// Uses only the last path component of the suggested name so the copy stays in its holding
    /// folder. The provider's format takes precedence over the temporary file's suffix.
    static func stagedDropName(suggested: String?, temporary: URL?, typeIdentifier: String = "public.audio") -> String {
        let suggestedName = suggested.map { ($0 as NSString).lastPathComponent } ?? ""
        let usesSuggestedName = !["", ".", "..", "/"].contains(suggestedName)
        let name = usesSuggestedName ? suggestedName : (temporary?.lastPathComponent ?? "Dropped audio")
        let nameExtension = (name as NSString).pathExtension.lowercased()
        let temporaryExtension = temporary?.pathExtension ?? ""
        let lowercasedTemporaryExtension = temporaryExtension.lowercased()
        let format = dropAudioFormats.first { $0.identifier == typeIdentifier }
            ?? dropAudioFormats.first { $0.extensions.contains(lowercasedTemporaryExtension) }
        guard let format,
              !format.extensions.contains(nameExtension) else { return name }

        let extensionToUse = format.extensions.contains(lowercasedTemporaryExtension)
            ? temporaryExtension : format.preferredExtension
        // A dotted suggested title can end in something like "1.5".
        let hasAudioExtension = dropAudioFormats.contains { $0.extensions.contains(nameExtension) }
        let stem = usesSuggestedName && !hasAudioExtension ? name : (name as NSString).deletingPathExtension
        return stem + "." + extensionToUse
    }

    /// What a tap on an Imported row does: open the file, or (in Select mode) toggle it for a
    /// host-track pair (at most two).
    static func tap(_ url: URL, selecting: Bool, selection: inout Set<URL>) -> URL? {
        guard selecting else { return url }
        if selection.contains(url) {
            selection.remove(url)
        } else if selection.count < 2 {
            selection.insert(url)
        }
        return nil
    }

    /// Edit Host Tracks needs exactly two checked files (track A and track B).
    static func canEditHostTracks(selectedCount: Int) -> Bool { selectedCount == 2 }

    /// Where a saved edit's Continue row goes.
    struct ContinueTarget: Equatable {
        /// The latest complete mix, unless its kept draft cannot be read.
        var mix: URL?
        /// The draft is newer than the last change to the multitrack edit.
        var opensMetadata = false
        /// The mix has a readable kept draft, even if the multitrack edit is newer.
        var hasKeptDraft = false

        /// The row's second line.
        func detail(_ summary: String) -> String {
            "\(opensMetadata ? "Metadata" : "Multitrack edit") · \(summary)"
        }
    }

    @MainActor
    static func continueTarget(for saved: MultitrackEditorModel.SavedEdit, drafts: EditDrafts,
                               mixes root: URL = MixCache.directory) -> ContinueTarget {
        let review = saved.url.lastPathComponent
        guard let mix = HiddenMix.latest(forReview: review, in: root),
              HiddenMix.isComplete(mix, review: review, in: root) else { return ContinueTarget() }
        switch drafts.keptStatus(for: mix) {
        case .none:
            return ContinueTarget(mix: mix)
        case .readable(let kept):
            return ContinueTarget(mix: mix, opensMetadata: kept > (saved.log.changed ?? saved.log.updated),
                                  hasKeptDraft: true)
        case .unreadable:
            return ContinueTarget()
        }
    }

    /// The mix a tap opens now, or nil for the multitrack editor. The draft can be resolved, or the mix
    /// removed, after the row was drawn. The menu can also open a mix whose draft is not newer.
    @MainActor
    static func continueMix(for saved: MultitrackEditorModel.SavedEdit, shown: ContinueTarget, fromMenu: Bool = false,
                            drafts: EditDrafts, mixes root: URL = MixCache.directory) -> URL? {
        let now = continueTarget(for: saved, drafts: drafts, mixes: root)
        return now.opensMetadata || (fromMenu && now == shown) ? now.mix : nil
    }
}

/// Launch: the last edit or episode comes back only when the app wasn't opened with a file.
/// Open in… on a cold launch delivers its URL shortly after the window appears, so restore
/// waits for a moment and steps aside if a URL arrived (or something was opened).
@MainActor
@Observable
final class LaunchRestoreGate {
    /// How long a cold launch waits for an incoming URL before restoring.
    static let grace: Duration = .milliseconds(700)

    enum Loading: Equatable {
        case edit, episode

        var title: String {
            switch self {
            case .edit: "Opening your edit…"
            case .episode: "Opening your episode…"
            }
        }
    }

    private(set) var loading: Loading?
    private var incomingArrived = false
    private(set) var decided = false

    init(defaults: UserDefaults? = nil, paths: ContainerPaths = .init()) {
        guard let defaults else { return }
        if SessionRestore.multitrack(defaults: defaults) != nil {
            loading = .edit
        } else if SessionRestore.load(defaults: defaults, paths: paths) != nil {
            loading = .episode
        }
    }

    func noteIncoming() { incomingArrived = true }

    func cancel() {
        decided = true
        loading = nil
    }

    func finish(_ target: Loading) {
        if loading == target { loading = nil }
    }

    /// True once, at the end of the grace period, when nothing came in and nothing is open.
    func shouldRestore(somethingOpen: Bool) -> Bool {
        guard !decided else { return false }
        decided = true
        if incomingArrived || somethingOpen {
            loading = nil
            return false
        }
        return true
    }
}

/// A Save that has to encode first (the episode is a WAV, AIFF or M4A). Opening another
/// file or going back to Episodes waits for a tagged MP3 from the matching encode request.
@MainActor
final class SaveByEncoding {
    private var pending: (id: UUID, started: Bool, done: (Bool) -> Void)?

    var isWaiting: Bool { pending != nil }

    /// Save opened the encode options. A newer Save resolves the previous one as unsaved.
    func begin(_ id: UUID, done: @escaping (Bool) -> Void) {
        let previous = pending
        pending = (id, false, done)
        previous?.done(false)
    }

    /// Encode was tapped in this Save's options. The Save now waits for its result.
    func encodeStarted(_ id: UUID) -> Bool {
        guard let pending, pending.id == id, !pending.started else { return false }
        self.pending?.started = true
        return true
    }

    /// Closing the options without choosing Encode ends the Save.
    func optionsClosed(_ id: UUID) {
        guard pending?.started == false else { return }
        finish(id, saved: false)
    }

    /// A separate export can finish while a Save is waiting to use the current episode.
    func canOpenOutput(for id: UUID?) -> Bool { pending?.id == id }

    func finish(_ id: UUID?, written: URL, includeTags: Bool) {
        finish(id, saved: includeTags && AudioFile.isMP3(written))
    }

    func finish(_ id: UUID?, saved: Bool) {
        guard let id, let pending, pending.id == id else { return }
        self.pending = nil
        pending.done(saved)
    }
}
