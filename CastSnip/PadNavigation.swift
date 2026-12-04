//
//  PadNavigation.swift
//  CastSnip
//
//  iPad navigation decisions, kept apart from the views so they can be tested:
//  what an incoming file (Open in… / Share) does, whether the last episode is restored
//  at launch, and what tapping a row in the Imported list does.
//

import Foundation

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
        /// Ask Save / Don't Save / Cancel (edits that can't be written in place).
        case ask
        case leave
    }

    static func leave(hasUnsavedChanges: Bool, canAutosave: Bool) -> [LeaveStep] {
        guard hasUnsavedChanges else { return [.leave] }
        return canAutosave ? [.autosave, .leave] : [.ask]
    }

    /// What is left to do once the autosave step has run. When the edits were written, the
    /// rest of the plan stands. When they weren't (the write failed), ask instead of leaving,
    /// so the edits are never dropped without a word.
    static func afterAutosave(written: Bool, remaining: [LeaveStep]) -> [LeaveStep] {
        written ? remaining : [.ask]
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
}

/// Launch: the last episode comes back only when the app wasn't opened with a file.
/// Open in… on a cold launch delivers its URL shortly after the window appears, so restore
/// waits for a moment and steps aside if a URL arrived (or something was opened).
@MainActor
final class LaunchRestoreGate {
    /// How long a cold launch waits for an incoming URL before restoring.
    static let grace: Duration = .milliseconds(700)

    private(set) var incomingArrived = false
    private var decided = false

    func noteIncoming() { incomingArrived = true }

    /// True once, at the end of the grace period, when nothing came in and nothing is open.
    func shouldRestore(somethingOpen: Bool) -> Bool {
        guard !decided else { return false }
        decided = true
        return !incomingArrived && !somethingOpen
    }
}
