import Testing
import Foundation
@testable import CastSnip

struct AudioFilePolicyTests {

    @Test func cannotSaveInPlaceWhenURLIsNil() {
        let audioFile = AudioFile()
        #expect(!audioFile.canSaveInPlace(to: nil))
    }

    @Test func cannotSaveInPlaceInsideContentsResources() {
        let audioFile = AudioFile()
        let bundled = URL(fileURLWithPath: "/Applications/CastSnip.app/Contents/Resources/intro.mp3")
        #expect(!audioFile.canSaveInPlace(to: bundled))
    }

    @Test func canSaveInPlaceToATempMP3OutsideTheBundle() {
        let audioFile = AudioFile()
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-policy-\(UUID().uuidString).mp3")
        #expect(audioFile.canSaveInPlace(to: temp))
    }

    @Test func cannotSaveInPlaceToWavEvenOutsideTheBundle() {
        let audioFile = AudioFile()
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-policy-\(UUID().uuidString).wav")
        #expect(!audioFile.canSaveInPlace(to: temp))
    }

    @Test func closeDocumentClearsSelectionErrorDirtyFlagAndChapters() {
        let audioFile = AudioFile()
        let chapter = Chapter(title: "Intro", startTime: 0, endTime: 4_000)
        audioFile.podcast.chapters = [chapter]
        audioFile.selectedChapter = chapter
        audioFile.selectedChapters = [chapter]
        audioFile.errorMessage = "Failed to load audio file."
        audioFile.markAsModified()

        audioFile.closeDocument()

        #expect(audioFile.selectedChapter == nil)
        #expect(audioFile.selectedChapters.isEmpty)
        #expect(audioFile.errorMessage == nil)
        #expect(audioFile.hasUnsavedChanges == false)
        #expect(audioFile.podcast.chapters.isEmpty)
    }

    @MainActor @Test func openingAnotherEpisodeClearsTheChapterSelection() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = dir.appendingPathComponent("first.wav")
        let second = dir.appendingPathComponent("second.wav")
        try ProductionAudioFixtures.writeSineWAV(to: first, duration: 1)
        try ProductionAudioFixtures.writeSineWAV(to: second, duration: 1)
        let audio = AudioFile()
        await audio.loadPodcast(from: first)
        try #require(audio.podcast.file != nil)
        let chapter = Chapter(title: "First", startTime: 0, endTime: 1000)
        audio.podcast.chapters = [chapter]
        audio.selectedChapters = [chapter]
        try #require(audio.selectedChapter === chapter)
        await audio.loadPodcast(from: second)
        try #require(audio.podcast.file != nil && audio.podcast.url == second)
        #expect(audio.selectedChapters.isEmpty)
    }

    @Test func selectedChaptersHoldsMultipleWhileSelectedChapterStaysThePrimary() {
        let audioFile = AudioFile()
        let intro = Chapter(title: "Intro", startTime: 0, endTime: 4_000)
        let ads = Chapter(title: "Ads", startTime: 4_000, endTime: 8_000)
        let talk = Chapter(title: "Talk", startTime: 8_000, endTime: 12_000)
        audioFile.podcast.chapters = [intro, ads, talk]

        audioFile.selectedChapters = [ads, intro]

        #expect(audioFile.selectedChapters.count == 2)
        #expect(audioFile.selectedChapters.contains(intro))
        #expect(audioFile.selectedChapters.contains(ads))
        #expect(audioFile.selectedChapter === intro)
    }

    @Test func settingSelectedChapterReplacesMultiSelectionWithOneChapter() {
        let audioFile = AudioFile()
        let intro = Chapter(title: "Intro", startTime: 0, endTime: 4_000)
        let ads = Chapter(title: "Ads", startTime: 4_000, endTime: 8_000)
        let talk = Chapter(title: "Talk", startTime: 8_000, endTime: 12_000)
        audioFile.podcast.chapters = [intro, ads, talk]
        audioFile.selectedChapters = [intro, ads]

        audioFile.selectedChapter = talk

        #expect(audioFile.selectedChapter === talk)
        #expect(audioFile.selectedChapters == [talk])
    }

    @Test func clearingSelectedChapterClearsMultiSelection() {
        let audioFile = AudioFile()
        let intro = Chapter(title: "Intro", startTime: 0, endTime: 4_000)
        let ads = Chapter(title: "Ads", startTime: 4_000, endTime: 8_000)
        audioFile.podcast.chapters = [intro, ads]
        audioFile.selectedChapters = [intro, ads]

        audioFile.selectedChapter = nil

        #expect(audioFile.selectedChapter == nil)
        #expect(audioFile.selectedChapters.isEmpty)
    }

    @Test func selectNeighborMovesNextAndPreviousAcrossThreeChapters() {
        let audioFile = AudioFile()
        let intro = Chapter(title: "Intro", startTime: 0, endTime: 4_000)
        let ads = Chapter(title: "Ads", startTime: 4_000, endTime: 8_000)
        let talk = Chapter(title: "Talk", startTime: 8_000, endTime: 12_000)
        audioFile.podcast.chapters = [intro, ads, talk]
        audioFile.selectedChapter = intro

        audioFile.selectNeighbor(going: .next)
        #expect(audioFile.selectedChapter === ads)

        audioFile.selectNeighbor(going: .next)
        #expect(audioFile.selectedChapter === talk)

        audioFile.selectNeighbor(going: .previous)
        #expect(audioFile.selectedChapter === ads)

        audioFile.selectNeighbor(going: .previous)
        #expect(audioFile.selectedChapter === intro)
    }
}
