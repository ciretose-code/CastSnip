import Foundation
import Observation
import SwiftUI
import Synchronization
import Testing
#if os(macOS)
import AppKit
#else
import UIKit
import AutoEditKit
#endif
@testable import CastSnip

@MainActor
struct EditDraftTests {
    private struct Sandbox {
        let root: URL
        let imported: URL
        let drafts: EditDrafts
    }

    /// A window's open state, as the app keeps it.
    @MainActor
    private final class Window {
        var document = DocumentOpenState()

        func route(_ audioFile: AudioFile, drafts: EditDrafts, dialogs: DialogCenter) -> DocumentLoad.Route {
            DocumentLoad.Route(document: { self.document }, setDocument: { self.document = $0 },
                               audioFile: audioFile, drafts: drafts, dialogs: dialogs)
        }
    }

    private func sandbox() throws -> Sandbox {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("drafts-\(UUID().uuidString)", isDirectory: true)
        let imported = root.appendingPathComponent("Imported", isDirectory: true)
        try FileManager.default.createDirectory(at: imported, withIntermediateDirectories: true)
        let drafts = EditDrafts(folder: root.appendingPathComponent("Drafts", isDirectory: true),
                               importedDirectory: imported)
        return Sandbox(root: root, imported: imported, drafts: drafts)
    }

    private func wav(_ name: String, in directory: URL, seconds: Double = 1) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: url)
        try ProductionAudioFixtures.writeSineWAV(to: url, duration: seconds)
        return url
    }

    private func mp3(in directory: URL) throws -> URL {
        let sample = try #require(Bundle(for: AudioFile.self).url(forResource: "intro", withExtension: "mp3")
                                  ?? Bundle.main.url(forResource: "intro", withExtension: "mp3"))
        let url = directory.appendingPathComponent("draft sample.mp3")
        try FileManager.default.copyItem(at: sample, to: url)
        return url
    }

    private func open(_ url: URL, _ drafts: EditDrafts) async -> (AudioFile, EditDrafts.LoadOutcome) {
        let file = AudioFile()
        await file.loadPodcast(from: url)
        return (file, drafts.didLoad(file, from: url))
    }

    private func tapImported(_ entry: ImportedFile, in store: ImportedFilesStore,
                             audioFile: AudioFile, dialogs: DialogCenter) async throws {
        let route = Window().route(audioFile, drafts: store.drafts, dialogs: dialogs)
        var selection: Set<URL> = []
        var load: Task<Void, Never>?
        store.tapEpisode(entry, selecting: false, selection: &selection) { load = route.open($0) }
        let task = try #require(load)
        await task.value
    }

    private func reopenSession(_ audioFile: AudioFile, drafts: EditDrafts, dialogs: DialogCenter,
                               defaults: UserDefaults) async throws -> URL {
        let window = Window()
        let load = try #require(window.route(audioFile, drafts: drafts, dialogs: dialogs)
            .restoreSession(hasMultitrack: false, defaults: defaults))
        await load.value
        return try #require(window.document.fileURL)
    }

    private func openInWindow(_ url: URL, _ audioFile: AudioFile, drafts: EditDrafts, dialogs: DialogCenter) async {
        await Window().route(audioFile, drafts: drafts, dialogs: dialogs).open(url).value
    }

    private func edit(_ file: AudioFile, title: String, chapter: String) {
        file.getTitle().wrappedValue = title
        file.podcast.chapters = [Chapter(title: chapter, url: "https://example.com/c",
                                         startTime: 100, endTime: 500, podcastDuration: 1000)]
        file.markAsModified()
    }

    private func draftTitle(_ drafts: EditDrafts, _ url: URL) -> String? {
        storedDraft(drafts, url)?.title
    }

    private struct Bitmap: Equatable { let width: Int; let height: Int; let bytes: [UInt8] }

    /// The picture's pixels in sRGB, for comparing a restored picture with the original.
    private func bitmap(_ image: PlatformImage?) -> Bitmap? {
        guard let cg = image?.cgImageValue, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: cg.width, height: cg.height,
                                          bitsPerComponent: 8, bytesPerRow: cg.width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            return true
        }
        return drawn ? Bitmap(width: cg.width, height: cg.height, bytes: bytes) : nil
    }

    private func storedDraft(_ drafts: EditDrafts, _ url: URL) -> EditDraft? {
        if case .draft(let draft) = drafts.stored(for: url) { return draft }
        return nil
    }

    private func scratchEntries(_ drafts: EditDrafts) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: drafts.folder.path)) ?? [])
            .filter { $0.hasPrefix(EditDrafts.scratchPrefix) }
    }

    /// A draft as earlier versions wrote it: one JSON file, text only.
    private struct TextOnlyDraft: Encodable {
        struct Marker: Encodable {
            var title: String, url: String, startTime: UInt32, endTime: UInt32, isHidden: Bool, elementID: String
            var sourceIdentity: Chapter.SourceIdentity?
        }
        var file: EditDraft.FileIdentity
        var title: String, episode: String, summary: String, artist: String, year: String
        var chapters: [Marker]
    }

    private func writeTextOnlyDraft(for file: AudioFile, at url: URL, _ drafts: EditDrafts) throws {
        let p = file.podcast
        let draft = TextOnlyDraft(file: try drafts.identity(of: url), title: p.title, episode: p.episode,
                                  summary: p.summary, artist: p.artist, year: p.year,
                                  chapters: p.chapters.map { .init(title: $0.title, url: $0.url, startTime: $0.startTime,
                                                                    endTime: $0.endTime, isHidden: $0.isHidden,
                                                                    elementID: $0.elementID, sourceIdentity: $0.sourceIdentity) })
        try FileManager.default.createDirectory(at: drafts.folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(draft).write(to: drafts.draftURL(for: url))
    }

    @Test(arguments: [false, true])
    func unchangedCheckpointsKeepTheDraftChangeDate(textOnly: Bool) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("episode.wav", in: s.imported)
        let (file, outcome) = await open(url, s.drafts)
        try #require(outcome == .none && !file.hasUnsavedChanges)
        file.getTitle().wrappedValue = "Changed title"
        let json = s.drafts.draftFolder(for: url).appendingPathComponent(EditDrafts.draftFileName)
        let oldDate = Date(timeIntervalSince1970: 2000.1234567)
        let timestamp: Date
        if textOnly {
            try writeTextOnlyDraft(for: file, at: url, s.drafts)
            let text = s.drafts.draftURL(for: url)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: text.path)
            timestamp = try #require(FileManager.default.attributesOfItem(atPath: text.path)[.modificationDate] as? Date)
        } else {
            try #require(s.drafts.keep(file, window: url) == .written)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: json.path)
            timestamp = try #require(FileManager.default.attributesOfItem(atPath: json.path)[.modificationDate] as? Date)
            try #require(s.drafts.keptDate(for: url) == timestamp)
            try #require(s.drafts.keep(file, window: url) == .written)
            #expect(s.drafts.keptDate(for: url) == timestamp)
        }
        try #require(timestamp > Date(timeIntervalSince1970: 2000) && timestamp < Date(timeIntervalSince1970: 2001))
        let relaunched = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported)
        let (restored, result) = await open(url, relaunched)
        try #require(result == .applied && restored.hasUnsavedChanges && restored.podcast.title == "Changed title")
        try #require(relaunched.keep(restored, window: url) == .written)
        #expect(relaunched.keptDate(for: url) == timestamp)
        restored.getTitle().wrappedValue = "New title"
        try #require(relaunched.keep(restored, window: url) == .written)
        let changed = try #require(relaunched.keptDate(for: url))
        #expect(changed > timestamp)
        #expect(draftTitle(relaunched, url) == "New title")
    }

    @Test func twoEditedEpisodesKeepTheirOwnDrafts() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let alphaURL = try wav("alpha.wav", in: s.imported)
        let betaURL = try wav("beta.wav", in: s.imported)
        let (alpha, _) = await open(alphaURL, s.drafts)
        #expect(s.drafts.keep(alpha, window: alphaURL) == .notNeeded)
        edit(alpha, title: "Alpha title", chapter: "Alpha chapter")
        alpha.podcast.episode = "A"
        alpha.podcast.artist = "Host"
        alpha.podcast.summary = "Episode summary"
        alpha.podcast.year = "2024"
        let chapter = try #require(alpha.podcast.chapters.first)
        chapter.isHidden = true
        chapter.elementID = "chapter-one"
        #expect(s.drafts.keep(alpha, window: alphaURL) == .written)

        let (beta, _) = await open(betaURL, s.drafts)
        edit(beta, title: "Beta title", chapter: "Beta chapter")
        #expect(s.drafts.keep(beta, window: betaURL) == .written)
        let files = try FileManager.default.contentsOfDirectory(atPath: s.drafts.folder.path)
        #expect(files.filter { $0.hasSuffix(".draft") }.count == 2)

        let restoredAlpha = AudioFile()
        await restoredAlpha.loadPodcast(from: alphaURL)
        restoredAlpha.selectedChapter = chapter
        let alphaOutcome = s.drafts.didLoad(restoredAlpha, from: alphaURL)
        #expect(alphaOutcome == .applied)
        #expect(restoredAlpha.podcast.title == "Alpha title")
        #expect(restoredAlpha.podcast.episode == "A")
        #expect(restoredAlpha.podcast.artist == "Host")
        #expect(restoredAlpha.podcast.summary == "Episode summary")
        #expect(restoredAlpha.podcast.year == "2024")
        #expect(restoredAlpha.podcast.chapters.map(\.title) == ["Alpha chapter"])
        let restoredChapter = try #require(restoredAlpha.podcast.chapters.first)
        #expect(restoredChapter.url == "https://example.com/c")
        #expect(restoredChapter.startTime == 100)
        #expect(restoredChapter.endTime == 500)
        #expect(restoredChapter.isHidden)
        #expect(restoredChapter.elementID == "chapter-one")
        #expect(restoredAlpha.selectedChapters.isEmpty)
        #expect(restoredAlpha.hasUnsavedChanges)
        #expect(s.drafts.didLoad(restoredAlpha, from: alphaURL) == .none)

        let (restoredBeta, betaOutcome) = await open(betaURL, s.drafts)
        #expect(betaOutcome == .applied)
        #expect(restoredBeta.podcast.title == "Beta title")
        #expect(restoredBeta.podcast.chapters.map(\.title) == ["Beta chapter"])
        #expect(restoredBeta.hasUnsavedChanges)
    }

    @Test(arguments: [false, true])
    func aTextOnlyDraftFromAnEarlierVersionKeepsTheLoadedArt(useElementIDs: Bool) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("art.wav", in: s.imported)
        let cover = TestImage.solid(.green, side: 2)
        let keptArt = TestImage.solid(.yellow, side: 2)
        let movedArt = TestImage.solid(.green, side: 2)
        func loadedChapters() -> [Chapter] {
            let first = Chapter(title: "Deleted", startTime: 0, endTime: 300, podcastDuration: 1000)
            first.image = TestImage.solid(.red, side: 2)
            let second = Chapter(title: "New first", startTime: 300, endTime: 600, podcastDuration: 1000)
            second.image = keptArt
            second.imageDescription = "First surviving image"
            let third = Chapter(title: "Moved", startTime: 600, endTime: 1000, podcastDuration: 1000)
            third.image = movedArt
            third.imageDescription = "Moved image"
            let chapters = [first, second, third]
            if useElementIDs {
                for (index, chapter) in chapters.enumerated() { chapter.elementID = "chapter-\(index)" }
            }
            return chapters
        }

        let file = AudioFile()
        await file.loadPodcast(from: url)
        file.podcast.chapters = loadedChapters()
        #expect(s.drafts.didLoad(file, from: url) == .none)
        let deleted = try #require(file.podcast.chapters.first)
        let moved = try #require(file.podcast.chapters.last)
        ChapterTimeline.removeChapter(deleted, from: &file.podcast.chapters)
        moved.startTime = 750
        file.podcast.chapters.append(Chapter(title: "Inserted", startTime: 600, endTime: 750, podcastDuration: 1000))
        file.getTitle().wrappedValue = "Text only"
        file.podcast.logo = TestImage.solid(.red, side: 2)
        for chapter in file.podcast.chapters {
            chapter.image = TestImage.solid(.blue, side: 2)
            chapter.imageDescription = "Draft art"
        }
        try writeTextOnlyDraft(for: file, at: url, s.drafts)
        let legacy = try #require(storedDraft(s.drafts, url))
        #expect(legacy.title == "Text only")
        #expect(legacy.pictures == nil)
        #expect(legacy.chapters.allSatisfy { $0.id == nil })

        let reopened = AudioFile()
        await reopened.loadPodcast(from: url)
        reopened.podcast.logo = cover
        reopened.podcast.chapters = loadedChapters()
        if useElementIDs {
            for chapter in reopened.podcast.chapters { chapter.startTime += 1 }
        }

        #expect(s.drafts.didLoad(reopened, from: url) == .applied)
        #expect(reopened.podcast.title == "Text only")
        #expect(reopened.podcast.logo === cover)
        #expect(reopened.hasUnsavedChanges)
        let chapters = reopened.podcast.chapters.sorted()
        try #require(chapters.map(\.title) == ["New first", "Inserted", "Moved"])
        let restoredIDs = Set(chapters.map(\.id))
        #expect(restoredIDs.count == chapters.count)
        #expect(restoredIDs.isDisjoint(with: file.podcast.chapters.map(\.id)))
        #expect(chapters.map(\.startTime) == [0, 600, 750])
        #expect(chapters[0].image === keptArt)
        #expect(chapters[0].imageDescription == "First surviving image")
        #expect(chapters[1].image == nil)
        #expect(chapters[2].image === movedArt)
        #expect(chapters[2].imageDescription == "Moved image")
    }

    @Test func coverAndChapterArtComeBackWithTheDraft() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("art.wav", in: s.imported)
        let red = TestImage.solid(.red, side: 2)
        func loadedChapter() -> Chapter {
            let chapter = Chapter(title: "Art removed", startTime: 0, endTime: 300, podcastDuration: 1000)
            chapter.image = red
            chapter.imageDescription = "Red square"
            return chapter
        }

        let file = AudioFile()
        await file.loadPodcast(from: url)
        let removed = loadedChapter()
        file.podcast.chapters = [removed]
        #expect(s.drafts.didLoad(file, from: url) == .none)

        let cover = TestImage.solid(.blue, side: 4)
        let green = TestImage.solid(.green, side: 3)
        let withArt = Chapter(title: "With art", startTime: 300, endTime: 600, podcastDuration: 1000)
        let sameArt = Chapter(title: "Same art", startTime: 600, endTime: 1000, podcastDuration: 1000)
        file.podcast.logo = cover
        removed.image = nil
        removed.imageDescription = ""
        withArt.image = green
        withArt.imageDescription = "Green square"
        sameArt.image = green
        file.podcast.chapters += [withArt, sameArt]
        file.markAsModified()
        #expect(s.drafts.keep(file, window: url) == .written)

        let folder = s.drafts.draftFolder(for: url)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(names.contains(EditDrafts.draftFileName))
        let pictures = names.filter { $0.hasSuffix(".png") }
        #expect(pictures.count == 2)
        for name in pictures {
            let data = try Data(contentsOf: folder.appendingPathComponent(name))
            #expect(name == EditDrafts.digest(of: data) + ".png")
        }

        let relaunched = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported)
        let reopened = AudioFile()
        await reopened.loadPodcast(from: url)
        reopened.podcast.chapters = [loadedChapter()]
        #expect(relaunched.didLoad(reopened, from: url) == .applied)
        let coverPixels = try #require(bitmap(cover))
        let greenPixels = try #require(bitmap(green))
        #expect(bitmap(reopened.podcast.logo) == coverPixels)
        let chapters = reopened.podcast.chapters.sorted()
        try #require(chapters.map(\.title) == ["Art removed", "With art", "Same art"])
        #expect(chapters[0].image == nil)
        #expect(chapters[0].imageDescription == "")
        #expect(bitmap(chapters[1].image) == greenPixels)
        #expect(chapters[1].imageDescription == "Green square")
        #expect(bitmap(chapters[2].image) == greenPixels)
    }

    @Test(arguments: [false, true])
    func eachChapterGetsBackOnlyItsOwnArt(useElementIDs: Bool) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("moved-art.wav", in: s.imported)
        let blue = TestImage.solid(.blue, side: 2)
        let red = TestImage.solid(.red, side: 2)
        let yellow = TestImage.solid(.yellow, side: 2)
        let green = TestImage.solid(.green, side: 2)
        let purple = TestImage.solid(.purple, side: 2)
        func loadedChapters() -> [Chapter] {
            let first = Chapter(title: "Deleted", startTime: 0, endTime: 300, podcastDuration: 1000)
            first.image = red
            let second = Chapter(title: "New first", startTime: 300, endTime: 600, podcastDuration: 1000)
            second.image = yellow
            second.imageDescription = "First surviving image"
            let third = Chapter(title: "Moved", startTime: 600, endTime: 1000, podcastDuration: 1000)
            third.image = green
            let chapters = [first, second, third]
            if useElementIDs {
                for (index, chapter) in chapters.enumerated() { chapter.elementID = "chapter-\(index)" }
            }
            return chapters
        }

        let file = AudioFile()
        await file.loadPodcast(from: url)
        file.podcast.logo = blue
        file.podcast.chapters = loadedChapters()
        #expect(s.drafts.didLoad(file, from: url) == .none)

        let deleted = try #require(file.podcast.chapters.first)
        let moved = try #require(file.podcast.chapters.last)
        let originalIdentity = try #require(moved.sourceIdentity)
        ChapterTimeline.removeChapter(deleted, from: &file.podcast.chapters)
        moved.startTime = 750
        moved.image = purple
        file.podcast.chapters.append(Chapter(title: "Inserted", startTime: 600, endTime: 750, podcastDuration: 1000))
        if useElementIDs {
            for (index, chapter) in file.podcast.chapters.sorted().enumerated() { chapter.elementID = "chapter-\(index)" }
        }
        let chapterIDs = file.podcast.chapters.sorted().map(\.id)
        file.podcast.logo = nil
        file.markAsModified()
        #expect(s.drafts.keep(file, window: url) == .written)

        let relaunched = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported)
        let reopened = AudioFile()
        await reopened.loadPodcast(from: url)
        reopened.podcast.logo = blue
        reopened.podcast.chapters = loadedChapters()
        #expect(relaunched.didLoad(reopened, from: url) == .applied)
        #expect(reopened.podcast.logo == nil)
        let chapters = reopened.podcast.chapters.sorted()
        try #require(chapters.map(\.title) == ["New first", "Inserted", "Moved"])
        #expect(chapters.map(\.id) == chapterIDs)
        #expect(chapters[2].sourceIdentity == originalIdentity)
        let yellowPixels = try #require(bitmap(yellow))
        let purplePixels = try #require(bitmap(purple))
        let redPixels = try #require(bitmap(red))
        #expect(bitmap(chapters[0].image) == yellowPixels)
        #expect(chapters[0].imageDescription == "First surviving image")
        #expect(chapters[1].image == nil)
        #expect(bitmap(chapters[2].image) == purplePixels)
        #expect(!chapters.contains { bitmap($0.image) == redPixels })
    }

    @Test func anUnchangedPictureIsNotEncodedAgain() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("cached-art.wav", in: s.imported)
        let encodes = Mutex(0)
        let encode = s.drafts.encodePicture
        let countEncode: @Sendable (PlatformImage) -> Data? = { image in
            #expect(Thread.isMainThread)
            encodes.withLock { $0 += 1 }
            return encode(image)
        }
        s.drafts.encodePicture = countEncode

        let (file, _) = await open(url, s.drafts)
        edit(file, title: "First", chapter: "Chapter")
        file.podcast.logo = TestImage.solid(.red, side: 2)
        let chapter = try #require(file.podcast.chapters.first)
        chapter.image = TestImage.solid(.blue, side: 2)
        #expect(s.drafts.keep(file, window: url) == .written)
        #expect(encodes.withLock { $0 } == 2)
        let digest = try #require(storedDraft(s.drafts, url)?.cover)
        let coverFile = s.drafts.draftFolder(for: url).appendingPathComponent(digest + ".png")
        let attributes = try FileManager.default.attributesOfItem(atPath: coverFile.path)
        let fileNumber = try #require(attributes[.systemFileNumber] as? NSNumber)

        file.getTitle().wrappedValue = "Second"
        file.markAsModified()
        #expect(s.drafts.keep(file, window: url) == .written)
        #expect(encodes.withLock { $0 } == 2)
        let updatedAttributes = try FileManager.default.attributesOfItem(atPath: coverFile.path)
        #expect(updatedAttributes[.systemFileNumber] as? NSNumber == fileNumber)

        chapter.image = TestImage.solid(.green, side: 2)
        file.markAsModified()
        #expect(s.drafts.keep(file, window: url) == .written)
        #expect(encodes.withLock { $0 } == 3)

        let relaunched = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported)
        relaunched.encodePicture = countEncode
        let (restored, outcome) = await open(url, relaunched)
        #expect(outcome == .applied)
        restored.markAsModified()
        #expect(relaunched.keep(restored, window: url) == .written)
        #expect(encodes.withLock { $0 } == 3)
    }

    @Test func closingAnEpisodeReleasesItsRestoredArtwork() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("released-art.wav", in: s.imported)
        let (file, _) = await open(url, s.drafts)
        edit(file, title: "Kept", chapter: "Chapter")
        file.podcast.logo = TestImage.solid(.red, side: 2)
        file.podcast.chapters.first?.image = TestImage.solid(.blue, side: 2)
        #expect(s.drafts.keep(file, window: url) == .written)

        let reopened = AudioFile()
        await reopened.loadPodcast(from: url)
        weak var cover: PlatformImage?
        weak var chapterArt: PlatformImage?
        autoreleasepool {
            #expect(s.drafts.didLoad(reopened, from: url) == .applied)
            cover = reopened.podcast.logo
            chapterArt = reopened.podcast.chapters.first?.image
            #expect(cover != nil)
            #expect(chapterArt != nil)
            reopened.closeDocument()
        }
        #expect(cover == nil)
        #expect(chapterArt == nil)
    }

    @Test func backgroundingWritesTheWholeDraftBeforeReturning() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("background.wav", in: s.imported)
        let (file, _) = await open(url, s.drafts)
        edit(file, title: "Backgrounded", chapter: "Chapter")
        let cover = TestImage.solid(.blue, side: 2)
        let art = TestImage.solid(.green, side: 2)
        file.podcast.logo = cover
        file.podcast.chapters.first?.image = art
        let work = BackgroundWork()
        var heldDuring: [EditDrafts.WriteStep] = []
        s.drafts.writeStep = { step in if work.isBusy { heldDuring.append(step) } }

        #expect(s.drafts.keepWhileBackgrounding(file, window: url, work: work) == .written)
        #expect(heldDuring == [.picturesStaged, .staged, .swapped])
        #expect(!work.isBusy)
        let relaunched = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported)
        let draft = try #require(storedDraft(relaunched, url))
        #expect(draft.title == "Backgrounded")
        let coverPixels = try #require(bitmap(cover))
        let artPixels = try #require(bitmap(art))
        #expect(bitmap(draft.cover.flatMap { draft.pictures?[$0] }) == coverPixels)
        #expect(bitmap(draft.chapters.first?.art.flatMap { draft.pictures?[$0] }) == artPixels)

        // Opening another file afterwards (as an encode opens its output) leaves the draft in place.
        let other = try wav("output.wav", in: s.imported)
        await openInWindow(other, file, drafts: s.drafts, dialogs: DialogCenter())
        #expect(draftTitle(s.drafts, url) == "Backgrounded")

        // A failed write still releases the background task.
        let (failing, _) = await open(url, s.drafts)
        failing.markAsModified()
        s.drafts.writeData = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        if case .failed = s.drafts.keepWhileBackgrounding(failing, window: url, work: work) {} else {
            Issue.record("Expected a failed write")
        }
        #expect(!work.isBusy)
    }

    @Test func typingCoalescesCheckpointsAndContinuousEditsStillReachDisk() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("typing.wav", in: s.imported)
        let file = AudioFile()
        let route = Window().route(file, drafts: s.drafts, dialogs: DialogCenter())
        await route.open(url).value
        try #require(file.podcast.file != nil && !file.hasUnsavedChanges)
        let writes = Mutex(0)
        let writer = s.drafts.writeData
        s.drafts.writeData = { data, url in
            writes.withLock { $0 += 1 }
            try writer(data, url)
        }
        file.podcast.logo = TestImage.solid(.blue, side: 2)
        file.getTitle().wrappedValue = "A"
        file.getTitle().wrappedValue = "AB"
        try #require(file.hasUnsavedChanges && file.podcast.title == "AB")
        #expect(writes.withLock { $0 } == 0)
        for _ in 0..<40 where draftTitle(s.drafts, url) != "AB" { try await Task.sleep(for: .milliseconds(100)) }
        #expect(draftTitle(s.drafts, url) == "AB")
        let afterPause = writes.withLock { $0 }
        try #require(afterPause > 0)
        for index in 0..<25 {
            file.getTitle().wrappedValue = "Typing \(index)"
            try await Task.sleep(for: .milliseconds(200))
        }
        #expect(writes.withLock { $0 } > afterPause, "Continuous typing must still checkpoint")
        for _ in 0..<40 where draftTitle(s.drafts, url) != "Typing 24" {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(draftTitle(s.drafts, url) == "Typing 24")
        route.close()
    }

    @Test func scheduledCheckpointStagesOffMainAndCannotReplaceTheBoundaryFlush() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("scheduled.wav", in: s.imported)
        let file = AudioFile()
        let route = Window().route(file, drafts: s.drafts, dialogs: DialogCenter())
        await route.open(url).value
        try #require(file.podcast.file != nil)
        file.podcast.logo = TestImage.solid(.blue, side: 2)
        file.getTitle().wrappedValue = "Initial checkpoint"
        try #require(s.drafts.keep(file, window: url) == .written)
        try #require(storedDraft(s.drafts, url)?.cover != nil)

        let validationThreads = Mutex([Bool]())
        let exists = s.drafts.draftExists
        let target = s.drafts.draftFolder(for: url)
        s.drafts.draftExists = { item in
            if item == target { validationThreads.withLock { $0.append(Thread.isMainThread) } }
            return try exists(item)
        }
        let stagingThreads = Mutex([Bool]())
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let writer = s.drafts.writeData
        s.drafts.writeData = { data, destination in
            try writer(data, destination)
            guard destination.lastPathComponent == EditDrafts.draftFileName else { return }
            stagingThreads.withLock { $0.append(Thread.isMainThread) }
            if !Thread.isMainThread { _ = release.wait(timeout: .now() + 10) }
        }
        file.getTitle().wrappedValue = "Scheduled snapshot"
        let noStagingYet = stagingThreads.withLock { $0.isEmpty }
        try #require(file.hasUnsavedChanges && noStagingYet)
        for _ in 0..<50 where stagingThreads.withLock({ $0.isEmpty }) {
            try await Task.sleep(for: .milliseconds(100))
        }
        let staging = stagingThreads.withLock { $0 }
        try #require(!staging.isEmpty)
        #expect(staging == [false])
        #expect(validationThreads.withLock { $0 } == [false])
        file.getTitle().wrappedValue = "Boundary snapshot"
        route.close()
        try #require(file.podcast.url == nil)
        #expect(draftTitle(s.drafts, url) == "Boundary snapshot")
        release.signal()
        for _ in 0..<50 where !scratchEntries(s.drafts).isEmpty {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(scratchEntries(s.drafts).isEmpty)
        #expect(draftTitle(s.drafts, url) == "Boundary snapshot")
    }

    #if os(iOS)
    private func padApp(_ s: Sandbox, defaults: UserDefaults,
                        shareEncodedOutput: @escaping @MainActor ([URL]) -> Void = { _ in }) -> CastSnipApp {
        let pad = PadAppState(imports: ImportedFilesStore(directory: s.imported, drafts: s.drafts),
                              dialogs: DialogCenter(), bookmarks: SecurityScopedBookmarkStore(defaults: defaults),
                              recentFiles: RecentFilesStore(defaults: defaults), shareEncodedOutput: shareEncodedOutput)
        let app = CastSnipApp(launchDefaults: defaults, padState: pad)
        app.workspace.reviewsFolder = s.root.appendingPathComponent("Reviews")
        app.workspace.transcribesInBackground = false
        return app
    }

    @Test func continuingInMetadataKeepsTheOpenEpisodeAndRestoresTheMixDraft() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "continue-metadata-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let review = "review-\(UUID().uuidString).json"
        let mix = try HiddenMix.newURL(named: "episode", review: review)
        defer { try? FileManager.default.removeItem(at: HiddenMix.folder(forReview: review)) }
        _ = try wav(mix.lastPathComponent, in: mix.deletingLastPathComponent())
        try ChapterSidecar(cues: [], sampleRate: 44_100).write(to: ChapterSidecar.url(forMix: mix))
        try #require(CastSnipApp.isOwnFile(mix))
        try #require(HiddenMix.isComplete(mix, review: review, in: MixCache.directory))
        let (mixedFile, _) = await open(mix, s.drafts)
        try #require(mixedFile.podcast.file != nil && !mixedFile.hasUnsavedChanges)
        mixedFile.getTitle().wrappedValue = "Kept mix title"
        try #require(s.drafts.keep(mixedFile, window: mix) == .written)

        let app = padApp(s, defaults: defaults)
        let other = try wav("other.wav", in: s.imported)
        let file = app.podcastAudioFile
        await app.padRoute.open(other).value
        try #require(file.podcast.url == other && file.podcast.file != nil && !file.hasUnsavedChanges)
        file.checkpointEdits = nil
        file.getTitle().wrappedValue = "Kept other title"
        try #require(file.hasUnsavedChanges && s.drafts.stored(for: other) == .none)

        let sources = try ["a", "b"].map { track in
            try JSONDecoder().decode(SourceInfo.self, from: Data(
                #"{"path":"/x/\#(track).wav","sha256":"\#(track)","sampleRate":48000,"frames":48000}"#.utf8))
        }
        let plan = EditPlan(sources: sources, settings: AutoEditSettings(), totalFrames: 48000)
        var log = ReviewLog(plan: plan, app: "CastSnip", exported: false, now: Date(timeIntervalSince1970: 1000))
        log.changed = log.updated
        let saved = MultitrackEditorModel.SavedEdit(url: app.workspace.reviewsFolder.appendingPathComponent(review), log: log)
        let target = PadNavigation.continueTarget(for: saved, drafts: s.drafts)
        try #require(target.opensMetadata)
        let destination = try #require(target.mix)
        try #require(destination == mix)
        app.requestOpen(url: destination)
        for _ in 0..<200 where app.fileURL != mix || file.podcast.url != mix || file.isLoading {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(app.fileURL == mix && file.podcast.url == mix && !file.isLoading)
        #expect(file.podcast.file != nil && file.podcast.title == "Kept mix title")
        #expect(draftTitle(s.drafts, other) == "Kept other title")
        #expect(!app.showDiscardAlert && app.pad.dialogs.current == nil)
    }

    @Test func aFinishedEncodeOfAClosedMixUpdatesContinue() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "continue-encode-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let review = "review-\(UUID().uuidString).json"
        let mix = try HiddenMix.newURL(named: suite, review: review)
        defer { try? FileManager.default.removeItem(at: HiddenMix.folder(forReview: review)) }
        _ = try wav(mix.lastPathComponent, in: mix.deletingLastPathComponent())
        try ChapterSidecar(cues: [], sampleRate: 44_100).write(to: ChapterSidecar.url(forMix: mix))
        try #require(HiddenMix.isComplete(mix, review: review, in: MixCache.directory))
        let output = try ExportsFolder.destination(for: "\(suite).mp3")
        defer {
            try? FileManager.default.removeItem(at: output)
            try? FileManager.default.removeItem(at: output.deletingPathExtension().appendingPathExtension("m4a"))
        }
        try #require(!FileManager.default.fileExists(atPath: output.path))
        let app = padApp(s, defaults: defaults)
        let previousTags = app.tagging.includeTags
        let previousBitrate = app.encodeBitrate.bitrate
        let previousChannels = app.encodeBitrate.channels
        let previousSampleRate = app.encodeBitrate.sampleRate
        defer {
            app.tagging.includeTags = previousTags
            app.encodeBitrate.bitrate = previousBitrate
            app.encodeBitrate.channels = previousChannels
            app.encodeBitrate.sampleRate = previousSampleRate
        }
        let sources = try ["a", "b"].map { track in
            try JSONDecoder().decode(SourceInfo.self, from: Data(
                #"{"path":"/x/\#(track).wav","sha256":"\#(track)","sampleRate":48000,"frames":48000}"#.utf8))
        }
        let plan = EditPlan(sources: sources, settings: AutoEditSettings(), totalFrames: 48000)
        var log = ReviewLog(plan: plan, app: "CastSnip", exported: false, now: Date(timeIntervalSince1970: 1000))
        log.changed = log.updated
        let saved = MultitrackEditorModel.SavedEdit(url: app.workspace.reviewsFolder.appendingPathComponent(review), log: log)
        let file = app.podcastAudioFile
        await app.padRoute.open(mix).value
        try #require(file.podcast.url == mix && file.podcast.file != nil && !file.isLoading)
        file.checkpointEdits = nil
        file.getTitle().wrappedValue = "Edited title"
        try #require(file.hasUnsavedChanges)
        try #require(SilenceDetector.warningMessage(for: file, settings: app.silenceSettings) == nil)

        app.padEncodeOptions()
        var options = try #require(app.pad.encodeOptions)
        options.format = .showDefault
        options.includeTags = true
        app.padEncode(options)
        try #require(app.pad.progressTitle != nil)
        app.padShowEpisodes()
        try #require(app.fileURL == nil && file.podcast.url == nil)
        let target = PadNavigation.continueTarget(for: saved, drafts: s.drafts)
        try #require(target == .init(mix: mix, opensMetadata: true, hasKeptDraft: true))
        try #require(app.pad.imports.encodesFinished == 0)

        for _ in 0..<200 where app.pad.progressTitle != nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(app.pad.progressTitle == nil)
        #expect(app.pad.imports.encodesFinished == 1)
        #expect(s.drafts.stored(for: mix) == .none)
        #expect(PadNavigation.continueMix(for: saved, shown: target, drafts: s.drafts) == nil)
        #expect(PadNavigation.continueMix(for: saved, shown: target, fromMenu: true, drafts: s.drafts) == nil)
    }

    @Test(arguments: ["Encode", "Save As", "Save"])
    func theFormatSheetWaitsForTheEpisodeToLoad(_ command: String) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "sheet-loading-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let previous = try wav("previous.wav", in: s.imported), source = try wav("episode.wav", in: s.imported)
        let app = padApp(s, defaults: defaults)
        let file = app.podcastAudioFile
        await app.padRoute.open(previous).value
        try #require(file.podcast.url == previous && !file.isLoading)
        var results: [Bool] = []
        func ask() {
            switch command {
            case "Encode": app.padEncodeOptions()
            case "Save As": app.padSaveAs()
            default: app.padSave { results.append($0) }
            }
        }
        let refused = command == "Save" ? [false] : []

        // The window names the next file while the previous episode is still loaded.
        let load = app.padRoute.open(source)
        try #require(app.fileURL == source && file.podcast.url == previous && file.isLoading)
        ask()
        #expect(app.pad.encodeOptions == nil && results == refused)
        await load.value
        try #require(file.podcast.url == source && !file.isLoading)

        results = []
        file.isLoading = true
        ask()
        #expect(app.pad.encodeOptions == nil && results == refused)
        file.isLoading = false

        results = []
        ask()
        let options = try #require(app.pad.encodeOptions)
        #expect(options.source == source && options.sourcePodcast === file.podcast && results.isEmpty)
    }

    @Test(arguments: ["Encode", "Save As", "Save"])
    func theFormatSheetWaitsForADiscardedEpisodeToReload(_ command: String) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "sheet-reloading-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = s.imported.appendingPathComponent("episode.wav")
        try AutoEditSession.writeWAV([Float](repeating: 0.25, count: 8000), rate: 8000, to: source,
                                     cues: [ChapterCue(frame: 0, title: "Topic")])
        let app = padApp(s, defaults: defaults)
        let file = app.podcastAudioFile
        await app.padRoute.open(source).value
        let outgoing = file.podcast
        try #require(outgoing.file != nil && outgoing.chapters.map { $0.title } == ["Topic"])
        outgoing.chapters = []
        outgoing.logo = nil
        outgoing.summary = ""
        file.markAsModified()
        try #require(file.hasUnsavedChanges && !file.isLoading)
        try #require(s.drafts.keep(file, window: source) == .written)

        var results: [Bool] = []
        func ask() {
            switch command {
            case "Encode": app.padEncodeOptions()
            case "Save As": app.padSaveAs()
            default: app.padSave { results.append($0) }
            }
        }

        let load = try #require(app.padRoute.discardAndReload())
        try #require(app.fileURL == source && app.autosaveURL == source && file.podcast === outgoing)
        try #require(outgoing.chapters.isEmpty && outgoing.logo == nil && outgoing.summary.isEmpty)
        try #require(app.pad.encodeOptions == nil)
        ask()
        #expect(app.pad.encodeOptions == nil && results == (command == "Save" ? [false] : []))
        await load.value
        try #require(!file.isLoading && file.podcast !== outgoing && file.podcast.url == source)
        try #require(file.podcast.chapters.map { $0.title } == ["Topic"])

        results = []
        ask()
        var options = try #require(app.pad.encodeOptions)
        #expect(options.source == source && options.sourcePodcast === file.podcast && results.isEmpty)
        options.includeTags = false
        #expect(options.tagsFooter.contains("With ID3 tags off, the MP3 will have no chapters, art or summary."))
    }

    @Test(.timeLimit(.minutes(1))) func keptMetadataSurvivesContinueAnUnchangedReopenAndANewMix() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "continue-sequence-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = padApp(s, defaults: defaults)
        defer { app.workspace.closeMultitrack(confirm: false) }
        let file = app.podcastAudioFile
        let first = try wav("a.wav", in: s.imported, seconds: 8), second = s.imported.appendingPathComponent("b.wav")
        // Unique audio gives this test its own review name and mix folder.
        let frequency = Double.random(in: 300...600)
        try ProductionAudioFixtures.writeWAV(to: second, duration: 8) { frame, rate in
            Float(0.2 * sin(2 * Double.pi * frequency * Double(frame) / rate))
        }
        var notices: [String] = []

        func wait(until done: () -> Bool) async throws {
            for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(50)) }
            try #require(done())
        }
        func readyModel() async throws -> MultitrackEditorModel {
            try await wait { app.workspace.multitrack?.status == .ready && app.workspace.multitrack?.savesReviews == true }
            let model = try #require(app.workspace.multitrack)
            model.playsAudio = false
            return model
        }
        func mixAndFinish(_ model: MultitrackEditorModel) async throws -> URL {
            model.settings = AutoEditSettingsStore(defaults: defaults)
            model.settings.tightenOnExport = false
            var opened: URL?
            let view = MultitrackEditorView(model: model, windowWidth: 1180, openInEditor: { url, previous in
                ContentView.openMix(url, previousSidecar: previous, workspace: app.workspace, podcastAudioFile: file,
                                    drafts: s.drafts, openPodcast: { opened = $0; app.requestOpen(url: $0) },
                                    notice: { title, _ in notices.append(title) })
            }, close: {})
            view.padPerform(.mixAndOpen, defaults: defaults)
            try await wait { opened != nil && file.podcast.url == opened && file.podcast.file != nil && !file.isLoading }
            return try #require(opened)
        }
        func closeEpisode() throws {
            app.padShowEpisodes()
            try #require(app.fileURL == nil && file.podcast.url == nil && app.workspace.multitrack == nil)
        }

        // Metadata is edited on a mix and kept, and the episode is closed.
        app.workspace.openHostTracks([first, second], restore: false)
        let model = try await readyModel()
        model.playhead = 2
        model.addChapterAtPlayhead()
        let review = try #require(model.reviewFileName)
        defer { try? FileManager.default.removeItem(at: HiddenMix.folder(forReview: review)) }
        let mix = try await mixAndFinish(model)
        try #require(file.podcast.title != "Edited title")
        file.getTitle().wrappedValue = "Edited title"
        file.podcast.summary = "Edited summary"
        file.markAsModified()
        try closeEpisode()
        try #require(draftTitle(s.drafts, mix) == "Edited title")

        // The row's target is Metadata, and it opens that mix with the edits.
        let saved = try #require(MultitrackEditorModel.savedEdits(in: app.workspace.reviewsFolder).first)
        let changed = try #require(saved.log.changed)
        let target = PadNavigation.continueTarget(for: saved, drafts: s.drafts)
        #expect(target.opensMetadata && target.mix?.path == mix.path)
        app.requestOpen(url: try #require(PadNavigation.continueMix(for: saved, shown: target, drafts: s.drafts)))
        try await wait { file.podcast.url?.path == mix.path && file.podcast.file != nil && !file.isLoading }
        #expect(file.podcast.title == "Edited title" && file.podcast.summary == "Edited summary")
        try closeEpisode()

        // Opening the multitrack editor and closing it unchanged keeps the target.
        func reviewDate() throws -> Date {
            try #require(FileManager.default.attributesOfItem(atPath: saved.url.path)[.modificationDate] as? Date)
        }
        let written = try reviewDate()
        app.workspace.continueEdit(saved)
        _ = try await readyModel()
        app.workspace.closeMultitrack(confirm: false)
        try #require(app.workspace.multitrack == nil)
        try #require(try reviewDate() > written, "closing rewrites the review file")
        let reopened = MultitrackEditorModel.SavedEdit(url: saved.url, log: try ReviewLog.read(saved.url))
        #expect(reopened.log.changed == changed)
        #expect(PadNavigation.continueTarget(for: reopened, drafts: s.drafts) == target)

        // Mix & Finish with no episode open gives the new mix the edits.
        let json = s.drafts.draftFolder(for: mix).appendingPathComponent(EditDrafts.draftFileName)
        let draftBytes = try Data(contentsOf: json), mixBytes = try Data(contentsOf: mix)
        app.workspace.continueEdit(reopened)
        let again = try await readyModel()
        try #require(file.podcast.url == nil)
        let remix = try await mixAndFinish(again)
        #expect(remix != mix && notices.isEmpty)
        #expect(file.podcast.title == "Edited title" && file.podcast.summary == "Edited summary")
        #expect(try Data(contentsOf: json) == draftBytes)
        #expect(try Data(contentsOf: mix) == mixBytes)
    }

    @Test func returningToMultitrackAndMakingACutKeepsContinueInMultitrack() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "continue-after-cut-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = padApp(s, defaults: defaults)
        defer { app.workspace.closeMultitrack(confirm: false) }
        let first = try wav("a.wav", in: s.imported, seconds: 3.17)
        let second = s.imported.appendingPathComponent("b.wav")
        let frequency = Double.random(in: 300...600)
        try ProductionAudioFixtures.writeWAV(to: second, duration: 3.29) { frame, rate in
            Float(sin(2 * Double.pi * frequency * Double(frame) / rate))
        }
        let tracks = [first, second]
        let plan = try AutoEditSession(tracks: tracks).load(settings: AutoEditSettings())
        var log = ReviewLog(plan: plan, app: "CastSnip", exported: true, now: Date(timeIntervalSince1970: 1000))
        log.changed = log.updated
        let review = app.workspace.reviewsFolder.appendingPathComponent(ReviewLog.fileName(for: plan.sources))
        try FileManager.default.createDirectory(at: app.workspace.reviewsFolder, withIntermediateDirectories: true)
        try log.write(to: review)
        let saved = MultitrackEditorModel.SavedEdit(url: review, log: log)
        try #require(MultitrackEditorModel.reopenURLs(saved, importedFolder: s.imported) == tracks)
        let mix = try HiddenMix.newURL(named: "episode", review: review.lastPathComponent)
        defer { try? FileManager.default.removeItem(at: HiddenMix.folder(forReview: review.lastPathComponent)) }
        _ = try wav(mix.lastPathComponent, in: mix.deletingLastPathComponent(), seconds: 3)
        let sidecar = ChapterSidecar(cues: [], sampleRate: 44_100)
        try sidecar.write(to: ChapterSidecar.url(forMix: mix))
        MixOrigin.recordRenderedMix(file: mix, review: review.lastPathComponent, sidecar: sidecar, defaults: defaults)
        try #require(HiddenMix.isComplete(mix, review: review.lastPathComponent, in: MixCache.directory))
        await app.padRoute.open(mix).value
        let file = app.podcastAudioFile
        try #require(file.podcast.file != nil && !file.hasUnsavedChanges)
        file.checkpointEdits = nil
        file.getTitle().wrappedValue = "Edited mix title"
        try #require(s.drafts.keep(file, window: mix) == .written)
        let json = s.drafts.draftFolder(for: mix).appendingPathComponent(EditDrafts.draftFileName)
        let metadataDate = Date(timeIntervalSince1970: 2000)
        try FileManager.default.setAttributes([.modificationDate: metadataDate], ofItemAtPath: json.path)
        try #require(PadNavigation.continueTarget(for: saved, drafts: s.drafts) == .init(mix: mix, opensMetadata: true, hasKeptDraft: true))
        app.documentActions.backToMultitrack(saved)
        for _ in 0..<200 where app.workspace.multitrack?.status != .ready || app.workspace.multitrack?.savesReviews != true {
            try await Task.sleep(for: .milliseconds(50))
        }
        let model = try #require(app.workspace.multitrack)
        try #require(model.status == .ready && model.savesReviews && model.reviewLogURL == review)
        try #require(file.podcast.url == mix && file.hasUnsavedChanges)
        #expect(s.drafts.keptDate(for: mix) == metadataDate)
        var changed = try #require(model.plan)
        let initialSegments = changed.segments
        let cut = ReviewEdit(kind: .manual, scope: .both, startFrame: model.frame(1), endFrame: model.frame(2),
                             fadeFrames: 0, isEnabled: true)
        changed.edits.append(cut)
        model.editsChanged(changed, actionName: "Add Time Cut")
        try #require(model.plan?.segments != initialSegments)
        app.padShowEpisodes()
        try #require(app.workspace.multitrack == nil && file.podcast.url == nil && app.fileURL == nil)
        let refreshed = try #require(MultitrackEditorModel.savedEdit(for: plan.sources, in: app.workspace.reviewsFolder))
        try #require(refreshed.log.records.contains { $0.id == cut.id })
        let changeDate = try #require(refreshed.log.changed)
        try #require(changeDate > metadataDate)
        #expect(s.drafts.keptDate(for: mix) == metadataDate)
        #expect(draftTitle(s.drafts, mix) == "Edited mix title")
        #expect(PadNavigation.continueTarget(for: refreshed, drafts: s.drafts) == .init(mix: mix, hasKeptDraft: true))
        #expect(!app.showDiscardAlert && app.pad.dialogs.current == nil)
    }

    @Test(arguments: ["Episodes", "Close", "Open", "Open Recent", "incoming WAV", "incoming MP3", "Back to Multitrack"])
    func leavingEditedWAVKeepsLatestDraft(_ destination: String) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "leave-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = try wav("episode.wav", in: s.imported)
        let incoming = destination.hasPrefix("incoming")
        let next = destination == "incoming MP3" ? try mp3(in: s.root)
            : try wav("next.wav", in: incoming ? s.root : s.imported)
        let app = padApp(s, defaults: defaults)
        let file = app.podcastAudioFile
        let route = app.padRoute
        defer { app.workspace.closeMultitrack(confirm: false) }
        var saved: MultitrackEditorModel.SavedEdit?
        if destination == "Back to Multitrack" {
            let tracks = try ["a.wav", "b.wav"].map { try wav($0, in: s.imported, seconds: 3) }
            let plan = try AutoEditSession(tracks: tracks).load(settings: AutoEditSettings())
            let log = ReviewLog(plan: plan, app: "CastSnip", exported: false)
            let reviews = app.workspace.reviewsFolder
            try FileManager.default.createDirectory(at: reviews, withIntermediateDirectories: true)
            let review = reviews.appendingPathComponent(ReviewLog.fileName(for: plan.sources))
            try log.write(to: review)
            MixOrigin.record(file: url, review: review.lastPathComponent, defaults: defaults)
            let found = try #require(app.workspace.savedEdit(forFile: url))
            saved = found
            try #require(found.url == review)
            try #require(MultitrackEditorModel.reopenURLs(found, importedFolder: s.imported) == tracks)
        }
        await route.open(url).value
        try #require(file.podcast.file != nil && !file.hasUnsavedChanges)
        if destination == "Open Recent" {
            app.recentFiles.remember(next)
            try #require(app.recentFiles.urls().contains { $0.resolvingSymlinksInPath() == next.resolvingSymlinksInPath() })
        }
        // Require the leave action itself to keep the edits, even if the scheduled write has not run.
        try #require(file.checkpointEdits != nil)
        file.checkpointEdits = nil
        edit(file, title: "Kept title", chapter: "Kept chapter")
        try #require(app.fileURL == url && file.hasUnsavedChanges && s.drafts.stored(for: url) == .none)
        try #require(app.workspace.multitrack == nil)

        let bytes = try Data(contentsOf: url)
        switch destination {
        case "Episodes": app.padShowEpisodes()
        case "Close": app.requestClose()
        case "Open": app.requestOpen(url: next)
        case "Open Recent": app.requestOpenRecent(next)
        case "incoming WAV", "incoming MP3": app.receive(next)
        case "Back to Multitrack": app.documentActions.backToMultitrack(try #require(saved))
        default: Issue.record("Unknown destination")
        }
        if destination == "Back to Multitrack" {
            #expect(draftTitle(s.drafts, url) == "Kept title")
            for _ in 0..<200 where app.workspace.multitrack?.status != .ready {
                try await Task.sleep(for: .milliseconds(50))
            }
            let model = try #require(app.workspace.multitrack)
            try #require(model.status == .ready && model.plan != nil)
            #expect(model.trackURLs.map { $0.lastPathComponent } == ["a.wav", "b.wav"])
            #expect(model.reviewLogURL == saved?.url)
            #expect(app.fileURL == url && file.podcast.url == url)
            app.requestClose()
            #expect(app.workspace.multitrack == nil)
        } else {
            let closes = ["Episodes", "Close", "incoming WAV"].contains(destination)
            let copied = s.imported.appendingPathComponent(next.lastPathComponent)
            let expected: URL? = closes ? nil : (incoming ? copied : next)
            for _ in 0..<200 where app.fileURL != expected || file.podcast.url != expected || file.isLoading {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(app.fileURL == expected && file.podcast.url == expected && !file.isLoading)
            if destination == "incoming WAV" { #expect(app.pad.imports.highlighted == copied) }
            if !closes { #expect(file.podcast.file != nil) }
        }
        #expect(!app.showDiscardAlert && app.pad.dialogs.current == nil)
        try #require(draftTitle(s.drafts, url) == "Kept title")
        #expect(try Data(contentsOf: url) == bytes)
        await route.open(url, checkpoint: false).value
        #expect(file.podcast.title == "Kept title")
        #expect(file.podcast.chapters.map { $0.title } == ["Kept chapter"])
        #expect(file.hasUnsavedChanges)
    }

    @Test(arguments: [false, true])
    func aFailedLeaveQuestionCannotActOnTheNextEpisode(save: Bool) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "stale-leave-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try wav("episode.wav", in: s.imported)
        let next = try mp3(in: s.imported)
        let app = padApp(s, defaults: defaults)
        let file = app.podcastAudioFile
        await app.padRoute.open(next).value
        try #require(file.podcast.file != nil && file.podcast.url == next)
        file.getTitle().wrappedValue = "Other episode draft"
        try #require(s.drafts.keep(file, window: next) == .written)
        await app.padRoute.open(source).value
        file.checkpointEdits = nil
        file.getTitle().wrappedValue = "Unsaved source"
        try #require(file.hasUnsavedChanges && s.drafts.stored(for: source) == .none)
        let writer = s.drafts.writeData
        s.drafts.writeData = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        app.requestClose()
        try #require(app.fileURL == source && app.showDiscardAlert)
        let question = try #require(app.pad.leaveQuestion)
        try #require(question.episode.podcast === file.podcast)

        s.drafts.writeData = writer
        let load = try #require(app.leaveEpisode(then: .open(next)))
        #expect(!app.showDiscardAlert)
        await load.value
        try #require(file.podcast.url == next && file.hasUnsavedChanges)
        try #require(question.episode.document != app.pad.document && question.episode.podcast !== file.podcast)
        try #require(draftTitle(s.drafts, next) == "Other episode draft")
        #expect(!app.showDiscardAlert)
        let bytes = try Data(contentsOf: next)
        app.answerLeaveQuestion(question, save: save)
        #expect(app.fileURL == next && file.podcast.url == next)
        #expect(file.hasUnsavedChanges && app.pad.encodeOptions == nil)
        #expect(draftTitle(s.drafts, next) == "Other episode draft")
        #expect(try Data(contentsOf: next) == bytes)
        #expect(draftTitle(s.drafts, source) == "Unsaved source")
    }

    @Test func anUntaggedEncodeOutputCannotReplaceAnUnconfirmedDraft() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "untagged-encode-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try wav("\(suite).wav", in: s.imported)
        let output = try ExportsFolder.destination(for: "\(suite).mp3")
        defer {
            try? FileManager.default.removeItem(at: output)
            try? FileManager.default.removeItem(at: output.deletingPathExtension().appendingPathExtension("m4a"))
        }
        try #require(!FileManager.default.fileExists(atPath: output.path))
        var shared: [URL] = []
        let app = padApp(s, defaults: defaults, shareEncodedOutput: { shared.append(contentsOf: $0) })
        let previousTags = app.tagging.includeTags
        let previousBitrate = app.encodeBitrate.bitrate
        let previousChannels = app.encodeBitrate.channels
        let previousSampleRate = app.encodeBitrate.sampleRate
        defer {
            app.tagging.includeTags = previousTags
            app.encodeBitrate.bitrate = previousBitrate
            app.encodeBitrate.channels = previousChannels
            app.encodeBitrate.sampleRate = previousSampleRate
        }
        let file = app.podcastAudioFile
        await app.padRoute.open(source).value
        try #require(file.podcast.file != nil && !file.isLoading)
        file.checkpointEdits = nil
        file.getTitle().wrappedValue = "Unencoded title"
        try #require(file.hasUnsavedChanges && file.podcast.url == source)
        try #require(s.drafts.stored(for: source) == .none && !app.showDiscardAlert && !app.canAutosave)
        try #require(SilenceDetector.warningMessage(for: file, settings: app.silenceSettings) == nil)
        let writer = s.drafts.writeData
        s.drafts.writeData = { _, _ in throw CocoaError(.fileWriteNoPermission) }

        app.padEncodeOptions()
        var options = try #require(app.pad.encodeOptions)
        try #require(options.source == source && !options.requiresTags)
        options.format = .showDefault
        options.includeTags = false
        app.padEncode(options)
        try #require(app.pad.progressTitle != nil)
        for _ in 0..<200 where app.pad.progressTitle != nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(app.pad.progressTitle == nil)
        try #require(shared == [output] && FileManager.default.fileExists(atPath: output.path))
        let encoded = try Data(contentsOf: output)
        try #require(AudioFile.isMP3(output) && encoded.count > 128 && encoded.prefix(3) != Data("ID3".utf8))
        #expect(app.fileURL == source && file.podcast.url == source && file.hasUnsavedChanges)
        #expect(file.podcast.title == "Unencoded title" && s.drafts.stored(for: source) == .none)
        try #require(app.showDiscardAlert)
        let question = try #require(app.pad.leaveQuestion)
        #expect(question.episode.podcast === file.podcast && question.episode.document == app.pad.document)
        if case .open(let url) = question.action { #expect(url == output) }
        else { Issue.record("Expected the encoded output to be the requested file") }

        s.drafts.writeData = writer
        let load = try #require(app.openEncodedOutput(output))
        await load.value
        #expect(!app.showDiscardAlert)
        #expect(app.fileURL == output && file.podcast.url == output)
        #expect(draftTitle(s.drafts, source) == "Unencoded title")
    }

    @Test func anAACFallbackStillWarnsAfterLeavingWithoutSaving() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "aac-fallback-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try wav("episode.wav", in: s.imported)
        let app = padApp(s, defaults: defaults)
        let file = app.podcastAudioFile
        await app.padRoute.open(source).value
        try #require(file.podcast.file != nil && !file.isLoading)
        file.checkpointEdits = nil
        file.getTitle().wrappedValue = "Unencoded title"
        try #require(file.hasUnsavedChanges && s.drafts.stored(for: source) == .none)
        let written = try await PodcastEncoder.encode(from: source, to: s.imported.appendingPathComponent("output.mp3"),
                                                       includeTags: false, encoder: { _, _, _ in
            throw PodcastEncoder.EncodeError.failed("LAME encoding failed")
        })
        let warning = try #require(EncodeCopy.aacFallbackMessage(for: written))
        try #require(FileManager.default.fileExists(atPath: written.path) && !AudioFile.isMP3(written))
        s.drafts.writeData = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        try #require(app.openEncodedOutput(written) == nil)
        let question = try #require(app.pad.leaveQuestion)
        try #require(app.fileURL == source && file.podcast.url == source && file.hasUnsavedChanges)
        try #require(file.errorMessage?.contains(warning) != true)

        app.answerLeaveQuestion(question, save: false)
        for _ in 0..<100 where file.podcast.url != written || file.isLoading || file.errorMessage?.contains(warning) != true {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(!app.showDiscardAlert && app.fileURL == written && file.podcast.url == written)
        #expect(file.podcast.file != nil && !file.isLoading)
        #expect(file.errorMessage?.contains(warning) == true)
        #expect(s.drafts.stored(for: source) == .none)
    }

    @Test(.serialized, arguments: ["0:03.000", "5000000"])
    func closingWithAnUnsubmittedInspectorStartKeepsTheNewTime(_ input: String) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "inspector-time-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = try wav("episode.wav", in: s.imported, seconds: 6)
        let app = padApp(s, defaults: defaults)
        let file = app.podcastAudioFile
        await app.padRoute.open(url).value
        let first = file.addChapter(at: 0, durationMillis: 6000)
        let chapter = file.addChapter(at: 2000, durationMillis: 6000)
        try #require(s.drafts.keep(file, window: url) == .written)
        file.markAsSaved()
        file.selectedChapter = chapter
        try #require(first.endTime == 2000 && chapter.startTime == 2000 && !file.hasUnsavedChanges)

        let inspector = EditorInspector(pane: .constant(.chapter), playheadMillis: 0) { chapter, time in
            file.moveChapterStart(chapter, to: time, durationMillis: 6000)
        }
        .environment(file)
        .environment(app.workspace)
        .environment(ChapterArtModel.shared)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 600, height: 1600)
        window.rootViewController = UIHostingController(rootView: inspector)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }

        func field(in view: UIView, text: String) -> UITextField? {
            if let field = view as? UITextField, field.text == text { return field }
            return view.subviews.lazy.compactMap { field(in: $0, text: text) }.first
        }
        func scrollToStartSection(in view: UIView) {
            if let scroll = view as? UIScrollView, scroll.contentSize.height > scroll.bounds.height {
                scroll.setContentOffset(CGPoint(x: 0, y: scroll.contentSize.height - scroll.bounds.height
                                               + scroll.adjustedContentInset.bottom), animated: false)
            }
            for child in view.subviews { scrollToStartSection(in: child) }
        }
        let original = ID3Parser.toTrackTime(millis: 2000, showHours: false, showMillis: true)
        for _ in 0..<40 where field(in: window, text: original) == nil {
            window.layoutIfNeeded()
            scrollToStartSection(in: window)
            try await Task.sleep(for: .milliseconds(50))
        }
        let start = try #require(field(in: window, text: original))
        try #require(start.becomeFirstResponder())
        try await Task.sleep(for: .milliseconds(100))
        start.selectAll(nil)
        start.insertText(input)
        start.sendActions(for: .editingChanged)
        try #require(start.text == input && start.isFirstResponder)
        try #require(chapter.startTime == 2000 && !file.hasUnsavedChanges)
        try #require(storedDraft(s.drafts, url)?.chapters.last?.startTime == 2000)
        try #require(file.pendingChapterTimeEdit != nil)

        if input == "5000000" {
            app.keepUnsavedEdits()
            #expect(file.pendingChapterTimeEdit == nil)
            #expect(chapter.startTime == 2000 && !file.hasUnsavedChanges)
            #expect(storedDraft(s.drafts, url)?.chapters.last?.startTime == 2000)
            return
        }

        app.requestClose()
        #expect(app.fileURL == nil && file.podcast.url == nil)
        #expect(storedDraft(s.drafts, url)?.chapters.last?.startTime == 3000)
        #expect(storedDraft(s.drafts, url)?.chapters.first?.endTime == 3000)
        await app.padRoute.open(url, checkpoint: false).value
        #expect(file.podcast.chapters.map { $0.startTime } == [0, 3000])
    }

    @Test(arguments: [false, true])
    func continuingSavedReviewKeepsAnEditedHostMP3AsADraft(closeFirst: Bool) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "continue-host-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = try mp3(in: s.imported)
        let other = s.imported.appendingPathComponent("other.wav")
        let rate = try AudioIO.decodeMono(url).sampleRate
        try ProductionAudioFixtures.writeSineWAV(to: other, duration: 3, sampleRate: rate)
        let tracks = [url, other]
        let app = padApp(s, defaults: defaults)
        defer { app.workspace.closeMultitrack(confirm: false) }
        let plan = try AutoEditSession(tracks: tracks).load(settings: AutoEditSettings())
        let log = ReviewLog(plan: plan, app: "CastSnip", exported: false)
        try FileManager.default.createDirectory(at: app.workspace.reviewsFolder, withIntermediateDirectories: true)
        let review = app.workspace.reviewsFolder.appendingPathComponent(ReviewLog.fileName(for: plan.sources))
        try log.write(to: review)
        let saved = try #require(MultitrackEditorModel.savedEdit(for: plan.sources, in: app.workspace.reviewsFolder))
        try #require(MultitrackEditorModel.reopenURLs(saved, importedFolder: s.imported) == tracks)
        await app.padRoute.open(url).value
        let file = app.podcastAudioFile
        file.checkpointEdits = nil
        file.getTitle().wrappedValue = "Edited host"
        let bytes = try Data(contentsOf: url)
        try #require(app.canAutosave && file.hasUnsavedChanges && s.drafts.stored(for: url) == .none)

        app.documentActions.continueMultitrack(saved)
        try #require(app.workspace.trackReopenTask != nil)
        for _ in 0..<200 where app.workspace.multitrack?.status != .ready {
            try await Task.sleep(for: .milliseconds(50))
        }
        let model = try #require(app.workspace.multitrack)
        try #require(model.status == .ready && model.plan != nil)
        #expect(model.reviewLogURL == review)
        #expect(model.trackURLs == tracks)
        #expect(try Data(contentsOf: url) == bytes)
        #expect(draftTitle(s.drafts, url) == "Edited host")
        app.keepUnsavedEdits()
        #expect(try Data(contentsOf: url) == bytes)
        try #require(file.hasUnsavedChanges && file.podcast.url == url && app.workspace.multitrack === model)
        try #require(s.drafts.fileUnchanged(file, at: url))

        if closeFirst {
            app.requestClose()
            try #require(app.workspace.multitrack == nil && file.podcast.url == url && file.hasUnsavedChanges)
            app.sceneChanged(.background)
            #expect(file.hasUnsavedChanges && draftTitle(s.drafts, url) == "Edited host")
            #expect(try Data(contentsOf: url) == bytes)
        }
        app.padShowEpisodes()
        #expect(app.workspace.multitrack == nil && app.fileURL == nil && file.podcast.url == nil)
        #expect(!app.showDiscardAlert && draftTitle(s.drafts, url) == "Edited host")
        #expect(try Data(contentsOf: url) == bytes)
        let refreshed = try #require(MultitrackEditorModel.savedEdit(for: plan.sources, in: app.workspace.reviewsFolder))
        try #require(MultitrackEditorModel.reopenURLs(refreshed, importedFolder: s.imported) == tracks)
        app.documentActions.continueMultitrack(refreshed)
        for _ in 0..<200 where app.workspace.multitrack?.status != .ready {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(app.workspace.multitrack?.status == .ready && app.workspace.multitrack?.reviewLogURL == review)
        app.workspace.closeMultitrack(confirm: false)
        try #require(app.workspace.multitrack == nil)
        let next = s.imported.appendingPathComponent("next.mp3")
        let metadata = Podcast()
        metadata.title = "Next episode"
        try ID3Writer.taggedMP3(from: bytes, podcast: metadata).write(to: next)
        await app.padRoute.open(next).value
        try #require(file.podcast.url == next && file.podcast.file != nil)
        #expect(app.canAutosave)
    }

    @Test func backgroundingAtReviewRetryKeepsTheHostMP3Unchanged() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "retry-host-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = try mp3(in: s.imported)
        let other = s.imported.appendingPathComponent("other.wav")
        let rate = try AudioIO.decodeMono(url).sampleRate
        try ProductionAudioFixtures.writeSineWAV(to: other, duration: 3, sampleRate: rate)
        let tracks = [url, other]
        let app = padApp(s, defaults: defaults)
        defer { app.workspace.closeMultitrack(confirm: false) }
        let plan = try AutoEditSession(tracks: tracks).load(settings: AutoEditSettings())
        let log = ReviewLog(plan: plan, app: "CastSnip", exported: false)
        try FileManager.default.createDirectory(at: app.workspace.reviewsFolder, withIntermediateDirectories: true)
        let review = app.workspace.reviewsFolder.appendingPathComponent(ReviewLog.fileName(for: plan.sources))
        try log.write(to: review)
        let saved = try #require(MultitrackEditorModel.savedEdit(for: plan.sources, in: app.workspace.reviewsFolder))
        try #require(MultitrackEditorModel.reopenURLs(saved, importedFolder: s.imported) == tracks)
        await app.padRoute.open(url).value
        let file = app.podcastAudioFile
        file.checkpointEdits = nil
        file.getTitle().wrappedValue = "Edited host"
        let bytes = try Data(contentsOf: url)
        try #require(app.canAutosave && file.hasUnsavedChanges && s.drafts.stored(for: url) == .none)
        try #require(s.drafts.fileUnchanged(file, at: url))
        let writer = s.drafts.writeData
        s.drafts.writeData = { _, _ in throw CocoaError(.fileWriteNoPermission) }

        app.documentActions.continueMultitrack(saved)
        let reopen = try #require(app.workspace.trackReopenTask)
        await reopen.value
        let question = try #require(app.pad.dialogs.current)
        try #require(question.choices.map { $0.title } == ["Retry", "Cancel"])
        try #require(app.workspace.trackReopenTask == nil && app.workspace.multitrack == nil && !app.showDiscardAlert)
        try #require(file.hasUnsavedChanges && s.drafts.stored(for: url) == .none)
        try #require(try Data(contentsOf: url) == bytes)

        app.sceneChanged(.background)
        #expect(app.pad.dialogs.current?.id == question.id)
        #expect(file.hasUnsavedChanges && file.podcast.url == url)
        #expect(try Data(contentsOf: url) == bytes)

        s.drafts.writeData = writer
        app.pad.dialogs.answer(0, for: question.id)
        try #require(app.workspace.trackReopenTask != nil)
        for _ in 0..<200 where app.workspace.multitrack?.status != .ready {
            try await Task.sleep(for: .milliseconds(50))
        }
        let model = try #require(app.workspace.multitrack)
        #expect(model.status == .ready && model.reviewLogURL == review && model.trackURLs == tracks)
        #expect(draftTitle(s.drafts, url) == "Edited host")
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test(arguments: [false, true])
    func returningToMultitrackChecksEditsMadeDuringTrackResolution(writeFails: Bool) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "return-latest-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = try wav("episode.wav", in: s.imported)
        let tracks = try ["a.wav", "b.wav"].map { try wav($0, in: s.imported, seconds: 3) }
        let app = padApp(s, defaults: defaults)
        defer { app.workspace.closeMultitrack(confirm: false) }
        let plan = try AutoEditSession(tracks: tracks).load(settings: AutoEditSettings())
        let log = ReviewLog(plan: plan, app: "CastSnip", exported: false)
        try FileManager.default.createDirectory(at: app.workspace.reviewsFolder, withIntermediateDirectories: true)
        let review = app.workspace.reviewsFolder.appendingPathComponent(ReviewLog.fileName(for: plan.sources))
        try log.write(to: review)
        MixOrigin.record(file: url, review: review.lastPathComponent, defaults: defaults)
        let saved = try #require(app.workspace.savedEdit(forFile: url))
        try #require(MultitrackEditorModel.reopenURLs(saved, importedFolder: s.imported) == tracks)
        await app.padRoute.open(url).value
        let file = app.podcastAudioFile
        file.checkpointEdits = nil
        file.getTitle().wrappedValue = "Earlier title"
        app.padBackToMultitrack(saved)
        let reopen = try #require(app.workspace.trackReopenTask)
        try #require(app.workspace.multitrack == nil && draftTitle(s.drafts, url) == "Earlier title")
        let revision = file.editRevision
        file.getTitle().wrappedValue = "Latest title"
        try #require(file.editRevision > revision && file.hasUnsavedChanges)
        if writeFails { s.drafts.writeData = { _, _ in throw CocoaError(.fileWriteNoPermission) } }
        await reopen.value
        if writeFails {
            #expect(app.workspace.multitrack == nil)
            #expect(app.pad.dialogs.current?.title == "Couldn’t keep unsaved edits")
            #expect(file.podcast.title == "Latest title" && file.hasUnsavedChanges)
            #expect(draftTitle(s.drafts, url) == "Earlier title")
        } else {
            let model = try #require(app.workspace.multitrack)
            #expect(draftTitle(s.drafts, url) == "Latest title")
            for _ in 0..<200 where model.status != .ready {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(model.status == .ready && model.reviewLogURL == review)
        }
        #expect(app.fileURL == url && file.podcast.url == url)
    }

    @Test(arguments: [false, true])
    func saveOrDiscardCancelsPendingTrackResolution(save: Bool) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "cancel-reopen-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tone = try wav("tone.wav", in: s.root)
        let url = s.imported.appendingPathComponent("draft sample.mp3")
        try LameEncoder.encode(from: tone, to: url, channels: .mono)
        let onDisk = Podcast()
        onDisk.title = "Original title"
        let bytes = try ID3Writer.taggedMP3(from: Data(contentsOf: url), podcast: onDisk)
        try bytes.write(to: url, options: .atomic)
        let rate = try AudioIO.decodeMono(url).sampleRate
        let other = s.imported.appendingPathComponent("other.wav")
        try ProductionAudioFixtures.writeSineWAV(to: other, duration: 3, sampleRate: rate)
        let first = save ? url : s.imported.appendingPathComponent("first.wav")
        if !save { try ProductionAudioFixtures.writeSineWAV(to: first, duration: 2, sampleRate: rate) }
        let tracks = [first, other]
        var plan = try AutoEditSession(tracks: tracks).load(settings: AutoEditSettings())
        var cut = ReviewEdit(kind: .contentTrim, scope: .both, startFrame: Int64(rate / 4), endFrame: Int64(rate / 2),
                             fadeFrames: 0, isEnabled: true)
        cut.decision = .accepted
        plan.edits = [cut]
        let app = padApp(s, defaults: defaults)
        defer { app.workspace.closeMultitrack(confirm: false) }
        let reviews = app.workspace.reviewsFolder
        try FileManager.default.createDirectory(at: reviews, withIntermediateDirectories: true)
        let review = reviews.appendingPathComponent(ReviewLog.fileName(for: plan.sources))
        try ReviewLog(plan: plan, app: "CastSnip", exported: false).write(to: review)
        let saved = try #require(MultitrackEditorModel.savedEdit(for: plan.sources, in: reviews))
        try #require(saved.log.records.first?.id == cut.id)
        try #require(MultitrackEditorModel.reopenURLs(saved, importedFolder: s.imported) == tracks)
        let reviewBytes = try Data(contentsOf: review)
        await app.padRoute.open(url).value
        let file = app.podcastAudioFile
        try #require(file.podcast.file != nil && file.podcast.title == onDisk.title)
        file.checkpointEdits = nil
        file.podcast.logo = nil
        file.getTitle().wrappedValue = "Edited title"
        try #require(app.canAutosave && file.hasUnsavedChanges && s.drafts.stored(for: url) == .none)
        try #require(try Data(contentsOf: url) == bytes)
        if save { try #require(SilenceDetector.warningMessage(for: file, settings: app.silenceSettings) == nil) }

        app.padContinueMultitrack(saved)
        let pending = try #require(app.workspace.trackReopenTask)
        try #require(!pending.isCancelled && app.workspace.multitrack == nil && !app.canAutosave)
        if save {
            var written: Bool?
            app.padSave { written = $0 }
            #expect(written == true)
        } else {
            app.padDiscardEdits()
            try #require(app.pad.dialogs.current?.title == "Discard edits?" && app.pad.pendingDiscard != nil)
        }
        #expect(pending.isCancelled)
        await pending.value
        #expect(app.workspace.trackReopenTask == nil && app.workspace.multitrack == nil)
        #expect(app.fileURL == url && file.podcast.url == url)

        if save {
            #expect(!file.hasUnsavedChanges && s.drafts.stored(for: url) == .none)
            #expect(try Data(contentsOf: url) != bytes)
            let reopened = AudioFile()
            await reopened.loadPodcast(from: url, diskOnly: true)
            #expect(reopened.podcast.title == "Edited title")
        } else {
            let question = try #require(app.pad.dialogs.current)
            #expect(app.pad.pendingDiscard != nil && !app.canAutosave)
            app.keepUnsavedEdits()
            #expect(file.hasUnsavedChanges && draftTitle(s.drafts, url) == "Edited title")
            #expect(try Data(contentsOf: url) == bytes)
            app.pad.dialogs.answer(0, for: question.id)
            for _ in 0..<100 where file.hasUnsavedChanges || file.isLoading || file.podcast.title != onDisk.title {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(file.podcast.title == onDisk.title && !file.hasUnsavedChanges)
            #expect(s.drafts.stored(for: url) == .none && app.pad.pendingDiscard == nil)
            #expect(try Data(contentsOf: url) == bytes)
        }
        #expect(try Data(contentsOf: review) == reviewBytes)
    }

    @Test(arguments: [0, 1, 2])
    func newMultitrackKeepsMP3EditsOnlyAfterTwoTracksAreChosen(_ selectedCount: Int) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "track-picker-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = try mp3(in: s.imported)
        let tracks = try ["a.wav", "b.wav"].map { try wav($0, in: s.imported, seconds: 3) }
        let app = padApp(s, defaults: defaults)
        defer { app.workspace.closeMultitrack(confirm: false) }
        let file = app.podcastAudioFile
        await app.padRoute.open(url).value
        let bytes = try Data(contentsOf: url)
        try #require(app.canAutosave && file.podcast.file != nil)
        file.getTitle().wrappedValue = "Edited title"
        try #require(file.hasUnsavedChanges && s.drafts.stored(for: url) == .none)
        let picker = FilePickerCenter(bookmarks: app.pad.bookmarks)
        app.padChooseHostTracks(picker: picker)
        try #require(picker.isPresenting)
        #expect(file.hasUnsavedChanges && app.fileURL == url)
        #expect(try Data(contentsOf: url) == bytes)

        picker.dismissed()
        // No result is delivered on cancellation.
        if selectedCount > 0 {
            picker.finish(.success(Array(tracks.prefix(selectedCount))))
        }
        if selectedCount < 2 {
            #expect(app.workspace.multitrack == nil && file.hasUnsavedChanges)
            #expect(try Data(contentsOf: url) == bytes)
        } else {
            let model = try #require(app.workspace.multitrack)
            #expect(model.trackURLs == tracks)
            #expect(!file.hasUnsavedChanges && app.fileURL == url)
            #expect(try Data(contentsOf: url) != bytes)
            let reopened = AudioFile()
            await reopened.loadPodcast(from: url)
            #expect(reopened.podcast.title == "Edited title")
        }
    }

    @Test func shareOpensTheEncodeSheetForAMix() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "share-mix-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try wav("episode.wav", in: s.imported)
        var shared: [URL] = []
        let app = padApp(s, defaults: defaults, shareEncodedOutput: { shared.append(contentsOf: $0) })
        await app.padRoute.open(source).value
        try #require(app.podcastAudioFile.podcast.file != nil && app.pad.encodeOptions == nil)
        try #require(app.autosaveURL == source && !AudioFile.isMP3(source) && shared.isEmpty)

        let share = try #require(app.documentActions.share)
        share()
        let options = try #require(app.pad.encodeOptions)
        #expect(options.source == source && !options.isSaveAs && !options.requiresTags)
        #expect(shared.isEmpty && app.fileURL == source)
    }

    @Test func shareSavesATaggedCopyOfAnMP3() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "share-mp3-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tone = try wav("tone.wav", in: s.root)
        let source = s.imported.appendingPathComponent("\(suite).mp3")
        try LameEncoder.encode(from: tone, to: source, channels: .mono)
        let output = ExportsFolder.url.appendingPathComponent(source.lastPathComponent)
        defer { try? FileManager.default.removeItem(at: output) }
        try #require(!FileManager.default.fileExists(atPath: output.path))
        var shared: [URL] = []
        let app = padApp(s, defaults: defaults, shareEncodedOutput: { shared.append(contentsOf: $0) })
        let file = app.podcastAudioFile
        await app.padRoute.open(source).value
        try #require(file.podcast.file != nil && app.autosaveURL == source && AudioFile.isMP3(source))
        try #require(file.podcast.title != "Shared title" && app.pad.encodeOptions == nil && shared.isEmpty)
        file.checkpointEdits = nil
        file.podcast.logo = nil
        file.getTitle().wrappedValue = "Shared title"
        try #require(file.hasUnsavedChanges)
        try #require(SilenceDetector.warningMessage(for: file, settings: app.silenceSettings) == nil)

        let share = try #require(app.documentActions.share)
        share()
        #expect(app.pad.encodeOptions == nil)
        #expect(shared.map { $0.path } == [output.path])
        #expect(app.fileURL?.path == output.path && !file.hasUnsavedChanges)
        let reopened = AudioFile()
        await reopened.loadPodcast(from: output, diskOnly: true)
        #expect(reopened.podcast.title == "Shared title")
    }

    @Test(arguments: ["wav", "mp3"])
    func shareIsUnavailableAfterAFailedLoad(_ fileExtension: String) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "share-failed-load-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = s.imported.appendingPathComponent("corrupt.\(fileExtension)")
        try Data("not audio".utf8).write(to: source)
        let app = padApp(s, defaults: defaults)
        await app.padRoute.open(source).value
        let file = app.podcastAudioFile
        try #require(file.podcast.file == nil && !file.isLoading)
        try #require(app.autosaveURL == source && app.pad.progressTitle == nil)
        file.errorMessage = nil
        #expect(app.documentActions.share == nil)
    }

    @Test(arguments: [false, true])
    func shareIsUnavailableWithoutALoadedFileAndUntilAllJobsFinish(finishNewestFirst: Bool) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "share-disabled-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try wav("episode.wav", in: s.imported)
        let next = try wav("next.wav", in: s.imported)
        let app = padApp(s, defaults: defaults)
        let file = app.podcastAudioFile
        try #require(app.fileURL == nil && file.podcast.url == nil)
        #expect(app.documentActions.share == nil)

        let load = app.padRoute.open(source)
        #expect(app.documentActions.share == nil)
        await load.value
        try #require(file.podcast.file != nil && app.autosaveURL == source && !file.isLoading)
        try #require(app.pad.progressTitle == nil && app.documentActions.share != nil)

        file.isLoading = true
        #expect(app.documentActions.share == nil)
        file.isLoading = false
        let encode = app.pad.beginExport("Encoding episode.mp3…")
        try #require(app.pad.progressTitle == encode.title)
        #expect(app.documentActions.share == nil)
        encode.progress = 0.5
        let clips = app.pad.beginExport("Exporting chapter clips…")
        try #require(app.pad.progressTitle == clips.title)
        #expect(app.documentActions.share == nil)

        let finished = finishNewestFirst ? clips : encode
        let remaining = finishNewestFirst ? encode : clips
        app.pad.endExport(finished)
        #expect(app.documentActions.share == nil)
        #expect(app.pad.progressTitle == remaining.title && app.pad.progress == remaining.progress)
        app.pad.endExport(remaining)
        #expect(app.pad.progressTitle == nil)
        #expect(app.documentActions.share != nil)

        // The window names the next file before its load starts.
        app.pad.document.open(next)
        try #require(app.fileURL == next && file.podcast.url == source && !file.isLoading)
        #expect(app.documentActions.share == nil)
    }

    @Test(arguments: ["nothing", "chapters", "art", "summary"])
    func encodeFooterSaysWhatAnUntaggedMP3Loses(_ content: String) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "encode-footer-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = padApp(s, defaults: defaults)
        await app.padRoute.open(try wav("episode.wav", in: s.imported)).value
        let podcast = app.podcastAudioFile.podcast
        try #require(podcast.file != nil && app.pad.encodeOptions == nil)
        podcast.chapters = content == "chapters" ? [Chapter(title: "Topic", startTime: 0, endTime: 1000)] : []
        podcast.logo = content == "art" ? TestImage.solid(.blue, side: 2) : nil
        podcast.summary = content == "summary" ? "About this episode" : ""
        try #require(!podcast.chapters.isEmpty == (content == "chapters"))
        try #require((podcast.logo != nil) == (content == "art"))
        try #require(!podcast.summary.isEmpty == (content == "summary"))

        app.padEncodeOptions()
        var options = try #require(app.pad.encodeOptions)
        let warning = "With ID3 tags off, the MP3 will have no chapters, art or summary."
        options.includeTags = false
        #expect(options.tagsFooter.contains(warning) == (content != "nothing"))
        options.includeTags = true
        #expect(options.tagsFooter
                == "Write show info, chapters, and artwork. The MP3 is saved in Files › On My iPad › CastSnip › Exports.")
    }

    @Test func encodeFooterUpdatesWhenArtworkArrivesAfterOpeningTheSheet() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "encode-footer-live-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = padApp(s, defaults: defaults)
        let source = try wav("episode.wav", in: s.imported)
        await app.padRoute.open(source).value
        let file = app.podcastAudioFile
        let podcast = file.podcast
        try #require(podcast.file != nil && app.autosaveURL == source)
        podcast.chapters = []
        podcast.logo = nil
        podcast.summary = ""
        file.checkpointEdits = nil
        try #require(podcast.chapters.isEmpty && podcast.logo == nil && podcast.summary.isEmpty)
        try #require(app.pad.encodeOptions == nil)
        app.padEncodeOptions()
        var options = try #require(app.pad.encodeOptions)
        try #require(options.source == source)
        options.includeTags = false
        let warning = "With ID3 tags off, the MP3 will have no chapters, art or summary."
        try #require(!options.tagsFooter.contains(warning))

        let footerChanged = Mutex(false)
        withObservationTracking {
            _ = options.tagsFooter
        } onChange: {
            footerChanged.withLock { $0 = true }
        }
        file.setCoverArt(TestImage.solid(.blue, side: 2))
        try #require(podcast.logo != nil && app.pad.encodeOptions?.id == options.id)
        let didUpdateFooter = footerChanged.withLock { $0 }
        #expect(didUpdateFooter)
        #expect(options.tagsFooter.contains(warning))
        options.includeTags = true
        #expect(!options.tagsFooter.contains(warning))
        options.includeTags = false
        #expect(options.tagsFooter.contains(warning))
    }

    @Test func shareButtonIsAtLeast44PointsEachWay() throws {
        let proposal = CGSize(width: 200, height: 200)
        let unframed = UIHostingController(rootView: Button {} label: {
            Label("Share", systemImage: "square.and.arrow.up")
                .labelStyle(.iconOnly)
        }.buttonStyle(.plain))
        let iconSize = unframed.sizeThatFits(in: proposal)
        try #require(iconSize.width < 44 || iconSize.height < 44)

        let host = UIHostingController(rootView: PadShareButton(action: {}).buttonStyle(.plain))
        let size = host.sizeThatFits(in: proposal)
        #expect(size.width >= 44 && size.height >= 44)
    }
    #endif

    @Test(arguments: ["write", "unconfirmed", "newer edit"])
    func leavingRequiresConfirmationThatTheLatestDraftWasKept(_ problem: String) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("episode.wav", in: s.imported)
        let next = try wav("next.wav", in: s.imported)
        let window = Window()
        let file = AudioFile()
        let route = window.route(file, drafts: s.drafts, dialogs: DialogCenter())
        await route.open(url).value
        file.getTitle().wrappedValue = "Earlier edit"
        try #require(s.drafts.keep(file, window: url) == .written)
        file.getTitle().wrappedValue = "Latest edit"
        try #require(file.hasUnsavedChanges && draftTitle(s.drafts, url) == "Earlier edit")
        let writer = s.drafts.writeData
        switch problem {
        case "write": s.drafts.writeData = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        case "unconfirmed": window.document.open(next)
        default:
            s.drafts.writeStep = { step in
                if step == .staged { file.getTitle().wrappedValue = "Edit during write" }
            }
        }
        var questions: [String] = []
        let load = route.requestLeave(then: .close, canAutosave: false, autosave: { false }) { questions.append($0) }
        #expect(load == nil)
        #expect(questions.count == 1)
        #expect(questions.first?.contains("Couldn’t") == true)
        #expect(file.podcast.url == url && file.hasUnsavedChanges)
        let latest = problem == "newer edit" ? "Edit during write" : "Latest edit"
        #expect(file.podcast.title == latest)
        #expect(draftTitle(s.drafts, url) == (problem == "newer edit" ? "Latest edit" : "Earlier edit"))

        s.drafts.writeData = writer
        s.drafts.writeStep = { _ in }
        window.document.open(url)
        route.requestLeave(then: .close, canAutosave: false, autosave: { false }) { questions.append($0) }
        #expect(questions.count == 1 && file.podcast.url == nil)
        await route.open(url).value
        #expect(file.podcast.title == latest)
    }

    @Test(arguments: ["owned", "write failure", "external"])
    func leavingAnMP3SavesTagsOrKeepsDraft(_ kind: String) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try mp3(in: kind == "external" ? s.root : s.imported)
        let file = AudioFile()
        let route = Window().route(file, drafts: s.drafts, dialogs: DialogCenter())
        await route.open(url).value
        try #require(file.podcast.file != nil && file.canSaveInPlace(to: url))
        let bytes = try Data(contentsOf: url)
        edit(file, title: "Saved title", chapter: "Saved chapter")
        try #require(file.hasUnsavedChanges && s.drafts.stored(for: url) == .none)
        var attempts = 0
        var questions: [String] = []
        route.requestLeave(then: .close, canAutosave: kind != "external", autosave: {
            attempts += 1
            if kind == "write failure" { return false }
            return (try? s.drafts.autosave(file, at: url)) != nil
        }) { questions.append($0) }
        #expect(attempts == (kind == "external" ? 0 : 1) && questions.isEmpty && file.podcast.url == nil)
        #expect((try Data(contentsOf: url) == bytes) == (kind != "owned"))
        #expect(draftTitle(s.drafts, url) == (kind == "owned" ? nil : "Saved title"))
        await route.open(url).value
        #expect(file.podcast.title == "Saved title")
        #expect(file.podcast.chapters.contains { $0.title == "Saved chapter" })
    }

    #if os(iOS)
    @Test(arguments: ["title", "link", "start", "add", "delete", "visibility", "picture", "cover",
                      "show", "episode", "authors", "year", "summary", "undo", "redo"])
    func everyMetadataEditSchedulesADraftAndSurvivesLeaving(_ kind: String) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("metadata.wav", in: s.imported, seconds: 6)
        let file = AudioFile()
        let route = Window().route(file, drafts: s.drafts, dialogs: DialogCenter())
        await route.open(url).value
        try #require(file.podcast.file != nil && file.checkpointEdits != nil)
        let first = file.addChapter(at: 0, durationMillis: 6000)
        let chapter = file.addChapter(at: 2000, durationMillis: 6000)
        first.title = "Opening"
        chapter.title = "Topic"
        let undo = UndoManager()
        undo.groupsByEvent = false
        if kind == "undo" || kind == "redo" {
            undo.beginUndoGrouping()
            file.setEpisodeTitle("Suggested", undoManager: undo)
            undo.endUndoGrouping()
            if kind == "redo" { undo.undo() }
            try #require(kind == "undo" ? undo.canUndo : undo.canRedo)
        }
        try #require(s.drafts.keep(file, window: url) == .written)
        let before = try #require(storedDraft(s.drafts, url))
        file.markAsSaved()
        let revision = file.editRevision
        let picture = TestImage.solid(.blue, side: 2)
        switch kind {
        case "title": file.titleBinding(for: chapter).wrappedValue = "Changed topic"
        case "link": file.urlBinding(for: chapter).wrappedValue = "https://example.com/topic"
        case "start": file.moveChapterStart(chapter, to: 3000, durationMillis: 6000)
        case "add": _ = file.addChapter(at: 4000, durationMillis: 6000)
        case "delete": file.deleteChapter(chapter)
        case "visibility": file.visibleBinding(for: chapter).wrappedValue = false
        case "picture": file.setImage(picture, for: chapter)
        case "cover": file.setCoverArt(picture)
        case "show": file.getTitle().wrappedValue = "Changed show"
        case "episode": file.getEpisode().wrappedValue = "Changed episode"
        case "authors": file.getAuthors().wrappedValue = "Changed authors"
        case "year": file.getYear().wrappedValue = "2020"
        case "summary": file.getSummary().wrappedValue = "Changed summary"
        case "undo": undo.undo()
        case "redo": undo.redo()
        default: Issue.record("Unknown metadata edit")
        }
        try #require(file.hasUnsavedChanges && file.editRevision > revision)
        for _ in 0..<40 where storedDraft(s.drafts, url)?.chapterDocumentRevision == before.chapterDocumentRevision {
            try await Task.sleep(for: .milliseconds(100))
        }
        let written = try #require(storedDraft(s.drafts, url))
        try #require(written.chapterDocumentRevision != before.chapterDocumentRevision)
        let chapterCount = kind == "add" ? 3 : (kind == "delete" ? 1 : 2)
        try #require(written.chapters.count == chapterCount)
        switch kind {
        case "title": #expect(written.chapters[1].title == "Changed topic")
        case "link": #expect(written.chapters[1].url == "https://example.com/topic")
        case "start": #expect(written.chapters[1].startTime == 3000 && written.chapters[0].endTime == 3000)
        case "add": #expect(written.chapters.count == 3)
        case "delete": #expect(written.chapters.count == 1)
        case "visibility": #expect(written.chapters[1].isHidden)
        case "picture": #expect(written.chapters[1].art != nil)
        case "cover": #expect(written.cover != nil)
        case "show": #expect(written.title == "Changed show")
        case "episode": #expect(written.episode == "Changed episode")
        case "authors": #expect(written.artist == "Changed authors")
        case "year": #expect(written.year == "2020")
        case "summary": #expect(written.summary == "Changed summary")
        case "undo": #expect(written.episode != "Suggested")
        case "redo": #expect(written.episode == "Suggested")
        default: break
        }
        var questions: [String] = []
        route.requestLeave(then: .close, canAutosave: false, autosave: { false }) { questions.append($0) }
        #expect(questions.isEmpty && file.podcast.url == nil)
        await route.open(url).value
        #expect(file.podcast.title == written.title && file.podcast.episode == written.episode)
        #expect(file.podcast.artist == written.artist && file.podcast.year == written.year && file.podcast.summary == written.summary)
        try #require(file.podcast.chapters.count == chapterCount)
        #expect(file.podcast.chapters.map { $0.title } == written.chapters.map { $0.title })
        #expect(file.podcast.chapters.map { $0.url } == written.chapters.map { $0.url })
        #expect(file.podcast.chapters.map { $0.startTime } == written.chapters.map { $0.startTime })
        #expect(file.podcast.chapters.map { $0.isHidden } == written.chapters.map { $0.isHidden })
        if kind == "picture" { #expect(bitmap(file.podcast.chapters[1].image) == bitmap(picture)) }
        if kind == "cover" { #expect(bitmap(file.podcast.logo) == bitmap(picture)) }
    }

    @Test func clampedRetimeCheckpointsACorrectionToThePreviousEnd() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try mp3(in: s.imported)
        let tagged = Podcast()
        tagged.chapters = [
            Chapter(title: "Opening", url: "", startTime: 0, endTime: 800, podcastDuration: 6000),
            Chapter(title: "Topic", url: "", startTime: 1000, endTime: 6000, podcastDuration: 6000)
        ]
        try ID3Writer.taggedMP3(from: Data(contentsOf: url), podcast: tagged).write(to: url, options: .atomic)
        let file = AudioFile()
        let route = Window().route(file, drafts: s.drafts, dialogs: DialogCenter())
        await route.open(url).value
        try #require(file.podcast.chapters.count == 2 && !file.hasUnsavedChanges)
        let first = file.podcast.chapters[0]
        let second = file.podcast.chapters[1]
        try #require(first.endTime == 800 && second.startTime == 1000)
        try #require(file.checkpointEdits != nil && s.drafts.stored(for: url) == .none)
        let revision = file.editRevision
        let applied = file.moveChapterStart(second, to: 500, durationMillis: 6000)
        #expect(applied == 1000 && second.startTime == 1000 && first.endTime == 1000)
        try #require(file.hasUnsavedChanges && file.editRevision > revision)
        for _ in 0..<40 where s.drafts.stored(for: url) == .none {
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(storedDraft(s.drafts, url)?.chapters.first?.endTime == 1000)
        await route.open(url, checkpoint: false).value
        #expect(file.podcast.chapters.first?.endTime == 1000)
        #expect(file.podcast.chapters.last?.startTime == 1000)
    }
    #endif

    @Test(arguments: ["close", "replace", "save", "background", "encode"])
    func pendingCheckpointIsFlushedAtTheEpisodeBoundary(_ boundary: String) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = boundary == "save" ? try mp3(in: s.imported) : try wav("boundary.wav", in: s.imported)
        let file = AudioFile()
        let route = Window().route(file, drafts: s.drafts, dialogs: DialogCenter())
        await route.open(url).value
        try #require(file.podcast.file != nil)
        if boundary == "save" { _ = try s.drafts.save(file, to: url, includeTags: true) }
        try #require(s.drafts.stored(for: url) == .none)
        let writes = Mutex(0)
        let writer = s.drafts.writeData
        s.drafts.writeData = { data, url in
            writes.withLock { $0 += 1 }
            try writer(data, url)
        }
        file.getTitle().wrappedValue = "Pending title"
        try #require(file.hasUnsavedChanges && file.podcast.title == "Pending title")
        #expect(writes.withLock { $0 } == 0)
        switch boundary {
        case "close": route.close()
        case "replace": await route.open(try wav("next.wav", in: s.imported)).value
        case "save": _ = try s.drafts.save(file, to: url, includeTags: true)
        case "background": #expect(s.drafts.keepWhileBackgrounding(file, window: url, work: BackgroundWork()) == .written)
        default:
            let snapshot = try #require(s.drafts.encodeSnapshot(for: file, source: url))
            #expect(draftTitle(s.drafts, url) == "Pending title")
            #expect(s.drafts.encodeFinished(snapshot, written: s.root.appendingPathComponent("encoded.mp3"), openingOutput: true) == nil)
        }
        let expected = boundary == "save" || boundary == "encode" ? nil : "Pending title"
        #expect(draftTitle(s.drafts, url) == expected)
        let flushed = writes.withLock { $0 }
        #expect(flushed > 0)
        try await Task.sleep(for: .milliseconds(1400))
        #expect(writes.withLock { $0 } == flushed)
        #expect(draftTitle(s.drafts, url) == expected)
    }

    @Test(arguments: [false, true])
    func carriedMetadataIsCheckpointedAsSoonAsTheNewMixCanBeEdited(conflict: Bool) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("remix.wav", in: s.imported)
        let file = AudioFile()
        await file.loadPodcast(from: url)
        try #require(file.podcast.file != nil && file.podcast.title != "Carried title")
        try #require(s.drafts.stored(for: url) == .none)
        if conflict {
            var old = EditDraft(podcast: file.podcast, file: try s.drafts.identity(of: url))
            old.file.size += 1
            old.title = "Unresolved title"
            try FileManager.default.createDirectory(at: s.drafts.folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(old).write(to: s.drafts.draftURL(for: url))
            try #require(draftTitle(s.drafts, url) == old.title)
        }
        let previous = Podcast()
        previous.title = "Carried title"
        previous.summary = "Carried summary"
        RemixCarryOver.put(MixMetadataSnapshot(podcast: previous, previousSidecar: nil), for: url)
        let dialogs = DialogCenter()
        let route = Window().route(file, drafts: s.drafts, dialogs: dialogs)
        await route.open(url).value
        try #require(file.hasUnsavedChanges && file.podcast.title == previous.title)
        if conflict {
            try #require(file.readOnlyReason == EditDrafts.awaitingAnswerReason)
            try #require(draftTitle(s.drafts, url) == "Unresolved title")
            let question = try #require(dialogs.current)
            let discard = try #require(question.choices.firstIndex { $0.title == "Discard" })
            dialogs.answer(discard, for: question.id)
            #expect(file.readOnlyReason == nil)
        }
        let disk = try #require(storedDraft(s.drafts, url))
        #expect(disk.title == previous.title)
        #expect(disk.summary == previous.summary)
    }

    @Test func aPersistentCheckpointFailureWarnsOnlyOnceUntilRecovery() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("failure.wav", in: s.imported)
        let file = AudioFile()
        let dialogs = DialogCenter()
        let route = Window().route(file, drafts: s.drafts, dialogs: dialogs)
        await route.open(url).value
        try #require(file.podcast.file != nil && file.errorMessage == nil)
        let attempts = Mutex(0)
        let writer = s.drafts.writeData
        s.drafts.writeData = { _, _ in
            attempts.withLock { $0 += 1 }
            throw CocoaError(.fileWriteNoPermission)
        }
        file.getTitle().wrappedValue = "First"
        for _ in 0..<40 where dialogs.current == nil { try await Task.sleep(for: .milliseconds(100)) }
        try #require(attempts.withLock { $0 } > 0)
        let warning = try #require(dialogs.current)
        dialogs.dismiss(warning.id)
        let first = attempts.withLock { $0 }
        file.getTitle().wrappedValue = "Second"
        for _ in 0..<40 where attempts.withLock({ $0 }) == first { try await Task.sleep(for: .milliseconds(100)) }
        try #require(attempts.withLock { $0 } > first && file.podcast.title == "Second")
        #expect(dialogs.current == nil)
        s.drafts.writeData = writer
        file.checkpointEditsNow?()
        try #require(draftTitle(s.drafts, url) == "Second")
        s.drafts.writeData = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        file.getTitle().wrappedValue = "Third"
        file.checkpointEditsNow?()
        #expect(dialogs.current != nil)
    }

    @Test(arguments: ["close", "replace", "reported", "saved copy"])
    func aFailedCheckpointWarningSurvivesLeavingTheEpisode(_ boundary: String) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let source = boundary == "saved copy" ? try mp3(in: s.imported) : try wav("source.wav", in: s.imported)
        let output = try wav("output.wav", in: s.imported)
        let audio = AudioFile()
        let dialogs = DialogCenter()
        let route = Window().route(audio, drafts: s.drafts, dialogs: dialogs)
        await route.open(source).value
        try #require(audio.podcast.url == source && audio.podcast.file != nil)
        var outgoing = source
        if boundary == "saved copy" {
            audio.getTitle().wrappedValue = "Saved title"
            // Saving remembers the cover in the test host's preferences, which every later load decodes.
            audio.podcast.logo = TestImage.solid(.blue, side: 2)
            let saved = try route.saveCopy(from: source, to: s.root.appendingPathComponent("copy.mp3"))
            outgoing = saved.url
            try #require(audio.podcast.url == outgoing && saved.result.resolutionError == nil)
        }
        try #require(dialogs.current == nil && s.drafts.stored(for: outgoing) == .none)
        let attempts = Mutex(0)
        s.drafts.writeData = { _, _ in
            attempts.withLock { $0 += 1 }
            throw CocoaError(.fileWriteNoPermission)
        }
        audio.getTitle().wrappedValue = "Unwritten title"
        try #require(audio.hasUnsavedChanges && attempts.withLock { $0 } == 0)
        if boundary == "reported" || boundary == "saved copy" { audio.checkpointEditsNow?() }
        if boundary == "close" {
            route.close()
            #expect(audio.podcast.url == nil)
        } else {
            await route.open(output).value
            #expect(audio.podcast.url == output)
        }
        try #require(attempts.withLock { $0 } > 0 && s.drafts.stored(for: outgoing) == .none)
        let warning = try #require(dialogs.current)
        #expect(warning.message.contains(outgoing.lastPathComponent))
        #expect(warning.message.contains("unsaved edits couldn’t be kept"))
        dialogs.dismiss(warning.id)
        #expect(dialogs.current == nil)
    }

    @Test func anEditMadeDuringOrAfterBackgroundingIsInTheNextDraft() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("later-edit.wav", in: s.imported)
        let (file, _) = await open(url, s.drafts)
        edit(file, title: "Backgrounded", chapter: "Chapter")
        s.drafts.writeStep = { step in
            guard step == .staged else { return }
            file.getTitle().wrappedValue = "Arrived during the write"
            file.markAsModified()
        }
        #expect(s.drafts.keepWhileBackgrounding(file, window: url, work: BackgroundWork()) == .written)
        #expect(draftTitle(s.drafts, url) == "Backgrounded")

        s.drafts.writeStep = { _ in }
        let later = TestImage.solid(.purple, side: 2)
        file.podcast.chapters.first?.image = later
        file.markAsModified()
        #expect(s.drafts.keepWhileBackgrounding(file, window: url, work: BackgroundWork()) == .written)
        let draft = try #require(storedDraft(s.drafts, url))
        #expect(draft.title == "Arrived during the write")
        let laterPixels = try #require(bitmap(later))
        #expect(bitmap(draft.chapters.first?.art.flatMap { draft.pictures?[$0] }) == laterPixels)
        #expect(scratchEntries(s.drafts).isEmpty)
    }

    @Test func aMovedAsideDraftThatCantBeDeletedIsReportedAndRetriedAlone() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("aside.wav", in: s.imported)
        let (file, _) = await open(url, s.drafts)
        edit(file, title: "Discarded", chapter: "Chapter")
        file.podcast.logo = TestImage.solid(.red, side: 2)
        #expect(s.drafts.keep(file, window: url) == .written)
        let remove = s.drafts.removeDraft
        s.drafts.removeDraft = { url in
            if url.lastPathComponent.hasPrefix(EditDrafts.scratchPrefix) { throw CocoaError(.fileWriteNoPermission) }
            try remove(url)
        }

        let failure = try #require(s.drafts.discardEdits(in: file))
        #expect(s.drafts.stored(for: url) == .none)
        #expect(scratchEntries(s.drafts).count == 1)

        let (reopened, _) = await open(url, s.drafts)
        edit(reopened, title: "Newer", chapter: "Chapter")
        #expect(s.drafts.keep(reopened, window: url) == .written)
        #expect(s.drafts.retryResolution(failure) != nil)
        #expect(scratchEntries(s.drafts).count == 1)

        s.drafts.removeDraft = remove
        #expect(s.drafts.retryResolution(failure) == nil)
        #expect(scratchEntries(s.drafts).isEmpty)
        #expect(draftTitle(s.drafts, url) == "Newer")
    }

    @Test(arguments: [EditDrafts.WriteStep.picturesStaged, .staged, .swapped])
    func anInterruptedDraftWriteLeavesTheOldOrTheNewDraft(step: EditDrafts.WriteStep) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("interrupted.wav", in: s.imported)
        let (file, _) = await open(url, s.drafts)
        let oldCover = TestImage.solid(.red, side: 2)
        let newCover = TestImage.solid(.blue, side: 2)
        let chapterArt = TestImage.solid(.green, side: 2)
        edit(file, title: "Old", chapter: "Chapter")
        file.podcast.logo = oldCover
        #expect(s.drafts.keep(file, window: url) == .written)

        edit(file, title: "New", chapter: "Chapter")
        file.podcast.logo = newCover
        file.podcast.chapters.first?.image = chapterArt
        let folder = s.drafts.folder
        let imported = s.imported
        var interruptedTitle: String?
        var interruptedCover: Bitmap?
        s.drafts.writeStep = { reached in
            guard reached == step else { return }
            let relaunched = EditDrafts(folder: folder, importedDirectory: imported)
            let draft = storedDraft(relaunched, url)
            interruptedTitle = draft?.title
            interruptedCover = bitmap(draft?.cover.flatMap { draft?.pictures?[$0] })
            throw CancellationError()
        }
        if case .failed = s.drafts.keep(file, window: url) {} else { Issue.record("Expected an interrupted write") }

        let swapped = step == .swapped
        let expectedTitle = swapped ? "New" : "Old"
        let expectedCover = try #require(bitmap(swapped ? newCover : oldCover))
        #expect(interruptedTitle == expectedTitle)
        #expect(interruptedCover == expectedCover)

        let relaunched = EditDrafts(folder: folder, importedDirectory: imported)
        #expect(scratchEntries(relaunched).isEmpty)
        let (restored, outcome) = await open(url, relaunched)
        #expect(outcome == .applied)
        #expect(restored.podcast.title == expectedTitle)
        #expect(bitmap(restored.podcast.logo) == expectedCover)
        let chapter = try #require(restored.podcast.chapters.first)
        if swapped {
            let expectedArt = try #require(bitmap(chapterArt))
            #expect(bitmap(chapter.image) == expectedArt)
        } else {
            #expect(chapter.image == nil)
        }
    }

    @Test func aLeftoverScratchFolderIsRemovedAtLaunch() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("scratch.wav", in: s.imported)
        let (file, _) = await open(url, s.drafts)
        edit(file, title: "Kept", chapter: "Chapter")
        #expect(s.drafts.keep(file, window: url) == .written)

        let scratch = s.drafts.folder.appendingPathComponent(EditDrafts.scratchPrefix + "left-over")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        try Data("{}".utf8).write(to: scratch.appendingPathComponent(EditDrafts.draftFileName))

        let relaunched = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported)
        #expect(!FileManager.default.fileExists(atPath: scratch.path))
        #expect(draftTitle(relaunched, url) == "Kept")
    }

    @Test(arguments: ["missing picture", "damaged picture", "missing draft.json"])
    func aDraftWithAMissingOrDamagedFileIsKeptAndNotApplied(damage: String) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("damaged-art.wav", in: s.imported)
        let (file, _) = await open(url, s.drafts)
        let loadedTitle = file.podcast.title
        edit(file, title: "Legacy", chapter: "Old chapter")
        try writeTextOnlyDraft(for: file, at: url, s.drafts)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: s.drafts.draftURL(for: url).path)
        edit(file, title: "Kept", chapter: "Chapter")
        file.podcast.logo = TestImage.solid(.blue, side: 2)
        file.podcast.chapters.first?.image = TestImage.solid(.green, side: 2)
        #expect(s.drafts.keep(file, window: url) == .written)

        let folder = s.drafts.draftFolder(for: url)
        let digest = try #require(storedDraft(s.drafts, url)?.cover)
        let picture = folder.appendingPathComponent(digest + ".png")
        switch damage {
        case "missing picture":
            try FileManager.default.removeItem(at: picture)
        case "damaged picture":
            var data = try Data(contentsOf: picture)
            data[data.index(before: data.endIndex)] ^= 1
            try data.write(to: picture)
        default:
            try FileManager.default.removeItem(at: folder.appendingPathComponent(EditDrafts.draftFileName))
        }
        func snapshot() throws -> [String: Data] {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            return try Dictionary(uniqueKeysWithValues: names.map { name in
                (name, try Data(contentsOf: folder.appendingPathComponent(name)))
            })
        }
        let before = try snapshot()

        let reopened = AudioFile()
        let dialogs = DialogCenter()
        await openInWindow(url, reopened, drafts: s.drafts, dialogs: dialogs)
        try #require(reopened.errorMessage?.contains("couldn’t be read") == true)
        #expect(reopened.podcast.title == loadedTitle)
        #expect(reopened.podcast.logo == nil)
        #expect(!reopened.hasUnsavedChanges)
        if case .unreadable = s.drafts.stored(for: url) {} else { Issue.record("Expected an unreadable draft") }

        reopened.errorMessage = nil
        try #require(dialogs.current == nil && reopened.readOnlyReason == nil)
        reopened.getTitle().wrappedValue = "First edit"
        try #require(reopened.hasUnsavedChanges && reopened.checkpointEditsNow != nil)
        reopened.checkpointEditsNow?()
        #expect(dialogs.current == nil)
        reopened.getTitle().wrappedValue = "Second edit"
        reopened.checkpointEditsNow?()
        #expect(dialogs.current == nil)
        #expect(reopened.errorMessage == nil)
        if case .failed = s.drafts.finishCheckpointing(reopened, window: url, dialogs: dialogs) {} else {
            Issue.record("Expected the draft to be kept")
        }
        #expect(dialogs.current == nil)
        #expect(try snapshot() == before)
    }

    @Test func aNewerTextDraftUnderTheCurrentKeyWinsOverAnOlderFolder() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("edition.wav", in: s.imported)
        let (file, outcome) = await open(url, s.drafts)
        try #require(outcome == .none && file.podcast.file != nil)
        edit(file, title: "Older folder", chapter: "Chapter")
        try #require(s.drafts.keep(file, window: url) == .written)
        let json = s.drafts.draftFolder(for: url).appendingPathComponent(EditDrafts.draftFileName)
        let older = try Data(contentsOf: json)
        edit(file, title: "Newer text", chapter: "Chapter")
        try writeTextOnlyDraft(for: file, at: url, s.drafts)
        let text = s.drafts.draftURL(for: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: json.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 200)], ofItemAtPath: text.path)
        try #require(try Data(contentsOf: json) == older && FileManager.default.fileExists(atPath: text.path))
        let (restored, result) = await open(url, s.drafts)
        #expect(result == .applied)
        #expect(restored.podcast.title == "Newer text")
        let entries = try FileManager.default.contentsOfDirectory(at: s.drafts.folder, includingPropertiesForKeys: nil)
        let backup = try #require(entries.first { $0.lastPathComponent.hasPrefix(".preserved-") })
        #expect(try Data(contentsOf: backup.appendingPathComponent(EditDrafts.draftFileName)) == older)
    }

    @Test(arguments: [false, true])
    func aNewerFolderKeepsAnOlderTextDraftForDifferentAudio(save: Bool) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = save ? try mp3(in: s.imported) : try wav("replacement.wav", in: s.imported)
        let (original, outcome) = await open(url, s.drafts)
        try #require(outcome == .none && original.podcast.file != nil)
        edit(original, title: "Original episode draft", chapter: "Original chapter")
        try writeTextOnlyDraft(for: original, at: url, s.drafts)
        let text = s.drafts.draftURL(for: url)
        let bytes = try Data(contentsOf: text)
        let originalIdentity = try JSONDecoder().decode(EditDraft.self, from: bytes).file
        try FileManager.default.removeItem(at: text)

        try FileManager.default.setAttributes([.modificationDate: originalIdentity.modified.addingTimeInterval(-3600)],
                                              ofItemAtPath: url.path)
        let (replacement, replacementOutcome) = await open(url, s.drafts)
        try #require(replacementOutcome == .none && replacement.podcast.file != nil)
        edit(replacement, title: "Replacement draft", chapter: "Replacement chapter")
        try #require(s.drafts.keep(replacement, window: url) == .written)
        let json = s.drafts.draftFolder(for: url).appendingPathComponent(EditDrafts.draftFileName)
        let accepted = try JSONDecoder().decode(EditDraft.self, from: Data(contentsOf: json))
        try bytes.write(to: text)
        let oldDate = Date(timeIntervalSince1970: 100)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: text.path)
        let replacementIdentity = try s.drafts.identity(of: url)
        try #require(accepted.file == replacementIdentity && accepted.file != originalIdentity)
        let checkpointDate = try #require(FileManager.default.attributesOfItem(atPath: json.path)[.modificationDate] as? Date)
        try #require(checkpointDate > oldDate)
        try #require(try Data(contentsOf: text) == bytes)

        let relaunched = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported)
        let reopened = AudioFile()
        let dialogs = DialogCenter()
        await openInWindow(url, reopened, drafts: relaunched, dialogs: dialogs)
        try #require(reopened.hasUnsavedChanges && reopened.podcast.title == "Replacement draft")
        #expect(reopened.errorMessage?.contains("kept separately") == true)
        reopened.errorMessage = nil
        reopened.getTitle().wrappedValue = "Replacement edited"
        reopened.checkpointEditsNow?()
        #expect(reopened.errorMessage == nil && dialogs.current == nil)
        if save {
            #expect(try relaunched.save(reopened, to: url, includeTags: true).resolutionError == nil)
        } else {
            #expect(relaunched.discardEdits(in: reopened) == nil)
        }
        #expect(relaunched.stored(for: url) == .none)
        let entries = try FileManager.default.contentsOfDirectory(at: relaunched.folder, includingPropertiesForKeys: nil)
        let preserved = try #require(entries.first { $0.lastPathComponent.hasPrefix(".preserved-") })
        #expect(try Data(contentsOf: preserved) == bytes)
    }

    @Test func aCheckpointSupersedesFutureDatedTextFromBeforeAClockCorrection() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("clock.wav", in: s.imported)
        let (file, outcome) = await open(url, s.drafts)
        try #require(outcome == .none && file.podcast.file != nil)
        edit(file, title: "Old text", chapter: "Chapter")
        try writeTextOnlyDraft(for: file, at: url, s.drafts)
        let text = s.drafts.draftURL(for: url)
        let bytes = try Data(contentsOf: text)
        let future = Date(timeIntervalSinceNow: 86_400)
        try FileManager.default.setAttributes([.modificationDate: future], ofItemAtPath: text.path)
        let (reopened, restored) = await open(url, s.drafts)
        try #require(restored == .applied && reopened.podcast.title == "Old text")
        reopened.getTitle().wrappedValue = "New checkpoint"
        try #require(s.drafts.keep(reopened, window: url) == .written)
        let json = s.drafts.draftFolder(for: url).appendingPathComponent(EditDrafts.draftFileName)
        let date = try #require(FileManager.default.attributesOfItem(atPath: json.path)[.modificationDate] as? Date)
        try #require(date < future)
        try #require(try Data(contentsOf: text) == bytes)
        let relaunched = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported)
        let (latest, result) = await open(url, relaunched)
        #expect(result == .applied)
        #expect(latest.podcast.title == "New checkpoint")
        #expect(try Data(contentsOf: text) == bytes)

        // A different text revision has its own date and is eligible for recovery.
        edit(latest, title: "Independent text", chapter: "Chapter")
        try writeTextOnlyDraft(for: latest, at: url, relaunched)
        try FileManager.default.setAttributes([.modificationDate: future], ofItemAtPath: text.path)
        try #require(try Data(contentsOf: text) != bytes)
        let (independent, independentResult) = await open(url, relaunched)
        #expect(independentResult == .applied)
        #expect(independent.podcast.title == "Independent text")
    }

    @Test(arguments: ["truncated", "malformed digest"])
    func aDamagedCheckpointCannotResurrectFutureDatedText(damage: String) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("clock-damaged.wav", in: s.imported)
        let (file, outcome) = await open(url, s.drafts)
        try #require(outcome == .none && file.podcast.file != nil)
        edit(file, title: "Obsolete text", chapter: "Chapter")
        try writeTextOnlyDraft(for: file, at: url, s.drafts)
        let text = s.drafts.draftURL(for: url)
        let bytes = try Data(contentsOf: text)
        let future = Date(timeIntervalSinceNow: 86_400)
        try FileManager.default.setAttributes([.modificationDate: future], ofItemAtPath: text.path)
        file.getTitle().wrappedValue = "New checkpoint"
        try #require(s.drafts.keep(file, window: url) == .written)
        let json = s.drafts.draftFolder(for: url).appendingPathComponent(EditDrafts.draftFileName)
        let checkpoint = try JSONDecoder().decode(EditDraft.self, from: Data(contentsOf: json))
        try #require(checkpoint.supersededTextDigest == EditDrafts.digest(of: bytes))
        let damaged: Data
        if damage == "malformed digest" {
            var corrupt = checkpoint
            corrupt.supersededTextDigest = "invalid"
            damaged = try JSONEncoder().encode(corrupt)
            let decoded = try JSONDecoder().decode(EditDraft.self, from: damaged)
            try #require(decoded.file == checkpoint.file && decoded.supersededTextDigest == "invalid")
        } else {
            damaged = Data("{".utf8)
        }
        try damaged.write(to: json)
        let date = try #require(FileManager.default.attributesOfItem(atPath: json.path)[.modificationDate] as? Date)
        try #require(date < future && checkpoint.title == "New checkpoint")
        let relaunched = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported)
        let reopened = AudioFile()
        let dialogs = DialogCenter()
        await openInWindow(url, reopened, drafts: relaunched, dialogs: dialogs)
        #expect(!reopened.hasUnsavedChanges && reopened.podcast.title != "Obsolete text")
        #expect(reopened.errorMessage?.contains("couldn’t be read") == true)
        #expect(try Data(contentsOf: text) == bytes)
        #expect(try Data(contentsOf: json) == damaged)
    }

    @Test func resolvingRemovesTheTextOnlyDraftBeforeTheFolder() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("resolve.wav", in: s.imported)
        let (file, _) = await open(url, s.drafts)
        edit(file, title: "Folder", chapter: "Chapter")
        #expect(s.drafts.keep(file, window: url) == .written)

        var legacy = try #require(storedDraft(s.drafts, url))
        legacy.title = "Legacy"
        let legacyURL = s.drafts.draftURL(for: url)
        try JSONEncoder().encode(legacy).write(to: legacyURL)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: legacyURL.path)
        let remove = s.drafts.removeDraft
        s.drafts.removeDraft = { url in
            if url == legacyURL { throw CocoaError(.fileWriteNoPermission) }
            try remove(url)
        }
        #expect(s.drafts.discardEdits(in: file) != nil)
        #expect(draftTitle(s.drafts, url) == "Folder")
        #expect(FileManager.default.fileExists(atPath: legacyURL.path))

        var removed: [URL] = []
        s.drafts.removeDraft = { url in
            removed.append(url)
            try remove(url)
        }
        #expect(s.drafts.discardEdits(in: file) == nil)
        #expect(removed.first == legacyURL)
        #expect(removed.count == 2)
        #expect(removed.last?.lastPathComponent.hasPrefix(EditDrafts.scratchPrefix) == true)
        #expect(!FileManager.default.fileExists(atPath: legacyURL.path))
        #expect(!FileManager.default.fileExists(atPath: s.drafts.draftFolder(for: url).path))
        #expect(scratchEntries(s.drafts).isEmpty)
        #expect(s.drafts.stored(for: url) == .none)
    }

    @Test func savingByEncodingAndClosingInvalidatesTheQueuedOutputLoad() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let source = try wav("close.wav", in: s.imported)
        let written = try mp3(in: s.imported)
        let file = AudioFile()
        let window = Window()
        let route = window.route(file, drafts: s.drafts, dialogs: DialogCenter())
        await route.open(source).value
        let save = SaveByEncoding()
        let id = UUID()
        let defaults = try #require(UserDefaults(suiteName: "close-\(id)"))
        defer { defaults.removePersistentDomain(forName: "close-\(id)") }
        save.begin(id, done: CastSnipApp.leaveSaveCompletion(for: .close, defaults: defaults) { _ in
            window.document.fileURL = nil
            file.closeDocument()
        })
        #expect(save.encodeStarted(id))

        let pendingLoad = route.open(written)
        save.finish(id, written: written, includeTags: true)
        await pendingLoad.value

        #expect(window.document.fileURL == nil)
        #expect(file.podcast.url == nil)
        #expect(!file.isLoading)
    }

    @Test func aDraftIsAppliedWhenOpenedFromImportedOrBySessionRestore() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let store = ImportedFilesStore(directory: s.imported, drafts: s.drafts)
        store.freeSpace = { nil }
        _ = try wav("gamma.wav", in: s.imported)
        store.reload()
        let listed = try #require(store.files.first)
        let gamma = AudioFile()
        let dialogs = DialogCenter()
        try await tapImported(listed, in: store, audioFile: gamma, dialogs: dialogs)
        let originalTitle = gamma.podcast.title
        edit(gamma, title: "Gamma title", chapter: "Gamma chapter")
        let cover = TestImage.solid(.blue, side: 2)
        gamma.podcast.logo = cover
        #expect(s.drafts.keep(gamma, window: listed.url) == .written)

        let reopened = AudioFile()
        store.highlighted = listed.url
        try await tapImported(listed, in: store, audioFile: reopened, dialogs: dialogs)
        #expect(store.highlighted == nil)
        #expect(reopened.podcast.title == "Gamma title")
        #expect(reopened.podcast.chapters.map(\.title) == ["Gamma chapter"])
        #expect(bitmap(reopened.podcast.logo) == bitmap(cover))
        #expect(reopened.hasUnsavedChanges)

        let suite = "draft-restore-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SessionRestore.save(url: listed.url, playhead: 0.5, defaults: defaults)
        let relaunchedDrafts = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported)
        let fromRestore = AudioFile()
        let restored = try await reopenSession(fromRestore, drafts: relaunchedDrafts, dialogs: dialogs, defaults: defaults)
        #expect(restored.standardizedFileURL == listed.url.standardizedFileURL)
        #expect(fromRestore.podcast.title == "Gamma title")
        #expect(fromRestore.podcast.chapters.map(\.title) == ["Gamma chapter"])
        #expect(bitmap(fromRestore.podcast.logo) == bitmap(cover))
        #expect(fromRestore.hasUnsavedChanges)

        let otherDirectory = s.root.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: otherDirectory, withIntermediateDirectories: true)
        let otherURL = try wav("gamma.wav", in: otherDirectory)
        let other = AudioFile()
        await openInWindow(otherURL, other, drafts: s.drafts, dialogs: dialogs)
        #expect(other.podcast.title == originalTitle)
        #expect(other.podcast.logo == nil)
        #expect(!other.hasUnsavedChanges)
        #expect(dialogs.current == nil)
    }

    @Test(arguments: [false, true])
    func aMovedContainerRestoresTheDraftUnderItsStableKey(legacy: Bool) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let containers = s.root.resolvingSymlinksInPath().appendingPathComponent("Containers/Data/Application")
        let before = containers.appendingPathComponent(UUID().uuidString)
        let after = containers.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: before, withIntermediateDirectories: true)
        let url = try wav("episode.wav", in: before)
        let oldPaths = ContainerPaths(home: legacy ? nil : before.path)
        let old = EditDrafts(folder: before.appendingPathComponent("Drafts"), importedDirectory: s.imported, paths: oldPaths)
        let (audio, outcome) = await open(url, old)
        try #require(outcome == .none && audio.podcast.file != nil)
        edit(audio, title: "Restored title", chapter: "Restored chapter")
        try #require(old.keep(audio, window: url) == .written)
        let oldKey = old.key(for: url)
        let oldName = old.draftFolder(for: url).lastPathComponent
        try #require(storedDraft(old, url)?.file.path == oldKey)
        try FileManager.default.moveItem(at: before, to: after)
        let moved = after.appendingPathComponent(url.lastPathComponent)
        try #require(!FileManager.default.fileExists(atPath: url.path))
        let paths = ContainerPaths(home: after.path)
        let drafts = EditDrafts(folder: after.appendingPathComponent("Drafts"), importedDirectory: s.imported, paths: paths)
        if legacy {
            try #require(FileManager.default.fileExists(atPath: drafts.folder.appendingPathComponent(oldName).path))
            try #require(oldKey != drafts.key(for: moved))
        }
        let (restored, result) = await open(moved, drafts)
        #expect(result == .applied)
        #expect(restored.podcast.title == "Restored title")
        #expect(restored.podcast.chapters.map { $0.title } == ["Restored chapter"])
        #expect(restored.hasUnsavedChanges)
        #expect(FileManager.default.fileExists(atPath: drafts.draftFolder(for: moved).path))
        #expect(storedDraft(drafts, moved)?.file.path == drafts.key(for: moved))
        #expect(drafts.key(for: moved) == "container:/episode.wav")
    }

    @Test(arguments: [false, true])
    func theNewerOfTwoContainerDraftsWinsAndTheOtherSurvives(legacyNewer: Bool) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let home = s.root.resolvingSymlinksInPath()
        let file = try wav("episode.wav", in: home)
        let drafts = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported, paths: ContainerPaths(home: home.path))
        let (audio, outcome) = await open(file, drafts)
        try #require(outcome == .none && audio.podcast.file != nil)
        edit(audio, title: "Current", chapter: "Current")
        try #require(drafts.keep(audio, window: file) == .written)
        var legacy = try #require(storedDraft(drafts, file))
        legacy.title = "Legacy"
        legacy.file.path = "/private/var/mobile/Containers/Data/Application/\(UUID().uuidString)/episode.wav"
        let old = drafts.folder.appendingPathComponent(EditDrafts.digest(of: Data(legacy.file.path.utf8)) + ".json")
        try JSONEncoder().encode(legacy).write(to: old)
        let currentJSON = drafts.draftFolder(for: file).appendingPathComponent(EditDrafts.draftFileName)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: legacyNewer ? 200 : 100)], ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: legacyNewer ? 100 : 200)], ofItemAtPath: currentJSON.path)
        try #require(FileManager.default.fileExists(atPath: old.path) && FileManager.default.fileExists(atPath: currentJSON.path))
        let (restored, result) = await open(file, drafts)
        #expect(result == .applied)
        #expect(restored.podcast.title == (legacyNewer ? "Legacy" : "Current"))
        let entries = try FileManager.default.contentsOfDirectory(at: drafts.folder, includingPropertiesForKeys: nil)
        let kept = try #require(entries.first { $0.lastPathComponent.hasPrefix(".preserved-") })
        let keptJSON = kept.pathExtension == "draft" ? kept.appendingPathComponent(EditDrafts.draftFileName) : kept
        let other = try JSONDecoder().decode(EditDraft.self, from: Data(contentsOf: keptJSON))
        #expect(other.title == (legacyNewer ? "Current" : "Legacy"))
    }

    @Test(arguments: [false, true])
    func aLegacyContainerDraftIsKeptWhenItCannotBeApplied(damaged: Bool) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let home = s.root.resolvingSymlinksInPath()
        let file = try wav("episode.wav", in: home)
        let paths = ContainerPaths(home: home.path)
        let drafts = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported, paths: paths)
        let (audio, outcome) = await open(file, drafts)
        try #require(outcome == .none && audio.podcast.file != nil)
        var identity = try drafts.identity(of: file)
        identity.path = "/var/mobile/Containers/Data/Application/\(UUID().uuidString)/episode.wav"
        if !damaged { identity.size += 1 }
        var draft = EditDraft(podcast: audio.podcast, file: identity)
        draft.title = "Saved edit"
        let digest = EditDrafts.digest(of: Data(identity.path.utf8))
        let old = drafts.folder.appendingPathComponent(digest + ".draft")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        if damaged { draft.cover = "missing" }
        let json = old.appendingPathComponent(EditDrafts.draftFileName)
        let bytes = try JSONEncoder().encode(draft)
        try bytes.write(to: json)
        try #require(try Data(contentsOf: json) == bytes && paths.stored(identity.path) == drafts.key(for: file))
        let (restored, result) = await open(file, drafts)
        #expect(restored.podcast.title != "Saved edit")
        #expect(!restored.hasUnsavedChanges)
        if damaged {
            if case .unreadable = result {} else { Issue.record("Expected an unreadable draft") }
            #expect(try Data(contentsOf: json) == bytes)
        } else {
            #expect(result == .confirm)
            #expect(storedDraft(drafts, file)?.title == "Saved edit")
        }
    }

    @Test func aNewerDamagedLegacyFolderDoesNotRestoreObsoleteText() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let home = s.root.resolvingSymlinksInPath()
        let file = try wav("episode.wav", in: home)
        let paths = ContainerPaths(home: home.path)
        let drafts = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported, paths: paths)
        let (audio, outcome) = await open(file, drafts)
        try #require(outcome == .none && audio.podcast.file != nil)
        var identity = try drafts.identity(of: file)
        identity.path = "/var/mobile/Containers/Data/Application/\(UUID().uuidString)/episode.wav"
        let digest = EditDrafts.digest(of: Data(identity.path.utf8))
        let text = drafts.folder.appendingPathComponent(digest + ".json")
        let folder = drafts.folder.appendingPathComponent(digest + ".draft")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var draft = EditDraft(podcast: audio.podcast, file: identity)
        draft.title = "Obsolete edit"
        let obsolete = try JSONEncoder().encode(draft)
        try obsolete.write(to: text)
        draft.title = "Newer edit"
        draft.cover = "missing"
        let damaged = try JSONEncoder().encode(draft)
        let json = folder.appendingPathComponent(EditDrafts.draftFileName)
        try damaged.write(to: json)
        let older = Date(timeIntervalSince1970: 100)
        let newer = Date(timeIntervalSince1970: 200)
        try FileManager.default.setAttributes([.modificationDate: older], ofItemAtPath: text.path)
        try FileManager.default.setAttributes([.modificationDate: newer], ofItemAtPath: json.path)
        try #require(paths.stored(identity.path) == drafts.key(for: file))
        try #require(try Data(contentsOf: text) == obsolete)
        try #require(try Data(contentsOf: json) == damaged)
        try #require(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("missing.png").path))
        let (restored, result) = await open(file, drafts)
        if case .unreadable = result {} else { Issue.record("Expected an unreadable newer draft") }
        #expect(restored.podcast.title == audio.podcast.title)
        #expect(!restored.hasUnsavedChanges)
        #expect(try Data(contentsOf: text) == obsolete)
        #expect(try Data(contentsOf: json) == damaged)
    }

    @Test(arguments: [false, true], [false, true])
    func aLegacyFolderWithUnreadableJSONDoesNotRestoreOlderText(missing: Bool, textAlreadyMoved: Bool) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let home = s.root.resolvingSymlinksInPath()
        let url = try wav("episode.wav", in: home)
        let paths = ContainerPaths(home: home.path)
        let drafts = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported, paths: paths)
        let (file, outcome) = await open(url, drafts)
        try #require(outcome == .none && file.podcast.file != nil)
        var draft = EditDraft(podcast: file.podcast, file: try drafts.identity(of: url))
        draft.title = "Obsolete title"
        draft.file.path = "/var/mobile/Containers/Data/Application/\(UUID().uuidString)/episode.wav"
        let basename = EditDrafts.digest(of: Data(draft.file.path.utf8))
        let legacyText = drafts.folder.appendingPathComponent(basename + ".json")
        let text = textAlreadyMoved ? drafts.draftURL(for: url) : legacyText
        let folder = drafts.folder.appendingPathComponent(basename + ".draft")
        let json = folder.appendingPathComponent(EditDrafts.draftFileName)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let obsolete = try JSONEncoder().encode(draft)
        try obsolete.write(to: text)
        let damaged = Data("{".utf8)
        if !missing {
            try damaged.write(to: json)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 200)], ofItemAtPath: json.path)
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: text.path)
        try #require(paths.stored(draft.file.path) == drafts.key(for: url))
        try #require(legacyText != drafts.draftURL(for: url))
        if textAlreadyMoved { try #require(!FileManager.default.fileExists(atPath: legacyText.path)) }
        try #require(try JSONDecoder().decode(EditDraft.self, from: Data(contentsOf: text)).file.path == draft.file.path)
        try #require(try Data(contentsOf: text) == obsolete)
        try #require(FileManager.default.fileExists(atPath: folder.path))
        try #require(FileManager.default.fileExists(atPath: json.path) == !missing)
        if !missing { try #require(try Data(contentsOf: json) == damaged) }

        let (restored, result) = await open(url, drafts)
        if case .unreadable = result {} else { Issue.record("Expected the newer draft to block recovery") }
        #expect(restored.podcast.title != draft.title)
        #expect(!restored.hasUnsavedChanges)
        edit(restored, title: "Another title", chapter: "Chapter")
        if case .failed = drafts.keep(restored, window: url) {} else { Issue.record("Expected checkpoint to be blocked") }
        #expect(try Data(contentsOf: text) == obsolete)
        #expect(FileManager.default.fileExists(atPath: folder.path))
        #expect(FileManager.default.fileExists(atPath: json.path) == !missing)
        if !missing { #expect(try Data(contentsOf: json) == damaged) }
    }

    @Test func aDamagedDraftWithAnIdentifiablePathBlocksAnOlderContainerDraft() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let home = s.root.resolvingSymlinksInPath()
        let url = try wav("episode.wav", in: home)
        let paths = ContainerPaths(home: home.path)
        let drafts = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported, paths: paths)
        let (audio, outcome) = await open(url, drafts)
        try #require(outcome == .none && audio.podcast.file != nil)
        edit(audio, title: "Older title", chapter: "Chapter")
        var draft = EditDraft(podcast: audio.podcast, file: try drafts.identity(of: url))
        draft.file.path = "/var/mobile/Containers/Data/Application/\(UUID().uuidString)/episode.wav"
        let text = drafts.folder.appendingPathComponent(EditDrafts.digest(of: Data(draft.file.path.utf8)) + ".json")
        try FileManager.default.createDirectory(at: drafts.folder, withIntermediateDirectories: true)
        let older = try JSONEncoder().encode(draft)
        try older.write(to: text)
        let olderPath = draft.file.path
        draft.file.path = "/var/mobile/Containers/Data/Application/\(UUID().uuidString)/episode.wav"
        draft.title = "Newer title"
        let folder = drafts.folder.appendingPathComponent(EditDrafts.digest(of: Data(draft.file.path.utf8)) + ".draft")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let json = folder.appendingPathComponent(EditDrafts.draftFileName)
        let encoded = try JSONEncoder().encode(draft)
        let object = try JSONSerialization.jsonObject(with: encoded)
        var document = try #require(object as? [String: Any])
        var chapters = try #require(document["chapters"] as? [[String: Any]])
        try #require(chapters.count == 1)
        chapters[0]["startTime"] = "invalid time"
        document["chapters"] = chapters
        let damaged = try JSONSerialization.data(withJSONObject: document)
        try damaged.write(to: json)
        let oldDate = Date(timeIntervalSince1970: 100)
        let newDate = Date(timeIntervalSince1970: 200)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: text.path)
        try FileManager.default.setAttributes([.modificationDate: newDate], ofItemAtPath: json.path)
        try #require(olderPath != draft.file.path && paths.stored(olderPath) == drafts.key(for: url))
        try #require(paths.stored(draft.file.path) == drafts.key(for: url))
        try #require((try? JSONDecoder().decode(EditDraft.self, from: damaged)) == nil)
        try #require(try JSONDecoder().decode(EditDraft.self, from: older).title == "Older title")
        try #require(try FileManager.default.attributesOfItem(atPath: text.path)[.modificationDate] as? Date == oldDate)
        try #require(try FileManager.default.attributesOfItem(atPath: json.path)[.modificationDate] as? Date == newDate)
        let (restored, result) = await open(url, drafts)
        if case .unreadable = result {} else { Issue.record("Expected the newer damaged draft to block restoration") }
        #expect(!restored.hasUnsavedChanges)
        #expect(restored.podcast.title != "Older title")
        edit(restored, title: "Another title", chapter: "Chapter")
        if case .failed = drafts.keep(restored, window: url) {} else { Issue.record("Expected checkpoint to be blocked") }
        #expect(try Data(contentsOf: text) == older)
        #expect(try Data(contentsOf: json) == damaged)
    }

    @Test func draftsWithEqualTimestampsAreKeptWithoutRestoringArbitraryEdits() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("ambiguous.wav", in: s.imported)
        let (file, outcome) = await open(url, s.drafts)
        try #require(outcome == .none && file.podcast.file != nil)
        edit(file, title: "Folder revision", chapter: "Chapter")
        try #require(s.drafts.keep(file, window: url) == .written)
        edit(file, title: "Text revision", chapter: "Chapter")
        try writeTextOnlyDraft(for: file, at: url, s.drafts)
        let text = s.drafts.draftURL(for: url)
        let json = s.drafts.draftFolder(for: url).appendingPathComponent(EditDrafts.draftFileName)
        let date = Date(timeIntervalSince1970: 100)
        for item in [text, json] {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: item.path)
        }
        let textBytes = try Data(contentsOf: text)
        let folderBytes = try Data(contentsOf: json)
        try #require(textBytes != folderBytes)
        try #require(try FileManager.default.attributesOfItem(atPath: json.path)[.modificationDate] as? Date == date)
        try #require(try FileManager.default.attributesOfItem(atPath: text.path)[.modificationDate] as? Date == date)
        let (restored, result) = await open(url, s.drafts)
        if case .unreadable = result {} else { Issue.record("Expected ambiguous draft recovery to be blocked") }
        #expect(!restored.hasUnsavedChanges)
        #expect(try Data(contentsOf: text) == textBytes)
        #expect(try Data(contentsOf: json) == folderBytes)
    }

    @Test func aDraftUnderTheWrongKeyIsKeptEvenWhenTheEpisodeIsDeleted() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("episode.wav", in: s.imported)
        let (file, outcome) = await open(url, s.drafts)
        try #require(outcome == .none && file.podcast.file != nil)
        var draft = EditDraft(podcast: file.podcast, file: try s.drafts.identity(of: url))
        draft.file.path = "Imported/another.wav"
        draft.title = "Another episode"
        let text = s.drafts.draftURL(for: url)
        try FileManager.default.createDirectory(at: s.drafts.folder, withIntermediateDirectories: true)
        let bytes = try JSONEncoder().encode(draft)
        try bytes.write(to: text)
        try #require(draft.file.path != s.drafts.key(for: url))
        try #require(try Data(contentsOf: text) == bytes)
        let (reopened, result) = await open(url, s.drafts)
        if case .unreadable = result {} else { Issue.record("Expected an unmatched draft") }
        #expect(reopened.podcast.title != draft.title)
        _ = s.drafts.importedFileDeleted(at: url, identity: try s.drafts.identity(of: url))
        #expect(try Data(contentsOf: text) == bytes)
    }

    @Test func aNewerReadableLegacyDraftSupersedesAnOlderDamagedFolder() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let home = s.root.resolvingSymlinksInPath()
        let file = try wav("episode.wav", in: home)
        let drafts = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported, paths: ContainerPaths(home: home.path))
        let (audio, outcome) = await open(file, drafts)
        try #require(outcome == .none && audio.podcast.file != nil)
        var draft = EditDraft(podcast: audio.podcast, file: try drafts.identity(of: file))
        draft.title = "Damaged edit"
        draft.cover = "missing"
        let folder = drafts.draftFolder(for: file)
        let json = folder.appendingPathComponent(EditDrafts.draftFileName)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let damaged = try JSONEncoder().encode(draft)
        try damaged.write(to: json)
        if case .unreadable = drafts.stored(for: file) {} else { Issue.record("Expected an unreadable older draft") }
        draft.file.path = "/var/mobile/Containers/Data/Application/\(UUID().uuidString)/episode.wav"
        draft.cover = nil
        draft.title = "Newer edit"
        let legacy = drafts.folder.appendingPathComponent(EditDrafts.digest(of: Data(draft.file.path.utf8)) + ".json")
        try JSONEncoder().encode(draft).write(to: legacy)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: json.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 200)], ofItemAtPath: legacy.path)
        let (restored, result) = await open(file, drafts)
        #expect(result == .applied)
        #expect(restored.podcast.title == "Newer edit")
        let entries = try FileManager.default.contentsOfDirectory(at: drafts.folder, includingPropertiesForKeys: nil)
        let kept = try #require(entries.first { $0.lastPathComponent.hasPrefix(".preserved-") })
        #expect(try Data(contentsOf: kept.appendingPathComponent(EditDrafts.draftFileName)) == damaged)
    }

    @Test func aChangedFileAsksAndApplyOrDiscardDecides() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("delta.wav", in: s.imported)
        let (delta, _) = await open(url, s.drafts)
        let originalTitle = delta.podcast.title
        edit(delta, title: "Delta title", chapter: "Delta chapter")
        _ = try wav("delta.wav", in: s.imported, seconds: 2)
        #expect(s.drafts.keep(delta, window: url) == .written)

        let store = ImportedFilesStore(directory: s.imported, drafts: s.drafts)
        store.freeSpace = { nil }
        let listed = try #require(store.files.first { $0.name == "delta.wav" })
        let dialogs = DialogCenter()
        let dismissed = AudioFile()
        try await tapImported(listed, in: store, audioFile: dismissed, dialogs: dialogs)
        let question = try #require(dialogs.current)
        #expect(question.choices.map(\.title) == ["Discard", "Apply"])
        #expect(dismissed.readOnlyReason == EditDrafts.awaitingAnswerReason)

        dialogs.dismiss(question.id)
        #expect(dialogs.current == nil)
        #expect(dismissed.podcast.title == originalTitle)
        #expect(!dismissed.hasUnsavedChanges)
        #expect(dismissed.readOnlyReason != nil)
        #expect(draftTitle(s.drafts, url) == "Delta title")
        dismissed.markAsModified()
        #expect(try s.drafts.autosave(dismissed, at: url) == nil)
        #expect(s.drafts.keep(dismissed, window: url) == .notNeeded)
        #expect(draftTitle(s.drafts, url) == "Delta title")
        dismissed.markAsSaved()

        s.drafts.askAboutChangedFile(dismissed, dialogs: dialogs)
        s.drafts.askAboutChangedFile(dismissed, dialogs: dialogs)
        let again = try #require(dialogs.current)
        #expect(again.id != question.id)
        dialogs.dismiss(question.id)
        #expect(dialogs.current?.id == again.id)
        let apply = try #require(again.choices.firstIndex { $0.title == "Apply" })
        dialogs.answer(apply, for: again.id)
        #expect(dialogs.current == nil)
        #expect(dismissed.podcast.title == "Delta title")
        #expect(dismissed.hasUnsavedChanges)
        #expect(dismissed.readOnlyReason == nil)

        _ = try wav("delta.wav", in: s.imported, seconds: 3)
        let suite = "draft-restore-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SessionRestore.save(url: listed.url, playhead: 2.5, defaults: defaults)
        let relaunched = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported)
        let replaced = AudioFile()
        let restored = try await reopenSession(replaced, drafts: relaunched, dialogs: dialogs, defaults: defaults)
        let discardRequest = try #require(dialogs.current)
        #expect(replaced.readOnlyReason == EditDrafts.awaitingAnswerReason)
        replaced.sessionPlayhead.update(for: restored, seconds: 0)
        let other = try wav("other.wav", in: s.imported)
        #expect(replaced.sessionPlayhead.consume(for: other, duration: 3) == nil)
        SessionRestore.save(window: other, audioFile: replaced, defaults: defaults)
        #expect(SessionRestore.load(defaults: defaults)?.playhead == 0)
        SessionRestore.save(window: restored, audioFile: replaced, defaults: defaults)
        #expect(SessionRestore.load(defaults: defaults)?.playhead == 2.5)
        let discard = try #require(discardRequest.choices.firstIndex { $0.title == "Discard" })
        dialogs.answer(discard, for: discardRequest.id)
        #expect(relaunched.stored(for: url) == .none)
        #expect(replaced.podcast.title == originalTitle)
        #expect(replaced.readOnlyReason == nil)
        #expect(replaced.sessionPlayhead.consume(for: restored, duration: 3) == 2.5)
        #expect(replaced.sessionPlayhead.consume(for: restored, duration: 3) == nil)
        replaced.sessionPlayhead.update(for: restored, seconds: 2.75)
        SessionRestore.save(window: restored, audioFile: replaced, defaults: defaults)
        #expect(SessionRestore.load(defaults: defaults)?.playhead == 2.75)
    }

    @Test func applyingAChangedFileTextDraftKeepsItsOriginalRevisionSeparately() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("changed-text.wav", in: s.imported)
        let (file, outcome) = await open(url, s.drafts)
        try #require(outcome == .none && file.podcast.file != nil)
        edit(file, title: "Earlier edits", chapter: "Chapter")
        try writeTextOnlyDraft(for: file, at: url, s.drafts)
        let text = s.drafts.draftURL(for: url)
        let bytes = try Data(contentsOf: text)
        let oldIdentity = try JSONDecoder().decode(EditDraft.self, from: bytes).file
        _ = try wav("changed-text.wav", in: s.imported, seconds: 2)
        let newIdentity = try s.drafts.identity(of: url)
        try #require(newIdentity != oldIdentity)

        let reopened = AudioFile()
        let dialogs = DialogCenter()
        await openInWindow(url, reopened, drafts: s.drafts, dialogs: dialogs)
        let question = try #require(dialogs.current)
        try #require(reopened.readOnlyReason == EditDrafts.awaitingAnswerReason)
        let apply = try #require(question.choices.firstIndex { $0.title == "Apply" })
        dialogs.answer(apply, for: question.id)
        try #require(reopened.hasUnsavedChanges && reopened.podcast.title == "Earlier edits")
        try #require(s.drafts.keep(reopened, window: url) == .written)
        reopened.getTitle().wrappedValue = "More edits"
        try #require(s.drafts.keep(reopened, window: url) == .written)
        #expect(s.drafts.discardEdits(in: reopened) == nil)
        #expect(s.drafts.stored(for: url) == .none)
        let entries = try FileManager.default.contentsOfDirectory(at: s.drafts.folder, includingPropertiesForKeys: nil)
        let preserved = try #require(entries.first { $0.lastPathComponent.hasPrefix(".preserved-") })
        #expect(try Data(contentsOf: preserved) == bytes)
    }

    @Test(arguments: [false, true])
    func applyingAChangedFileFolderDraftKeepsItsOriginalRevisionSeparately(includeText: Bool) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("changed-folder.wav", in: s.imported)
        let (file, outcome) = await open(url, s.drafts)
        try #require(outcome == .none && file.podcast.file != nil)
        let text = s.drafts.draftURL(for: url)
        if includeText {
            edit(file, title: "Older text", chapter: "Chapter")
            try writeTextOnlyDraft(for: file, at: url, s.drafts)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)],
                                                  ofItemAtPath: text.path)
        }
        let textBytes = includeText ? try Data(contentsOf: text) : nil
        edit(file, title: "Earlier folder edits", chapter: "Chapter")
        file.podcast.logo = TestImage.solid(.blue, side: 2)
        file.podcast.chapters.first?.image = TestImage.solid(.green, side: 2)
        try #require(s.drafts.keep(file, window: url) == .written)
        let folder = s.drafts.draftFolder(for: url)
        func snapshot(_ folder: URL) throws -> [String: Data] {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            return try Dictionary(uniqueKeysWithValues: names.map { name in
                (name, try Data(contentsOf: folder.appendingPathComponent(name)))
            })
        }
        let original = try snapshot(folder)
        let json = try #require(original[EditDrafts.draftFileName])
        let checkpoint = try JSONDecoder().decode(EditDraft.self, from: json)
        let cover = try #require(checkpoint.cover)
        let chapterArt = try #require(checkpoint.chapters.first?.art)
        try #require(original[cover + ".png"] != nil && original[chapterArt + ".png"] != nil)
        let originalIdentity = try s.drafts.identity(of: url)
        try #require(checkpoint.title == "Earlier folder edits" && checkpoint.file == originalIdentity)
        try #require(checkpoint.supersededTextDigest == textBytes.map { EditDrafts.digest(of: $0) })
        _ = try wav("changed-folder.wav", in: s.imported, seconds: 2)
        let newIdentity = try s.drafts.identity(of: url)
        try #require(newIdentity != checkpoint.file)

        let reopened = AudioFile()
        let dialogs = DialogCenter()
        await openInWindow(url, reopened, drafts: s.drafts, dialogs: dialogs)
        let question = try #require(dialogs.current)
        try #require(reopened.readOnlyReason == EditDrafts.awaitingAnswerReason)
        let apply = try #require(question.choices.firstIndex { $0.title == "Apply" })
        dialogs.answer(apply, for: question.id)
        try #require(reopened.hasUnsavedChanges && reopened.podcast.title == checkpoint.title)
        try #require(reopened.checkpointEdits != nil && reopened.errorMessage == nil)
        reopened.getTitle().wrappedValue = "Rebased edits"
        try #require(try snapshot(folder) == original)
        for _ in 0..<50 where draftTitle(s.drafts, url) != "Rebased edits" {
            try await Task.sleep(for: .milliseconds(100))
        }
        let rebased = try #require(storedDraft(s.drafts, url))
        try #require(rebased.title == "Rebased edits" && rebased.file == newIdentity)
        #expect(rebased.cover == cover && rebased.chapters.first?.art == chapterArt)
        #expect(reopened.errorMessage?.components(separatedBy: "kept separately").count == 2)
        #expect(dialogs.current == nil)

        reopened.errorMessage = nil
        reopened.getTitle().wrappedValue = "More edits"
        try #require(s.drafts.keep(reopened, window: url) == .written)
        #expect(reopened.errorMessage == nil && dialogs.current == nil)
        #expect(s.drafts.discardEdits(in: reopened) == nil)
        #expect(s.drafts.stored(for: url) == .none)
        let entries = try FileManager.default.contentsOfDirectory(at: s.drafts.folder, includingPropertiesForKeys: nil)
        let preserved = entries.filter { $0.lastPathComponent.hasPrefix(".preserved-") }
        #expect(preserved.count == (includeText ? 2 : 1))
        let preservedFolder = try #require(preserved.first { $0.pathExtension == "draft" })
        #expect(try snapshot(preservedFolder) == original)
        if let textBytes {
            let preservedText = try #require(preserved.first { $0.pathExtension == "json" })
            #expect(try Data(contentsOf: preservedText) == textBytes)
        }
    }

    @Test func aRetriedDraftDeletionUnlocksTheEpisodeWaitingForAnswer() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("upsilon.wav", in: s.imported)
        let (original, _) = await open(url, s.drafts)
        edit(original, title: "Kept", chapter: "Kept chapter")
        #expect(s.drafts.keep(original, window: url) == .written)

        let store = ImportedFilesStore(directory: s.imported, drafts: s.drafts)
        store.freeSpace = { nil }
        let removeDraft = s.drafts.removeDraft
        s.drafts.removeDraft = { _ in throw CocoaError(.fileWriteNoPermission) }
        store.remove(try #require(store.files.first { $0.url == url }))
        #expect(store.draftDeletionErrors[url] != nil)

        _ = try wav("upsilon.wav", in: s.imported, seconds: 2)
        store.reload()
        let listed = try #require(store.files.first { $0.url == url })
        let file = AudioFile()
        let dialogs = DialogCenter()
        try await tapImported(listed, in: store, audioFile: file, dialogs: dialogs)
        let question = try #require(dialogs.current)
        dialogs.dismiss(question.id)
        #expect(file.readOnlyReason == EditDrafts.awaitingAnswerReason)

        s.drafts.removeDraft = { url in
            if url.lastPathComponent.hasPrefix(EditDrafts.scratchPrefix) { throw CocoaError(.fileWriteNoPermission) }
            try removeDraft(url)
        }
        store.retryDraftDeletion(for: url)
        #expect(store.draftDeletionErrors[url]?.draftWasMovedAside == true)
        #expect(s.drafts.stored(for: url) == .none)
        #expect(file.readOnlyReason == nil)

        s.drafts.removeDraft = removeDraft
        store.retryDraftDeletion(for: url)
        #expect(store.draftDeletionErrors.isEmpty)
        #expect(s.drafts.stored(for: url) == .none)
        #expect(file.readOnlyReason == nil)

        edit(file, title: "New draft", chapter: "New chapter")
        #expect(s.drafts.keep(file, window: url) == .written)
        s.drafts.askAboutChangedFile(file, dialogs: dialogs)
        #expect(dialogs.current == nil)
    }

    @Test func aFailedLoadOrReadErrorKeepsTheDraft() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("eps.wav", in: s.imported)
        let (file, _) = await open(url, s.drafts)
        edit(file, title: "Kept", chapter: "Kept chapter")
        #expect(s.drafts.keep(file, window: url) == .written)

        try Data("not audio".utf8).write(to: url)
        let (corrupt, corruptOutcome) = await open(url, s.drafts)
        #expect(corrupt.podcast.file == nil)
        #expect(corruptOutcome == .none)
        #expect(draftTitle(s.drafts, url) == "Kept")
        edit(corrupt, title: "New", chapter: "New chapter")
        #expect(s.drafts.keep(corrupt, window: url) == .notNeeded)
        #expect(draftTitle(s.drafts, url) == "Kept")

        try FileManager.default.removeItem(at: url)
        let (_, missingOutcome) = await open(url, s.drafts)
        #expect(missingOutcome == .none)
        #expect(draftTitle(s.drafts, url) == "Kept")

        let zeta = try wav("zeta.wav", in: s.imported)
        let brokenDraft = s.drafts.draftURL(for: zeta)
        let brokenData = Data("{".utf8)
        try brokenData.write(to: brokenDraft)
        let (unreadable, outcome) = await open(zeta, s.drafts)
        if case .unreadable = outcome {} else { Issue.record("Expected an unreadable draft") }
        edit(unreadable, title: "Zeta title", chapter: "Zeta chapter")
        #expect(try s.drafts.autosave(unreadable, at: zeta) == nil)
        let result = s.drafts.keep(unreadable, window: zeta)
        if case .failed = result {} else { Issue.record("Expected the draft write to be blocked") }
        #expect(try Data(contentsOf: brokenDraft) == brokenData)
    }

    @Test func backgroundingDuringALoadKeepsTheDraft() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let theta = try wav("theta.wav", in: s.imported)
        let (file, _) = await open(theta, s.drafts)
        edit(file, title: "Theta", chapter: "Theta chapter")
        #expect(s.drafts.keep(file, window: theta) == .written)

        let restoring = AudioFile()
        restoring.isLoading = true
        #expect(s.drafts.keep(restoring, window: theta) == .notNeeded)
        #expect(draftTitle(s.drafts, theta) == "Theta")

        let iota = try wav("iota.wav", in: s.imported)
        let (switching, _) = await open(iota, s.drafts)
        edit(switching, title: "Iota", chapter: "Iota chapter")
        #expect(s.drafts.keep(switching, window: theta) == .notNeeded)
        switching.isLoading = true
        #expect(try s.drafts.autosave(switching, at: iota) == nil)
        #expect(s.drafts.keep(switching, window: iota) == .notNeeded)
        #expect(draftTitle(s.drafts, theta) == "Theta")
        #expect(s.drafts.stored(for: iota) == .none)
    }

    @Test func onlyASaveThatWritesTagsResolvesTheDraft() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let mp3 = try mp3(in: s.imported)
        let (file, _) = await open(mp3, s.drafts)
        #expect(s.drafts.fileUnchanged(file, at: mp3))
        edit(file, title: "Show title", chapter: "Show chapter")
        #expect(s.drafts.keep(file, window: mp3) == .written)
        try s.drafts.save(file, to: mp3, includeTags: false)
        #expect(draftTitle(s.drafts, mp3) == "Show title")
        #expect(s.drafts.fileUnchanged(file, at: mp3))
        let autoSaveResult = try s.drafts.autosave(file, at: mp3)
        let autosaved = try #require(autoSaveResult)
        #expect(autosaved.resolutionError == nil)
        #expect(s.drafts.stored(for: mp3) == .none)

        let kappa = try wav("kappa.wav", in: s.imported)
        let (unencodable, _) = await open(kappa, s.drafts)
        edit(unencodable, title: "Kappa", chapter: "Kappa chapter")
        #expect(s.drafts.keep(unencodable, window: kappa) == .written)
        let encodedMP3 = s.root.appendingPathComponent("kappa.mp3")
        #expect(throws: AudioFileSaveError.self) {
            try s.drafts.save(unencodable, to: encodedMP3, includeTags: true)
        }
        #expect(draftTitle(s.drafts, kappa) == "Kappa")
        let snapshot = try #require(s.drafts.encodeSnapshot(for: unencodable, source: kappa))
        #expect(s.drafts.encodeFinished(nil, written: encodedMP3) == nil)
        #expect(draftTitle(s.drafts, kappa) == "Kappa")
        let encodedAAC = s.root.appendingPathComponent("kappa.m4a")
        #expect(s.drafts.encodeFinished(snapshot, written: encodedAAC) == nil)
        #expect(draftTitle(s.drafts, kappa) == "Kappa")
        #expect(s.drafts.encodeFinished(snapshot, written: encodedMP3, openingOutput: true) == nil)
        #expect(s.drafts.stored(for: kappa) == .none)

        let (reopened, _) = await open(mp3, s.drafts)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)],
                                              ofItemAtPath: mp3.path)
        #expect(!s.drafts.fileUnchanged(reopened, at: mp3))
        #expect(try s.drafts.autosave(reopened, at: mp3) == nil)

        edit(reopened, title: "Copy title", chapter: "Copy chapter")
        #expect(s.drafts.keep(reopened, window: mp3) == .written)
        let copy = s.root.appendingPathComponent("draft copy.mp3")
        try s.drafts.save(reopened, to: copy, includeTags: true)
        #expect(s.drafts.stored(for: mp3) == .none)
        #expect(s.drafts.fileUnchanged(reopened, at: copy))
    }

    @Test func dontSaveAndDeletingFromImportedResolveOnlyThatFile() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let lambda = try wav("lambda.wav", in: s.imported)
        let mu = try wav("mu.wav", in: s.imported)
        let gone = try wav("nu.wav", in: s.imported)
        for (url, title) in [(lambda, "Lambda"), (mu, "Mu"), (gone, "Nu")] {
            let (file, _) = await open(url, s.drafts)
            edit(file, title: title, chapter: "\(title) chapter")
            #expect(s.drafts.keep(file, window: url) == .written)
        }

        let (file, _) = await open(lambda, s.drafts)
        var opened: URL?
        CastSnipApp.leaveWithoutSaving(.open(mu), audioFile: file, drafts: s.drafts) { action in
            if case .open(let url) = action { opened = url }
            #expect(s.drafts.stored(for: lambda) == .none)
        }
        #expect(opened == mu)
        #expect(s.drafts.stored(for: lambda) == .none)
        #expect(draftTitle(s.drafts, mu) == "Mu")

        try FileManager.default.removeItem(at: gone)
        let store = ImportedFilesStore(directory: s.imported, drafts: s.drafts)
        store.remove(ImportedFile(url: gone, size: 0, added: .now))
        #expect(draftTitle(s.drafts, gone) == "Nu")
        let (stillOpen, _) = await open(mu, s.drafts)
        store.remove(try #require(store.files.first { $0.name == "mu.wav" }))
        #expect(s.drafts.stored(for: mu) == .none)
        #expect(stillOpen.hasUnsavedChanges)
        #expect(s.drafts.keep(stillOpen, window: mu) == .notNeeded)
        _ = try wav("mu.wav", in: s.imported)
        s.drafts.finishLoad(stillOpen, window: mu, dialogs: DialogCenter())
        #expect(s.drafts.keep(stillOpen, window: mu) == .notNeeded)
        let (_, reimported) = await open(mu, s.drafts)
        #expect(reimported == .none)
        #expect(s.drafts.stored(for: mu) == .none)
        #expect(draftTitle(s.drafts, gone) == "Nu")
    }

    @Test func aFailedDraftWriteKeepsThePreviousDraftAndIsReported() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("xi.wav", in: s.imported)
        let (file, _) = await open(url, s.drafts)
        edit(file, title: "First", chapter: "First chapter")
        #expect(s.drafts.keep(file, window: url) == .written)
        edit(file, title: "Second", chapter: "Second chapter")
        let writer = s.drafts.writeData
        s.drafts.writeData = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        let result = s.drafts.keep(file, window: url)
        if case .failed = result {} else { Issue.record("Expected a draft write failure") }
        #expect(draftTitle(s.drafts, url) == "First")

        s.drafts.writeData = writer
        let (reopened, outcome) = await open(url, s.drafts)
        #expect(outcome == .applied)
        #expect(reopened.podcast.title == "First")
    }

    @Test func anEncodeResolvesOnlyTheDraftRevisionItCovered() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("encode.wav", in: s.imported)
        let file = AudioFile()
        let dialogs = DialogCenter()
        await openInWindow(url, file, drafts: s.drafts, dialogs: dialogs)
        edit(file, title: "First", chapter: "First chapter")
        #expect(s.drafts.keep(file, window: url) == .written)
        let first = try #require(s.drafts.encodeSnapshot(for: file, source: url))

        edit(file, title: "Edited while encoding", chapter: "Later chapter")
        #expect(s.drafts.keep(file, window: url) == .written)
        #expect(!s.drafts.isCurrent(first, in: file))
        #expect(first.tag != ID3Writer.tagData(for: file.podcast))

        let written = s.root.appendingPathComponent("encode.mp3")
        _ = try await PodcastEncoder.encode(from: url, to: written, using: .lameInProcess, preparedTag: first.tag,
                                             encoder: { _, output, _ in try Data([0xff, 0xfb]).write(to: output) })
        #expect(try Data(contentsOf: written).starts(with: first.tag))
        #expect(s.drafts.encodeFinished(first, written: written) == nil)
        #expect(draftTitle(s.drafts, url) == "Edited while encoding")

        let second = try #require(s.drafts.encodeSnapshot(for: file, source: url))
        await openInWindow(url, file, drafts: s.drafts, dialogs: dialogs)
        edit(file, title: "Reopened", chapter: "New chapter")
        #expect(s.drafts.keep(file, window: url) == .written)
        #expect(!s.drafts.isCurrent(second, in: file))
        #expect(s.drafts.encodeFinished(second, written: written) == nil)
        #expect(draftTitle(s.drafts, url) == "Reopened")

        let latest = try #require(s.drafts.encodeSnapshot(for: file, source: url))
        let other = try wav("other.wav", in: s.imported)
        _ = await open(other, s.drafts)
        #expect(s.drafts.encodeFinished(latest, written: written) == nil)
        #expect(s.drafts.stored(for: url) == .none)
    }

    @Test func anEncodeCannotResolveEditsWaitingForTheirCheckpoint() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let source = try wav("encode-pending.wav", in: s.imported)
        let file = AudioFile()
        let route = Window().route(file, drafts: s.drafts, dialogs: DialogCenter())
        await route.open(source).value
        try #require(file.podcast.file != nil)
        file.getTitle().wrappedValue = "Encoded title"
        let snapshot = try #require(s.drafts.encodeSnapshot(for: file, source: source))
        try #require(draftTitle(s.drafts, source) == "Encoded title")
        file.getTitle().wrappedValue = "Edited during encode"
        try #require(!s.drafts.isCurrent(snapshot, in: file) && file.hasUnsavedChanges)
        #expect(draftTitle(s.drafts, source) == "Encoded title")
        #expect(s.drafts.encodeFinished(snapshot, written: s.root.appendingPathComponent("encoded.mp3")) == nil)
        #expect(file.hasUnsavedChanges)
        #expect(draftTitle(s.drafts, source) == "Edited during encode")
    }

    @Test func aCompletedTaggedEncodeKeepsTheDraftWhileTheSourceStaysOpen() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("encode-source.wav", in: s.imported)
        let file = AudioFile()
        let route = Window().route(file, drafts: s.drafts, dialogs: DialogCenter())
        await route.open(url).value
        try #require(file.podcast.file != nil)
        file.getTitle().wrappedValue = "Edited source"
        let snapshot = try #require(s.drafts.encodeSnapshot(for: file, source: url))
        try #require(file.hasUnsavedChanges && s.drafts.isCurrent(snapshot, in: file))
        try #require(draftTitle(s.drafts, url) == "Edited source")
        let written = s.root.appendingPathComponent("encoded.mp3")
        _ = try await PodcastEncoder.encode(from: url, to: written, using: .lameInProcess, preparedTag: snapshot.tag,
                                             encoder: { _, output, _ in try Data([0xff, 0xfb]).write(to: output) })
        try #require(try Data(contentsOf: written).starts(with: snapshot.tag))
        let save = SaveByEncoding()
        let otherSave = UUID()
        save.begin(otherSave, done: { _ in })
        try #require(!save.canOpenOutput(for: nil))
        #expect(s.drafts.encodeFinished(snapshot, written: written, openingOutput: save.canOpenOutput(for: nil)) == nil)
        #expect(file.hasUnsavedChanges && file.podcast.url == url)
        #expect(draftTitle(s.drafts, url) == "Edited source")
        save.finish(otherSave, saved: false)
        #expect(s.drafts.keepWhileBackgrounding(file, window: url, work: BackgroundWork()) == .written)
        #expect(draftTitle(s.drafts, url) == "Edited source")

        try #require(save.canOpenOutput(for: nil))
        #expect(s.drafts.encodeFinished(snapshot, written: written, openingOutput: save.canOpenOutput(for: nil)) == nil)
        #expect(!file.hasUnsavedChanges && s.drafts.stored(for: url) == .none)
    }

    @Test func savingAfterAFailedMP3LoadPreservesTheDraftAndAudioBytes() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try mp3(in: s.imported)
        let (file, _) = await open(url, s.drafts)
        edit(file, title: "Recoverable", chapter: "Kept chapter")
        #expect(s.drafts.keep(file, window: url) == .written)

        let invalidAudio = Data("not MP3 audio".utf8)
        try invalidAudio.write(to: url, options: .atomic)
        await openInWindow(url, file, drafts: s.drafts, dialogs: DialogCenter())
        #expect(file.podcast.file == nil)
        #expect(throws: EditDrafts.SaveError.episodeUnavailable) {
            try s.drafts.save(file, to: url, includeTags: true)
        }
        #expect(try Data(contentsOf: url) == invalidAudio)
        #expect(draftTitle(s.drafts, url) == "Recoverable")
    }

    @Test func identityReadFailurePreservesTheDraftUntilAFreshLoad() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("identity.wav", in: s.imported)
        let (file, _) = await open(url, s.drafts)
        edit(file, title: "Kept", chapter: "Kept chapter")
        #expect(s.drafts.keep(file, window: url) == .written)

        let moved = s.root.appendingPathComponent("moved.wav")
        await file.loadPodcast(from: url)
        #expect(file.podcast.file != nil)
        try FileManager.default.moveItem(at: url, to: moved)
        let dialogs = DialogCenter()
        s.drafts.finishLoad(file, window: url, dialogs: dialogs)
        #expect(file.errorMessage == EditDrafts.uncheckedFileMessage)
        #expect(file.readOnlyReason == EditDrafts.uncheckedFileMessage)
        #expect(dialogs.current == nil)
        #expect(file.podcast.title != "Kept")
        #expect(draftTitle(s.drafts, url) == "Kept")

        try FileManager.default.moveItem(at: moved, to: url)
        await openInWindow(url, file, drafts: s.drafts, dialogs: dialogs)
        #expect(file.podcast.title == "Kept")
        #expect(file.hasUnsavedChanges)
        #expect(dialogs.current == nil)
        #expect(file.readOnlyReason == nil)
    }

    @Test func identityReadFailureDefersPreservingUnmatchedDraftsUntilAFreshLoad() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("unchecked-siblings.wav", in: s.imported)
        let (original, outcome) = await open(url, s.drafts)
        try #require(outcome == .none && original.podcast.file != nil)
        edit(original, title: "Earlier text", chapter: "Chapter")
        try writeTextOnlyDraft(for: original, at: url, s.drafts)
        let text = s.drafts.draftURL(for: url)
        let bytes = try Data(contentsOf: text)
        let oldIdentity = try JSONDecoder().decode(EditDraft.self, from: bytes).file
        try FileManager.default.removeItem(at: text)

        _ = try wav("unchecked-siblings.wav", in: s.imported, seconds: 2)
        let (replacement, replacementOutcome) = await open(url, s.drafts)
        try #require(replacementOutcome == .none && replacement.podcast.file != nil)
        edit(replacement, title: "Replacement folder", chapter: "Chapter")
        try #require(s.drafts.keep(replacement, window: url) == .written)
        let json = s.drafts.draftFolder(for: url).appendingPathComponent(EditDrafts.draftFileName)
        let folderBytes = try Data(contentsOf: json)
        let checkpoint = try JSONDecoder().decode(EditDraft.self, from: folderBytes)
        let newIdentity = try s.drafts.identity(of: url)
        try #require(checkpoint.file == newIdentity && newIdentity != oldIdentity)
        try bytes.write(to: text)
        let oldDate = Date(timeIntervalSince1970: 100)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: text.path)
        let folderDate = try #require(FileManager.default.attributesOfItem(atPath: json.path)[.modificationDate] as? Date)
        try #require(folderDate > oldDate)
        try #require(try Data(contentsOf: text) == bytes)

        let relaunched = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported)
        let read = relaunched.readAttributes
        relaunched.readAttributes = { _ in throw CocoaError(.fileReadNoPermission) }
        let reopened = AudioFile()
        let dialogs = DialogCenter()
        await openInWindow(url, reopened, drafts: relaunched, dialogs: dialogs)
        try #require(reopened.podcast.file != nil && reopened.readOnlyReason == EditDrafts.uncheckedFileMessage)
        #expect(reopened.errorMessage == EditDrafts.uncheckedFileMessage)
        #expect(!reopened.hasUnsavedChanges && dialogs.current == nil)
        #expect(try Data(contentsOf: text) == bytes)
        #expect(try Data(contentsOf: json) == folderBytes)

        relaunched.readAttributes = read
        await openInWindow(url, reopened, drafts: relaunched, dialogs: dialogs)
        #expect(reopened.hasUnsavedChanges && reopened.podcast.title == "Replacement folder")
        #expect(reopened.errorMessage?.contains("kept separately") == true)
        #expect(dialogs.current == nil)
        #expect(!FileManager.default.fileExists(atPath: text.path))
        let entries = try FileManager.default.contentsOfDirectory(at: relaunched.folder, includingPropertiesForKeys: nil)
        let preserved = try #require(entries.first { $0.lastPathComponent.hasPrefix(".preserved-") })
        #expect(try Data(contentsOf: preserved) == bytes)
    }

    @Test func anUncheckableFileKeepsItsDraftUnappliedWithoutAsking() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("omicron.wav", in: s.imported)
        let (original, _) = await open(url, s.drafts)
        edit(original, title: "Omicron", chapter: "Kept chapter")
        #expect(s.drafts.keep(original, window: url) == .written)
        _ = try wav("omicron.wav", in: s.imported, seconds: 2)

        let suite = "draft-restore-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SessionRestore.save(url: url, playhead: 0, defaults: defaults)
        let relaunched = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported)
        let read = relaunched.readAttributes
        relaunched.readAttributes = { _ in throw CocoaError(.fileReadNoPermission) }
        let file = AudioFile()
        let dialogs = DialogCenter()
        _ = try await reopenSession(file, drafts: relaunched, dialogs: dialogs, defaults: defaults)
        #expect(file.podcast.file != nil)
        #expect(dialogs.current == nil)
        #expect(file.errorMessage == EditDrafts.uncheckedFileMessage)
        #expect(file.readOnlyReason == EditDrafts.uncheckedFileMessage)
        #expect(file.podcast.title != "Omicron")
        #expect(draftTitle(relaunched, url) == "Omicron")

        file.markAsModified()
        #expect(relaunched.keep(file, window: url) == .notNeeded)
        #expect(throws: EditDrafts.SaveError.episodeUnavailable) {
            try relaunched.save(file, to: url, includeTags: true)
        }
        var left = false
        CastSnipApp.leaveWithoutSaving(.close, audioFile: file, drafts: relaunched) { _ in left = true }
        #expect(left)
        #expect(draftTitle(relaunched, url) == "Omicron")

        let plain = try wav("plain.wav", in: s.imported)
        await openInWindow(plain, file, drafts: relaunched, dialogs: dialogs)
        #expect(file.errorMessage?.contains("Couldn’t read the size and date") == true)
        #expect(file.readOnlyReason != nil)
        #expect(dialogs.current == nil)

        relaunched.readAttributes = read
        await openInWindow(url, file, drafts: relaunched, dialogs: dialogs)
        #expect(dialogs.current?.title.hasPrefix("This file changed") == true)
    }

    @Test func aSaveWhoseFileCantBeCheckedStartsNoDraftSession() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try mp3(in: s.imported)
        let (file, _) = await open(url, s.drafts)
        edit(file, title: "Sigma", chapter: "Saved chapter")
        let copy = s.root.appendingPathComponent("sigma copy.mp3")
        let read = s.drafts.readAttributes
        s.drafts.readAttributes = { url in
            if url == copy { throw CocoaError(.fileReadNoPermission) }
            return try read(url)
        }

        try s.drafts.save(file, to: copy, includeTags: true)
        #expect(file.readOnlyReason != nil)
        file.markAsModified()
        #expect(s.drafts.keep(file, window: copy) == .notNeeded)
        #expect(s.drafts.stored(for: copy) == .none)
    }

    @Test func saveAsNeverTakesOverAnotherFilesDraft() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let exports = s.root.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        let old = try mp3(in: exports)
        let (exported, _) = await open(old, s.drafts)
        edit(exported, title: "Old", chapter: "Old chapter")
        #expect(s.drafts.keep(exported, window: old) == .written)
        try FileManager.default.removeItem(at: old)

        let name = old.lastPathComponent
        let first = try s.drafts.freeDestination(for: name, in: exports)
        #expect(first.lastPathComponent == "draft sample copy.mp3")
        try Data().write(to: first)
        #expect(try s.drafts.freeDestination(for: name, in: exports).lastPathComponent == "draft sample copy 2.mp3")
        #expect(try s.drafts.freeDestination(for: "fresh.mp3", in: exports).lastPathComponent == "fresh.mp3")

        let source = try mp3(in: s.imported)
        let (file, _) = await open(source, s.drafts)
        edit(file, title: "New", chapter: "New chapter")
        let (dest, _) = try s.drafts.saveCopy(file, from: source, to: exports.appendingPathComponent(name))
        #expect(dest.lastPathComponent == "draft sample copy 2.mp3")
        edit(file, title: "Newer", chapter: "Newer chapter")
        #expect(s.drafts.keep(file, window: dest) == .written)
        #expect(draftTitle(s.drafts, old) == "Old")
        #expect(draftTitle(s.drafts, dest) == "Newer")
    }

    @Test func aLegacyDraftReservesItsExportNameAfterTheAudioAndContainerAreGone() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let containers = s.root.resolvingSymlinksInPath().appendingPathComponent("Containers/Data/Application")
        let before = containers.appendingPathComponent(UUID().uuidString)
        let after = containers.appendingPathComponent(UUID().uuidString)
        let exports = before.appendingPathComponent("Exports")
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        let old = try mp3(in: exports)
        let oldDrafts = EditDrafts(folder: before.appendingPathComponent("Drafts"), importedDirectory: s.imported,
                                   paths: ContainerPaths(home: nil))
        let (audio, outcome) = await open(old, oldDrafts)
        try #require(outcome == .none && audio.podcast.file != nil)
        edit(audio, title: "Previous export", chapter: "Chapter")
        try #require(oldDrafts.keep(audio, window: old) == .written)
        let oldFolder = oldDrafts.draftFolder(for: old)
        let bytes = try Data(contentsOf: oldFolder.appendingPathComponent(EditDrafts.draftFileName))
        try FileManager.default.removeItem(at: old)
        try FileManager.default.moveItem(at: before, to: after)
        let paths = ContainerPaths(home: after.path)
        let drafts = EditDrafts(folder: after.appendingPathComponent("Drafts"), importedDirectory: s.imported, paths: paths)
        let newExports = after.appendingPathComponent("Exports")
        let requested = newExports.appendingPathComponent(old.lastPathComponent)
        let legacyJSON = drafts.folder.appendingPathComponent(oldFolder.lastPathComponent)
            .appendingPathComponent(EditDrafts.draftFileName)
        try #require(paths.resolve(old.path) == old.path && oldDrafts.key(for: old) != drafts.key(for: requested))
        try #require(!FileManager.default.fileExists(atPath: requested.path))
        try #require(!FileManager.default.fileExists(atPath: drafts.draftFolder(for: requested).path))
        try #require(try Data(contentsOf: legacyJSON) == bytes)
        #expect(try drafts.freeDestination(for: old.lastPathComponent, in: newExports).lastPathComponent == "draft sample copy.mp3")

        let source = try mp3(in: s.imported)
        let (file, result) = await open(source, drafts)
        try #require(result == .none && file.podcast.file != nil)
        edit(file, title: "New export", chapter: "New chapter")
        let saved = try drafts.saveCopy(file, from: source, to: requested)
        #expect(saved.url.lastPathComponent == "draft sample copy.mp3")
        #expect(!FileManager.default.fileExists(atPath: requested.path))
        #expect(try Data(contentsOf: legacyJSON) == bytes)
    }

    @Test func mp3SaveAsRecordsTheCopyBeforeBackgrounding() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "save-as-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try mp3(in: s.imported)
        let audio = AudioFile()
        let window = Window()
        var route = window.route(audio, drafts: s.drafts, dialogs: DialogCenter())
        route.defaults = defaults
        await route.open(source).value
        try #require(audio.podcast.file != nil && audio.podcast.url == source)
        try #require(SessionRestore.load(defaults: defaults)?.url == source)
        try #require(audio.podcast.title != "Edited copy")
        audio.getTitle().wrappedValue = "Edited copy"
        try #require(audio.hasUnsavedChanges)
        let requested = s.root.appendingPathComponent("Exports/copy.mp3")
        let saved = try route.saveCopy(from: source, to: requested)
        try #require(saved.url != source && window.document.fileURL == saved.url && audio.podcast.url == saved.url)
        #expect(SessionRestore.load(defaults: defaults)?.url == saved.url)
        let reopened = AudioFile()
        let restored = try await reopenSession(reopened, drafts: s.drafts, dialogs: DialogCenter(), defaults: defaults)
        #expect(restored == saved.url)
        #expect(reopened.podcast.title == "Edited copy")
    }

    @Test func mp3SaveAsKeepsAFileThatAppearsWhileTheCopyIsStaged() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let source = try mp3(in: s.imported)
        let (file, _) = await open(source, s.drafts)
        edit(file, title: "Copied", chapter: "Chapter")
        try #require(s.drafts.keep(file, window: source) == .written)
        try #require(draftTitle(s.drafts, source) == "Copied")
        let exports = s.root.appendingPathComponent("Exports", isDirectory: true)
        let requested = exports.appendingPathComponent("Late.mp3")
        let draftExists = s.drafts.draftExists
        s.drafts.draftExists = { _ in throw CocoaError(.fileReadNoPermission) }
        #expect(throws: EditDrafts.NoFreeName.self) {
            try s.drafts.saveCopy(file, from: source, to: requested)
        }
        s.drafts.draftExists = draftExists
        #expect(file.podcast.url == source)
        #expect(file.hasUnsavedChanges)
        #expect(draftTitle(s.drafts, source) == "Copied")
        #expect(try FileManager.default.contentsOfDirectory(atPath: exports.path).isEmpty)

        let requestedDraft = s.drafts.draftURL(for: requested)
        let otherAudio = Data("other audio".utf8)
        s.drafts.draftExists = { url in
            if url == requestedDraft { try otherAudio.write(to: requested) }
            return try draftExists(url)
        }
        let (output, result) = try s.drafts.saveCopy(file, from: source, to: requested)
        #expect(output.lastPathComponent == "Late copy.mp3")
        #expect(try Data(contentsOf: requested) == otherAudio)
        let sourceAudio = try ID3Writer.mpegAudioPayload(from: Data(contentsOf: source))
        #expect(try Data(contentsOf: output) == result.tag + sourceAudio)
        #expect(result.resolutionError == nil)
        #expect(s.drafts.stored(for: source) == .none)
        #expect(file.podcast.url == output)
        #expect(!file.hasUnsavedChanges)
    }

    @Test(arguments: ["mp3", "m4a"])
    func encodedSaveAsSkipsOtherFilesDrafts(outputExtension: String) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let source = try wav("Show.wav", in: s.imported)
        let (file, _) = await open(source, s.drafts)
        edit(file, title: "Kept", chapter: "Kept chapter")
        #expect(s.drafts.keep(file, window: source) == .written)
        guard case .draft(var draft) = s.drafts.stored(for: source) else {
            Issue.record("Expected a stored draft")
            return
        }

        let exports = s.root.appendingPathComponent("Exports", isDirectory: true)
        let requested = exports.appendingPathComponent("Show.mp3")
        let reserved = requested.deletingPathExtension().appendingPathExtension(outputExtension)
        draft.file.path = s.drafts.key(for: reserved)
        let output = try await ExportsFolder.writeAtomically(to: requested, avoidingDrafts: s.drafts) { temp in
            let encoded = temp.deletingPathExtension().appendingPathExtension(outputExtension)
            try Data("new audio".utf8).write(to: encoded)
            // Another draft can reserve the final name while the audio is being encoded.
            try JSONEncoder().encode(draft).write(to: s.drafts.draftURL(for: reserved))
            try Data("other audio".utf8).write(to: exports.appendingPathComponent("Show copy.\(outputExtension)"))
            return encoded
        }
        #expect(output.lastPathComponent == "Show copy 2.\(outputExtension)")
        #expect(try Data(contentsOf: output) == Data("new audio".utf8))
        #expect(!FileManager.default.fileExists(atPath: reserved.path))
        #expect(draftTitle(s.drafts, reserved) == "Kept")
        #expect(s.drafts.stored(for: output) == .none)
    }

    @Test func aNameWhoseDraftCantBeCheckedIsTaken() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let exports = s.root.appendingPathComponent("Exports", isDirectory: true)
        let fresh = exports.appendingPathComponent("fresh.mp3")
        let freshDraft = s.drafts.draftURL(for: fresh)
        let draftExists = s.drafts.draftExists
        s.drafts.draftExists = { url in
            if url == freshDraft { throw CocoaError(.fileReadNoPermission) }
            return try draftExists(url)
        }

        #expect(try s.drafts.freeDestination(for: "fresh.mp3", in: exports).lastPathComponent == "fresh copy.mp3")
        let output = try await ExportsFolder.writeAtomically(to: fresh, avoidingDrafts: s.drafts) { temp in
            try Data("audio".utf8).write(to: temp)
            return temp
        }
        #expect(output.lastPathComponent == "fresh copy.mp3")

        s.drafts.draftExists = draftExists
        try Data().write(to: s.drafts.folder)
        #expect(throws: EditDrafts.NoFreeName.self) {
            try s.drafts.freeDestination(for: "other.mp3", in: exports)
        }
        let other = exports.appendingPathComponent("other.mp3")
        await #expect(throws: EditDrafts.NoFreeName.self) {
            try await ExportsFolder.writeAtomically(to: other, avoidingDrafts: s.drafts) { temp in
                try Data("audio".utf8).write(to: temp)
                return temp
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: exports.path) == ["fresh copy.mp3"])
    }

    @Test func encodedSaveAsTakesTheNextNameWhenAFileAppearsFirst() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let exports = s.root.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        let requested = exports.appendingPathComponent("Late.mp3")
        let requestedDraft = s.drafts.draftURL(for: requested)
        let otherAudio = Data("other audio".utf8)
        let newAudio = Data("new audio".utf8)
        let draftExists = s.drafts.draftExists
        s.drafts.draftExists = { url in
            if url == requestedDraft, !FileManager.default.fileExists(atPath: requested.path) {
                try otherAudio.write(to: requested)
            }
            return try draftExists(url)
        }

        let output = try await ExportsFolder.writeAtomically(to: requested, avoidingDrafts: s.drafts) { temp in
            try newAudio.write(to: temp)
            return temp
        }
        #expect(output.lastPathComponent == "Late copy.mp3")
        #expect(try Data(contentsOf: requested) == otherAudio)
        #expect(try Data(contentsOf: output) == newAudio)
    }

    @Test func saveAsCanChooseCopyOneThousand() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let exports = s.root.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: s.drafts.folder, withIntermediateDirectories: true)
        let name = "Show.mp3"
        let requested = exports.appendingPathComponent(name)
        for index in 0..<1000 {
            let candidate = exports.appendingPathComponent(ImportedFilesStore.keepBothName(name, index))
            try Data().write(to: candidate)
        }

        #expect(try s.drafts.freeDestination(for: name, in: exports).lastPathComponent == "Show copy 1000.mp3")
        let output = try await ExportsFolder.writeAtomically(to: requested, avoidingDrafts: s.drafts) { temp in
            try Data("new audio".utf8).write(to: temp)
            return temp
        }
        #expect(output.lastPathComponent == "Show copy 1000.mp3")
        #expect(try Data(contentsOf: requested).isEmpty)
    }

    @Test func autosaveChecksForReplacementInsideTheCoordinatedWrite() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try mp3(in: s.imported)
        let (file, _) = await open(url, s.drafts)
        edit(file, title: "Old file", chapter: "Kept chapter")
        let replacement = Data("replacement data".utf8)
        s.drafts.coordinateWrite = { url, accessor in
            try replacement.write(to: url, options: .atomic)
            accessor(url)
        }
        #expect(s.drafts.fileUnchanged(file, at: url))
        #expect(try s.drafts.autosave(file, at: url) == nil)
        #expect(try Data(contentsOf: url) == replacement)
        #expect(s.drafts.keep(file, window: url) == .written)
        #expect(draftTitle(s.drafts, url) == "Old file")
    }

    @Test(arguments: [false, true])
    func metadataUndoAndRedoSkipUnavailableEpisodes(replaceEpisode: Bool) {
        let file = AudioFile()
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        file.setEpisodeTitle("Suggested title", undoManager: undo)
        undo.endUndoGrouping()
        undo.beginUndoGrouping()
        file.setSummary("Suggested summary", undoManager: undo)
        undo.endUndoGrouping()
        undo.undo()
        #expect(undo.canRedo)
        #expect(undo.canUndo)

        let original = file.podcast
        if replaceEpisode {
            file.podcast = Podcast()
            file.podcast.episode = "Other title"
            file.podcast.summary = "Other summary"
        } else {
            file.readOnlyReason = EditDrafts.awaitingAnswerReason
        }
        file.markAsSaved()
        let title = file.podcast.episode
        let summary = file.podcast.summary
        withExtendedLifetime(original) {
            undo.redo()
            undo.undo()
        }
        #expect(file.podcast.episode == title)
        #expect(file.podcast.summary == summary)
        #expect(!file.hasUnsavedChanges)
    }

    @Test func aDiscardThatCannotRemoveTheDraftKeepsItAndSaysSo() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("rho.wav", in: s.imported)
        let (original, _) = await open(url, s.drafts)
        edit(original, title: "Rho", chapter: "Kept chapter")
        _ = try wav("rho.wav", in: s.imported, seconds: 2)
        #expect(s.drafts.keep(original, window: url) == .written)

        let file = AudioFile()
        let dialogs = DialogCenter()
        await openInWindow(url, file, drafts: s.drafts, dialogs: dialogs)
        let question = try #require(dialogs.current)
        let discard = try #require(question.choices.firstIndex { $0.title == "Discard" })
        let remove = s.drafts.removeDraft
        s.drafts.removeDraft = { _ in throw CocoaError(.fileWriteNoPermission) }
        dialogs.answer(discard, for: question.id)

        #expect(file.errorMessage == EditDrafts.removalFailedMessage)
        #expect(dialogs.current == nil)
        #expect(draftTitle(s.drafts, url) == "Rho")
        #expect(file.readOnlyReason != nil)
        #expect(s.drafts.keep(file, window: url) == .notNeeded)

        s.drafts.askAboutChangedFile(file, dialogs: dialogs)
        let again = try #require(dialogs.current)
        let discardAgain = try #require(again.choices.firstIndex { $0.title == "Discard" })
        s.drafts.removeDraft = remove
        dialogs.answer(discardAgain, for: again.id)
        #expect(s.drafts.stored(for: url) == .none)
        #expect(file.readOnlyReason == nil)
    }

    @Test func discardingKeptEditsReloadsTheFileAndCancelsPendingWrites() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("discard.wav", in: s.imported)
        let file = AudioFile()
        let route = Window().route(file, drafts: s.drafts, dialogs: DialogCenter())
        await route.open(url).value
        try #require(file.podcast.file != nil && !file.hasUnsavedChanges)
        let original = file.podcast.title
        edit(file, title: "Discarded title", chapter: "Discarded chapter")
        try #require(s.drafts.keep(file, window: url) == .written)
        file.getTitle().wrappedValue = "Pending edit"
        try #require(file.hasUnsavedChanges && draftTitle(s.drafts, url) == "Discarded title")

        let remove = s.drafts.removeDraft
        s.drafts.removeDraft = { _ in throw CocoaError(.fileWriteNoPermission) }
        #expect(route.discardAndReload() == nil)
        #expect(file.podcast.title == "Pending edit" && file.hasUnsavedChanges)
        #expect(draftTitle(s.drafts, url) == "Discarded title")
        s.drafts.removeDraft = remove
        let load = try #require(route.discardAndReload())
        await load.value
        #expect(file.podcast.url == url && file.podcast.title == original)
        #expect(!file.hasUnsavedChanges && file.podcast.chapters.isEmpty)
        #expect(s.drafts.stored(for: url) == .none)
        #expect(route.discardAndReload() == nil)
    }

    @Test func discardingAnUntaggedWAVReloadsOnlyMetadataFromDisk() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("discardepisode123.wav", in: s.imported)
        let file = AudioFile()
        let route = Window().route(file, drafts: s.drafts, dialogs: DialogCenter())
        await route.open(url).value
        try #require(file.podcast.file != nil && !file.hasUnsavedChanges)
        try #require(file.podcast.episode == "123" && !file.podcast.year.isEmpty)
        file.getTitle().wrappedValue = "Discarded title"
        try #require(file.hasUnsavedChanges && s.drafts.keep(file, window: url) == .written)
        let load = try #require(route.discardAndReload())
        await load.value
        #expect(file.podcast.title.isEmpty && file.podcast.artist.isEmpty && file.podcast.logo == nil)
        #expect(file.podcast.episode.isEmpty && file.podcast.year.isEmpty)
        #expect(file.podcast.chapters.isEmpty && !file.hasUnsavedChanges)
        #expect(s.drafts.stored(for: url) == .none)
    }

    @Test func discardingAnMP3DoesNotGenerateAnotherIntroOrSaveItOnClose() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try mp3(in: s.imported)
        let onDisk = Podcast()
        onDisk.title = "Original title"
        let bytes = try ID3Writer.taggedMP3(from: Data(contentsOf: url), podcast: onDisk)
        try bytes.write(to: url, options: .atomic)
        let file = AudioFile()
        let route = Window().route(file, drafts: s.drafts, dialogs: DialogCenter())
        await route.open(url).value
        try #require(file.podcast.file != nil && (file.podcast.durationInMillis ?? 0) > 0)
        try #require(file.hasUnsavedChanges && file.podcast.chapters.map { $0.title } == ["Intro"])
        file.getTitle().wrappedValue = "Discarded title"
        try #require(s.drafts.keep(file, window: url) == .written)
        try #require(draftTitle(s.drafts, url) == "Discarded title")

        let load = try #require(route.discardAndReload())
        await load.value
        #expect(file.podcast.title == "Original title")
        #expect(file.podcast.chapters.isEmpty && !file.hasUnsavedChanges)
        #expect(s.drafts.stored(for: url) == .none)
        var autosaves = 0
        route.requestLeave(then: .close, canAutosave: true, autosave: {
            autosaves += 1
            return (try? s.drafts.autosave(file, at: url)) != nil
        }) { Issue.record(Comment(rawValue: $0)) }
        #expect(file.podcast.url == nil && autosaves == 0)
        #expect(try Data(contentsOf: url) == bytes)
    }

    #if os(iOS)
    @Test(arguments: [false, true])
    func backgroundingWhileDiscardIsPendingKeepsMP3EditsOutOfTheFile(discard: Bool) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let suite = "discard-background-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = try mp3(in: s.imported)
        let app = padApp(s, defaults: defaults)
        let onDisk = Podcast()
        onDisk.title = "Original title"
        try ID3Writer.taggedMP3(from: Data(contentsOf: url), podcast: onDisk).write(to: url, options: .atomic)
        await app.padRoute.open(url).value
        let file = app.podcastAudioFile
        let title = file.podcast.title
        let bytes = try Data(contentsOf: url)
        file.checkpointEdits = nil
        file.getTitle().wrappedValue = "Unwanted title"
        try #require(app.canAutosave && file.hasUnsavedChanges && title == "Original title")
        app.padDiscardEdits()
        let question = try #require(app.pad.dialogs.current)
        try #require(question.title == "Discard edits?")

        app.keepUnsavedEdits()
        #expect(try Data(contentsOf: url) == bytes)
        #expect(file.hasUnsavedChanges)
        #expect(draftTitle(s.drafts, url) == "Unwanted title")
        app.pad.dialogs.answer(discard ? 0 : 1, for: question.id)
        if discard {
            for _ in 0..<100 where file.hasUnsavedChanges || file.isLoading || file.podcast.title != title {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(file.podcast.title == title && !file.hasUnsavedChanges)
            #expect(s.drafts.stored(for: url) == .none)
            #expect(try Data(contentsOf: url) == bytes)
        } else {
            try #require(file.hasUnsavedChanges && app.canAutosave)
            app.keepUnsavedEdits()
            #expect(!file.hasUnsavedChanges && s.drafts.stored(for: url) == .none)
            #expect(try Data(contentsOf: url) != bytes)
        }
    }
    #endif

    @Test func changedFileDiscardUnlocksTheEditorAndOffersCleanupRetry() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("changed-cleanup.wav", in: s.imported)
        let (original, _) = await open(url, s.drafts)
        edit(original, title: "Discarded", chapter: "Chapter")
        #expect(s.drafts.keep(original, window: url) == .written)
        _ = try wav("changed-cleanup.wav", in: s.imported, seconds: 2)

        let dialogs = DialogCenter()
        let file = AudioFile()
        await openInWindow(url, file, drafts: s.drafts, dialogs: dialogs)
        let question = try #require(dialogs.current)
        let discard = try #require(question.choices.firstIndex { $0.title == "Discard" })
        let remove = s.drafts.removeDraft
        s.drafts.removeDraft = { url in
            if url.lastPathComponent.hasPrefix(EditDrafts.scratchPrefix) { throw CocoaError(.fileWriteNoPermission) }
            try remove(url)
        }

        dialogs.answer(discard, for: question.id)
        #expect(file.readOnlyReason == nil)
        #expect(file.errorMessage == nil)
        #expect(s.drafts.stored(for: url) == .none)
        #expect(scratchEntries(s.drafts).count == 1)
        let retry = try #require(dialogs.current)
        let retryChoice = try #require(retry.choices.firstIndex { $0.title == "Retry" })

        edit(file, title: "Newer", chapter: "Chapter")
        #expect(s.drafts.keep(file, window: url) == .written)
        s.drafts.removeDraft = remove
        dialogs.answer(retryChoice, for: retry.id)
        #expect(dialogs.current == nil)
        #expect(scratchEntries(s.drafts).isEmpty)
        #expect(draftTitle(s.drafts, url) == "Newer")
    }

    @Test func dontSaveContinuesPendingNavigationAndOffersCleanupRetry() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("dont-save-cleanup.wav", in: s.imported)
        let next = try wav("next.wav", in: s.imported)
        let (file, _) = await open(url, s.drafts)
        edit(file, title: "Discarded", chapter: "Chapter")
        #expect(s.drafts.keep(file, window: url) == .written)
        let remove = s.drafts.removeDraft
        s.drafts.removeDraft = { url in
            if url.lastPathComponent.hasPrefix(EditDrafts.scratchPrefix) { throw CocoaError(.fileWriteNoPermission) }
            try remove(url)
        }

        let dialogs = DialogCenter()
        var opened: URL?
        CastSnipApp.leaveWithoutSaving(.open(next), audioFile: file, drafts: s.drafts, dialogs: dialogs) { action in
            if case .open(let url) = action { opened = url }
        }
        #expect(opened == next)
        #expect(file.errorMessage == nil)
        #expect(s.drafts.stored(for: url) == .none)
        #expect(s.drafts.keep(file, window: url) == .notNeeded)
        let scratch = scratchEntries(s.drafts)
        #expect(scratch.count == 1)

        let firstRetry = try #require(dialogs.current)
        let firstChoice = try #require(firstRetry.choices.firstIndex { $0.title == "Retry" })
        dialogs.answer(firstChoice, for: firstRetry.id)
        #expect(scratchEntries(s.drafts) == scratch)
        let retry = try #require(dialogs.current)
        let retryChoice = try #require(retry.choices.firstIndex { $0.title == "Retry" })
        s.drafts.removeDraft = remove
        dialogs.answer(retryChoice, for: retry.id)
        #expect(dialogs.current == nil)
        #expect(scratchEntries(s.drafts).isEmpty)
    }

    @Test func aFailedDontSaveKeepsThePendingCheckpoint() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("dont-save-pending.wav", in: s.imported)
        let file = AudioFile()
        let dialogs = DialogCenter()
        await openInWindow(url, file, drafts: s.drafts, dialogs: dialogs)
        try #require(file.podcast.file != nil && file.checkpointEdits != nil)
        file.getTitle().wrappedValue = "Previous checkpoint"
        try #require(s.drafts.keep(file, window: url) == .written)
        file.getTitle().wrappedValue = "Pending edit"
        try #require(file.hasUnsavedChanges && file.podcast.title == "Pending edit")
        try #require(draftTitle(s.drafts, url) == "Previous checkpoint")
        let remove = s.drafts.removeDraft
        var attemptedRemoval = false
        s.drafts.removeDraft = { _ in
            attemptedRemoval = true
            throw CocoaError(.fileWriteNoPermission)
        }
        var left = false
        CastSnipApp.leaveWithoutSaving(.close, audioFile: file, drafts: s.drafts, dialogs: dialogs) { _ in left = true }
        try #require(attemptedRemoval && !left && file.podcast.url == url)
        try #require(file.errorMessage == EditDrafts.removalFailedMessage && file.hasUnsavedChanges)
        try #require(draftTitle(s.drafts, url) == "Previous checkpoint")
        s.drafts.removeDraft = remove

        for _ in 0..<50 where draftTitle(s.drafts, url) != "Pending edit" {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(draftTitle(s.drafts, url) == "Pending edit")
        #expect(file.hasUnsavedChanges && file.podcast.url == url)
        #expect(dialogs.current == nil)
    }

    @Test func dontSaveTreatsAnAlreadyMissingDraftAsRemoved() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("tau.wav", in: s.imported)
        let (file, _) = await open(url, s.drafts)
        edit(file, title: "Tau", chapter: "Kept chapter")
        #expect(s.drafts.keep(file, window: url) == .written)
        s.drafts.removeDraft = { _ in throw CocoaError(.fileNoSuchFile) }

        var left = false
        CastSnipApp.leaveWithoutSaving(.close, audioFile: file, drafts: s.drafts) { _ in left = true }
        #expect(left)
        #expect(file.errorMessage == nil)
    }

    @Test func aDraftDeletionFailureIsReportedAndCanBeRetried() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try mp3(in: s.imported)
        let (file, _) = await open(url, s.drafts)
        edit(file, title: "Kept", chapter: "Kept chapter")
        #expect(s.drafts.keep(file, window: url) == .written)
        let remove = s.drafts.removeDraft
        s.drafts.removeDraft = { _ in throw CocoaError(.fileWriteNoPermission) }

        var left = false
        CastSnipApp.leaveWithoutSaving(.close, audioFile: file, drafts: s.drafts) { _ in left = true }
        #expect(!left)
        #expect(file.errorMessage == EditDrafts.removalFailedMessage)
        #expect(draftTitle(s.drafts, url) == "Kept")

        let save = try s.drafts.save(file, to: url, includeTags: true)
        let savedDraftError = try #require(save.resolutionError)
        #expect(!file.hasUnsavedChanges)
        #expect(draftTitle(s.drafts, url) == "Kept")
        s.drafts.removeDraft = remove
        #expect(s.drafts.retryResolution(savedDraftError) == nil)
        #expect(s.drafts.stored(for: url) == .none)

        CastSnipApp.leaveWithoutSaving(.close, audioFile: file, drafts: s.drafts) { _ in left = true }
        #expect(left)
    }

    @Test func failedDraftDeletionAfterImportRemovalStillRetiresTheEditor() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("remove.wav", in: s.imported)
        let (file, _) = await open(url, s.drafts)
        edit(file, title: "Kept", chapter: "Kept chapter")
        #expect(s.drafts.keep(file, window: url) == .written)
        let store = ImportedFilesStore(directory: s.imported, drafts: s.drafts)
        let remove = s.drafts.removeDraft
        s.drafts.removeDraft = { _ in throw CocoaError(.fileWriteNoPermission) }

        store.remove(try #require(store.files.first))
        #expect(store.files.isEmpty)
        #expect(store.draftDeletionErrors[url] != nil)
        #expect(s.drafts.keep(file, window: url) == .notNeeded)
        #expect(draftTitle(s.drafts, url) == "Kept")

        s.drafts.removeDraft = remove
        store.retryDraftDeletion(for: url)
        #expect(store.draftDeletionErrors.isEmpty)
        #expect(s.drafts.stored(for: url) == .none)
    }

    @Test(arguments: ["size", "date", "unchecked"])
    func deletingAReplacementImportPreservesTheOriginalDraft(_ mismatch: String) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("replacement.wav", in: s.imported)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: url.path)
        let (original, outcome) = await open(url, s.drafts)
        try #require(outcome == .none && original.podcast.file != nil)
        edit(original, title: "Kept", chapter: "Chapter")
        try #require(s.drafts.keep(original, window: url) == .written)
        let identity = try s.drafts.identity(of: url)
        let json = s.drafts.draftFolder(for: url).appendingPathComponent(EditDrafts.draftFileName)
        let bytes = try Data(contentsOf: json)
        try #require(try JSONDecoder().decode(EditDraft.self, from: bytes).file == identity)
        if mismatch == "size" {
            _ = try wav(url.lastPathComponent, in: s.imported, seconds: 2)
            try FileManager.default.setAttributes([.modificationDate: identity.modified], ofItemAtPath: url.path)
            let changed = try s.drafts.identity(of: url)
            try #require(changed.size != identity.size && changed.modified == identity.modified)
        } else if mismatch == "date" {
            try FileManager.default.setAttributes([.modificationDate: identity.modified.addingTimeInterval(60)], ofItemAtPath: url.path)
            let changed = try s.drafts.identity(of: url)
            try #require(changed.size == identity.size && changed.modified != identity.modified)
        } else {
            s.drafts.readAttributes = { _ in throw CocoaError(.fileReadNoPermission) }
            try #require((try? s.drafts.identity(of: url)) == nil)
        }
        // A new store has no active editor session to signal a mismatch.
        let drafts = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported)
        drafts.readAttributes = s.drafts.readAttributes
        let store = ImportedFilesStore(directory: s.imported, drafts: drafts)
        store.remove(try #require(store.files.first))
        #expect(store.files.isEmpty)
        let failure = try #require(store.draftDeletionErrors[url])
        #expect(!failure.canRetry)
        #expect(try Data(contentsOf: json) == bytes)
        store.retryDraftDeletion(for: url)
        #expect(try Data(contentsOf: json) == bytes)
    }

    @Test(arguments: [false, true])
    func deletingAnOpenImportAwaitingAnAnswerPreservesItsDraft(identityRestored: Bool) async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("remove-locked.wav", in: s.imported)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: url.path)
        let (original, _) = await open(url, s.drafts)
        edit(original, title: "Kept", chapter: "Kept chapter")
        try #require(s.drafts.keep(original, window: url) == .written)
        let identity = try s.drafts.identity(of: url)
        let originalAudio = try Data(contentsOf: url)
        let json = s.drafts.draftFolder(for: url).appendingPathComponent(EditDrafts.draftFileName)
        let bytes = try Data(contentsOf: json)
        _ = try wav(url.lastPathComponent, in: s.imported, seconds: 2)
        let store = ImportedFilesStore(directory: s.imported, drafts: s.drafts)
        let file = AudioFile()
        let dialogs = DialogCenter()
        try await tapImported(try #require(store.files.first), in: store, audioFile: file, dialogs: dialogs)
        dialogs.dismiss(try #require(dialogs.current).id)
        try #require(file.readOnlyReason == EditDrafts.awaitingAnswerReason)
        try #require(try s.drafts.identity(of: url) != identity)
        if identityRestored {
            try originalAudio.write(to: url)
            try FileManager.default.setAttributes([.modificationDate: identity.modified], ofItemAtPath: url.path)
            try #require(try s.drafts.identity(of: url) == identity)
        }
        store.remove(try #require(store.files.first))
        #expect(store.files.isEmpty)
        let failure = try #require(store.draftDeletionErrors[url])
        #expect(!failure.canRetry)
        store.retryDraftDeletion(for: url)
        #expect(try Data(contentsOf: json) == bytes)
        #expect(draftTitle(s.drafts, url) == "Kept")
        file.markAsModified()
        #expect(s.drafts.keep(file, window: url) == .notNeeded)
    }

    @Test func retryingDeletionRechecksTheDraftAgainstTheDeletedAudio() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("retry.wav", in: s.imported)
        let (file, outcome) = await open(url, s.drafts)
        try #require(outcome == .none && file.podcast.file != nil)
        edit(file, title: "Kept", chapter: "Chapter")
        try #require(s.drafts.keep(file, window: url) == .written)
        var draft = try #require(storedDraft(s.drafts, url))
        let identity = try s.drafts.identity(of: url)
        try #require(draft.file == identity)
        let store = ImportedFilesStore(directory: s.imported, drafts: s.drafts)
        let remove = s.drafts.removeDraft
        s.drafts.removeDraft = { _ in throw CocoaError(.fileWriteNoPermission) }
        store.remove(try #require(store.files.first))
        try #require(store.files.isEmpty)
        try #require(store.draftDeletionErrors[url]?.canRetry == true)
        // The draft no longer matches the identity captured by the first removal attempt.
        draft.file.size += 1
        let json = s.drafts.draftFolder(for: url).appendingPathComponent(EditDrafts.draftFileName)
        let bytes = try JSONEncoder().encode(draft)
        try bytes.write(to: json)
        try #require(draft.file != identity)
        s.drafts.removeDraft = remove
        store.retryDraftDeletion(for: url)
        #expect(store.draftDeletionErrors[url]?.canRetry == false)
        #expect(try Data(contentsOf: json) == bytes)
    }
}
