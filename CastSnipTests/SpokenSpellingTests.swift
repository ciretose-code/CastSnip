import Testing
import AutoEditChapters
@testable import CastSnip

struct SpokenSpellingTests {
    let context = "A nearby phone could command vulnerable trailer brakes. Elecbrakes Bluetooth Vulnerabilities Expose Trailers to Forced Braking"

    @Test func soundAlikeTakesTheTopicSpelling() {
        #expect(ChapterTitleOptions.soundKey("breaks") == ChapterTitleOptions.soundKey("brakes"))
        #expect(ChapterTitleOptions.correctSpelling("Truck Breaks", using: context) == "Truck Brakes")
        #expect(ChapterTitleOptions.correctSpelling("truck breaks", using: context) == "truck brakes")
    }

    @Test func wordsInTheTopicOrWithoutASoundAlikeStay() {
        #expect(ChapterTitleOptions.correctSpelling("Replay Resistance", using: context) == "Replay Resistance")
        #expect(ChapterTitleOptions.correctSpelling("That Could Expose Trailer", using: context) == "That Could Expose Trailer")
        #expect(ChapterTitleOptions.correctSpelling("Lucky Breaks", using: "nothing related here") == "Lucky Breaks")
    }
}
