import AutoEditKit
import AutoEditTitles
import XCTest
@testable import AutoEditChapters

/// The shared chapter title options (both CastSnip windows): order, dedupe, title case,
/// sound-alike fixes, spoken phrases from a time range, topic matching, short titles and
/// labels. Synthetic notes and transcripts; no network and no language model.
final class ChapterTitleOptionsTests: XCTestCase {
    static let notesText = """
        # Show notes

        ## Lighthouse keepers adopt solar lamps
        Coastal lamps switch to panels.
        - Chapter link: https://news.example.org/lamps
        - Also: https://example.com/lamps/more

        ## Bakery ovens reach the cloud
        Ovens get accounts. [Oven story](https://ovens.example.net/a)
        """

    let notes = EpisodeNotes.parse(markdown: notesText, fileName: "notes.md", sha256: "n")

    func phrase(_ text: String, from start: Double, step: Double = 0.3) -> ChapterTranscript.Phrase {
        ChapterTranscript.Phrase(words: text.split(separator: " ").enumerated().map { i, w in
            ChapterTranscript.Word(text: " " + w, start: start + Double(i) * step, end: start + Double(i) * step + 0.25)
        })
    }

    // MARK: Title case

    func testTitleCaseFollowsTheHouseStyle() {
        XCTAssertEqual(TitleCase.apply("Homo erectus Teeth"), "Homo Erectus Teeth")
        XCTAssertEqual(TitleCase.apply("Signal blocks AI agents on iOS"), "Signal Blocks AI Agents on iOS")
        XCTAssertEqual(TitleCase.apply("the state of the art"), "The State of the Art", "small words only inside")
        XCTAssertEqual(TitleCase.apply("what it was made of"), "What It Was Made Of", "last word capitalised")
        XCTAssertEqual(TitleCase.apply("zero-day in 1Password and eMudhra"), "Zero-Day in 1Password and eMudhra")
        XCTAssertEqual(TitleCase.apply("DOOM runs on macOS via CVE-2026-1234"), "DOOM Runs on macOS via CVE-2026-1234")
        XCTAssertEqual(TitleCase.apply("Apple vs the world"), "Apple vs the World")
        XCTAssertEqual(TitleCase.apply("Ships Of The Line"), "Ships Of The Line", "never lower-cases")
        XCTAssertEqual(TitleCase.apply("\u{201C}quoted\u{201D} words don't break"), "\u{201C}Quoted\u{201D} Words Don't Break")
        XCTAssertEqual(TitleCase.apply(""), "")
    }

    // MARK: Options

    func testOrderDedupeAndTitleCase() {
        let lamps = notes.topics[0]
        let heading = "Lighthouse Keepers Adopt Solar Lamps"
        // The short heading is offered with the full heading as its tooltip.
        var o = ChapterTitleOptionsBuilder.options(url: nil, topic: lamps, articles: ChapterTitleArticles(notes: notes), spoken: [])
        XCTAssertEqual(o.map(\.source), [.topic])
        XCTAssertEqual(o.map(\.text), [TitleCase.apply(ArticleTitleShortener.shortenByRules(lamps.heading))])
        XCTAssertEqual(o.first?.full, heading)

        var articles = ChapterTitleArticles(notes: notes)
        articles.titles["https://news.example.org/lamps"] = "Solar lamps light the coast"
        articles.shortTitles["https://news.example.org/lamps"] = "Solar lamps coast"
        articles.headingShortTitles[lamps.heading] = "Keepers adopt lamps"
        let spoken = [ChapterTitleOption(source: .generated, text: "solar lamps coast", detail: "said at 0:02"),
                      ChapterTitleOption(source: .spoken, text: "Coastal Lamps Shine", detail: "said at 0:05")]
        o = ChapterTitleOptionsBuilder.options(url: "https://news.example.org/lamps", topic: lamps, articles: articles, spoken: spoken)
        XCTAssertEqual(o.map(\.source), [.generated, .spoken, .topic])
        XCTAssertEqual(o.map(\.text), ["Solar Lamps Coast", "Coastal Lamps Shine", "Keepers Adopt Lamps"])
        XCTAssertEqual(o.first?.detail, "said at 0:02")
        XCTAssertEqual(o.last?.full, heading)

        // no notes and no articles: only what was said
        o = ChapterTitleOptionsBuilder.options(url: "https://news.example.org/lamps", topic: nil, articles: nil, spoken: spoken)
        XCTAssertEqual(o.map(\.text), ["Solar Lamps Coast", "Coastal Lamps Shine"])
        // a chapter link without notes still gives the article's titles (main window)
        o = ChapterTitleOptionsBuilder.options(url: "https://news.example.org/lamps", topic: nil, articles: articles, spoken: [])
        XCTAssertEqual(o.map(\.source), [.article])
        XCTAssertEqual(o.first?.full, "Solar Lamps Light the Coast")

        XCTAssertEqual(ChapterTitleOptionsBuilder.fallbackTitle(topic: lamps, articles: articles), "Keepers Adopt Lamps")
    }

    func testLimitsAndExportFallbackAreIndependent() {
        let topic = notes.topics[0]
        let link = "https://news.example.org/lamps"
        let other = "https://example.org/other"
        var articles = ChapterTitleArticles()
        articles.titles[link] = "Solar lamps light the coast"
        articles.shortTitles[link] = "Solar Lamps"
        articles.titles[other] = "A different long article headline"
        articles.shortTitles[other] = "Other Article"
        articles.headingShortTitles[topic.heading] = "An old saved heading with too many words"
        let spoken = (1...6).map { ChapterTitleOption(source: .generated, text: "Lamp \($0)") }
        XCTAssertEqual(spoken.count, 6)
        XCTAssertGreaterThan(ArticleTitleShortener.wordCount(articles.headingShortTitles[topic.heading]!), 4)
        let options = ChapterTitleOptionsBuilder.options(url: other, topic: topic, articles: articles, spoken: spoken)
        XCTAssertEqual(options.map(\.text), ["Lamp 1", "Lamp 2", "Lamp 3", "Lamp 4", "Lamp 5", "Other Article"])
        XCTAssertEqual(options.last?.full, "A Different Long Article Headline")
        XCTAssertEqual(ChapterTitleOptionsBuilder.fallbackTitle(topic: topic, articles: articles), "An Old Saved Heading with Too Many Words")
    }

    func testSpokenPhrasesAreFixedFromTheTopicsWords() {
        let topic = EpisodeNotes.Topic(heading: "Trailer brakes", body: "A nearby phone could command vulnerable trailer brakes.")
        let o = ChapterTitleOptionsBuilder.options(url: nil, topic: topic, articles: nil,
                                                   spoken: [ChapterTitleOption(source: .spoken, text: "truck breaks")])
        XCTAssertEqual(o.first?.text, "Truck Brakes")
        XCTAssertEqual(ChapterTitleOptions.correctSpelling("Lucky Breaks", using: "nothing related here"), "Lucky Breaks")
    }

    func testSpokenOptionsComeFromTheChaptersRangeOnly() {
        let lamps = Array(repeating: "the lighthouse keepers put solar panels on the coastal lamps", count: 3).joined(separator: " ")
        let t = ChapterTranscript(audioSHA256: "x", duration: 40, recognizer: "test", locale: "en-US",
                                  phrases: [phrase(lamps, from: 1), phrase("ovens bakery cloud", from: 30)])
        let (words, seg) = ChapterTitleOptions.words(in: t, from: 0, to: 20)
        XCTAssertEqual(words.count, 30)
        XCTAssertEqual(Set(seg), [0])
        let o = ChapterTitleOptionsBuilder.spokenOptions(in: t, from: 0, to: 20)
        XCTAssertFalse(o.isEmpty)
        XCTAssertTrue(o.allSatisfy { $0.source == .spoken && ($0.detail ?? "").hasPrefix("said at 0:") })
        XCTAssertTrue(ChapterTitleOptionsBuilder.spokenOptions(in: t, from: 25, to: 40).isEmpty, "too few words")
        XCTAssertEqual(ChapterTitleOptionsBuilder.clock(3725), "1:02:05")
        XCTAssertEqual(ChapterTitleOptionsBuilder.clock(65.9), "1:05")
    }

    func testTopicsMatchChaptersInOrder() {
        let t = ChapterTranscript(audioSHA256: "x", duration: 20, recognizer: "test", locale: "en-US", phrases: [
            phrase("the lighthouse keepers put solar panels on the coastal lamps solar lamps lighthouse coast panels", from: 1.5),
            phrase("now the bakery ovens have cloud accounts ovens bakery cloud accounts ovens online bakery", from: 11),
        ])
        let m = ChapterTitleOptionsBuilder.matchTopics(notes: notes, transcript: t, starts: [1, 10.5])
        XCTAssertEqual(m.map(\.topicID), [notes.topics[0].id, notes.topics[1].id])
        XCTAssertGreaterThan(m[0].confidence, 0.3)
    }

    func testScoreTellsWhichChapterFitsASharedTopicBetter() {
        let t = ChapterTranscript(audioSHA256: "x", duration: 20, recognizer: "test", locale: "en-US", phrases: [
            phrase("the lighthouse keepers put solar panels on the lamps", from: 1.5),
            phrase("the lighthouse keepers put solar panels on the coastal lamps", from: 6.5),
            phrase("now the bakery ovens have cloud accounts ovens bakery cloud accounts ovens online bakery", from: 11),
        ])
        let m = ChapterTitleOptionsBuilder.matchTopics(notes: notes, transcript: t, starts: [1, 6, 10.5])
        XCTAssertEqual(m.map(\.topicID), [notes.topics[0].id, notes.topics[0].id, notes.topics[1].id])
        XCTAssertEqual(m[0].confidence, m[1].confidence, accuracy: 1e-9, "the confidence can't tell them apart")
        XCTAssertGreaterThan(m[1].score, m[0].score)
    }

    func testTitleTranscriptBecomesPhrases() {
        let tt = TitleTranscript(engine: "speech", duration: 5, words: [
            .init(text: "Hello", start: 0, end: 0.4, segment: 0), .init(text: "there", start: 0.5, end: 0.9, segment: 0),
            .init(text: "Next", start: 2, end: 2.4, segment: 1),
        ])
        let t = ChapterTranscript(titleTranscript: tt, audioSHA256: "abc")
        XCTAssertEqual(t.phrases.count, 2)
        XCTAssertEqual(t.phrases[0].text, "Hello there")
        XCTAssertEqual(t.words.map(\.start), [0, 0.5, 2])
        XCTAssertEqual(t.audioSHA256, "abc")
    }

    // MARK: Articles and short titles

    func testLinksFetchOnceAndShortTitlesFillGaps() async {
        var known = ChapterTitleArticles()
        known.titles["https://ovens.example.net/a"] = "Ovens"
        let links = ChapterTitleOptionsBuilder.linksToFetch(notes: notes, chapterURLs: ["https://news.example.org/lamps", "", "https://mine.example"],
                                                            known: known)
        XCTAssertEqual(links, ["https://news.example.org/lamps", "https://mine.example"])
        XCTAssertEqual(ChapterTitleOptionsBuilder.linksToFetch(notes: nil, chapterURLs: ["https://ovens.example.net/a"], known: known, refetch: true),
                       ["https://ovens.example.net/a"])

        let found = await ChapterTitleOptionsBuilder.fetchArticles(links, fetch: { url in
            url.host == "news.example.org" ? ArticlePage(title: "Solar Lamps Light the Coast", description: "Keepers fit panels.") : nil
        }, shorten: { t, _ in ArticleTitleShortener.shortenByRules(t) })
        XCTAssertEqual(found.titles, ["https://news.example.org/lamps": "Solar Lamps Light the Coast"])
        XCTAssertEqual(found.descriptions["https://news.example.org/lamps"], "Keepers fit panels.")
        XCTAssertNotNil(found.shortTitles["https://news.example.org/lamps"])

        var n = notes
        ChapterTitleArticles.merge(found, into: &n)
        XCTAssertEqual(n.articleTitles?["https://news.example.org/lamps"], "Solar Lamps Light the Coast")
        XCTAssertNil(n.headingShortTitles, "nothing made: left as it was")

        let headings = n.topics.map(\.heading)
        var all = ChapterTitleArticles(notes: n).merging(known)
        XCTAssertTrue(ChapterTitleOptionsBuilder.needsShortTitles(headings: headings, articles: all))
        let made = await ChapterTitleOptionsBuilder.makeShortTitles(headings: headings, articles: all, shorten: { t, _ in "short " + t })
        XCTAssertEqual(made.headingShortTitles.count, 2)
        XCTAssertEqual(made.shortTitles, ["https://ovens.example.net/a": "short Ovens"])
        all = all.merging(made)
        XCTAssertFalse(ChapterTitleOptionsBuilder.needsShortTitles(headings: headings, articles: all))
    }

    // MARK: Labels

    func testOlderLabelLogDecodesAllOriginalSources() throws {
        let json = """
            {
              "format": "autoedit-chapter-title-labels", "formatVersion": 1,
              "app": "test", "audioSHA256": "abc", "audioName": "episode.wav",
              "picks": [{
                "id": "00000000-0000-0000-0000-000000000001",
                "time": "2025-01-01T00:00:00Z", "updated": "2025-01-01T00:00:00Z",
                "chapterStart": 1, "chapterEnd": 9, "chapterIndex": 0, "titleBefore": "",
                "chosen": {"source": "article-full", "text": "Full Article Title"},
                "offered": [{"source": "topic", "text": "Topic"}, {"source": "article", "text": "Short Article"},
                            {"source": "article-full", "text": "Full Article Title"}, {"source": "spoken", "text": "Spoken"}],
                "finalTitle": "Full Article Title", "outcome": "picked"
              }]
            }
            """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let log = try decoder.decode(ChapterTitleLabelLog.self, from: Data(json.utf8))
        XCTAssertEqual(log.formatVersion, 1)
        let pick = try XCTUnwrap(log.picks.first)
        XCTAssertEqual(pick.chosen.source, .articleFull)
        XCTAssertEqual(pick.offered.map(\.source), [.topic, .article, .articleFull, .spoken])
        // New and old sources can coexist in the same log.
        var updated = log
        let generated = ChapterTitleOption(source: .generated, text: "New Title")
        updated.pick(generated, offered: pick.offered + [generated], chapterStart: 10, chapterEnd: 20, chapterIndex: 1, titleBefore: "", now: Date(timeIntervalSince1970: 1_700_000_000))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode(ChapterTitleLabelLog.self, from: encoder.encode(updated)), updated)
    }

    func testLabelLogRoundTrips() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ct-labels-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var log = ChapterTitleLabelLog.load(app: "test", audioSHA256: "abcdef0123456789ff", audioName: "e.mp3", in: dir)
        let chosen = ChapterTitleOption(source: .article, text: "Solar Lamps", detail: "news.example.org", full: "Solar Lamps Light the Coast")
        let id = log.pick(chosen, offered: [chosen], chapterStart: 1, chapterEnd: 10, chapterIndex: 1, titleBefore: "Chapter",
                          topicHeading: "Lamps", topicSource: "match", notesSHA256: "n", transcriptSource: "editor")
        log.titleChanged(pick: id, to: "Solar Lamps!")
        try log.save(in: dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("chapter-titles-abcdef0123456789.json").path))
        let back = ChapterTitleLabelLog.load(app: "test", audioSHA256: "abcdef0123456789ff", audioName: "e.mp3", in: dir)
        XCTAssertEqual(back.picks.count, 1)
        XCTAssertEqual(back.picks[0].outcome, "picked_edited")
        XCTAssertEqual(back.picks[0].chosen, chosen)
        XCTAssertEqual(back.format, "autoedit-chapter-title-labels")
    }
}
