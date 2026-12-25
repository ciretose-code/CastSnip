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
import AutoEditKit
import Foundation
import ImagePlayground
import Security
import Testing
@testable import CastSnip

@MainActor
struct ChapterArtStyleTests {
    private func model(environment: [String: String] = [:]) throws -> (URL, ChapterArtModel, ChapterArtRequest) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chapter-art-style-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let m = ChapterArtModel(directory: dir, defaults: UserDefaults(suiteName: "chapter-art-style-\(UUID().uuidString)")!, environment: environment)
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

    @Test(.timeLimit(.minutes(1))) func generateOpensImagePlaygroundOnlyWhenItIsReadyAndOtherwiseSaysWhy() async throws {
        let (dir, m, r) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        m.source = .imagePlayground
        m.playgroundAvailable = { true }
        m.appleIntelligence = { .available }
        try #require(m.canGenerate() && m.entry(r)?.generateHelp == nil)
        #expect(m.startGenerating(r) && m.entry(r)?.generateHelp == nil)
        #expect(m.playgroundConcepts(for: r).first == "Truck Brakes")

        for reason in [UnavailableReason.appleIntelligenceNotEnabled, .deviceNotEligible] {
            m.appleIntelligence = { .unavailable(reason) }
            try #require(m.canGenerate(), "Image Playground still reports itself available")
            #expect(!m.startGenerating(r))
            #expect(m.entry(r)?.generateHelp?.contains(reason.description) == true)
        }
        for reason in [UnavailableReason.modelNotReady, .other("unknown")] {
            m.appleIntelligence = { .unavailable(reason) }
            try #require(m.canGenerate(), "Image Playground is available independently of the language model")
            #expect(m.startGenerating(r) && m.entry(r)?.generateHelp == nil)
        }

        m.playgroundAvailable = { false }
        #expect(!m.startGenerating(r))
        #expect(m.entry(r)?.generateHelp == ChapterArtModel.playgroundUnavailable)

        let board = PlatformPasteboard.unique()
        defer { board.release() }
        m.copyPrompt(r, pasteboard: board)
        #expect(m.entry(r)?.generateHelp == nil && m.entry(r)?.notice == ChapterArtModel.copiedNotice)

        m.source = .api(.gemini)
        try #require(!m.canGenerate())
        #expect(!m.startGenerating(r))
        #expect(m.entry(r)?.generateHelp == "No \(ArtProvider.gemini.displayName) key is saved.")
        #expect(m.entry(r)?.generating != true)

        m.defaults.set(true, forKey: "chapterArt.keySaved.gemini")
        m.makeGenerator = { _, _ in FakeGenerator() }
        #expect(!m.startGenerating(r), "a keyed service has no sheet")
        #expect(m.entry(r)?.generating == true && m.entry(r)?.generateHelp == nil)
        for _ in 0..<200 where m.entry(r)?.generating == true { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(m.candidates(r).last?.origin == .generated)
    }

    @Test func unavailablePlaygroundOnAnUnsupportedDeviceExplainsEligibility() throws {
        let (dir, m, r) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        m.source = .imagePlayground
        m.playgroundAvailable = { false }
        m.appleIntelligence = { .unavailable(.deviceNotEligible) }
        try #require(m.appleIntelligence().reason == .deviceNotEligible && !m.canGenerate())
        let explanation = "Image Playground can't open. \(UnavailableReason.deviceNotEligible.description)"
        #expect(m.generateBlocker == explanation)
        #expect(!m.startGenerating(r))
        #expect(m.entry(r)?.generateHelp == explanation)
    }

    @Test(.timeLimit(.minutes(1))) func generateNamesBothMissingSourcesWhenNoneWasChosen() async throws {
        let (dir, m, r) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        m.playgroundAvailable = { false }
        try #require(m.defaults.string(forKey: "chapterArt.source") == nil && !m.canGenerate())
        m.load(r)
        try #require(m.entry(r)?.loading == true)
        #expect(!m.startGenerating(r))
        let help = try #require(m.entry(r)?.generateHelp)
        #expect(help.contains("Image Playground isn't available") && help.contains(ArtProvider.gemini.displayName))
        await m.work()
        #expect(m.entry(r)?.loading == false && m.entry(r)?.generateHelp == help)
    }

    @Test(.timeLimit(.minutes(1))) func missingKeychainKeyOffersRecoveryEvenWithSavedFlag() async throws {
        let (dir, m, r) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        m.source = .api(.gemini)
        m.defaults.set(true, forKey: "chapterArt.keySaved.gemini")
        m.makeGenerator = { provider, _ in throw ArtGenerationError.missingKey(provider) }
        try #require(m.canGenerate() && m.generateBlocker == nil)
        #expect(!m.startGenerating(r))
        try #require(m.entry(r)?.generating == true)
        for _ in 0..<200 where m.entry(r)?.generating == true { try await Task.sleep(nanoseconds: 20_000_000) }
        try #require(m.entry(r)?.generating == false)
        #expect(!m.defaults.bool(forKey: "chapterArt.keySaved.gemini"))
        #expect(m.entry(r)?.generateHelp == "No \(ArtProvider.gemini.displayName) key is saved.")
        #if os(iOS)
        #expect(m.entry(r)?.message == nil)
        #endif
        m.keychainWrite = { _, _ in errSecSuccess }
        try #require(m.saveKey("AIza-test", for: .gemini))
        #expect(m.entry(r)?.generateHelp == nil)
    }

    @Test(.timeLimit(.minutes(1))) func temporaryKeychainReadFailureKeepsSavedKeyAvailableForRetry() async throws {
        let (dir, m, r) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        m.source = .api(.gemini)
        m.defaults.set(true, forKey: "chapterArt.keySaved.gemini")
        let failure = ArtGenerationError.keychainReadFailed(.gemini, errSecAuthFailed)
        m.makeGenerator = { _, _ in throw failure }
        try #require(m.canGenerate() && m.generateBlocker == nil)
        #expect(!m.startGenerating(r))
        try #require(m.entry(r)?.generating == true)
        for _ in 0..<200 where m.entry(r)?.generating == true { try await Task.sleep(nanoseconds: 20_000_000) }
        try #require(m.entry(r)?.generating == false && m.entry(r)?.message == failure.localizedDescription)
        #expect(m.defaults.bool(forKey: "chapterArt.keySaved.gemini") && m.hasKey(.gemini) && m.canGenerate())
        #expect(m.entry(r)?.generateHelp == nil)
        m.makeGenerator = { _, _ in FakeGenerator() }
        #expect(!m.startGenerating(r))
        try #require(m.entry(r)?.generating == true)
        for _ in 0..<200 where m.entry(r)?.generating == true { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(m.candidates(r).last?.origin == .generated)
        await m.work()
    }

    @Test func configurationHelpFollowsSavedKeysAndSourceChanges() throws {
        let (dir, m, r) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        m.source = .api(.gemini)
        try #require(!m.canGenerate())
        #expect(!m.startGenerating(r))
        try #require(m.entry(r)?.generateHelp == "No \(ArtProvider.gemini.displayName) key is saved.")
        m.keychainWrite = { _, _ in errSecSuccess }
        try #require(m.saveKey("AIza-test", for: .gemini) && m.canGenerate())
        #expect(m.entry(r)?.generateHelp == nil)

        m.source = .api(.openai)
        try #require(!m.canGenerate())
        #expect(!m.startGenerating(r))
        try #require(m.entry(r)?.generateHelp == "No \(ArtProvider.openai.displayName) key is saved.")
        m.source = .api(.gemini)
        #expect(m.canGenerate() && m.entry(r)?.generateHelp == nil)
    }

    #if os(macOS)
    @Test(arguments: ArtProvider.allCases) func keyAvailabilityUsesInjectedEnvironment(_ provider: ArtProvider) throws {
        let (dir, m, _) = try model(environment: [provider.environmentKey: "test-key"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let (emptyDir, empty, _) = try model()
        defer { try? FileManager.default.removeItem(at: emptyDir) }
        m.source = .api(provider)
        empty.source = .api(provider)
        try #require(!m.defaults.bool(forKey: "chapterArt.keySaved.\(provider.rawValue)") && !empty.defaults.bool(forKey: "chapterArt.keySaved.\(provider.rawValue)"))
        #expect(m.hasKey(provider) && m.canGenerate())
        #expect(!empty.hasKey(provider) && !empty.canGenerate())
    }
    #endif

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

    @Test func closingThePlaygroundSheetWithoutAnImageLeavesHelpUntilAnImageArrives() throws {
        let (dir, m, r) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        try #require(m.entry(r)?.generateHelp == nil)
        m.playgroundClosedWithoutImage(r)
        #expect(m.entry(r)?.generateHelp?.contains("closed without an image") == true)
        _ = try #require(m.addPlaygroundImage(FakeArtWeb.png(width: 1024, height: 1024, seed: 4), for: r))
        #expect(m.entry(r)?.generateHelp == nil)
    }
}
