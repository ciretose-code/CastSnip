import AutoEditKit
import XCTest
@testable import AutoEditChapters

/// Synthetic topics and transcripts only.
final class NotesMatcherTests: XCTestCase {
    /// Phrases of `text` spread from `start`, 0.4 s per word.
    func phrases(_ text: String, from start: Double) -> [ChapterTranscript.Phrase] {
        let words = text.split(separator: " ").enumerated().map { i, w in
            ChapterTranscript.Word(text: " " + w, start: start + Double(i) * 0.4, end: start + Double(i) * 0.4 + 0.3)
        }
        return [ChapterTranscript.Phrase(words: words)]
    }

    func transcript(_ parts: [(Double, String)]) -> ChapterTranscript {
        ChapterTranscript(audioSHA256: "x", duration: 1000, recognizer: "test", locale: "en-US",
                          phrases: parts.flatMap { phrases($0.1, from: $0.0) })
    }

    let topics = [
        "Intro: holiday road trip",
        "Lighthouse keepers adopt solar lamps on the coast",
        "Bakery ovens connected to the cloud get hacked",
        "Penguins learn to type on keyboards",
    ]

    func testTopicsFollowChaptersInOrder() {
        let t = transcript([
            (0, "welcome back we drove a long road trip over the holiday it was a fun trip"),
            (100, "so the lighthouse keepers are putting solar panels on the lamps the coast lamps solar lighthouse"),
            (200, "and now bakery ovens with cloud accounts the ovens got hacked bakery cloud ovens"),
            (300, "finally penguins typing on keyboards penguins learn keyboards typing"),
        ])
        let m = NotesMatcher.match(topics: topics, transcript: t, starts: [0, 100, 200, 300])
        XCTAssertEqual(m.map(\.topic), [0, 1, 2, 3])
        XCTAssertTrue(m.allSatisfy { $0.confidence > 0.3 && $0.confidence <= 1 })
    }

    func testOutOfOrderMatchIsResolvedMonotonicallyAndChattyChaptersStayEmpty() {
        let t = transcript([
            (0, "lighthouse solar lamps coast lighthouse keepers"),
            (100, "a sponsor message about mattresses and sleep quality mattresses"),
            (200, "bakery ovens cloud hacked ovens bakery"),
            (300, "penguins keyboards typing penguins"),
        ])
        let m = NotesMatcher.match(topics: topics, transcript: t, starts: [0, 100, 200, 300])
        XCTAssertEqual(m[0].topic, 1)
        XCTAssertNil(m[1].topic, "nothing in the notes is about this chapter")
        XCTAssertEqual(m[2].topic, 2)
        XCTAssertEqual(m[3].topic, 3)
    }

    func testAlignNeverGoesBack() {
        // chapter 1 looks most like topic 0 again, but topic 2 came before it
        let s: [[Double]] = [[0.1, 0.1, 1.0], [0.9, 0.1, 0.5], [0.1, 0.1, 0.1]]
        let path = NotesMatcher.align(s)
        let picked = path.compactMap { $0 }
        XCTAssertEqual(picked, picked.sorted())
    }

    func testTermsDropStopwordsAndStem() {
        XCTAssertEqual(NotesMatcher.terms("The lamps were switching to Solar panels"), ["lamp", "switch", "solar", "panel"])
        XCTAssertTrue(NotesMatcher.match(topics: [], transcript: transcript([]), starts: [0]).allSatisfy { $0.topic == nil })
    }
}
