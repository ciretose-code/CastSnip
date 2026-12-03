import CoreGraphics
import Foundation
import Testing
@testable import AutoEditChapterArt

extension ImageAnalysisTests {
struct ChapterArtStoreTests {
    func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("art-store-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func candidate(rank: Int, origin: ArtCandidate.Origin = .primary) throws -> ArtCandidate {
        let img = TestImages.make(width: 900, height: 600, subject: CGRect(x: 0.3, y: 0.3, width: 0.3, height: 0.3), seed: UInt64(rank))
        let png = TestImages.png(img)
        let (jpeg, plan) = try SquareCropper().square(img)
        return ArtCandidate(rank: rank, origin: origin, pageURL: URL(string: "https://a.example/story"), imageURL: URL(string: "https://a.example/\(rank).png"),
                            source: .article, alt: nil, width: 900, height: 600, originalExtension: "png", plan: plan, original: png, square: jpeg)
    }

    @Test func keyDependsOnLinksAndOrder() {
        let a = URL(string: "https://a.example/1")!, b = URL(string: "https://b.example/2")!
        #expect(ChapterArtCache.key(primary: a, secondary: [b]) == ChapterArtCache.key(primary: a, secondary: [b]))
        #expect(ChapterArtCache.key(primary: a, secondary: [b]) != ChapterArtCache.key(primary: b, secondary: [a]))
        #expect(ChapterArtCache.key(primary: a, secondary: []).count == 20)
    }

    @Test func storesAndLoadsCandidatesWithImagesAndHidden() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ChapterArtCache(directory: dir)
        let key = ChapterArtCache.key(primary: URL(string: "https://a.example/story"), secondary: [])
        let c1 = try candidate(rank: 1), c2 = try candidate(rank: 2, origin: .secondary)
        try cache.store(.init(primary: URL(string: "https://a.example/story"), secondary: [], candidates: [c1, c2], hidden: [2], errors: ["HTTP 403 for b.example"]), key: key)
        let back = try #require(cache.load(key: key))
        #expect(back.candidates.map(\.rank) == [1, 2])
        #expect(back.candidates[0].square == c1.square)
        #expect(back.candidates[1].original == c2.original)
        #expect(back.candidates[1].origin == .secondary)
        #expect(back.hidden == [2])
        #expect(back.errors.count == 1)
        // a candidate whose square is gone is dropped
        try FileManager.default.removeItem(at: cache.squareURL(key: key, rank: 1))
        #expect(cache.load(key: key)?.candidates.map(\.rank) == [2])
        cache.remove(key: key)
        #expect(cache.load(key: key) == nil)
    }

    @Test func labelsAppendAsJSONLinesWithoutImageData() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let c1 = try candidate(rank: 1), c2 = try candidate(rank: 2)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        try ChapterArtLabel(date: date, app: "CastSnip", window: "editor", action: .pick, chapterTitle: "Bees", chapterURL: "https://a.example/story",
                            topicHeading: "Bees and honey", episode: "468", offered: [c1, c2], picked: c2).append(in: dir)
        try ChapterArtLabel(date: date, app: "CastSnip", window: "metadata", action: .hide, chapterTitle: "Bees", chapterURL: nil,
                            topicHeading: nil, episode: nil, offered: [c1], picked: c1).append(in: dir)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        #expect(files.count == 1)
        let text = try String(contentsOf: files[0], encoding: .utf8)
        #expect(!text.contains("\"square\"") && !text.contains("\"original\""))
        let labels = try ChapterArtLabel.read(files[0])
        #expect(labels.map(\.action) == [.pick, .hide])
        #expect(labels[0].picked?.rank == 2)
        #expect(labels[0].offered.count == 2)
    }

    @Test func labelReadSkipsCorruptLines() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let c1 = try candidate(rank: 1)
        let label = ChapterArtLabel(app: "CastSnip", window: "editor", action: .pick, chapterTitle: "Bees", chapterURL: nil,
                                    topicHeading: nil, episode: nil, offered: [c1], picked: c1)
        try label.append(in: dir)
        let file = try #require(try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first)
        let h = try FileHandle(forWritingTo: file)
        try h.seekToEnd()
        try h.write(contentsOf: Data("{\"format\":\"autoedit-chapter-art-label\",\"act".utf8))
        try h.close()
        #expect(try ChapterArtLabel.read(file).count == 1)
    }
}
}   // ImageAnalysisTests
