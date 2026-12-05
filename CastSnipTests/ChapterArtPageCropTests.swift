//
//  ChapterArtPageCropTests.swift
//  CastSnipTests
//
//  The "Page" candidate (a fake snapshotter: no WebKit or network) and the hand crop: the
//  snapshot joins the strip after the article images and is cached; a crop keeps its own JPEG,
//  is labelled with its region, and the crop sheet's geometry stays square and inside the image.
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AutoEditChapterArt
import CoreGraphics
import Foundation
import Testing
@testable import CastSnip

@MainActor
final class FakeSnapshotter: PageSnapshotting {
    var calls: [URL] = []
    var fails = false

    func snapshot(_ url: URL) async throws -> PageSnapshot {
        calls.append(url)
        if fails { throw PageSnapshotError.timedOut }
        guard let image = ArtImage.decode(FakeArtWeb.png(width: 2000, height: 2600, seed: 7)) else { throw PageSnapshotError.empty }
        return PageSnapshot(image: image, square: CGRect(x: 0, y: 0, width: 2000, height: 2000))
    }
}

@MainActor
struct ChapterArtPageCropTests {
    private func setup() throws -> (URL, ChapterArtModel, FakeSnapshotter, ChapterArtRequest) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chapter-art-page-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let web = FakeArtWeb()
        web.pages["https://a.example/story"] = (Data("""
            <html><head><meta property="og:image" content="https://a.example/hero.png"></head><body><article><h1>Lamps</h1></article></body></html>
            """.utf8), "text/html")
        web.pages["https://a.example/hero.png"] = (FakeArtWeb.png(width: 1400, height: 900, seed: 1), "image/png")
        let m = ChapterArtModel(directory: dir, defaults: UserDefaults(suiteName: "chapter-art-page-\(UUID().uuidString)")!)
        m.fetcher = web
        let snap = FakeSnapshotter()
        m.snapshotter = snap
        let r = ChapterArtRequest(primary: "https://a.example/story", secondary: [], chapterTitle: "Solar Lamps",
                                  topicHeading: nil, window: "metadata", episode: "test")
        return (dir, m, snap, r)
    }

    @Test(.timeLimit(.minutes(1))) func pageSnapshotJoinsTheStripAfterTheImagesAndIsCached() async throws {
        let (dir, m, snap, r) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        m.load(r)
        await m.work()
        let found = m.candidates(r)
        #expect(found.map(\.origin) == [.primary, .page])
        let page = try #require(found.last)
        #expect(page.rank == 2 && page.pageURL?.absoluteString == "https://a.example/story" && !page.original.isEmpty)
        let square = try #require(ArtImage.decode(page.square))
        #expect(square.width == square.height)
        #expect(snap.calls.count == 1)

        // Reopened from the cache: the page candidate is there, no second snapshot.
        let again = ChapterArtModel(directory: dir, defaults: UserDefaults(suiteName: "chapter-art-page-\(UUID().uuidString)")!)
        let snap2 = FakeSnapshotter()
        again.snapshotter = snap2
        again.fetcher = FakeArtWeb()
        again.load(r)
        await again.work()
        #expect(again.candidates(r).map(\.origin) == [.primary, .page])
        #expect(snap2.calls.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aFailedSnapshotIsQuietlySkipped() async throws {
        let (dir, m, snap, r) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        snap.fails = true
        m.load(r)
        await m.work()
        #expect(m.candidates(r).map(\.origin) == [.primary])
        #expect(m.entry(r)?.message == nil && m.entry(r)?.snapshotting == false)
    }

    @Test(.timeLimit(.minutes(1))) func handCropKeepsItsOwnJPEGAndIsLabelled() async throws {
        let (dir, m, _, r) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        m.load(r)
        await m.work()
        let c = try #require(m.candidates(r).first)
        let region = CGRect(x: 100, y: 50, width: 700, height: 700)
        let (url, image) = try #require(m.pickCrop(c, for: r, region: region))
        #expect(url == m.cropURL(r, c, region: region) && url.lastPathComponent.contains("-crop-100-50-700-700"))
        #expect(FileManager.default.fileExists(atPath: url.path) && image.size.width == image.size.height)
        #expect(m.pickedURLs(r, c).contains(url))
        let other = try #require(m.pickCrop(c, for: r, region: CGRect(x: 0, y: 0, width: 800, height: 800)))
        #expect(other.url != url && FileManager.default.fileExists(atPath: url.path), "the earlier crop stays for undo")
        #expect(m.pickCrop(c, for: r, region: CGRect(x: 0, y: 0, width: 20, height: 20)) == nil)
        #expect(m.entry(r)?.message?.isEmpty == false)

        let files = try FileManager.default.contentsOfDirectory(at: m.labelsDirectory, includingPropertiesForKeys: nil)
        let labels = try ChapterArtLabel.read(try #require(files.first))
        #expect(labels.map(\.crop) == [[100, 50, 700, 700], [0, 0, 800, 800]])
    }

    @Test func cropGeometryStaysSquareAndInside() {
        let bounds = CGSize(width: 1000, height: 600)
        let r = CGRect(x: 100, y: 100, width: 300, height: 300)
        #expect(CropGeometry.moved(r, by: CGSize(width: 2000, height: -500), in: bounds) == CGRect(x: 700, y: 0, width: 300, height: 300))
        let bigger = CropGeometry.resized(r, corner: .bottomRight, by: CGSize(width: 150, height: 20), square: true, in: bounds)
        #expect(bigger == CGRect(x: 100, y: 100, width: 450, height: 450))
        let capped = CropGeometry.resized(r, corner: .bottomRight, by: CGSize(width: 900, height: 900), square: true, in: bounds)
        #expect(capped == CGRect(x: 100, y: 100, width: 500, height: 500), "the bottom edge limits a square")
        let fromTopLeft = CropGeometry.resized(r, corner: .topLeft, by: CGSize(width: 250, height: 250), square: true, in: bounds)
        #expect(fromTopLeft.maxX == 400 && fromTopLeft.maxY == 400 && fromTopLeft.width == CropGeometry.minimumSide)
        let free = CropGeometry.resized(r, corner: .topRight, by: CGSize(width: 100, height: -50), square: false, in: bounds)
        #expect(free == CGRect(x: 100, y: 50, width: 400, height: 350))
        #expect(CropGeometry.centredSquare(in: bounds) == CGRect(x: 200, y: 0, width: 600, height: 600))
    }

    @Test func cropSheetStartsAtTheAutomaticSquare() throws {
        let image = try #require(ArtImage.decode(FakeArtWeb.png(width: 1400, height: 900, seed: 1)))
        let plan = try JSONDecoder().decode(SquareCropper.Plan.self, from: Data(
            #"{"mode":"crop","x":300,"y":0,"side":900,"sourceWidth":1400,"sourceHeight":900,"textCut":0}"#.utf8))
        let c = ArtCandidate(rank: 1, origin: .primary, pageURL: nil, imageURL: nil, source: nil, alt: nil, width: 1400, height: 900,
                             originalExtension: "png", plan: plan, original: Data(), square: Data())
        #expect(ChapterArtCropSheet.initialRegion(for: c, in: image) == CGRect(x: 300, y: 0, width: 900, height: 900))
        var fitted = c
        fitted.plan?.mode = .fit
        #expect(ChapterArtCropSheet.initialRegion(for: fitted, in: image) == CGRect(x: 250, y: 0, width: 900, height: 900))
    }

    /// Real WebKit on a local page (no network). Opt-in: CASTSNIP_WEBKIT_TESTS=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CASTSNIP_WEBKIT_TESTS"] == "1"), .timeLimit(.minutes(1)))
    func webKitSnapshotsALocalPage() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("page-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let page = dir.appendingPathComponent("page.html")
        try Data("<html><body style='background:#fff'><nav>menu</nav><article><h1>Headline</h1><p>Text</p></article></body></html>".utf8).write(to: page)
        let shot = try await WebPageSnapshotter().snapshot(page)
        #expect([1000, 2000].contains(shot.image.width) && shot.square.width == shot.square.height)
    }
}
