//
//  PadMultitrackTests.swift
//  CastSnipTests
//
//  The multitrack editor's views build and lay out on the Mac and on iPad.
//

import Foundation
import Observation
import SwiftUI
import Testing
import AutoEditTitles
#if os(macOS)
import AppKit
import AutoEditKit
#else
import UIKit
import os
import AutoEditChapterArt
import AutoEditChapters
@_spi(Testing) import AutoEditKit
#endif
@testable import CastSnip

@MainActor
struct PadMultitrackTests {
    private func editor(_ model: MultitrackEditorModel) -> MultitrackEditorView {
        MultitrackEditorView(model: model, windowWidth: 1180, openInEditor: { _, _ in }, close: {})
    }

    @Test func emptyEditorLaysOut() {
        let size = CGSize(width: 1180, height: 820)
        #if os(macOS)
        let host = NSHostingController(rootView: editor(MultitrackEditorModel()))
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.layoutSubtreeIfNeeded()
        #else
        let host = UIHostingController(rootView: editor(MultitrackEditorModel()))
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.layoutIfNeeded()
        #endif
        let fitted = host.sizeThatFits(in: size)
        #expect(fitted.width > 0 && fitted.height > 0)
    }

    #if os(macOS)
    @Test func macEditorKeepsItsMinimumSize() {
        // NSHostingController.sizeThatFits(in: .zero) reports 0×0 for this view.
        // Use the hosting view's layout to measure its fitting size.
        let host = NSHostingView(rootView: editor(MultitrackEditorModel()))
        host.layoutSubtreeIfNeeded()
        let fitted = host.fittingSize
        #expect(fitted.width >= MultitrackEditorView.editorMinimumWidth)
        #expect(fitted.height >= 520)
    }
    #endif

    @Test func editHostTracksNeedsExactlyTwoFiles() {
        #expect(!PadNavigation.canEditHostTracks(selectedCount: 0))
        #expect(!PadNavigation.canEditHostTracks(selectedCount: 1))
        #expect(PadNavigation.canEditHostTracks(selectedCount: 2))
        #expect(!PadNavigation.canEditHostTracks(selectedCount: 3))
    }

    @Test(.timeLimit(.minutes(1))) func contentViewShowsTheEditorForAnOpenEdit() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("PadMultitrack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace()
        let model = try await openTracks(in: workspace, folder: folder)
        defer { workspace.closeMultitrack(confirm: false) }
        try #require(model.plan != nil)

        let root = ContentView().environment(AudioFile()).environment(workspace)
        let shown = try showInWindow(root, size: CGSize(width: 1180, height: 820))
        defer { shown.done() }
        // The header's Speed picker.
        let speed = ["1×", "1.25×", "1.5×"]
        var titles: [[String]] = []
        for _ in 0..<20 where !titles.contains(speed) {
            try await Task.sleep(for: .milliseconds(100))
            shown.layout()
            titles = segmentTitles(in: shown.root)
        }
        #expect(titles.contains(speed))
        #expect(workspace.multitrack === model)
    }

    /// Two tone tracks opened through the workspace. Nothing is saved, transcribed or played.
    private func openTracks(in workspace: Workspace, folder: URL, duration: Double = 2) async throws -> MultitrackEditorModel {
        let rate = 8000.0
        let tone = (0..<Int(rate * duration)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = folder.appendingPathComponent("a.wav"), b = folder.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        // `restore: false`: never ask about (or set aside) a saved edit.
        workspace.openHostTracks([a, b], restore: false)
        let model = try #require(workspace.multitrack)
        // Set before the import's completion can run on the main actor.
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        for _ in 0..<200 where model.status != .ready {
            if case .failed(let message) = model.status { Issue.record("import failed: \(message)"); break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(model.status == .ready)
        return model
    }

    #if os(macOS)
    /// Puts the view in an offscreen window. `done` releases it.
    private func showInWindow<V: View>(_ view: V, size: CGSize) throws -> (root: NSView, layout: () -> Void, done: () -> Void) {
        let host = NSHostingController(rootView: view)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentViewController = host
        window.setContentSize(size)
        return (host.view, { host.view.layoutSubtreeIfNeeded() }, { window.contentViewController = nil })
    }

    private func segmentTitles(in view: NSView) -> [[String]] {
        var found = view.subviews.flatMap { segmentTitles(in: $0) }
        if let control = view as? NSSegmentedControl {
            found.append((0..<control.segmentCount).map { control.label(forSegment: $0) ?? "" })
        }
        return found
    }
    #else
    /// Puts the view in a window on the test host's scene. `done` removes it.
    private func showInWindow<V: View>(_ view: V, size: CGSize, makeKey: Bool = false) throws -> (root: UIView, layout: () -> Void, done: () -> Void) {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = UIHostingController(rootView: view)
        if makeKey { window.makeKeyAndVisible() } else { window.isHidden = false }
        return (window, { window.layoutIfNeeded() }, {
            window.isHidden = true
            window.rootViewController = nil
            if makeKey { previous?.makeKey() }
        })
    }

    private func segmentTitles(in view: UIView) -> [[String]] {
        var found = view.subviews.flatMap { segmentTitles(in: $0) }
        if let control = view as? UISegmentedControl {
            found.append((0..<control.numberOfSegments).map { control.titleForSegment(at: $0) ?? "" })
        }
        return found
    }
    #endif

    #if os(iOS)
    private func chapterField(in view: UIView, text: String) -> UITextField? {
        if let field = view as? UITextField, field.text == text { return field }
        for child in view.subviews {
            if let field = chapterField(in: child, text: text) { return field }
        }
        return nil
    }

    /// The view that shows the chapter table's rows.
    private func rowView(in view: UIView) -> UICollectionView? {
        if let rows = view as? UICollectionView, rows.numberOfSections > 0 { return rows }
        for child in view.subviews {
            if let rows = rowView(in: child) { return rows }
        }
        return nil
    }

    @Test(.timeLimit(.minutes(1))) func tappingAMetadataChapterRowSelectsIt() async throws {
        let audioFile = AudioFile()
        audioFile.podcast.chapters = [
            Chapter(title: "First", startTime: 0, endTime: 10_000, podcastDuration: 20_000),
            Chapter(title: "Second", startTime: 10_000, endTime: 20_000, podcastDuration: 20_000)
        ]
        var sought: [String] = []
        let root = ChapterListView(playheadMillis: 0, onAdd: {}, onSeek: { sought.append($0.title) })
            .environment(audioFile).environment(Workspace())
        let shown = try showInWindow(root, size: CGSize(width: 1000, height: 600), makeKey: true)
        defer { shown.done() }
        for _ in 0..<40 where chapterField(in: shown.root, text: "Second") == nil {
            try await Task.sleep(for: .milliseconds(50))
            shown.layout()
        }
        try #require(audioFile.selectedChapter == nil)

        // Editing a title in the list selects its chapter.
        let field = try #require(chapterField(in: shown.root, text: "Second"))
        try #require(field.becomeFirstResponder())
        for _ in 0..<40 where audioFile.selectedChapter == nil { try await Task.sleep(for: .milliseconds(50)) }
        #expect(audioFile.selectedChapter?.title == "Second")
        field.resignFirstResponder()

        // A touch on the title of a row that isn't selected goes to the row, not to the text field.
        audioFile.selectedChapter = nil
        try await Task.sleep(for: .milliseconds(100))
        shown.layout()
        let rows = try #require(rowView(in: shown.root))
        let cell = try #require(rows.visibleCells.first { chapterField(in: $0, text: "First") != nil })
        let index = try #require(rows.indexPath(for: cell))
        let title = try #require(chapterField(in: cell, text: "First"))
        let middle = title.convert(CGPoint(x: title.bounds.midX, y: title.bounds.midY), to: shown.root)
        #expect(!(shown.root.hitTest(middle, with: nil)?.isDescendant(of: title) ?? false))
        rows.selectItem(at: index, animated: false, scrollPosition: [])
        rows.delegate?.collectionView?(rows, didSelectItemAt: index)
        for _ in 0..<40 where audioFile.selectedChapter == nil { try await Task.sleep(for: .milliseconds(50)) }
        #expect(audioFile.selectedChapter?.title == "First")
        #expect(sought.isEmpty, "the new selection seeks")
        // Once the row is selected, a touch edits the title.
        try await Task.sleep(for: .milliseconds(100))
        shown.layout()
        #expect(shown.root.hitTest(middle, with: nil)?.isDescendant(of: title) == true)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["row", "title", "link"])
    func activatingAnAlreadySelectedChapterShowsItsDetails(_ action: String) async throws {
        let audioFile = AudioFile()
        let chapter = Chapter(title: "Selected", url: "https://example.com", startTime: 0, endTime: 1000)
        audioFile.podcast.chapters = [chapter]
        var pane = EditorInspector.Pane.episode
        var keepsPane = false
        var suppressSeek = false
        let paneBinding = Binding(get: { pane }, set: { pane = $0 })
        let keepsPaneBinding = Binding(get: { keepsPane }, set: { keepsPane = $0 })
        let suppressSeekBinding = Binding(get: { suppressSeek }, set: { suppressSeek = $0 })
        try #require(audioFile.selectedChapter == nil)
        ContentView.selectChapterFromWaveform(at: 0.5, audioFile: audioFile,
                                              suppressSeekOnNextSelection: suppressSeekBinding,
                                              keepsPaneOnNextSelection: keepsPaneBinding)
        try #require(keepsPane && suppressSeek && audioFile.selectedChapter === chapter)
        ContentView.chapterSelectionChanged(chapter, inspectorPane: paneBinding, keepsPaneOnNextSelection: keepsPaneBinding,
                                            suppressSeekOnNextSelection: suppressSeekBinding, onSeek: { _ in Issue.record("Unexpected seek") })
        try #require(!keepsPane && !suppressSeek && pane == .episode)
        let root = ContentView.chapterList(playheadMillis: 0, inspectorPane: paneBinding,
                                           keepsPaneOnNextSelection: keepsPaneBinding, onAdd: {}, onSeek: { _ in })
            .environment(audioFile).environment(Workspace())
        let shown = try showInWindow(root, size: CGSize(width: 1000, height: 600), makeKey: true)
        defer { shown.done() }
        for _ in 0..<40 where chapterField(in: shown.root, text: "Selected") == nil {
            try await Task.sleep(for: .milliseconds(50))
            shown.layout()
        }
        try #require(audioFile.selectedChapter === chapter && pane == .episode)
        if action == "row" {
            let rows = try #require(rowView(in: shown.root))
            let cell = try #require(rows.visibleCells.first { chapterField(in: $0, text: "Selected") != nil })
            let index = try #require(rows.indexPath(for: cell))
            rows.selectItem(at: index, animated: false, scrollPosition: [])
            rows.delegate?.collectionView?(rows, didSelectItemAt: index)
        } else {
            let field = try #require(chapterField(in: shown.root, text: action == "title" ? chapter.title : chapter.url))
            try #require(field.becomeFirstResponder())
        }
        for _ in 0..<40 where pane == .episode { try await Task.sleep(for: .milliseconds(50)) }
        #expect(pane == .chapter)
        #expect(audioFile.selectedChapter === chapter)
    }

    @Test(.serialized, .timeLimit(.minutes(1)), arguments: [false, true])
    func focusedChapterFieldIsSavedBeforeWorkspaceClose(editLink: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("PadMultitrack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace()
        let model = try await openTracks(in: workspace, folder: folder)
        defer { workspace.closeMultitrack(confirm: false) }
        model.reviewsFolder = folder.appendingPathComponent("Reviews", isDirectory: true)
        model.savesReviews = true
        model.addChapterAtPlayhead()
        let first = try #require(model.selectedChapterID)
        model.renameChapter(first, to: "Original")
        let original = editLink ? "https://example.org/original" : "Original"
        let replacement = editLink ? "www.example.org/revised" : "Revised title"
        if editLink {
            model.fetchesArticleTitlesOnAttach = false
            model.matchesTopicsAutomatically = false
            let notes = folder.appendingPathComponent("notes.md")
            try "# Show notes\n\n## Topic\n- Chapter link: \(original)".write(to: notes, atomically: true, encoding: .utf8)
            try #require(model.attachNotes(from: notes))
            model.setTopic(first, to: try #require(model.notes?.topics.first?.id))
            model.showsNotesPanel = false
        }

        let root = EditListView(model: model).environment(ChapterArtModel.shared)
        let shown = try showInWindow(root, size: CGSize(width: 1180, height: 820), makeKey: true)
        defer { shown.done() }
        for _ in 0..<40 where chapterField(in: shown.root, text: original) == nil {
            try await Task.sleep(for: .milliseconds(50))
            shown.layout()
        }
        let field = try #require(chapterField(in: shown.root, text: original))
        try #require(field.becomeFirstResponder())
        try await Task.sleep(for: .milliseconds(100))
        try #require(field.isFirstResponder)
        field.selectAll(nil)
        field.insertText(replacement)
        field.sendActions(for: .editingChanged)
        try #require(field.text == replacement)
        try #require(field.isFirstResponder)
        try #require(model.selectedChapter?.title == "Original")
        if editLink { try #require(model.selectedChapter?.url == original) }

        workspace.closeMultitrack(confirm: false)
        #expect(workspace.multitrack == nil)
        let log = try #require(model.reviewLogURL)
        let saved = try ReviewLog.read(log)
        let chapter = try #require(saved.restoredChapters().first { $0.id == first })
        if editLink {
            #expect(chapter.url == "https://www.example.org/revised")
            #expect(chapter.urlEdited == true)
        } else {
            #expect(chapter.title == "Revised title")
            #expect(chapter.titleSource == "typed")
        }
    }

    @Test(.timeLimit(.minutes(1))) func playgroundImageStaysWithItsChapterMark() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace()
        let model = try await openTracks(in: workspace, folder: folder, duration: 30)
        defer { workspace.closeMultitrack(confirm: false) }
        let art = ChapterArtModel(directory: folder, defaults: UserDefaults(suiteName: "chapter-art-\(UUID().uuidString)")!, environment: [:])
        art.playgroundAvailable = { true }
        let first = ChapterMark(anchorFrame: model.frame(2), title: "First", status: .pending, score: 0.8)
        let second = ChapterMark(anchorFrame: model.frame(10), title: "Second", status: .pending, score: 0.7)
        model.addChapterSuggestions([first, second])
        model.selectChapter(first.id, audition: false)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        let mark = try #require(model.selectedChapter)
        try #require(mark.id == first.id && model.chapters.count == 2 && model.chapters.allSatisfy { $0.artPath == nil })
        try #require(!model.isBusy && !model.isClosed && !undo.canUndo)
        let strip = ChapterArtEditorSection(mark: mark, model: model, title: mark.title).strip
        let r = strip.request
        let url = folder.appendingPathComponent("playground.png")
        try FakeArtWeb.png(width: 1024, height: 1024, seed: 7).write(to: url)
        try #require(strip.isInDocument() && art.candidates(r).isEmpty)

        let presenter = PlaygroundPresenter()
        presenter.open(strip.playgroundSession(model: art))
        let shown = try #require(presenter.presentation)
        try #require(presenter.isPresented && shown.session.concepts == ["First", ArtPrompt.housePlaygroundPrompt])
        model.selectChapter(second.id, audition: false)
        try #require(model.selectedChapterID == second.id && strip.isInDocument())
        undo.beginUndoGrouping()
        presenter.finish(url, for: shown)
        undo.endUndoGrouping()
        presenter.didClose(shown)
        #expect(model.chapters.first { $0.id == first.id }?.artPath != nil)
        #expect(model.chapters.first { $0.id == second.id }?.artPath == nil)
        #expect(undo.undoActionName == "Chapter Art")
        try #require(undo.canUndo && art.candidates(r).count == 1)
        undo.undo()
        try #require(model.chapters.count == 2 && model.chapters.allSatisfy { $0.artPath == nil })

        let count = art.candidates(r).count
        let restored = try #require(model.chapters.first { $0.id == first.id })
        let restoredStrip = ChapterArtEditorSection(mark: restored, model: model, title: restored.title).strip
        try #require(restoredStrip.isInDocument() && restoredStrip.request.key == r.key)
        presenter.open(restoredStrip.playgroundSession(model: art))
        let restoredPresentation = try #require(presenter.presentation)
        undo.beginUndoGrouping()
        model.clearChapters()
        undo.endUndoGrouping()
        try #require(model.chapters.isEmpty && undo.canUndo && presenter.isPresented)
        presenter.finish(url, for: restoredPresentation)
        presenter.didClose(restoredPresentation)
        #expect(model.chapters.isEmpty && art.candidates(r).count == count)

        undo.undo()
        let reopened = try #require(model.chapters.first { $0.id == first.id })
        let reopenedStrip = ChapterArtEditorSection(mark: reopened, model: model, title: reopened.title).strip
        try #require(reopenedStrip.isInDocument() && reopenedStrip.request.key == r.key)
        presenter.open(reopenedStrip.playgroundSession(model: art))
        let reopenedPresentation = try #require(presenter.presentation)
        workspace.closeMultitrack(confirm: false)
        try #require(model.isClosed && model.chapters.contains { $0.id == first.id } && presenter.isPresented)
        undo.beginUndoGrouping()
        presenter.finish(url, for: reopenedPresentation)
        undo.endUndoGrouping()
        #expect(art.candidates(r).count == count)
        await art.work()
    }

    @Test(.timeLimit(.minutes(1))) func playgroundMetadataImageIsDroppedWhenMultitrackOpens() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let defaults = try #require(UserDefaults(suiteName: "chapter-art-\(UUID().uuidString)"))
        let workspace = Workspace(defaults: defaults)
        defer { workspace.closeMultitrack(confirm: false) }
        let art = ChapterArtModel(directory: folder, defaults: defaults, environment: [:])
        let file = AudioFile()
        let podcast = file.podcast
        podcast.url = folder.appendingPathComponent("episode.mp3")
        let chapter = Chapter(title: "", url: "https://a.example/story", startTime: 0)
        podcast.chapters = [chapter]
        file.selectedChapter = chapter
        let documentID = file.chapterDocumentID
        let undo = UndoManager()
        let strip = ChapterArtSection.strip(for: chapter, in: file, workspace: workspace,
                                          titles: workspace.chapterTitles, model: art, undoManager: undo)
        let url = folder.appendingPathComponent("playground.png")
        try FakeArtWeb.png(width: 1024, height: 1024, seed: 9).write(to: url)
        try #require(workspace.multitrack == nil && strip.isInDocument() && art.candidates(strip.request).isEmpty && chapter.image == nil)
        let presenter = PlaygroundPresenter()
        presenter.open(strip.playgroundSession(model: art))
        let shown = try #require(presenter.presentation)
        let model = try await openTracks(in: workspace, folder: folder)
        try #require(workspace.multitrack === model && presenter.isPresented)
        try #require(file.podcast === podcast && file.chapterDocumentID == documentID && podcast.chapters.contains { $0 === chapter })
        try #require(!file.isLoading && file.readOnlyReason == nil && !file.hasUnsavedChanges && !undo.canUndo)
        presenter.finish(url, for: shown)
        #expect(!strip.isInDocument())
        #expect(chapter.image == nil && art.candidates(strip.request).isEmpty && !file.hasUnsavedChanges && !undo.canUndo)
    }

    @Test(.timeLimit(.minutes(1))) func playgroundGetsTheDraftTitleTopicAndPrompt() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let defaults = try #require(UserDefaults(suiteName: "chapter-art-\(UUID().uuidString)"))
        let workspace = Workspace(defaults: defaults)
        let model = try await openTracks(in: workspace, folder: folder, duration: 30)
        defer { workspace.closeMultitrack(confirm: false) }
        model.fetchesArticleTitlesOnAttach = false
        model.matchesTopicsAutomatically = false
        let heading = "Notes heading"
        let notes = folder.appendingPathComponent("notes.md")
        try "## \(heading)\n- Chapter link: https://topic.example.org/story".write(to: notes, atomically: true, encoding: .utf8)
        try #require(model.attachNotes(from: notes))
        let topic = try #require(model.notes?.topics.first)
        var mark = ChapterMark(anchorFrame: model.frame(2), title: "", status: .pending, score: 0.8)
        mark.topicID = topic.id
        model.addChapterSuggestions([mark])
        model.selectChapter(mark.id, audition: false)
        let selected = try #require(model.selectedChapter)
        try #require(selected.id == mark.id && selected.title.isEmpty && model.topic(for: selected)?.heading == heading)
        let art = ChapterArtModel(directory: folder, defaults: defaults, environment: [:])
        art.source = .imagePlayground
        art.playgroundAvailable = { true }
        try #require(art.source == .imagePlayground && art.canGenerate())
        let prompt = ArtPrompt.housePlaygroundPrompt
        let cases: [(draft: String, concepts: [String])] = [
            ("", [heading, prompt]), (" \n\t", [heading, prompt]),
            ("  Actual draft  ", ["Actual draft", heading, prompt]),
        ]
        for c in cases {
            let strip = ChapterArtEditorSection(mark: selected, model: model, title: c.draft).strip
            #expect(strip.playgroundSession(model: art).concepts == c.concepts)
        }
    }

    @Observable final class PasteHelpDraft {
        var title = "Solar Lamps"
    }

    private struct PasteHelpDraftView: View {
        let draft: PasteHelpDraft
        let mark: ChapterMark
        let model: MultitrackEditorModel
        let onPasteHelp: () -> Void

        var body: some View {
            ChapterArtEditorSection(mark: mark, model: model, title: draft.title, onPasteHelp: onPasteHelp)
        }
    }

    @Test(.timeLimit(.minutes(1))) func typingBackToAnEarlierTitleDoesNotRevealPasteHelp() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace()
        let model = try await openTracks(in: workspace, folder: folder)
        defer { workspace.closeMultitrack(confirm: false) }
        let first = ChapterMark(anchorFrame: model.frame(0.5), title: "Solar Lamps", status: .pending, score: 0.8)
        model.addChapterSuggestions([first])
        model.selectedChapterID = first.id
        let mark = try #require(model.selectedChapter)
        let defaults = try #require(UserDefaults(suiteName: "chapter-paste-\(UUID().uuidString)"))
        let art = ChapterArtModel(directory: folder, defaults: defaults)
        art.fetcher = FakeArtWeb()
        let draft = PasteHelpDraft()
        let request = ChapterArtEditorSection(mark: mark, model: model, title: draft.title).strip.request
        try #require(!request.hasLinks && request.chapterTitle == draft.title)
        let revised = ChapterArtEditorSection(mark: mark, model: model, title: "Solar Lampsx").strip.request
        try #require(revised.key != request.key && art.entry(revised) == nil)
        var calls = 0
        let root = PasteHelpDraftView(draft: draft, mark: mark, model: model, onPasteHelp: { calls += 1 })
            .environment(art)
        let shown = try showInWindow(root, size: CGSize(width: 380, height: 240))
        defer { shown.done() }
        for _ in 0..<40 where art.entry(request) == nil {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(art.entry(request) != nil && calls == 0)
        let board = PlatformPasteboard.unique()
        defer { board.release() }
        board.setLink("https://example.org/share")
        try #require(board.contentKind == .link && ArtDrop.imageData(from: board) == nil)
        let rejected = await art.pasteOwnImage(for: request, from: board) == nil
        try #require(rejected && art.entry(request)?.pasteHelp != nil)
        for _ in 0..<40 where calls == 0 {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(calls == 1)

        draft.title = "Solar Lampsx"
        for _ in 0..<40 where art.entry(revised) == nil {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(art.entry(revised) != nil && art.entry(revised)?.pasteHelp == nil)
        draft.title = "Solar Lamps"
        for _ in 0..<5 {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(calls == 1)

        let rejectedAgain = await art.pasteOwnImage(for: request, from: board) == nil
        try #require(rejectedAgain && art.entry(request)?.pasteHelp != nil)
        for _ in 0..<40 where calls < 2 {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(calls == 2)
        await art.work()
    }

    #if DEBUG
    /// Resolve the actual section bounds, including sections below the scroll viewport.
    private func measureChapterDetails<V: View>(_ view: V, report: @escaping ([String: CGRect]) -> Void) -> some View {
        view.overlayPreferenceValue(ChapterDetailFrameKey.self) { anchors in
            GeometryReader { geometry in
                let origin = geometry.frame(in: .global).origin
                let frames = anchors.mapValues { geometry[$0].offsetBy(dx: origin.x, dy: origin.y) }
                Color.clear.onChange(of: frames, initial: true) { report(frames) }
            }
            .allowsHitTesting(false)
        }
    }

    private func chapterDetailScroll(in view: UIView, viewport: CGRect) -> UIScrollView? {
        if let scroll = view as? UIScrollView,
           abs(scroll.bounds.width - viewport.width) < 1,
           abs(scroll.bounds.height - viewport.height) < 1,
           scroll.contentSize.height > scroll.bounds.height { return scroll }
        for child in view.subviews {
            if let scroll = chapterDetailScroll(in: child, viewport: viewport) { return scroll }
        }
        return nil
    }

    private func chapterCollections(in view: UIView) -> [UICollectionView] {
        if let collection = view as? UICollectionView { return [collection] }
        return view.subviews.flatMap { chapterCollections(in: $0) }
    }

    private func chapterCollection(in root: UIView, count: Int) -> UICollectionView? {
        chapterCollections(in: root).first { collection in
            (0..<collection.numberOfSections).reduce(0) { $0 + collection.numberOfItems(inSection: $1) } == count
        }
    }

    private func checkChapterRows(in root: UIView, count: Int, list: CGRect, panel: CGRect, minimumFullRows: Int = 2) throws {
        let collection = try #require(chapterCollection(in: root, count: count))
        let hostingView = try #require((root as? UIWindow)?.rootViewController?.view)
        let viewport = collection.convert(collection.bounds, to: hostingView)
        let rows = collection.visibleCells.map { $0.convert($0.bounds, to: hostingView) }
        try #require(!rows.isEmpty)
        var fullRows = 0
        let tolerance = list.insetBy(dx: -1, dy: -1)
        for row in rows {
            let visible = row.intersection(viewport)
            if visible.isEmpty { continue }
            #expect(tolerance.contains(visible))
            #expect(!visible.intersects(panel))
            if viewport.insetBy(dx: -1, dy: -1).contains(row) && tolerance.contains(row) {
                fullRows += 1
            }
        }
        #expect(fullRows >= minimumFullRows)
    }

    @Test(.serialized, .timeLimit(.minutes(1)), arguments: [300.0, 380.0, 520.0],
          [DynamicTypeSize.large, .accessibility3, .accessibility5])
    func chapterDetailsKeepControlsPinnedAndSectionsSeparate(width: Double, typeSize: DynamicTypeSize) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace()
        let model = try await openTracks(in: workspace, folder: folder, duration: 30)
        defer { workspace.closeMultitrack(confirm: false) }
        model.fetchesArticleTitlesOnAttach = false
        model.matchesTopicsAutomatically = false
        let heading = "A long discussion about research stations and the discoveries made during expeditions across the northern coastline"
        let link = "https://chapter.example.org/" + String(repeating: "long-address-", count: 12)
        let notesURL = folder.appendingPathComponent("notes.md")
        try "## \(heading)\n- Chapter link: https://topic.example.org/report\n- Also: https://topic.example.org/other".write(to: notesURL, atomically: true, encoding: .utf8)
        try #require(model.attachNotes(from: notesURL))
        let topic = try #require(model.notes?.topics.first)
        var first = ChapterMark(anchorFrame: model.frame(2), status: .pending, score: 0.8)
        first.topicID = topic.id
        first.matchedTopicID = topic.id
        first.topicSource = "match"
        first.matchConfidence = 0.92
        first.url = link
        first.urlEdited = true
        model.addChapterSuggestions([first, ChapterMark(anchorFrame: model.frame(10), title: "Second", status: .pending, score: 0.7),
                                     ChapterMark(anchorFrame: model.frame(20), title: "Third", status: .pending, score: 0.6)])
        model.inspectorTab = .chapters
        model.selectedChapterID = first.id
        model.articleTitleFetcher = { url in
            AutoEditTitles.ArticlePage(title: url.host == "chapter.example.org" ? "Research teams discover new coastal habitats" : "Local wildlife returns to northern forests", description: nil)
        }
        model.articleTitleShortener = { title, _ in
            title.hasPrefix("Research") ? "Coastal Habitats" : "Forest Wildlife"
        }
        model.fetchArticleTitles()
        for _ in 0..<100 where model.fetchingArticleTitles { try await Task.sleep(for: .milliseconds(20)) }
        let phrases = "marble towers copper bridges solar kites glass gardens silver clouds"
        let titleWords = phrases.split(separator: " ").enumerated().map { i, word in
            TranscriptWord(text: " " + word, start: 2.2 + Double(i) * 0.3, end: 2.4 + Double(i) * 0.3)
        }
        model.useTranscriptForTesting(Transcript(engine: "test", locale: "en-US", tracks: [titleWords, []]))
        model.chapterTitleGenerator = { _ in "Marble Towers\nCopper Bridges\nSolar Kites\nGlass Gardens\nSilver Clouds" }
        model.computeSpokenOptions(first.id)
        await model.spokenWork()
        let mark = try #require(model.selectedChapter)
        let options = model.titleOptions(for: mark)
        try #require(mark.status == .pending && mark.url == link && model.chapters.count == 3)
        try #require(model.topic(for: mark)?.heading == heading && mark.matchConfidence == 0.92)
        try #require(options.filter { $0.source == .generated }.count == 5)
        try #require(options.count > 4)
        #expect(options.count <= 7)
        let fallback = try #require(model.fallbackTitle(for: mark))
        try #require(mark.title.isEmpty && !fallback.isEmpty)
        let plan = try #require(model.plan)
        try #require(model.exportPlan(plan).chapterCues().isEmpty)
        #expect(ChapterPanel(mark: mark, model: model).touchUntitledNote == "No title yet · If accepted: \(fallback)")
        var accepted = mark
        accepted.status = .accepted
        #expect(ChapterPanel(mark: accepted, model: model).touchUntitledNote == "No title yet · Exports as \(fallback)")
        var rejected = mark
        rejected.status = .rejected
        #expect(ChapterPanel(mark: rejected, model: model).touchUntitledNote == "No title yet · Excluded from export")

        let defaults = try #require(UserDefaults(suiteName: "chapter-detail-\(UUID().uuidString)"))
        let art = ChapterArtModel(directory: folder, defaults: defaults)
        art.fetcher = FakeArtWeb()
        art.playgroundAvailable = { true }
        var frames: [String: CGRect] = [:]
        let size = CGSize(width: width, height: 900)
        let root = measureChapterDetails(EditListView(model: model)) { frames = $0 }
            .environment(art)
            .dynamicTypeSize(typeSize)
            .frame(width: size.width, height: size.height)
        let shown = try showInWindow(root, size: size)
        defer { shown.done() }
        for _ in 0..<40 where frames["timing"] == nil || frames["accept"] == nil || frames["topic"] == nil ||
            (frames["header"]?.maxY ?? .infinity) > (frames["scroll"]?.minY ?? 0) ||
            (chapterCollection(in: shown.root, count: model.chapters.count)?.visibleCells.count ?? 0) < 2 {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        let panel = try #require(frames["panel"])
        let list = try #require(frames["list"])
        let scroll = try #require(frames["scroll"])
        let header = try #require(frames["header"])
        let accept = try #require(frames["accept"])
        let reject = try #require(frames["reject"])
        let play = try #require(frames["play"])
        #expect(abs(panel.width - size.width) <= 1)
        #expect(panel.contains(header))
        for control in [accept, reject, play] {
            #expect(control.width >= 44 && control.height >= 44)
            #expect(header.contains(control))
            #expect(panel.contains(control))
            #expect(control.maxY <= scroll.minY)
        }
        #expect(reject.maxX <= accept.minX)
        #expect(abs(reject.minY - accept.minY) <= 1)
        #expect(list.maxY <= panel.minY)
        // At the largest text size a narrow panel can't hold two rows, the pinned decisions and a field.
        // The list gives up its height first.
        let hasRoomForRows = typeSize != .accessibility5 || width >= 520
        #expect(panel.height > 320 || typeSize.isAccessibilitySize)
        if hasRoomForRows {
            #expect(list.height >= 2 * 44)
            #expect(panel.height <= (list.height + panel.height) * 0.6 + 1)
        }
        try checkChapterRows(in: shown.root, count: model.chapters.count, list: list, panel: panel,
                             minimumFullRows: hasRoomForRows ? 2 : 0)
        let ordered = try ["title", "options", "topic", "link", "art", "timing"].map { try #require(frames[$0]) }
        for section in ordered {
            #expect(section.minX >= panel.minX && section.maxX <= panel.maxX)
            #expect(section.height > 0)
        }
        for (above, below) in zip(ordered, ordered.dropFirst()) {
            #expect(above.maxY <= below.minY)
        }
        // Compare against a single line at this Dynamic Type size, including the minimum touch height.
        let line = UIHostingController(rootView: Text("Topic").font(.body).dynamicTypeSize(typeSize))
        let lineHeight = line.sizeThatFits(in: CGSize(width: size.width, height: 200)).height
        try #require(lineHeight > 0)
        let topicFrame = try #require(frames["topic"])
        #expect(topicFrame.height >= 44 && topicFrame.height <= max(44, lineHeight) + 12)
        let topicText = try #require(frames["topicText"])
        #expect(topicText.height <= lineHeight + 2)
        if hasRoomForRows { #expect(list.height >= 2 * max(44, lineHeight + 16)) }
        for option in options.prefix(4) {
            let frame = try #require(frames["option-" + option.id])
            #expect(frame.height >= 44)
            #expect(frame.width >= panel.width - 18)
        }
        for option in options.dropFirst(4) { #expect(frames["option-" + option.id] == nil) }
        #expect(frames["more"] != nil)
    }

    @Test func chapterRowMeasurementsBelongToTheirWidthAndContent() throws {
        let first = UUID(), second = UUID()
        typealias Layout = EditListView.ChapterRowLayout
        let tall = Layout.Content(time: "1:23:45.6", score: 0.98, title: "First", topic: "Topic", confidence: 0.9)
        let short = Layout.Content(time: "0:10.0", score: 0.7, title: "Second", topic: nil, confidence: nil)
        let narrow = Layout(width: 300, typeSize: .accessibility5, rows: [first: tall, second: short])
        var measured = [first: Layout.Measurement(width: narrow.width, typeSize: narrow.typeSize, content: tall, height: 240),
                        second: Layout.Measurement(width: narrow.width, typeSize: narrow.typeSize, content: short, height: 90)]
        try #require(narrow.validHeights(measured).values.max() == 240)

        let edited = Layout(width: narrow.width, typeSize: narrow.typeSize, rows: [first: short, second: short])
        #expect(edited.validHeights(measured) == [second: 90])
        let wide = Layout(width: 520, typeSize: narrow.typeSize, rows: narrow.rows)
        #expect(wide.validHeights(measured).isEmpty)
        // The visible row keeps the same height at the new width. The offscreen row is still stale.
        measured[second] = Layout.Measurement(width: wide.width, typeSize: wide.typeSize, content: short, height: 90)
        #expect(wide.validHeights(measured) == [second: 90])
        let differentType = Layout(width: wide.width, typeSize: .large, rows: wide.rows)
        #expect(differentType.validHeights(measured).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func firstChapterSelectionKeepsTheListAndRangeSelectionTakesPriority() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace()
        let model = try await openTracks(in: workspace, folder: folder, duration: 30)
        defer { workspace.closeMultitrack(confirm: false) }
        model.addChapterSuggestions((1...24).map {
            ChapterMark(anchorFrame: model.frame(Double($0)), title: "Chapter \($0)", status: .pending, score: 0.8)
        })
        model.inspectorTab = .chapters
        let last = try #require(model.chapters.last)
        try #require(model.chapters.count == 24 && model.selectedChapterID == nil && !model.isPlaying)

        var frames: [String: CGRect] = [:]
        let size = CGSize(width: 380, height: 820)
        let root = measureChapterDetails(EditListView(model: model)) { frames = $0 }
            .environment(ChapterArtModel.shared)
            .dynamicTypeSize(.large)
            .frame(width: size.width, height: size.height)
        let shown = try showInWindow(root, size: size)
        defer { shown.done() }
        for _ in 0..<40 where (chapterCollection(in: shown.root, count: 24)?.visibleCells.count ?? 0) == 0 {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        let collection = try #require(chapterCollection(in: shown.root, count: 24))
        let lastSection = try #require((0..<collection.numberOfSections).last { collection.numberOfItems(inSection: $0) > 0 })
        let lastRow = IndexPath(item: collection.numberOfItems(inSection: lastSection) - 1, section: lastSection)
        try #require(!collection.visibleCells.isEmpty && !collection.indexPathsForVisibleItems.contains(lastRow))

        model.selectChapter(last.id, audition: false)
        for _ in 0..<40 where frames["header"] == nil ||
            chapterCollection(in: shown.root, count: 24)?.indexPathsForVisibleItems.contains(lastRow) != true {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        let selectedList = try #require(chapterCollection(in: shown.root, count: 24))
        #expect(selectedList === collection)
        #expect(selectedList.indexPathsForVisibleItems.contains(lastRow))
        try #require(frames["accept"] != nil && model.selectedChapterID == last.id && !model.isPlaying)

        model.rangeSelection = .init(track: 0, start: 1, end: 2)
        try #require(model.rangeSelection != nil && model.selectedChapterID == last.id)
        for _ in 0..<40 where frames["range"] == nil || frames["header"] != nil {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(frames["range"] != nil)
        #expect(frames["header"] == nil)
        let panel = try #require(frames["panel"])
        #expect(panel.height <= EditListView.detailPanelMaxHeight)

        model.addManual(cut: false)
        model.inspectorTab = .chapters
        try #require(model.selectedEdit != nil && model.selectedChapterID == nil && model.rangeSelection == nil)
        model.tapChapterRow(last.id)
        for _ in 0..<40 where frames["header"] == nil || frames["accept"] == nil {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(model.selectedEdit == nil && model.selectedChapterID == last.id)
        #expect(frames["header"] != nil && frames["accept"] != nil)
    }

    @Test(.serialized, .timeLimit(.minutes(1)), arguments: [false, true])
    func chapterDetailsKeepTheFocusedFieldVisibleInAShortViewport(editLink: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace()
        let model = try await openTracks(in: workspace, folder: folder, duration: 30)
        defer { workspace.closeMultitrack(confirm: false) }
        let title = "Original title"
        let first = ChapterMark(anchorFrame: model.frame(2), title: title, status: .pending, score: 0.8)
        model.addChapterSuggestions([first, ChapterMark(anchorFrame: model.frame(10), title: "Second", status: .pending, score: 0.7),
                                     ChapterMark(anchorFrame: model.frame(20), title: "Third", status: .pending, score: 0.6)])
        model.selectedChapterID = first.id
        try #require(model.selectedChapter?.title == title && model.chapters.count == 3)
        let link = "https://example.org/report"
        if editLink {
            model.fetchesArticleTitlesOnAttach = false
            model.matchesTopicsAutomatically = false
            let notes = folder.appendingPathComponent("notes.md")
            try "## Topic\n- Chapter link: \(link)".write(to: notes, atomically: true, encoding: .utf8)
            try #require(model.attachNotes(from: notes))
            model.setTopic(first.id, to: try #require(model.notes?.topics.first?.id))
            try #require(model.selectedChapter?.url == link)
        }
        model.inspectorTab = .chapters
        let fieldName = editLink ? "link" : "titleField"
        let fieldText = editLink ? link : title

        let defaults = try #require(UserDefaults(suiteName: "chapter-focus-\(UUID().uuidString)"))
        let art = ChapterArtModel(directory: folder, defaults: defaults)
        art.fetcher = FakeArtWeb()
        art.snapshotter = nil
        art.playgroundAvailable = { true }
        var frames: [String: CGRect] = [:]
        let viewport = ChapterDetailViewport()
        let shown = try showInWindow(ChapterDetailViewportView(viewport: viewport, content:
            measureChapterDetails(EditListView(model: model)) { frames = $0 }
        )
        .environment(art)
        .dynamicTypeSize(.large)
        .ignoresSafeArea(.keyboard), size: CGSize(width: 380, height: viewport.height), makeKey: true)
        defer { shown.done() }
        for _ in 0..<40 where frames[fieldName] == nil ||
            (frames["header"]?.maxY ?? .infinity) > (frames["scroll"]?.minY ?? 0) ||
            chapterField(in: shown.root, text: fieldText) == nil {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        let initialList = try #require(frames["list"])
        let initialPanel = try #require(frames["panel"])
        let initialHeader = try #require(frames["header"])
        let initialField = try #require(frames[fieldName])
        let initialScroll = try #require(frames["scroll"])
        try #require(initialHeader.maxY <= initialScroll.minY)
        let initialAccept = try #require(frames["accept"])
        let initialPlay = try #require(frames["play"])
        try #require(initialAccept.minY > initialPlay.minY && initialHeader.contains(initialAccept))
        let field = try #require(chapterField(in: shown.root, text: fieldText))
        try #require(field.becomeFirstResponder())
        try await Task.sleep(for: .milliseconds(100))
        for _ in 0..<40 where frames["scroll"]?.contains(frames[fieldName] ?? .null) != true {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(field.isFirstResponder)
        let focusedScroll = try #require(frames["scroll"])
        let focusedField = try #require(frames[fieldName])
        try #require(focusedScroll.contains(focusedField))

        // Model the geometry left after the software keyboard takes height from the inspector.
        let reducedHeight: CGFloat = 225
        try #require(initialHeader.height + initialField.height + 2 * 44 > reducedHeight)
        viewport.height -= initialList.height + initialPanel.height - reducedHeight
        for _ in 0..<40 where (frames["list"]?.height ?? .infinity) + (frames["panel"]?.height ?? .infinity) > 260 ||
            frames["scroll"]?.contains(frames[fieldName] ?? .null) != true ||
            (frames["header"]?.maxY ?? .infinity) > (frames["scroll"]?.minY ?? 0) {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        let list = try #require(frames["list"])
        let panel = try #require(frames["panel"])
        let scroll = try #require(frames["scroll"])
        let editedField = try #require(frames[fieldName])
        let header = try #require(frames["header"])
        let accept = try #require(frames["accept"])
        let reject = try #require(frames["reject"])
        let play = try #require(frames["play"])
        try #require(list.height + panel.height <= 260)
        #expect(list.maxY <= panel.minY)
        #expect(list.height < initialList.height)
        #expect(header.height < initialHeader.height)
        #expect(abs(play.midY - reject.midY) <= 1 && abs(reject.midY - accept.midY) <= 1)
        #expect(panel.contains(header) && header.maxY <= scroll.minY)
        for control in [play, reject, accept] {
            #expect(control.width >= 44 && control.height >= 44)
            #expect(header.contains(control) && panel.contains(control))
            #expect(control.maxY <= scroll.minY)
        }
        #expect(reject.maxX <= accept.minX)
        #expect(panel.contains(editedField))
        #expect(scroll.contains(editedField))
        #expect(field.isFirstResponder)
    }

    @Test(.timeLimit(.minutes(1))) func chapterDecisionsStayVisibleWhenTheInspectorChromeCannotFit() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace()
        let model = try await openTracks(in: workspace, folder: folder, duration: 30)
        defer { workspace.closeMultitrack(confirm: false) }
        let first = ChapterMark(anchorFrame: model.frame(2), title: "First", status: .pending, score: 0.8)
        model.addChapterSuggestions([first, ChapterMark(anchorFrame: model.frame(10), title: "Second", status: .pending, score: 0.7)])
        model.inspectorTab = .chapters
        model.selectedChapterID = first.id
        try #require(model.selectedChapter?.status == .pending && model.chapters.count == 2)

        let defaults = try #require(UserDefaults(suiteName: "chapter-short-\(UUID().uuidString)"))
        let art = ChapterArtModel(directory: folder, defaults: defaults)
        art.fetcher = FakeArtWeb()
        art.snapshotter = nil
        let viewport = ChapterDetailViewport()
        var frames: [String: CGRect] = [:]
        let root = measureChapterDetails(EditListView(model: model).chapterDetailFrame("inspector")) { frames = $0 }
        let shown = try showInWindow(ChapterDetailViewportView(viewport: viewport, content: root)
            .environment(art).dynamicTypeSize(.accessibility5), size: CGSize(width: viewport.width, height: viewport.height))
        defer { shown.done() }
        for _ in 0..<40 where frames["panel"]?.contains(frames["accept"] ?? .null) != true || frames["list"] == nil {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        let initialInspector = try #require(frames["inspector"])
        let initialList = try #require(frames["list"])
        let initialPanel = try #require(frames["panel"])
        let initialAccept = try #require(frames["accept"])
        try #require(initialPanel.contains(initialAccept) && initialAccept.height >= 44)
        let chromeHeight = initialList.minY - initialInspector.minY
        let shortHeight = chromeHeight + 41
        // With the original chrome still present, the list and panel would have only 40 points between them.
        try #require(shortHeight - chromeHeight < ChapterPanel.compactHeaderReserve)
        try #require(shortHeight > ChapterPanel.compactHeaderReserve + 1 && shortHeight < initialInspector.height)

        for height in [shortHeight, ChapterPanel.compactHeaderReserve + 1] {
            viewport.height = height
            for _ in 0..<40 where abs((frames["inspector"]?.height ?? 0) - height) > 1 ||
                frames["panel"]?.contains(frames["accept"] ?? .null) != true ||
                frames["panel"]?.contains(frames["reject"] ?? .null) != true {
                shown.layout()
                try await Task.sleep(for: .milliseconds(50))
            }
            let inspector = try #require(frames["inspector"])
            let list = try #require(frames["list"])
            let panel = try #require(frames["panel"])
            let header = try #require(frames["header"])
            let accept = try #require(frames["accept"])
            let reject = try #require(frames["reject"])
            let play = try #require(frames["play"])
            try #require(abs(inspector.height - height) <= 1)
            #expect(list.minY - inspector.minY < chromeHeight)
            #expect(list.height < initialList.height)
            #expect(inspector.contains(panel) && panel.contains(header))
            #expect(abs(play.midY - reject.midY) <= 1 && abs(reject.midY - accept.midY) <= 1)
            for control in [play, reject, accept] {
                #expect(control.width >= 44 && control.height >= 44)
                #expect(header.contains(control) && panel.contains(control) && inspector.contains(control))
            }
        }
    }

    @Observable final class ChapterDetailViewport {
        var width: CGFloat = 380
        var height: CGFloat = 900
    }

    private struct ChapterDetailViewportView<Content: View>: View {
        let viewport: ChapterDetailViewport
        let content: Content

        var body: some View {
            content.frame(width: viewport.width, height: viewport.height)
        }
    }

    @Test(.timeLimit(.minutes(1))) func chapterTitleOptionsRevealRemainingRows() async throws {
        let options = (1...7).map { ChapterTitleOption(source: .spoken, text: "Title option number \($0)", detail: "said in this chapter") }
        try #require(options.count > 4)
        var frames: [String: CGRect] = [:]
        let size = CGSize(width: 300, height: 800)
        let expanded = TitleOptionsExpansion()
        let root = measureChapterDetails(ChapterTitleOptionRows(options: options, selectedTitle: options[0].text,
            showsAll: Binding(get: { expanded.value }, set: { expanded.value = $0 }), apply: { _ in })) { frames = $0 }
            .frame(width: size.width)
        let shown = try showInWindow(root, size: size)
        defer { shown.done() }
        for _ in 0..<40 where frames["more"] == nil {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        let more = try #require(frames["more"])
        #expect(more.height >= 44)
        try #require(options.prefix(4).allSatisfy { frames["option-" + $0.id] != nil })
        try #require(options.dropFirst(4).allSatisfy { frames["option-" + $0.id] == nil })
        try #require(!expanded.value)
        // The simulator doesn't expose SwiftUI's buttons to a hosted test, so use the binding More toggles.
        expanded.value = true
        for _ in 0..<40 where frames["option-" + options[6].id] == nil {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        for option in options {
            let frame = try #require(frames["option-" + option.id])
            #expect(frame.height >= 44 && frame.width >= 299)
        }
        let last = try #require(frames["option-" + options[6].id])
        let less = try #require(frames["more"])
        #expect(expanded.value)
        #expect(last.maxY <= less.minY)
    }

    @Test(.timeLimit(.minutes(1))) func metadataArtButtonAndLinkMenuFitATouchAndHelpAppears() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let audioFile = AudioFile()
        let chapter = Chapter(title: "First", startTime: 0, endTime: 10_000, podcastDuration: 10_000)
        audioFile.podcast.chapters = [chapter]
        let titles = ChapterTitlesModel(directory: folder)
        let art = ChapterArtModel(directory: folder, defaults: try #require(UserDefaults(suiteName: "metadata-art-\(UUID().uuidString)")))
        art.fetcher = FakeArtWeb()
        art.source = .api(.gemini)
        try #require(!art.canGenerate())
        let request = ChapterArtSection.request(for: chapter, in: audioFile, titles: titles)
        let group = ChapterTitlesModel.LinkGroup(id: UUID(), heading: "Topic", choices: [.init(url: "https://example.org/a", title: "A")])
        var frames: [String: CGRect] = [:]
        let content = VStack {
            ChapterLinkMenu(groups: [group], current: "", choose: { _ in }).chapterDetailFrame("linkMenu")
            ChapterArtSection(chapter: chapter, titles: titles)
        }
        let root = measureChapterDetails(content) { frames = $0 }
            .environment(audioFile).environment(Workspace(defaults: art.defaults)).environment(art).frame(width: 320)
        let shown = try showInWindow(root, size: CGSize(width: 320, height: 800))
        defer { shown.done() }
        for _ in 0..<40 where frames["generate"] == nil || frames["linkMenu"] == nil {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        for name in ["generate", "linkMenu"] {
            let frame = try #require(frames[name])
            #expect(frame.width >= 44 && frame.height >= 44)
        }
        await art.work()
        try #require(frames["pasteHelp"] == nil)
        let board = PlatformPasteboard.unique()
        defer { board.release() }
        board.setLink("https://example.org/share")
        try #require(board.contentKind == .link)
        await ChapterArtSection.pasteImage(for: chapter, in: audioFile, titles: titles, model: art, undoManager: nil, from: board)
        let notice = try #require(DialogCenter.shared.current)
        DialogCenter.shared.dismiss(notice.id)
        for _ in 0..<40 where frames["pasteHelp"] == nil {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect((frames["pasteHelp"]?.height ?? 0) > 0)
        try #require(frames["generateHelp"] == nil)
        #expect(!art.startGenerating(request))
        for _ in 0..<40 where frames["generateHelp"] == nil {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect((frames["generateHelp"]?.height ?? 0) > 44)
    }

    @Test(.timeLimit(.minutes(1))) func rejectedPastesRevealHelpInAShortChapterPanel() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace()
        let model = try await openTracks(in: workspace, folder: folder)
        defer { workspace.closeMultitrack(confirm: false) }
        let first = ChapterMark(anchorFrame: model.frame(0.5), title: "Solar Lamps", status: .pending, score: 0.8)
        model.addChapterSuggestions([first])
        model.selectedChapterID = first.id
        let mark = try #require(model.selectedChapter)
        let request = ChapterArtRequest(primary: mark.url, secondary: [], chapterTitle: mark.title,
                                        topicHeading: nil, window: "editor", episode: model.episodeLabel)
        let defaults = try #require(UserDefaults(suiteName: "chapter-paste-\(UUID().uuidString)"))
        let art = ChapterArtModel(directory: folder, defaults: defaults)
        art.fetcher = FakeArtWeb()
        art.snapshotter = nil
        art.load(request)
        await art.work()
        let added = art.addOwnImage(FakeArtWeb.png(width: 900, height: 600, seed: 5), for: request)
        try #require(added != nil && art.candidates(request).count == 1)
        try #require(art.entry(request)?.pasteHelp == nil)
        await art.work()

        let size = CGSize(width: 380, height: 240)
        var frames: [String: CGRect] = [:]
        let root = measureChapterDetails(ChapterPanel(mark: mark, model: model)) { frames = $0 }
            .environment(art).dynamicTypeSize(.large).frame(width: size.width, height: size.height)
        let shown = try showInWindow(root, size: size)
        defer { shown.done() }
        for _ in 0..<40 where frames["artTiles"] == nil || frames["scroll"] == nil {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        let board = PlatformPasteboard.unique()
        defer { board.release() }
        board.setLink("https://example.org/share")
        try #require(board.contentKind == .link)

        for attempt in 0..<2 {
            let viewport = try #require(frames["scroll"])
            let tiles = try #require(frames["artTiles"])
            let scroll = try #require(chapterDetailScroll(in: shown.root, viewport: viewport))
            // Put the tile row just inside the bottom of the clipped viewport, as before a long press.
            let offset = scroll.contentOffset.y + tiles.maxY - viewport.maxY + 1
            scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: offset), animated: false)
            for _ in 0..<40 where abs((frames["artTiles"]?.maxY ?? .infinity) - (frames["scroll"]?.maxY ?? 0)) > 2 {
                shown.layout()
                try await Task.sleep(for: .milliseconds(50))
            }
            let scrolled = try #require(frames["scroll"])
            let visibleTiles = try #require(frames["artTiles"])
            try #require(scrolled.insetBy(dx: -1, dy: -1).contains(visibleTiles))
            try #require(abs(visibleTiles.maxY - scrolled.maxY) <= 2)
            if attempt == 0 {
                try #require(frames["pasteHelp"] == nil)
            } else {
                let hiddenHelp = try #require(frames["pasteHelp"])
                try #require(hiddenHelp.minY >= scrolled.maxY)
            }

            // Hosted tests cannot open a SwiftUI context menu; invoke its paste operation directly.
            let pasted = await art.pasteOwnImage(for: request, from: board)
            try #require(pasted == nil && art.entry(request)?.pasteHelp == ChapterArtModel.pasteHelpText(for: .link))
            // A missing frame must keep the loop waiting; contains(.null) is true.
            for _ in 0..<40 where frames["pasteHelp"].map({ frames["scroll"]?.contains($0) == true }) != true {
                shown.layout()
                try await Task.sleep(for: .milliseconds(50))
            }
            let revealed = try #require(frames["pasteHelp"])
            let finalViewport = try #require(frames["scroll"])
            #expect(revealed.height > 0 && revealed.height <= finalViewport.height)
            #expect(finalViewport.insetBy(dx: -1, dy: -1).contains(revealed))
        }
    }

    @Test(.timeLimit(.minutes(1))) func metadataLinkRowRefreshesTopicAfterRetimingWithoutTitleOptions() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = folder.appendingPathComponent("episode.wav")
        try Data("audio".utf8).write(to: audio)
        let notes = folder.appendingPathComponent("notes.md")
        let firstWords = "lighthouse solar coastal lantern panels keeper beacon shore ocean rocks waves"
        try """
        ## Lighthouse lamps

        \(firstWords)
        [Article](https://a.example/lamps)

        ## Ovens

        [Article](https://b.example/ovens)
        """.write(to: notes, atomically: true, encoding: .utf8)
        let titles = ChapterTitlesModel(directory: folder)
        titles.fetchesArticleTitlesOnAttach = false
        titles.open(url: audio, duration: 20)
        let sha = try #require(await titles.ensurePrepared())
        try #require(await titles.attachNotes(from: notes))
        let topics = try #require(titles.notes?.topics)
        try #require(topics.count == 2 && topics.allSatisfy { !$0.links.isEmpty })
        let words = firstWords.split(separator: " ").enumerated().map { index, word in
            TitleTranscript.Word(text: String(word), start: 2 + Double(index) * 0.2, end: 2.1 + Double(index) * 0.2, segment: 0)
        } + [TitleTranscript.Word(text: "ovens", start: 12, end: 12.2, segment: 1)]
        titles.adopt(TitleTranscript(engine: "fake", duration: 20, words: words), url: audio, sha: sha)
        let transcript = try #require(titles.transcript)
        let file = AudioFile()
        let chapter = Chapter(title: "Selected", startTime: 1_000, endTime: 20_000)
        file.podcast.durationInMillis = 20_000
        file.podcast.chapters = [Chapter(title: "Intro", startTime: 0), chapter]
        let root = ChapterLinkRow(chapter: chapter, titles: titles).environment(file)
        let shown = try showInWindow(root, size: CGSize(width: 320, height: 100))
        defer { shown.done() }
        let before = ChapterTitlesModel.ranges(file.podcast.chapters, durationMillis: 20_000)[1]
        for _ in 0..<40 where titles.topic(for: before) == nil {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(titles.topic(for: before)?.topic.id == topics[0].id)
        try #require(titles.linkGroups(for: before).first?.id == topics[0].id)

        chapter.startTime = 11_000
        let ranges = ChapterTitlesModel.ranges(file.podcast.chapters, durationMillis: 20_000)
        let after = ranges[1]
        let expected = ChapterTitleOptionsBuilder.matchTopics(notes: try #require(titles.notes), transcript: transcript, starts: ranges.map { $0.start })
        try #require(expected[1].topicID == topics[1].id)
        try #require(titles.linkGroups(for: after).first?.id == topics[0].id, "the previous match is still cached")
        for _ in 0..<40 where titles.linkGroups(for: after).first?.id != topics[1].id {
            shown.layout()
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(titles.linkGroups(for: after).first?.id == topics[1].id)
    }

    @Observable final class TitleOptionsExpansion {
        var value = false
    }
    #endif

    @Test(.timeLimit(.minutes(1))) func openRecentSaveWaitsForTheDirtyEpisodeBehindTheReview() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = CastSnipApp()
        let model = try await openTracks(in: app.workspace, folder: folder)
        defer { app.workspace.closeMultitrack(confirm: false) }
        model.reviewsFolder = folder.appendingPathComponent("Reviews", isDirectory: true)
        model.savesReviews = true
        model.addChapterAtPlayhead()
        let episode = folder.appendingPathComponent("a.wav")
        app.podcastAudioFile.podcast.url = episode
        app.podcastAudioFile.markAsModified()

        app.padSave()   // ordinary Save still targets the foreground review
        #expect(model.reviewLogURL != nil)
        #expect(app.workspace.multitrack === model)
        #expect(app.pad.encodeOptions == nil)

        model.status = .busy("Rendering…")
        var refused: Bool?
        app.padSave { refused = $0 }
        if let notice = DialogCenter.shared.current, notice.title == "Export in progress" {
            DialogCenter.shared.dismiss(notice.id)
        }
        #expect(refused == false)
        #expect(app.workspace.multitrack === model)
        #expect(app.pad.encodeOptions == nil)

        model.status = .ready
        var results: [Bool] = []
        app.padSave { results.append($0) }   // Save in the leave alert
        #expect(app.workspace.multitrack == nil)
        #expect(results.isEmpty)
        let options = try #require(app.pad.encodeOptions)
        #expect(options.source == episode)
        #expect(options.requiresTags)
        app.pad.saveByEncoding.optionsClosed(options.id)
        #expect(results == [false])
        #expect(app.podcastAudioFile.hasUnsavedChanges)
    }

    @Test(.timeLimit(.minutes(1))) func openMixWaitsForTheReviewToSaveBeforeCarryingOver() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace()
        let model = try await openTracks(in: workspace, folder: folder)
        model.reviewsFolder = folder.appendingPathComponent("not-a-folder")
        try Data("x".utf8).write(to: model.reviewsFolder)
        model.savesReviews = true
        model.addChapterAtPlayhead()
        let mix = folder.appendingPathComponent("mix.wav")
        let audio = AudioFile()
        let review = try #require(model.reviewFileName)
        audio.podcast.url = HiddenMix.folder(forReview: review).appendingPathComponent("\(UUID().uuidString)/previous.wav")
        audio.podcast.title = "Unsaved title"
        audio.markAsModified()
        var checkpointed: [String] = []
        audio.checkpointEditsNow = {
            #expect(audio.hasUnsavedChanges)
            checkpointed.append(audio.podcast.title)
        }
        var opened: [URL] = []
        func open() {
            ContentView.openMix(mix, previousSidecar: nil, workspace: workspace, podcastAudioFile: audio) { url in
                #expect(workspace.multitrack == nil)
                #expect(audio.hasUnsavedChanges)
                opened.append(url)
            }
        }

        open()
        if let notice = DialogCenter.shared.current, notice.title == "This edit couldn't be saved" {
            DialogCenter.shared.dismiss(notice.id)
        }
        #expect(workspace.multitrack === model)
        #expect(model.reviewSaveError != nil)
        #expect(audio.hasUnsavedChanges)
        #expect(RemixCarryOver.take(for: mix) == nil)
        #expect(opened.isEmpty)
        #expect(checkpointed.isEmpty)

        model.reviewsFolder = folder.appendingPathComponent("Reviews", isDirectory: true)
        audio.podcast.title = "Updated before retry"
        open()
        #expect(opened == [mix])
        #expect(checkpointed.isEmpty)
        #expect(RemixCarryOver.take(for: mix)?.title == "Updated before retry")
        audio.checkpointEditsNow = nil
    }

    enum EarlierMetadata: CaseIterable, Sendable { case openEpisode, keptDraft, unreadableDraft, damagedSidecar, missingSidecar, closedDuringRead }

    @Test(.timeLimit(.minutes(1)), arguments: EarlierMetadata.allCases)
    func openMixPrefersTheOpenEpisodeThenTheKeptDraft(_ earlier: EarlierMetadata) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let drafts = EditDrafts(folder: folder.appendingPathComponent("Drafts"),
                                importedDirectory: folder.appendingPathComponent("Imported"))
        try FileManager.default.createDirectory(at: drafts.folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace()
        let model = try await openTracks(in: workspace, folder: folder)
        defer { workspace.closeMultitrack(confirm: false) }
        let review = try #require(model.reviewFileName)
        let root = folder.appendingPathComponent("Mixes")
        let kept = try HiddenMix.newURL(named: "episode", review: review, in: root)
        let mix = try HiddenMix.newURL(named: "episode", review: review, in: root)
        try AutoEditSession.writeWAV([Float](repeating: 0.25, count: 800), rate: 8000, to: kept)
        try ChapterSidecar(cues: [], sampleRate: 8000).write(to: ChapterSidecar.url(forMix: kept))
        let podcast = Podcast()
        podcast.title = "Kept draft"
        let bytes = earlier == .unreadableDraft ? Data("{}".utf8)
            : try JSONEncoder().encode(EditDraft(podcast: podcast, file: try drafts.identity(of: kept)))
        try bytes.write(to: drafts.draftURL(for: kept))
        let audio = AudioFile()
        if earlier == .openEpisode {
            audio.podcast.url = HiddenMix.folder(forReview: review).appendingPathComponent("\(UUID().uuidString)/previous.wav")
            audio.podcast.title = "Open episode"
            let open = try #require(audio.podcast.url)
            try #require(MixOrigin.review(for: open) == review)
        } else {
            try #require(audio.podcast.url == nil)
        }
        try #require(HiddenMix.isComplete(kept, review: review, in: root))
        try #require(drafts.stored(for: mix) == .none)
        switch drafts.stored(for: kept) {
        case .draft(let draft):
            try #require(earlier != .unreadableDraft && draft.title == "Kept draft")
        case .unreadable:
            try #require(earlier == .unreadableDraft)
        case .none:
            Issue.record("Expected an earlier draft")
            return
        }
        if earlier == .damagedSidecar {
            let sidecar = ChapterSidecar.url(forMix: kept)
            try Data("{".utf8).write(to: sidecar)
            try #require(try HiddenMix.others(than: mix, review: review).contains(kept))
            #expect(throws: (any Error).self) { _ = try ChapterSidecar.read(sidecar) }
        }
        if earlier == .missingSidecar {
            let sidecar = ChapterSidecar.url(forMix: kept)
            try FileManager.default.removeItem(at: sidecar)
            try #require(!FileManager.default.fileExists(atPath: sidecar.path))
        }
        var opened: [URL] = [], notices: [String] = []
        let opening = ContentView.openMix(mix, previousSidecar: nil, workspace: workspace, podcastAudioFile: audio, drafts: drafts,
                                          openPodcast: { opened.append($0) }, notice: { title, _ in notices.append(title) })
        if earlier != .openEpisode {
            try #require(opening != nil && opened.isEmpty && workspace.multitrack === model)
        }
        if earlier == .closedDuringRead {
            workspace.closeMultitrack(confirm: false)
            try #require(workspace.multitrack == nil)
        }
        await opening?.value
        #expect(opened == (earlier == .closedDuringRead ? [] : [mix]))
        #expect(workspace.multitrack == nil)
        let expected: String? = switch earlier {
        case .openEpisode: "Open episode"
        case .keptDraft: "Kept draft"
        case .unreadableDraft, .damagedSidecar, .missingSidecar, .closedDuringRead: nil
        }
        #expect(RemixCarryOver.take(for: mix)?.title == expected)
        let shouldWarn = earlier == .unreadableDraft || earlier == .damagedSidecar || earlier == .missingSidecar
        #expect(notices == (shouldWarn ? ["Earlier metadata couldn’t be carried over"] : []))
        #expect(try Data(contentsOf: drafts.draftURL(for: kept)) == bytes)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func leaveEpisodeStopsWhenTheEditCannotClose(rendering: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = CastSnipApp()
        let model = try await openTracks(in: app.workspace, folder: folder)
        app.podcastAudioFile.podcast.title = "Still open"
        if rendering {
            model.status = .busy("Rendering…")
        } else {
            model.reviewsFolder = folder.appendingPathComponent("not-a-folder")
            try Data("x".utf8).write(to: model.reviewsFolder)
            model.savesReviews = true
            model.addChapterAtPlayhead()
        }
        app.leaveEpisode(then: .close)
        let expectedNotice = rendering ? "Export in progress" : "This edit couldn't be saved"
        if let notice = DialogCenter.shared.current, notice.title == expectedNotice {
            DialogCenter.shared.dismiss(notice.id)
        }
        #expect(app.workspace.multitrack === model)
        #expect(app.podcastAudioFile.podcast.title == "Still open")
        model.reviewsFolder = folder.appendingPathComponent("Reviews", isDirectory: true)
        model.status = .ready
        app.leaveEpisode(then: .close)
        #expect(app.workspace.multitrack == nil)
        #expect(app.podcastAudioFile.podcast.title != "Still open")
    }

    private func withPlayback(
        duration: Double = 2,
        _ test: @MainActor (Workspace, MultitrackEditorModel, EditPlayer, @Sendable (Bool) -> Void) async throws -> Void
    ) async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("PadMultitrack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace()
        let model = try await openTracks(in: workspace, folder: folder, duration: duration)
        defer { workspace.closeMultitrack(confirm: false) }
        let player = try #require(model.player)
        player.setPlaybackRequestObserver { _ in }
        model.playsAudio = true

        let root = ContentView().environment(AudioFile()).environment(workspace).environment(ChapterArtModel.shared)
        let shown = try showInWindow(root, size: CGSize(width: 1180, height: 820))
        defer { shown.done() }
        for _ in 0..<20 where player.playbackChanged == nil {
            shown.layout()
            try await Task.sleep(for: .milliseconds(100))
        }
        let playbackChanged = try #require(player.playbackChanged)
        try await test(workspace, model, player, playbackChanged)
    }

    private func waitForTransportStop(_ model: MultitrackEditorModel) async throws {
        for _ in 0..<20 where model.isPlaying {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(!model.isPlaying)
    }

    private func checkOrdinaryResume(_ model: MultitrackEditorModel, player: EditPlayer,
                                     playbackChanged: @Sendable (Bool) -> Void) async throws {
        try #require(model.isPlaying && player.isPlaying)
        player.pause()
        playbackChanged(false)
        try await waitForTransportStop(model)

        // Simulate the player having resumed and advanced before it notifies the editor.
        try player.play(from: model.frame(1))
        playbackChanged(true)
        for _ in 0..<20 where !model.isPlaying || model.playhead != 1 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(player.isPlaying)
        #expect(model.isPlaying)
        #expect(model.playhead == 1)
        #expect(!model.previewingPlan)
        model.togglePlay()
        #expect(!player.isPlaying)
    }

    @Test(.timeLimit(.minutes(1))) func resumedPlaybackRestartsTheTransportAndPlayhead() async throws {
        try await withPlayback { _, model, player, playbackChanged in
            model.play(from: 0)
            try await checkOrdinaryResume(model, player: player, playbackChanged: playbackChanged)
        }
    }

    @Test(.timeLimit(.minutes(1))) func closedEditCannotResumeAfterAnInterruption() async throws {
        try await withPlayback { workspace, model, player, playbackChanged in
            model.play(from: 0)
            try #require(model.isPlaying && player.isPlaying)
            player.pause()
            playbackChanged(false)
            workspace.closeMultitrack(confirm: false)
            try #require(workspace.multitrack == nil)
            try #require(model.isClosed)

            try player.play(from: model.frame(1))
            playbackChanged(true)
            #expect(!player.isPlaying)
            #expect(!model.isPlaying)
            #expect(workspace.multitrack == nil)
            #expect(model.isClosed)
        }
    }

    private func addUncheckedTimeCut(to model: MultitrackEditorModel) throws -> ReviewEdit {
        let edit = ReviewEdit(kind: .contentTrim, scope: .both,
                              startFrame: model.frame(4), endFrame: model.frame(12),
                              fadeFrames: 0, isEnabled: false)
        var plan = try #require(model.plan)
        plan.edits.append(edit)
        model.editsChanged(plan, actionName: "Add Time Cut")
        return edit
    }

    @Test(.timeLimit(.minutes(1))) func unstartedAcrossTheCutRevokesOrdinaryResume() async throws {
        try await withPlayback(duration: 16) { _, model, player, playbackChanged in
            let edit = try addUncheckedTimeCut(to: model)
            model.play(from: 0)
            try #require(model.allowsInterruptionResume && player.isPlaying)
            player.pause()
            playbackChanged(false)

            // Observe permission as the preview loads, then exercise cleanup without a successful start.
            let permissionAtInstall = OSAllocatedUnfairLock(initialState: Bool?.none)
            player.setPlanUpdateObserver { [weak model] plan in
                if plan.edits.first(where: { $0.id == edit.id })?.isEnabled == true {
                    let allowed = model?.allowsInterruptionResume
                    permissionAtInstall.withLock { $0 = allowed }
                }
            }
            model.playsAudio = false
            model.auditionAcrossCut(edit.id)
            let pending = try #require(model.acrossCutTask)
            await pending.value
            model.playsAudio = true
            #expect(permissionAtInstall.withLock { $0 } == false)
            #expect(!model.previewingPlan)
            #expect(!model.allowsInterruptionResume)
            let committed = try #require(model.plan)
            player.seek(to: committed.totalFrames)
            #expect(player.outputPosition == committed.outputFrames)

            // Simulate the engine resuming with the preview's shorter range on the restored plan.
            try player.play(fromOutput: model.frame(1), untilOutput: model.frame(7))
            playbackChanged(true)
            #expect(!player.isPlaying)
            #expect(!model.isPlaying)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func ordinaryPlaybackReplacingAcrossTheCutCanResume(fromChapter: Bool) async throws {
        try await withPlayback(duration: 16) { _, model, player, playbackChanged in
            let edit = try addUncheckedTimeCut(to: model)
            model.auditionAcrossCut(edit.id)
            let pending = try #require(model.acrossCutTask)
            await pending.value
            try #require(model.previewingPlan && model.isPlaying && player.isPlaying)

            let request = OSAllocatedUnfairLock(initialState: EditPlayer.PlaybackRequest?.none)
            player.setPlaybackRequestObserver { next in request.withLock { $0 = next } }
            if fromChapter {
                model.addChapterAtPlayhead()
                let id = try #require(model.selectedChapterID)
                model.playFromChapter(id)
            } else {
                model.play(from: 0)
            }
            let ordinary = try #require(request.withLock { $0 })
            #expect(ordinary.endFrame == nil)
            #expect(ordinary.plan?.edits.first { $0.id == edit.id }?.isEnabled == false)
            #expect(ordinary.plan?.segments == model.plan?.segments)
            #expect(!model.previewingPlan)
            try await checkOrdinaryResume(model, player: player, playbackChanged: playbackChanged)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func interruptedAcrossTheCutStaysStopped(timerObservedStop: Bool) async throws {
        try await withPlayback(duration: 16) { _, model, player, playbackChanged in
            let edit = try addUncheckedTimeCut(to: model)
            let committed = try #require(model.plan)
            let requests = OSAllocatedUnfairLock(initialState: [EditPlayer.PlaybackRequest]())
            player.setPlaybackRequestObserver { request in requests.withLock { $0.append(request) } }

            model.auditionAcrossCut(edit.id)
            let pending = try #require(model.acrossCutTask)
            await pending.value
            try #require(model.previewingPlan && model.isPlaying && player.isPlaying)
            let preview = try #require(requests.withLock { $0.first })
            try #require(preview.plan?.edits.first { $0.id == edit.id }?.isEnabled == true)
            try #require(model.plan?.edits.first { $0.id == edit.id }?.isEnabled == false)
            let end = try #require(preview.endFrame)
            let committedEnd = committed.sourceFrame(ofOutput: end)
            try #require(edit.startFrame < committedEnd && committedEnd < edit.endFrame)
            try #require(player.position < edit.startFrame)

            player.pause()
            playbackChanged(false)
            if timerObservedStop {
                try await waitForTransportStop(model)
                try #require(!model.previewingPlan)
            }
            try player.play(fromOutput: preview.startFrame, untilOutput: end)
            playbackChanged(true)
            #expect(!player.isPlaying)
            try await waitForTransportStop(model)
            #expect(!model.isPlaying)
            #expect(!model.previewingPlan)
            #expect(model.acrossCutTask == nil)
            #expect(model.plan?.edits.first { $0.id == edit.id }?.isEnabled == false)
            #expect(model.plan?.tightenCuts == committed.tightenCuts)
            player.seek(to: committed.totalFrames)
            #expect(player.outputPosition == committed.outputFrames)
            #expect(requests.withLock { $0.count } == 2)

            model.play(from: 0)
            try #require(requests.withLock { $0.count } == 3)
            let ordinary = try #require(requests.withLock { $0.last })
            #expect(ordinary.plan?.segments == committed.segments)
            #expect(ordinary.plan?.edits.first { $0.id == edit.id }?.isEnabled == false)
            #expect(ordinary.endFrame == nil)
            try await checkOrdinaryResume(model, player: player, playbackChanged: playbackChanged)
        }
    }

    @Test(.timeLimit(.minutes(1))) func replacedPlayerCannotResumeAfterAnInterruption() async throws {
        try await withPlayback { _, model, player, playbackChanged in
            model.play(from: 0)
            try #require(model.isPlaying && player.isPlaying)
            player.pause()
            playbackChanged(false)

            model.importTracks(model.trackURLs, restore: false)
            for _ in 0..<200 where model.status != .ready { try await Task.sleep(for: .milliseconds(50)) }
            let replacement = try #require(model.player)
            try #require(replacement !== player)
            replacement.setPlaybackRequestObserver { _ in }
            model.play(from: 0)
            try #require(model.isPlaying && replacement.isPlaying)

            try player.play(from: model.frame(1))
            playbackChanged(true)
            for _ in 0..<20 where player.isPlaying {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(!player.isPlaying)
            #expect(replacement.isPlaying)
            #expect(model.isPlaying)
            #expect(model.player === replacement)
        }
    }

    @Test func hostTracksHintNamesBothTracksAndSaysASavedEditContinues() {
        let a = URL(fileURLWithPath: "/tmp/a.wav"), b = URL(fileURLWithPath: "/tmp/b.wav")
        let hint = ImportedListView.hostTracksHint([b, a])
        #expect(hint == "Host tracks: a.wav (A), b.wav (B). A saved edit of these tracks continues where you left off.")
        #expect(!hint.contains("comes later"))
    }
    #endif
}

/// Closing an edit. Without detaching (the Mac), work that finishes later is still saved.
/// A detaching edit (iPad) stays open while it renders or cannot save, and writes nothing once closed.
@MainActor
struct EditorCloseTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("editor-close-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func waitReady(_ model: MultitrackEditorModel) async throws {
        for _ in 0..<200 where model.status != .ready {
            if case .failed(let m) = model.status { Issue.record("editor failed: \(m)"); break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
    }

    /// Two 20 s tone tracks with one confident, applied, undecided filler. Reviews go to `dir/Reviews`.
    private func loadedModel(_ dir: URL, detaches: Bool) async throws -> (model: MultitrackEditorModel, log: URL) {
        let rate = 8000.0
        let tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        let name = "EditorCloseTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let model = MultitrackEditorModel(settings: AutoEditSettingsStore(defaults: defaults))
        model.detachesOnClose = detaches
        model.reviewsFolder = dir.appendingPathComponent("Reviews", isDirectory: true)
        model.savesReviews = true
        model.transcribesInBackground = false
        model.playsAudio = false
        model.importTracks([a, b], restore: false)
        try await waitReady(model)
        var plan = try #require(model.plan)
        plan.edits = [ReviewEdit(FillerProposal(track: 0, score: 0.9, detectedStartSec: 2, detectedEndSec: 3,
                                                coreStartSec: 2, coreEndSec: 3, startSec: 2, endSec: 3,
                                                startFrame: model.frame(2), endFrame: model.frame(3), fadeFrames: 0,
                                                sampleRate: model.rate, context: "isolated", role: "speaker",
                                                otherSpeechFraction: 0, flags: [], tier: .auto, isEnabled: true))]
        model.editsChanged(plan, actionName: "Add Detection")
        return (model, model.reviewsFolder.appendingPathComponent(ReviewLog.fileName(for: plan.sources)))
    }

    /// Starts a pass that adds `gap` once `release` finishes. `finished` ends when the result is ready.
    private func runHeldPass(_ model: MultitrackEditorModel, adding gap: Gap)
        -> (release: AsyncStream<Void>.Continuation, finished: AsyncStream<Void>) {
        let (held, release) = AsyncStream<Void>.makeStream()
        let (finished, finish) = AsyncStream<Void>.makeStream()
        model.run("Running pass…", actionName: "Run Pass") { _, plan in
            var wait = held.makeAsyncIterator()
            _ = await wait.next()
            var result = plan
            result.gaps.append(gap)
            result.updateSegments()
            finish.finish()
            return result
        }
        return (release, finished)
    }

    private func outputFolder(_ dir: URL) throws -> URL {
        let out = dir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        return out
    }

    @Test(.timeLimit(.minutes(1))) func closeWithoutDetachingStillRecordsAnExportThatFinishesLater() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, log) = try await loadedModel(dir, detaches: false)
        defer { model.savesReviews = false }

        model.export(.twoTracks(directory: try outputFolder(dir))) { _ in }
        #expect(model.close(), "without detaching, close never refuses")
        #expect(!model.isClosed)
        let atClose = try ReviewLog.read(log)
        #expect(!atClose.exported, "close saved the edit before the render ended")
        try await waitReady(model)

        let saved = try ReviewLog.read(log)
        #expect(saved.exported)
        #expect(saved.counts["implicit_positive"] == 1)
    }

    @Test(.timeLimit(.minutes(1))) func closeWithoutDetachingStillInstallsAndSavesAPassThatFinishesLater() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, log) = try await loadedModel(dir, detaches: false)
        defer { model.savesReviews = false }
        let gap = Gap(atFrame: model.frame(5), lengthFrames: model.frame(2))
        let pass = runHeldPass(model, adding: gap)
        defer { pass.release.finish() }
        try #require(model.isBusy)

        #expect(model.close())
        #expect(!model.isClosed)
        pass.release.finish()
        try await waitReady(model)
        #expect(model.plan?.gaps == [gap], "the pass result is installed")

        // The delayed save (0.5 s) writes it.
        for _ in 0..<100 where (try? ReviewLog.read(log))?.gaps != [gap] {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let saved = try ReviewLog.read(log)
        #expect(saved.gaps == [gap])
    }

    @Test(.timeLimit(.minutes(1))) func aDetachingEditStaysOpenWhileItRenders() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, log) = try await loadedModel(dir, detaches: true)
        defer { model.savesReviews = false }

        model.export(.twoTracks(directory: try outputFolder(dir))) { _ in }
        #expect(!model.close())
        #expect(model.isRendering)
        #expect(!model.isClosed)
        try await waitReady(model)

        #expect(!model.isRendering)
        #expect(model.close())
        #expect(model.isClosed)
        let saved = try ReviewLog.read(log)
        #expect(saved.exported)
    }

    @Test(.timeLimit(.minutes(1))) func anExportedReviewKeepsItsLabelsWhenReopened() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (original, url) = try await loadedModel(dir, detaches: true)
        original.savesReviews = false
        let plan = try #require(original.plan)
        try FileManager.default.createDirectory(at: original.reviewsFolder, withIntermediateDirectories: true)
        try ReviewLog(plan: plan, app: "CastSnip", exported: true).write(to: url)
        let saved = try ReviewLog.read(url)
        try #require(saved.exported && saved.counts["implicit_positive"] == 1)
        try #require(ReviewLog(plan: plan, app: "CastSnip", exported: false).counts["unreviewed"] == 1)

        let reopened = MultitrackEditorModel()
        reopened.reviewsFolder = original.reviewsFolder
        reopened.detachesOnClose = true
        reopened.transcribesInBackground = false
        reopened.playsAudio = false
        defer { reopened.savesReviews = false }
        reopened.importTracks(original.trackURLs, restore: true)
        try await waitReady(reopened)
        try #require(reopened.reviewLogURL == url)
        #expect(reopened.exported)
        reopened.saveReviewNow()
        let rewritten = try ReviewLog.read(url)
        #expect(rewritten.exported)
        #expect(rewritten.counts["implicit_positive"] == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aPassThatFinishesAfterADetachingCloseWritesNothing() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, log) = try await loadedModel(dir, detaches: true)
        defer { model.savesReviews = false }
        let gap = Gap(atFrame: model.frame(5), lengthFrames: model.frame(2))
        let pass = runHeldPass(model, adding: gap)
        defer { pass.release.finish() }
        try #require(model.isBusy)

        #expect(model.close())
        #expect(model.isClosed)
        let before = try Data(contentsOf: log)

        // Any save from here on would differ because the view has moved and the pass adds a gap.
        model.viewStart = 1
        model.scheduleReviewSave()
        pass.release.finish()
        for await _ in pass.finished {}
        // Longer than both save delays (0.5 s for edits, 1.5 s for the view).
        try await Task.sleep(nanoseconds: 2_500_000_000)

        #expect(model.plan?.gaps.isEmpty == true, "the pass result is not installed")
        let after = try Data(contentsOf: log)
        #expect(after == before)
    }

    @Test(.timeLimit(.minutes(1))) func aDetachingEditStaysOpenWhenItsSaveFails() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, log) = try await loadedModel(dir, detaches: true)
        defer { model.savesReviews = false }
        let folder = model.reviewsFolder
        let blocker = dir.appendingPathComponent("not-a-folder")
        try Data("x".utf8).write(to: blocker)

        model.reviewsFolder = blocker
        #expect(!model.close())
        #expect(!model.isClosed)
        #expect(!model.isRendering)
        #expect(model.reviewSaveError != nil)

        model.reviewsFolder = folder
        #expect(model.close())
        #expect(model.isClosed)
        #expect(FileManager.default.fileExists(atPath: log.path))
    }

    #if os(iOS)
    @Test(.timeLimit(.minutes(1))) func pendingTitleReachesExplicitAndBackgroundSaves() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, log) = try await loadedModel(dir, detaches: true)
        defer { model.savesReviews = false }
        model.addChapterAtPlayhead()
        let id = try #require(model.selectedChapterID)
        model.renameChapter(id, to: "Original")
        model.pendingChapterTitle = (id, "  First revision  ")
        model.saveNow()
        let explicit = try ReviewLog.read(log).restoredChapters().first { $0.id == id }
        #expect(explicit?.title == "First revision")
        #expect(explicit?.titleSource == "typed")

        let gap = Gap(atFrame: model.frame(5), lengthFrames: model.frame(2))
        model.pendingChapterTitle = (id, "Second revision")
        let beforePass = model.selectedChapter?.title
        let pass = runHeldPass(model, adding: gap)
        defer { pass.release.finish() }
        try #require(model.isBusy)
        model.saveReviewNow()   // the didEnterBackground observer writes synchronously
        let background = try ReviewLog.read(log).restoredChapters().first { $0.id == id }
        #expect(background?.title == "Second revision")
        #expect(model.selectedChapter?.title == beforePass)
        #expect(model.pendingChapterTitle?.id == id)
        pass.release.finish()
        try await waitReady(model)
        #expect(model.selectedChapter?.title == "Second revision")
        #expect(model.plan?.gaps == [gap])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func pendingTitleSurvivesClosingDuringAPass(retry: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, log) = try await loadedModel(dir, detaches: true)
        defer { model.savesReviews = false }
        model.addChapterAtPlayhead()
        let id = try #require(model.selectedChapterID)
        model.renameChapter(id, to: "Original")
        model.pendingChapterTitle = (id, "  Revised title  ")
        model.pendingChapterURL = (id, "  www.example.org/story  ")
        let gap = Gap(atFrame: model.frame(5), lengthFrames: model.frame(2))
        let pass = runHeldPass(model, adding: gap)
        defer { pass.release.finish() }
        try #require(model.isBusy)

        if retry {
            let folder = model.reviewsFolder
            model.reviewsFolder = dir.appendingPathComponent("not-a-folder")
            try Data("x".utf8).write(to: model.reviewsFolder)
            try #require(!model.close())
            #expect(model.pendingChapterTitle?.id == id)
            #expect(model.pendingChapterURL?.id == id)
            #expect(model.selectedChapter?.title == "Original")
            #expect(model.selectedChapter?.url == nil)
            model.reviewsFolder = folder
            pass.release.finish()
            try await waitReady(model)
            #expect(model.selectedChapter?.title == "Revised title")
            #expect(model.selectedChapter?.url == "https://www.example.org/story")
        }
        try #require(model.close())
        #expect(model.pendingChapterTitle == nil)
        #expect(model.pendingChapterURL == nil)
        if !retry { #expect(model.selectedChapter?.title == "Original") }
        let saved = try ReviewLog.read(log)
        let chapter = try #require(saved.restoredChapters().first { $0.id == id })
        #expect(chapter.title == "Revised title")
        #expect(chapter.url == "https://www.example.org/story")
        #expect(chapter.urlEdited == true)
        #expect(saved.gaps == (retry ? [gap] : []))
    }
    #endif

    @Test(.timeLimit(.minutes(1))) func anImportThatFinishesAfterADetachingCloseIsDropped() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir, detaches: true)
        defer { model.savesReviews = false }

        model.importTracks(model.trackURLs, restore: false)
        try #require(model.plan == nil && model.isBusy)
        #expect(model.close())
        // An import that was not dropped would install its plan well inside this wait.
        for _ in 0..<40 where model.plan == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(model.plan == nil)
        #expect(model.isBusy)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func anImportBacksUpAnEmptyReviewOnlyIfTheEditStaysOpen(closeDuringImport: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, log) = try await loadedModel(dir, detaches: true)
        defer { model.savesReviews = false }

        model.clearEdits(of: .filler)
        model.setTrackGain(0, dB: 4)
        model.saveReviewNow()
        try #require(model.reviewLogURL == log)
        model.setTrackGain(0, dB: 0)
        model.saveReviewNow()
        let saved = try ReviewLog.read(log)
        try #require(saved.records.isEmpty && saved.trackOffsetDB == [0, 0])
        let before = try Data(contentsOf: log)

        model.importTracks(model.trackURLs)
        try #require(model.plan == nil && model.isBusy)
        if closeDuringImport {
            try #require(model.close())
            try await Task.sleep(nanoseconds: 2_000_000_000)
        } else {
            try await waitReady(model)
        }

        let staging = model.reviewsFolder.appendingPathComponent(".staging", isDirectory: true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
        let files = try FileManager.default.contentsOfDirectory(at: model.reviewsFolder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != staging.lastPathComponent }
        try #require(files.count == 1)
        let remaining = files[0]
        if closeDuringImport {
            #expect(remaining.lastPathComponent == log.lastPathComponent)
        } else {
            let stamp = try #require(Int(remaining.deletingPathExtension().pathExtension))
            let backup = log.deletingPathExtension().appendingPathExtension("\(stamp).bak")
            #expect(remaining.lastPathComponent == backup.lastPathComponent)
        }
        let after = try Data(contentsOf: remaining)
        #expect(after == before)
    }

    @Test(.timeLimit(.minutes(1))) func anOldSaveErrorDoesNotKeepAnEditWithNothingToSaveOpen() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir, detaches: true)
        defer { model.savesReviews = false }
        let blocker = dir.appendingPathComponent("not-a-folder")
        try Data("x".utf8).write(to: blocker)
        model.reviewsFolder = blocker
        try #require(!model.close() && model.reviewSaveError != nil && model.reviewLogURL == nil)

        var plan = try #require(model.plan)
        plan.edits = []
        model.editsChanged(plan, actionName: "Remove Detection")
        #expect(model.close(), "nothing is left to save and nothing was ever written")
    }
}

/// Continuing a saved edit from a start screen and finding its tracks again.
@MainActor
struct ContinueEditTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("continue-edit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: imported(dir), withIntermediateDirectories: true)
        return dir
    }

    private func imported(_ dir: URL) -> URL { dir.appendingPathComponent("Imported", isDirectory: true) }

    private func writeTone(_ hz: Double, to url: URL) throws {
        let rate = 8000.0
        try AutoEditSession.writeWAV((0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * hz * Double($0) / rate)) }, rate: rate, to: url)
    }

    private func editor(_ dir: URL) -> MultitrackEditorModel {
        let name = "ContinueEditTests-\(UUID().uuidString)"
        let model = MultitrackEditorModel(settings: AutoEditSettingsStore(defaults: UserDefaults(suiteName: name)!))
        model.reviewsFolder = dir.appendingPathComponent("Reviews", isDirectory: true)
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        return model
    }

    private func waitReady(_ model: MultitrackEditorModel) async throws {
        for _ in 0..<200 where model.status != .ready {
            if case .failed(let message) = model.status {
                Issue.record("editor failed: \(message)")
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(model.status == .ready)
    }

    /// A saved edit with broken bookmarks and the tracks in reverse filename order.
    private func savedEdit(_ dir: URL) async throws -> (saved: MultitrackEditorModel.SavedEdit, plan: EditPlan) {
        let z = imported(dir).appendingPathComponent("z.wav")
        let a = imported(dir).appendingPathComponent("a.wav")
        try writeTone(220, to: z)
        try writeTone(330, to: a)
        let model = editor(dir)
        model.importTracks([z, a], restore: false)
        try await waitReady(model)
        var cut = ReviewEdit(kind: .contentTrim, scope: .both, startFrame: model.frame(8), endFrame: model.frame(10),
                             fadeFrames: 0, isEnabled: true)
        cut.decision = .accepted
        var plan = try #require(model.plan)
        let uncutSegments = plan.segments
        plan.edits = [cut]
        model.editsChanged(plan, actionName: "Add Time Cut")
        let edited = try #require(model.plan)
        try #require(edited.segments != uncutSegments)
        model.viewStart = 2
        model.viewDuration = 5
        model.playhead = 3
        model.savesReviews = true
        model.saveReviewNow()
        model.savesReviews = false
        let url = try #require(model.reviewLogURL)
        var log = try ReviewLog.read(url)
        log.trackBookmarks = [Data("x".utf8), Data("x".utf8)]
        try log.write(to: url)
        let saved = MultitrackEditorModel.SavedEdit(url: url, log: try ReviewLog.read(url))
        let savedView = ReviewLog.ViewState(start: 2, duration: 5, playhead: 3, selectedEdit: nil)
        try #require(saved.log.sources.count == 2)
        try #require(saved.log.records.first?.id == cut.id)
        try #require(saved.log.view == savedView)
        try #require(MultitrackEditorModel.reopenURLs(saved) == nil, "the saved bookmarks cannot reopen the tracks")
        return (saved, edited)
    }

    /// A log that is only listed, never opened.
    private func listedLog(_ name: String, savedAt seconds: Double) throws -> ReviewLog {
        let sources = try ["a", "b"].map { track in
            try JSONDecoder().decode(SourceInfo.self, from: Data(
                #"{"path":"/x/\#(name)-\#(track).wav","sha256":"\#(name)\#(track)","sampleRate":48000,"frames":48000}"#.utf8))
        }
        return ReviewLog(plan: EditPlan(sources: sources, settings: AutoEditSettings(), totalFrames: 48000),
                         app: "CastSnip", exported: false, now: Date(timeIntervalSince1970: seconds))
    }

    private func datedSavedEdit(_ dir: URL, hasDate: Bool = true) async throws -> MultitrackEditorModel.SavedEdit {
        var (saved, _) = try await savedEdit(dir)
        saved.log.updated = Date(timeIntervalSince1970: 1000)
        saved.log.changed = hasDate ? Date(timeIntervalSince1970: 500) : nil
        try saved.log.write(to: saved.url)
        let log = try ReviewLog.read(saved.url)
        try #require(log.updated == saved.log.updated && log.changed == saved.log.changed)
        return MultitrackEditorModel.SavedEdit(url: saved.url, log: log)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func reopeningAloneIsNotAChange(hasDate: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let saved = try await datedSavedEdit(dir, hasDate: hasDate)
        let expected = Date(timeIntervalSince1970: hasDate ? 500 : 1000)
        let urls = try #require(MultitrackEditorModel.reopenURLs(saved, importedFolder: imported(dir)))
        let model = editor(dir)
        defer { model.savesReviews = false }
        model.importTracks(urls, restore: true)
        try await waitReady(model)
        try #require(model.reviewLogURL == saved.url && model.viewStart == 2 && model.playhead == 3)
        model.savesReviews = true
        model.viewStart = 4
        model.playhead = 5
        model.saveReviewNow()
        let resaved = try ReviewLog.read(saved.url)
        #expect(resaved.updated > saved.log.updated)
        #expect(resaved.changed == expected)
        #expect(resaved.view?.start == 4 && resaved.view?.playhead == 5)
        try #require(model.close())
        #expect(try ReviewLog.read(saved.url).changed == expected)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aRealChangeMovesTheChangeDate(attachNotes: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let saved = try await datedSavedEdit(dir)
        let urls = try #require(MultitrackEditorModel.reopenURLs(saved, importedFolder: imported(dir)))
        let model = editor(dir)
        defer { model.savesReviews = false }
        model.importTracks(urls, restore: true)
        try await waitReady(model)
        try #require(model.reviewLogURL == saved.url)
        model.savesReviews = true
        if attachNotes {
            try #require(model.notes == nil)
            let before = try #require(model.plan)
            model.fetchesArticleTitlesOnAttach = false
            model.articleTitleShortener = { title, _ in ArticleTitleShortener.shortenByRules(title) }
            let notes = dir.appendingPathComponent("notes.md")
            try "# Show notes\n\n## Topic\nA new story.\n- Chapter link: https://example.org/story"
                .write(to: notes, atomically: true, encoding: .utf8)
            try #require(model.attachNotes(from: notes))
            try #require(model.notes != nil && model.plan == before)
        } else {
            var plan = try #require(model.plan)
            let cut = ReviewEdit(kind: .manual, scope: .both, startFrame: model.frame(12), endFrame: model.frame(13),
                                 fadeFrames: 0, isEnabled: true)
            let before = plan.segments
            plan.edits.append(cut)
            model.editsChanged(plan, actionName: "Add Time Cut")
            let after = try #require(model.plan)
            try #require(after.segments != before)
        }
        model.saveReviewNow()
        let resaved = try ReviewLog.read(saved.url)
        #expect(resaved.updated > saved.log.updated)
        let changed = try #require(resaved.changed)
        #expect(changed >= resaved.updated && changed.timeIntervalSince(resaved.updated) < 1)
        #expect(changed > saved.log.updated)
        // The listing date is stored with whole-second precision.
        try await Task.sleep(for: .seconds(1))
        model.viewStart = 4
        model.saveReviewNow()
        let movedView = try ReviewLog.read(saved.url)
        try #require(movedView.updated > resaved.updated)
        #expect(movedView.changed == changed)
        try #require(model.close())
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func changingTightenStateWithoutCutsMovesTheChangeDate(initiallyActive: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var saved = try await datedSavedEdit(dir)
        saved.log.tightenApplied = initiallyActive
        saved.log.tightenCuts = []
        try saved.log.write(to: saved.url)
        let urls = try #require(MultitrackEditorModel.reopenURLs(saved, importedFolder: imported(dir)))
        let model = editor(dir)
        defer { model.savesReviews = false }
        model.importTracks(urls, restore: true)
        try await waitReady(model)
        let before = try #require(model.plan)
        try #require(model.tightenActive == initiallyActive && before.tightenCuts.isEmpty)
        model.savesReviews = true
        model.saveReviewNow()
        try #require(try ReviewLog.read(saved.url).changed == saved.log.changed)
        if initiallyActive {
            model.clearTighten()
        } else {
            model.tighten()
            try await waitReady(model)
        }
        try #require(model.tightenActive != initiallyActive && model.plan == before)
        model.saveReviewNow()
        let changed = try ReviewLog.read(saved.url)
        #expect(changed.tightenApplied == !initiallyActive)
        let changeDate = try #require(changed.changed)
        #expect(changeDate > saved.log.updated)
        model.saveReviewNow()
        #expect(try ReviewLog.read(saved.url).changed == changeDate)
        try #require(model.close())
    }

    @Test(.timeLimit(.minutes(1))) func aChangeMadeWhileRestoringCounts() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let saved = try await datedSavedEdit(dir)
        try #require((saved.log.chapters ?? []).isEmpty)
        let urls = try #require(MultitrackEditorModel.reopenURLs(saved, importedFolder: imported(dir)))
        let model = editor(dir)
        defer { model.savesReviews = false }
        model.importTracks(urls, restore: true) { restored in
            restored.addChapterAtPlayhead()
        }
        try await waitReady(model)
        try #require(model.reviewLogURL == saved.url && model.chapters.count == 1)
        model.savesReviews = true
        model.saveReviewNow()
        let resaved = try ReviewLog.read(saved.url)
        let changed = try #require(resaved.changed)
        #expect(changed > saved.log.updated)
        #expect(changed >= resaved.updated && changed.timeIntervalSince(resaved.updated) < 1)
        #expect(resaved.chapters?.count == 1)
        try #require(model.close())
    }

    @Test(.timeLimit(.minutes(1))) func playingAnEditOrChapterIsNotAChange() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let saved = try await datedSavedEdit(dir)
        let urls = try #require(MultitrackEditorModel.reopenURLs(saved, importedFolder: imported(dir)))
        let model = editor(dir)
        defer { model.savesReviews = false }
        model.importTracks(urls, restore: true)
        try await waitReady(model)
        model.savesReviews = true
        model.addChapterAtPlayhead()
        model.saveReviewNow()
        let before = try #require(try ReviewLog.read(saved.url).changed)
        let edit = try #require(model.plan?.edits.first), chapter = try #require(model.chapters.first)
        try #require(!edit.auditioned && !chapter.auditioned)

        model.markAuditioned(edit.id)
        model.playFromChapter(chapter.id)
        model.saveReviewNow()
        let played = try ReviewLog.read(saved.url)
        #expect(played.records.first { $0.id == edit.id }?.auditioned == true)
        #expect(played.chapters?.first { $0.id == chapter.id }?.auditioned == true)
        #expect(played.changed == before)

        model.toggle(edit.id)
        model.saveReviewNow()
        #expect(try #require(try ReviewLog.read(saved.url).changed) > before)
        try #require(model.close())
    }

    @Test func savedEditsAreNewestFirstAndTheStartScreenShowsThree() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let absent = dir.appendingPathComponent("none")
        try #require(!FileManager.default.fileExists(atPath: absent.path))
        #expect(MultitrackEditorModel.savedEdits(in: absent).isEmpty)
        for (name, seconds) in [("two", 2000.0), ("four", 4000), ("one", 1000), ("three", 3000)] {
            let log = try listedLog(name, savedAt: seconds)
            try log.write(to: dir.appendingPathComponent(ReviewLog.fileName(for: log.sources)))
        }
        try Data("damaged".utf8).write(to: dir.appendingPathComponent("review-damaged.json"))
        let saved = MultitrackEditorModel.savedEdits(in: dir)
        try #require(saved.map { $0.title } == ["four-a + four-b", "three-a + three-b", "two-a + two-b", "one-a + one-b"])
        #if os(iOS)
        let firstThree = Array(saved.prefix(3)).map { $0.id }
        #expect(ImportedListView.continueRows(saved, selecting: false).map { $0.id } == firstThree)
        #expect(ImportedListView.continueRows(saved, selecting: true).isEmpty)
        #expect(ImportedListView.continueRows([], selecting: false).isEmpty)
        #endif
    }

    @Test func summaryCountsEditsAndReviewedOnes() throws {
        var log = try listedLog("one", savedAt: 1000)
        var plan = EditPlan(sources: log.sources, settings: AutoEditSettings(), totalFrames: 48000)
        var decided = ReviewEdit(kind: .manual, scope: .both, startFrame: 0, endFrame: 100, fadeFrames: 0, isEnabled: true)
        decided.decision = .accepted
        plan.edits = [decided, ReviewEdit(kind: .manual, scope: .both, startFrame: 200, endFrame: 300, fadeFrames: 0, isEnabled: true)]
        let records = ReviewLog(plan: plan, app: "CastSnip", exported: false).records
        try #require(records.count == 2)
        try #require(records[0].decision != nil && records[1].decision == nil)
        log.records = Array(repeating: records[0], count: 1200) + [records[1]]
        let saved = MultitrackEditorModel.SavedEdit(url: URL(fileURLWithPath: "/x/review.json"), log: log)
        #expect(saved.summary == "Saved \(log.updated.formatted(date: .abbreviated, time: .shortened)) · \(1201.formatted()) edits · \(1200.formatted()) reviewed")
    }

    @Test(.timeLimit(.minutes(1))) func failedBookmarksReopenFromImportedInTrackOrderAndRestore() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (saved, plan) = try await savedEdit(dir)
        let urls = try #require(MultitrackEditorModel.reopenURLs(saved, importedFolder: imported(dir)))
        #expect(urls.map { $0.lastPathComponent } == ["z.wav", "a.wav"])

        let model = editor(dir)
        model.importTracks(urls, restore: true)
        try await waitReady(model)
        #expect(model.reviewLogURL?.lastPathComponent == saved.url.lastPathComponent)
        #expect(model.plan?.edits.map { $0.id } == plan.edits.map { $0.id })
        #expect(model.plan?.edits.first?.decision == .accepted)
        #expect(model.plan?.segments == plan.segments)
        #expect(model.viewStart == 2)
        #expect(model.viewDuration == 5)
        #expect(model.playhead == 3)
    }

    @Test(.timeLimit(.minutes(1))) func aBookmarkToReplacedAudioFallsBackToTheImportedRecording() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var (saved, _) = try await savedEdit(dir)
        let local = try #require(MultitrackEditorModel.reopenURLs(saved, importedFolder: imported(dir)))
        let bookmarked = local.map { dir.appendingPathComponent($0.lastPathComponent) }
        for (copy, original) in zip(bookmarked, local) {
            try FileManager.default.copyItem(at: original, to: copy)
        }
        saved.log.trackBookmarks = try bookmarked.map {
            try $0.bookmarkData(options: SecurityScopedBookmarkStore.creationOptions, includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        let replacement = dir.appendingPathComponent("replacement.wav")
        try writeTone(440, to: replacement)
        let differentAudio = try Data(contentsOf: replacement)
        try differentAudio.write(to: bookmarked[0])
        try #require(EpisodeNotes.sha256(differentAudio) != saved.log.sources[0].sha256)
        let bookmarksOnly = try #require(MultitrackEditorModel.reopenURLs(saved))
        try #require(bookmarksOnly.map { $0.resolvingSymlinksInPath() } == bookmarked.map { $0.resolvingSymlinksInPath() })

        let urls = try #require(MultitrackEditorModel.reopenURLs(saved, importedFolder: imported(dir)))
        #expect(urls.map { $0.resolvingSymlinksInPath() } == [local[0], bookmarked[1]].map { $0.resolvingSymlinksInPath() })
        try FileManager.default.removeItem(at: local[0])
        #expect(MultitrackEditorModel.reopenURLs(saved, importedFolder: imported(dir)) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func continueEditOpensBothTracksInOrder() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (saved, _) = try await savedEdit(dir)
        let workspace = Workspace()
        workspace.importedFolder = imported(dir)
        #if os(iOS)
        workspace.transcribesInBackground = false
        let suite = dir.lastPathComponent
        workspace.defaults = try #require(UserDefaults(suiteName: suite))
        defer { workspace.defaults.removePersistentDomain(forName: suite) }
        workspace.reviewsFolder = saved.url.deletingLastPathComponent()
        #else
        // A failed lookup presents a modal alert on macOS.
        try #require(MultitrackEditorModel.reopenURLs(saved, importedFolder: workspace.importedFolder) != nil)
        #endif
        workspace.continueEdit(saved)
        #if os(iOS)
        let pending = try #require(workspace.trackReopenTask)
        #expect(workspace.multitrack == nil)
        await pending.value
        #endif
        let model = try #require(workspace.multitrack)
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        defer { workspace.closeMultitrack(confirm: false) }
        #expect(model.trackURLs.map { $0.lastPathComponent } == ["z.wav", "a.wav"])
        try await waitReady(model)
    }

    #if os(iOS)
    @Test(.timeLimit(.minutes(1))) func continueEditRejectsTracksChangedAfterResolution() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (saved, _) = try await savedEdit(dir)
        let urls = try #require(MultitrackEditorModel.reopenURLs(saved, importedFolder: imported(dir)))
        let before = try Data(contentsOf: saved.url)
        let replacement = dir.appendingPathComponent("replacement.wav")
        try writeTone(440, to: replacement)
        let changed = try Data(contentsOf: replacement)
        try #require(EpisodeNotes.sha256(changed) != saved.log.sources[0].sha256)
        try #require(!saved.log.records.isEmpty)
        let suite = dir.lastPathComponent
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = Workspace(defaults: defaults)
        workspace.importedFolder = imported(dir)
        workspace.reviewsFolder = saved.url.deletingLastPathComponent()
        workspace.transcribesInBackground = false
        defer { workspace.closeMultitrack(confirm: false) }

        workspace.continueEdit(saved) { resolved in
            guard resolved == urls else { return false }
            return (try? changed.write(to: resolved[0], options: .atomic)) != nil
        }
        let pending = try #require(workspace.trackReopenTask)
        await pending.value
        try #require(try Data(contentsOf: urls[0]) == changed)
        for _ in 0..<200 where workspace.multitrack != nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(workspace.multitrack == nil)
        #expect(SessionRestore.multitrack(defaults: defaults) == nil)
        #expect(try Data(contentsOf: saved.url) == before)
        #expect(MultitrackEditorModel.savedEdits(in: workspace.reviewsFolder).map { $0.url } == [saved.url])
    }
    #endif

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aMissingTrackOpensNothingAndKeepsTheSavedEdit(replaced: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (saved, _) = try await savedEdit(dir)
        let before = try Data(contentsOf: saved.url)
        try #require(MultitrackEditorModel.reopenURLs(saved, importedFolder: imported(dir)) != nil)
        let b = imported(dir).appendingPathComponent("a.wav")
        try FileManager.default.removeItem(at: b)
        if replaced {
            try writeTone(440, to: b)
            let replacement = try Data(contentsOf: b)
            try #require(EpisodeNotes.sha256(replacement) != saved.log.sources[1].sha256)
        } else {
            try #require(!FileManager.default.fileExists(atPath: b.path))
        }

        #expect(MultitrackEditorModel.reopenURLs(saved, importedFolder: imported(dir)) == nil)
        #if os(iOS)
        try #require(DialogCenter.shared.current == nil)
        let workspace = Workspace()
        workspace.importedFolder = imported(dir)
        workspace.continueEdit(saved)
        let pending = try #require(workspace.trackReopenTask)
        await pending.value
        #expect(workspace.multitrack == nil)
        let notice = try #require(DialogCenter.shared.current)
        defer { DialogCenter.shared.dismiss(notice.id) }
        #expect(notice.title == "Choose the tracks again")
        #endif
        #expect(try Data(contentsOf: saved.url) == before)
    }

    @Test func onlyIPadLooksInImported() {
        #if os(iOS)
        #expect(Workspace().importedFolder == ImportedFilesStore.shared.directory)
        #else
        #expect(Workspace().importedFolder == nil)
        #endif
    }
}

#if os(iOS)
/// What a launch brings back after the app ended with a multitrack edit open. Each launch uses
/// a new app with the same defaults and review folder.
@MainActor
@Suite(.serialized)
struct MultitrackRelaunchTests {
    private struct Sandbox {
        let root: URL
        let suite: String
        let defaults: UserDefaults
        var reviews: URL { root.appendingPathComponent("Reviews", isDirectory: true) }
        var recorded: String? { SessionRestore.multitrack(defaults: defaults)?.name }
        var recordedFrame: Int64? { SessionRestore.multitrack(defaults: defaults)?.outputFrame }

        func remove() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    enum UnavailableEdit: CaseIterable, Sendable {
        case missingTrack, changedTracks, changedTracksWithSavedReview, missingLog
    }

    enum SavedRoomPosition: CaseIterable, Sendable {
        case inside, outside, differentAnchor
    }

    private func sandbox() throws -> Sandbox {
        let suite = "relaunch-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return Sandbox(root: root, suite: suite, defaults: defaults)
    }

    private func launch(_ box: Sandbox, paths: ContainerPaths = .init()) -> CastSnipApp {
        let app = CastSnipApp(launchDefaults: box.defaults, paths: paths)
        app.workspace.reviewsFolder = box.reviews
        app.workspace.importedFolder = box.root.appendingPathComponent("Imported", isDirectory: true)
        app.workspace.transcribesInBackground = false
        return app
    }

    /// Two 10 s tone tracks. A different pitch gives a different review log name.
    private func tracks(_ name: String, pitch: Double = 220, in box: Sandbox) throws -> [URL] {
        let rate = 8000.0
        let tone = (0..<Int(rate * 10)).map { Float(0.2 * sin(2 * Double.pi * pitch * Double($0) / rate)) }
        let a = box.root.appendingPathComponent("\(name)-a.wav")
        let b = box.root.appendingPathComponent("\(name)-b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        return [a, b]
    }

    private func wait(until done: () -> Bool) async throws {
        for _ in 0..<200 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(done())
    }

    /// The workspace's current model, with audio playback disabled.
    private func quiet(_ app: CastSnipApp) throws -> MultitrackEditorModel {
        let model = try #require(app.workspace.multitrack)
        model.playsAudio = false
        return model
    }

    private func reopenedModel(_ app: CastSnipApp) async throws -> MultitrackEditorModel {
        let pending = try #require(app.workspace.trackReopenTask)
        await pending.value
        return try quiet(app)
    }

    private func waitRecorded(_ model: MultitrackEditorModel, _ box: Sandbox) async throws {
        try await wait {
            model.status == .ready && model.reviewFileName != nil && box.recorded == model.reviewFileName
        }
    }

    private func open(_ urls: [URL], in app: CastSnipApp, _ box: Sandbox) async throws -> MultitrackEditorModel {
        app.workspace.openHostTracks(urls, restore: false)
        let model = try quiet(app)
        try await waitRecorded(model, box)
        return model
    }

    /// Adds an accepted cut, moves the view and playhead, and sends the app to the background.
    private func editAndBackground(_ model: MultitrackEditorModel) throws -> ReviewEdit {
        var cut = ReviewEdit(kind: .manual, scope: .both, startFrame: model.frame(5), endFrame: model.frame(6),
                             fadeFrames: 0, isEnabled: true)
        cut.decision = .accepted
        var plan = try #require(model.plan)
        plan.edits.append(cut)
        model.editsChanged(plan, actionName: "Add Cut")
        model.viewDuration = 4
        model.viewStart = 1
        model.playhead = 3
        let name = try #require(model.reviewFileName)
        try #require(!FileManager.default.fileExists(atPath: model.reviewsFolder.appendingPathComponent(name).path))
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        return cut
    }

    /// End the run without changing the recorded edit or writing another review.
    private func end(_ app: CastSnipApp, defaults: UserDefaults) {
        app.workspace.multitrack?.savesReviews = false
        app.workspace.defaults = defaults
        app.workspace.closeMultitrack(confirm: false)
    }

    /// A finished run that left an edit open, plus an episode recorded behind it.
    private func leaveAnEditOpen(_ box: Sandbox, ended: Sandbox) async throws
        -> (name: String, log: URL, tracks: [URL], cut: ReviewEdit, episode: URL) {
        let app = launch(box)
        defer { app.workspace.closeMultitrack(confirm: false) }
        let urls = try tracks("one", in: box)
        let model = try await open(urls, in: app, box)
        let cut = try editAndBackground(model)
        let name = try #require(box.recorded)
        let log = box.reviews.appendingPathComponent(name)
        let saved = try ReviewLog.read(log)
        try #require(saved.records.contains { $0.id == cut.id })
        try #require(saved.trackBookmarks?.count == 2)
        let episode = box.root.appendingPathComponent("episode.mp3")
        try Data("x".utf8).write(to: episode)
        SessionRestore.save(url: episode, playhead: 42.5, defaults: box.defaults)
        try #require(SessionRestore.load(defaults: box.defaults)?.playhead == 42.5)
        end(app, defaults: ended.defaults)
        try #require(box.recorded == name)
        return (name, log, urls, cut, episode)
    }

    /// The episode route prepares this position before it opens the file.
    private func episodeWasRequested(_ app: CastSnipApp, _ episode: URL) -> Bool {
        app.podcastAudioFile.sessionPlayhead.position(for: episode) != 0
    }

    private func dismissNotice(titled title: String) {
        if let notice = DialogCenter.shared.current, notice.title == title {
            DialogCenter.shared.dismiss(notice.id)
        }
    }

    @Test(.timeLimit(.minutes(1))) func anEditIsRecordedWhenItLoadsAndClearedWhenItCloses() async throws {
        let box = try sandbox()
        defer { box.remove() }
        let app = launch(box)
        defer { app.workspace.closeMultitrack(confirm: false) }

        app.workspace.openHostTracks(try tracks("one", in: box), restore: false)
        let model = try quiet(app)
        try #require(model.isBusy && model.plan == nil)
        #expect(box.recorded == nil)

        try await wait { model.status == .ready }
        let name = try #require(model.reviewFileName)
        try await wait { box.recorded == name }
        #expect(model.reviewLogURL == nil)
        #expect(box.recorded == name)

        app.workspace.closeMultitrack(confirm: false)
        try #require(app.workspace.multitrack == nil)
        #expect(box.recorded == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func mixAndFinishRestoresTheMetadataEditAfterMovingTheContainer(legacy: Bool) async throws {
        let box = try sandbox()
        defer { box.remove() }
        let app = launch(box)
        defer { app.workspace.closeMultitrack(confirm: false) }
        let model = try await open(tracks("one", in: box), in: app, box)
        let review = try #require(box.recorded)
        model.settings = AutoEditSettingsStore(defaults: box.defaults)
        model.settings.tightenOnExport = false
        model.playhead = 2
        model.addChapterAtPlayhead()
        let mark = try #require(model.chapters.first?.id)
        model.renameChapter(mark, to: "Opening")
        let containers = box.root.resolvingSymlinksInPath().appendingPathComponent("Containers/Data/Application")
        let home = containers.appendingPathComponent(UUID().uuidString)
        let nextHome = containers.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let paths = ContainerPaths(home: home.path)
        let storagePaths = legacy ? ContainerPaths(home: nil) : paths
        let drafts = EditDrafts(folder: home.appendingPathComponent("Drafts"), importedDirectory: home.appendingPathComponent("Imported"),
                               defaults: box.defaults, paths: storagePaths)
        let audio = app.podcastAudioFile
        var document = DocumentOpenState()
        let route = DocumentLoad.Route(document: { document }, setDocument: { document = $0 },
                                       audioFile: audio, drafts: drafts, dialogs: DialogCenter(),
                                       defaults: box.defaults, paths: storagePaths)
        var load: Task<Void, Never>?
        let view = MultitrackEditorView(model: model, windowWidth: 1180, openInEditor: { url, previous in
            ContentView.openMix(url, previousSidecar: previous, workspace: app.workspace, podcastAudioFile: audio) { mix in
                #expect(SessionRestore.multitrack(defaults: box.defaults) == nil)
                load = route.open(mix)
            }
        }, close: {})
        try #require(box.recorded == review && app.workspace.multitrack === model)
        view.padPerform(.mixAndOpen, root: home.appendingPathComponent("Mixes"), defaults: box.defaults)
        try await wait { load != nil }
        let task = try #require(load)
        let mix = try #require(document.fileURL)
        // The restore record must exist before any background notification or draft save.
        #expect(SessionRestore.load(defaults: box.defaults, paths: paths)?.url == mix)
        try #require(app.workspace.multitrack == nil && model.isClosed)
        model.saveNow()
        #expect(model.didSaveReview == nil)
        #expect(box.recorded == nil)
        await task.value
        try #require(audio.podcast.file != nil && audio.podcast.url == mix)
        try #require(audio.podcast.title != "Edited episode")
        try #require(SessionRestore.load(defaults: box.defaults, paths: paths)?.playhead == 0)
        try #require(drafts.stored(for: mix) == .none)
        audio.getTitle().wrappedValue = "Edited episode"
        let player = AudioPlayerManager()
        ContentView.loadPlayer(player, url: mix, audioFile: audio)
        try #require(player.duration > 3)
        player.seek(to: 3)
        try #require(player.currentTime == 3 && audio.sessionPlayhead.position(for: mix) == 3)
        try #require(audio.hasUnsavedChanges && audio.podcast.title == "Edited episode")
        try await wait { FileManager.default.fileExists(atPath: drafts.draftFolder(for: mix).path) }
        #expect(SessionRestore.load(defaults: box.defaults, paths: paths)?.playhead == 3)

        try FileManager.default.moveItem(at: home, to: nextHome)
        try #require(!FileManager.default.fileExists(atPath: mix.path))
        let nextPaths = ContainerPaths(home: nextHome.path)
        let nextDrafts = EditDrafts(folder: nextHome.appendingPathComponent("Drafts"), importedDirectory: nextHome.appendingPathComponent("Imported"),
                                   defaults: box.defaults, paths: nextPaths)
        let relaunched = launch(box, paths: nextPaths)
        let reopened = relaunched.podcastAudioFile
        var restoredDocument = DocumentOpenState()
        let restoredRoute = DocumentLoad.Route(document: { restoredDocument }, setDocument: { restoredDocument = $0 },
                                               audioFile: reopened, drafts: nextDrafts, dialogs: DialogCenter(),
                                               defaults: box.defaults, paths: nextPaths)
        try #require(relaunched.workspace.restoreGate.loading == .episode)
        relaunched.restoreAfterLaunch(route: restoredRoute)
        try await wait { relaunched.workspace.restoreGate.loading == nil }
        let movedMix = URL(fileURLWithPath: nextPaths.resolve(paths.stored(mix.path)))
        #expect(restoredDocument.fileURL == movedMix)
        #expect(reopened.podcast.url == movedMix)
        #expect(reopened.podcast.title == "Edited episode")
        #expect(reopened.hasUnsavedChanges)
        let restoredPlayer = AudioPlayerManager()
        ContentView.loadPlayer(restoredPlayer, url: movedMix, audioFile: reopened)
        #expect(restoredPlayer.currentTime == 3)
        #expect(box.recorded == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func mixAndFinishKeepsTheMetadataOfAClosedEpisode(damagedSidecar: Bool) async throws {
        let box = try sandbox()
        defer { box.remove() }
        let app = launch(box)
        defer { app.workspace.closeMultitrack(confirm: false) }
        let drafts = EditDrafts(folder: box.root.appendingPathComponent("Drafts"),
                                importedDirectory: box.root.appendingPathComponent("Imported"), defaults: box.defaults)
        let audio = app.podcastAudioFile
        var document = DocumentOpenState()
        let route = DocumentLoad.Route(document: { document }, setDocument: { document = $0 }, audioFile: audio,
                                       drafts: drafts, dialogs: DialogCenter(), defaults: box.defaults)
        var notices: [String] = []
        func mixAndFinish(_ model: MultitrackEditorModel) async throws -> URL {
            model.settings = AutoEditSettingsStore(defaults: box.defaults)
            model.settings.tightenOnExport = false
            var load: Task<Void, Never>?
            let view = MultitrackEditorView(model: model, windowWidth: 1180, openInEditor: { url, previous in
                ContentView.openMix(url, previousSidecar: previous, workspace: app.workspace, podcastAudioFile: audio,
                                    drafts: drafts, openPodcast: { load = route.open($0) },
                                    notice: { title, _ in notices.append(title) })
            }, close: {})
            view.padPerform(.mixAndOpen, root: box.root.appendingPathComponent("Mixes"), defaults: box.defaults)
            try await wait { load != nil }
            await load?.value
            return try #require(document.fileURL)
        }

        let model = try await open(tracks("one", in: box), in: app, box)
        for (time, title) in [(2.0, "Opening"), (6.0, "Second")] {
            model.playhead = time
            model.addChapterAtPlayhead()
            model.renameChapter(try #require(model.selectedChapterID), to: title)
        }
        let first = try await mixAndFinish(model)
        try #require(audio.podcast.chapters.map { $0.title } == ["Intro", "Opening", "Second"])
        try #require(audio.podcast.title != "Edited title")
        audio.podcast.title = "Edited title"
        audio.podcast.summary = "Edited summary"
        audio.podcast.logo = TestImage.solid(.blue, side: 4)
        audio.podcast.chapters[1].title = "Typed opening"
        audio.podcast.chapters[1].url = "https://example.com/opening"
        audio.podcast.chapters[1].image = TestImage.solid(.green, side: 3)
        audio.podcast.chapters[2].title = "Typed second"
        audio.markAsModified()
        route.requestLeave(then: .close, canAutosave: false, autosave: { false }) { Issue.record("Not kept: \($0)") }
        try #require(audio.podcast.url == nil && app.workspace.multitrack == nil)
        let json = drafts.draftFolder(for: first).appendingPathComponent(EditDrafts.draftFileName)
        let bytes = try Data(contentsOf: json)
        let kept = try JSONDecoder().decode(EditDraft.self, from: bytes)
        try #require(kept.title == "Edited title")
        if damagedSidecar {
            let sidecar = ChapterSidecar.url(forMix: first)
            let original = try ChapterSidecar.read(sidecar)
            try #require(original.chapters.contains { $0.title == "Second" })
            try Data("{".utf8).write(to: sidecar)
            #expect(throws: (any Error).self) { _ = try ChapterSidecar.read(sidecar) }
        }

        let saved = try #require(MultitrackEditorModel.savedEdits(in: box.reviews).first)
        app.workspace.continueEdit(saved)
        let reopened = try await reopenedModel(app)
        try await waitRecorded(reopened, box)
        let second = try #require(reopened.chapters.first { $0.title == "Second" })
        let review = try #require(reopened.reviewFileName)
        reopened.renameChapter(second.id, to: "Renamed in the edit")
        try #require(audio.podcast.url == nil)
        let remix = try await mixAndFinish(reopened)

        #expect(remix != first)
        #expect(audio.podcast.url == remix)
        #expect(FileManager.default.fileExists(atPath: first.path))
        #expect(try Data(contentsOf: json) == bytes)
        if damagedSidecar {
            try #require(try HiddenMix.others(than: remix, review: review).contains(first))
            #expect(audio.podcast.title != "Edited title")
            #expect(audio.podcast.chapters.map { $0.title } == ["Intro", "Opening", "Renamed in the edit"])
            #expect(notices == ["Earlier metadata couldn’t be carried over"])
            return
        }
        #expect(audio.podcast.title == "Edited title")
        #expect(audio.podcast.summary == "Edited summary")
        #expect(audio.podcast.logo?.size == CGSize(width: 4, height: 4))
        try #require(audio.podcast.chapters.map { $0.title } == ["Intro", "Typed opening", "Renamed in the edit"])
        #expect(audio.podcast.chapters[1].url == "https://example.com/opening")
        #expect(audio.podcast.chapters[1].image?.size == CGSize(width: 3, height: 3))
        #expect(audio.carryOverNote == nil)
        #expect(notices.isEmpty)
        // The carried metadata is kept for the new mix too.
        guard case .draft(let draft) = drafts.stored(for: remix) else { Issue.record("No draft for the new mix"); return }
        #expect(draft.title == "Edited title")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aRefusedCloseKeepsTheRecord(rendering: Bool) async throws {
        let box = try sandbox()
        defer { box.remove() }
        let app = launch(box)
        defer { app.workspace.closeMultitrack(confirm: false) }
        let model = try await open(tracks("one", in: box), in: app, box)
        let name = try #require(box.recorded)
        let replacement = try tracks("two", pitch: 330, in: box)
        let title = rendering ? "Export in progress" : "This edit couldn't be saved"
        defer {
            model.reviewsFolder = box.reviews
            model.status = .ready
            dismissNotice(titled: title)
        }

        if rendering {
            model.status = .busy("Rendering…")
            try #require(model.isRendering)
        } else {
            model.reviewsFolder = box.root.appendingPathComponent("not-a-folder")
            try Data("x".utf8).write(to: model.reviewsFolder)
            model.addChapterAtPlayhead()
            try #require(model.selectedChapterID != nil)
        }

        app.workspace.closeMultitrack(confirm: false)
        dismissNotice(titled: title)
        try #require(app.workspace.multitrack === model)
        if !rendering { try #require(model.reviewSaveError != nil) }
        #expect(box.recorded == name)

        app.workspace.openHostTracks(replacement, restore: false)
        dismissNotice(titled: title)
        #expect(app.workspace.multitrack === model)
        #expect(box.recorded == name)

        model.reviewsFolder = box.reviews
        model.status = .ready
        app.workspace.closeMultitrack(confirm: false)
        try #require(app.workspace.multitrack == nil)
        #expect(box.recorded == nil)
    }

    @Test(.timeLimit(.minutes(1))) func openingAnotherEditReplacesTheRecord() async throws {
        let box = try sandbox()
        defer { box.remove() }
        let app = launch(box)
        defer { app.workspace.closeMultitrack(confirm: false) }
        let first = try await open(tracks("one", in: box), in: app, box)
        let firstName = try #require(box.recorded)

        app.workspace.openHostTracks(try tracks("two", pitch: 330, in: box), restore: false)
        let second = try quiet(app)
        try #require(first.isClosed && second.isBusy)
        #expect(box.recorded == nil)
        try await waitRecorded(second, box)
        let secondName = try #require(second.reviewFileName)
        try #require(firstName != secondName)
        #expect(box.recorded == secondName)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func openingAnotherEditDiscardsPendingTrackLookup(automatic: Bool) async throws {
        let box = try sandbox()
        defer { box.remove() }
        let ended = try sandbox()
        defer { ended.remove() }
        let saved = try await leaveAnEditOpen(box, ended: ended)
        let replacement = try tracks("two", pitch: 330, in: box)
        let app = launch(box)
        defer { app.workspace.closeMultitrack(confirm: false) }

        if automatic {
            app.restoreAfterLaunch()
        } else {
            app.workspace.continueEdit(.init(url: saved.log, log: try ReviewLog.read(saved.log)))
        }
        let pending = try #require(app.workspace.trackReopenTask)
        try #require(app.workspace.multitrack == nil)
        let model = try await open(replacement, in: app, box)
        await pending.value

        try #require(model.reviewFileName != saved.name)
        #expect(pending.isCancelled)
        #expect(app.workspace.multitrack === model)
        #expect(box.recorded == model.reviewFileName)
    }

    @Test(.timeLimit(.minutes(1))) func aLaunchReopensTheEditWhereItWasLeft() async throws {
        let box = try sandbox()
        defer { box.remove() }
        let ended = try sandbox()
        defer { ended.remove() }
        let saved = try await leaveAnEditOpen(box, ended: ended)
        let app = launch(box)
        defer { app.workspace.closeMultitrack(confirm: false) }

        try #require(box.recorded == saved.name)
        try #require(app.workspace.multitrack == nil)
        #expect(app.workspace.restoreGate.loading == .edit)
        app.restoreAfterLaunch()
        try #require(app.workspace.trackReopenTask != nil && app.workspace.multitrack == nil)
        #expect(app.workspace.restoreGate.loading == .edit)
        withObservationTracking {
            _ = app.workspace.restoreGate.loading
        } onChange: { [weak workspace = app.workspace, name = saved.name] in
            MainActor.assumeIsolated {
                #expect(workspace?.multitrack?.reviewLogURL?.lastPathComponent == name)
                #expect(workspace?.multitrack?.savesReviews == true)
            }
        }
        let model = try await reopenedModel(app)
        try await waitRecorded(model, box)

        #expect(app.workspace.restoreGate.loading == nil)
        let cut = try #require(model.plan?.edits.first { $0.id == saved.cut.id })
        #expect(cut.startFrame == saved.cut.startFrame)
        #expect(cut.endFrame == saved.cut.endFrame)
        #expect(cut.isEnabled)
        #expect(cut.decision == .accepted)
        #expect(model.viewStart == 1)
        #expect(model.viewDuration == 4)
        #expect(model.playhead == 3)
        #expect(!model.isPlaying)
        #expect(model.reviewLogURL?.lastPathComponent == saved.name)
        #expect(model.savesReviews)
        #expect(!episodeWasRequested(app, saved.episode))
    }

    @Test(.timeLimit(.minutes(1)), arguments: SavedRoomPosition.allCases)
    func aLaunchRestoresOnlyAnOutputFrameAtTheSavedPlayhead(_ position: SavedRoomPosition) async throws {
        let box = try sandbox()
        defer { box.remove() }
        let ended = try sandbox()
        defer { ended.remove() }
        let first = launch(box)
        defer { first.workspace.closeMultitrack(confirm: false) }
        let model = try await open(tracks("one", in: box), in: first, box)
        var plan = try #require(model.plan)
        plan.gaps = [Gap(atFrame: model.frame(3), lengthFrames: model.frame(2))]
        model.editsChanged(plan, actionName: "Insert Room")
        let installed = try #require(model.plan)
        let output = model.frame(4)
        let room = try #require(installed.gapSegment(atOutput: output))
        try #require(room.sourceStart == model.frame(3) && room.outputEnd > output)
        try #require(installed.outputFrame(ofSource: room.sourceStart) != output)
        model.playhead = 3
        model.playheadOutput = (output, model.playhead)
        model.saveReviewNow()
        let url = try #require(model.reviewLogURL)
        var log = try ReviewLog.read(url)
        try #require(log.view?.playhead == 3 && log.gaps == installed.gaps)
        #expect(box.recordedFrame == output)
        if position == .differentAnchor {
            log.view?.playhead = 2
            try log.write(to: url)
        } else if position == .outside {
            try #require(installed.gapSegment(atOutput: room.outputEnd) == nil)
            SessionRestore.saveMultitrack(url.lastPathComponent, outputFrame: room.outputEnd, defaults: box.defaults)
        }
        end(first, defaults: ended.defaults)

        let app = launch(box)
        defer { app.workspace.closeMultitrack(confirm: false) }
        app.restoreAfterLaunch()
        #expect(box.recordedFrame == nil)
        let reopened = try await reopenedModel(app)
        try await waitRecorded(reopened, box)

        #expect(reopened.playhead == (position == .differentAnchor ? 2 : 3))
        #expect(reopened.playheadOutput?.frame == (position == .inside ? output : nil))
        #expect(box.recordedFrame == (position == .inside ? output : nil))
        if position == .inside && reopened.collapsed { #expect(reopened.displayPlayhead == 4) }
        app.workspace.closeMultitrack(confirm: false)
        try #require(app.workspace.multitrack == nil)
        #expect(box.recorded == nil && box.recordedFrame == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func anIncomingFileWinsOverTheRecordedEdit(duringLookup: Bool) async throws {
        let box = try sandbox()
        defer { box.remove() }
        let ended = try sandbox()
        defer { ended.remove() }
        let saved = try await leaveAnEditOpen(box, ended: ended)
        let before = try Data(contentsOf: saved.log)
        let app = launch(box)
        defer { app.workspace.closeMultitrack(confirm: false) }

        try #require(box.recorded == saved.name)
        var pending: Task<Void, Never>?
        if duringLookup {
            app.restoreAfterLaunch()
            pending = try #require(app.workspace.trackReopenTask)
        }
        try #require(app.workspace.multitrack == nil)
        try #require(app.workspace.restoreGate.loading == .edit)

        app.noteIncomingFile()
        #expect(app.workspace.restoreGate.loading == nil)
        app.restoreAfterLaunch()
        if let pending {
            await pending.value
            #expect(pending.isCancelled)
        }

        #expect(app.workspace.trackReopenTask == nil)
        #expect(app.workspace.multitrack == nil)
        #expect(box.recorded == nil)
        #expect(try Data(contentsOf: saved.log) == before)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func episodesCancelsTheRecordedEdit(duringLookup: Bool) async throws {
        let box = try sandbox()
        defer { box.remove() }
        let ended = try sandbox()
        defer { ended.remove() }
        let saved = try await leaveAnEditOpen(box, ended: ended)
        let app = launch(box)
        defer { app.workspace.closeMultitrack(confirm: false) }
        try #require(box.recorded == saved.name)
        var pending: Task<Void, Never>?
        if duringLookup {
            app.restoreAfterLaunch()
            pending = try #require(app.workspace.trackReopenTask)
        }
        try #require(app.workspace.multitrack == nil)
        try #require(app.workspace.restoreGate.loading == .edit)

        app.padShowEpisodes()
        #expect(app.workspace.restoreGate.loading == nil)
        app.restoreAfterLaunch()
        if let pending {
            await pending.value
            #expect(pending.isCancelled)
        }

        #expect(app.workspace.trackReopenTask == nil)
        #expect(app.workspace.multitrack == nil)
        #expect(box.recorded == nil)
        #expect(SessionRestore.load(defaults: box.defaults) == nil)
        #expect(!episodeWasRequested(app, saved.episode))
    }

    @Test(.timeLimit(.minutes(1)), arguments: UnavailableEdit.allCases)
    func aLaunchWithoutTheSavedEditOpensNothing(_ unavailable: UnavailableEdit) async throws {
        let box = try sandbox()
        defer { box.remove() }
        let ended = try sandbox()
        defer { ended.remove() }
        let saved = try await leaveAnEditOpen(box, ended: ended)
        let before = try Data(contentsOf: saved.log)
        var otherReview: (url: URL, bytes: Data)?

        switch unavailable {
        case .missingTrack:
            try FileManager.default.removeItem(at: saved.tracks[1])
            try #require(!FileManager.default.fileExists(atPath: saved.tracks[1].path))
        case .changedTracks, .changedTracksWithSavedReview:
            let original = try Data(contentsOf: saved.tracks[0])
            let replacements = try tracks("changed", pitch: 330, in: box)
            // Keep the bookmarked files in place while replacing their audio.
            for (track, replacement) in zip(saved.tracks, replacements) {
                try Data(contentsOf: replacement).write(to: track)
            }
            let changed = try Data(contentsOf: saved.tracks[0])
            try #require(changed != original)
            if unavailable == .changedTracksWithSavedReview {
                let app = launch(box)
                defer { app.workspace.closeMultitrack(confirm: false) }
                let model = try await open(saved.tracks, in: app, box)
                let otherName = try #require(box.recorded)
                try #require(otherName != saved.name)
                _ = try editAndBackground(model)
                let url = try #require(model.reviewLogURL)
                end(app, defaults: ended.defaults)
                var log = try ReviewLog.read(url)
                log.app = "Saved Review"
                try log.write(to: url)
                otherReview = (url, try Data(contentsOf: url))
                SessionRestore.saveMultitrack(saved.name, defaults: box.defaults)
            }
        case .missingLog:
            try FileManager.default.removeItem(at: saved.log)
            try #require(!FileManager.default.fileExists(atPath: saved.log.path))
        }

        let app = launch(box)
        defer { app.workspace.closeMultitrack(confirm: false) }
        try #require(box.recorded == saved.name)
        try #require(app.workspace.restoreGate.loading == .edit)
        app.restoreAfterLaunch()
        let pending = try #require(app.workspace.trackReopenTask)
        await pending.value

        #expect(app.workspace.restoreGate.loading == nil)
        #expect(app.workspace.multitrack == nil)
        #expect(box.recorded == nil)
        #expect(!episodeWasRequested(app, saved.episode))
        #expect(DialogCenter.shared.current?.title != "Choose the tracks again")
        #expect(DialogCenter.shared.current?.title != "This edit couldn't be saved")
        if unavailable != .missingLog {
            #expect(try Data(contentsOf: saved.log) == before)
        }
        if let otherReview {
            #expect(try Data(contentsOf: otherReview.url) == otherReview.bytes)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func anAutomaticOpenStartsTranscriptionOnlyAfterReviewVerification(matches: Bool) async throws {
        let box = try sandbox()
        defer { box.remove() }
        let app = launch(box)
        defer { app.workspace.closeMultitrack(confirm: false) }
        let urls = try tracks("one", pitch: .random(in: 500...700), in: box)
        let original = try await open(urls, in: app, box)
        _ = try editAndBackground(original)
        let reviewURL = try #require(original.reviewLogURL)
        let log = try ReviewLog.read(reviewURL)
        try #require(!log.records.isEmpty)
        app.workspace.closeMultitrack(confirm: false)

        let cached = Transcript(engine: "test", locale: "en-US", tracks: [[], []])
        let cacheURL = MultitrackEditorModel.transcriptURL(for: log.sources)
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        MultitrackEditorModel.saveTranscript(cached, for: log.sources)
        try #require(MultitrackEditorModel.savedTranscript(for: log.sources) == cached)
        let expected = matches ? reviewURL.lastPathComponent : "review-other.json"
        SessionRestore.saveMultitrack(expected, defaults: box.defaults)
        let reopened = launch(box)
        defer { reopened.workspace.closeMultitrack(confirm: false) }
        try #require(box.recorded == expected && reopened.workspace.restoreGate.loading == .edit)
        reopened.workspace.transcribesInBackground = true
        reopened.workspace.openHostTracks(urls, restore: true, reopening: expected)
        let model = try quiet(reopened)
        try #require(model.isBusy && model.transcript == nil && model.savesReviews == false)
        #expect(reopened.workspace.restoreGate.loading == .edit)
        try await wait { matches ? box.recorded == expected : model.isClosed }
        try #require(model.reviewLogURL == reviewURL)
        #expect(reopened.workspace.restoreGate.loading == nil)
        #expect(model.transcript == (matches ? cached : nil))
        if matches {
            #expect(reopened.workspace.multitrack === model)
        } else {
            #expect(reopened.workspace.multitrack == nil && box.recorded == nil)
        }
    }

    @Test(.timeLimit(.minutes(1))) func anEditWithNothingSavedOpensTheStartScreen() async throws {
        let box = try sandbox()
        defer { box.remove() }
        let ended = try sandbox()
        defer { ended.remove() }
        let first = launch(box)
        defer { first.workspace.closeMultitrack(confirm: false) }
        let model = try await open(tracks("one", in: box), in: first, box)
        let name = try #require(box.recorded)
        try #require(model.reviewLogURL == nil)
        end(first, defaults: ended.defaults)
        try #require(box.recorded == name)
        try #require(!FileManager.default.fileExists(atPath: box.reviews.appendingPathComponent(name).path))
        let app = launch(box)
        defer { app.workspace.closeMultitrack(confirm: false) }

        app.restoreAfterLaunch()

        #expect(app.workspace.multitrack == nil)
        #expect(box.recorded == nil)
    }

    @Test(.timeLimit(.minutes(1))) func anUnfinishedReopenIsNotRetriedUntilTheEditIsOpenedByHand() async throws {
        let box = try sandbox()
        defer { box.remove() }
        let ended = try sandbox()
        defer { ended.remove() }
        let saved = try await leaveAnEditOpen(box, ended: ended)
        let second = launch(box)
        defer { second.workspace.closeMultitrack(confirm: false) }

        second.restoreAfterLaunch()
        let pending = try #require(second.workspace.trackReopenTask)
        try #require(second.workspace.multitrack == nil)
        #expect(box.recorded == nil)
        end(second, defaults: ended.defaults)
        await pending.value
        #expect(pending.isCancelled)
        #expect(second.workspace.multitrack == nil)

        let third = launch(box)
        defer { third.workspace.closeMultitrack(confirm: false) }
        third.restoreAfterLaunch()
        try #require(third.workspace.multitrack == nil)
        #expect(!episodeWasRequested(third, saved.episode))

        third.workspace.continueEdit(.init(url: saved.log, log: try ReviewLog.read(saved.log)))
        let manual = try await reopenedModel(third)
        try await waitRecorded(manual, box)
        end(third, defaults: ended.defaults)
        try #require(box.recorded == saved.name)

        let fourth = launch(box)
        defer { fourth.workspace.closeMultitrack(confirm: false) }
        fourth.restoreAfterLaunch()
        let restored = try await reopenedModel(fourth)
        try await waitRecorded(restored, box)
        #expect(restored.reviewLogURL?.lastPathComponent == saved.name)
    }

    @Test(.timeLimit(.minutes(1))) func goingToTheBackgroundSavesAPendingChangeAndThePlayhead() async throws {
        let box = try sandbox()
        defer { box.remove() }
        let app = launch(box)
        defer { app.workspace.closeMultitrack(confirm: false) }
        app.workspace.openHostTracks(try tracks("one", in: box), restore: false)
        let model = try quiet(app)
        try await wait { model.status == .ready }
        let name = try #require(model.reviewFileName)
        let log = box.reviews.appendingPathComponent(name)

        let cut = try editAndBackground(model)
        let saved = try ReviewLog.read(log)
        let record = try #require(saved.records.first { $0.id == cut.id })
        #expect(record.finalStartFrame == cut.startFrame)
        #expect(record.finalEndFrame == cut.endFrame)
        #expect(record.finalEnabled)
        #expect(record.decision == ReviewEdit.Decision.accepted.rawValue)
        #expect(saved.view?.start == 1)
        #expect(saved.view?.duration == 4)
        #expect(saved.view?.playhead == 3)
    }
}
#endif
