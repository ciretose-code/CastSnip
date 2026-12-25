//
//  ChapterTitlesModelTests.swift
//  CastSnipTests
//
//  Chapter title options in the main window: the same options as the multitrack editor
//  for a mix from Mix & Finish (its notes, topics and transcript reused), and standalone
//  (transcribe on demand, notes per audio SHA-256, articles on request, one-click apply,
//  labels). Synthetic audio, notes and transcripts; no network, speech or language model
//  (all injected); everything is written to temporary folders.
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
struct ChapterTitlesModelTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ct-model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static let notesText = MultitrackNotesTestsText.notes
    static let lamps = "the lighthouse keepers put solar panels on the coastal lamps and the solar lamps light the coast while keepers watch panels glow every night along the rocky coast"
    static let ovens = "now the bakery ovens have cloud accounts and the ovens bake bread online while bakers log in to check the cloud ovens every morning before the shop opens"

    private static func fetcher() -> @Sendable (URL) async -> ArticlePage? {
        { url in url.host == "news.example.org" ? ArticlePage(title: "Solar lamps light the coast", description: "Keepers fit panels.") : nil }
    }

    private func model(_ dir: URL) -> ChapterTitlesModel {
        let m = ChapterTitlesModel(directory: dir.appendingPathComponent("AppSupport", isDirectory: true))
        m.fetchesArticleTitlesOnAttach = false
        m.articleTitleFetcher = Self.fetcher()
        m.articleTitleShortener = { title, _ in ArticleTitleShortener.shortenByRules(title) }   // no model in tests
        m.transcriber = { _, _ in throw CancellationError() }
        return m
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<250 where !condition() { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    private func writeNotes(_ dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("notes.md")
        try Self.notesText.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @Test(.timeLimit(.minutes(1))) func googleDocUsesMarkdownTopicsAndLeavesNotesInPlaceOnFailure() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = dir.appendingPathComponent("episode.wav")
        try Data("audio".utf8).write(to: audio)
        let titles = model(dir)
        titles.open(url: audio, duration: 20)
        try #require(await titles.attachNotes(from: try writeNotes(dir)))
        let original = try #require(titles.notes)
        let link = try GoogleDocNotesFixture.writeLink(in: dir)
        for failure in GoogleDocNotesFixture.Failure.allCases {
            titles.googleDocTransport = { try failure.reply(to: $0) }
            let attached = await titles.attachNotes(from: link)
            #expect(!attached)
            #expect(titles.notesError == failure.message, "\(failure)")
            #expect(titles.notes == original)
            #expect(titles.notesProgress == nil)
        }
        let markdown = Data(Self.notesText.utf8)
        titles.googleDocTransport = { url in
            #expect(url.absoluteString == "https://docs.google.com/document/d/Notes_01/export?format=md&resourcekey=key-01")
            return try GoogleDocNotesFixture.reply(to: url, type: "text/plain; charset=utf-8", body: markdown)
        }
        try #require(await titles.attachNotes(from: link))
        let fetched = try #require(titles.notes)
        #expect(fetched.fileName == link.lastPathComponent)
        #expect(fetched.sourceFormat == .markdown)
        #expect(fetched.sha256 == original.sha256)
        #expect(GoogleDocNotesFixture.topics(fetched) == GoogleDocNotesFixture.topics(original))
        #expect(titles.notesError == nil && titles.notesProgress == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["close", "replace", "remove"])
    func lateGoogleDocReplyIsDiscarded(_ action: String) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = dir.appendingPathComponent("episode.wav")
        try Data("audio".utf8).write(to: audio)
        let titles = model(dir)
        titles.open(url: audio, duration: 20)
        try #require(await titles.attachNotes(from: try writeNotes(dir)))
        let original = try #require(titles.notes)
        let replacement = dir.appendingPathComponent("replacement.md")
        try Data("## Replacement notes".utf8).write(to: replacement)
        let link = try GoogleDocNotesFixture.writeLink(in: dir)
        let pending = GoogleDocNotesFixture.Pending()
        defer { Task { await pending.finish() } }
        titles.googleDocTransport = { try await pending.reply(to: $0) }
        let task = Task { await titles.attachNotes(from: link) }
        let request = try await pending.waitForRequest()
        try #require(request.path == "/document/d/Notes_01/export")
        try #require(titles.notes == original)
        #expect(titles.notesProgress == "Fetching Google Doc…")

        switch action {
        case "close": titles.open(url: nil, duration: 0)
        case "replace": try #require(await titles.attachNotes(from: replacement))
        default: titles.removeNotes()
        }
        let expected = titles.notes
        try #require(expected != original)
        await pending.finish()
        #expect(await task.value == false)
        #expect(titles.notes == expected)
        #expect(titles.notesError == nil && titles.notesProgress == nil)
    }

    @Test(.timeLimit(.minutes(1)), .enabled(if: TestHost.hasLexicalTagger, "needs on-device linguistic assets (missing in the iPad simulator)")) func mixFromTheEditorShowsTheSameOptions() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // the multitrack editor: two tracks, a transcript, two accepted chapters on topics, article titles
        let rate = 8000.0
        let tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        let editor = MultitrackEditorModel()
        editor.savesReviews = false
        editor.transcribesInBackground = false
        editor.playsAudio = false
        editor.fetchesArticleTitlesOnAttach = false
        editor.matchesTopicsAutomatically = false
        editor.articleTitleFetcher = Self.fetcher()
        editor.articleTitleShortener = { title, _ in ArticleTitleShortener.shortenByRules(title) }
        editor.importTracks([a, b], restore: false)
        try await wait { editor.status == .ready }
        try #require(editor.status == .ready)
        func words(_ text: String, from start: Double) -> [TranscriptWord] {
            text.split(separator: " ").enumerated().map { i, w in
                TranscriptWord(text: " " + w, start: start + Double(i) * 0.28, end: start + Double(i) * 0.28 + 0.2)
            }
        }
        editor.useTranscriptForTesting(Transcript(engine: "test", locale: "en-US",
                                                  tracks: [words(Self.lamps, from: 1.1) + words(Self.ovens, from: 10.6), []]))
        let marks = [1.0, 10.5].map { s -> ChapterMark in
            var m = editor.plan!.placing(ChapterMark(anchorFrame: 0, keywords: "Word", status: .pending, score: 0.8, modelID: "test"),
                                         atOutput: editor.frame(s))
            m.markProposed()
            return m
        }
        editor.addChapterSuggestions(marks)
        editor.attachNotes(from: try writeNotes(dir))
        editor.matchTopicsNow()
        for c in editor.chapters { editor.acceptChapter(c.id) }
        editor.fetchArticleTitles()
        try await wait { !editor.fetchingArticleTitles }
        for c in editor.chapters { editor.computeSpokenOptions(c.id) }
        try await wait { editor.chapters.allSatisfy { editor.titleOptions(for: $0).contains { $0.source == .spoken } } }
        let editorOptions = editor.chapters.map { editor.titleOptions(for: $0) }
        #expect(editorOptions[0].map(\.source).prefix(4) == [.article, .articleFull, .topic, .topic])
        #expect(editorOptions.allSatisfy { $0.contains { $0.source == .spoken } })

        // Mix & Finish
        let mix = dir.appendingPathComponent("episode-mix.wav")
        var done = false
        editor.export(.mix(url: mix)) { _ in done = true }
        try await wait { done }
        #expect(FileManager.default.fileExists(atPath: ChapterSidecar.transcriptURL(forMix: mix).path))
        let chapters = try await AudioMarkerImporter.chapters(from: mix, durationMillis: 20_000)
        #expect(chapters.map(\.startTime) == [1_000, 10_500])
        AudioFile.applyChapterLinks(to: chapters, mix: mix)   // as on open: WAV markers carry no links

        // the main window: nothing attached, nothing transcribed, the same options
        let model = model(dir)
        model.open(url: mix, duration: 20)
        #expect(await model.ensurePrepared() != nil)
        #expect(model.notesFromEditor && model.notes?.fileName == "notes.md")
        #expect(model.transcriptSource == "editor")
        let ranges = ChapterTitlesModel.ranges(chapters, durationMillis: 20_000)
        model.matchTopics(ranges)
        for r in ranges { model.computeSpokenOptions(r) }
        await model.spokenWork()
        #expect(model.topic(for: ranges[0])?.source == "editor")
        #expect(model.topic(for: ranges[0])?.topic.heading == "Lighthouse keepers adopt solar lamps")
        for (r, expected) in zip(ranges, editorOptions) { #expect(model.options(for: r) == expected) }
    }

    @Test(arguments: [false, true])
    func emptyMixShowsAttachedOrReplacedNotes(hadSavedNotes: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let mix = dir.appendingPathComponent("episode-mix.wav")
        try Data("audio".utf8).write(to: mix)
        let savedNotes = hadSavedNotes ? EpisodeNotes.parse(markdown: "## Original topic\n\nOriginal details.") : nil
        let savedHeadings = savedNotes?.topics.map { $0.heading } ?? []
        try #require(savedHeadings == (hadSavedNotes ? ["Original topic"] : []))
        var sidecar = ChapterSidecar(cues: [], sampleRate: 8000)
        sidecar.notes = savedNotes
        try sidecar.write(to: ChapterSidecar.url(forMix: mix))
        try #require(sidecar.chapters.isEmpty)

        let titles = model(dir)
        titles.open(url: mix, duration: 20)
        titles.prepare()
        try #require(titles.phase == .hashing && titles.notes == nil)
        #expect(ChapterListView.emptyMixNotes(for: mix, titles: titles, savedNotes: savedNotes) == savedNotes)
        try #require(await titles.ensurePrepared() != nil)
        try #require((titles.notes?.topics.map { $0.heading } ?? []) == savedHeadings)

        try #require(await titles.attachNotes(from: try writeNotes(dir)))
        let attached = try #require(titles.notes)
        let headings = attached.topics.map { $0.heading }
        try #require(headings == ["Lighthouse keepers adopt solar lamps", "Bakery ovens reach the cloud"])
        try #require(headings != savedHeadings)
        #expect(ChapterListView.emptyMixNotes(for: mix, titles: titles, savedNotes: savedNotes) == attached)

        let reopened = model(dir)
        reopened.open(url: mix, duration: 20)
        try #require(await reopened.ensurePrepared() != nil)
        #expect(ChapterListView.emptyMixNotes(for: mix, titles: reopened, savedNotes: savedNotes)?.topics.map { $0.heading } == headings)
        let other = dir.appendingPathComponent("other.wav")
        #expect(ChapterListView.emptyMixNotes(for: other, titles: reopened, savedNotes: savedNotes) == savedNotes)

        reopened.removeNotes()
        try #require(reopened.notes == nil)
        #expect(ChapterListView.emptyMixNotes(for: mix, titles: reopened, savedNotes: savedNotes) == nil)
    }

    @Test func encodedNotesAndTranscriptOnlyFollowTheOutput() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.wav")
        let output = dir.appendingPathComponent("encoded.mp3")
        let other = dir.appendingPathComponent("other.mp3")
        for url in [source, output, other] {
            try Data(url.lastPathComponent.utf8).write(to: url)
        }
        let titles = model(dir)
        titles.open(url: source, duration: 20)
        let notes = try writeNotes(dir)
        try #require(await titles.attachNotes(from: notes))
        let sourceSHA = try #require(titles.audioSHA256)
        let transcript = TitleTranscript(engine: "test", duration: 20,
                                         words: [.init(text: "Hello", start: 1, end: 2, segment: 0)])
        titles.adopt(transcript, url: source, sha: sourceSHA)
        let adopted = try #require(titles.transcript)
        try await titles.carryOver(from: source, to: output)

        titles.open(url: output, duration: 20)
        titles.open(url: other, duration: 20)
        let otherSHA = try #require(await titles.ensurePrepared())
        #expect(titles.notes == nil && titles.transcript == nil)
        #expect(titles.loadState(otherSHA) == nil)

        titles.open(url: output, duration: 20)
        _ = try #require(await titles.ensurePrepared())
        #expect(titles.notes?.fileName == notes.lastPathComponent)
        #expect(titles.transcript == adopted)
    }

    @Test func encodedNotesAndTranscriptSurviveARelaunchAndARename() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.wav")
        let output = dir.appendingPathComponent("source.mp3")
        try Data("source audio".utf8).write(to: source)
        try Data("encoded mp3".utf8).write(to: output)
        let titles = model(dir)
        titles.open(url: source, duration: 20)
        let notes = try writeNotes(dir)
        try #require(await titles.attachNotes(from: notes))
        let sourceSHA = try #require(titles.audioSHA256)
        titles.adopt(TitleTranscript(engine: "test", duration: 20, words: [.init(text: "Hello", start: 1, end: 2, segment: 0)]),
                     url: source, sha: sourceSHA)
        let adopted = try #require(titles.transcript)
        try await titles.carryOver(from: source, to: output)

        // The output is renamed and opened in a fresh model after saving without opening it here.
        let renamed = dir.appendingPathComponent("renamed.mp3")
        try FileManager.default.moveItem(at: output, to: renamed)
        let relaunched = model(dir)
        relaunched.open(url: renamed, duration: 20.02)
        _ = try #require(await relaunched.ensurePrepared())
        #expect(relaunched.notes?.fileName == notes.lastPathComponent)
        #expect(relaunched.transcript == adopted)
    }

    @Test func reencodingSuppliesAMissingTranscriptAndPreservesSavedNotes() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.wav")
        let first = dir.appendingPathComponent("first.mp3")
        let second = dir.appendingPathComponent("second.mp3")
        try Data("source audio".utf8).write(to: source)
        for output in [first, second] { try Data("encoded audio".utf8).write(to: output) }

        let titles = model(dir)
        titles.open(url: source, duration: 20)
        let notes = try writeNotes(dir)
        try #require(await titles.attachNotes(from: notes))
        try await titles.carryOver(from: source, to: first)

        let revisedNotes = dir.appendingPathComponent("revised-notes.md")
        try Self.notesText.write(to: revisedNotes, atomically: true, encoding: .utf8)
        try #require(await titles.attachNotes(from: revisedNotes))
        let sourceSHA = try #require(titles.audioSHA256)
        titles.adopt(TitleTranscript(engine: "test", duration: 20, words: [.init(text: "Hello", start: 1, end: 2, segment: 0)]),
                     url: source, sha: sourceSHA)
        let adopted = try #require(titles.transcript)
        try await titles.carryOver(from: source, to: second)

        let relaunched = model(dir)
        relaunched.open(url: second, duration: 20)
        _ = try #require(await relaunched.ensurePrepared())
        #expect(relaunched.notes?.fileName == notes.lastPathComponent)
        #expect(relaunched.transcript == adopted)
    }

    @Test(arguments: ["chapter-titles", "transcript"])
    func carryOverReportsWriteFailureAndCanRetry(_ blockedFile: String) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.wav")
        let output = dir.appendingPathComponent("encoded.mp3")
        try Data("source audio".utf8).write(to: source)
        try Data("encoded audio".utf8).write(to: output)
        let titles = model(dir)
        titles.open(url: source, duration: 20)
        let notes = try writeNotes(dir)
        try #require(await titles.attachNotes(from: notes))
        let sourceSHA = try #require(titles.audioSHA256)
        titles.adopt(TitleTranscript(engine: "test", duration: 20, words: [.init(text: "Hello", start: 1, end: 2, segment: 0)]),
                     url: source, sha: sourceSHA)
        let adopted = try #require(titles.transcript)

        let sha = try TitleTranscriptCache.sha256(of: output)
        let blocked = dir.appendingPathComponent("AppSupport/ChapterTitles/\(blockedFile)-\(sha.prefix(16)).json", isDirectory: true)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try Data().write(to: blocked.appendingPathComponent("blocker"))
        do {
            try await titles.carryOver(from: source, to: output)
            Issue.record("Expected a chapter data write failure")
        } catch {
            let data = blockedFile == "chapter-titles" ? "chapter notes and titles" : "the transcript"
            #expect(error.localizedDescription.contains("Could not save \(data)"))
        }
        #expect(titles.audioURL == source)
        #expect(titles.transcript == adopted)

        try FileManager.default.removeItem(at: blocked)
        try await titles.carryOver(from: source, to: output)
        let relaunched = model(dir)
        relaunched.open(url: output, duration: 20)
        _ = try #require(await relaunched.ensurePrepared())
        #expect(relaunched.notes?.fileName == notes.lastPathComponent)
        #expect(relaunched.transcript == adopted)
    }

    @Test(.timeLimit(.minutes(1)), .enabled(if: TestHost.hasLexicalTagger, "needs on-device linguistic assets (missing in the iPad simulator)")) func standaloneTranscribesAttachesFetchesAndAppliesWithLabels() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = dir.appendingPathComponent("468.mp3")
        try Data("not really audio".utf8).write(to: audio)
        let model = model(dir)
        let calls = Counter()
        let (lamps, ovens) = (Self.lamps, Self.ovens)
        model.transcriber = { _, progress in
            calls.add()
            progress(0.5)
            func words(_ text: String, from start: Double, segment: Int) -> [TitleTranscript.Word] {
                text.split(separator: " ").enumerated().map { i, w in
                    TitleTranscript.Word(text: String(w), start: start + Double(i) * 0.28, end: start + Double(i) * 0.28 + 0.2, segment: segment)
                }
            }
            return TitleTranscript(engine: "fake", duration: 20, words: words(lamps, from: 1.1, segment: 0) + words(ovens, from: 10.6, segment: 1))
        }
        let file = AudioFile()
        let c1 = Chapter(title: "Chapter 1", url: "", startTime: 1_000, endTime: 10_500, podcastDuration: 20_000)
        let c2 = Chapter(title: "Chapter 2", url: "https://mine.example/x", startTime: 10_500, endTime: 20_000, podcastDuration: 20_000)
        file.podcast.chapters = [c1, c2]
        file.podcast.url = audio
        let ranges = ChapterTitlesModel.ranges(file.podcast.chapters, durationMillis: 20_000)
        #expect(ranges.map(\.end) == [10.5, 20])

        model.open(url: audio, duration: 20)
        let sha = try #require(await model.ensurePrepared())
        #expect(model.transcript == nil, "never transcribes on its own")
        model.transcribe()
        try await wait { model.transcript != nil }
        #expect(model.transcriptSource == "transcribed" && calls.value == 1)
        #expect(TitleTranscriptCache.load(app: "CastSnip", audioSHA256: sha,
                                          in: dir.appendingPathComponent("AppSupport/Transcripts")) != nil, "shared with Suggest Titles")

        // notes: parsed, kept per audio SHA (not in the audio file); topics matched
        let before = try Data(contentsOf: audio)
        #expect(await model.attachNotes(from: try writeNotes(dir)))
        #expect(try Data(contentsOf: audio) == before)
        model.matchTopics(ranges)
        #expect(model.topic(for: ranges[0])?.source == "match")
        #expect(model.topic(for: ranges[1])?.topic.heading == "Bakery ovens reach the cloud")
        // articles on request: the topic's link and the chapter's own link
        #expect(model.canFetchArticles(for: ranges[0]))
        model.fetchArticleTitles(chapterURLs: file.podcast.chapters.map(\.url))
        try await wait { !model.fetchingArticleTitles }
        #expect(model.articles.titles["https://news.example.org/lamps"] == "Solar lamps light the coast")
        #expect(!model.canFetchArticles(for: ranges[0]))
        for r in ranges { model.computeSpokenOptions(r) }
        await model.spokenWork()
        let options = model.options(for: ranges[0])
        #expect(options.map(\.source).prefix(4) == [.article, .articleFull, .topic, .topic])
        #expect(options[1].text == "Solar Lamps Light the Coast", "title case")
        #expect(options.contains { $0.source == .spoken })

        // the topic popup
        let ovensID = try #require(model.notes?.topics[1].id)
        model.setTopic(c1.id, to: ovensID)
        #expect(model.topic(for: ranges[0])?.source == "user")
        model.setTopic(c1.id, to: nil)
        #expect(model.topic(for: ranges[0]) == nil, "no topic is a choice")
        model.setTopic(c1.id, to: model.notes?.topics[0].id)

        // one click: the title changes and the document is modified; the pick is a label
        let pickOptions = model.options(for: ranges[0])
        model.apply(pickOptions[0], to: c1, in: ranges, audioFile: file)
        #expect(c1.title == pickOptions[0].text)
        #expect(file.hasUnsavedChanges)
        c1.title = "My Lamps"
        model.titleChanged(c1)
        let log = ChapterTitleLabelLog.load(app: "CastSnip", audioSHA256: sha, audioName: "", in: model.labelsDirectory)
        #expect(log.picks.count == 1)
        #expect(log.picks.first?.chosen == pickOptions[0])
        #expect(log.picks.first?.titleBefore == "Chapter 1")
        #expect(log.picks.first?.outcome == "picked_edited" && log.picks.first?.finalTitle == "My Lamps")
        #expect(log.picks.first?.topicSource == "user" && log.picks.first?.transcriptSource == "transcribed")

        // reopened: notes, articles and the transcript are still there for this audio
        let again = self.model(dir)
        again.open(url: audio, duration: 20)
        _ = await again.ensurePrepared()
        #expect(again.notes?.fileName == "notes.md" && !again.notesFromEditor)
        #expect(again.articles.titles["https://news.example.org/lamps"] != nil)
        #expect(again.transcriptSource == "suggest-titles")

        // saved again with new tags (a new SHA-256, the same audio): the state follows the path
        try (before + Data("ID3".utf8)).write(to: audio)
        let saved = self.model(dir)
        saved.open(url: audio, duration: 20)
        let newSHA = try #require(await saved.ensurePrepared())
        #expect(newSHA != sha)
        #expect(saved.notes?.fileName == "notes.md")
        #expect(saved.transcript != nil)

        // encoded to another file: carried over
        let mp3 = dir.appendingPathComponent("468-final.mp3")
        try Data("other bytes".utf8).write(to: mp3)
        try await saved.carryOver(from: audio, to: mp3)
        saved.open(url: mp3, duration: 20.02)
        #expect(saved.notes == nil, "reset until read")
        _ = await saved.ensurePrepared()
        #expect(saved.notes?.fileName == "notes.md")

        // an unrelated file starts empty
        let other = dir.appendingPathComponent("other.mp3")
        try Data("unrelated".utf8).write(to: other)
        saved.open(url: other, duration: 20)
        _ = await saved.ensurePrepared()
        #expect(saved.notes == nil && saved.transcript == nil)
        saved.removeNotes()
    }
}

/// The notes text shared with `MultitrackNotesTests`.
enum MultitrackNotesTestsText {
    static let notes = """
        # Show notes

        ## Lighthouse keepers adopt solar lamps
        Coastal lamps switch to panels.
        - Chapter link: https://news.example.org/lamps
        - Also: https://example.com/lamps/more

        ## Bakery ovens reach the cloud
        Ovens get accounts. [Oven story](https://ovens.example.net/a)
        """
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}
