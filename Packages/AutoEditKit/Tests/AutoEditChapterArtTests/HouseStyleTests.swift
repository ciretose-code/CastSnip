import CoreGraphics
import Foundation
import Testing
@testable import AutoEditChapterArt

extension ImageAnalysisTests {
struct HouseStyleTests {
    @Test func houseStyleNamesThePaletteAndWhatToAvoid() {
        let s = ArtPrompt.houseStyle
        for c in ["#64349B", "#349B63", "#FB9C04", "#C9412B", "#212121"] { #expect(s.contains(c)) }
        for avoid in ["photorealism", "3D", "neon", "gradients", "painterly"] { #expect(s.contains(avoid)) }
        #expect(s.count < 600)
        #expect(ArtPrompt(chapterTitle: "X").text.contains(s))
    }

    @Test func customStyleReplacesTheHouseStyleAndEmptyFallsBack() {
        let custom = ArtPrompt(chapterTitle: "X", style: "Pencil sketch on cream paper. Loose lines.")
        #expect(custom.text.contains("Pencil sketch on cream paper.") && !custom.text.contains("#64349B"))
        #expect(custom.styleSummary == "Pencil sketch on cream paper")
        #expect(ArtPrompt(chapterTitle: "X", style: "  ").text.contains(ArtPrompt.houseStyle))
        // Copy Prompt carries the same style
        #expect(custom.chatText().contains("Pencil sketch on cream paper."))
    }

    @Test func playgroundConceptsAreShortSubjectTopicAndStyle() {
        let p = ArtPrompt(chapterTitle: "Truck Brakes", topicHeading: "A nearby phone could command vulnerable trailer brakes",
                          articleDescription: String(repeating: "long story ", count: 50))
        let c = p.playgroundConcepts
        #expect(c == ["Truck Brakes", "A nearby phone could command vulnerable trailer brakes",
                      "Flat geometric vector poster art in deep purple, green, amber and red on charcoal"])
        #expect(c.allSatisfy { $0.count <= 160 })
        #expect(ArtPrompt(chapterTitle: "Same", topicHeading: "same").playgroundConcepts.count == 2)
    }

    @Test func playgroundPromptReplacesOnlyThePlaygroundStyleConcept() {
        #expect(ArtPrompt.housePlaygroundPrompt == "Flat geometric vector poster art in deep purple, green, amber and red on charcoal")
        let base = ArtPrompt(chapterTitle: "Truck Brakes", topicHeading: "Trailer brakes", style: "Pencil sketch on cream paper. Loose lines.")
        #expect(base.playgroundConcepts == ["Truck Brakes", "Trailer brakes", ArtPrompt.housePlaygroundPrompt])
        var p = base
        p.playgroundPrompt = "  Bold flat sticker art  "
        #expect(p.playgroundConcepts == ["Truck Brakes", "Trailer brakes", "Bold flat sticker art"])
        #expect(p.text == base.text && p.chatText() == base.chatText() && !p.text.contains("sticker"))
        p.playgroundPrompt = String(repeating: "x", count: 300)
        #expect(p.playgroundConcepts.last?.count == 160)
        p.playgroundPrompt = "   "
        #expect(p.playgroundConcepts == base.playgroundConcepts)
    }

    @Test func playgroundImageBecomesAGeneratedCandidate() throws {
        let png = TestImages.png(TestImages.make(width: 1024, height: 1024, seed: 5))
        let c = try ArtCandidate.generated(png, rank: 4, generator: "imageplayground:illustration", prompt: "Truck Brakes")
        #expect(c.origin == .generated && c.rank == 4 && c.generator == "imageplayground:illustration" && c.prompt == "Truck Brakes")
        #expect(c.original == png && !c.square.isEmpty)
        #expect(throws: ImageDecodeError.undecodable) { try ArtCandidate.generated(Data("x".utf8), rank: 1, generator: "g", prompt: nil) }
    }
}
}   // ImageAnalysisTests
