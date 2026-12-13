//
//  ChapterArtTests.swift
//  CastSnipTests
//
//  Chapter art in both windows: candidates are found through a fake web (no network), cached,
//  picked into a kept JPEG, hidden and generated (a fake generator: no keys or Keychain), and
//  labelled; the editor's pick is undoable and reaches the mix's chapters on Mix & Finish.
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AutoEditChapterArt
import AutoEditKit
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import CastSnip

/// In-memory web: URL -> (body, content type); records requests.
final class FakeArtWeb: HTTPFetching, @unchecked Sendable {
    var pages: [String: (Data, String)] = [:]
    private let lock = NSLock()
    private var _gets: [String] = []
    var gets: [String] { lock.withLock { _gets } }

    func get(_ url: URL, accept: String) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { _gets.append(url.absoluteString) }
        guard let (body, type) = pages[url.absoluteString] else { throw FetchError.status(404, url) }
        return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": type])!)
    }

    func post(_ url: URL, headers: [String: String], body: Data) async throws -> (Data, HTTPURLResponse) {
        throw FetchError.status(500, url)
    }

    static func png(width: Int, height: Int, seed: UInt64) -> Data {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        var rng = seed
        func rand() -> Double { rng = rng &* 6364136223846793005 &+ 1442695040888963407; return Double(rng >> 33) / Double(1 << 31) }
        ctx.setFillColor(CGColor(red: 0.1, green: 0.12, blue: 0.15, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for _ in 0..<60 {
            ctx.setFillColor(CGColor(red: rand(), green: rand(), blue: rand(), alpha: 1))
            ctx.fill(CGRect(x: rand() * Double(width), y: rand() * Double(height), width: rand() * Double(width) / 3, height: rand() * Double(height) / 3))
        }
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }
}

struct FakeGenerator: ChapterArtGenerator {
    var provider: ArtProvider = .gemini
    var model = "fake-image"
    var fails: ArtGenerationError?
    func generate(_ prompt: ArtPrompt) async throws -> GeneratedArt {
        if let fails { throw fails }
        return GeneratedArt(data: FakeArtWeb.png(width: 1024, height: 1024, seed: 9), mimeType: "image/png", model: model, provider: provider)
    }
}

@MainActor
struct ChapterArtTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chapter-art-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func web() -> FakeArtWeb {
        let w = FakeArtWeb()
        w.pages["https://a.example/story"] = (Data("""
            <html><head><meta property="og:image" content="https://a.example/hero.png"><meta property="og:description" content="Lamps on lighthouses."></head>
            <body><article><img src="/inline.png" width="1200" height="800"></article></body></html>
            """.utf8), "text/html")
        w.pages["https://b.example/more"] = (Data("<html><body><main><img src=\"/b.png\" width=\"1000\" height=\"800\"></main></body></html>".utf8), "text/html")
        w.pages["https://a.example/hero.png"] = (FakeArtWeb.png(width: 1400, height: 900, seed: 1), "image/png")
        w.pages["https://a.example/inline.png"] = (FakeArtWeb.png(width: 1200, height: 800, seed: 2), "image/png")
        w.pages["https://b.example/b.png"] = (FakeArtWeb.png(width: 1000, height: 800, seed: 3), "image/png")
        return w
    }

    private func model(_ dir: URL, web: FakeArtWeb) -> ChapterArtModel {
        let defaults = UserDefaults(suiteName: "chapter-art-test-\(UUID().uuidString)")!
        let m = ChapterArtModel(directory: dir, defaults: defaults)
        m.fetcher = web
        m.makeGenerator = { _, _ in FakeGenerator() }
        return m
    }

    private func request(window: String = "metadata") -> ChapterArtRequest {
        ChapterArtRequest(primary: "https://a.example/story", secondary: ["https://a.example/story", "https://b.example/more", "not a link"],
                          chapterTitle: "Solar Lamps", topicHeading: "Lighthouse keepers adopt solar lamps", window: window, episode: "test")
    }

    @Test func requestsDedupeLinksAndFallBackToTheTopicsLinks() {
        let r = request()
        #expect(r.primary?.absoluteString == "https://a.example/story")
        #expect(r.secondary.map(\.absoluteString) == ["https://b.example/more"])
        let noChapterLink = ChapterArtRequest(primary: "", secondary: ["https://b.example/more"], chapterTitle: "X", topicHeading: nil, window: "editor", episode: nil)
        #expect(noChapterLink.primary?.absoluteString == "https://b.example/more" && noChapterLink.secondary.isEmpty)
        let none = ChapterArtRequest(primary: nil, secondary: [], chapterTitle: "Bees", topicHeading: nil, window: "editor", episode: nil)
        #expect(!none.hasLinks && none.key.hasPrefix("t") && none.key.count == 20)
        #expect(none.key != ChapterArtRequest(primary: nil, secondary: [], chapterTitle: "Wasps", topicHeading: nil, window: "editor", episode: nil).key)
    }

    @Test(.timeLimit(.minutes(1))) func findsInTheBackgroundThenReopensFromTheCacheWithoutTheNetwork() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = web()
        let m = model(dir, web: w)
        let r = request()
        m.load(r)
        #expect(m.entry(r)?.loading == true)
        await m.work()
        let found = m.candidates(r)
        #expect(found.count == 3)
        #expect(found.first?.origin == .primary)
        #expect(found.contains { $0.origin == .secondary }, "the topic's other link")
        #expect(m.entry(r)?.manifest?.pageDescription == "Lamps on lighthouses.")

        let quiet = FakeArtWeb()
        let again = model(dir, web: quiet)
        again.load(r)
        await again.work()
        #expect(again.candidates(r).map(\.rank) == found.map(\.rank))
        #expect(again.candidates(r).first?.square == found.first?.square)
        #expect(quiet.gets.isEmpty, "cached: no requests")
    }

    @Test(.timeLimit(.minutes(1))) func pickKeepsAJPEGAndHideAndGenerateAreLabelled() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let m = model(dir, web: web())
        let r = request()
        m.load(r)
        await m.work()
        let first = try #require(m.candidates(r).first)
        let (url, image) = try #require(m.pick(first, for: r))
        #expect(url == m.chosenURL(r, first))
        #expect(FileManager.default.fileExists(atPath: url.path) && image.size.width > 0)
        let (fitURL, _) = try #require(m.pick(first, for: r, fit: true))
        #expect(fitURL.lastPathComponent.hasSuffix("-fit.jpg"))

        m.hide(first, for: r)
        #expect(!m.candidates(r).contains { $0.rank == first.rank })
        #expect(m.candidates(r, includeHidden: true).count == 3 && m.hiddenCount(r) == 1)
        m.unhideAll(r)
        #expect(m.hiddenCount(r) == 0)

        // no key saved: Generate (with an API provider) is off; with one, generated art joins the strip, marked
        m.source = .api(.gemini)
        #expect(!m.canGenerate())
        m.defaults.set(true, forKey: "chapterArt.keySaved.gemini")
        #expect(m.canGenerate())
        m.generate(r)
        for _ in 0..<200 where m.entry(r)?.generating == true { try await Task.sleep(nanoseconds: 20_000_000) }
        let generated = try #require(m.candidates(r).last)
        #expect(generated.origin == .generated && generated.generator == "gemini:fake-image" && generated.rank == 4)
        m.makeGenerator = { _, _ in FakeGenerator(fails: .refused(.gemini, "no")) }
        m.generate(r)
        for _ in 0..<200 where m.entry(r)?.generating == true { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(m.entry(r)?.message?.isEmpty == false)
        #expect(m.candidates(r).count == 4)

        let files = try FileManager.default.contentsOfDirectory(at: m.labelsDirectory, includingPropertiesForKeys: nil)
        let labels = try ChapterArtLabel.read(try #require(files.first))
        #expect(labels.map(\.action) == [.pick, .pick, .hide, .unhide, .generate, .generate])
        #expect(labels[0].window == "metadata" && labels[0].offered.count == 3 && labels[0].picked?.rank == first.rank)
        #expect(labels.last?.error != nil)
    }

    @Test(.timeLimit(.minutes(1))) func metadataPickSetsTheChapterImage() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let m = model(dir, web: web())
        let r = request()
        m.load(r)
        await m.work()
        let c = try #require(m.candidates(r).first)
        let file = AudioFile()
        let chapter = Chapter(title: "Solar Lamps", url: "https://a.example/story", startTime: 1000)
        file.podcast.chapters = [chapter]
        let (_, image) = try #require(m.pick(c, for: r))
        file.setImage(image, for: chapter)
        #expect(chapter.image === image)
        #expect(file.hasUnsavedChanges)
    }

    // MARK: Hide This Art

    /// The chapter's current picture and the changes received from Hide This Art.
    private final class ArtChapter {
        var current: URL?
        var picks: [Int] = []
        var clears = 0
    }

    private func hideThisArt(_ m: ChapterArtModel, _ r: ChapterArtRequest, _ chapter: ArtChapter) -> ArtCandidate? {
        m.hideCurrent(r, isCurrent: { $0 == chapter.current }, onPick: { c, url, _ in
            chapter.picks.append(c.rank)
            chapter.current = url
        }, onClear: {
            chapter.clears += 1
            chapter.current = nil
        })
    }

    @Test(.timeLimit(.minutes(1))) func hideThisArtWalksTheStripWrapsAndEndsWithNoPicture() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let m = model(dir, web: web())
        let r = request()
        m.load(r)
        await m.work()
        let all = m.candidates(r)
        try #require(all.count == 3)
        let chapter = ArtChapter()
        chapter.current = try #require(m.pick(all[1], for: r)).url
        #expect(m.currentCandidate(r, isCurrent: { $0 == chapter.current })?.rank == all[1].rank)

        // Hiding the middle square uses the next one in strip order.
        #expect(hideThisArt(m, r, chapter)?.rank == all[1].rank)
        #expect(chapter.picks == [all[2].rank] && chapter.current == m.chosenURL(r, all[2]))
        #expect(!m.candidates(r).contains { $0.rank == all[1].rank } && m.hiddenCount(r) == 1)

        // Hiding the last square wraps to the first.
        #expect(hideThisArt(m, r, chapter)?.rank == all[2].rank)
        #expect(chapter.picks == [all[2].rank, all[0].rank] && chapter.current == m.chosenURL(r, all[0]))

        // Hiding the only visible square clears the chapter's picture.
        #expect(hideThisArt(m, r, chapter)?.rank == all[0].rank)
        #expect(chapter.clears == 1 && chapter.current == nil && chapter.picks.count == 2)
        #expect(m.candidates(r).isEmpty && m.hiddenCount(r) == 3)
        #expect(hideThisArt(m, r, chapter) == nil && chapter.clears == 1)

        let files = try FileManager.default.contentsOfDirectory(at: m.labelsDirectory, includingPropertiesForKeys: nil)
        let labels = try ChapterArtLabel.read(try #require(files.first))
        #expect(labels.filter { $0.action == .hide }.map { $0.picked?.rank } == [all[1].rank, all[2].rank, all[0].rank])
        #expect(labels.map { $0.action } == [.pick, .pick, .hide, .pick, .hide, .hide])

        m.unhideAll(r)
        #expect(m.candidates(r).map { $0.rank } == all.map { $0.rank })
    }

    @Test(.timeLimit(.minutes(1))) func hideThisArtSkipsHiddenSquaresAndCountsFittedAndCroppedPicks() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let m = model(dir, web: web())
        let r = request()
        m.load(r)
        await m.work()
        let all = m.candidates(r)
        try #require(all.count == 3)
        m.hide(all[1], for: r)
        let chapter = ArtChapter()
        chapter.current = try #require(m.pick(all[0], for: r, fit: true)).url
        #expect(hideThisArt(m, r, chapter)?.rank == all[0].rank && chapter.picks == [all[2].rank])

        let region = CGRect(x: 0, y: 0, width: 400, height: 400)
        let cropped = try #require(m.pickCrop(all[2], for: r, region: region)).url
        #expect(m.currentCandidate(r, isCurrent: { $0 == cropped })?.rank == all[2].rank)
    }

    @Test(.timeLimit(.minutes(1))) func hideThisArtDoesNothingWhenThePictureIsNotAVisibleCandidate() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let m = model(dir, web: web())
        let r = request()
        m.load(r)
        await m.work()
        let all = m.candidates(r)
        try #require(all.count == 3)
        let chapter = ArtChapter()

        // No picture.
        #expect(hideThisArt(m, r, chapter) == nil)
        // A file chosen elsewhere.
        let mine = dir.appendingPathComponent("mine.jpg")
        chapter.current = mine
        #expect(m.currentCandidate(r, isCurrent: { $0 == mine }) == nil)
        #expect(hideThisArt(m, r, chapter) == nil)
        // A candidate that is already hidden.
        chapter.current = try #require(m.pick(all[0], for: r)).url
        m.hide(all[0], for: r)
        #expect(hideThisArt(m, r, chapter) == nil)
        #expect(chapter.picks.isEmpty && chapter.clears == 0)
        #expect(m.hiddenCount(r) == 1)
        let files = try FileManager.default.contentsOfDirectory(at: m.labelsDirectory, includingPropertiesForKeys: nil)
        let labels = try ChapterArtLabel.read(try #require(files.first))
        #expect(labels.filter { $0.action == .hide }.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func hideThisArtChangesNothingWhenTheNextSquareCannotBeKept() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let m = model(dir, web: web())
        let r = request()
        m.load(r)
        await m.work()
        let all = m.candidates(r)
        try #require(all.count == 3)
        let chapter = ArtChapter()
        chapter.current = try #require(m.pick(all[0], for: r)).url

        let blocked = m.chosenURL(r, all[1])
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: blocked.appendingPathComponent("keep"))

        #expect(hideThisArt(m, r, chapter) == nil)
        #expect(chapter.picks.isEmpty && chapter.clears == 0 && chapter.current == m.chosenURL(r, all[0]))
        #expect(m.hiddenCount(r) == 0 && m.candidates(r).count == 3)
        #expect(m.entry(r)?.message?.hasPrefix("Couldn't keep the image") == true)
        #expect(m.currentCandidate(r, isCurrent: { $0 == chapter.current })?.rank == all[0].rank)
        let files = try FileManager.default.contentsOfDirectory(at: m.labelsDirectory, includingPropertiesForKeys: nil)
        let labels = try ChapterArtLabel.read(try #require(files.first))
        #expect(!labels.contains { $0.action == .hide })

        try FileManager.default.removeItem(at: blocked)
        #expect(hideThisArt(m, r, chapter)?.rank == all[0].rank && chapter.picks == [all[1].rank] && m.hiddenCount(r) == 1)
    }

    @Test(.timeLimit(.minutes(1))) func hideThisArtIgnoresAKeptFileWhoseRankNowNamesAnotherImage() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = web()
        let m = model(dir, web: w)
        let r = request()
        m.load(r)
        await m.work()
        try #require(m.candidates(r).count == 3)
        let a = try #require(m.addOwnImage(FakeArtWeb.png(width: 1024, height: 1024, seed: 7), for: r))
        let b = try #require(m.addOwnImage(FakeArtWeb.png(width: 1024, height: 1024, seed: 8), for: r))
        let chapter = ArtChapter()
        chapter.current = a.url
        #expect(m.currentCandidate(r, isCurrent: { $0 == chapter.current })?.rank == a.candidate.rank)

        w.pages["https://b.example/more"] = nil
        m.findAgain(r)
        await m.work()
        let now = m.candidates(r)
        try #require(now.count == 4)
        #expect(now[3].rank == a.candidate.rank && now[3].square == b.candidate.square)

        #expect(m.currentCandidate(r, isCurrent: { $0 == chapter.current }) == nil)
        #expect(hideThisArt(m, r, chapter) == nil && chapter.picks.isEmpty && chapter.clears == 0 && m.hiddenCount(r) == 0)

        chapter.current = try #require(m.pick(now[2], for: r)).url
        #expect(m.currentCandidate(r, isCurrent: { $0 == chapter.current })?.rank == now[2].rank)
    }

    // MARK: Editor

    private func loadedEditor(_ dir: URL) async throws -> (MultitrackEditorModel, UndoManager) {
        let rate = 8000.0
        let tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        let model = MultitrackEditorModel()
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        model.importTracks([a, b], restore: false)
        for _ in 0..<200 where model.status != .ready {
            if case .failed(let msg) = model.status { Issue.record("import failed: \(msg)"); break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
        return (model, undo)
    }

    @Test(.timeLimit(.minutes(1))) func editorPickIsUndoableAndReachesTheMixChapters() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let art = model(dir, web: web())
        let r = request(window: "editor")
        art.load(r)
        await art.work()
        let c = try #require(art.candidates(r).first)
        let (url, _) = try #require(art.pick(c, for: r))

        let (editor, undo) = try await loadedEditor(dir)
        func step(_ action: () -> Void) { undo.beginUndoGrouping(); action(); undo.endUndoGrouping() }
        step { editor.addChapterAtPlayhead() }
        var mark = try #require(editor.chapters.first)
        step { editor.moveChapter(mark.id, toOutput: editor.frame(5), commit: true) }
        step { editor.renameChapter(mark.id, to: "Solar Lamps") }
        mark = try #require(editor.chapters.first)
        step { editor.setChapterArt(mark.id, path: url.path, source: c.origin.rawValue, imageURL: c.imageURL?.absoluteString) }
        #expect(editor.chapters.first?.artPath == url.path && editor.chapters.first?.artSource == "primary")
        undo.undo()
        #expect(editor.chapters.first?.artPath == nil)
        undo.redo()
        #expect(editor.chapters.first?.artPath == url.path)

        let mix = dir.appendingPathComponent("mix.wav")
        var done = false
        editor.export(.mix(url: mix)) { _ in done = true }
        for _ in 0..<300 where !done {
            if case .failed(let msg) = editor.status { Issue.record("export failed: \(msg)"); break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let side = try ChapterSidecar.read(ChapterSidecar.url(forMix: mix))
        #expect(side.chapters.map(\.image) == [nil, url.path])
        let chapters = try await AudioMarkerImporter.chapters(from: mix, durationMillis: 20_000)
        AudioFile.applyChapterLinks(to: chapters, mix: mix)
        #expect(chapters.count == 2)
        #expect(chapters[0].image == nil && chapters[1].image != nil)
    }
}

@MainActor
struct ChapterArtWindowFinderTests {
    @Test func eachWindowHasItsOwnStripsAndSnapshotter() async throws {
        let first = ChapterArtModel.windowFinder()
        let second = ChapterArtModel.windowFinder()
        #expect(first !== second)
        let snapA = try #require(first.snapshotter as? WebPageSnapshotter)
        let snapB = try #require(second.snapshotter as? WebPageSnapshotter)
        #expect(snapA !== snapB)

        let request = ChapterArtRequest(
            primary: nil, secondary: [], chapterTitle: "Window A only",
            topicHeading: nil, window: "metadata", episode: "a"
        )
        first.load(request)
        await first.work()
        #expect(first.entry(request) != nil)
        #expect(second.entry(request) == nil)
    }

    @Test func windowFindersReadTheSameSettings() {
        let suite = "CastSnip.ChapterArtWindow.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let first = ChapterArtModel(directory: FileManager.default.temporaryDirectory, defaults: defaults)
        let second = ChapterArtModel(directory: FileManager.default.temporaryDirectory, defaults: defaults)
        first.provider = .openai
        #expect(second.provider == .openai)
    }
}
