//
//  SummarySuggestionsTests.swift
//  CastSnipTests
//
//  "Suggest Summary" in the main window: drafts from the chapter title model's notes and
//  transcript, Use (plain text) / Copy HTML (field + current chapters), and the labels. A fake language model
//  and transcriber (no network, speech or model); everything is written to temporary folders.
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
struct SummarySuggestionsTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("summary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated static let lamps = "the lighthouse keepers put solar panels on the coastal lamps and the solar lamps light the coast while keepers watch panels glow"
    nonisolated static let ovens = "now the bakery ovens have cloud accounts and the ovens bake bread online while bakers log in to check the cloud ovens"
    nonisolated static let paragraph = "Lighthouse keepers fit solar lamps along the coast (finally?), and bakery ovens get cloud accounts."

    private func models(
        _ dir: URL,
        generate: EpisodeSummaryDrafter.Generate?,
        checkLanguageModelAvailability: @escaping () -> FeatureAvailability = { .available },
        showAuthors: @escaping () -> String = { "" }
    ) -> (ChapterTitlesModel, SummarySuggestionModel) {
        let support = dir.appendingPathComponent("AppSupport", isDirectory: true)
        let titles = ChapterTitlesModel(directory: support)
        titles.fetchesArticleTitlesOnAttach = false
        titles.articleTitleFetcher = { _ in nil }
        titles.articleTitleShortener = { title, _ in ArticleTitleShortener.shortenByRules(title) }
        let (lamps, ovens) = (Self.lamps, Self.ovens)
        titles.transcriber = { _, _ in
            func words(_ text: String, from start: Double, segment: Int) -> [TitleTranscript.Word] {
                text.split(separator: " ").enumerated().map { i, w in
                    TitleTranscript.Word(text: String(w), start: start + Double(i) * 0.28, end: start + Double(i) * 0.28 + 0.2, segment: segment)
                }
            }
            return TitleTranscript(engine: "fake", duration: 20, words: words(lamps, from: 1.1, segment: 0) + words(ovens, from: 10.6, segment: 1))
        }
        let summary = SummarySuggestionModel(
            titles: titles, directory: support, checkLanguageModelAvailability: checkLanguageModelAvailability,
            showAuthors: showAuthors
        )
        summary.generate = generate
        return (titles, summary)
    }

    private func episode(_ dir: URL) throws -> AudioFile {
        let audio = dir.appendingPathComponent("469.mp3")
        try Data("not really audio".utf8).write(to: audio)
        let file = AudioFile()
        file.podcast.url = audio
        file.podcast.durationInMillis = 20_000
        file.podcast.chapters = [
            Chapter(title: "Intro", url: "", startTime: 0, endTime: 1_000, podcastDuration: 20_000),
            Chapter(title: "Solar Lamps", url: "https://news.example.org/lamps?a=1&b=2", startTime: 1_000, endTime: 10_500, podcastDuration: 20_000),
            Chapter(title: "Cloud Ovens", url: "https://ovens.example.net/a", startTime: 10_500, endTime: 20_000, podcastDuration: 20_000),
        ]
        return file
    }

    private func notesFile(_ dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("notes.md")
        try MultitrackNotesTestsText.notes.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @Test(.timeLimit(.minutes(1))) func suggestUsesTheChapterTitleInputsAndUseRecordsLabels() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let prompts = PromptLog()
        let (titles, summary) = models(dir, generate: { r in prompts.add(r.prompt); return Self.paragraph })
        let file = try episode(dir)
        titles.open(url: file.podcast.url, duration: 20)
        let sha = try #require(await titles.ensurePrepared())
        #expect(await titles.attachNotes(from: try notesFile(dir)))
        titles.transcribe()
        for _ in 0..<250 where titles.transcript == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        try #require(titles.transcript != nil)

        summary.suggest(for: file)
        await summary.work()
        let draft = try #require(summary.draft)
        #expect(draft.source == .model)
        #expect(draft.paragraph == EpisodeSummaryDrafter.hostsPlaceholder([]) + " " + Self.paragraph)
        let inputs = try #require(summary.inputs)
        #expect(inputs.topics.map { $0.notesHeading } == ["Lighthouse keepers adopt solar lamps", "Bakery ovens reach the cloud"])
        #expect(inputs.topics[0].said?.contains("lighthouse keepers") == true)
        #expect(inputs.transcriptSource == "transcribed" && inputs.notesFile == "notes.md")
        #expect(prompts.all.first?.contains("Notes: Lighthouse keepers adopt solar lamps") == true)
        #expect(draft.chapterList == """
            <ul> <li>0:00 - Intro</li> \
            <li>0:01 - <a href="https://news.example.org/lamps?a=1&b=2" target="_blank" rel="noopener">Solar Lamps</a></li> \
            <li>0:10 - <a href="https://ovens.example.net/a" target="_blank" rel="noopener">Cloud Ovens</a></li> </ul>
            """)

        // Use: the summary field (ID3 COMM/USLT on save) gets the plain paragraph only
        summary.use(in: file)
        #expect(file.podcast.summary == draft.paragraph)
        #expect(!SummarySuggestionModel.looksLikeHTML(file.podcast.summary))
        #expect(file.hasUnsavedChanges)
        let edited = draft.paragraph.replacingOccurrences(of: "[what the hosts are up to]", with: "The hosts sail")
        file.podcast.summary = edited
        summary.summaryChanged(to: edited)
        summary.fileSaved(summary: edited)
        let log = EpisodeSummaryLabelLog.load(app: "CastSnip", audioSHA256: sha, audioName: "", in: summary.labelsDirectory)
        #expect(log.entries.count == 1)
        #expect(log.entries.first?.outcome == "used_edited")
        #expect(log.entries.first?.savedSummary == edited)
        #expect(log.entries.first?.inputs == inputs)
    }

    @Test(.timeLimit(.minutes(1))) func withoutAModelTheTemplateAndNoTranscriptIsOffered() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (titles, summary) = models(dir, generate: nil)
        let file = try episode(dir)
        titles.open(url: file.podcast.url, duration: 20)
        summary.suggest(for: file)
        await summary.work()
        #expect(summary.draft?.source == .template)
        #expect(summary.draft?.paragraph == EpisodeSummaryDrafter.hostsPlaceholder([]) + " This week: Solar Lamps and Cloud Ovens.")
        #expect(titles.transcript == nil, "never transcribes on its own")
        #expect(summary.inputs?.transcriptSource == nil)
        #expect(summary.draft.map { SummarySuggestionModel.hostsPrompt($0) } == "Fill in what the hosts are up to (the bracketed part).")
    }

    @Test(.timeLimit(.minutes(1))) func hostsLineIsDraftedFromTheIntroAndTheTranscriptStaysOutOfTheLabels() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let line = "The keepers watch the coastal panels glow."
        let prompts = PromptLog()
        let (titles, summary) = models(dir, generate: { r in
            prompts.add(r.prompt)
            return r.prompt.hasSuffix("Write the sentence.") ? line : "Too short."
        })
        let file = try episode(dir)
        file.podcast.chapters[1].isHidden = true   // the first topic shown is now the one at 10.5 s
        titles.open(url: file.podcast.url, duration: 20)
        let sha = try #require(await titles.ensurePrepared())
        titles.transcribe()
        for _ in 0..<250 where titles.transcript == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        try #require(titles.transcript != nil)

        summary.suggest(for: file)
        await summary.work()
        let draft = try #require(summary.draft)
        #expect(summary.inputs?.topics.map { $0.start } == [10.5])
        #expect(prompts.all.first == "Said in the intro: \"\(Self.lamps)\"\n\nWrite the sentence.")
        #expect(draft.source == .template)
        #expect(draft.paragraph == line + " This week: cloud ovens.")
        #expect(SummarySuggestionModel.hostsPrompt(draft).hasPrefix("Check what the hosts are up to"))

        let labels = summary.labelsDirectory.appendingPathComponent(EpisodeSummaryLabelLog.fileName(audioSHA256: sha))
        let saved = try String(contentsOf: labels, encoding: .utf8)
        #expect(saved.contains(line), "the draft is recorded")
        #expect(!saved.contains("the lighthouse keepers put"), "the intro's transcript is not")
    }

    @Test(.timeLimit(.minutes(1))) func hostsComeFromTheArtistElseTheShowAuthors() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var authors = "Mei Tan & Raj Iyer"
        let (titles, summary) = models(dir, generate: nil, showAuthors: { authors })
        let file = try episode(dir)
        file.podcast.artist = "  Ada Lovelace and Lin Chen "
        #expect(summary.makeInputs(for: file.podcast).hosts == ["Ada", "Lin"], "the episode's Artist first")
        file.podcast.artist = ""
        #expect(summary.makeInputs(for: file.podcast).hosts == ["Mei", "Raj"], "else the show's authors")
        file.podcast.artist = " \n "
        #expect(summary.makeInputs(for: file.podcast).hosts == ["Mei", "Raj"], "a blank Artist counts as empty")
        authors = ""
        #expect(summary.makeInputs(for: file.podcast).hosts.isEmpty)

        file.podcast.artist = "Ada Lovelace and Lin Chen"
        titles.open(url: file.podcast.url, duration: 20)
        summary.suggest(for: file)
        await summary.work()
        #expect(summary.draft?.paragraph == "Ada [what Ada is up to] and Lin [what Lin is up to]. This week: Solar Lamps and Cloud Ovens.")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [UnavailableReason.appleIntelligenceNotEnabled, .modelNotReady])
    func suggestAndRegenerateCheckCurrentLanguageModelAvailability(_ reason: UnavailableReason) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let prompts = PromptLog()
        var availability = FeatureAvailability.available
        let (titles, summary) = models(dir, generate: { request in
            prompts.add(request.prompt)
            return "Solar Lamps and Cloud Ovens each get their own chapter as we cover both topics in this episode."
        }, checkLanguageModelAvailability: { availability })
        let file = try episode(dir)
        titles.open(url: file.podcast.url, duration: 20)

        availability = .unavailable(reason)
        summary.suggest(for: file)
        await summary.work()
        let draft = try #require(summary.draft)
        #expect(summary.languageModelAvailability == .unavailable(reason))
        #expect(draft.source == .template)
        #expect(draft.note == "no language model")
        #expect(draft.paragraph == EpisodeSummaryDrafter.hostsPlaceholder([]) + " This week: Solar Lamps and Cloud Ovens.")
        #expect(draft.chapterList.contains(">Solar Lamps</a></li>") && draft.chapterList.contains(">Cloud Ovens</a></li>"))
        #expect(prompts.all.isEmpty, "the unavailable model is not asked")
        #expect(summary.phase == .ready)

        availability = .available
        summary.suggest(for: file, regenerate: true)
        await summary.work()
        #expect(summary.languageModelAvailability == .available)
        #expect(summary.draft?.source == .model)
        #expect(prompts.all.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func copyHTMLPutsTheWholeDescriptionWithEveryLinkOnThePasteboard() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (titles, summary) = models(dir, generate: { _ in Self.paragraph })
        let file = try episode(dir)
        titles.open(url: file.podcast.url, duration: 20)
        summary.suggest(for: file)
        await summary.work()
        let draft = try #require(summary.draft)
        let board = PlatformPasteboard.unique()
        defer { board.release() }
        summary.copyHTML(from: file, to: board)

        let source = try #require(board.string)
        #expect(source == draft.html, "HTML source for Libsyn's HTML view")
        #expect(source.hasPrefix("<p>") && source.contains("</p> <ul> <li>0:00 - Intro</li>"))
        let html = try #require(board.string(for: .html))
        let links = file.podcast.chapters.map(\.url).filter { !$0.isEmpty }
        for url in links {
            #expect(source.contains("<a href=\"\(url)\" target=\"_blank\" rel=\"noopener\">"))
            #expect(html.contains("href=\"\(url)\""))
        }
        // rich text for the visual editor: the links survive
        let rtf = try #require(board.data(for: .rtf))
        let rich = try NSAttributedString(data: rtf, options: [.documentType: NSAttributedString.DocumentType.rtf],
                                          documentAttributes: nil)
        var found: [String] = []
        rich.enumerateAttribute(.link, in: NSRange(location: 0, length: rich.length)) { value, _, _ in
            if let u = value as? URL { found.append(u.absoluteString) } else if let s = value as? String { found.append(s) }
        }
        #expect(Set(found) == Set(links))
        #expect(rich.string.hasPrefix(draft.paragraph))
        #expect(rich.string.contains("0:01 - Solar Lamps") && rich.string.contains("0:10 - Cloud Ovens"))
    }

    @Test func copyHTMLUsesTheEditedFieldAndTheCurrentChapters() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (_, summary) = models(dir, generate: nil)
        let file = try episode(dir)
        file.podcast.summary = "Eric sails & Jon paints <badly>. Lamps and ovens."
        file.podcast.chapters[2].title = "Ovens in the Cloud"
        file.podcast.chapters.append(Chapter(title: "Hidden", url: "", startTime: 15_000, endTime: 20_000, podcastDuration: 20_000, isHidden: true))
        let board = PlatformPasteboard.unique()
        defer { board.release() }
        summary.copyHTML(from: file, to: board)
        let source = try #require(board.string)
        #expect(source.hasPrefix("<p>Eric sails &amp; Jon paints &lt;badly&gt;. Lamps and ovens.</p> <ul> <li>0:00 - Intro</li> <li>0:01 - "))
        #expect(source.contains(">Ovens in the Cloud</a></li> </ul>"))
        #expect(!source.contains("Hidden"))
        #expect(file.podcast.summary == "Eric sails & Jon paints <badly>. Lamps and ovens.", "the field is not changed")
    }

    @Test func anHTMLFieldIsNotDoubleWrappedAndConvertsToPlainText() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (_, summary) = models(dir, generate: nil)
        let file = try episode(dir)
        let old = "<p>Eric sails &amp; Jon paints.</p> <ul> <li>0:00 - Intro</li> <li>0:05 - Old</li> </ul>"
        file.podcast.summary = old
        #expect(SummarySuggestionModel.looksLikeHTML(old))
        let html = SummarySuggestionModel.libsynHTML(summary: old, chapters: file.podcast.chapters, fallbackParagraph: nil)
        #expect(html.hasPrefix("<p>Eric sails &amp; Jon paints.</p> <ul> <li>0:00 - Intro</li> <li>0:01 - "))
        #expect(html.components(separatedBy: "<p>").count == 2 && html.components(separatedBy: "<ul>").count == 2)
        #expect(!html.contains("Old"))

        let undo = UndoManager()
        summary.convertToPlainText(in: file, undoManager: undo)
        #expect(file.podcast.summary == "Eric sails & Jon paints.")
        undo.undo()
        #expect(file.podcast.summary == old)
        undo.redo()
        #expect(file.podcast.summary == "Eric sails & Jon paints.")
        #expect(SummarySuggestionModel.plainText("Plain &amp; simple ") == "Plain &amp; simple", "plain text is kept as typed")
    }
}

private final class PromptLog: @unchecked Sendable {
    private let lock = NSLock()
    private var prompts: [String] = []
    func add(_ p: String) { lock.lock(); prompts.append(p); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return prompts }
}
