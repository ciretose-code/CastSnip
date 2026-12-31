import AutoEditKit
import AutoEditTitles
import Foundation
import NaturalLanguage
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

    @Test(arguments: [1, 2]) func introTextIsWhatIsSaidBeforeTheFirstTopic(_ wordsPerRun: Int) {
        let inputs = EpisodeSummaryInputs.make(chapters: chapters, transcript: transcript())
        #expect(inputs.topics.first?.start == 391)
        #expect(inputs.introText(transcript()) == "hello there how is the week going")
        #expect(inputs.introText(nil) == nil)
        #expect(EpisodeSummaryInputs.make(chapters: [chapters[0]]).introText(transcript()) == nil, "no topic ends the intro")
        #expect(EpisodeSummaryInputs.make(chapters: [.init(start: 0, title: "Mimic Systems")]).introText(transcript()) == nil,
                "a topic at 0:00 leaves no intro")

        let count = EpisodeSummaryInputs.introWords / wordsPerRun + 50
        let long = ChapterTranscript(audioSHA256: "t", duration: 1300, recognizer: "test", locale: "en-US", phrases: [
            .init(words: (0..<count).map { i in
                .init(text: (0..<wordsPerRun).map { " w\(i * wordsPerRun + $0)" }.joined(),
                      start: Double(i) * 0.3, end: Double(i) * 0.3 + 0.25)
            }),
        ])
        let (runs, _) = ChapterTitleOptions.words(in: long, from: 0, to: 391)
        #expect(runs.count == count, "all of it is before the first topic")
        let spoken = ChapterText.join(runs.map { $0.text })
        #expect(EpisodeSummaryGrounding.wordCount(spoken) > EpisodeSummaryInputs.introWords)
        #expect(inputs.introText(long) == (0..<900).map { "w\($0)" }.joined(separator: " "))
    }

    @Test func hostNamesOneLetterOffAreSpelledAsConfigured() {
        let said = "They said In spring we met Lyn and Lyn's sister Linda in the rain, and Ada waved."
        // "In" is capitalized mid-sentence and also one letter off "Lin".
        #expect(Set(EpisodeSummaryGrounding.entities(in: said)).isSuperset(of: ["In", "Lyn", "Linda"]))
        #expect(EpisodeSummaryInputs.spellingHosts(["Ada", "Lin"], in: said)
                == "They said In spring we met Lin and Lin's sister Linda in the rain, and Ada waved.")
        #expect(EpisodeSummaryInputs.spellingHosts([], in: said) == said)
        #expect(EpisodeSummaryGrounding.entities(in: "Then we asked AI twice.").contains("AI"))
        #expect(EpisodeSummaryInputs.spellingHosts(["Al"], in: "Then we asked AI twice.") == "Then we asked AI twice.")
        #expect(EpisodeSummaryGrounding.entities(in: "Then we met Den.").contains("Den"))
        #expect(EpisodeSummaryInputs.spellingHosts(["Dan", "Don"], in: "Then we met Den.") == "Then we met Den.", "as close to two hosts")

        // introText applies the repair
        let heard = ChapterTranscript(audioSHA256: "t", duration: 1300, recognizer: "test", locale: "en-US", phrases: [
            .init(words: [.init(text: " then", start: 1, end: 1.2), .init(text: " Lyn", start: 1.3, end: 1.5), .init(text: " sails", start: 1.6, end: 1.8)]),
        ])
        #expect(EpisodeSummaryGrounding.entities(in: "then Lyn sails").contains("Lyn"))
        #expect(EpisodeSummaryInputs.make(chapters: chapters, hosts: ["Lin"]).introText(heard) == "then Lin sails")
    }

    @Test(arguments: [
        ("Rose", "Rome", "We spent the weekend in Rome."),
        ("Dan", "Jan", "We plan to travel on Jan 12."),
    ]) func spellingHostsPreservesPlacesAndDates(host: String, entity: String, said: String) {
        #expect(EpisodeSummaryGrounding.entities(in: said).contains(entity))
        #expect(FlaggedWordDetector.levenshtein(host.lowercased(), entity.lowercased(), limit: 1) == 1)
        #expect(!ArticleTitleShortener.tokens(said).contains(entity.lowercased()))
        #expect(EpisodeSummaryInputs.spellingHosts([host], in: said) == said)
    }

    @Test func hyphenatedHostNamesAreRepairedAsAWhole() {
        let said = "Yesterday Ann-Marie finished the race."
        let host = "Anne-Marie"
        #expect(Set(EpisodeSummaryGrounding.entities(in: said)).isSuperset(of: ["Ann", "Marie"]))
        #expect(FlaggedWordDetector.levenshtein(host, "Ann-Marie", limit: 1) == 1)
        #expect(EpisodeSummaryInputs.spellingHosts([host], in: said) == "Yesterday Anne-Marie finished the race.")
        #expect(EpisodeSummaryInputs.spellingHosts(["Ada", "Anne"], in: said) == said, "do not repair part of the name")
        let lowercase = said + " The results say ann-marie."
        #expect(EpisodeSummaryInputs.spellingHosts([host], in: lowercase) == lowercase)
    }

    @Test func surnamesAreNeverRepaired() {
        let said = "I'm your host Ada Liu and this is the show."
        #expect(EpisodeSummaryGrounding.taggedNames(said).isSuperset(of: ["Ada", "Liu"]))
        #expect(FlaggedWordDetector.levenshtein("lin", "liu", limit: 1) == 1)
        #expect(EpisodeSummaryInputs.spellingHosts(["Ada", "Lin"], in: said) == said)
        // The first word of the same name is repaired.
        #expect(EpisodeSummaryInputs.spellingHosts(["Ida", "Lin"], in: said) == "I'm your host Ida Liu and this is the show.")

        // On its own the word is repaired; after the full name it is known to be a surname.
        let alone = "Then we met Liu in the rain."
        #expect(EpisodeSummaryInputs.spellingHosts(["Ada", "Lin"], in: alone) == "Then we met Lin in the rain.")
        #expect(EpisodeSummaryInputs.spellingHosts(["Ada", "Lin"], in: said + " " + alone) == said + " " + alone)
    }

    @Test(arguments: [
        ("Our host D'Andra went sailing.", "Our host D'Andre went sailing."),
        ("Our host D\u{2019}Andra went sailing.", "Our host D'Andre went sailing."),
        ("Our host D\u{2019}Andra\u{2019}s boat went sailing.", "Our host D'Andre\u{2019}s boat went sailing."),
    ]) func hostNamesWithAnApostropheAreRepairedAsAWhole(said: String, repaired: String) {
        #expect(EpisodeSummaryGrounding.taggedNames(said).contains("D'Andra"))
        #expect(FlaggedWordDetector.levenshtein("D'Andre", "D'Andra", limit: 1) == 1)
        #expect(EpisodeSummaryInputs.spellingHosts(["D'Andre"], in: said) == repaired)
        #expect(EpisodeSummaryInputs.spellingHosts(["D\u{2019}Andre"], in: said)
                == repaired.replacingOccurrences(of: "D'Andre", with: "D\u{2019}Andre"), "written as configured")
        #expect(EpisodeSummaryInputs.spellingHosts(["Andre"], in: said) == said, "do not repair part of the name")
        let correct = "Our host D\u{2019}Andre went sailing."
        #expect(EpisodeSummaryInputs.spellingHosts(["D'Andre"], in: correct) == correct, "the apostrophe's style is not a misspelling")
    }

    @Test(arguments: ["I'm your host", "Hello, I'm", "Hello, I\u{2019}m", "Hello, I am"])
    func anIntroducedHostIsRepairedDespiteTheLowercaseWord(_ opening: String) {
        let rest = " and we just passed the hundred-episode mark."
        let said = opening + " Mark" + rest
        #expect(EpisodeSummaryGrounding.taggedNames(said).contains("Mark"))
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = said
        let (tag, _) = tagger.tag(at: said.index(said.startIndex, offsetBy: opening.count + 1), unit: .word, scheme: .nameType)
        #expect(tag == .personalName)
        #expect(ArticleTitleShortener.tokens(said).contains("mark"))
        #expect(EpisodeSummaryInputs.spellingHosts(["Marc"], in: said) == opening + " Marc" + rest)

        // Anywhere else the lowercase word still leaves the name alone.
        let met = "Then we met Mark in the rain."
        #expect(EpisodeSummaryInputs.spellingHosts(["Marc"], in: met) == "Then we met Marc in the rain.")
        #expect(EpisodeSummaryInputs.spellingHosts(["Marc"], in: met + " We passed the mark.") == met + " We passed the mark.")
    }

    @Test(arguments: ["D'Andra", "D\u{2019}Andra"])
    func configuredHostNamesMatchIgnoringCaseAndApostropheStyle(_ name: String) {
        let said = "Our host \(name) went sailing."
        #expect(EpisodeSummaryInputs.spellingHosts(["D'Andre"], in: said) == "Our host D'Andre went sailing.",
                "the name is eligible for repair when only the nearby spelling is configured")
        #expect(EpisodeSummaryInputs.spellingHosts(["D'andra", "D'Andre"], in: said) == said)
    }

    @Test func surnameAfterPartiallyTaggedCompoundNameIsProtected() {
        let said = "We met ann-Marie Liu yesterday."
        #expect(personalNameSpans(in: said).contains("Marie Liu"), "only part of the compound first name is tagged")
        #expect(FlaggedWordDetector.levenshtein("lin", "liu", limit: 1) == 1)
        #expect(EpisodeSummaryInputs.spellingHosts(["Lin"], in: said) == said)
    }

    @Test func ordinaryWordMatchingHostDoesNotMakeFollowingNameASurname() {
        let said = "Will Mark be joining us? Hello, I'm Mark and we just passed the hundred-episode mark."
        let repaired = "Will Mark be joining us? Hello, I'm Marc and we just passed the hundred-episode mark."
        let names = personalNameSpans(in: said)
        #expect(!names.contains { $0.contains("Will") }, "the opening Will is a modal verb")
        #expect(EpisodeSummaryInputs.spellingHosts(["Marc"], in: said) == repaired,
                "the introduction is eligible for repair without the additional host")
        #expect(EpisodeSummaryInputs.spellingHosts(["Will", "Marc"], in: said) == repaired)
    }

    private func personalNameSpans(in text: String) -> [String] {
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        var names: [String] = []
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType,
                             options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, range in
            if tag == .personalName { names.append(String(text[range])) }
            return true
        }
        return names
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

    @Test func sentenceCaseLowersWordsTheEpisodeNeverCapitalizesOnTheirOwn() {
        let evidence = EpisodeSummaryInputs.CasingEvidence([
            "we use zentrix at work. Zentrix has a bug, and the Zentrix team fixed the bug.", "Patch now.\nBug fixes ship",
        ])
        // "Zentrix" is capitalized on its own mid-sentence. "Bug" and "Patch" are capitalized at line starts.
        #expect(evidence.sentenceCase("Zentrix Bug Fixes") == "Zentrix bug fixes")
        #expect(evidence.sentenceCase("(Big) Patch!") == "(big) patch!")
        #expect(evidence.sentenceCase("iOS P-256 NASA D Quokka Zebra") == "iOS P-256 NASA D quokka zebra")
        #expect(EpisodeSummaryInputs.CasingEvidence([]).sentenceCase("Form Data") == "form data")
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

    @Test func sentenceCaseEvidenceSplitsWordsOnTabsAndNonBreakingSpaces() {
        let evidence = EpisodeSummaryInputs.CasingEvidence(["we\tQuillo\u{00A0}today"])
        // A tab and a non-breaking space separate "Quillo" from the lowercase words around it, so it counts mid-sentence.
        #expect(evidence.sentenceCase("Quillo Report") == "Quillo report")
    }

    @Test func sentenceCaseCountsOnlyCapitalsOnTheirOwnMidSentence() {
        let evidence = EpisodeSummaryInputs.CasingEvidence([
            "they said the Northwind Space Agency would launch soon", "we switched to Quillo last week",
            "Note: Remote access stays off", "we sold the old kettle on eKettle for a song", "Capt. Hook steers the boat",
        ])
        // A multi-word name contributes no casing evidence.
        #expect(evidence.sentenceCase("Space Lasers") == "space lasers")
        // A lone capital between lowercase words counts.
        #expect(evidence.sentenceCase("Quillo Outage") == "Quillo outage")
        // A colon ends a sentence, so the capital after it is not mid-sentence.
        #expect(evidence.sentenceCase("Remote Access") == "remote access")
        // A capital anywhere in a word counts, keyed by the lowercased word.
        #expect(evidence.sentenceCase("Ekettle Sale") == "Ekettle sale")
        // A sentence-opening abbreviated title lets the following name count mid-sentence.
        #expect(evidence.sentenceCase("Hook Line") == "Hook line")
    }

    @Test(arguments: ["'", "’"])
    func sentenceCaseUsesWholePossessiveWords(_ apostrophe: String) {
        let evidence = EpisodeSummaryInputs.CasingEvidence([
            "we repaired Will\(apostrophe)s boat", "The deciding vote was the rep\(apostrophe)s. Remote ballots arrived later.",
        ])
        #expect(evidence.sentenceCase("Will It Float") == "will it float")
        #expect(evidence.sentenceCase("Remote Access") == "remote access")
    }

    // The title or initial opens the sentence. Mid-sentence it would form a run with the name.
    @Test(arguments: ["Dr. Fox spoke to us about a fox.", "Prof. Fox spoke to us about a fox.", "J. Fox spoke to us about a fox.",
                      "The speakers, e.g. Fox, each presented a story about a fox.",
                      "Capt. Fox spoke to us about a fox.", "Col. Fox spoke to us about a fox.", "Gen. Fox spoke to us about a fox.",
                      "Gov. Fox spoke to us about a fox.", "Lt. Fox spoke to us about a fox.", "Sen. Fox spoke to us about a fox.",
                      "Rep. Fox spoke to us about a fox.", "Sgt. Fox spoke to us about a fox."])
    func templateKeepsNamesCapitalizedAfterAbbreviations(_ body: String) {
        let notes = EpisodeNotes(fileName: "notes.txt", sha256: "n", sourceFormat: .text, topics: [
            .init(heading: "Interview", body: body),
        ])
        let inputs = EpisodeSummaryInputs.make(chapters: [.init(start: 100, title: "Fox")], notes: notes)
        #expect(EpisodeSummaryDrafter.template(inputs) == EpisodeSummaryDrafter.hostsPlaceholder(inputs.hosts) + " This week: Fox.")
    }

    @Test(arguments: ["•", "— •"])
    func templateLowercasesWordsCapitalizedOnlyAfterLeadingPunctuation(_ marker: String) {
        let notes = EpisodeNotes(fileName: "notes.txt", sha256: "n", sourceFormat: .text, topics: [
            .init(heading: "Roof repair", body: "\(marker) Patch the roof. \(marker) Seal it with a patch and a seal."),
        ])
        let inputs = EpisodeSummaryInputs.make(chapters: [.init(start: 100, title: "Patch Seal")], notes: notes)
        #expect(EpisodeSummaryDrafter.template(inputs) == EpisodeSummaryDrafter.hostsPlaceholder(inputs.hosts) + " This week: patch seal.")
    }

    @Test func templateTopicsAreInSentenceCase() {
        func phrase(_ text: String, _ start: Double) -> ChapterTranscript.Phrase {
            .init(words: text.split(separator: " ").enumerated().map { i, w in
                .init(text: " " + w, start: start + Double(i) * 0.3, end: start + Double(i) * 0.3 + 0.25)
            })
        }
        let chapters = [EpisodeSummaryChapter(start: 0, title: "Intro"), EpisodeSummaryChapter(start: 100, title: "Garden Hose Inventory"),
                        EpisodeSummaryChapter(start: 200, title: "Zentrix P-256 Keys"), EpisodeSummaryChapter(start: 300, title: "KelpOS Update"),
                        EpisodeSummaryChapter(start: 400, title: "Moon Lanterns Return"), EpisodeSummaryChapter(start: 500, title: "Tolvan's View")]
        let transcript = ChapterTranscript(audioSHA256: "t", duration: 600, recognizer: "test", locale: "en-US", phrases: [
            phrase("crews count every garden hose before spring and that inventory is slow", 101),
            phrase("then Zentrix will rotate these keys soon", 201),
            phrase("the update reaches every device tonight", 301),
            phrase("the lanterns are lit again", 401),
            phrase("the view from Tolvan's fort on the wall shows how they held out", 501),
        ])
        let inputs = EpisodeSummaryInputs.make(chapters: chapters, transcript: transcript)
        // "Moon" and "Return" never appear. "Tolvan's" appears on its own mid-sentence.
        #expect(inputs.topics.map { $0.proseTitle } == ["garden hose inventory", "Zentrix P-256 keys", "KelpOS update",
                                                      "moon lanterns return", "Tolvan's view"])
        #expect(inputs.topics.map { $0.chapterTitle } == ["Garden Hose Inventory", "Zentrix P-256 Keys", "KelpOS Update",
                                                        "Moon Lanterns Return", "Tolvan's View"])
        #expect(EpisodeSummaryDrafter.template(inputs) == EpisodeSummaryDrafter.hostsPlaceholder(inputs.hosts)
                + " This week: garden hose inventory, Zentrix P-256 keys and KelpOS update. For fun: moon lanterns return and Tolvan's view.")
        #expect(EpisodeSummaryHTML.chapterList(inputs.chapters).contains("<li>1:40 - Garden Hose Inventory</li>"), "the list keeps the titles")
        #expect(EpisodeSummaryHTML.chapterList(inputs.chapters) == EpisodeSummaryHTML.chapterList(chapters))
    }

    @Test func notesEvidenceIsEveryTopicsTextIncludingTheIntro() {
        let notes = EpisodeNotes.parse(markdown: """
            Intro
            ## This week
            One of us fired a pot in the Brindlecote kiln and the other mended a fence.

            Topics
            ## Kiln wiring
            The old kiln trips the breaker, so we asked Ossery about the wiring. [Story](https://kilns.example.org/wiring)
            """, fileName: "notes.md", sha256: "n")
        let chapters = [EpisodeSummaryChapter(start: 0, title: "Intro"), EpisodeSummaryChapter(start: 100, title: "Brindlecote Kiln"),
                        EpisodeSummaryChapter(start: 200, title: "Ossery Wiring"), EpisodeSummaryChapter(start: 300, title: "Mended Gate")]
        let inputs = EpisodeSummaryInputs.make(chapters: chapters, notes: notes)
        // Without a transcript no chapter is matched to a notes topic, and every topic's text is still evidence.
        #expect(notes.topics.map { $0.segment } == ["Intro", "Topics"])
        #expect(inputs.topics.allSatisfy { $0.notesHeading == nil })
        #expect(inputs.topics.map { $0.proseTitle } == ["Brindlecote kiln", "Ossery wiring", "mended gate"])
        #expect(EpisodeSummaryDrafter.template(inputs) == EpisodeSummaryDrafter.hostsPlaceholder(inputs.hosts)
                + " This week: Brindlecote kiln, Ossery wiring and mended gate.")
    }

    @Test func withoutNotesOrTranscriptTheTemplateUsesTheTitlesAsWritten() {
        let inputs = EpisodeSummaryInputs.make(chapters: chapters)
        #expect(inputs.topics.allSatisfy { $0.proseTitle == nil })
        #expect(EpisodeSummaryDrafter.template(inputs) == EpisodeSummaryDrafter.hostsPlaceholder(inputs.hosts)
                + " This week: Vandalizing Wikipedia and More Chrome Bug Fun. For fun: Mimic Systems and Sound Experience.")
    }

    @Test func whitespaceOnlyNotesGiveNoCasingEvidence() {
        let notes = EpisodeNotes(fileName: "notes.txt", sha256: "n", sourceFormat: .text, topics: [
            .init(heading: "Harbour lights", body: "   "), .init(heading: "Kettle repairs", body: "\t"),
            .init(heading: "Gate hinges", body: "\n"),
        ])
        let inputs = EpisodeSummaryInputs.make(chapters: chapters, notes: notes)
        // Bodies of only spaces, a tab or a newline are no text, so the titles keep their capitals.
        #expect(inputs.topics.allSatisfy { $0.proseTitle == nil })
        #expect(EpisodeSummaryDrafter.template(inputs) == EpisodeSummaryDrafter.hostsPlaceholder(inputs.hosts)
                + " This week: Vandalizing Wikipedia and More Chrome Bug Fun. For fun: Mimic Systems and Sound Experience.")
    }

    @Test func inputsSavedWithoutProseTitleDecode() throws {
        let json = """
            {"chapters":[{"start":0,"title":"Intro"},{"start":391,"title":"Vandalizing Wikipedia"}],
             "topics":[{"chapterTitle":"Vandalizing Wikipedia","start":391,"forFun":false}],"examples":[]}
            """
        let old = try JSONDecoder().decode(EpisodeSummaryInputs.self, from: Data(json.utf8))
        #expect(old.topics.map { $0.proseTitle } == [nil])
        #expect(EpisodeSummaryDrafter.template(old) == EpisodeSummaryDrafter.hostsPlaceholder(old.hosts) + " This week: Vandalizing Wikipedia.")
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
        #expect(EpisodeSummaryGrounding.mentionsHosts("Ada reads.", hosts: ["Ada", "Lin"]))
        #expect(!EpisodeSummaryGrounding.mentionsHosts("Adamant the tortoise.", hosts: ["Ada", "Lin"]))
        #expect(EpisodeSummaryGrounding.repeatsItself("Wendy's emo album drops, DNS brings doom. For fun Wendy's emo album drops."))
        #expect(!EpisodeSummaryGrounding.repeatsItself(Self.good))
    }

    @Test func coverageCountsTopicsMentioned() {
        let topics = EpisodeSummaryInputs.make(chapters: chapters).topics
        #expect(EpisodeSummaryGrounding.coverage("Wikipedia gets vandalized and Chrome has a bug.", topics: topics) == [true, true, false, false])
    }

    // MARK: Hosts

    @Test func hostsAreTheFirstWordOfEachAuthor() {
        #expect(EpisodeSummaryInputs.hosts(fromAuthors: "Ada Lovelace and Lin Chen") == ["Ada", "Lin"])
        #expect(EpisodeSummaryInputs.hosts(fromAuthors: "Ada Lovelace AND Lin Chen") == ["Ada", "Lin"])
        #expect(EpisodeSummaryInputs.hosts(fromAuthors: "Ada, Lin & Mei") == ["Ada", "Lin", "Mei"])
        #expect(EpisodeSummaryInputs.hosts(fromAuthors: "Ada Lovelace") == ["Ada"])
        #expect(EpisodeSummaryInputs.hosts(fromAuthors: "") == [])
        #expect(EpisodeSummaryInputs.hosts(fromAuthors: "  Ada   Lovelace ,, Lin  Chen  &  ") == ["Ada", "Lin"])
        #expect(EpisodeSummaryInputs.hosts(fromAuthors: "Andrew Lee and Sandy Ng") == ["Andrew", "Sandy"], "only the whole word and")
    }

    @Test func placeholderNamesEachHostAndIsFound() {
        let cases: [([String], String)] = [
            ([], "[what the hosts are up to]."),
            (["Ada"], "Ada [what Ada is up to]."),
            (["Ada", "Lin"], "Ada [what Ada is up to] and Lin [what Lin is up to]."),
            (["Ada", "Lin", "Mei"], "Ada [what Ada is up to], Lin [what Lin is up to] and Mei [what Mei is up to]."),
        ]
        for (hosts, expected) in cases {
            #expect(EpisodeSummaryDrafter.hostsPlaceholder(hosts) == expected)
            #expect(EpisodeSummaryDrafter.hasPlaceholder("<p>" + expected + " Agents.</p>"))
        }
        #expect(!EpisodeSummaryDrafter.hasPlaceholder("Ada sails and Lin paints. Agents."))
    }

    @Test func mentionsHostsMatchesWholeNamesInAnyCase() {
        #expect(EpisodeSummaryGrounding.mentionsHosts("then ada reads.", hosts: ["Ada", "Lin"]))
        #expect(EpisodeSummaryGrounding.mentionsHosts("LIN paints.", hosts: ["Ada", "Lin"]))
        #expect(!EpisodeSummaryGrounding.mentionsHosts("Adams reads about Linux.", hosts: ["Ada", "Lin"]))
        let punctuatedHosts = EpisodeSummaryInputs.hosts(fromAuthors: "A.J. Smith")
        #expect(EpisodeSummaryGrounding.mentionsHosts("A.J. reads.", hosts: punctuatedHosts))
        #expect(!EpisodeSummaryGrounding.mentionsHosts("A.J.Smith reads.", hosts: punctuatedHosts))
        #expect(!EpisodeSummaryGrounding.mentionsHosts("AXJX reads.", hosts: punctuatedHosts))
        #expect(!EpisodeSummaryGrounding.mentionsHosts("Ada reads.", hosts: []))
    }

    @Test func requestsNameTheConfiguredHostsOrSayTheHosts() {
        var inputs = EpisodeSummaryInputs.make(chapters: chapters, examples: [])
        let none = EpisodeSummaryDrafter.instructions(inputs)
        #expect(none.contains("security podcast. Write") && !none.contains("hosted by"))
        #expect(none.hasSuffix(" Don't mention the hosts: their line is added separately."))
        inputs.hosts = ["Ada", "Lin", "Mei"]
        let three = EpisodeSummaryDrafter.instructions(inputs)
        #expect(three.contains("security podcast hosted by Ada, Lin and Mei. Write"))
        #expect(three.hasSuffix(" Don't mention Ada, Lin, Mei or the hosts: their line is added separately."))
        inputs.hostsNote = "Took the train to the coast and repainted a porch."
        #expect(EpisodeSummaryDrafter.instructions(inputs).contains("about what Ada, Lin and Mei are up to,"))
        #expect(EpisodeSummaryDrafter.prompt(inputs).hasPrefix("The hosts' note (what Ada, Lin and Mei are up to): Took the train"))
        inputs.hosts = []
        #expect(EpisodeSummaryDrafter.prompt(inputs).hasPrefix("The hosts' note (what the hosts are up to): Took the train"))
        #expect(EpisodeSummaryDrafter.instructions(inputs).contains("about what the hosts are up to,"))
    }

    @Test func hostsNoteAllowsTheConfiguredNames() {
        var inputs = EpisodeSummaryInputs.make(chapters: chapters, hosts: ["Ada", "Lin"])
        inputs.hostsNote = "Took the train to the coast and repainted a porch."
        let answer = "A train trip for Ada and a porch for Lin. " + Self.good
        #expect(EpisodeSummaryDrafter.check(answer, inputs: inputs).isEmpty)
        inputs.hosts = []
        #expect(EpisodeSummaryDrafter.check(answer, inputs: inputs).contains { $0.contains("\"Ada\"") && $0.contains("\"Lin\"") })
    }

    @Test func inputsSavedWithoutHostsStillDecode() throws {
        let old = #"{"episodeTitle":"Old","chapters":[{"start":0,"title":"Intro"}],"topics":[],"examples":["x"]}"#
        let decoded = try JSONDecoder().decode(EpisodeSummaryInputs.self, from: Data(old.utf8))
        #expect(decoded.hosts == [])
        #expect(decoded.episodeTitle == "Old" && decoded.chapters.count == 1 && decoded.examples == ["x"])
        let named = EpisodeSummaryInputs(chapters: [], topics: [], examples: [], hosts: ["Ada", "Lin"])
        #expect(try JSONDecoder().decode(EpisodeSummaryInputs.self, from: JSONEncoder().encode(named)) == named)
    }

    /// With the two names that were built in, the model gets exactly the requests it got before.
    @Test func builtInHostNamesReproduceTodaysRequests() {
        var inputs = EpisodeSummaryInputs(chapters: [EpisodeSummaryChapter(start: 60, title: "Solar Lamps")],
                                          topics: [.init(chapterTitle: "Solar Lamps", start: 60)], examples: [], hosts: ["Eric", "Jon"])
        let body = """
            You write the episode description for a casual tech and security podcast hosted by Eric and Jon. \
            Write one short paragraph of 2 to 4 sentences, 35 to 60 words in all, in the show's style: casual and wry, \
            with the odd aside, question mark or parenthetical. Give each topic one short clause, in order: the security \
            topics first, then the topics marked "for fun" together in the last sentence, which starts "For fun". \
            Name each topic by its subject (a company, product or thing from its information). Mention every topic, and only the listed \
            topics. Use only facts and names (people, companies, products, places, numbers) given in the topic information; \
            don't add any. Don't use the chapter titles' wordplay as facts. Plain text only: no heading, list, links, \
            markdown or quotes around the answer.
            """
        let topics = "Topics in this episode, in order:\n1. Chapter title: Solar Lamps\n\nWrite the paragraph."
        #expect(EpisodeSummaryDrafter.instructions(inputs) == body + " Don't mention Eric, Jon or the hosts: their line is added separately.")
        #expect(EpisodeSummaryDrafter.prompt(inputs) == topics)
        #expect(EpisodeSummaryDrafter.hostsPlaceholder(inputs.hosts) == "Eric [what Eric is up to] and Jon [what Jon is up to].")
        #expect(EpisodeSummaryDrafter.check("Eric reads.", inputs: inputs).contains("it mentions Eric or Jon; leave the hosts out"))
        inputs.hostsNote = "Both went sailing on the weekend."
        #expect(EpisodeSummaryDrafter.instructions(inputs)
                == body + " Open with one short sentence about what Eric and Jon are up to, using only what the hosts' note says.")
        #expect(EpisodeSummaryDrafter.prompt(inputs) == "The hosts' note (what Eric and Jon are up to): Both went sailing on the weekend.\n\n" + topics)
    }

    // MARK: Drafting

    actor Calls {
        var requests: [EpisodeSummaryDrafter.Request] = []
        func add(_ r: EpisodeSummaryDrafter.Request) -> Int { requests.append(r); return requests.count }
    }

    static let good = "Agents keep vandalizing Wikipedia (really?), and Chrome has yet another bug worth a quick patch. For fun, Mimic Systems ads for hardware that never was, and the Sound Experience."

    @Test(.timeLimit(.minutes(1))) func goodDraftGetsTheHostsPlaceholder() async {
        let calls = Calls()
        let draft = await EpisodeSummaryDrafter.draft(EpisodeSummaryInputs.make(chapters: chapters, hosts: ["Ada", "Lin"]), generate: { r in
            _ = await calls.add(r); return "Paragraph: \"" + Self.good + "\""
        })
        #expect(draft.source == .model)
        #expect(draft.paragraph == EpisodeSummaryDrafter.hostsPlaceholder(["Ada", "Lin"]) + " " + Self.good)
        #expect(draft.hasHostsPlaceholder && EpisodeSummaryDrafter.hasPlaceholder(draft.html))
        #expect(draft.html.hasPrefix("<p>Ada [what Ada is up to] and Lin [what Lin is up to]. Agents"))
        #expect(draft.html.hasSuffix("<li>20:02 - Sound Experience</li> </ul>"))
        let requests = await calls.requests
        #expect(requests.count == 1)
        #expect(requests[0].instructions.contains("Don't mention Ada, Lin or the hosts"))
        #expect(requests[0].instructions.contains("security podcast hosted by Ada and Lin. Write"))
        #expect(requests[0].prompt.contains("4. Chapter title: Sound Experience (for fun)"))
    }

    @Test(.timeLimit(.minutes(1))) func summaryWaitsForAnActiveChapterModelSession() async throws {
        let calls = Calls()
        let held = Calls()
        let started = Calls()
        let inputs = EpisodeSummaryInputs.make(chapters: [.init(start: 0, title: "Intro"), .init(start: 10, title: "Solar Panels")])
        try #require(!inputs.topics.isEmpty)
        let marker = EpisodeSummaryDrafter.Request(instructions: "", prompt: "", seed: nil)
        let holder = Task {
            try await ChapterTitleModelGate.shared.withSession {
                _ = await held.add(marker)
                try await Task.sleep(for: .seconds(20))
            }
        }
        defer { holder.cancel() }
        for _ in 0..<250 {
            if await held.requests.count == 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(await held.requests.count == 1)
        let summary = Task {
            _ = await started.add(marker)
            return await EpisodeSummaryDrafter.draft(inputs, generate: { request in
                _ = await calls.add(request)
                return "Solar panels generate power for the coast, and the hosts discuss how the panels could be installed."
            })
        }
        defer { summary.cancel() }
        for _ in 0..<250 {
            if await started.requests.count == 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(await started.requests.count == 1)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await calls.requests.isEmpty)
        holder.cancel()
        _ = await summary.value
        #expect(await calls.requests.count > 0)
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
        #expect(draft.paragraph == EpisodeSummaryDrafter.hostsPlaceholder([])
                + " This week: Vandalizing Wikipedia and More Chrome Bug Fun. For fun: Mimic Systems and Sound Experience.")
    }

    @Test(.timeLimit(.minutes(1))) func retryCanFixADraft() async {
        let calls = Calls()
        let draft = await EpisodeSummaryDrafter.draft(EpisodeSummaryInputs.make(chapters: chapters, hosts: ["Ada", "Lin"]), generate: { r in
            await calls.add(r) == 1 ? "Ada and Lin talk Wikipedia, Chrome, Mimic Systems and the Sound Experience, as Ada reads." : Self.good
        })
        #expect(draft.source == .model)
        #expect(draft.attempts.count == 2)
        #expect(draft.attempts[0].problems.contains { $0.contains("it mentions Ada or Lin; leave the hosts out") })
    }

    static let intro = "so Ada took the train to the coast and Lin repainted the porch"
    static let line = "Ada rides a train to the coast and Lin paints a porch."

    @Test(.timeLimit(.minutes(1))) func hostsLineIsItsOwnRequestFromTheIntro() async {
        let calls = Calls()
        let inputs = EpisodeSummaryInputs.make(chapters: chapters, hosts: ["Ada", "Lin", "Mei"])
        let draft = await EpisodeSummaryDrafter.draft(inputs, intro: Self.intro, generate: { r in
            await calls.add(r) == 1 ? String(Self.line.dropLast()) : Self.good
        })
        #expect(draft.source == .model && !draft.hasHostsPlaceholder)
        #expect(draft.paragraph == Self.line + " " + Self.good)
        let requests = await calls.requests
        #expect(requests.count == 2)
        #expect(requests.first?.prompt == "Said in the intro: \"\(Self.intro)\"\n\nWrite the sentence.")
        #expect(requests.first?.instructions.contains("what Ada and Lin are up to") == true, "only the hosts the intro names")
        // the topics request is the one made without an intro
        #expect(requests.last == .init(instructions: EpisodeSummaryDrafter.instructions(inputs),
                                       prompt: EpisodeSummaryDrafter.prompt(inputs), seed: nil))
    }

    @Test(.timeLimit(.minutes(1))) func hostsNoteIsUsedForTheHostsLineOnly() async {
        let calls = Calls()
        var inputs = EpisodeSummaryInputs.make(chapters: chapters, hosts: ["Ada", "Lin"])
        let withoutNote = EpisodeSummaryDrafter.prompt(inputs)
        inputs.hostsNote = "Ada took the train to the coast and Lin repainted the porch."
        #expect(EpisodeSummaryDrafter.prompt(inputs) != withoutNote)
        let draft = await EpisodeSummaryDrafter.draft(inputs, generate: { r in
            await calls.add(r) == 1 ? Self.line : Self.good
        })
        #expect(draft.paragraph == Self.line + " " + Self.good && !draft.hasHostsPlaceholder)
        let requests = await calls.requests
        #expect(requests.count == 2)
        #expect(requests.first?.prompt == "The hosts' note: \(inputs.hostsNote ?? "")\n\nWrite the sentence.")
        #expect(requests.last?.prompt == withoutNote)
    }

    @Test(.timeLimit(.minutes(1))) func aStoryMatchedToTheIntroCannotGroundTheHostsLine() async throws {
        let notes = EpisodeNotes.parse(markdown: "## Festival opens in Oslo\nThe festival is this weekend.")
        let story = try #require(notes.topics.first)
        let transcript = ChapterTranscript(audioSHA256: "t", duration: 1300, recognizer: "test", locale: "en-US", phrases: [
            .init(words: [.init(text: "we mentioned the festival", start: 1, end: 3)]),
        ])
        let matches = ChapterTitleOptionsBuilder.matchTopics(notes: notes, transcript: transcript, starts: chapters.map { $0.start })
        #expect(matches.first?.topicID == story.id, "the ordinary story is matched to the intro")
        let inputs = EpisodeSummaryInputs.make(chapters: chapters, notes: notes, transcript: transcript)
        let intro = try #require(inputs.introText(transcript))
        let line = "The hosts visit Oslo this weekend."
        #expect(EpisodeSummaryGrounding.ungrounded(line, sources: [intro]) == ["Oslo"])
        #expect(EpisodeSummaryGrounding.ungrounded(line, sources: [intro, story.text]).isEmpty)
        #expect(inputs.hostsNote == nil)

        let calls = Calls()
        let draft = await EpisodeSummaryDrafter.draft(inputs, intro: intro, generate: { r in
            await calls.add(r) == 1 ? line : Self.good
        })
        let requests = await calls.requests
        #expect(requests.count == 2)
        #expect(requests.first?.prompt == "Said in the intro: \"\(intro)\"\n\nWrite the sentence.")
        #expect(draft.source == .model && draft.hasHostsPlaceholder)
        #expect(draft.paragraph == EpisodeSummaryDrafter.hostsPlaceholder(inputs.hosts) + " " + Self.good)
    }

    @Test(.timeLimit(.minutes(1))) func shortIntroNotesCanDraftTheHostsLine() async throws {
        let notes = EpisodeNotes.parse(markdown: "# Intro\nAda moved.")
        let topic = try #require(notes.topics.first)
        #expect(topic.heading == "Intro" && topic.body == "Ada moved.")
        #expect(EpisodeSummaryGrounding.wordCount(topic.body) == 2)
        let inputs = EpisodeSummaryInputs.make(chapters: chapters, notes: notes, hosts: ["Ada"])
        #expect(inputs.hostsNote == "Ada moved.")
        let calls = Calls()
        let line = "Ada moves house."
        let draft = await EpisodeSummaryDrafter.draft(inputs, generate: { r in
            await calls.add(r) == 1 ? line : Self.good
        })
        let requests = await calls.requests
        #expect(requests.count == 2)
        #expect(requests.first?.prompt == "The hosts' note: Ada moved.\n\nWrite the sentence.")
        #expect(draft.source == .model && !draft.hasHostsPlaceholder)
        #expect(draft.paragraph == line + " " + Self.good)
    }

    // A name from nowhere, one only in a chapter title, a host the intro doesn't name, no answer, too many words, an error.
    @Test(.timeLimit(.minutes(1)), arguments: ["Ada and Lin fly to Paris for a week", "Ada and Lin read about Wikipedia",
                                               "Ada took the train with Mei to the coast", "None.",
                                               Array(repeating: "painting", count: 41).joined(separator: " "), nil] as [String?])
    func aFailedHostsLineLeavesThePlaceholder(_ answer: String?) async {
        struct Down: Error {}
        let calls = Calls()
        let inputs = EpisodeSummaryInputs.make(chapters: chapters, hosts: ["Ada", "Lin", "Mei"])
        let draft = await EpisodeSummaryDrafter.draft(inputs, intro: Self.intro, generate: { r in
            guard await calls.add(r) == 1 else { return Self.good }
            guard let answer else { throw Down() }
            return answer
        })
        #expect(await calls.requests.count == 2, "the line was asked for, then the topics")
        #expect(draft.source == .model && draft.hasHostsPlaceholder)
        #expect(draft.paragraph == EpisodeSummaryDrafter.hostsPlaceholder(inputs.hosts) + " " + Self.good)
        #expect(draft.attempts.map { $0.text } == [Self.good], "the failed line is not kept")
    }

    @Test(.timeLimit(.minutes(1))) func aFailedTopicsParagraphKeepsTheHostsLine() async {
        let calls = Calls()
        let inputs = EpisodeSummaryInputs.make(chapters: chapters, hosts: ["Ada", "Lin"])
        let draft = await EpisodeSummaryDrafter.draft(inputs, intro: Self.intro, generate: { r in
            await calls.add(r) == 1 ? Self.line : "Too short."
        })
        #expect(await calls.requests.count == 3, "the hosts' line and both topics attempts")
        #expect(draft.source == .template && draft.attempts.count == 2, "both topics answers failed")
        #expect(!draft.hasHostsPlaceholder)
        #expect(draft.paragraph == Self.line
                + " This week: Vandalizing Wikipedia and More Chrome Bug Fun. For fun: Mimic Systems and Sound Experience.")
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
        let edited = draft.html.replacingOccurrences(of: "[what the hosts are up to]", with: "The hosts sail")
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
