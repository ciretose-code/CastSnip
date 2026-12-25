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
import SwiftUI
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
        let help = try #require(m.entry(r)?.generateHelp)
        #expect(help.contains("closed without an image") && help.contains("tap the wand once more") && help.contains("Copy Prompt"))
        m.source = .imagePlayground
        m.playgroundAvailable = { true }
        m.appleIntelligence = { .available }
        try #require(m.generateBlocker == nil && m.entry(r)?.generateHelp == help)
        #expect(m.startGenerating(r))
        #expect(m.entry(r)?.generateHelp == help)

        m.playgroundClosedWithoutImage(r)
        try #require(m.entry(r)?.generateHelp != nil)
        #expect(m.addPlaygroundImage(Data("not an image".utf8), for: r) == nil)
        #expect(m.entry(r)?.generateHelp == nil && m.entry(r)?.message != nil)

        m.playgroundClosedWithoutImage(r)
        try #require(m.entry(r)?.generateHelp != nil)
        m.reportPlaygroundFailure(r, "couldn't read the image it made.")
        #expect(m.entry(r)?.generateHelp == nil && m.entry(r)?.message != nil)

        m.playgroundClosedWithoutImage(r)
        try #require(m.entry(r)?.generateHelp != nil)
        _ = try #require(m.addPlaygroundImage(FakeArtWeb.png(width: 1024, height: 1024, seed: 4), for: r))
        #expect(m.entry(r)?.generateHelp == nil)
    }

    #if os(iOS)
    @Test(arguments: [false, true]) func playgroundImageGoesToTheCapturedChapterAfterTheSelectionChanges(closesFirst: Bool) async throws {
        let (dir, m, _) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        m.playgroundAvailable = { true }
        let file = AudioFile()
        let workspace = Workspace(defaults: m.defaults)
        let first = Chapter(title: "", url: "https://a.example/first", startTime: 0)
        let second = Chapter(title: "", url: "https://a.example/second", startTime: 10_000)
        file.podcast.chapters = [first, second]
        file.selectedChapter = first
        let titles = ChapterTitlesModel(directory: dir)
        let undo = UndoManager()
        undo.groupsByEvent = false
        let strip = ChapterArtSection.strip(for: first, in: file, workspace: workspace, titles: titles, model: m, undoManager: undo)
        let r = strip.request
        let url = dir.appendingPathComponent("playground.png")
        try FakeArtWeb.png(width: 1024, height: 1024, seed: 5).write(to: url)
        try #require(file.selectedChapter === first && strip.isInDocument())
        try #require(first.image == nil && second.image == nil && m.candidates(r).isEmpty && !undo.canUndo)
        m.playgroundStyleID = "sketch"
        m.playgroundPromptText = "Bold flat sticker art"
        try #require(m.playgroundConcepts(for: r) == ["Bold flat sticker art"] && m.playgroundStyleID == "sketch")

        let presenter = PlaygroundPresenter()
        presenter.open(strip.playgroundSession(model: m))
        let shown = try #require(presenter.presentation)
        try #require(presenter.isPresented)
        m.playgroundStyleID = "animation"
        m.playgroundPromptText = "Watercolor"
        try #require(m.playgroundStyleID == "animation" && m.playgroundConcepts(for: r) == ["Watercolor"])
        file.selectedChapter = second
        try #require(file.selectedChapter === second && strip.isInDocument())
        if closesFirst {
            presenter.didClose(shown)
            try #require(m.entry(r)?.generateHelp != nil)
        }
        undo.beginUndoGrouping()
        presenter.finish(url, for: shown)
        undo.endUndoGrouping()
        if !closesFirst {
            presenter.didClose(shown)
        }
        #expect(first.image != nil && second.image == nil)
        #expect(m.candidates(r).count == 1 && m.candidates(r).first?.prompt == "Bold flat sticker art")
        #expect(m.candidates(r).first?.generator == "imageplayground:sketch")
        #expect(undo.undoActionName == "Chapter Art" && m.entry(r)?.generateHelp == nil)
        try #require(undo.canUndo)
        undo.undo()
        #expect(first.image == nil)
        await m.work()
    }

    @Test(arguments: [false, true]) func playgroundImageIsDroppedWhenItsChapterIsGone(replacePodcast: Bool) throws {
        let (dir, m, _) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        m.playgroundAvailable = { true }
        let file = AudioFile()
        let workspace = Workspace(defaults: m.defaults)
        let podcast = file.podcast
        let chapter = Chapter(title: "", url: "https://a.example/story", startTime: 0)
        podcast.chapters = [chapter]
        let titles = ChapterTitlesModel(directory: dir)
        let undo = UndoManager()
        let strip = ChapterArtSection.strip(for: chapter, in: file, workspace: workspace, titles: titles, model: m, undoManager: undo)
        let r = strip.request
        let url = dir.appendingPathComponent("playground.png")
        try FakeArtWeb.png(width: 1024, height: 1024, seed: 6).write(to: url)
        try #require(strip.isInDocument() && chapter.image == nil && m.candidates(r).isEmpty)
        let presenter = PlaygroundPresenter()
        presenter.open(strip.playgroundSession(model: m))
        let shown = try #require(presenter.presentation)
        try #require(presenter.isPresented)

        let replacement = Chapter(title: "", url: chapter.url, startTime: 0, id: chapter.id)
        if replacePodcast { file.podcast = Podcast() }
        file.podcast.chapters = [replacement]
        try #require((file.podcast !== podcast) == replacePodcast && replacement.id == chapter.id)
        try #require(!file.podcast.chapters.contains { $0 === chapter } && !file.hasUnsavedChanges && !undo.canUndo)
        presenter.finish(url, for: shown)
        #expect(chapter.image == nil && replacement.image == nil)
        #expect(m.candidates(r).isEmpty && !file.hasUnsavedChanges && !undo.canUndo)
    }

    @Test func playgroundSessionKeepsItsConceptsAndStyle() throws {
        let (dir, m, _) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = AudioFile()
        let workspace = Workspace(defaults: m.defaults)
        let title = String(repeating: "x", count: 300)
        let chapter = Chapter(title: title, url: "https://a.example/story", startTime: 0)
        file.podcast.chapters = [chapter]
        let titles = ChapterTitlesModel(directory: dir)
        m.playgroundStyleID = "sketch"
        m.playgroundAvailable = { true }
        let strip = ChapterArtSection.strip(for: chapter, in: file, workspace: workspace, titles: titles, model: m, undoManager: nil)
        try #require(strip.request.chapterTitle == title && m.playgroundStyle == .sketch)
        let session = strip.playgroundSession(model: m)
        #expect(session.concepts == [title, ArtPrompt.housePlaygroundPrompt] && session.style == .sketch && session.available)

        chapter.title = "New title"
        m.playgroundPromptText = "Bold flat sticker art"
        m.playgroundStyleID = "animation"
        m.playgroundAvailable = { false }
        let changed = ChapterArtSection.strip(for: chapter, in: file, workspace: workspace, titles: titles, model: m, undoManager: nil)
        let newSession = changed.playgroundSession(model: m)
        try #require(newSession.concepts == ["New title", "Bold flat sticker art"] && newSession.style == .animation && !newSession.available)
        #expect(session.concepts == [title, ArtPrompt.housePlaygroundPrompt] && session.style == .sketch && session.available)
    }

    @Test func playgroundImageSurvivesAnInPlaceSave() async throws {
        let (dir, m, _) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = AudioFile()
        let workspace = Workspace(defaults: m.defaults)
        let podcast = file.podcast
        let chapter = Chapter(title: "", url: "https://a.example/story", startTime: 0)
        podcast.chapters = [chapter]
        let audio = dir.appendingPathComponent("episode.mp3")
        try Data([0xFF, 0xFB, 0x90, 0x00, 0x11, 0x22]).write(to: audio)
        podcast.url = audio
        let undo = UndoManager()
        undo.groupsByEvent = false
        let strip = ChapterArtSection.strip(for: chapter, in: file, workspace: workspace,
                                          titles: ChapterTitlesModel(directory: dir), model: m, undoManager: undo)
        let url = dir.appendingPathComponent("playground.png")
        try FakeArtWeb.png(width: 1024, height: 1024, seed: 8).write(to: url)
        let presenter = PlaygroundPresenter()
        try #require(strip.isInDocument() && m.candidates(strip.request).isEmpty && chapter.image == nil)
        presenter.open(strip.playgroundSession(model: m))
        let shown = try #require(presenter.presentation)
        let documentID = file.chapterDocumentID
        try file.save(to: audio, defaults: m.defaults)
        try #require(file.chapterDocumentID != documentID && file.podcast === podcast)
        try #require(podcast.chapters.contains { $0 === chapter })
        try #require(workspace.multitrack == nil && !file.isLoading && file.readOnlyReason == nil && !file.hasUnsavedChanges && !undo.canUndo)
        undo.beginUndoGrouping()
        presenter.finish(url, for: shown)
        undo.endUndoGrouping()
        #expect(strip.isInDocument())
        #expect(chapter.image != nil && m.candidates(strip.request).count == 1)
        #expect(undo.undoActionName == "Chapter Art")
        await m.work()
    }

    @Test func closingPlaygroundReportsOnlyWhenNoImageWasMade() throws {
        let presenter = PlaygroundPresenter()
        var images = 0, closes = 0
        let session = PlaygroundSession(concepts: ["First"], style: .sketch, available: true,
                                        onImage: { _ in images += 1 }, onCloseWithoutImage: { closes += 1 })
        let other = PlaygroundSession(concepts: ["Second"], style: .animation, available: true,
                                      onImage: { _ in Issue.record("Replaced the open session") },
                                      onCloseWithoutImage: { Issue.record("Replaced the open session") })
        presenter.open(session)
        let first = try #require(presenter.presentation)
        try #require(presenter.isPresented && first.session.concepts == ["First"])
        presenter.open(other)
        #expect(presenter.presentation?.id == first.id && presenter.presentation?.session.style == .sketch)
        presenter.didClose(first)
        #expect(images == 0 && closes == 1)

        presenter.open(session)
        let second = try #require(presenter.presentation)
        try #require(presenter.isPresented && second.session.concepts == ["First"] && second.id != first.id)
        presenter.finish(URL(fileURLWithPath: "/image.png"), for: second)
        try #require(images == 1)
        presenter.didClose(second)
        #expect(images == 1 && closes == 1)

        presenter.open(session)
        let third = try #require(presenter.presentation)
        try #require(presenter.isPresented && third.id != second.id)
        presenter.didClose(third)
        #expect(images == 1 && closes == 2)
    }

    @Test func latePlaygroundImageAndDismissalStayWithTheirPresentation() throws {
        let presenter = PlaygroundPresenter()
        var firstImages: [URL] = [], secondImages: [URL] = []
        var firstCloses = 0, secondCloses = 0
        let first = PlaygroundSession(concepts: ["First"], style: .sketch, available: true,
                                      onImage: { firstImages.append($0) }, onCloseWithoutImage: { firstCloses += 1 })
        let second = PlaygroundSession(concepts: ["Second"], style: .animation, available: true,
                                       onImage: { secondImages.append($0) }, onCloseWithoutImage: { secondCloses += 1 })
        presenter.open(first)
        let firstPresentation = try #require(presenter.presentation)
        let firstBinding = presenter.binding(for: firstPresentation)
        try #require(firstBinding.wrappedValue)
        firstBinding.wrappedValue = false
        try #require(!presenter.isPresented && firstCloses == 1 && firstImages.isEmpty)

        presenter.open(second)
        let secondPresentation = try #require(presenter.presentation)
        let secondBinding = presenter.binding(for: secondPresentation)
        try #require(secondBinding.wrappedValue && secondPresentation.id != firstPresentation.id)
        try #require(secondImages.isEmpty && secondCloses == 0)
        let url = URL(fileURLWithPath: "/first.png")
        presenter.finish(url, for: firstPresentation)
        #expect(firstImages == [url] && secondImages.isEmpty)
        firstBinding.wrappedValue = false
        #expect(!firstBinding.wrappedValue && secondBinding.wrappedValue && firstCloses == 1 && secondCloses == 0)
        secondBinding.wrappedValue = false
        #expect(!presenter.isPresented && secondCloses == 1 && secondImages.isEmpty)
    }

    @Test func onlyTheRequestedHostPresentsTheWindowSession() throws {
        let presenter = PlaygroundPresenter()
        let inspector = PlaygroundHost.inspector(UUID())
        let otherInspector = PlaygroundHost.inspector(UUID())
        let session = PlaygroundSession(concepts: ["Chapter"], style: .sketch, available: true,
                                        onImage: { _ in }, onCloseWithoutImage: {})
        presenter.open(session, at: inspector)
        let shown = try #require(presenter.presentation(for: inspector))
        let binding = presenter.binding(for: shown)
        try #require(binding.wrappedValue && shown.host == inspector)
        #expect(!presenter.binding(for: presenter.presentation(for: .window)).wrappedValue)
        #expect(!presenter.binding(for: presenter.presentation(for: otherInspector)).wrappedValue)
        presenter.open(session, at: .window)
        #expect(presenter.presentation(for: inspector)?.id == shown.id && binding.wrappedValue)
        presenter.inspectorDidDisappear(otherInspector)
        try #require(binding.wrappedValue)
        presenter.inspectorDidDisappear(inspector)
        try #require(!presenter.isPresented)
        presenter.open(session)
        let windowPresentation = try #require(presenter.presentation(for: .window))
        presenter.inspectorDidDisappear(inspector)
        #expect(presenter.binding(for: windowPresentation).wrappedValue && !binding.wrappedValue)
        #expect(presenter.presentation(for: inspector) == nil)
    }
    #endif
}
