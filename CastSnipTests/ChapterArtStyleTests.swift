//
//  ChapterArtStyleTests.swift
//  CastSnipTests
//
//  Settings → Chapter Art: Gemini, OpenAI and Copy Prompt use Style. Image Playground has its own short prompt.
//  Image Playground is the default source when it's available, and an image from its sheet joins
//  the strip as generated art and is picked. No network, no Image Playground.
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AutoEditChapterArt
import Foundation
import ImagePlayground
import Testing
@testable import CastSnip

@MainActor
struct ChapterArtStyleTests {
    private func model() throws -> (URL, ChapterArtModel, ChapterArtRequest) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chapter-art-style-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let m = ChapterArtModel(directory: dir, defaults: UserDefaults(suiteName: "chapter-art-style-\(UUID().uuidString)")!)
        m.fetcher = FakeArtWeb()
        let r = ChapterArtRequest(primary: nil, secondary: [], chapterTitle: "Truck Brakes",
                                  topicHeading: "A nearby phone could command vulnerable trailer brakes", window: "editor", episode: "test")
        return (dir, m, r)
    }

    @Test(.timeLimit(.minutes(1))) func imagePlaygroundIsTheDefaultSourceWhenAvailable() throws {
        let (dir, m, _) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        m.playgroundAvailable = { true }
        #expect(m.source == .imagePlayground && m.canGenerate())
        m.playgroundAvailable = { false }
        #expect(m.source == .api(.gemini) && !m.canGenerate())   // no key saved
        m.source = .api(.openai)
        #expect(m.source == .api(.openai) && m.provider == .openai)
        m.source = .imagePlayground
        m.playgroundAvailable = { true }
        #expect(m.source == .imagePlayground && ChapterArtModel.Source(rawValue: "imageplayground") == .imagePlayground)
        #expect(m.playgroundStyleID == "illustration" && m.playgroundStyle == .illustration)
    }

    @Test(.timeLimit(.minutes(1))) func styleSettingFeedsEveryPromptAndResets() throws {
        let (dir, m, r) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(m.isHouseStyle && m.prompt(for: r).text.contains(ArtPrompt.houseStyle))
        m.styleText = "Pencil sketch on cream paper. Loose lines."
        #expect(!m.isHouseStyle)
        #expect(m.prompt(for: r).text.contains("Pencil sketch on cream paper.") && !m.prompt(for: r).text.contains("#64349B"))
        #expect(m.chatPrompt(for: r).contains("Pencil sketch on cream paper."))
        #expect(m.playgroundConcepts(for: r) == ["Truck Brakes", "A nearby phone could command vulnerable trailer brakes", ArtPrompt.housePlaygroundPrompt])
        m.resetStyle()
        #expect(m.isHouseStyle && m.defaults.string(forKey: "chapterArt.style") == nil)
        m.styleText = "   "
        #expect(m.isHouseStyle)
    }

    @Test(.timeLimit(.minutes(1))) func playgroundPromptIsSeparateFromStyleAndResets() throws {
        let (dir, m, r) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(m.isHousePlaygroundPrompt && m.playgroundPromptText == ArtPrompt.housePlaygroundPrompt)
        m.playgroundPromptText = "Bold flat sticker art"
        #expect(!m.isHousePlaygroundPrompt && m.defaults.string(forKey: "chapterArt.playgroundPrompt") == "Bold flat sticker art")
        #expect(m.playgroundConcepts(for: r) == ["Truck Brakes", "A nearby phone could command vulnerable trailer brakes", "Bold flat sticker art"])
        #expect(m.prompt(for: r).text.contains(ArtPrompt.houseStyle) && !m.prompt(for: r).text.contains("sticker"))
        #expect(!m.chatPrompt(for: r).contains("sticker"))
        m.styleText = "Pencil sketch on cream paper. Loose lines."
        #expect(m.playgroundConcepts(for: r).last == "Bold flat sticker art")
        let added = try #require(m.addPlaygroundImage(FakeArtWeb.png(width: 1024, height: 1024, seed: 3), for: r))
        #expect(added.candidate.prompt?.hasSuffix("Bold flat sticker art") == true)
        m.resetPlaygroundPrompt()
        #expect(m.isHousePlaygroundPrompt && m.defaults.string(forKey: "chapterArt.playgroundPrompt") == nil)
        #expect(m.playgroundConcepts(for: r).last == ArtPrompt.housePlaygroundPrompt)
        #expect(m.styleText == "Pencil sketch on cream paper. Loose lines." && m.playgroundStyleID == "illustration")
        m.playgroundPromptText = "   "
        #expect(m.isHousePlaygroundPrompt)
    }

    @Test(.timeLimit(.minutes(1))) func playgroundPromptDraftStaysEmptyUntilCommitted() throws {
        let (dir, m, _) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        m.playgroundPromptText = "Bold flat sticker art"
        var draft = ChapterArtSettingsView.PlaygroundPromptDraft()
        #expect(draft.displayedText(in: m) == "Bold flat sticker art")

        draft.text = ""
        #expect(draft.displayedText(in: m).isEmpty)
        #expect(m.playgroundPromptText == "Bold flat sticker art")

        draft.text = "Watercolor"
        draft.commit(to: m)
        #expect(m.playgroundPromptText == "Watercolor")
        #expect(draft.text == nil)

        draft.text = ""
        draft.commit(to: m)
        #expect(m.defaults.string(forKey: "chapterArt.playgroundPrompt") == nil)
        #expect(draft.displayedText(in: m) == ArtPrompt.housePlaygroundPrompt)
    }

    @Test(.timeLimit(.minutes(1))) func imageFromThePlaygroundSheetJoinsTheStripAndIsPicked() throws {
        let (dir, m, r) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        m.playgroundStyleID = "sketch"
        let added = try #require(m.addPlaygroundImage(FakeArtWeb.png(width: 1024, height: 1024, seed: 9), for: r))
        #expect(added.candidate.origin == .generated && added.candidate.generator == "imageplayground:sketch")
        #expect(added.candidate.prompt?.contains("Truck Brakes") == true)
        #expect(m.candidates(r).contains { $0.rank == added.candidate.rank })
        #expect(FileManager.default.fileExists(atPath: added.url.path) && added.image.size.width > 0)
        #expect(m.addPlaygroundImage(Data("not an image".utf8), for: r) == nil)
        #expect(m.entry(r)?.message?.contains("Image Playground") == true)
    }
}
