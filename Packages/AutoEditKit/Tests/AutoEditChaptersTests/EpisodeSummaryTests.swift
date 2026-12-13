import AutoEditKit
import AutoEditTitles
import Foundation
import Testing
@testable import AutoEditChapters

/// The episode summary: the feed-shaped chapter list, the inputs, the
/// grounding checks, the draft's retry and template fallback, and the labels. Synthetic
/// chapters and notes; a fake language model (no network, no model).
struct EpisodeSummaryTests {
    let chapters = [
        EpisodeSummaryChapter(start: 0, title: "Intro"),
        EpisodeSummaryChapter(start: 391, title: "Vandalizing Wikipedia", url: "https://news.example.org/wiki-agents"),
        EpisodeSummaryChapter(start: 714, title: "More Chrome Bug Fun", url: "https://browser.example.com/stable?a=1&b=2"),
        EpisodeSummaryChapter(start: 1024, title: "Mimic Systems", url: "https://retro.example.net/mimic"),
        EpisodeSummaryChapter(start: 1202, title: "Sound Experience"),
    ]

    // MARK: Chapter list

    @Test func chapterListHasTheFeedsShape() {
        #expect(EpisodeSummaryHTML.chapterList(chapters) == """
            <ul> <li>0:00 - Intro</li> \
            <li>6:31 - <a href="https://news.example.org/wiki-agents" target="_blank" rel="noopener">Vandalizing Wikipedia</a></li> \
            <li>11:54 - <a href="https://browser.example.com/stable?a=1&b=2" target="_blank" rel="noopener">More Chrome Bug Fun</a></li> \
            <li>17:04 - <a href="https://retro.example.net/mimic" target="_blank" rel="noopener">Mimic Systems</a></li> \
            <li>20:02 - Sound Experience</li> </ul>
            """)
    }

    @Test func chapterListAddsIntroAndUsesHoursPastAnHour() {
        let list = EpisodeSummaryHTML.chapterList([
            EpisodeSummaryChapter(start: 3725.9, title: "Late One"),
            EpisodeSummaryChapter(start: 65, title: "D&D <Starter>", url: " https://a.example/x y "),
        ])
        #expect(list == """
            <ul> <li>0:00 - Intro</li> \
            <li>1:05 - <a href="https://a.example/x%20y" target="_blank" rel="noopener">D&D &lt;Starter&gt;</a></li> \
            <li>1:02:05 - Late One</li> </ul>
            """)
        #expect(EpisodeSummaryHTML.chapterList([EpisodeSummaryChapter(start: 0.4, title: "")]) == "<ul> <li>0:00 - Intro</li> </ul>")
    }

    @Test func publishedListsRoundTripExactly() {
        // the feed wraps tags ("href= ") and keeps & as typed
        let published = """
            <ul> <li>0:00 - Introduction</li> <li>13:57 - <a href="https://support.example.com/en-us/149555" target="_blank" rel="noopener">Applied Fix Stomping</a></li> <li>25:45 - <a href= "https://tiny.example.com/?lat=39.4&lng=-0.3" target="_blank" rel="noopener">Tiny Valencia</a></li> <li>28:40 - Madeleine Albright & Colin Powell</li> </ul>
            """
        let parsed = EpisodeSummaryHTML.chapters(in: "<p>x</p> " + published)
        #expect(parsed.map(\.title) == ["Introduction", "Applied Fix Stomping", "Tiny Valencia", "Madeleine Albright & Colin Powell"])
        #expect(parsed[2].url == "https://tiny.example.com/?lat=39.4&lng=-0.3")
        #expect(EpisodeSummaryHTML.normalized(EpisodeSummaryHTML.chapterList(parsed)) == EpisodeSummaryHTML.normalized(published))
    }

    @Test func updateChapterListKeepsTheParagraph() {
        let old = "<p>Eric sails and Jon paints. Wiki (agents?) and Chrome.</p> <ul> <li>0:00 - Intro</li> <li>6:00 - Old</li> </ul>"
        let updated = EpisodeSummaryHTML.replacingChapterList(in: old, with: chapters)
        #expect(updated.hasPrefix("<p>Eric sails and Jon paints. Wiki (agents?) and Chrome.</p> <ul> <li>0:00 - Intro</li> <li>6:31 - "))
        #expect(!updated.contains("Old"))
        #expect(EpisodeSummaryHTML.paragraph(in: updated) == "Eric sails and Jon paints. Wiki (agents?) and Chrome.")
        // plain text gets a paragraph; an empty summary is just the list
        #expect(EpisodeSummaryHTML.replacingChapterList(in: "Just text.", with: chapters).hasPrefix("<p>Just text.</p> <ul> "))
        #expect(EpisodeSummaryHTML.replacingChapterList(in: "", with: chapters) == EpisodeSummaryHTML.chapterList(chapters))
    }

    // MARK: Inputs

    static let notesText = """
        Intro
        ## This week
        Eric took the train to Seattle and Jon repainted the porch.

        Security
        ## Agents edit wiki pages
        Rogue agents vandalise articles. [Story](https://news.example.org/wiki-agents)

        ## Browser patch
        Another serious bug. [Release](https://browser.example.com/stable?a=1&b=2)

        Eric Fun
        ## Mimic hardware ads
        Odd 80s ads. [Mimic](https://retro.example.net/mimic)

        Jon Fun
        ## Tall ship
        A schooner. [Ship](https://ship.example.org/ship)
        """

    func transcript() -> ChapterTranscript {
        func phrase(_ text: String, _ start: Double) -> ChapterTranscript.Phrase {
            .init(words: text.split(separator: " ").enumerated().map { i, w in
                .init(text: " " + w, start: start + Double(i) * 0.3, end: start + Double(i) * 0.3 + 0.25)
            })
        }
        return ChapterTranscript(audioSHA256: "t", duration: 1300, recognizer: "test", locale: "en-US", phrases: [
            phrase("hello there how is the week going", 1),
            phrase("so agents are editing wikipedia pages on their own", 392),
            phrase("chrome has another serious bug patch now", 715),
            phrase("these mimic ads for hardware that never existed", 1025),
            phrase("the schooner adventuress sails the sound", 1203),
        ])
    }

    @Test func inputsUseNotesArticlesAndWhatIsSaid() {
        let notes = EpisodeNotes.parse(markdown: Self.notesText, fileName: "notes.md", sha256: "n")
        var articles = ChapterTitleArticles()
        articles.titles["https://news.example.org/wiki-agents"] = "Rogue agents behind Wikipedia edits"
        articles.descriptions["https://news.example.org/wiki-agents"] = "Agents made edits."
        let funIDs = notes.topics.filter { ($0.segment ?? "").contains("Fun") }.map(\.id)
        let ids: [UUID?] = [nil, notes.topics[1].id, notes.topics[2].id, funIDs.first, funIDs.last]
        let inputs = EpisodeSummaryInputs.make(chapters: chapters, notes: notes, chapterTopics: ids, articles: articles,
                                               transcript: transcript(), transcriptSource: "editor")
        #expect(inputs.hostsNote?.contains("Seattle") == true)
        #expect(inputs.topics.map(\.chapterTitle) == ["Vandalizing Wikipedia", "More Chrome Bug Fun", "Mimic Systems", "Sound Experience"])
        #expect(inputs.topics.map(\.forFun) == [false, false, true, true])
        #expect(inputs.topics[0].articleTitle == "Rogue agents behind Wikipedia edits")
        #expect(inputs.topics[0].notesHeading == "Agents edit wiki pages")
        #expect(inputs.topics[1].said?.hasPrefix("chrome has another") == true)
        #expect(inputs.transcriptSource == "editor")
    }

    @Test func withoutNotesTheLastTwoOfFourAreForFun() {
        let inputs = EpisodeSummaryInputs.make(chapters: chapters)
        #expect(inputs.hostsNote == nil)
        #expect(inputs.topics.map(\.forFun) == [false, false, true, true])
        #expect(inputs.topics.allSatisfy { $0.said == nil && $0.articleTitle == nil })
        #expect(!inputs.examples.isEmpty)
        #expect(EpisodeSummaryStyle.library.allSatisfy { !(465...468).contains($0.episode) }, "held-out episodes are never examples")
        #expect(!EpisodeSummaryStyle.examples(count: 6, excluding: [464]).contains(EpisodeSummaryStyle.library[0].topics))
    }

    @Test func sentenceCaseLowersOnlyWordsTheEpisodeWritesInLowercase() {
        let evidence = EpisodeSummaryInputs.CasingEvidence([
            "we use chrome at work. Chrome has a bug, and the Chrome team fixed the bug.", "Patch now.\nBug fixes ship",
            "a big patch", "ios p-256 nasa zebra",
        ])
        // "Chrome" is capitalized mid-sentence, while "Bug" is capitalized only at a line start.
        #expect(evidence.sentenceCase("Chrome Bug Fixes") == "Chrome bug fixes")
        #expect(evidence.sentenceCase("(Big) Patch!") == "(big) patch!")
        #expect(evidence.sentenceCase("iOS P-256 NASA Quokka Zebra") == "iOS P-256 NASA Quokka zebra")
        #expect(EpisodeSummaryInputs.CasingEvidence([]).sentenceCase("Form Data") == "Form Data")
    }

    @Test func sentenceCaseKeysCapitalsByWordAndSplitsOnAnyWhitespace() {
        let evidence = EpisodeSummaryInputs.CasingEvidence([
            "we use chrome at work", "the new CHROME build ships\u{00A0}fixes", "a\u{00A0}big\tpatch",
        ])
        // "CHROME" mid-sentence protects "Chrome", though "chrome" is also written in lowercase.
        #expect(evidence.sentenceCase("Chrome Fixes") == "Chrome fixes")
        // A tab and a non-breaking space separate words and are kept in the title.
        #expect(evidence.sentenceCase("Big\tPatch\u{00A0}Ships") == "big\tpatch\u{00A0}ships")
        #expect(evidence.sentenceCase(" Big  Patch ") == " big  patch ")
    }

    @Test(arguments: ["We interviewed Dr. Fox about a fox.", "We asked Prof. Fox about a fox.",
                      "We wrote to J. Fox about a fox.", "The speakers, e.g. Fox, each presented a story about a fox."])
    func templateKeepsNamesCapitalizedAfterAbbreviations(_ body: String) {
        let notes = EpisodeNotes(fileName: "notes.txt", sha256: "n", sourceFormat: .text, topics: [
            .init(heading: "Interview", body: body),
        ])
        let inputs = EpisodeSummaryInputs.make(chapters: [.init(start: 100, title: "Fox")], notes: notes)
        #expect(EpisodeSummaryDrafter.template(inputs) == EpisodeSummaryDrafter.hostsPlaceholder + " This week: Fox.")
    }

    @Test(arguments: ["•", "— •"])
    func templateLowercasesWordsCapitalizedOnlyAfterLeadingPunctuation(_ marker: String) {
        let notes = EpisodeNotes(fileName: "notes.txt", sha256: "n", sourceFormat: .text, topics: [
            .init(heading: "Roof repair", body: "\(marker) Patch the roof. \(marker) Seal it with a patch and a seal."),
        ])
        let inputs = EpisodeSummaryInputs.make(chapters: [.init(start: 100, title: "Patch Seal")], notes: notes)
        #expect(EpisodeSummaryDrafter.template(inputs) == EpisodeSummaryDrafter.hostsPlaceholder + " This week: patch seal.")
    }

    @Test func templateTopicsAreInSentenceCase() {
        func phrase(_ text: String, _ start: Double) -> ChapterTranscript.Phrase {
            .init(words: text.split(separator: " ").enumerated().map { i, w in
                .init(text: " " + w, start: start + Double(i) * 0.3, end: start + Double(i) * 0.3 + 0.25)
            })
        }
        let chapters = [EpisodeSummaryChapter(start: 0, title: "Intro"), EpisodeSummaryChapter(start: 100, title: "Form Data Collection"),
                        EpisodeSummaryChapter(start: 200, title: "Chrome P-256 Certificates"), EpisodeSummaryChapter(start: 300, title: "NemesIIS Attack"),
                        EpisodeSummaryChapter(start: 400, title: "Space Thrusters Return"), EpisodeSummaryChapter(start: 500, title: "Roman's View")]
        let transcript = ChapterTranscript(audioSHA256: "t", duration: 600, recognizer: "test", locale: "en-US", phrases: [
            phrase("sites collect form data before you submit and that data collection is quiet", 101),
            phrase("Chrome will trust these certificates soon", 201),
            phrase("the module is loaded in IIS", 301),
            phrase("the probe fires its engines again", 401),
            phrase("the view from a Roman fort on the wall suggests how they survived the attack", 501),
        ])
        let inputs = EpisodeSummaryInputs.make(chapters: chapters, transcript: transcript)
        #expect(inputs.topics.map { $0.proseTitle } == ["form data collection", "Chrome P-256 certificates", "NemesIIS attack",
                                                      "Space Thrusters Return", "Roman's view"])
        #expect(inputs.topics.map { $0.chapterTitle } == ["Form Data Collection", "Chrome P-256 Certificates", "NemesIIS Attack",
                                                        "Space Thrusters Return", "Roman's View"])
        #expect(EpisodeSummaryDrafter.template(inputs) == EpisodeSummaryDrafter.hostsPlaceholder
                + " This week: form data collection, Chrome P-256 certificates and NemesIIS attack. For fun: Space Thrusters Return and Roman's view.")
        #expect(EpisodeSummaryHTML.chapterList(inputs.chapters).contains("<li>1:40 - Form Data Collection</li>"), "the list keeps the titles")
        #expect(EpisodeSummaryHTML.chapterList(inputs.chapters) == EpisodeSummaryHTML.chapterList(chapters))
    }

    @Test func notesEvidenceIsEveryTopicsTextIncludingTheIntro() {
        let notes = EpisodeNotes.parse(markdown: Self.notesText, fileName: "notes.md", sha256: "n")
        let chapters = [EpisodeSummaryChapter(start: 0, title: "Intro"), EpisodeSummaryChapter(start: 100, title: "Repainted Porch"),
                        EpisodeSummaryChapter(start: 200, title: "Serious Bug"), EpisodeSummaryChapter(start: 300, title: "Seattle Train")]
        let inputs = EpisodeSummaryInputs.make(chapters: chapters, notes: notes)
        // Without a transcript no chapter is matched to a notes topic, and every topic's text is still evidence.
        #expect(inputs.topics.allSatisfy { $0.notesHeading == nil })
        #expect(inputs.topics.map { $0.proseTitle } == ["repainted porch", "serious bug", "Seattle train"])
        #expect(EpisodeSummaryDrafter.template(inputs) == EpisodeSummaryDrafter.hostsPlaceholder
                + " This week: repainted porch, serious bug and Seattle train.")
    }

    @Test func withoutNotesOrTranscriptTheTemplateUsesTheTitlesAsWritten() {
        let inputs = EpisodeSummaryInputs.make(chapters: chapters)
        #expect(inputs.topics.allSatisfy { $0.proseTitle == nil })
        #expect(EpisodeSummaryDrafter.template(inputs) == EpisodeSummaryDrafter.hostsPlaceholder
                + " This week: Vandalizing Wikipedia and More Chrome Bug Fun. For fun: Mimic Systems and Sound Experience.")
    }

    @Test func inputsSavedWithoutProseTitleDecode() throws {
        let json = """
            {"chapters":[{"start":0,"title":"Intro"},{"start":391,"title":"Vandalizing Wikipedia"}],
             "topics":[{"chapterTitle":"Vandalizing Wikipedia","start":391,"forFun":false}],"examples":[]}
            """
        let old = try JSONDecoder().decode(EpisodeSummaryInputs.self, from: Data(json.utf8))
        #expect(old.topics.map { $0.proseTitle } == [nil])
        #expect(EpisodeSummaryDrafter.template(old) == EpisodeSummaryDrafter.hostsPlaceholder + " This week: Vandalizing Wikipedia.")
        // A filled-in prose title survives a round trip.
        let made = EpisodeSummaryInputs.make(chapters: chapters, transcript: transcript())
        #expect(made.topics.allSatisfy { $0.proseTitle != nil })
        #expect(try JSONDecoder().decode(EpisodeSummaryInputs.self, from: JSONEncoder().encode(made)) == made)
    }

    // MARK: Grounding

    @Test func namesMustBeInTheInputs() {
        let sources = ["Vandalizing Wikipedia", "More Chrome Bug Fun", "Rogue agents behind Wikipedia edits", "Mimic Systems"]
        #expect(EpisodeSummaryGrounding.ungrounded("Agents vandalize Wikipedia and Chrome needs a patch. For fun, Mimic ads.", sources: sources).isEmpty)
        #expect(EpisodeSummaryGrounding.ungrounded("Wikipedia agents strike, and Microsoft patches 42 bugs in iOS.", sources: sources)
                == ["Microsoft", "42", "iOS"])
        #expect(EpisodeSummaryGrounding.mentionsHosts("Eric reads."))
        #expect(!EpisodeSummaryGrounding.mentionsHosts("Jonathan the tortoise."))
        #expect(EpisodeSummaryGrounding.repeatsItself("Wendy's emo album drops, DNS brings doom. For fun Wendy's emo album drops."))
        #expect(!EpisodeSummaryGrounding.repeatsItself(Self.good))
    }

    @Test func coverageCountsTopicsMentioned() {
        let topics = EpisodeSummaryInputs.make(chapters: chapters).topics
        #expect(EpisodeSummaryGrounding.coverage("Wikipedia gets vandalized and Chrome has a bug.", topics: topics) == [true, true, false, false])
    }

    // MARK: Drafting

    actor Calls {
        var requests: [EpisodeSummaryDrafter.Request] = []
        func add(_ r: EpisodeSummaryDrafter.Request) -> Int { requests.append(r); return requests.count }
    }

    static let good = "Agents keep vandalizing Wikipedia (really?), and Chrome has yet another bug worth a quick patch. For fun, Mimic Systems ads for hardware that never was, and the Sound Experience."

    @Test(.timeLimit(.minutes(1))) func goodDraftGetsTheHostsPlaceholder() async {
        let calls = Calls()
        let draft = await EpisodeSummaryDrafter.draft(EpisodeSummaryInputs.make(chapters: chapters), generate: { r in
            _ = await calls.add(r); return "Paragraph: \"" + Self.good + "\""
        })
        #expect(draft.source == .model)
        #expect(draft.paragraph == EpisodeSummaryDrafter.hostsPlaceholder + " " + Self.good)
        #expect(draft.hasHostsPlaceholder && EpisodeSummaryDrafter.hasPlaceholder(draft.html))
        #expect(draft.html.hasPrefix("<p>Eric [what Eric is up to] and Jon [what Jon is up to]. Agents"))
        #expect(draft.html.hasSuffix("<li>20:02 - Sound Experience</li> </ul>"))
        let requests = await calls.requests
        #expect(requests.count == 1)
        #expect(requests[0].instructions.contains("Don't mention Eric, Jon"))
        #expect(requests[0].prompt.contains("4. Chapter title: Sound Experience (for fun)"))
    }

    @Test(.timeLimit(.minutes(1))) func inventedNamesAreRetriedThenTemplated() async {
        let calls = Calls()
        let inputs = EpisodeSummaryInputs.make(chapters: chapters)
        let draft = await EpisodeSummaryDrafter.draft(inputs, generate: { r in
            _ = await calls.add(r)
            return "Microsoft says Wikipedia, Chrome, Mimic Systems and Sound Experience are fine."
        })
        #expect(draft.source == .template)
        #expect(draft.attempts.count == 2)
        #expect(draft.attempts[0].problems.contains { $0.contains("\"Microsoft\"") })
        #expect(await calls.requests[1].prompt.contains("A first draft went wrong"))
        #expect(draft.paragraph == EpisodeSummaryDrafter.hostsPlaceholder
                + " This week: Vandalizing Wikipedia and More Chrome Bug Fun. For fun: Mimic Systems and Sound Experience.")
    }

    @Test(.timeLimit(.minutes(1))) func retryCanFixADraft() async {
        let calls = Calls()
        let draft = await EpisodeSummaryDrafter.draft(EpisodeSummaryInputs.make(chapters: chapters), generate: { r in
            await calls.add(r) == 1 ? "Eric and Jon talk Wikipedia, Chrome, Mimic Systems and the Sound Experience, as Eric reads." : Self.good
        })
        #expect(draft.source == .model)
        #expect(draft.attempts.count == 2)
        #expect(draft.attempts[0].problems.contains { $0.contains("Eric or Jon") })
    }

    @Test(.timeLimit(.minutes(1))) func hostsNoteLetsTheModelWriteTheHostsLine() async {
        var inputs = EpisodeSummaryInputs.make(chapters: chapters)
        inputs.hostsNote = "Eric took the train to Seattle and Jon repainted the porch."
        let text = "Eric rides to Seattle and Jon paints a porch. " + Self.good
        let draft = await EpisodeSummaryDrafter.draft(inputs, generate: { _ in text })
        #expect(draft.source == .model && !draft.hasHostsPlaceholder)
        #expect(draft.paragraph == text)
    }

    @Test(.timeLimit(.minutes(1))) func modelErrorsAndNoModelUseTheTemplate() async {
        struct Down: Error {}
        let inputs = EpisodeSummaryInputs.make(chapters: chapters)
        let failed = await EpisodeSummaryDrafter.draft(inputs, generate: { _ in throw Down() })
        #expect(failed.source == .template && failed.attempts.isEmpty)
        let none = await EpisodeSummaryDrafter.draft(inputs, generate: nil)
        #expect(none.source == .template && none.note == "no language model")
        #expect(none.chapterList == EpisodeSummaryHTML.chapterList(chapters))
    }

    // MARK: Labels

    @Test(.timeLimit(.minutes(1))) func labelsRecordDraftUseEditsAndSave() async throws {
        let inputs = EpisodeSummaryInputs.make(chapters: chapters)
        let draft = await EpisodeSummaryDrafter.draft(inputs, generate: nil)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("summary-labels-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var log = EpisodeSummaryLabelLog(app: "test", audioSHA256: String(repeating: "ab", count: 32), audioName: "ep.mp3")
        let id = log.shown(draft, inputs: inputs, summaryBefore: "")
        #expect(log.entries[0].outcome == "shown")
        log.used(id, summary: draft.html)
        #expect(log.entries[0].outcome == "used")
        let edited = draft.html.replacingOccurrences(of: "[what Eric is up to]", with: "sails")
        log.summaryChanged(to: edited)
        log.saved(summary: edited)
        #expect(log.entries[0].outcome == "used_edited")
        #expect(log.entries[0].savedSummary == edited)
        try log.save(in: dir)
        let back = EpisodeSummaryLabelLog.load(app: "test", audioSHA256: log.audioSHA256, audioName: "ep.mp3", in: dir)
        // (dates round to the second in the file)
        #expect(back.entries.map(\.id) == log.entries.map(\.id))
        #expect(back.entries[0].inputs == inputs && back.entries[0].draft == draft)
        #expect(back.entries[0].outcome == "used_edited" && back.entries[0].savedSummary == edited)
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent(EpisodeSummaryLabelLog.fileName(audioSHA256: log.audioSHA256)))) as? [String: Any]
        #expect(json?["format"] as? String == "autoedit-summary-labels")
    }
}
