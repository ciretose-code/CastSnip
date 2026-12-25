import AutoEditTitles
import Foundation
import NaturalLanguage
import XCTest
@testable import AutoEditChapters

final class ChapterTitleGeneratorTests: XCTestCase {
    private enum Unavailable: Error { case model }

    private func transcript(_ text: String) -> ChapterTranscript {
        let words = text.split(whereSeparator: { $0.isWhitespace }).enumerated().map { i, word in
            ChapterTranscript.Word(text: " " + word, start: Double(i), end: Double(i) + 0.5)
        }
        return ChapterTranscript(audioSHA256: "test", duration: Double(words.count), recognizer: "test", locale: "en-US",
                                 phrases: [.init(words: words)])
    }

    private actor Replies {
        var prompts: [String] = []
        var answers: [String]
        init(_ answers: [String]) { self.answers = answers }
        func reply(_ prompt: String) -> String {
            prompts.append(prompt)
            return answers.isEmpty ? "" : answers.removeFirst()
        }
    }

    func testCuratedExamplesRejectFragmentsAndKeepShortPhrases() async throws {
        let said = "Boutique huskies are imaginary. Scan what you ship. What it does not do. Twin sonic booms are loud. Hot pink in person looks bright. Ooh. Mm. sinkholing. Two of the fixes stand out. 15 seconds, can't close it. Headhunter who knows? vanished from report."
        let bad = ["Ooh.", "Mm. sinkholing", "Two of the fixes stand out", "15 seconds, can't close it", "Headhunter who knows?", "vanished from report", "What It Does Not Do"]
        let good = ["Boutique Huskies", "Scan What You Ship", "Twin Sonic Booms", "Hot Pink in Person"]
        let text = transcript(said)
        XCTAssertTrue(bad.allSatisfy { said.localizedCaseInsensitiveContains($0) })
        XCTAssertTrue(good.allSatisfy { said.localizedCaseInsensitiveContains($0) })
        let answers = (bad + ["1. “boutique huskies.”", "2) scan what you ship!", "3. twin sonic booms", "4. hot pink in person"]).joined(separator: "\n")
        let out = try await ChapterTitleGenerator.options(in: text, from: 0, to: text.duration, generate: { _ in answers })
        let generated = out.filter { $0.source == .generated }
        XCTAssertEqual(generated.map(\.text), good)
        XCTAssertTrue(generated.allSatisfy { $0.detail?.hasPrefix("said at ") == true })
        XCTAssertTrue(Set(out.map { ChapterTitleGenerator.identity($0.text) }).isDisjoint(with: bad.map { ChapterTitleGenerator.identity($0) }))
        XCTAssertTrue(out.allSatisfy { (1...4).contains(ArticleTitleShortener.wordCount($0.text)) })
    }

    func testCleanupPreservesTechnologyNames() async throws {
        let titles = ["7-Zip Archives", "3.5 GHz", ".NET Runtime"]
        let text = transcript(titles.joined(separator: " "))
        XCTAssertTrue(titles.allSatisfy { text.phrases[0].text.contains($0) })
        let out = try await ChapterTitleGenerator.options(in: text, from: 0, to: text.duration,
                                                          generate: { _ in "7-Zip Archives\n3.5 GHz\n.NET Runtime" })
        XCTAssertEqual(out.filter { $0.source == .generated }.map(\.text), titles)
        XCTAssertTrue(out.allSatisfy { $0.detail != nil })
        XCTAssertEqual(ChapterTitleGenerator.clean("2. “.NET Runtime!”"), ".NET Runtime")
        XCTAssertEqual(ChapterTitleGenerator.clean("3) 7-Zip Archives."), "7-Zip Archives")
    }

    func testContractionHomographsAllowGroundedTechnologyNames() async throws {
        let good = ["Shell Scripts", "ID Theft", "Device ID", "IM Client", "Client IM"]
        let bad = ["She'll Return", "I’d Object", "Return I’d", "I'm Ready", "Ready I’m"]
        let text = transcript((good + bad).joined(separator: " "))
        XCTAssertTrue((good + bad).allSatisfy { text.phrases[0].text.contains($0) })
        XCTAssertTrue(["shell", "id", "im"].allSatisfy { TitleCandidates.functionEdge.contains($0) })
        let answers = (bad + good).joined(separator: "\n")
        let out = try await ChapterTitleGenerator.options(in: text, from: 0, to: text.duration, generate: { _ in answers })
        XCTAssertEqual(out.map(\.text), good)
        XCTAssertTrue(out.allSatisfy { $0.source == .generated && $0.detail != nil })
    }

    func testContractionsCannotGroundAcronyms() async throws {
        XCTAssertEqual(ChapterTitleGenerator.identity("I'd"), ChapterTitleGenerator.identity("I’d"))
        for (title, spoken) in [("Device ID", "That’s the device I’d recommend"), ("IM Client", "I'm client lead today")] {
            let genuine = transcript(title)
            let accepted = try await ChapterTitleGenerator.options(in: genuine, from: 0, to: genuine.duration,
                                                                   generate: { _ in title })
            XCTAssertEqual(accepted.first?.text, title)
            XCTAssertEqual(accepted.first?.detail, "said at 0:00")

            let contraction = transcript(spoken)
            XCTAssertTrue(contraction.phrases[0].text.contains(spoken))
            XCTAssertFalse(contraction.phrases[0].text.localizedCaseInsensitiveContains(title))
            let ungrounded = try await ChapterTitleGenerator.options(in: contraction, from: 0, to: contraction.duration,
                                                                    generate: { _ in title })
            XCTAssertTrue(ungrounded.isEmpty)

            // The topic can ground the acronym, but the contraction cannot supply its timestamp.
            let contextual = try await ChapterTitleGenerator.options(in: contraction, from: 0, to: contraction.duration,
                                                                     context: title, generate: { _ in title })
            XCTAssertEqual(contextual.first?.text, title)
            XCTAssertNil(contextual.first?.detail)
        }
        let separated = transcript("That’s the device that I'd recommend")
        XCTAssertTrue(separated.phrases[0].text.contains("device that I'd"))
        let ungrounded = try await ChapterTitleGenerator.options(in: separated, from: 0, to: separated.duration,
                                                                generate: { _ in "Device ID" })
        XCTAssertTrue(ungrounded.isEmpty, "The contraction cannot supply missing vocabulary either")
    }

    func testSpellingCorrectionDoesNotTurnContractionsIntoContentWords() async throws {
        let text = transcript("She’ll script the build")
        let title = "Shell Script"
        XCTAssertTrue(text.phrases[0].text.contains("She’ll script"))
        XCTAssertFalse(text.phrases[0].text.localizedCaseInsensitiveContains(title))
        XCTAssertEqual(ChapterTitleOptions.soundKey("She’ll"), ChapterTitleOptions.soundKey("Shell"))
        let out = try await ChapterTitleGenerator.options(in: text, from: 0, to: text.duration,
                                                          context: title, generate: { _ in "She’ll Script\nShell Script" })
        XCTAssertEqual(out.map(\.text), [title])
        XCTAssertNil(out.first?.detail)
    }

    func testNounsAdjectivesAndNamesAreNotDanglingClauses() async throws {
        let titles = ["Bed of Nails", "Red and Blue", "Need for Speed", "Doctor Who Special"]
        let bad = ["vanished from report", "Headhunter who knows?"]
        let said = (titles + bad).joined(separator: " ")
        let text = transcript(said)
        XCTAssertTrue((titles + bad).allSatisfy { text.phrases[0].text.contains($0) })
        let answers = (titles + bad).joined(separator: "\n")
        let out = try await ChapterTitleGenerator.options(in: text, from: 0, to: text.duration, generate: { _ in answers })
        XCTAssertEqual(out.filter { $0.source == .generated }.map(\.text), titles)
    }

    func testStandaloneInflectedVerbsAreNotTitles() async throws {
        let verb = "vanished"
        let tagger = NLTagger(tagSchemes: [.lexicalClass, .lemma])
        tagger.string = verb
        let tags = tagger.tagHypotheses(at: verb.startIndex, unit: .word, scheme: .lexicalClass, maximumCount: 1).0
        XCTAssertGreaterThan(tags[NLTag.verb.rawValue, default: 0], 0.5)
        XCTAssertEqual(tagger.tag(at: verb.startIndex, unit: .word, scheme: .lemma).0?.rawValue, "vanish")
        let text = transcript("vanished Rust Swift")
        XCTAssertTrue(text.phrases[0].text.contains(verb))
        let out = try await ChapterTitleGenerator.options(in: text, from: 0, to: text.duration,
                                                          generate: { _ in "Vanished.\nRust\nSwift" })
        XCTAssertEqual(out.map(\.text), ["Rust", "Swift"])
        XCTAssertTrue(out.allSatisfy { $0.source == .generated && $0.detail != nil })
    }

    func testGroundingDistinguishesProgrammingLanguages() async throws {
        let text = transcript("C libraries. Rust tools. Swift packages.")
        XCTAssertTrue(text.phrases[0].text.contains("C libraries"))
        XCTAssertFalse(text.phrases[0].text.contains("C++"))
        XCTAssertFalse(text.phrases[0].text.contains("C#"))
        let out = try await ChapterTitleGenerator.options(in: text, from: 0, to: text.duration,
                                                          generate: { _ in "C++ Libraries\nC# Libraries\nC Libraries\nRust Tools\nSwift Packages" })
        XCTAssertEqual(out.filter { $0.source == .generated }.map(\.text), ["C Libraries", "Rust Tools", "Swift Packages"])
        let languages = transcript("C++ libraries, C# libraries, C libraries.")
        XCTAssertTrue(["C++ libraries", "C# libraries", "C libraries"].allSatisfy { languages.phrases[0].text.contains($0) })
        let distinct = try await ChapterTitleGenerator.options(in: languages, from: 0, to: languages.duration,
                                                               generate: { _ in "C++ Libraries\nC# Libraries\nC Libraries" })
        XCTAssertEqual(distinct.map(\.text), ["C++ Libraries", "C# Libraries", "C Libraries"])
        XCTAssertEqual(distinct.map(\.detail), ["said at 0:00", "said at 0:02", "said at 0:04"])
    }

    func testQuoteTimeRequiresContinuousSpeech() async throws {
        let text = ChapterTranscript(audioSHA256: "test", duration: 40, recognizer: "test", locale: "en-US", phrases: [
            .init(words: [.init(text: " moon", start: 5, end: 5.5)]),
            .init(words: [.init(text: " potato", start: 30, end: 30.5),
                          .init(text: " glass", start: 31, end: 31.5),
                          .init(text: " um", start: 32, end: 32.5),
                          .init(text: " glass", start: 33, end: 33.5),
                          .init(text: " gardens", start: 34, end: 34.5)])
        ])
        XCTAssertGreaterThan(text.phrases[1].start - text.phrases[0].end, 20)
        XCTAssertEqual(text.words.map(\.text).joined(), " moon potato glass um glass gardens")
        let out = try await ChapterTitleGenerator.options(in: text, from: 0, to: text.duration,
                                                          generate: { _ in "Moon Potato\nGlass Gardens" })
        let constructed = try XCTUnwrap(out.first { $0.text == "Moon Potato" })
        XCTAssertNil(constructed.detail)
        XCTAssertEqual(out.first { $0.text == "Glass Gardens" }?.detail, "said at 0:31")
    }

    func testGroundingSpellingAndRetry() async throws {
        let text = transcript("truck um truck breaks. moon potato. twin sonic booms. pink lamps. solar panels.")
        XCTAssertTrue(text.phrases[0].text.contains("pink lamps"))
        XCTAssertFalse(text.phrases[0].text.contains("Mars"))
        let replies = Replies(["Truck Breaks\nMoon Potato\nMars Telescope\nMoon of Potato\nMoon Potato\nPink Lamps",
                               "Twin Sonic Booms\nSolar Panels\nTrailer Potato"])
        let out = try await ChapterTitleGenerator.options(in: text, from: 0, to: text.duration,
                                                          context: "Trailer brakes", excluding: ["Pink Lamps"],
                                                          generate: { await replies.reply($0) })
        let prompts = await replies.prompts
        XCTAssertEqual(prompts.count, 2)
        XCTAssertTrue(prompts.last?.contains("Mars Telescope") == true)
        XCTAssertTrue(prompts.last?.contains("Pink Lamps") == true)
        XCTAssertTrue(prompts.last?.contains("Moon of Potato") == true)
        XCTAssertEqual(out.map(\.text), ["Truck Brakes", "Moon Potato", "Twin Sonic Booms", "Solar Panels", "Trailer Potato"])
        XCTAssertEqual(out.first?.detail, "said at 0:00")
        XCTAssertNil(out.last?.detail, "the words occur independently in the chapter and topic")
        XCTAssertTrue(out.allSatisfy { $0.source == .generated })
    }

    func testFillerCannotBecomeTopicNameThroughSpellingCorrection() async throws {
        let text = transcript("Ooh. Hey. Solar panels.")
        XCTAssertTrue(text.phrases[0].text.contains("Ooh.") && text.phrases[0].text.contains("Hey."))
        XCTAssertFalse(text.phrases[0].text.contains("Ohio"))
        XCTAssertFalse(text.phrases[0].text.contains("Hay"))
        XCTAssertEqual(ChapterTitleOptions.correctSpelling("Ooh", using: "Ohio"), "Ohio")
        XCTAssertEqual(ChapterTitleOptions.correctSpelling("Hey", using: "Hay"), "Hay")
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        let interjection = "hey"
        tagger.string = interjection
        let tags = tagger.tagHypotheses(at: interjection.startIndex, unit: .word, scheme: .lexicalClass, maximumCount: 1).0
        XCTAssertGreaterThan(tags[NLTag.interjection.rawValue, default: 0], 0.8)
        let out = try await ChapterTitleGenerator.options(in: text, from: 0, to: text.duration, context: "Ohio Hay",
                                                          generate: { _ in "Ooh.\nHey.\nSolar Panels" })
        XCTAssertEqual(out.map(\.text), ["Solar Panels"])
    }

    @MainActor
    func testCachedCandidatePoolRestoresExcludedTitleWithoutAnotherRequest() async throws {
        let text = transcript("solar panels glass gardens silver clouds paper lanterns")
        let replies = Replies(["Solar Panels\nGlass Gardens\nSilver Clouds", "Paper Lanterns"])
        let work = ChapterTitleWork()
        let id = UUID()
        let generate: ChapterTitleGenerator.Generate = { await replies.reply($0) }
        let excluded = ["Solar Panels"]
        XCTAssertTrue(text.phrases[0].text.contains("solar panels"))
        work.compute(id, key: "range", transcript: text, start: 0, end: text.duration,
                     context: "", excluding: excluded, generate: generate)
        await work.wait()
        let first = ChapterTitleOptionsBuilder.options(url: nil, topic: nil, articles: nil,
                                                       spoken: work.options(for: id, key: "range"), excluding: excluded)
        XCTAssertEqual(first.map(\.text), ["Glass Gardens", "Silver Clouds", "Paper Lanterns"])
        let initialPrompts = await replies.prompts
        XCTAssertEqual(initialPrompts.count, 2)
        XCTAssertTrue(initialPrompts.last?.contains("Rejected titles: Solar Panels") == true)
        work.compute(id, key: "range", transcript: text, start: 0, end: text.duration,
                     context: "", excluding: ["Coastal Lamps"], generate: generate)
        await work.wait()
        let renamed = ChapterTitleOptionsBuilder.options(url: nil, topic: nil, articles: nil,
                                                         spoken: work.options(for: id, key: "range"), excluding: ["Coastal Lamps"])
        XCTAssertEqual(renamed.map(\.text), ["Solar Panels", "Glass Gardens", "Silver Clouds", "Paper Lanterns"])
        let finalPrompts = await replies.prompts
        XCTAssertEqual(finalPrompts, initialPrompts)
    }

    private actor SlowModel {
        private(set) var calls = 0
        private var first: CheckedContinuation<String, Never>?
        private var released = false

        func reply(_ prompt: String) async -> String {
            calls += 1
            if calls == 1, !released {
                // Simulate a model that finishes its response even after cancellation.
                return await withCheckedContinuation { first = $0 }
            }
            return "Silver Clouds\nPaper Lanterns\nGlass Gardens"
        }

        func finishFirst() {
            released = true
            first?.resume(returning: "Marble Towers\nCopper Bridges\nSolar Kites")
            first = nil
        }
    }

    @MainActor
    func testRangeReplacementIgnoresLateResponseAndSerializesModelSessions() async throws {
        let text = transcript("marble towers copper bridges solar kites silver clouds paper lanterns glass gardens")
        let id = UUID()
        let model = SlowModel()
        let work = ChapterTitleWork()
        defer {
            work.retain([:])
            Task { await model.finishFirst() }
        }
        let generate: ChapterTitleGenerator.Generate = { await model.reply($0) }
        work.compute(id, key: "old", transcript: text, start: 0, end: 6, context: "", excluding: [], generate: generate)
        for _ in 0..<250 {
            if await model.calls == 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let initialCalls = await model.calls
        guard initialCalls == 1 else {
            XCTFail("The first model call did not start")
            return
        }
        XCTAssertTrue(work.isPending(id, key: "old"))
        work.retain([id: "new"])
        work.compute(id, key: "new", transcript: text, start: 6, end: 12, context: "", excluding: [], generate: generate)
        try await Task.sleep(for: .milliseconds(100))
        let callsWhileFirstRunning = await model.calls
        XCTAssertEqual(callsWhileFirstRunning, 1)
        XCTAssertTrue(work.options(for: id, key: "old").isEmpty)
        XCTAssertTrue(work.isPending(id, key: "new"))
        await model.finishFirst()
        await work.wait()
        XCTAssertEqual(work.options(for: id, key: "new").map(\.text), ["Silver Clouds", "Paper Lanterns", "Glass Gardens"])
        XCTAssertFalse(work.isPending(id, key: "new"))
        work.compute(id, key: "new", transcript: text, start: 6, end: 12, context: "", excluding: [], generate: generate)
        await work.wait()
        let totalCalls = await model.calls
        XCTAssertEqual(totalCalls, 2)
    }

    func testUnavailableModelUsesRanker() async throws {
        let text = transcript(Array(repeating: "the lighthouse keepers install solar panels on coastal lamps", count: 5).joined(separator: " "))
        let ranked = ChapterTitleOptionsBuilder.spokenOptions(in: text, from: 0, to: text.duration, limit: 20)
        XCTAssertFalse(ranked.isEmpty)
        let out = try await ChapterTitleGenerator.options(in: text, from: 0, to: text.duration, generate: { _ in throw Unavailable.model })
        XCTAssertFalse(out.isEmpty)
        XCTAssertTrue(out.allSatisfy { $0.source == .spoken && $0.detail != nil })
        XCTAssertTrue(Set(out.map(\.text)).isSubset(of: Set(ranked.map(\.text))))
        XCTAssertLessThanOrEqual(out.count, 5)
    }

    func testLongChapterSamplesAllThreeSectionsAndGroundsAgainstWholeRange() async throws {
        let text = transcript("beginning lantern " + String(repeating: "copper ", count: 850)
                              + "middle telescope " + String(repeating: "copper ", count: 850) + "ending glacier")
        XCTAssertGreaterThan(text.phrases[0].text.count, 5_200)
        let replies = Replies(["Beginning Lantern\nMiddle Telescope\nEnding Glacier"])
        let out = try await ChapterTitleGenerator.options(in: text, from: 0, to: text.duration, generate: { await replies.reply($0) })
        let prompts = await replies.prompts
        XCTAssertEqual(prompts.count, 1)
        let prompt = try XCTUnwrap(prompts.first)
        XCTAssertTrue(prompt.contains("beginning lantern") && prompt.contains("middle telescope") && prompt.contains("ending glacier"))
        XCTAssertLessThan(prompt.count, 5_500)
        XCTAssertEqual(out.filter { $0.source == .generated }.map(\.text), ["Beginning Lantern", "Middle Telescope", "Ending Glacier"])
    }
}
