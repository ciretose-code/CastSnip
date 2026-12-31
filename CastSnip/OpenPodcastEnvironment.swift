//
//  OpenPodcastEnvironment.swift
//  CastSnip
//

import SwiftUI

private struct OpenPodcastKey: EnvironmentKey {
    static let defaultValue: (URL) -> Void = { _ in }
}

private struct OpenPodcastPanelKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

/// Document actions the editor toolbar can trigger; the app scene owns the implementations.
struct DocumentActions {
    var save: () -> Void = {}
    var encode: () -> Void = {}
    var exportAirchecks: () -> Void = {}
    #if os(iOS)
    var continueMultitrack: (MultitrackEditorModel.SavedEdit) -> Void = { _ in }
    var backToMultitrack: (MultitrackEditorModel.SavedEdit) -> Void = { _ in }
    /// The metadata editor's Share button. Nil while sharing is unavailable.
    var share: (() -> Void)?
    #endif
}

private struct DocumentActionsKey: EnvironmentKey {
    static let defaultValue = DocumentActions()
}

extension EnvironmentValues {
    var documentActions: DocumentActions {
        get { self[DocumentActionsKey.self] }
        set { self[DocumentActionsKey.self] = newValue }
    }

    var openPodcast: (URL) -> Void {
        get { self[OpenPodcastKey.self] }
        set { self[OpenPodcastKey.self] = newValue }
    }

    var openPodcastPanel: () -> Void {
        get { self[OpenPodcastPanelKey.self] }
        set { self[OpenPodcastPanelKey.self] = newValue }
    }
}

/// Editor actions for the menu bar. `ContentView` publishes them for the focused window; a nil
/// action means it's unavailable right now and its menu item is disabled.
struct EditorCommands {
    var addChapter: () -> Void
    var setStartToPlayhead: (() -> Void)?
    var zoomIn: (() -> Void)?
    var zoomOut: (() -> Void)?
    var zoomToFit: (() -> Void)?
    /// Debug menu: save and reveal the multitrack editor's review labels (nil elsewhere).
    var showReviewLabels: (() -> Void)?
    var isInspectorShown: Bool
    var toggleInspector: () -> Void
}

private struct HideCurrentChapterArtKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    @Entry var editorCommands: EditorCommands?
    /// Chapter ▸ Hide This Art is available when an enabled Art strip shows a visible candidate as current.
    var hideCurrentChapterArt: (() -> Void)? {
        get { self[HideCurrentChapterArtKey.self] }
        set { self[HideCurrentChapterArtKey.self] = newValue }
    }
}
