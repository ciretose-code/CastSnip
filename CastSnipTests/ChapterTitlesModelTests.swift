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
        m.chapterTitleGenerator = { _ in throw TestModelUnavailable.unavailable }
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

    private enum TestModelUnavailable: Error { case unavailable }

    private static let generatedTitles: ChapterTitleGenerator.Generate = { prompt in
        if prompt.contains("lighthouse keepers") {
            return "Coastal Lamps\nRocky Coast\nSolar Panels\nLighthouse Keepers\nCoastal Panels"
        }
        return "Cloud Ovens\nOnline Bakery\nCloud Accounts\nBakery Bread\nOvens Online"
    }

    @Test(.timeLimit(.minutes(1))) func mixFromTheEditorShowsTheSameOptions() async throws {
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
        editor.chapterTitleGenerator = Self.generatedTitles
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
        await editor.spokenWork()
        let editorOptions = editor.chapters.map { editor.titleOptions(for: $0) }
        try #require(editorOptions.allSatisfy { $0.filter { $0.source == .generated }.count == 5 })
        #expect(editorOptions[0].prefix(5).allSatisfy { $0.source == .generated })
        #expect(editorOptions[0].dropFirst(5).filter { $0.source == .article }.count <= 1)
        #expect(editorOptions[0].allSatisfy { ArticleTitleShortener.wordCount($0.text) <= 4 })
        #expect(editor.chapters.allSatisfy { $0.title.isEmpty })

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
        model.chapterTitleGenerator = Self.generatedTitles
        model.open(url: mix, duration: 20)
        #expect(await model.ensurePrepared() != nil)
        #expect(model.notesFromEditor && model.notes?.fileName == "notes.md")
        #expect(model.transcriptSource == "editor")
        let ranges = ChapterTitlesModel.ranges(chapters, durationMillis: 20_000)
        // The mix has fallback titles for chapters that were untitled in the editor.
        for (mark, range) in zip(editor.chapters, ranges) { editor.renameChapter(mark.id, to: range.title) }
        model.matchTopics(ranges)
        for r in ranges { model.computeSpokenOptions(r) }
        await model.spokenWork()
        #expect(model.topic(for: ranges[0])?.source == "editor")
        #expect(model.topic(for: ranges[0])?.topic.heading == "Lighthouse keepers adopt solar lamps")
        for (r, mark) in zip(ranges, editor.chapters) { #expect(model.options(for: r) == editor.titleOptions(for: mark)) }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func chapterTitleRequestCancelsWhenRangeChangesOrFileCloses(close: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = dir.appendingPathComponent("episode.wav")
        try Data("audio".utf8).write(to: audio)
        let titles = model(dir)
        titles.open(url: audio, duration: 20)
        let sha = try #require(await titles.ensurePrepared())
        let first = "marble towers copper bridges glass gardens"
        let second = "solar kites silver clouds paper lanterns"
        let words = (first + " " + second).split(separator: " ").enumerated().map { i, word in
            TitleTranscript.Word(text: String(word), start: Double(i), end: Double(i) + 0.5, segment: 0)
        }
        titles.adopt(TitleTranscript(engine: "test", duration: 20, words: words), url: audio, sha: sha)
        let id = UUID()
        let old = ChapterTitlesModel.ChapterRange(id: id, index: 0, start: 0, end: 6, url: "")
        let new = ChapterTitlesModel.ChapterRange(id: id, index: 0, start: 6, end: 20, url: "")
        let calls = Counter(), cancelled = Counter()
        titles.chapterTitleGenerator = { prompt in
            calls.add()
            if prompt.contains("marble towers") {
                do { try await Task.sleep(for: .seconds(20)) }
                catch { cancelled.add(); throw error }
                return "Marble Towers\nCopper Bridges\nGlass Gardens"
            }
            return "Solar Kites\nSilver Clouds\nPaper Lanterns"
        }
        titles.matchTopics([old])
        titles.computeSpokenOptions(old)
        try await wait { calls.value == 1 }
        try #require(calls.value == 1 && titles.isGeneratingTitles(for: old))
        #expect(titles.options(for: old).isEmpty)
        if close {
            titles.open(url: nil, duration: 0)
        } else {
            titles.matchTopics([new])
            titles.computeSpokenOptions(new)
        }
        try await wait { cancelled.value == 1 }
        #expect(cancelled.value == 1)
        #expect(titles.options(for: old).isEmpty)
        if !close {
            await titles.spokenWork()
            let options = titles.options(for: new)
            #expect(options.map { $0.text } == ["Solar Kites", "Silver Clouds", "Paper Lanterns"])
            #expect(!titles.isGeneratingTitles(for: new))
            titles.computeSpokenOptions(new)
            await titles.spokenWork()
            #expect(calls.value == 2)
        } else {
            #expect(!titles.isGeneratingTitles(for: old))
            #expect(calls.value == 1)
        }
    }

    @Test(.timeLimit(.minutes(1))) func cachedTitlesBecomeEligibleWhenAnotherChapterIsRenamed() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = dir.appendingPathComponent("episode.wav")
        try Data("audio".utf8).write(to: audio)
        let titles = model(dir)
        titles.open(url: audio, duration: 20)
        let sha = try #require(await titles.ensurePrepared())
        let words = "solar panels glass gardens silver clouds".split(separator: " ").enumerated().map { i, word in
            TitleTranscript.Word(text: String(word), start: 10 + Double(i), end: 10.5 + Double(i), segment: 0)
        }
        titles.adopt(TitleTranscript(engine: "test", duration: 20, words: words), url: audio, sha: sha)
        var other = ChapterTitlesModel.ChapterRange(id: UUID(), index: 0, start: 0, end: 10, url: "", title: "Solar Panels")
        let target = ChapterTitlesModel.ChapterRange(id: UUID(), index: 1, start: 10, end: 20, url: "")
        let calls = Counter()
        titles.chapterTitleGenerator = { _ in calls.add(); return "Solar Panels\nGlass Gardens\nSilver Clouds" }
        titles.updateRanges([other, target])
        try #require(other.title == "Solar Panels")
        titles.computeSpokenOptions(target)
        await titles.spokenWork()
        try #require(titles.options(for: target).contains { $0.text == "Glass Gardens" })
        #expect(!titles.options(for: target).contains { $0.text == "Solar Panels" })
        let previousCalls = calls.value
        try #require(previousCalls > 0)
        other.title = "Coastal Lamps"
        titles.updateRanges([other, target])
        titles.computeSpokenOptions(target)
        await titles.spokenWork()
        #expect(titles.options(for: target).contains { $0.text == "Solar Panels" && $0.source == .generated })
        #expect(calls.value == previousCalls)
    }

    @Test(.timeLimit(.minutes(1))) func currentTitleIsExcludedUntilChapterIsRenamed() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = dir.appendingPathComponent("episode.wav")
        try Data("audio".utf8).write(to: audio)
        let titles = model(dir)
        titles.open(url: audio, duration: 20)
        let sha = try #require(await titles.ensurePrepared())
        let words = "solar panels glass gardens silver clouds paper lanterns".split(separator: " ").enumerated().map { i, word in
            TitleTranscript.Word(text: String(word), start: Double(i), end: Double(i) + 0.5, segment: 0)
        }
        titles.adopt(TitleTranscript(engine: "test", duration: 20, words: words), url: audio, sha: sha)
        var target = ChapterTitlesModel.ChapterRange(id: UUID(), index: 0, start: 0, end: 20, url: "", title: "Solar Panels")
        let calls = Counter()
        titles.chapterTitleGenerator = { _ in calls.add(); return "Solar Panels\nGlass Gardens\nSilver Clouds\nPaper Lanterns" }
        titles.updateRanges([target])
        try #require(target.title == "Solar Panels")
        titles.computeSpokenOptions(target)
        await titles.spokenWork()
        try #require(calls.value == 1 && titles.options(for: target).contains { $0.text == "Glass Gardens" && $0.source == .generated })
        #expect(!titles.options(for: target).contains { $0.text == "Solar Panels" })
        target.title = "Coastal Lamps"
        titles.updateRanges([target])
        titles.computeSpokenOptions(target)
        await titles.spokenWork()
        #expect(titles.options(for: target).contains { $0.text == "Solar Panels" && $0.source == .generated })
        #expect(calls.value == 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func refreshingArticleContextInvalidatesCachedTitles(removesDescription: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = dir.appendingPathComponent("episode.wav")
        try Data("audio".utf8).write(to: audio)
        let titles = model(dir)
        titles.open(url: audio, duration: 20)
        let sha = try #require(await titles.ensurePrepared())
        let words = "lunar glass gardens silver clouds paper lanterns".split(separator: " ").enumerated().map { i, word in
            TitleTranscript.Word(text: String(word), start: Double(i), end: Double(i) + 0.5, segment: 0)
        }
        titles.adopt(TitleTranscript(engine: "test", duration: 20, words: words), url: audio, sha: sha)
        try #require(await titles.attachNotes(from: try writeNotes(dir)))
        let topic = try #require(titles.notes?.topics.first)
        let link = try #require(topic.links.first?.url)
        let otherLink = try #require(titles.notes?.topics.dropFirst().first?.links.first?.url)
        try #require(otherLink != link)
        let target = ChapterTitlesModel.ChapterRange(id: UUID(), index: 0, start: 0, end: 20, url: "")
        titles.updateRanges([target])
        titles.setTopic(target.id, to: topic.id)
        let calls = Counter()
        titles.chapterTitleGenerator = { _ in calls.add(); return "Lunar Telescope\nGlass Gardens\nSilver Clouds\nPaper Lanterns" }
        titles.computeSpokenOptions(target)
        await titles.spokenWork()
        try #require(titles.options(for: target).contains { $0.text == "Glass Gardens" && $0.source == .generated })
        try #require(!titles.options(for: target).contains { $0.text == "Lunar Telescope" })
        let unfetchedKey = titles.titleRequestKey(for: target)
        titles.articleTitleFetcher = { _ in ArticlePage(title: "Space News", description: "Telescope research") }
        titles.fetchArticleTitles(chapterURLs: [])
        try await wait { !titles.fetchingArticleTitles }
        try #require(!titles.fetchingArticleTitles && titles.articles.descriptions[link] == "Telescope research")
        try #require(titles.articles.descriptions[otherLink] == "Telescope research")
        #expect(titles.titleRequestKey(for: target) != unfetchedKey)
        titles.computeSpokenOptions(target)
        await titles.spokenWork()
        try #require(titles.options(for: target).contains { $0.text == "Lunar Telescope" && $0.source == .generated && $0.detail == nil })
        let key = titles.titleRequestKey(for: target)
        let before = calls.value
        let description = removesDescription ? nil : "Orbital research"
        titles.articleTitleFetcher = { url in
            url.absoluteString == link ? ArticlePage(title: "Space News", description: description) : nil
        }
        titles.fetchArticleTitles(chapterURLs: [], refetch: true)
        try await wait { !titles.fetchingArticleTitles }
        try #require(!titles.fetchingArticleTitles && titles.topic(for: target)?.topic.id == topic.id)
        #expect(titles.articles.titles[link] == "Space News")
        #expect(titles.articles.descriptions[link] == description)
        #expect(titles.articles.titles[otherLink] == "Space News")
        #expect(titles.articles.descriptions[otherLink] == "Telescope research")
        #expect(titles.titleRequestKey(for: target) != key)
        #expect(!titles.options(for: target).contains { $0.text == "Lunar Telescope" })
        titles.computeSpokenOptions(target)
        await titles.spokenWork()
        #expect(calls.value == before + 1)
        #expect(!titles.options(for: target).contains { $0.text == "Lunar Telescope" })
        #expect(titles.options(for: target).contains { $0.text == "Glass Gardens" && $0.source == .generated })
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

    @Test(.timeLimit(.minutes(1))) func linkChoicesStartWithTheChaptersTopicAndUseArticleTitles() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = dir.appendingPathComponent("episode.wav")
        try Data("audio".utf8).write(to: audio)
        let titles = model(dir)
        titles.open(url: audio, duration: 20)
        let chapter = Chapter(title: "One", startTime: 0, endTime: 20_000, podcastDuration: 20_000)
        let r = try #require(ChapterTitlesModel.ranges([chapter], durationMillis: 20_000).first)
        try #require(titles.notes == nil)
        #expect(titles.linkGroups(for: r).isEmpty, "no notes, no choices")

        try #require(await titles.attachNotes(from: try writeNotes(dir)))
        let topics = try #require(titles.notes?.topics)
        try #require(topics.count == 2 && titles.topic(for: r) == nil)
        #expect(titles.linkGroups(for: r).map { $0.id } == topics.map { $0.id })

        titles.setTopic(chapter.id, to: topics[1].id)
        var groups = titles.linkGroups(for: r)
        try #require(groups.count == 2)
        #expect(groups.map { $0.heading } == [topics[1].heading, topics[0].heading])
        #expect(groups[0].choices == [.init(url: "https://ovens.example.net/a", title: "Oven story")])
        #expect(groups[1].choices.map { $0.url } == ["https://news.example.org/lamps", "https://example.com/lamps/more"])
        let firstChoice = try #require(groups[1].choices.first)
        #expect(firstChoice.title == "Chapter link: news.example.org")

        titles.fetchArticleTitles(chapterURLs: [])
        try await wait { !titles.fetchingArticleTitles }
        groups = titles.linkGroups(for: r)
        try #require(groups.count == 2)
        #expect(groups[1].choices.first?.title == "Solar lamps light the coast")
        titles.removeNotes()
        #expect(titles.linkGroups(for: r).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func linkChoicesRefreshAfterRetimingWithinATenthOfASecond() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = dir.appendingPathComponent("episode.wav")
        try Data("audio".utf8).write(to: audio)
        let titles = model(dir)
        titles.open(url: audio, duration: 20)
        try #require(await titles.attachNotes(from: try writeNotes(dir)))
        let notes = try #require(titles.notes)
        let topics = notes.topics
        try #require(topics.count == 2 && topics.allSatisfy { !$0.links.isEmpty })
        let sha = try #require(titles.audioSHA256)
        titles.adopt(TitleTranscript(engine: "test", duration: 20, words: [
            .init(text: "lamps", start: 2, end: 2.1, segment: 0),
            .init(text: "ovens", start: 10.04, end: 10.06, segment: 1)
        ]), url: audio, sha: sha)
        let transcript = try #require(titles.transcript)
        let chapter = Chapter(title: "Selected", startTime: 10_010, endTime: 20_000, podcastDuration: 20_000)
        let chapters = [Chapter(title: "Intro", startTime: 0), chapter]
        let before = ChapterTitlesModel.ranges(chapters, durationMillis: 20_000)
        titles.matchTopics(before)
        try #require(titles.topic(for: before[1])?.topic.id == topics[1].id)
        try #require(titles.linkGroups(for: before[1]).first?.id == topics[1].id)

        chapter.startTime = 10_090
        let after = ChapterTitlesModel.ranges(chapters, durationMillis: 20_000)
        try #require(before[1].start < after[1].start && Int(before[1].start * 10) == Int(after[1].start * 10))
        let expected = ChapterTitleOptionsBuilder.matchTopics(notes: notes, transcript: transcript, starts: after.map { $0.start })
        try #require(expected[1].topicID == nil, "the decisive word now belongs to the preceding chapter")

        titles.matchTopics(after)
        #expect(titles.topic(for: after[1]) == nil)
        #expect(titles.linkGroups(for: after[1]).map { $0.id } == topics.map { $0.id })
    }

    #if os(iOS)
    @Test(.timeLimit(.minutes(1))) func linkMenuAllowsClearingWithAttachedNotesWithoutURLs() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = dir.appendingPathComponent("episode.wav")
        try Data("audio".utf8).write(to: audio)
        let titles = model(dir)
        titles.open(url: audio, duration: 20)
        let chapter = Chapter(title: "Solar Lamps", url: "https://example.org/a", startTime: 0, endTime: 20_000, podcastDuration: 20_000)
        let r = try #require(ChapterTitlesModel.ranges([chapter], durationMillis: 20_000).first)
        let notes = dir.appendingPathComponent("notes.md")
        try "## Solar lamps\n\nKeepers installed new lamps along the coast.".write(to: notes, atomically: true, encoding: .utf8)
        try #require(await titles.attachNotes(from: notes))
        let groups = titles.linkGroups(for: r)
        try #require(titles.notes?.topics.isEmpty == false && groups.isEmpty && !chapter.url.isEmpty)
        #expect(ChapterLinkMenu.isAvailable(hasNotes: titles.notes != nil, groups: groups, current: chapter.url))
        #expect(!ChapterLinkMenu.isAvailable(hasNotes: titles.notes != nil, groups: groups, current: ""))
        titles.removeNotes()
        #expect(!ChapterLinkMenu.isAvailable(hasNotes: titles.notes != nil, groups: groups, current: chapter.url))
    }
    #endif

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
        try #require(options.contains { $0.source == .spoken })
        #expect(options.first?.source == .spoken)
        #expect(options.allSatisfy { ArticleTitleShortener.wordCount($0.text) <= 4 })
        #expect(options.filter { $0.source == .article }.count <= 1)
        #expect(options.filter { $0.source == .topic }.count <= 1)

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

    @Test(.timeLimit(.minutes(1))) func changedTagsRecoverNotesUsingAMovedContainerAlias() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let containers = dir.resolvingSymlinksInPath().appendingPathComponent("Containers/Data/Application")
        let home = containers.appendingPathComponent(UUID().uuidString)
        let moved = containers.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let audio = home.appendingPathComponent("episode.wav")
        try Data("first revision".utf8).write(to: audio)
        let original = ChapterTitlesModel(directory: home.appendingPathComponent("AppSupport"), paths: ContainerPaths(home: nil))
        original.fetchesArticleTitlesOnAttach = false
        original.open(url: audio, duration: 20)
        let firstSHA = try #require(await original.ensurePrepared())
        try #require(await original.attachNotes(from: try writeNotes(dir)))
        let notes = try #require(original.notes)
        let aliases = home.appendingPathComponent("AppSupport/ChapterTitles/files.json")
        let old = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: aliases))
        try #require(old[audio.path] == firstSHA)
        try FileManager.default.moveItem(at: home, to: moved)
        let nextAudio = moved.appendingPathComponent(audio.lastPathComponent)
        try Data("second revision".utf8).write(to: nextAudio)
        try #require(!FileManager.default.fileExists(atPath: audio.path))
        let titles = ChapterTitlesModel(directory: moved.appendingPathComponent("AppSupport"), paths: ContainerPaths(home: moved.path))
        titles.fetchesArticleTitlesOnAttach = false
        titles.open(url: nextAudio, duration: 20)
        let secondSHA = try #require(await titles.ensurePrepared())
        try #require(secondSHA != firstSHA)
        #expect(titles.notes?.sha256 == notes.sha256)
        #expect(titles.notes?.topics == notes.topics)
        let updated = try JSONDecoder().decode([String: String].self,
                                               from: Data(contentsOf: moved.appendingPathComponent("AppSupport/ChapterTitles/files.json")))
        #expect(updated == ["container:/episode.wav": secondSHA])
    }

    @Test(arguments: ["newer", "current tie", "historical tie", "missing current", "missing historical"])
    func competingContainerAliasesUseSavedDatesOrTheCurrentPath(_ scenario: String) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let containers = dir.resolvingSymlinksInPath().appendingPathComponent("Containers/Data/Application")
        let firstHome = containers.appendingPathComponent("00000000-0000-0000-0000-000000000001")
        let secondHome = containers.appendingPathComponent("00000000-0000-0000-0000-000000000002")
        let home = containers.appendingPathComponent("00000000-0000-0000-0000-000000000003")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let audio = home.appendingPathComponent("episode.wav")
        let directory = home.appendingPathComponent("AppSupport")
        let stateDirectory = directory.appendingPathComponent("ChapterTitles")
        let original = ChapterTitlesModel(directory: directory, paths: ContainerPaths(home: nil))
        original.fetchesArticleTitlesOnAttach = false
        try Data("first audio revision".utf8).write(to: audio)
        original.open(url: audio, duration: 20)
        let firstSHA = try #require(await original.ensurePrepared())
        try #require(await original.attachNotes(from: try writeNotes(dir)))
        let oldNotes = try #require(original.notes)
        original.open(url: nil, duration: 0)
        try Data("second audio revision".utf8).write(to: audio)
        original.open(url: audio, duration: 20)
        let secondSHA = try #require(await original.ensurePrepared())
        let replacement = dir.appendingPathComponent("revised.md")
        try "# Show notes\n\n## Revised topic\nA revised description.\n".write(to: replacement, atomically: true, encoding: .utf8)
        try #require(await original.attachNotes(from: replacement))
        let newNotes = try #require(original.notes)
        try #require(firstSHA != secondSHA && oldNotes.sha256 != newNotes.sha256)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var first = try #require(original.loadState(firstSHA))
        var second = try #require(original.loadState(secondSHA))
        first.updated = Date(timeIntervalSince1970: 100)
        second.updated = scenario.hasPrefix("missing") ? nil : Date(timeIntervalSince1970: scenario == "newer" ? 200 : 100)
        let firstState = stateDirectory.appendingPathComponent("chapter-titles-\(firstSHA.prefix(16)).json")
        try encoder.encode(first).write(to: firstState)
        let secondState = stateDirectory.appendingPathComponent("chapter-titles-\(secondSHA.prefix(16)).json")
        try encoder.encode(second).write(to: secondState)
        let oldPath = firstHome.appendingPathComponent(audio.lastPathComponent).path
        let revisedPath = scenario.hasSuffix("current") || scenario == "current tie"
            ? audio.path : secondHome.appendingPathComponent(audio.lastPathComponent).path
        let aliases = stateDirectory.appendingPathComponent("files.json")
        try encoder.encode([oldPath: firstSHA, revisedPath: secondSHA]).write(to: aliases)
        try Data("third revision with changed tags".utf8).write(to: audio)
        let paths = ContainerPaths(home: home.path)
        try #require(oldPath < revisedPath && paths.stored(oldPath) == paths.stored(revisedPath))
        try #require(!FileManager.default.fileExists(atPath: oldPath))
        try #require(original.loadState(firstSHA)?.updated == first.updated)
        if scenario.hasPrefix("missing") {
            let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: secondState)) as? [String: Any])
            try #require(json["updated"] == nil)
        } else {
            try #require(original.loadState(secondSHA)?.updated == second.updated)
        }

        let reopened = ChapterTitlesModel(directory: directory, paths: paths)
        reopened.fetchesArticleTitlesOnAttach = false
        reopened.open(url: audio, duration: 20)
        let thirdSHA = try #require(await reopened.ensurePrepared())
        try #require(thirdSHA != firstSHA && thirdSHA != secondSHA)
        let expected = scenario == "historical tie" || scenario == "missing historical" ? nil : newNotes.sha256
        #expect(reopened.notes?.sha256 == expected)
        if expected != nil { #expect(reopened.loadState(thirdSHA)?.notes?.sha256 == newNotes.sha256) }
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
