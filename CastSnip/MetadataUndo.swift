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
    /// Apply `value` (whose previous value is `old`) and register undo/redo for it.
    @MainActor
    static func perform<T>(_ value: T, old: T, target: AnyObject, undoManager: UndoManager?, actionName: String,
                           apply: @escaping @MainActor (T) -> Void) {
        apply(value)
        guard let undoManager else { return }
        nonisolated(unsafe) let box = Box(value: value, old: old, apply: apply)
        undoManager.registerUndo(withTarget: target) { target in
            MainActor.assumeIsolated {
                perform(box.old, old: box.value, target: target, undoManager: undoManager, actionName: actionName, apply: box.apply)
            }
        }
        undoManager.setActionName(actionName)
    }

    private final class Box<T> {
        let value: T, old: T
        let apply: @MainActor (T) -> Void
        init(value: T, old: T, apply: @escaping @MainActor (T) -> Void) { self.value = value; self.old = old; self.apply = apply }
    }
}

extension AudioFile {
    /// A chapter title from a one-click option (undoable).
    @MainActor
    func setChapterTitle(_ title: String, for chapter: Chapter, undoManager: UndoManager?) {
        let before = chapter.title
        guard before != title else { return }
        MetadataUndo.perform(title, old: before, target: self, undoManager: undoManager, actionName: "Chapter Title") { [weak self] t in
            self?.titleBinding(for: chapter).wrappedValue = t
        }
    }

    /// The episode title from a suggestion (undoable).
    @MainActor
    func setEpisodeTitle(_ title: String, undoManager: UndoManager?) {
        let before = podcast.episode
        guard before != title else { return }
        MetadataUndo.perform(title, old: before, target: self, undoManager: undoManager, actionName: "Episode Title") { [weak self] t in
            self?.getEpisode().wrappedValue = t
        }
    }

    /// The episode summary from a suggestion or a fix-up (undoable).
    @MainActor
    func setSummary(_ summary: String, undoManager: UndoManager?) {
        let before = podcast.summary
        guard before != summary else { return }
        MetadataUndo.perform(summary, old: before, target: self, undoManager: undoManager, actionName: "Summary") { [weak self] s in
            self?.getSummary().wrappedValue = s
        }
    }
}
