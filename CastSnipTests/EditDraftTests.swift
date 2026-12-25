import Foundation
import SwiftUI
import Synchronization
import Testing
#if os(macOS)
import AppKit
#else
import UIKit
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
        let countEncode: (PlatformImage) -> Data? = { image in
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
        #expect(reopened.errorMessage?.contains("couldn’t be read") == true)
        #expect(reopened.podcast.title == loadedTitle)
        #expect(reopened.podcast.logo == nil)
        #expect(!reopened.hasUnsavedChanges)
        if case .unreadable = s.drafts.stored(for: url) {} else { Issue.record("Expected an unreadable draft") }

        reopened.markAsModified()
        if case .failed = s.drafts.keep(reopened, window: url) {} else { Issue.record("Expected the draft to be kept") }
        #expect(try snapshot() == before)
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
        #expect(s.drafts.encodeFinished(snapshot, written: encodedMP3) == nil)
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

    @Test func mp3SaveAsKeepsAFileThatAppearsWhileTheCopyIsStaged() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let source = try mp3(in: s.imported)
        let (file, _) = await open(source, s.drafts)
        edit(file, title: "Copied", chapter: "Chapter")
        #expect(s.drafts.keep(file, window: source) == .written)
        let exports = s.root.appendingPathComponent("Exports", isDirectory: true)
        let requested = exports.appendingPathComponent("Late.mp3")
        let draftExists = s.drafts.draftExists
        s.drafts.draftExists = { _ in throw CocoaError(.fileReadNoPermission) }
        #expect(throws: EditDrafts.NoFreeName.self) {
            try s.drafts.saveCopy(file, from: source, to: requested)
        }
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

    @Test func retryClearsTheAnswerNoticeAfterDeletingTheOpenImport() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let url = try wav("remove-locked.wav", in: s.imported)
        let (original, _) = await open(url, s.drafts)
        edit(original, title: "Kept", chapter: "Kept chapter")
        #expect(s.drafts.keep(original, window: url) == .written)
        _ = try wav(url.lastPathComponent, in: s.imported, seconds: 2)
        let store = ImportedFilesStore(directory: s.imported, drafts: s.drafts)
        let file = AudioFile()
        let dialogs = DialogCenter()
        try await tapImported(try #require(store.files.first), in: store, audioFile: file, dialogs: dialogs)
        dialogs.dismiss(try #require(dialogs.current).id)
        #expect(file.readOnlyReason == EditDrafts.awaitingAnswerReason)

        let remove = s.drafts.removeDraft
        s.drafts.removeDraft = { _ in throw CocoaError(.fileWriteNoPermission) }
        store.remove(try #require(store.files.first))
        store.retryDraftDeletion(for: url)
        #expect(store.files.isEmpty)
        #expect(store.draftDeletionErrors[url] != nil)
        #expect(file.readOnlyReason == EditDrafts.awaitingAnswerReason)

        s.drafts.removeDraft = { url in
            if url.lastPathComponent.hasPrefix(EditDrafts.scratchPrefix) { throw CocoaError(.fileWriteNoPermission) }
            try remove(url)
        }
        store.retryDraftDeletion(for: url)
        #expect(store.draftDeletionErrors[url] != nil)
        #expect(s.drafts.stored(for: url) == .none)
        #expect(file.readOnlyReason == nil)

        s.drafts.removeDraft = remove
        store.retryDraftDeletion(for: url)
        #expect(store.draftDeletionErrors.isEmpty)
        #expect(s.drafts.stored(for: url) == .none)
        #expect(file.readOnlyReason == nil)
        file.markAsModified()
        #expect(s.drafts.keep(file, window: url) == .notNeeded)
    }
}
