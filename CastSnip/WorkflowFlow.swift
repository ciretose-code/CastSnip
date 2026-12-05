//
//  WorkflowFlow.swift
//  CastSnip
//
//  The start screen's Edit → Finish workflow: which lane each host track fills,
//  the stage copy, and when the iPad funnel collapses to a strip. Kept apart from
//  the views so it can be tested.
//

import Foundation

enum Lane: Equatable { case a, b }

/// The two host-track lanes of the start screen. Host A is the name-sorted first track.
struct HostLanes: Equatable {
    let a: URL?
    let b: URL?

    static let empty = HostLanes(a: nil, b: nil)

    private init(a: URL?, b: URL?) { self.a = a; self.b = b }

    /// Mac: a single dropped track waiting for its partner fills lane A.
    init(pending: URL?) { self.init(a: pending, b: nil) }

    /// iPad: the files checked in the Imported list, in name order (the list caps it at two).
    init(selection: Set<URL>) {
        let ordered = Workspace.ordered(Array(selection))
        self.init(a: ordered.first, b: ordered.count > 1 ? ordered[1] : nil)
    }

    var filledCount: Int { (a == nil ? 0 : 1) + (b == nil ? 0 : 1) }
    var isComplete: Bool { filledCount == 2 }
    var nextEmptyLane: Lane? { a == nil ? .a : (b == nil ? .b : nil) }
}

enum WorkflowCopy {
    static let editLabel = "Step 1 · Edit"
    static let finishLabel = "Step 2 · Finish"
    static let editTitle = "Edit the host tracks"
    static let editDetail = "Drop both hosts' raw tracks here to remove silence, fillers and long pauses, then review every edit."
    static let finishTitle = "Get it ready to share"
    static let finishDetail = "One finished episode in, a tagged MP3 out."
    static let finishRows: [(title: String, detail: String)] = [
        ("Episode title & summary", "From an on-device transcript"),
        ("Chapters & chapter art", "Suggested starts and titles, art from the linked articles"),
    ]
    static let encodeChip = "Encode MP3"
    static let skipHeading = "Already have a finished mix?"
    static let skipDetail = "Drop one audio file to jump straight to Finish."
    static let chooseHeading = "Choose the host tracks"
    static let chooseDetail = "Or drop both files on the Edit card."
    static let continueHeading = "Continue where you left off"
    static func pendingHint(_ name: String) -> String { "\(name) added. Now drop the other host's track." }
    static let padFinishHint = "Tap a file below to open it in Finish."
    static let padSelectHint = "Tap Select to pick two host tracks for Edit."
}

enum PadFunnelLayout {
    /// More imported files than this and the funnel shrinks so the list keeps the room.
    static let compactAfterFiles = 6

    static func isCompact(fileCount: Int, narrow: Bool) -> Bool {
        narrow || fileCount > compactAfterFiles
    }
}

/// Sizes for the Mac flow canvas: two equal columns with a gap for the merge connector,
/// centered in the window.
enum FlowLayoutMetrics {
    static let gap: CGFloat = 80
    static let outerPadding: CGFloat = 32
    static let minColumn: CGFloat = 300
    static let maxColumn: CGFloat = 440
    /// Height of the dashed action boxes: a heading and two lines of detail.
    static let boxHeight: CGFloat = 80

    static func columnWidth(available: CGFloat) -> CGFloat {
        min(maxColumn, max(minColumn, (available - gap - outerPadding * 2) / 2))
    }
}
