import XCTest
@testable import AutoEditTitles

final class TitleCandidateTests: XCTestCase {
    let transcript = TitleTranscript(segments: [
        "So I found an article about mummy cheese.",
        "I don't want mummy cheese, sorry.",
        "Anyway, the weather was nice.",
        "Um, and then we went home.",
    ])

    func testEnumeratesSpokenPhrasesWithinSentences() {
        let keys = Set(TitleCandidates.extract(from: transcript, rarity: TitleWordRarity(episodes: 1, df: [:])).map(\.key))
        XCTAssertTrue(keys.contains("mummy cheese"))
        XCTAssertTrue(keys.contains("want mummy cheese"))
        // at most four words
        XCTAssertFalse(keys.contains("i dont want mummy cheese"))
        XCTAssertTrue(keys.allSatisfy { $0.split(separator: " ").count <= TitleCandidates.maxWords })
        // never across a sentence end
        XCTAssertFalse(keys.contains("cheese i dont"))
        // no phrase of only function words, none ending on an article/preposition, none starting with a filler
        XCTAssertFalse(keys.contains("and then"))
        XCTAssertFalse(keys.contains("article about"))
        XCTAssertFalse(keys.contains(where: { $0.hasPrefix("um ") }))
    }

    func testCountsOccurrencesAndFeatures() throws {
        let cands = TitleCandidates.extract(from: transcript, rarity: TitleWordRarity(episodes: 10, df: ["the": 10, "weather": 9]))
        let c = try XCTUnwrap(cands.first { $0.key == "mummy cheese" })
        XCTAssertEqual(c.occurrences.count, 2)
        XCTAssertEqual(c.features["n2"], 1)
        XCTAssertEqual(c.features["log_count"], log(2), accuracy: 1e-9)
        XCTAssertEqual(c.features["rarity_mean"], 1, accuracy: 1e-9)     // never seen in training
        let w = try XCTUnwrap(cands.first { $0.key == "weather" })
        XCTAssertLessThan(w.features["rarity_mean"], 0.2)
        XCTAssertEqual(c.features.values.count, TitleFeatures.names.count)
    }

    func testNormalize() {
        XCTAssertEqual(TitleCandidates.normalize("Don't!"), "dont")
        XCTAssertEqual(TitleCandidates.normalize("100%"), "100")
    }
}

final class TitleRankerTests: XCTestCase {
    func testScoresWithStandardizedWeights() {
        var w = [Double](repeating: 0, count: TitleFeatures.names.count)
        w[TitleFeatures.names.firstIndex(of: "log_count")!] = 1
        w[TitleFeatures.names.firstIndex(of: "n2")!] = 1
        let r = TitleRanker(names: TitleFeatures.names, weights: w, mean: w.map { _ in 0 }, scale: w.map { _ in 1 }, version: "t")
        let t = TitleTranscript(segments: ["Saw talk.", "Saw talk.", "Saw talk.", "Table saw."])
        let ranked = r.rank(TitleCandidates.extract(from: t, rarity: TitleWordRarity(episodes: 1, df: [:])))
        XCTAssertEqual(ranked.first?.candidate.key, "saw talk")
    }

    func testHiddenLayerAddsToLinearScore() {
        let n = TitleFeatures.names.count
        var values = [Double](repeating: 0, count: n)
        values[TitleFeatures.names.firstIndex(of: "n2")!] = 1
        let f = TitleFeatures(values: values)
        var w = [Double](repeating: 0, count: n)
        w[TitleFeatures.names.firstIndex(of: "n2")!] = 0.5
        var row = [Double](repeating: 0, count: n)
        row[TitleFeatures.names.firstIndex(of: "n2")!] = 2
        let r = TitleRanker(names: TitleFeatures.names, weights: w, mean: w.map { _ in 0 }, scale: w.map { _ in 1 }, version: "t",
                            hidden: [row], hiddenBias: [0.1], out: [3])
        XCTAssertEqual(r.score(f), 0.5 + 3 * tanh(2.1), accuracy: 1e-9)
    }

    func testDiverseDropsContainedPhrasesAndSameTopic() {
        func cand(_ key: String, _ score: Double) -> TitleRanker.Scored {
            let toks = key.split(separator: " ").map(String.init)
            return .init(candidate: TitleCandidate(text: key, key: key, tokens: toks, occurrences: [0],
                                                   features: TitleFeatures(values: [])), score: score)
        }
        let rarity = TitleWordRarity(episodes: 100, df: ["want": 80, "cheese": 5, "cool": 90])
        let picked = TitleRanker.diverse([cand("mummy cheese", 3), cand("want mummy cheese", 2), cand("cheese", 1.5),
                                          cand("pretty cool", 1)], count: 5, rarity: rarity)
        XCTAssertEqual(picked.map(\.candidate.key), ["mummy cheese", "pretty cool"])
    }

    func testCompletePhraseReplacesFragmentThatUsuallyContinues() throws {
        // "porcupines collect" scores higher, but its verb's object follows: the complete phrase wins,
        // even though one of the three occurrences goes on differently (a mishearing)
        let t = TitleTranscript(segments: ["Why do porcupines collect bones is now the question.",
                                           "Honestly, why do porcupines collect bones is now my whole life.",
                                           "So why do porcupines collect boats, really?"])
        // everything but the porcupine words is common; "porcupines" is the rarest
        let common = ["why", "do", "is", "now", "the", "question", "honestly", "my", "whole", "life"]
        let rarity = TitleWordRarity(episodes: 100, df: Dictionary(uniqueKeysWithValues: common.map { ($0, 90) })
                                     .merging(["collect": 20, "bones": 20, "boats": 20, "so": 90, "really": 90]) { $1 })
        let cands = TitleCandidates.extract(from: t, rarity: rarity)
        let fragment = try XCTUnwrap(cands.first { $0.key == "porcupines collect" })
        let whole = try XCTUnwrap(cands.first { $0.key == "porcupines collect bones" })
        // two of the three "porcupines collect" go on into "bones"
        XCTAssertEqual(fragment.occurrences.count, 3)
        XCTAssertEqual(whole.occurrences.count, 2)
        XCTAssertEqual(whole.pattern.split(separator: " ").last, "noun")
        var w = [Double](repeating: 0, count: TitleFeatures.names.count)
        w[TitleFeatures.names.firstIndex(of: "rarity_mean")!] = 4
        w[TitleFeatures.names.firstIndex(of: "n2")!] = 1
        w[TitleFeatures.names.firstIndex(of: "n1")!] = -5
        let ranker = TitleRanker(names: TitleFeatures.names, weights: w, mean: w.map { _ in 0 }, scale: w.map { _ in 1 }, version: "t")
        let ranked = ranker.rank(cands)
        let rank = { (k: String) in ranked.firstIndex { $0.candidate.key == k }! }
        XCTAssertEqual(ranked.first?.candidate.key, "porcupines collect")
        XCTAssertLessThan(rank("porcupines collect"), rank("porcupines collect bones"))
        // the complete phrase ranks below everything else; it is found by its prefix anyway
        let keys = TitleSuggester(count: 3, ranker: ranker, rarity: rarity).rank(t).map {
            $0.spoken.split(separator: " ").map { TitleCandidates.normalize(String($0)) }.joined(separator: " ")
        }
        XCTAssertTrue(keys.contains("porcupines collect bones"), "\(keys)")
        XCTAssertFalse(keys.contains("porcupines collect"), "\(keys)")
    }

    func testCompletionNeedsTheLongerPhraseInMostOccurrences() {
        func cand(_ key: String, _ pattern: String, _ score: Double) -> TitleRanker.Scored {
            .init(candidate: TitleCandidate(text: key, key: key, tokens: key.split(separator: " ").map(String.init), occurrences: [0],
                                            features: TitleFeatures(values: []), pattern: pattern), score: score)
        }
        let rarity = TitleWordRarity(episodes: 100, df: [:])
        // a longer phrase said only once never replaces, even after a verb
        XCTAssertEqual(TitleRanker.diverse([cand("cats collect", "noun verb", 3), cand("cats collect yarn", "noun verb noun", 2)],
                                           count: 5, rarity: rarity).map(\.candidate.key), ["cats collect"])
        // ... nor does one that does not end on a noun
        var twice = cand("cats collect", "noun verb", 3); twice.candidate.occurrences = [0, 5]
        var slowly = cand("cats collect slowly", "noun verb adv", 2); slowly.candidate.occurrences = [0, 5]
        XCTAssertEqual(TitleRanker.diverse([twice, slowly], count: 5, rarity: rarity).map(\.candidate.key), ["cats collect"])
        // a noun-final fragment said twice, once on its own, stays
        var once = cand("mummy cheese", "noun noun", 3); once.candidate.occurrences = [0, 5]
        XCTAssertEqual(TitleRanker.diverse([once, cand("mummy cheese wheel", "noun noun noun", 2)],
                                           count: 5, rarity: rarity).map(\.candidate.key), ["mummy cheese"])
        // ... but one that always went on into the longer phrase gives way
        var always = cand("mummy cheese wheel", "noun noun noun", 2); always.candidate.occurrences = [0, 5]
        XCTAssertEqual(TitleRanker.diverse([once, always], count: 5, rarity: rarity).map(\.candidate.key), ["mummy cheese wheel"])
        // majority: two of three occurrences continue (one went on differently) -> swap; one of three -> no swap
        var three = cand("mummy cheese", "noun noun", 3); three.candidate.occurrences = [0, 5, 9]
        var twoOfThree = cand("mummy cheese wheel", "noun noun noun", 2); twoOfThree.candidate.occurrences = [0, 5]
        XCTAssertEqual(TitleRanker.diverse([three, twoOfThree, cand("mummy cheese plate", "noun noun noun", 1)],
                                           count: 5, rarity: rarity).map(\.candidate.key), ["mummy cheese wheel"])
        XCTAssertEqual(TitleRanker.diverse([three, cand("mummy cheese wheel", "noun noun noun", 2)],
                                           count: 5, rarity: rarity).map(\.candidate.key), ["mummy cheese"])
        // a completion that overlaps an earlier pick: the fragment is already represented, so it is skipped
        var yarnBall = cand("cats collect yarn ball", "noun verb noun noun", 1); yarnBall.candidate.occurrences = [0, 5]
        XCTAssertEqual(TitleRanker.diverse([cand("yarn ball", "noun noun", 4), twice, yarnBall],
                                           count: 5, rarity: rarity).map(\.candidate.key), ["yarn ball"])
        // not a continuation (the fragment is not at the start), so no swap
        XCTAssertEqual(TitleRanker.diverse([cand("collect", "verb", 3), cand("cats collect", "noun verb", 2)],
                                           count: 5, rarity: rarity).map(\.candidate.key), ["collect"])
    }

    func testHashedKeysMatchPython() {
        // title_model.train.fnv("mummy cheese")
        XCTAssertEqual(TitleWordRarity.key("mummy cheese"), "3ececb234ed583b5")
        XCTAssertEqual(TitleWordRarity(episodes: 4, df: [:], phrases: ["mummy cheese": 7]).phraseCount("mummy cheese"), 7)
    }

    func testBundledTablesLoad() {
        XCTAssertFalse(TitleRanker.default.weights.isEmpty)
        XCTAssertGreaterThan(TitleWordRarity.shared.episodes, 0)
    }
}

final class TitleSuggesterTests: XCTestCase {
    func testTitleCase() {
        XCTAssertEqual(TitleSuggester.titleCase("there and back again"), "There and Back Again")
        XCTAssertEqual(TitleSuggester.titleCase("call it a day"), "Call It a Day")
        XCTAssertEqual(TitleSuggester.titleCase("hi mom"), "Hi Mom")
        XCTAssertEqual(TitleSuggester.titleCase("new iPhone"), "New iPhone")
    }

    func testRankerOnlySuggestionsAreSpokenAndDistinct() async {
        let t = TitleTranscript(segments: [
            "This week I went to a cornhole tournament.", "The cornhole tournament was fun.",
            "Then we talked about ransomware on a coffee maker.", "A coffee maker with ransomware.",
        ])
        let result = await TitleSuggester(count: 3).suggest(from: t, useLanguageModel: false)
        XCTAssertEqual(result.source, .ranker)
        XCTAssertEqual(result.suggestions.count, 3)
        XCTAssertEqual(Set(result.suggestions.map(\.spoken)).count, 3)
        let spoken = t.words.map { TitleCandidates.normalize($0.text) }.joined(separator: " ")
        for s in result.suggestions {
            let key = s.spoken.split(separator: " ").map { TitleCandidates.normalize(String($0)) }.joined(separator: " ")
            XCTAssertTrue(spoken.contains(key), key)
        }
    }
}

final class TitleLabelLogTests: XCTestCase {
    let suggestions = [
        TitleSuggester.Suggestion(text: "Mummy Cheese", spoken: "mummy cheese", time: 10, score: 2),
        TitleSuggester.Suggestion(text: "Cornhole Tournament", spoken: "cornhole tournament", time: 20, score: 1),
    ]

    func testOutcomes() {
        var log = TitleLabelLog(app: "Test", audioSHA256: "abc", audioName: "ep.mp3")
        let a = log.begin(suggestions: suggestions, source: "ranker", rankerVersion: "v", titleBefore: "Old")
        log.pick(1, session: a)
        XCTAssertEqual(log.sessions[0].outcome, "picked")
        XCTAssertEqual(log.sessions[0].finalTitle, "Cornhole Tournament")
        log.finalize(title: "466: Cornhole Tournament", session: a)
        XCTAssertEqual(log.sessions[0].outcome, "picked")
        log.finalize(title: "Cornhole Champion", session: a)
        XCTAssertEqual(log.sessions[0].outcome, "picked_edited")

        let b = log.begin(suggestions: suggestions, source: "ranker", rankerVersion: "v", titleBefore: "Old")
        log.finalize(title: "Old", session: b)
        XCTAssertEqual(log.sessions[1].outcome, "none")
        log.finalize(title: "Something Else", session: b)
        XCTAssertEqual(log.sessions[1].outcome, "typed")
    }

    func testLikedSuggestionsAreRecordedIndependentlyOfThePick() {
        var log = TitleLabelLog(app: "Test", audioSHA256: "abc", audioName: "ep.mp3")
        let a = log.begin(suggestions: suggestions, source: "ranker", rankerVersion: "v", titleBefore: "")
        log.toggleLike(1, session: a)
        log.toggleLike(0, session: a)
        log.toggleLike(1, session: a)       // un-like
        log.toggleLike(1, session: a)       // like again
        log.toggleLike(7, session: a)       // out of range: ignored
        XCTAssertEqual(log.sessions[0].liked, [0, 1])
        log.finalize(title: "Something Else", session: a)
        XCTAssertEqual(log.sessions[0].outcome, "typed")   // liking is not picking
        XCTAssertEqual(log.likedTitles, ["Mummy Cheese", "Cornhole Tournament"])
    }

    func testRoundTripKeyedBySHA() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var log = TitleLabelLog.load(app: "Test", audioSHA256: "0123456789abcdef9999", audioName: "ep.mp3", in: dir)
        let id = log.begin(suggestions: suggestions, source: "languageModel", rankerVersion: "v", titleBefore: "")
        log.pick(0, session: id)
        let url = try log.save(in: dir)
        XCTAssertEqual(url.lastPathComponent, "titles-0123456789abcdef.json")
        let back = TitleLabelLog.load(app: "Test", audioSHA256: "0123456789abcdef9999", audioName: "ep.mp3", in: dir)
        XCTAssertEqual(back.sessions.count, 1)
        XCTAssertEqual(back.sessions[0].outcome, "picked")
        XCTAssertEqual(back.sessions[0].suggestions, suggestions)
    }

    func testTranscriptCacheRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = dir.appendingPathComponent("a.bin")
        try Data("hello".utf8).write(to: audio)
        let sha = try TitleTranscriptCache.sha256(of: audio)
        XCTAssertEqual(sha, "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
        XCTAssertNil(TitleTranscriptCache.load(app: "T", audioSHA256: sha, in: dir))
        let t = TitleTranscript(segments: ["hello there"])
        try TitleTranscriptCache.store(t, app: "T", audioSHA256: sha, in: dir)
        XCTAssertEqual(TitleTranscriptCache.load(app: "T", audioSHA256: sha, in: dir), t)
    }
}

final class TitleShapeTests: XCTestCase {
    let none = TitleWordRarity(episodes: 1, df: [:])

    func testFillersRepeatsAndPausesBreakPhrases() {
        var t = TitleTranscript(segments: ["The purple um giraffe ate the the green banana."])
        let keys = Set(TitleCandidates.extract(from: t, rarity: none).map(\.key))
        XCTAssertFalse(keys.contains { $0.contains("um") })
        XCTAssertFalse(keys.contains("purple um giraffe"))
        XCTAssertFalse(keys.contains { $0.contains("the the") || $0.contains("ate the") || $0.contains("the green") })
        XCTAssertTrue(keys.contains("green banana"))

        // a 2 s silence inside "purple giraffe"
        t = TitleTranscript(engine: "t", duration: 10, words: [
            .init(text: "Purple", start: 0, end: 0.4, segment: 0),
            .init(text: "giraffe", start: 2.4, end: 2.8, segment: 0),
            .init(text: "sandwich.", start: 2.9, end: 3.4, segment: 0),
        ])
        let keys2 = Set(TitleCandidates.extract(from: t, rarity: none, shape: .loose).map(\.key))
        XCTAssertFalse(keys2.contains("purple giraffe"))
        XCTAssertTrue(keys2.contains("giraffe sandwich"))
    }

    func testHostNamesAndNumbersAloneAreNotTitles() {
        let t = TitleTranscript(segments: ["Eric said twenty two.", "Jon found a tiny dragon."])
        let keys = Set(TitleCandidates.extract(from: t, rarity: none).map(\.key))
        XCTAssertFalse(keys.contains("eric"))
        XCTAssertFalse(keys.contains("jon"))
        XCTAssertFalse(keys.contains("twenty two"))
        XCTAssertTrue(keys.contains("tiny dragon"))
    }

    func testStrictEdgesAndContentWord() {
        let t = TitleTranscript(segments: ["I think we should go there quickly.", "We bought a shiny robot for them."])
        let strict = Set(TitleCandidates.extract(from: t, rarity: none, shape: .strict).map(\.key))
        XCTAssertTrue(strict.contains("shiny robot"))
        XCTAssertFalse(strict.contains { $0.hasPrefix("we ") || $0.hasPrefix("i ") || $0.hasSuffix(" them") || $0.hasSuffix(" for") })
        // no noun, name or adjective
        XCTAssertFalse(strict.contains("go there quickly"))
        XCTAssertFalse(Set(TitleCandidates.extract(from: t, rarity: none, shape: .relaxed).map(\.key)).contains("go there quickly"))
    }

    func testVisibleWordsCountTowardTheCap() {
        let t = TitleTranscript(segments: ["A well-known giant purple robot."])
        let keys = Set(TitleCandidates.extract(from: t, rarity: none).map(\.key))
        XCTAssertTrue(keys.contains("giant purple robot"))
        XCTAssertFalse(keys.contains("wellknown giant purple robot"))   // five words to a reader
    }

    func testSpansRunFromFirstWordStartToLastWordEnd() throws {
        let t = TitleTranscript(engine: "t", duration: 10, words: [
            .init(text: "So,", start: 1.0, end: 1.2, segment: 0),
            .init(text: "mummy", start: 1.3, end: 1.6, segment: 0),
            .init(text: "cheese!", start: 1.7, end: 2.1, segment: 0),
            .init(text: "Mummy", start: 5.0, end: 5.3, segment: 1),
            .init(text: "cheese.", start: 5.4, end: 5.9, segment: 1),
        ])
        let c = try XCTUnwrap(TitleCandidates.extract(from: t, rarity: none).first { $0.key == "mummy cheese" })
        XCTAssertEqual(c.spans, [TitleSpan(start: 1.3, end: 2.1, firstWord: 1, lastWord: 2),
                                 TitleSpan(start: 5.0, end: 5.9, firstWord: 3, lastWord: 4)])
    }
}

@available(macOS 26.0, iOS 26.0, *)
final class TitleTimingTests: XCTestCase {
    typealias Piece = TitleTranscriber.WordPiece
    typealias Run = TitleTranscriber.RunTime

    func piece(_ text: String, _ runs: [(Run, Int)]) -> Piece {
        var p = Piece()
        p.text = text
        p.runs = runs.map { (run: $0.0, chars: $0.1) }
        return p
    }

    func testRunCoveringSeveralWordsIsSplitByCharacters() {
        let run = Run(index: 0, start: 10, end: 12)
        let words = TitleTranscriber.timeWords([piece("ab", [(run, 2)]), piece("cdef", [(run, 4)]), piece("gh", [(run, 2)])], segment: 3)
        XCTAssertEqual(words.map(\.start), [10, 10.5, 11.5])
        XCTAssertEqual(words.map(\.end), [10.5, 11.5, 12])
        XCTAssertEqual(words.map(\.segment), [3, 3, 3])
    }

    func testUntimedWordsAreInterpolatedBetweenNeighbours() {
        let a = Run(index: 0, start: 1, end: 2), b = Run(index: 2, start: 4, end: 5)
        let words = TitleTranscriber.timeWords([piece("one", [(a, 3)]), piece("xx", []), piece("yyyy", []),
                                                piece("two", [(b, 3)])], segment: 0)
        XCTAssertEqual(words.map(\.start), [1, 2, 2 + 2.0 / 3, 4])
        XCTAssertEqual(words[2].end, 4, accuracy: 1e-9)
        // leading untimed word: starts and ends where the first timed one starts
        let lead = TitleTranscriber.timeWords([piece("uh", []), piece("one", [(a, 3)])], segment: 0)
        XCTAssertEqual(lead[0].start, 1)
        XCTAssertEqual(lead[0].end, 1)
    }

    func testWordSpanningTwoRunsTakesBoth() {
        let a = Run(index: 0, start: 1, end: 2), b = Run(index: 1, start: 2, end: 3)
        let words = TitleTranscriber.timeWords([piece("hello", [(a, 3), (b, 2)])], segment: 0)
        XCTAssertEqual(words[0].start, 1)
        XCTAssertEqual(words[0].end, 3)
    }
}

final class TitleGroundingTests: XCTestCase {
    let t = TitleTranscript(engine: "t", duration: 10, words: [
        .init(text: "I", start: 0.0, end: 0.2, segment: 0),
        .init(text: "love", start: 0.3, end: 0.5, segment: 0),
        .init(text: "—", start: 0.5, end: 0.5, segment: 0),
        .init(text: "mummy", start: 0.6, end: 0.9, segment: 0),
        .init(text: "cheese!", start: 1.0, end: 1.4, segment: 0),
        .init(text: "Don't", start: 3.0, end: 3.2, segment: 1),
        .init(text: "panic.", start: 3.3, end: 3.8, segment: 1),
    ])

    func testAcceptsContiguousSpanAtItsRange() {
        XCTAssertTrue(TitleGrounding.isGrounded(.init(text: "Mummy Cheese", spoken: "mummy cheese", time: 0.6, end: 1.4, score: 0), in: t))
        // punctuation-only words in between are skipped
        XCTAssertTrue(TitleGrounding.isGrounded(.init(text: "Love Mummy", spoken: "love mummy", time: 0.3, end: 0.9, score: 0), in: t))
        XCTAssertTrue(TitleGrounding.isGrounded(.init(text: "Don't Panic", spoken: "don't panic", time: 3.0, end: 3.8, score: 0), in: t))
    }

    func testRejectsWrongTimesWordsOrGaps() {
        // said, but not at that time
        XCTAssertFalse(TitleGrounding.isGrounded(.init(text: "Mummy Cheese", spoken: "mummy cheese", time: 3.0, end: 3.8, score: 0), in: t))
        // right start, wrong end
        XCTAssertFalse(TitleGrounding.isGrounded(.init(text: "Mummy Cheese", spoken: "mummy cheese", time: 0.6, end: 3.8, score: 0), in: t))
        // not contiguous
        XCTAssertFalse(TitleGrounding.isGrounded(.init(text: "I Cheese", spoken: "I cheese", time: 0.0, end: 1.4, score: 0), in: t))
        // not said
        XCTAssertFalse(TitleGrounding.isGrounded(.init(text: "Goat Cheese", spoken: "goat cheese", time: 0.6, end: 1.4, score: 0), in: t))
        // no end (a v1 label) never passes for more than one word
        XCTAssertFalse(TitleGrounding.isGrounded(.init(text: "Mummy Cheese", spoken: "mummy cheese", time: 0.6, score: 0), in: t))
        XCTAssertEqual(TitleGrounding.grounded([
            .init(text: "A", spoken: "mummy cheese", time: 0.6, end: 1.4, score: 0),
            .init(text: "B", spoken: "mummy cheese", time: 0.7, end: 1.4, score: 0),
        ], in: t).map(\.text), ["A"])
    }

    func testEverySuggestionIsShortAndGrounded() async {
        let t = TitleTranscript(segments: [
            "This week I went to a cornhole tournament with a giant inflatable walrus.", "The cornhole tournament was fun.",
            "Then we talked about ransomware on a smart coffee maker.", "A coffee maker with ransomware, um, again.",
            "Eric thinks the walrus deserves its own podcast.",
        ], duration: 40)
        let result = await TitleSuggester(count: 10).suggest(from: t, useLanguageModel: false)
        XCTAssertFalse(result.suggestions.isEmpty)
        for s in result.suggestions {
            XCTAssertLessThanOrEqual(s.spoken.split(separator: " ").count, 4, s.spoken)
            XCTAssertGreaterThan(s.end, s.time)
            XCTAssertTrue(TitleGrounding.isGrounded(s, in: t), s.spoken)
        }
    }

    func testSuggestionsFromV1LabelFilesDecodeWithoutEnd() throws {
        let json = #"{"text":"Mummy Cheese","spoken":"mummy cheese","time":61.5,"score":2}"#
        let s = try JSONDecoder().decode(TitleSuggester.Suggestion.self, from: Data(json.utf8))
        XCTAssertEqual(s.end, 61.5)
        let back = try JSONDecoder().decode(TitleSuggester.Suggestion.self,
                                            from: JSONEncoder().encode(TitleSuggester.Suggestion(text: "A", spoken: "a", time: 1, end: 2, score: 0)))
        XCTAssertEqual(back.end, 2)
    }
}
