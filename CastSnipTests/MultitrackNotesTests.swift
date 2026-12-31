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
import UniformTypeIdentifiers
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
    private func loadedModel(_ dir: URL, undo useUndo: Bool = false, withTranscript: Bool = true) async throws -> (MultitrackEditorModel, UndoManager) {
        let rate = 8000.0
        var tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        if !withTranscript {
            // Give the saved-transcript fixture its own cache key.
            let prefix = withUnsafeBytes(of: UUID().uuid) { $0.map { Float($0) / 512 } }
            tone.replaceSubrange(0..<prefix.count, with: prefix)
        }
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
        model.chapterTitleGenerator = { _ in throw TestModelUnavailable.unavailable }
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
        if withTranscript {
            model.useTranscriptForTesting(Transcript(engine: "test", locale: "en-US",
                                                     tracks: [words(lamps, from: 1.5) + words(ovens, from: 11), []]))
        }
        return (model, undo)
    }

    private enum TestModelUnavailable: Error { case unavailable }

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

    @Test func localNotesAreNewestFirstAcrossBothFoldersAndLimitedToFive() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let imported = dir.appendingPathComponent("Imported", isDirectory: true)
        try FileManager.default.createDirectory(at: imported, withIntermediateDirectories: true)
        let nested = dir.appendingPathComponent("folder.md", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)

        let start = Date(timeIntervalSince1970: 1_000_000)
        for (folder, name) in [(dir, "audio.mp3"), (imported, "audio.wav"), (nested, "nested.md")] {
            let url = try writeNotes(folder, name: name)
            let date = start.addingTimeInterval(600)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            try #require(FileManager.default.fileExists(atPath: url.path))
            try #require(try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == date)
        }
        #expect(LocalNotesFiles.recent(in: dir).isEmpty)

        let names = ["old.md", "older.txt", "notes.docx", "notes.pdf", "notes.gdoc", "notes.RTF", "latest.html"]
        for (index, name) in names.enumerated() {
            let folder = index.isMultiple(of: 2) ? dir : imported
            let url = try writeNotes(folder, name: name)
            let date = start.addingTimeInterval(Double(index) * 60)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            try #require(try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == date)
        }
        let recent = LocalNotesFiles.recent(in: dir)
        #expect(recent.map { $0.lastPathComponent } == Array(names.reversed().prefix(5)))
        #expect(recent.contains { $0.deletingLastPathComponent().lastPathComponent == "Imported" })
    }

    @Test(.timeLimit(.minutes(1))) func googleDocExportUsesTheSameTopicsAsMarkdown() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        let markdown = try writeNotes(dir)
        try #require(model.attachNotes(from: markdown))
        let original = try #require(model.notes)
        let link = try GoogleDocNotesFixture.writeLink(in: dir)
        let linkType = try #require(UTType(filenameExtension: "gdoc", conformingTo: .data))
        #expect(MultitrackEditorModel.isNotesFile(link))
        #expect(MultitrackEditorModel.notesContentTypes.contains(linkType))
        model.googleDocTransport = { url in
            #expect(url.absoluteString == "https://docs.google.com/document/d/Notes_01/export?format=md&resourcekey=key-01")
            return try GoogleDocNotesFixture.reply(to: url, body: Data(Self.notesText.utf8))
        }
        #expect(!model.attachNotes(from: link))
        let task = try #require(model.notesAttachmentTask)
        #expect(model.notesProgress == "Fetching Google Doc…")
        await task.value
        let fetched = try #require(model.notes)
        #expect(fetched.fileName == link.lastPathComponent)
        #expect(fetched.sourceFormat == .markdown)
        #expect(fetched.sha256 == original.sha256)
        #expect(GoogleDocNotesFixture.topics(fetched) == GoogleDocNotesFixture.topics(original))
        #expect(model.notesError == nil && model.notesProgress == nil)
    }

    @Test(.timeLimit(.minutes(1))) func googleDocErrorsPreserveTheAttachedNotes() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        try #require(model.attachNotes(from: try writeNotes(dir)))
        let original = try #require(model.notes)
        let link = try GoogleDocNotesFixture.writeLink(in: dir)
        for failure in GoogleDocNotesFixture.Failure.allCases {
            model.googleDocTransport = { try failure.reply(to: $0) }
            #expect(!model.attachNotes(from: link))
            let task = try #require(model.notesAttachmentTask)
            await task.value
            #expect(model.notesError == failure.message, "\(failure)")
            #expect(model.notes == original)
            #expect(model.notesProgress == nil)
        }
    }

    @Test func offlineFileProviderReadUsesTheConnectionMessage() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try GoogleDocNotesFixture.writeLink(in: dir)
        let contents = try PickedEpisodeNotes.read(url)
        try #require(!contents.isEmpty)
        let offline = NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                              userInfo: [NSUnderlyingErrorKey: URLError(.notConnectedToInternet)])
        var attemptedRead = false
        do {
            _ = try PickedEpisodeNotes.read(url) { _, name in
                attemptedRead = true
                throw EpisodeNotes.LoadError.unreadable(.init(name: name), underlying: offline)
            }
            Issue.record("The file provider read should fail")
        } catch {
            #expect(error.localizedDescription == GoogleDocNotesFixture.Failure.offline.message)
        }
        #expect(attemptedRead)
    }

    @Test(.timeLimit(.minutes(2))) func exportIsBlockedUntilPickedNotesAreReadAndFetched() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        try #require(model.attachNotes(from: try writeNotes(dir)))
        let original = try #require(model.notes)
        let pending = GoogleDocNotesFixture.Pending()
        defer { Task { await pending.finish() } }
        model.googleDocTransport = { try await pending.reply(to: $0) }
        let link = try GoogleDocNotesFixture.writeLink(in: dir)
        let mix = dir.appendingPathComponent("mix.wav")

        func checkExportsAreBlocked() throws {
            try #require(model.status == .ready)
            try #require(model.notes == original)
            model.export(.mix(url: mix)) { _ in Issue.record("Mix started before notes were installed") }
            try #require(!model.isBusy)
            model.export(.twoTracks(directory: dir)) { _ in Issue.record("Export started before notes were installed") }
            try #require(!model.isBusy)
        }

        model.attachPickedNotes(from: link)
        let task = try #require(model.notesAttachmentTask)
        try #require(model.notesProgress == "Reading notes…")
        try checkExportsAreBlocked()
        let request = try await pending.waitForRequest()
        try #require(request.path == "/document/d/Notes_01/export")
        try #require(model.notesProgress == "Fetching Google Doc…")
        try checkExportsAreBlocked()

        await pending.finish()
        await task.value
        try #require(model.notesProgress == nil)
        try #require(model.notes?.topics.first?.heading == "Fetched notes")
        var done = false
        model.export(.mix(url: mix)) { _ in done = true }
        for _ in 0..<250 where !done {
            if case .failed = model.status { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(done)
        let sidecar = try ChapterSidecar.read(ChapterSidecar.url(forMix: mix))
        #expect(sidecar.notes == model.notes)
    }

    @Test(.timeLimit(.minutes(2)), arguments: ["close", "replace", "remove"])
    func lateGoogleDocReplyIsDiscarded(_ action: String) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        try #require(model.attachNotes(from: try writeNotes(dir)))
        let original = try #require(model.notes)
        let replacement = try writeNotes(dir, "## Replacement notes", name: "replacement.md")
        let pending = GoogleDocNotesFixture.Pending()
        defer { Task { await pending.finish() } }
        model.googleDocTransport = { try await pending.reply(to: $0) }
        #expect(!model.attachNotes(from: try GoogleDocNotesFixture.writeLink(in: dir)))
        let task = try #require(model.notesAttachmentTask)
        let request = try await pending.waitForRequest()
        try #require(request.path == "/document/d/Notes_01/export")
        try #require(model.notes == original)

        switch action {
        case "close": try #require(model.close())
        case "replace": try #require(model.attachNotes(from: replacement))
        default: model.removeNotes()
        }
        let expected = model.notes
        if action != "close" { try #require(expected != original) }
        await pending.finish()
        await task.value
        #expect(model.notes == expected)
        #expect(model.notesError == nil && model.notesProgress == nil)
    }

    @Test func googleDocRedirectsRequireHTTPSAndGoogleHosts() {
        for address in ["https://google.com/export", "https://docs.google.com/export", "https://doc-1.googleusercontent.com/export"] {
            #expect(GoogleDocNotes.allowsRedirect(to: URL(string: address)))
        }
        for address in ["http://docs.google.com/export", "https://docs.google.com.example.org/export",
                        "https://evilgoogleusercontent.com/export", "https://user@docs.google.com/export",
                        "https://accounts.google.com/ServiceLogin"] {
            #expect(!GoogleDocNotes.allowsRedirect(to: URL(string: address)))
        }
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
        // the topic heading shortened (full heading in its tooltip)
        let heading = "Lighthouse keepers adopt solar lamps"
        let headingShort = TitleCase.apply(ArticleTitleShortener.shortenByRules(heading))
        let topicOptions = model.titleOptions(for: model.chapters[0])
        #expect(topicOptions.map { $0.source } == [.topic])
        #expect(topicOptions.map { $0.text } == [headingShort])
        #expect(topicOptions.first?.full == "Lighthouse Keepers Adopt Solar Lamps")
        model.fetchArticleTitles()
        for _ in 0..<100 where model.fetchingArticleTitles { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(model.notes?.articleTitles?["https://news.example.org/lamps"] == "Solar Lamps Light the Coast")
        #expect(model.notes?.articleDescriptions?["https://news.example.org/lamps"] == "Keepers fit panels.")
        let saved = try #require(model.notes?.articleShortTitles?["https://news.example.org/lamps"])
        #expect(ArticleTitleShortener.wordCount(saved) == 3)
        let short = TitleCase.apply(saved)
        let options = model.titleOptions(for: model.chapters[0])
        // the short article and heading titles, with the full titles in their tooltips
        try #require(options.map { $0.source } == [.article, .topic])
        #expect(options[0].text == short && options[0].full == "Solar Lamps Light the Coast")
        #expect(options[0].help.contains("Solar Lamps Light the Coast"))
        #expect(options[1].full == "Lighthouse Keepers Adopt Solar Lamps")

        model.applyTitleOption(id, options[0])
        var m = model.chapters[0]
        #expect(m.title == short && m.titleSource == "article" && m.titleOption == m.title)
        model.renameChapter(id, to: "My Lamps")
        m = model.chapters[0]
        #expect(m.titleSource == "typed" && m.titleOption == short)
        model.applyTitleOption(id, options[1])
        #expect(model.chapters[0].titleSource == "topic")

        // the labels land in the review records with the topic's heading and the notes
        var log = ReviewLog(plan: model.plan!, app: "test", exported: false)
        log.attach(model.notes)
        let r = try #require(log.chapters?.first)
        #expect(r.titleSource == "topic" && r.topicHeading == "Lighthouse keepers adopt solar lamps" && r.topicSource == "match")
        #expect(r.url == "https://news.example.org/lamps")
        #expect(log.notes?.fileName == "notes.md")
    }

    @Test(.timeLimit(.minutes(1))) func movingNextChapterCancelsAnInFlightTitleRequest() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        model.addChapterSuggestions([suggestion(model, at: 1), suggestion(model, at: 10.5)])
        try #require(model.chapters.count == 2)
        let first = model.chapters[0].id, next = model.chapters[1].id
        let tracker = TitleRequestTracker()
        model.chapterTitleGenerator = { prompt in try await tracker.reply(prompt) }
        model.computeSpokenOptions(first)
        for _ in 0..<250 {
            if await tracker.started { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(await tracker.started)
        try #require(model.isGeneratingTitles(for: first))
        model.moveChapter(next, toOutput: model.frame(4), commit: true)
        try #require(model.liveChapterRanges.first?.end == 4)
        model.computeSpokenOptions(first)
        await model.spokenWork()
        #expect(await tracker.cancelled)
        #expect(model.titleOptions(for: model.chapters[0]).contains { $0.source == .generated && $0.text == "Solar Panels" })
        #expect(!model.isGeneratingTitles(for: first))
    }

    @Test(.timeLimit(.minutes(1))) func releasingChapterDragKeepsTitlesForCommittedRange() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, undo) = try await loadedModel(dir, undo: true)
        step(undo) { model.addChapterSuggestions([suggestion(model, at: 1), suggestion(model, at: 10.5)]) }
        try #require(model.chapters.count == 2 && model.notes == nil)
        let id = model.chapters[0].id
        let originalKey = try #require(model.titleRequestKey(for: id))
        let originalStart = model.liveChapterRanges[0].start
        model.chapterTitleGenerator = { _ in "Solar Panels\nCoastal Lamps\nSolar Lamps" }
        try #require(model.beginDrag())
        model.moveChapter(id, toOutput: model.frame(2.5), commit: false)
        let draggedKey = try #require(model.titleRequestKey(for: id))
        try #require(draggedKey != originalKey && model.liveChapterRanges[0].start == 2.5)
        model.computeSpokenOptions(id)
        await model.spokenWork()
        let options = model.titleOptions(for: model.chapters[0])
        try #require(options.contains { $0.text == "Solar Panels" && $0.source == .generated })
        step(undo) { model.endChapterDrag(id) }
        #expect(!model.isDragInProgress)
        #expect(model.titleRequestKey(for: id) == draggedKey)
        #expect(model.titleOptions(for: model.chapters[0]) == options)
        undo.undo()
        #expect(model.liveChapterRanges[0].start == originalStart)
        undo.redo()
        #expect(model.liveChapterRanges[0].start == 2.5)
    }

    @Test(.timeLimit(.minutes(1))) func cachedTitlesSurviveUnrelatedMutesAndRefreshChangedRanges() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        model.addChapterSuggestions([suggestion(model, at: 1), suggestion(model, at: 10.5)])
        try #require(model.chapters.count == 2)
        let first = model.chapters[0].id, second = model.chapters[1].id
        let calls = TitlePromptTracker()
        model.chapterTitleGenerator = { await calls.reply($0) }
        model.computeSpokenOptions(first)
        model.computeSpokenOptions(second)
        await model.spokenWork()
        let firstOptions = model.titleOptions(for: model.chapters[0])
        let before = await calls.prompts
        try #require(firstOptions.contains { $0.text == "Solar Panels" && $0.source == .generated })
        try #require(before.count == 2 && before.contains { $0.contains("now the bakery ovens") })
        let ranges = model.liveChapterRanges.map { [$0.start, $0.end] }
        model.rangeSelection = .init(track: 0, start: 11, end: 11.28)
        model.addManual(cut: false)
        try #require(model.plan?.mutes.contains { $0.track == 0 && $0.startFrame == model.frame(11) } == true)
        try #require(model.liveChapterRanges.map { [$0.start, $0.end] } == ranges)
        model.computeSpokenOptions(first)
        model.computeSpokenOptions(second)
        await model.spokenWork()
        let after = await calls.prompts
        #expect(model.titleOptions(for: model.chapters[0]) == firstOptions)
        #expect(after.count == 3)
        #expect(after.last?.contains("the bakery ovens") == true)
        #expect(after.last?.contains("now the bakery ovens") == false)
    }

    @Test(.timeLimit(.minutes(1))) func unrelatedMuteKeepsAnInFlightTitleRequest() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        model.addChapterSuggestions([suggestion(model, at: 1), suggestion(model, at: 10.5)])
        try #require(model.chapters.count == 2)
        let first = model.chapters[0].id
        let tracker = PausedTitleModel()
        defer { Task { await tracker.release() } }
        model.chapterTitleGenerator = { await tracker.reply($0) }
        model.computeSpokenOptions(first)
        for _ in 0..<250 {
            if await tracker.calls == 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(await tracker.calls == 1)
        try #require(model.isGeneratingTitles(for: first))
        let end = model.liveChapterRanges[0].end
        model.rangeSelection = .init(track: 0, start: 11, end: 11.28)
        model.addManual(cut: false)
        try #require(model.liveChapterRanges[0].end == end && model.plan?.mutes.contains { $0.startFrame == model.frame(11) } == true)
        model.computeSpokenOptions(first)
        await tracker.release()
        await model.spokenWork()
        #expect(await tracker.calls == 1)
        #expect(model.titleOptions(for: model.chapters[0]).contains { $0.text == "Solar Panels" && $0.source == .generated })
    }

    private actor PausedTitleModel {
        var calls = 0
        private var paused: CheckedContinuation<Void, Never>?
        private var released = false
        func reply(_ prompt: String) async -> String {
            calls += 1
            if calls == 1, !released { await withCheckedContinuation { paused = $0 } }
            return "Solar Panels\nLighthouse Keepers\nCoastal Lamps"
        }
        func release() {
            released = true
            paused?.resume()
            paused = nil
        }
    }

    @Test(.timeLimit(.minutes(1))) func cachedTitlesRestoreOptionsAfterOtherChapterIsRenamed() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        model.addChapterSuggestions([suggestion(model, at: 1), suggestion(model, at: 10.5)])
        try #require(model.chapters.count == 2)
        let first = model.chapters[0].id, second = model.chapters[1].id
        model.renameChapter(second, to: "Solar Panels")
        try #require(model.chapters[1].title == "Solar Panels")
        let calls = TitlePromptTracker()
        model.chapterTitleGenerator = { await calls.reply($0) }
        model.computeSpokenOptions(first)
        await model.spokenWork()
        let before = await calls.prompts.count
        try #require(before > 0 && model.titleOptions(for: model.chapters[0]).contains { $0.text == "Coastal Lamps" })
        #expect(!model.titleOptions(for: model.chapters[0]).contains { $0.text == "Solar Panels" })
        model.renameChapter(second, to: "Paper Lanterns")
        model.computeSpokenOptions(first)
        await model.spokenWork()
        #expect(model.titleOptions(for: model.chapters[0]).contains { $0.text == "Solar Panels" && $0.source == .generated })
        #expect(await calls.prompts.count == before)
    }

    @Test(.timeLimit(.minutes(1))) func currentTitleIsExcludedUntilChapterIsRenamed() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        model.addChapterSuggestions([suggestion(model, at: 1), suggestion(model, at: 10.5)])
        try #require(model.chapters.count == 2)
        let id = model.chapters[0].id
        model.renameChapter(id, to: "Solar Panels")
        try #require(model.chapters[0].title == "Solar Panels")
        let calls = TitlePromptTracker()
        model.chapterTitleGenerator = { await calls.reply($0) }
        model.computeSpokenOptions(id)
        await model.spokenWork()
        let before = await calls.prompts.count
        try #require(before > 0 && model.titleOptions(for: model.chapters[0]).contains { $0.text == "Coastal Lamps" && $0.source == .generated })
        #expect(!model.titleOptions(for: model.chapters[0]).contains { $0.text == "Solar Panels" })
        model.renameChapter(id, to: "Paper Lanterns")
        model.computeSpokenOptions(id)
        await model.spokenWork()
        #expect(model.titleOptions(for: model.chapters[0]).contains { $0.text == "Solar Panels" && $0.source == .generated })
        #expect(await calls.prompts.count == before)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func refreshingArticleContextInvalidatesCachedTitles(removesDescription: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir)
        model.addChapterSuggestions([suggestion(model, at: 1), suggestion(model, at: 10.5)])
        try #require(model.chapters.count == 2)
        model.attachNotes(from: try writeNotes(dir))
        let topic = try #require(model.notes?.topics.first)
        let link = try #require(topic.links.first?.url)
        let otherLink = try #require(model.notes?.topics.dropFirst().first?.links.first?.url)
        try #require(otherLink != link)
        let id = model.chapters[0].id
        model.setTopic(id, to: topic.id)
        model.chapterTitleGenerator = { _ in "Solar Telescope\nSolar Panels\nLighthouse Keepers\nCoastal Lamps" }
        model.computeSpokenOptions(id)
        await model.spokenWork()
        try #require(model.titleOptions(for: model.chapters[0]).contains { $0.text == "Solar Panels" && $0.source == .generated })
        try #require(!model.titleOptions(for: model.chapters[0]).contains { $0.text == "Solar Telescope" })
        let unfetchedKey = try #require(model.titleRequestKey(for: id))
        model.articleTitleFetcher = { _ in ArticlePage(title: "Space News", description: "Telescope research") }
        model.fetchArticleTitles()
        for _ in 0..<250 where model.fetchingArticleTitles { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!model.fetchingArticleTitles && model.notes?.articleDescriptions?[link] == "Telescope research")
        try #require(model.notes?.articleDescriptions?[otherLink] == "Telescope research")
        #expect(model.titleRequestKey(for: id) != unfetchedKey)
        model.computeSpokenOptions(id)
        await model.spokenWork()
        try #require(model.titleOptions(for: model.chapters[0]).contains { $0.text == "Solar Telescope" && $0.source == .generated && $0.detail == nil })
        let key = try #require(model.titleRequestKey(for: id))
        let description = removesDescription ? nil : "Orbital research"
        model.articleTitleFetcher = { url in
            url.absoluteString == link ? ArticlePage(title: "Space News", description: description) : nil
        }
        model.fetchArticleTitles(refetch: true)
        for _ in 0..<250 where model.fetchingArticleTitles { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!model.fetchingArticleTitles && model.chapters[0].topicID == topic.id)
        #expect(model.notes?.articleTitles?[link] == "Space News")
        #expect(model.notes?.articleDescriptions?[link] == description)
        #expect(model.notes?.articleTitles?[otherLink] == "Space News")
        #expect(model.notes?.articleDescriptions?[otherLink] == "Telescope research")
        #expect(model.titleRequestKey(for: id) != key)
        #expect(!model.titleOptions(for: model.chapters[0]).contains { $0.text == "Solar Telescope" })
        model.computeSpokenOptions(id)
        await model.spokenWork()
        #expect(!model.titleOptions(for: model.chapters[0]).contains { $0.text == "Solar Telescope" })
        #expect(model.titleOptions(for: model.chapters[0]).contains { $0.text == "Solar Panels" && $0.source == .generated })
    }

    @Test(.timeLimit(.minutes(1))) func titlePreparationDefersSavedTranscriptReadAndUsesLatestEdit() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir, withTranscript: false)
        let plan = try #require(model.plan)
        let cacheURL = MultitrackEditorModel.transcriptURL(for: plan.sources)
        try #require(model.transcript == nil && !FileManager.default.fileExists(atPath: cacheURL.path))
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let words = "solar panels lighthouse keepers coastal lamps".split(separator: " ").enumerated().map { i, word in
            TranscriptWord(text: " " + word, start: 2 + Double(i), end: 2.5 + Double(i))
        }
        let saved = Transcript(engine: "test", locale: "en-US", tracks: [words, []])
        MultitrackEditorModel.saveTranscript(saved, for: plan.sources)
        try #require(MultitrackEditorModel.savedTranscript(for: plan.sources) == saved)
        model.addChapterSuggestions([suggestion(model, at: 1), suggestion(model, at: 10.5)])
        let first = try #require(model.chapters.first?.id)
        let calls = TitlePromptTracker()
        model.chapterTitleGenerator = { await calls.reply($0) }
        model.computeSpokenOptions(first)
        #expect(model.transcript == nil, "the saved transcript must not be loaded synchronously")
        try #require(model.isGeneratingTitles(for: first))
        model.rangeSelection = .init(track: 0, start: 2, end: 2.6)
        model.addManual(cut: false)
        try #require(model.plan?.mutes.contains { $0.startFrame == model.frame(2) } == true)
        model.computeSpokenOptions(first)
        await model.spokenWork()
        let prompts = await calls.prompts
        #expect(!prompts.isEmpty && prompts.allSatisfy { !$0.contains("solar panels lighthouse") })
        #expect(!model.titleOptions(for: model.chapters[0]).contains { $0.text == "Solar Panels" })
        #expect(model.titleOptions(for: model.chapters[0]).contains { $0.text == "Lighthouse Keepers" })
    }

    private actor TitlePromptTracker {
        var prompts: [String] = []
        func reply(_ prompt: String) -> String {
            prompts.append(prompt)
            return prompt.contains("bakery ovens") ? "Cloud Ovens\nCloud Accounts\nOnline Bakery" : "Solar Panels\nLighthouse Keepers\nCoastal Lamps"
        }
    }

    private actor TitleRequestTracker {
        var started = false
        var cancelled = false
        func reply(_ prompt: String) async throws -> String {
            if !started {
                started = true
                do { try await Task.sleep(for: .seconds(20)) }
                catch { cancelled = true; throw error }
                return "Cloud Accounts"
            }
            return "Solar Panels\nLighthouse Keepers\nCoastal Lamps"
        }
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

enum GoogleDocNotesFixture {
    static func writeLink(in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent("linked-notes.gdoc")
        try Data(#"{"doc_id":"Notes_01","resource_key":"key-01"}"#.utf8).write(to: url)
        return url
    }

    static func reply(to url: URL, status: Int = 200, type: String = "text/markdown; charset=utf-8",
                      body: Data = Data(), extraHeaders: [String: String] = [:]) throws -> (Data, HTTPURLResponse) {
        var headers = extraHeaders
        headers["Content-Type"] = type
        let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers))
        return (body, response)
    }

    static func topics(_ notes: EpisodeNotes) -> [EpisodeNotes.Topic] {
        let id = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        return notes.topics.map { topic in
            var topic = topic
            topic.id = id
            return topic
        }
    }

    enum Failure: String, CaseIterable, Sendable {
        case unauthorized, privateDoc, missing, signInHTML, disguisedHTML, signInRedirect, signInHost
        case offline, oversized, advertisedOversize, wrongContentType, wrongStatus

        var message: String {
            switch self {
            case .unauthorized, .privateDoc, .missing, .signInHTML, .disguisedHTML, .signInRedirect, .signInHost:
                "This Google Doc is private or missing. Share it with anyone who has the link, or download a copy."
            case .offline: "Couldn't connect to Google Docs. Check your internet connection and try again."
            case .oversized, .advertisedOversize: "The Google Doc is larger than 10 MB."
            case .wrongContentType, .wrongStatus: "Google Docs didn't return a Markdown or plain-text document."
            }
        }

        func reply(to url: URL) throws -> (Data, HTTPURLResponse) {
            switch self {
            case .unauthorized: try GoogleDocNotesFixture.reply(to: url, status: 401)
            case .privateDoc: try GoogleDocNotesFixture.reply(to: url, status: 403)
            case .missing: try GoogleDocNotesFixture.reply(to: url, status: 404)
            case .signInHTML:
                try GoogleDocNotesFixture.reply(to: url, type: "text/html", body: Data("<html>Sign in</html>".utf8))
            case .disguisedHTML:
                try GoogleDocNotesFixture.reply(to: url, type: "text/plain", body: Data("\u{FEFF} <!doctype html><html>Sign in</html>".utf8))
            case .signInRedirect:
                try GoogleDocNotesFixture.reply(to: url, status: 302, extraHeaders: ["Location": "https://accounts.google.com/ServiceLogin"])
            case .signInHost:
                try GoogleDocNotesFixture.reply(to: URL(string: "https://accounts.google.com/ServiceLogin")!)
            case .offline:
                throw URLError(.notConnectedToInternet)
            case .oversized:
                try GoogleDocNotesFixture.reply(to: url, body: Data(repeating: 0x41, count: 10_000_001))
            case .advertisedOversize:
                try GoogleDocNotesFixture.reply(to: url, extraHeaders: ["Content-Length": "10000001"])
            case .wrongContentType:
                try GoogleDocNotesFixture.reply(to: url, type: "application/octet-stream", body: Data("## Notes".utf8))
            case .wrongStatus:
                try GoogleDocNotesFixture.reply(to: url, status: 206, body: Data("## Notes".utf8))
            }
        }
    }

    actor Pending {
        private var requested: URL?
        private var release: CheckedContinuation<Void, Never>?
        private var finished = false

        func reply(to url: URL) async throws -> (Data, HTTPURLResponse) {
            requested = url
            if !finished {
                await withCheckedContinuation { release = $0 }
            }
            return try GoogleDocNotesFixture.reply(to: url, body: Data("## Fetched notes".utf8))
        }

        func waitForRequest() async throws -> URL {
            // Main-actor work can queue for half a minute while the full suite runs.
            for _ in 0..<2_000 where requested == nil { try await Task.sleep(for: .milliseconds(20)) }
            return try #require(requested)
        }

        func finish() {
            finished = true
            release?.resume()
            release = nil
        }
    }
}
