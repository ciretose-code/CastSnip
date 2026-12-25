//
//  ChapterArtOwnImageTests.swift
//  CastSnipTests
//
//  Using the Gemini app / ChatGPT subscription instead of an API key: Copy Prompt copies exactly
//  the prompt Generate would send (plus a chat-app line and the article link), and an image
//  dropped or pasted onto the strip joins it as "Yours", is cached, and is picked. No network.
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AutoEditChapterArt
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import CastSnip

/// A fake generator that remembers the prompt it was given.
final class PromptRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _prompt: ArtPrompt?
    var prompt: ArtPrompt? { lock.withLock { _prompt } }
    func record(_ p: ArtPrompt) { lock.withLock { _prompt = p } }
}

struct RecordingGenerator: ChapterArtGenerator {
    let recorder: PromptRecorder
    var provider: ArtProvider = .gemini
    var model = "fake"
    func generate(_ prompt: ArtPrompt) async throws -> GeneratedArt {
        recorder.record(prompt)
        return GeneratedArt(data: FakeArtWeb.png(width: 512, height: 512, seed: 3), mimeType: "image/png", model: "fake", provider: provider)
    }
}

private actor DelayedArtWeb: HTTPFetching {
    let web: FakeArtWeb
    private(set) var requested = false
    private var released = false

    init(_ web: FakeArtWeb) { self.web = web }

    func get(_ url: URL, accept: String) async throws -> (Data, HTTPURLResponse) {
        requested = true
        while !released { try await Task.sleep(for: .milliseconds(10)) }
        return try await web.get(url, accept: accept)
    }

    func post(_ url: URL, headers: [String: String], body: Data) async throws -> (Data, HTTPURLResponse) {
        try await web.post(url, headers: headers, body: body)
    }

    func release() { released = true }
}

@MainActor
struct ChapterArtOwnImageTests {
    private func setup() throws -> (URL, ChapterArtModel, ChapterArtRequest) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chapter-art-own-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let m = ChapterArtModel(directory: dir, defaults: UserDefaults(suiteName: "chapter-art-own-\(UUID().uuidString)")!)
        let w = FakeArtWeb()
        w.pages["https://a.example/story"] = (Data("""
            <html><head><meta property="og:image" content="https://a.example/hero.png"><meta property="og:description" content="Lamps on lighthouses."></head>
            <body><article><img src="/inline.png" width="1200" height="800"></article></body></html>
            """.utf8), "text/html")
        w.pages["https://a.example/hero.png"] = (FakeArtWeb.png(width: 1200, height: 630, seed: 1), "image/png")
        w.pages["https://a.example/inline.png"] = (FakeArtWeb.png(width: 1200, height: 800, seed: 2), "image/png")
        m.fetcher = w
        let r = ChapterArtRequest(primary: "https://a.example/story", secondary: [], chapterTitle: "Solar Lamps",
                                  topicHeading: "Lighthouse keepers adopt solar lamps", window: "metadata", episode: "test")
        return (dir, m, r)
    }

    private func labels(_ m: ChapterArtModel) throws -> [ChapterArtLabel] {
        let files = try FileManager.default.contentsOfDirectory(at: m.labelsDirectory, includingPropertiesForKeys: nil)
        return try ChapterArtLabel.read(try #require(files.first))
    }

    /// A rejected metadata paste: help and an alert on iPad, the strip's message on the Mac.
    private func checkRejectedPaste(_ m: ChapterArtModel, _ r: ChapterArtRequest, _ kind: PlatformPasteboard.ContentKind) throws {
        #if os(macOS)
        #expect(m.entry(r)?.message == "The clipboard has no image to use." && m.entry(r)?.pasteHelp == nil)
        #else
        let help = ChapterArtModel.pasteHelpText(for: kind)
        #expect(m.entry(r)?.pasteHelp == help)
        let notice = try #require(DialogCenter.shared.current)
        #expect(notice.title == "No Image Pasted" && notice.message == help)
        DialogCenter.shared.dismiss(notice.id)
        #endif
    }

    @Test(.timeLimit(.minutes(1))) func copyPromptIsTheGeneratePromptForAChatApp() async throws {
        let (dir, m, r) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        m.load(r)
        await m.work()
        #expect(m.entry(r)?.manifest?.pageDescription == "Lamps on lighthouses.")

        let recorder = PromptRecorder()
        m.makeGenerator = { _, _ in RecordingGenerator(recorder: recorder) }
        m.source = .api(.gemini)
        m.generate(r)
        for _ in 0..<200 where m.entry(r)?.generating == true { try await Task.sleep(nanoseconds: 20_000_000) }
        let sent = try #require(recorder.prompt)
        #expect(sent == m.prompt(for: r), "Generate and Copy Prompt build the prompt in one place")

        let board = PlatformPasteboard.unique()
        defer { board.release() }
        m.copyPrompt(r, pasteboard: board)
        let copied = try #require(board.string)
        #expect(copied == sent.chatText(articleURL: "https://a.example/story"))
        #expect(copied.hasPrefix(ArtPrompt.chatPrefix) && copied.contains(sent.text) && copied.hasSuffix("Article: https://a.example/story"))
        #expect(m.entry(r)?.notice == ChapterArtModel.copiedNotice)
        #expect(try labels(m).last?.action == .copyPrompt)
    }

    @Test(.timeLimit(.minutes(1))) func droppedImageJoinsTheStripAsYoursIsPickedAndCached() async throws {
        let (dir, m, r) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        m.load(r)
        await m.work()
        let found = m.candidates(r).count
        m.copyPrompt(r, pasteboard: PlatformPasteboard.unique())

        let added = try #require(m.addOwnImage(FakeArtWeb.png(width: 900, height: 600, seed: 5), for: r))
        #expect(added.candidate.origin == .dropped && added.candidate.rank == found + 1)
        #expect(m.candidates(r).last?.origin == .dropped)
        #expect(added.url == m.chosenURL(r, added.candidate) && FileManager.default.fileExists(atPath: added.url.path))
        #expect(added.image.size.width == added.image.size.height)
        #expect(m.entry(r)?.notice == nil, "the copied-prompt hint goes once an image is used")
        let last = try #require(try labels(m).last)
        #expect(last.action == .pick && last.picked?.origin == "dropped")

        // cached (written in the background): a fresh model reads it back without the network
        let key = r.key
        for _ in 0..<200 where m.cache.load(key: key)?.candidates.contains(where: { $0.origin == .dropped }) != true {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let again = ChapterArtModel(directory: dir, defaults: UserDefaults(suiteName: "chapter-art-own-\(UUID().uuidString)")!)
        again.fetcher = FakeArtWeb()
        again.load(r)
        await again.work()
        #expect(again.candidates(r).last?.origin == .dropped)
        #expect(again.candidates(r).last?.square == added.candidate.square)

        // Find Again keeps your own images
        m.findAgain(r)
        await m.work()
        #expect(m.candidates(r).contains { $0.origin == .dropped })

        // not an image: nothing added, a message instead
        #expect(m.addOwnImage(Data("not an image".utf8), for: r) == nil)
        #expect(m.entry(r)?.message?.isEmpty == false)
    }

    @Test(.timeLimit(.minutes(1))) func readsImagesFromDropsAndTheClipboard() async throws {
        let png = FakeArtWeb.png(width: 400, height: 300, seed: 7)
        let data = NSItemProvider(item: png as NSData, typeIdentifier: UTType.png.identifier)
        #expect(await ArtDrop.imageData(from: [data]) == png)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("drop-\(UUID().uuidString).png")
        try png.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let fromFile = try #require(NSItemProvider(contentsOf: file))
        #expect(await ArtDrop.imageData(from: [fromFile]) == png)

        let text = NSItemProvider(item: "hello" as NSString, typeIdentifier: UTType.plainText.identifier)
        #expect(await ArtDrop.imageData(from: [text]) == nil)

        let board = PlatformPasteboard.unique()
        defer { board.release() }
        board.setImageData(png, type: .png)
        #expect(ArtDrop.imageData(from: board) == png)
        board.setString("no image")
        #expect(ArtDrop.imageData(from: board) == nil)
    }

    @Test func pastingOnTheChapterPictureIsOneUndoableChangeAndJoinsTheStrip() async throws {
        let (dir, m, _) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = AudioFile()
        let chapter = Chapter(title: "Solar Lamps", startTime: 0, endTime: 10_000, podcastDuration: 10_000)
        file.podcast.chapters = [chapter]
        let titles = ChapterTitlesModel(directory: dir)
        let r = ChapterArtSection.request(for: chapter, in: file, titles: titles)
        let undo = UndoManager()
        undo.groupsByEvent = false
        let board = PlatformPasteboard.unique()
        defer { board.release() }
        func paste() async {
            undo.beginUndoGrouping()
            await ChapterArtSection.pasteImage(for: chapter, in: file, titles: titles, model: m, undoManager: undo, from: board)
            undo.endUndoGrouping()
        }

        board.setImageData(FakeArtWeb.png(width: 900, height: 600, seed: 5), type: .png)
        try #require(board.contentKind == .image && chapter.image == nil && m.candidates(r).isEmpty)
        try #require(!file.hasUnsavedChanges && !undo.canUndo)
        m.playgroundClosedWithoutImage(r)
        try #require(m.entry(r)?.generateHelp != nil)
        await paste()
        let pasted = try #require(chapter.image)
        let square = try #require(m.candidates(r).last)
        #expect(square.origin == .dropped && m.candidates(r).count == 1)
        #expect(m.pickedImages[chapter.id]?.url == m.chosenURL(r, square))
        #expect(file.hasUnsavedChanges && undo.undoActionName == "Chapter Art")
        #expect(m.entry(r)?.generateHelp == nil)
        undo.undo()
        #expect(chapter.image == nil && !undo.canUndo)
        undo.redo()
        #expect(chapter.image === pasted)

        board.setString("no image")
        try #require(board.contentKind == .text)
        await paste()
        #expect(chapter.image === pasted && m.candidates(r).count == 1)
        try checkRejectedPaste(m, r, .text)
        await m.work()
    }

    @Test(.timeLimit(.minutes(1))) func pastingBeforeTheStripAppearsKeepsCachedCandidatesAndEarlierPick() async throws {
        let (dir, m, _) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = AudioFile()
        let chapter = Chapter(title: "Solar Lamps", url: "https://a.example/story", startTime: 0, endTime: 10_000, podcastDuration: 10_000)
        file.podcast.chapters = [chapter]
        let titles = ChapterTitlesModel(directory: dir)
        let r = ChapterArtSection.request(for: chapter, in: file, titles: titles)
        let previous = try ArtCandidate.dropped(FakeArtWeb.png(width: 900, height: 600, seed: 1), rank: 1)
        try m.cache.store(.init(primary: r.primary, secondary: r.secondary, candidates: [previous], hidden: [1]), key: r.key)
        let pick = try #require(m.pick(previous, for: r))
        chapter.image = pick.image
        let original = try Data(contentsOf: pick.url)
        let web = FakeArtWeb()
        m.fetcher = web
        let board = PlatformPasteboard.unique()
        defer { board.release() }
        board.setImageData(FakeArtWeb.png(width: 900, height: 600, seed: 5), type: .png)
        try #require(m.entry(r) == nil && m.cache.load(key: r.key)?.candidates.first?.rank == 1)
        try #require(board.contentKind == .image && chapter.image === pick.image)
        await ChapterArtSection.pasteImage(for: chapter, in: file, titles: titles, model: m, undoManager: nil, from: board)
        await m.work()

        let candidates = m.candidates(r, includeHidden: true)
        #expect(candidates.map { $0.rank } == [1, 2])
        #expect(candidates.first?.square == previous.square && m.hiddenCount(r) == 1)
        #expect(m.pickedImages[chapter.id]?.url != pick.url && chapter.image !== pick.image)
        #expect(try Data(contentsOf: pick.url) == original)
        #expect(m.cache.load(key: r.key)?.candidates.map { $0.rank } == [1, 2])
        #expect(web.gets.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func pastingDuringLookupJoinsTheFoundImagesAndSurvivesReopening() async throws {
        let (dir, m, r) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        let board = PlatformPasteboard.unique()
        defer { board.release() }
        board.setImageData(FakeArtWeb.png(width: 900, height: 600, seed: 5), type: .png)
        m.load(r)
        try #require(m.entry(r)?.loading == true && m.candidates(r).isEmpty && board.contentKind == .image)
        let added = try #require(await m.pasteOwnImage(for: r, from: board))
        board.setImageData(FakeArtWeb.png(width: 900, height: 600, seed: 6), type: .png)
        let second = try #require(await m.pasteOwnImage(for: r, from: board))
        await m.work()
        let candidates = m.candidates(r)
        #expect(candidates.count == 4 && candidates.suffix(2).allSatisfy { $0.origin == .dropped })
        #expect(candidates.map { $0.rank } == [1, 2, 3, 4] && added.candidate.rank == 3 && second.candidate.rank == 4)
        #expect(candidates.suffix(2).map { $0.square } == [added.candidate.square, second.candidate.square])
        #expect(try Data(contentsOf: added.url) == added.candidate.square)
        #expect(try Data(contentsOf: second.url) == second.candidate.square)

        let again = ChapterArtModel(directory: dir, defaults: m.defaults)
        let web = FakeArtWeb()
        again.fetcher = web
        again.load(r)
        await again.work()
        #expect(again.candidates(r).map { $0.square } == candidates.map { $0.square })
        #expect(web.gets.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func delayedMetadataPasteKeepsNewerArtwork(fromStrip: Bool) async throws {
        let (dir, m, _) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = AudioFile()
        let chapter = Chapter(title: "Solar Lamps", url: "https://a.example/story", startTime: 0)
        file.podcast.chapters = [chapter]
        let titles = ChapterTitlesModel(directory: dir)
        let r = ChapterArtSection.request(for: chapter, in: file, titles: titles)
        let undo = UndoManager()
        let board = PlatformPasteboard.unique()
        defer { board.release() }
        board.setImageData(FakeArtWeb.png(width: 900, height: 600, seed: 5), type: .png)
        let newer = try #require(PlatformImage(data: FakeArtWeb.png(width: 900, height: 600, seed: 6)))
        let delayed = DelayedArtWeb(try #require(m.fetcher as? FakeArtWeb))
        defer { Task { await delayed.release() } }
        if fromStrip {
            m.load(r)
            await m.work()
            try #require(!m.candidates(r).isEmpty)
        }
        m.fetcher = delayed
        if fromStrip { m.findAgain(r) }
        let workspace = Workspace(defaults: m.defaults)
        let strip = ChapterArtSection.strip(for: chapter, in: file, workspace: workspace, titles: titles, model: m, undoManager: undo)
        try #require(board.contentKind == .image && chapter.image == nil && !undo.canUndo)
        let revision = chapter.artworkRevision
        let paste = Task {
            if fromStrip { await strip.onPaste(board) }
            else { await ChapterArtSection.pasteImage(for: chapter, in: file, titles: titles, model: m, undoManager: undo, from: board) }
        }
        for _ in 0..<200 {
            if chapter.artworkRevision != revision, await delayed.requested { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(chapter.artworkRevision != revision && m.entry(r)?.loading == true)
        try #require(await delayed.requested)
        chapter.image = newer   // not through setArt, which would write to the shared autofill store
        try #require(chapter.image === newer)
        await delayed.release()
        await paste.value
        await m.work()
        #expect(chapter.image === newer && m.pickedImages[chapter.id] == nil)
        #expect(!undo.canUndo)
        #expect(!m.candidates(r).contains { $0.origin == .dropped })
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func delayedStripPasteDoesNotEditDetachedChapter(replacePodcast: Bool) async throws {
        let (dir, m, _) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = AudioFile()
        let chapter = Chapter(title: "Solar Lamps", url: "https://a.example/story", startTime: 0)
        file.podcast.chapters = [chapter]
        let podcast = file.podcast
        let titles = ChapterTitlesModel(directory: dir)
        let r = ChapterArtSection.request(for: chapter, in: file, titles: titles)
        let undo = UndoManager()
        let board = PlatformPasteboard.unique()
        defer { board.release() }
        board.setImageData(FakeArtWeb.png(width: 900, height: 600, seed: 5), type: .png)
        m.load(r)
        await m.work()
        try #require(!m.candidates(r).isEmpty && board.contentKind == .image && chapter.image == nil)
        let delayed = DelayedArtWeb(try #require(m.fetcher as? FakeArtWeb))
        defer { Task { await delayed.release() } }
        m.fetcher = delayed
        m.findAgain(r)
        let workspace = Workspace(defaults: m.defaults)
        let strip = ChapterArtSection.strip(for: chapter, in: file, workspace: workspace, titles: titles, model: m, undoManager: undo)
        let revision = chapter.artworkRevision
        let paste = Task { await strip.onPaste(board) }
        for _ in 0..<200 {
            if chapter.artworkRevision != revision, await delayed.requested { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(chapter.artworkRevision != revision && m.entry(r)?.loading == true)
        try #require(await delayed.requested)
        let replacement = Chapter(title: "New", id: chapter.id)
        if replacePodcast { file.podcast = Podcast() }
        file.podcast.chapters = [replacement]
        try #require((file.podcast !== podcast) == replacePodcast)
        try #require(!file.podcast.chapters.contains { $0 === chapter } && !file.hasUnsavedChanges && !undo.canUndo)
        await delayed.release()
        await paste.value
        await m.work()
        #expect(chapter.image == nil && replacement.image == nil && !file.hasUnsavedChanges)
        #expect(m.pickedImages[chapter.id] == nil && !undo.canUndo)
        #expect(!m.candidates(r).contains { $0.origin == .dropped })
    }

    @Test(.timeLimit(.minutes(1))) func aPasteWithoutAnImageKeepsAnEarlierPendingPaste() async throws {
        let (dir, m, _) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = AudioFile()
        let chapter = Chapter(title: "", url: "https://a.example/story", startTime: 0)
        file.podcast.chapters = [chapter]
        let titles = ChapterTitlesModel(directory: dir)
        let r = ChapterArtSection.request(for: chapter, in: file, titles: titles)
        let board = PlatformPasteboard.unique(), empty = PlatformPasteboard.unique()
        defer { board.release(); empty.release() }
        board.setImageData(FakeArtWeb.png(width: 900, height: 600, seed: 5), type: .png)
        empty.setString("no image")
        try #require(board.contentKind == .image && empty.contentKind == .text)
        let delayed = DelayedArtWeb(try #require(m.fetcher as? FakeArtWeb))
        defer { Task { await delayed.release() } }
        m.fetcher = delayed
        let paste = Task {
            await ChapterArtSection.pasteImage(for: chapter, in: file, titles: titles, model: m, undoManager: nil, from: board)
        }
        for _ in 0..<200 {
            if await delayed.requested { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await delayed.requested)
        try #require(chapter.image == nil && m.entry(r)?.loading == true)
        await ChapterArtSection.pasteImage(for: chapter, in: file, titles: titles, model: m, undoManager: nil, from: empty)
        try checkRejectedPaste(m, r, .text)
        try #require(chapter.image == nil)
        await delayed.release()
        await paste.value
        await m.work()
        #expect(chapter.image != nil && m.candidates(r).last?.origin == .dropped)
        #expect(m.entry(r)?.pasteHelp == nil)
    }

    @Test func aPasteWithNothingUsableSaysWhatIsOnTheClipboard() async throws {
        let (dir, m, _) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        let web = try #require(m.fetcher as? FakeArtWeb)
        let file = AudioFile()
        let chapter = Chapter(title: "Solar Lamps", url: "https://a.example/story", startTime: 0)
        file.podcast.chapters = [chapter]
        let titles = ChapterTitlesModel(directory: dir)
        let r = ChapterArtSection.request(for: chapter, in: file, titles: titles)
        let undo = UndoManager()
        let advice = " Copy the image itself, then choose Paste Image again."
        try #require(m.entry(r) == nil && web.gets.isEmpty)
        try #require(chapter.image == nil && m.candidates(r).isEmpty && !undo.canUndo && !file.hasUnsavedChanges)
        // The link leads straight to an image the fake web would serve.
        let cases: [(fill: (PlatformPasteboard) -> Void, kind: PlatformPasteboard.ContentKind, found: String)] = [
            ({ _ in }, .empty, "The clipboard is empty."),
            ({ $0.setLink("https://a.example/hero.png") }, .link, "The clipboard has a link, not an image."),
            ({ $0.setString("private words") }, .text, "The clipboard has text, not an image."),
            ({ $0.setImageData(Data("damaged".utf8), type: .png) }, .image, "The clipboard's image couldn't be read. If asked, allow the paste."),
        ]
        for c in cases {
            let board = PlatformPasteboard.unique()
            defer { board.release() }
            c.fill(board)
            try #require(board.contentKind == c.kind && ArtDrop.imageData(from: board) == nil)
            await ChapterArtSection.pasteImage(for: chapter, in: file, titles: titles, model: m, undoManager: undo, from: board)
            try checkRejectedPaste(m, r, c.kind)
            #expect(ChapterArtModel.pasteHelpText(for: c.kind) == c.found + advice)
            #expect(chapter.image == nil && m.candidates(r).isEmpty && !undo.canUndo && !file.hasUnsavedChanges)
        }
        #expect(web.gets.isEmpty, "a link is never fetched")
    }

    #if os(iOS)
    @Test(.timeLimit(.minutes(1))) func pasteHelpOutlastsTheLookupAndGoesOnceArtIsUsed() async throws {
        let (dir, m, r) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = PlatformPasteboard.unique(), image = PlatformPasteboard.unique()
        defer { link.release(); image.release() }
        link.setLink("https://a.example/share")
        image.setImageData(FakeArtWeb.png(width: 900, height: 600, seed: 5), type: .png)
        try #require(link.contentKind == .link && image.contentKind == .image)
        let help = ChapterArtModel.pasteHelpText(for: .link)
        m.load(r)
        try #require(m.entry(r)?.loading == true && m.entry(r)?.pasteHelp == nil)
        let rejectedDuringLookup = await m.pasteOwnImage(for: r, from: link) == nil
        #expect(rejectedDuringLookup)
        try #require(m.entry(r)?.pasteHelp == help)
        await m.work()
        try #require(m.entry(r)?.loading == false)
        #expect(m.entry(r)?.pasteHelp == help)

        let found = try #require(m.candidates(r).first)
        _ = try #require(m.pick(found, for: r))
        #expect(m.entry(r)?.pasteHelp == nil)

        let rejectedBeforePaste = await m.pasteOwnImage(for: r, from: link) == nil
        #expect(rejectedBeforePaste)
        try #require(m.entry(r)?.pasteHelp == help)
        _ = try #require(await m.pasteOwnImage(for: r, from: image))
        #expect(m.entry(r)?.pasteHelp == nil)

        let rejectedBeforeClear = await m.pasteOwnImage(for: r, from: link) == nil
        #expect(rejectedBeforeClear)
        try #require(m.entry(r)?.pasteHelp == help)
        m.clearPasteHelp(r)
        #expect(m.entry(r)?.pasteHelp == nil)

        let rejectedBeforeCopy = await m.pasteOwnImage(for: r, from: link) == nil
        try #require(rejectedBeforeCopy && m.entry(r)?.pasteHelp == help)
        let prompt = PlatformPasteboard.unique()
        defer { prompt.release() }
        m.copyPrompt(r, pasteboard: prompt)
        #expect(m.entry(r)?.pasteHelp == nil && m.entry(r)?.notice == ChapterArtModel.copiedNotice)
        await m.work()
    }

    @Test(arguments: [false, true])
    func everyRejectedMetadataPasteShowsAnAlert(fromTiles: Bool) async throws {
        try #require(DialogCenter.shared.current == nil)
        let (dir, m, _) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = AudioFile()
        let chapter = Chapter(title: "Solar Lamps", url: "https://a.example/story", startTime: 0)
        file.podcast.chapters = [chapter]
        let titles = ChapterTitlesModel(directory: dir)
        let r = ChapterArtSection.request(for: chapter, in: file, titles: titles)
        let workspace = Workspace(defaults: m.defaults)
        let strip = ChapterArtSection.strip(for: chapter, in: file, workspace: workspace, titles: titles, model: m, undoManager: nil)
        if fromTiles {
            m.load(r)
            await m.work()
            try #require(!m.candidates(r).isEmpty)
        }
        let board = PlatformPasteboard.unique()
        defer { board.release() }
        board.setLink("https://a.example/share")
        try #require(board.contentKind == .link && ArtDrop.imageData(from: board) == nil)
        for _ in 0..<2 {
            if fromTiles { await strip.onPaste(board) }
            else {
                await ChapterArtSection.pasteImage(for: chapter, in: file, titles: titles, model: m, undoManager: nil, from: board)
            }
            try checkRejectedPaste(m, r, .link)
            #expect(DialogCenter.shared.current == nil)
        }
    }
    #endif

    #if os(macOS)
    @Test func aRejectedPasteReplacesTheDropMessage() async throws {
        let (dir, m, r) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        m.reportUnusableDrop(r)
        try #require(m.entry(r)?.message == "That drop had no image. Drag the image itself (or its file) onto the strip.")
        let board = PlatformPasteboard.unique()
        defer { board.release() }
        board.setString("no image")
        try #require(board.contentKind == .text && ArtDrop.imageData(from: board) == nil)
        let rejected = await m.pasteOwnImage(for: r, from: board) == nil
        #expect(rejected)
        #expect(m.entry(r)?.message == "The clipboard has no image to use." && m.entry(r)?.pasteHelp == nil)
    }
    #endif
}
