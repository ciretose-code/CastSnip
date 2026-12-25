//
//  MultitrackNotesTests.swift
//  CastSnipTests
//
//  Episode notes in the multitrack editor: attaching (never changing the file), matching
//  topics to chapters, the topic popup, links, title options and their labels, fallback
//  titles on export, and chapter links reaching the main editor through the mix's
//  sidecar. Synthetic notes and transcripts only; no network (the title fetcher is a
//  stub); nothing is saved to the review folder and no audio plays.
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Foundation
import Testing
import AutoEditKit
import AutoEditTitles
import AutoEditChapters
@testable import CastSnip

@MainActor
struct MultitrackNotesTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-notes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated static let notesText = """
        # Show notes

        ## Lighthouse keepers adopt solar lamps
        Coastal lamps switch to panels.
        - Chapter link: https://news.example.org/lamps
        - Also: https://example.com/lamps/more

        ## Bakery ovens reach the cloud
        Ovens get accounts. [Oven story](https://ovens.example.net/a)
        """

    /// Two 20 s tone tracks; a transcript that talks about lamps for 10 s, then ovens.
    /// With `undo`, every change must be wrapped in `step` (the undo manager doesn't group by event).
    private func loadedModel(_ dir: URL, undo useUndo: Bool = false) async throws -> (MultitrackEditorModel, UndoManager) {
        let rate = 8000.0
        let tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        let model = MultitrackEditorModel()
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        model.fetchesArticleTitlesOnAttach = false
        model.matchesTopicsAutomatically = false
        model.articleTitleFetcher = { url in
            url.host == "news.example.org" ? ArticlePage(title: "Solar Lamps Light the Coast", description: "Keepers fit panels.") : nil
        }
        model.articleTitleShortener = { title, _ in ArticleTitleShortener.shortenByRules(title) }   // no model in tests
        let undo = UndoManager()
        undo.groupsByEvent = false
        if useUndo { model.undoManager = undo }
        model.importTracks([a, b], restore: false)
        for _ in 0..<200 where model.status != .ready {
            if case .failed(let m) = model.status { Issue.record("import failed: \(m)"); break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
        func words(_ text: String, from start: Double) -> [TranscriptWord] {
            text.split(separator: " ").enumerated().map { i, w in
                TranscriptWord(text: " " + w, start: start + Double(i) * 0.3, end: start + Double(i) * 0.3 + 0.25)
            }
        }
        let lamps = "the lighthouse keepers put solar panels on the coastal lamps solar lamps lighthouse coast panels"
        let ovens = "now the bakery ovens have cloud accounts ovens bakery cloud accounts ovens online bakery"
        model.useTranscriptForTesting(Transcript(engine: "test", locale: "en-US",
                                                 tracks: [words(lamps, from: 1.5) + words(ovens, from: 11), []]))
        return (model, undo)
    }

    private func step(_ undo: UndoManager, _ action: () -> Void) {
        undo.beginUndoGrouping(); action(); undo.endUndoGrouping()
    }

    private func writeNotes(_ dir: URL, _ text: String = notesText, name: String = "notes.md") throws -> URL {
        let url = dir.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func suggestion(_ model: MultitrackEditorModel, at seconds: Double) -> ChapterMark {
        var m = model.plan!.placing(ChapterMark(anchorFrame: 0, keywords: "Word, Word", status: .pending, score: 0.8, modelID: "test"),
                                    atOutput: model.frame(seconds))
        m.markProposed()
        return m
    }

    @Test(.timeLimit(.minutes(1))) func notesCantBeAttachedOrRemovedWhileAPassRuns() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        let url = try writeNotes(dir)
        model.addChapterSuggestions([suggestion(model, at: 1)])
        model.status = .busy("Removing silence…")
        #expect(!model.attachNotes(from: url))
        #expect(model.notes == nil)
        model.status = .ready
        #expect(model.attachNotes(from: url))
        model.matchTopicsNow()
        let chapters = model.chapters
        model.status = .busy("Removing silence…")
        model.removeNotes()
        #expect(model.notes != nil, "Notes stay attached while a pass runs")
        #expect(model.chapters == chapters)
        model.status = .ready
        model.removeNotes()
        #expect(model.notes == nil)
    }

    @Test(.timeLimit(.minutes(1))) func topicMatchingWaitsForThePassResult() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        let url = try writeNotes(dir)
        try #require(model.attachNotes(from: url))
        model.matchesTopicsAutomatically = true
        model.addChapterSuggestions([suggestion(model, at: 1), suggestion(model, at: 10.5)])
        let chapters = model.chapters
        try #require(chapters.allSatisfy { $0.url == nil })

        model.run("Finding repeats…", actionName: "Find Repeats") { _, plan in plan }
        try #require(model.isBusy)
        model.matchTopicsNow()
        #expect(model.chapters == chapters)

        for _ in 0..<100 where model.chapters.first?.url == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(model.status == .ready)
        #expect(model.chapters.first?.topicID == model.notes?.topics.first?.id)
        #expect(model.chapters.first?.url == "https://news.example.org/lamps")
        #expect(model.chapters.last?.url == "https://ovens.example.net/a")
    }

    @Test(.timeLimit(.minutes(1))) func attachParsesWithoutChangingTheFile() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        let url = try writeNotes(dir)
        let before = try Data(contentsOf: url)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(model.attachNotes(from: url))
        let notes = try #require(model.notes)
        #expect(notes.fileName == "notes.md")
        #expect(notes.sha256 == EpisodeNotes.sha256(before))
        #expect(notes.topics.map(\.heading) == ["Lighthouse keepers adopt solar lamps", "Bakery ovens reach the cloud"])
        #expect(notes.topics[0].links.first?.url == "https://news.example.org/lamps")
        #expect(try Data(contentsOf: url) == before)
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date == attrs[.modificationDate] as? Date)
        #expect(model.showsNotesPanel)

        // an unreadable file is reported, the attached notes stay
        let bad = dir.appendingPathComponent("notes.pdf")
        try Data("x".utf8).write(to: bad)
        #expect(!model.attachNotes(from: bad))
        #expect(model.notesError != nil)
        #expect(model.notes?.sha256 == notes.sha256)
        #expect(MultitrackEditorModel.isNotesFile(url) && !MultitrackEditorModel.isNotesFile(bad))
    }

    @Test(.timeLimit(.minutes(1))) func topicsMatchChaptersAndTheUserCanReassign() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, undo) = try await loadedModel(dir, undo: true)
        step(undo) { model.addChapterSuggestions([suggestion(model, at: 1), suggestion(model, at: 10.5)]) }
        model.attachNotes(from: try writeNotes(dir))
        model.matchTopicsNow()
        let notes = try #require(model.notes)
        let (first, second) = (model.chapters[0], model.chapters[1])
        #expect(first.topicID == notes.topics[0].id && first.topicSource == "match")
        #expect(second.topicID == notes.topics[1].id)
        #expect((first.matchConfidence ?? 0) > 0.3)
        #expect(first.url == "https://news.example.org/lamps")
        #expect(second.url == "https://ovens.example.net/a")

        // the popup: the user's topic stays through a re-match; the link follows it; undoable
        step(undo) { model.setTopic(first.id, to: notes.topics[1].id) }
        model.matchTopicsNow(force: true)
        var m = try #require(model.chapters.first)
        #expect(m.topicID == notes.topics[1].id && m.topicSource == "user")
        #expect(m.matchedTopicID == notes.topics[0].id, "the matcher's pick is kept beside the choice")
        #expect(m.url == "https://ovens.example.net/a")
        undo.undo()
        #expect(model.chapters.first?.topicID == notes.topics[0].id)

        // a typed link is kept when the topic changes; "use the topic's link" goes back
        step(undo) { model.setChapterURL(first.id, to: "www.example.com/mine") }
        step(undo) { model.setTopic(first.id, to: nil) }
        m = try #require(model.chapters.first)
        #expect(m.url == "https://www.example.com/mine" && m.urlEdited == true && m.topicID == nil && m.topicSource == "user")
        step(undo) { model.setTopic(first.id, to: notes.topics[0].id) }
        step(undo) { model.useTopicLink(first.id) }
        #expect(model.chapters.first?.url == "https://news.example.org/lamps")
        #expect(model.chapters.first?.urlEdited == false)

        // a rejected chapter takes no topic; its range joins the chapter before
        step(undo) { model.rejectChapter(second.id) }
        model.matchTopicsNow(force: true)
        #expect(model.chapters.last?.status == .rejected)
    }

    @Test(.timeLimit(.minutes(1))) func aTopicsLinkGoesToItsBestMatchOnly() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, undo) = try await loadedModel(dir, undo: true)
        func words(_ text: String, from start: Double) -> [TranscriptWord] {
            text.split(separator: " ").enumerated().map { i, w in
                TranscriptWord(text: " " + w, start: start + Double(i) * 0.3, end: start + Double(i) * 0.3 + 0.25)
            }
        }
        model.useTranscriptForTesting(Transcript(engine: "test", locale: "en-US", tracks: [
            words("the lighthouse keepers put solar panels on the lamps", from: 1.5)
                + words("the lighthouse keepers put solar panels on the coastal lamps", from: 6.5)
                + words("now the bakery ovens have cloud accounts ovens bakery cloud accounts ovens online bakery", from: 11), []]))
        step(undo) { model.addChapterSuggestions([suggestion(model, at: 1), suggestion(model, at: 6), suggestion(model, at: 10.5)]) }
        try #require(model.attachNotes(from: try writeNotes(dir)))
        model.matchTopicsNow()
        let topics = try #require(model.notes?.topics)
        try #require(topics.count == 2)
        try #require(model.chapters.map { $0.topicID } == [topics[0].id, topics[0].id, topics[1].id], "two chapters match one topic")
        try #require(model.chapters.map { $0.url } == [nil, "https://news.example.org/lamps", "https://ovens.example.net/a"])

        let winner = model.chapters[1].id
        step(undo) { model.setTopic(winner, to: nil) }
        try #require(model.chapters[1].topicSource == "user" && model.chapters[1].topicID == nil)
        model.matchTopicsNow()
        #expect(model.chapters.map { $0.url } == ["https://news.example.org/lamps", nil, "https://ovens.example.net/a"])

        undo.undo()
        model.matchTopicsNow()
        #expect(model.chapters.map { $0.url } == [nil, "https://news.example.org/lamps", "https://ovens.example.net/a"])
        undo.redo()
        model.matchTopicsNow()
        #expect(model.chapters.map { $0.url } == ["https://news.example.org/lamps", nil, "https://ovens.example.net/a"])
        undo.undo()
        model.matchTopicsNow()

        // a topic the user chose keeps its link beside the best match
        step(undo) { model.setTopic(model.chapters[0].id, to: topics[0].id) }
        model.matchTopicsNow()
        #expect(model.chapters.map { $0.url } == ["https://news.example.org/lamps", "https://news.example.org/lamps", "https://ovens.example.net/a"])
    }

    @Test(.timeLimit(.minutes(1))) func titleOptionsApplyInOneClickAndAreLabels() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        model.addChapterSuggestions([suggestion(model, at: 1), suggestion(model, at: 10.5)])
        model.attachNotes(from: try writeNotes(dir))
        model.matchTopicsNow()
        let id = model.chapters[0].id
        // the topic heading shortened (no dates; full heading in its tooltip), then the full heading
        let heading = "Lighthouse keepers adopt solar lamps"
        let headingShort = TitleCase.apply(ArticleTitleShortener.shortenByRules(heading))
        let topicOptions = model.titleOptions(for: model.chapters[0])
        #expect(topicOptions.map(\.source) == [.topic, .topic])
        #expect(topicOptions.map(\.text) == [headingShort, "Lighthouse Keepers Adopt Solar Lamps"], "in title case")
        model.fetchArticleTitles()
        for _ in 0..<100 where model.fetchingArticleTitles { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(model.notes?.articleTitles?["https://news.example.org/lamps"] == "Solar Lamps Light the Coast")
        #expect(model.notes?.articleDescriptions?["https://news.example.org/lamps"] == "Keepers fit panels.")
        let saved = try #require(model.notes?.articleShortTitles?["https://news.example.org/lamps"])
        #expect(ArticleTitleShortener.wordCount(saved) == 3)
        let short = TitleCase.apply(saved)
        let options = model.titleOptions(for: model.chapters[0])
        // the short title first (the full one in its tooltip), then the full title, then the topic
        #expect(options.map(\.source) == [.article, .articleFull, .topic, .topic])
        #expect(options[0].text == short && options[0].full == "Solar Lamps Light the Coast")
        #expect(options[0].help.contains("Solar Lamps Light the Coast"))
        #expect(options[1].text == "Solar Lamps Light the Coast")

        model.applyTitleOption(id, options[0])
        var m = model.chapters[0]
        #expect(m.title == short && m.titleSource == "article" && m.titleOption == m.title)
        model.applyTitleOption(id, options[1])
        m = model.chapters[0]
        #expect(m.title == "Solar Lamps Light the Coast" && m.titleSource == "article-full" && m.titleOption == m.title)
        model.renameChapter(id, to: "Solar Lamps")
        m = model.chapters[0]
        #expect(m.titleSource == "typed" && m.titleOption == "Solar Lamps Light the Coast")
        model.applyTitleOption(id, options[2])
        #expect(model.chapters[0].titleSource == "topic")

        // the labels land in the review records with the topic's heading and the notes
        var log = ReviewLog(plan: model.plan!, app: "test", exported: false)
        log.attach(model.notes)
        let r = try #require(log.chapters?.first)
        #expect(r.titleSource == "topic" && r.topicHeading == "Lighthouse keepers adopt solar lamps" && r.topicSource == "match")
        #expect(r.url == "https://news.example.org/lamps")
        #expect(log.notes?.fileName == "notes.md")
    }

    @Test(.timeLimit(.minutes(1))) func untitledAcceptedChaptersExportTheTopicHeadingAndLinksReachTheMix() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        model.addChapterSuggestions([suggestion(model, at: 1.2), suggestion(model, at: 10.5)])   // after 1 s: an Intro marker comes first
        // without notes: keywords, as before
        #expect(model.exportPlan(model.plan!).chapters.map(\.displayTitle) == ["Word, Word", "Word, Word"])
        model.attachNotes(from: try writeNotes(dir))
        model.matchTopicsNow()
        for c in model.chapters { model.acceptChapter(c.id) }
        model.renameChapter(model.chapters[1].id, to: "My Oven Title")
        let headingShort = TitleCase.apply(ArticleTitleShortener.shortenByRules("Lighthouse keepers adopt solar lamps"))
        #expect(model.fallbackTitle(for: model.chapters[0]) == headingShort)
        #expect(model.fallbackTitle(for: model.chapters[1]) == nil, "a real title wins")

        let mix = dir.appendingPathComponent("mix.wav")
        var done = false
        model.export(.mix(url: mix)) { _ in done = true }
        for _ in 0..<300 where !done {
            if case .failed(let m) = model.status { Issue.record("export failed: \(m)"); break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let cues = try WAVCueChunks.read(mix)
        #expect(cues.map(\.title) == ["Intro", headingShort, "My Oven Title"])
        #expect(model.chapters[0].title.isEmpty, "the fallback is used for the export only")
        let side = try ChapterSidecar.read(ChapterSidecar.url(forMix: mix))
        #expect(side.chapters.map(\.url) == [nil, "https://news.example.org/lamps", "https://ovens.example.net/a"])

        // the main editor fills the imported chapters' links by start time
        let chapters = try await AudioMarkerImporter.chapters(from: mix, durationMillis: 20_000)
        #expect(chapters.count == 3)
        AudioFile.applyChapterLinks(to: chapters, mix: mix)
        #expect(chapters.map(\.url) == ["", "https://news.example.org/lamps", "https://ovens.example.net/a"])
    }

    @Test(.timeLimit(.minutes(1))) func replaceDropsStaleTopicsAndRemoveClearsThem() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        model.addChapterSuggestions([suggestion(model, at: 1)])
        model.attachNotes(from: try writeNotes(dir))
        model.matchTopicsNow()
        let id = model.chapters[0].id
        model.setTopic(id, to: model.notes!.topics[1].id)
        model.renameChapter(id, to: "Kept Title")
        let other = """
            ## Penguins learn to type
            https://penguins.example/post

            ## Lighthouse keepers adopt solar lamps
            https://news.example.org/lamps
            """
        model.attachNotes(from: try writeNotes(dir, other, name: "notes2.md"))
        #expect(model.notes?.fileName == "notes2.md")
        #expect(model.chapters[0].topicSource != "user", "a choice for a topic of the old notes is dropped")
        model.matchTopicsNow()
        #expect(model.topic(for: model.chapters[0])?.heading == "Lighthouse keepers adopt solar lamps")
        model.removeNotes()
        let m = model.chapters[0]
        #expect(model.notes == nil && m.topicID == nil && m.matchedTopicID == nil && m.url == nil)
        #expect(m.title == "Kept Title")
    }

    @Test func articleTitleParsing() {
        #expect(ArticleTitles.title(fromHTML: #"<html><head><title>Lamps Go Solar Along the Coast | Example News</title><meta property="og:title" content="Lamps go solar &amp; bright"></head>"#)
                == "Lamps go solar & bright")
        #expect(ArticleTitles.title(fromHTML: "<title>\n  Ovens Reach   the Cloud - Example\n</title>") == "Ovens Reach the Cloud")
        #expect(ArticleTitles.title(fromHTML: #"<meta content='x' ><meta name="twitter:title" content="Penguins &#8217;type&#x2019;">"#) == "Penguins \u{2019}type\u{2019}")
        #expect(ArticleTitles.title(fromHTML: "<p>no title</p>") == nil)
        #expect(ArticleTitles.clean("A - B") == "A - B", "too short to drop a site name")
        let page = ArticleTitles.page(fromHTML: #"<title>1Password Backend Security Incident (Nov 25, 2026) | 1Password</title><meta property="og:description" content="What happened.">"#,
                                      host: "1password.com")
        #expect(page?.title == "1Password Backend Security Incident" && page?.description == "What happened.")
        #expect(ArticleTitleShortener.shortenByRules(page?.title ?? "") == "1Password Security Incident")
    }
}
