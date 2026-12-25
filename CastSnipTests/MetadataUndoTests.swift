//
//  MetadataUndoTests.swift
//  CastSnipTests
//
//  One-click metadata changes undo and redo in order: a chapter art pick, then a title option,
//  then ⌘Z undoes the title (not the art), ⌘Z undoes the art, ⇧⌘Z redoes both.
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Foundation
import Testing
@testable import CastSnip

@MainActor
struct MetadataUndoTests {
    private func undoManager() -> UndoManager {
        let u = UndoManager()
        u.groupsByEvent = false   // no run loop in tests: one explicit group per click
        return u
    }

    private func click(_ u: UndoManager, _ body: () -> Void) {
        u.beginUndoGrouping(); body(); u.endUndoGrouping()
    }

    @Test func titleThenArtUndoAndRedoInOrder() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("undo-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let art = ChapterArtModel(directory: dir, defaults: UserDefaults(suiteName: "undo-\(UUID().uuidString)")!)
        let file = AudioFile()
        let chapter = Chapter(title: "Solar Lamps", url: "https://example.org/a", startTime: 0, endTime: 10_000, podcastDuration: 10_000)
        file.podcast.chapters = [chapter]
        let image = TestImage.blank(side: 8)
        let pickURL = dir.appendingPathComponent("01-square.jpg")
        let u = undoManager()

        click(u) { ChapterArtSection.setArt(.init(image: image, pick: (pickURL, image)), for: chapter, in: file, model: art, undoManager: u) }
        #expect(chapter.image === image && art.pickedImages[chapter.id]?.url == pickURL)
        #expect(u.undoActionName == "Chapter Art")

        click(u) { file.setChapterTitle("Lamps Go Solar", for: chapter, undoManager: u) }
        #expect(chapter.title == "Lamps Go Solar")
        #expect(u.undoActionName == "Chapter Title")

        u.undo()   // the title, not the art
        #expect(chapter.title == "Solar Lamps")
        #expect(chapter.image === image)

        u.undo()   // now the art
        #expect(chapter.image == nil && art.pickedImages[chapter.id] == nil)

        u.redo()
        #expect(chapter.image === image && art.pickedImages[chapter.id]?.url == pickURL)
        #expect(chapter.title == "Solar Lamps")
        u.redo()
        #expect(chapter.title == "Lamps Go Solar")
        #expect(!u.canRedo)
    }

    @Test func chapterLinkChoiceAndClearUndoAndRedo() throws {
        let file = AudioFile()
        let chapter = Chapter(title: "Solar Lamps", url: "https://example.org/a", startTime: 0, endTime: 10_000, podcastDuration: 10_000)
        file.podcast.chapters = [chapter]
        let u = undoManager()
        try #require(chapter.url == "https://example.org/a" && !file.hasUnsavedChanges && !u.canUndo)
        file.setChapterURL("https://example.org/a", for: chapter, undoManager: u)
        #expect(!u.canUndo && !file.hasUnsavedChanges, "the same link is not a change")

        click(u) { file.setChapterURL("https://example.org/b", for: chapter, undoManager: u) }
        #expect(chapter.url == "https://example.org/b" && file.hasUnsavedChanges && u.undoActionName == "Chapter Link")
        click(u) { file.setChapterURL("", for: chapter, undoManager: u) }
        #expect(chapter.url.isEmpty)
        u.undo()
        #expect(chapter.url == "https://example.org/b")
        u.undo()
        #expect(chapter.url == "https://example.org/a" && !u.canUndo)
        u.redo(); u.redo()
        #expect(chapter.url.isEmpty)
    }

    @Test func episodeTitleAndSummaryUndoAndRedo() {
        let file = AudioFile()
        file.podcast.episode = "Old Title"
        file.podcast.summary = "Old summary."
        let u = undoManager()
        click(u) { file.setEpisodeTitle("Porcupines Collect Bones", undoManager: u) }
        click(u) { file.setSummary("New summary.", undoManager: u) }
        u.undo()
        #expect(file.podcast.summary == "Old summary." && file.podcast.episode == "Porcupines Collect Bones")
        u.undo()
        #expect(file.podcast.episode == "Old Title")
        u.redo(); u.redo()
        #expect(file.podcast.episode == "Porcupines Collect Bones" && file.podcast.summary == "New summary.")
    }
}
