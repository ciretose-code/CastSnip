//
//  MetadataUndo.swift
//  CastSnip
//
//  One-click metadata changes in the main (metadata) window (a chapter title option, chapter
//  art, a suggested episode title, a suggested summary) with symmetric undo and redo: each
//  change registers an undo that makes the opposite change through the same function, so
//  ⌘Z undoes exactly the last click and ⇧⌘Z redoes it.
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif

enum MetadataUndo {
    /// Apply a change and register undo/redo for the episode that received it.
    @MainActor
    static func perform<T>(_ value: T, old: T, target: AudioFile, undoManager: UndoManager?, actionName: String,
                           apply: @escaping @MainActor (AudioFile, T) -> Void) {
        guard target.readOnlyReason == nil, !target.isLoading else { return }
        let podcast = target.podcast
        apply(target, value)
        guard let undoManager else { return }
        nonisolated(unsafe) let box = Box(value: value, old: old, apply: apply)
        undoManager.registerUndo(withTarget: target) { [weak podcast] target in
            MainActor.assumeIsolated {
                guard target.podcast === podcast else { return }
                perform(box.old, old: box.value, target: target, undoManager: undoManager, actionName: actionName, apply: box.apply)
            }
        }
        undoManager.setActionName(actionName)
    }

    private final class Box<T> {
        let value: T, old: T
        let apply: @MainActor (AudioFile, T) -> Void
        init(value: T, old: T, apply: @escaping @MainActor (AudioFile, T) -> Void) {
            self.value = value
            self.old = old
            self.apply = apply
        }
    }
}

extension AudioFile {
    /// A chapter title from a one-click option (undoable).
    @MainActor
    func setChapterTitle(_ title: String, for chapter: Chapter, undoManager: UndoManager?) {
        let before = chapter.title
        guard before != title else { return }
        MetadataUndo.perform(title, old: before, target: self, undoManager: undoManager, actionName: "Chapter Title") { file, t in
            file.titleBinding(for: chapter).wrappedValue = t
        }
    }

    /// A chapter link chosen from the notes, or cleared (undoable).
    @MainActor
    func setChapterURL(_ url: String, for chapter: Chapter, undoManager: UndoManager?) {
        let before = chapter.url
        guard before != url else { return }
        MetadataUndo.perform(url, old: before, target: self, undoManager: undoManager, actionName: "Chapter Link") { file, u in
            file.urlBinding(for: chapter).wrappedValue = u
        }
    }

    /// The episode title from a suggestion (undoable).
    @MainActor
    func setEpisodeTitle(_ title: String, undoManager: UndoManager?) {
        let before = podcast.episode
        guard before != title else { return }
        MetadataUndo.perform(title, old: before, target: self, undoManager: undoManager, actionName: "Episode Title") { file, t in
            file.getEpisode().wrappedValue = t
        }
    }

    /// The episode summary from a suggestion or a fix-up (undoable).
    @MainActor
    func setSummary(_ summary: String, undoManager: UndoManager?) {
        let before = podcast.summary
        guard before != summary else { return }
        MetadataUndo.perform(summary, old: before, target: self, undoManager: undoManager, actionName: "Summary") { file, s in
            file.getSummary().wrappedValue = s
        }
    }
}
