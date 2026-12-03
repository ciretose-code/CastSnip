import CoreGraphics
import Foundation
import Testing
@testable import AutoEditChapterArt

extension ImageAnalysisTests {
struct DroppedAndPromptTests {
    @Test func chatTextIsTheGeneratePromptWithPrefixAndLink() {
        let p = ArtPrompt(chapterTitle: "Truck Brakes", topicHeading: "Trailer brake controllers", articleDescription: "A phone can command the brakes.")
        let chat = p.chatText(articleURL: "https://example.com/story")
        #expect(chat.hasPrefix(ArtPrompt.chatPrefix + "\n\n"))
        #expect(chat.contains(p.text))
        #expect(chat.hasSuffix("\n\nArticle: https://example.com/story"))
        #expect(p.chatText() == ArtPrompt.chatPrefix + "\n\n" + p.text)
        #expect(p.chatText(articleURL: "  ") == ArtPrompt.chatPrefix + "\n\n" + p.text)
    }

    @Test func droppedImageBecomesASquareCandidateWithItsOriginal() throws {
        let img = TestImages.make(width: 1200, height: 800, subject: CGRect(x: 0.4, y: 0.3, width: 0.3, height: 0.4))
        let png = TestImages.png(img)
        let c = try ArtCandidate.dropped(png, rank: 7, note: "dropped")
        #expect(c.origin == .dropped && c.rank == 7 && c.width == 1200 && c.height == 800)
        #expect(c.original == png && c.originalExtension == "png" && !c.square.isEmpty && c.plan != nil)
        let sq = try #require(ArtImage.decode(c.square))
        #expect(sq.width == sq.height)
        #expect(throws: ImageDecodeError.undecodable) { try ArtCandidate.dropped(Data("nope".utf8), rank: 1) }
    }

    @Test func droppedCandidateRoundTripsThroughTheCacheAndOldManifestsDecode() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("art-drop-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ChapterArtCache(directory: dir)
        let key = ChapterArtCache.key(primary: URL(string: "https://a.example/story"), secondary: [])
        let c = try ArtCandidate.dropped(TestImages.png(TestImages.make(width: 600, height: 600)), rank: 1, note: "dropped")
        try cache.store(.init(primary: URL(string: "https://a.example/story"), secondary: [], candidates: [c]), key: key)
        let back = try #require(cache.load(key: key))
        #expect(back.candidates.first?.origin == .dropped && back.candidates.first?.square == c.square)

        // a manifest written before `dropped` existed (only the older origins) still decodes
        let old = #"{"rank":1,"origin":"page","width":10,"height":10,"originalExtension":"png"}"#
        let o = try JSONDecoder().decode(ArtCandidate.self, from: Data(old.utf8))
        #expect(o.origin == .page)
    }

    @Test func copyPromptLabelEncodes() throws {
        let l = ChapterArtLabel(app: "CastSnip", window: "editor", action: .copyPrompt, chapterTitle: "Truck Brakes",
                                chapterURL: nil, topicHeading: nil, episode: "mostlysecurity468", offered: [], picked: nil)
        let json = String(decoding: try JSONEncoder().encode(l), as: UTF8.self)
        #expect(json.contains("\"copyPrompt\""))
    }
}
}   // ImageAnalysisTests
