//
//  ChapterArtOwnImageTests.swift
//  CastSnipTests
//
//  Using the Gemini app / ChatGPT subscription instead of an API key: Copy Prompt copies exactly
//  the prompt Generate would send (plus a chat-app line and the article link), and an image
//  dropped or pasted onto the strip joins it as "Yours", is cached, and is picked. No network.
//

import AppKit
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

        let board = NSPasteboard(name: NSPasteboard.Name("chapter-art-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        m.copyPrompt(r, pasteboard: board)
        let copied = try #require(board.string(forType: .string))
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
        m.copyPrompt(r, pasteboard: NSPasteboard(name: NSPasteboard.Name("chapter-art-test-\(UUID().uuidString)")))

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

        let board = NSPasteboard(name: NSPasteboard.Name("chapter-art-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setData(png, forType: .png)
        #expect(ArtDrop.imageData(from: board) == png)
        board.clearContents()
        board.setString("no image", forType: .string)
        #expect(ArtDrop.imageData(from: board) == nil)
    }
}
