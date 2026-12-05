import Foundation
import SwiftUI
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

    private func open(_ url: URL, _ drafts: EditDrafts) async -> (AudioFile, EditDrafts.LoadOutcome) {
        let file = AudioFile()
        await file.loadPodcast(from: url)
        return (file, drafts.didLoad(file, from: url))
    }

    private func edit(_ file: AudioFile, title: String, chapter: String) {
        file.getTitle().wrappedValue = title
        file.podcast.chapters = [Chapter(title: chapter, url: "https://example.com/c",
                                         startTime: 100, endTime: 500, podcastDuration: 1000)]
        file.markAsModified()
    }

    private func draftTitle(_ drafts: EditDrafts, _ url: URL) -> String? {
        if case .draft(let draft) = drafts.stored(for: url) { return draft.title }
        return nil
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
        alpha.podcast.logo = TestImage.solid(.red, side: 2)
        let chapter = try #require(alpha.podcast.chapters.first)
        chapter.isHidden = true
        chapter.elementID = "chapter-one"
        chapter.imageDescription = "Chapter art"
        chapter.image = TestImage.solid(.blue, side: 2)
        #expect(s.drafts.keep(alpha, window: alphaURL) == .written)

        let (beta, _) = await open(betaURL, s.drafts)
        edit(beta, title: "Beta title", chapter: "Beta chapter")
        #expect(s.drafts.keep(beta, window: betaURL) == .written)
        let files = try FileManager.default.contentsOfDirectory(atPath: s.drafts.folder.path)
        #expect(files.filter { $0.hasSuffix(".json") }.count == 2)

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
        #expect(restoredAlpha.podcast.logo != nil)
        #expect(restoredAlpha.podcast.chapters.map(\.title) == ["Alpha chapter"])
        let restoredChapter = try #require(restoredAlpha.podcast.chapters.first)
        #expect(restoredChapter.url == "https://example.com/c")
        #expect(restoredChapter.startTime == 100)
        #expect(restoredChapter.endTime == 500)
        #expect(restoredChapter.isHidden)
        #expect(restoredChapter.elementID == "chapter-one")
        #expect(restoredChapter.imageDescription == "Chapter art")
        #expect(restoredChapter.image != nil)
        #expect(restoredAlpha.selectedChapters.isEmpty)
        #expect(restoredAlpha.hasUnsavedChanges)
        #expect(s.drafts.didLoad(restoredAlpha, from: alphaURL) == .none)

        let (restoredBeta, betaOutcome) = await open(betaURL, s.drafts)
        #expect(betaOutcome == .applied)
        #expect(restoredBeta.podcast.title == "Beta title")
        #expect(restoredBeta.podcast.chapters.map(\.title) == ["Beta chapter"])
        #expect(restoredBeta.hasUnsavedChanges)
    }

    @Test func aDraftIsAppliedWhenOpenedFromImportedOrBySessionRestore() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let store = ImportedFilesStore(directory: s.imported, drafts: s.drafts)
        store.freeSpace = { nil }
        _ = try wav("gamma.wav", in: s.imported)
        store.reload()
        let listed = try #require(store.files.first).url
        let (gamma, _) = await open(listed, s.drafts)
        let originalTitle = gamma.podcast.title
        edit(gamma, title: "Gamma title", chapter: "Gamma chapter")
        #expect(s.drafts.keep(gamma, window: listed) == .written)

        let (reopened, listOutcome) = await open(listed, s.drafts)
        #expect(listOutcome == .applied)
        #expect(reopened.podcast.title == "Gamma title")
        #expect(reopened.podcast.chapters.map(\.title) == ["Gamma chapter"])

        let suite = "draft-restore-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SessionRestore.save(url: listed, playhead: 3, defaults: defaults)
        let restored = try #require(SessionRestore.load(defaults: defaults)).url
        let relaunchedDrafts = EditDrafts(folder: s.drafts.folder, importedDirectory: s.imported)
        let (fromRestore, restoreOutcome) = await open(restored, relaunchedDrafts)
        #expect(restoreOutcome == .applied)
        #expect(fromRestore.podcast.title == "Gamma title")
        #expect(fromRestore.podcast.chapters.map(\.title) == ["Gamma chapter"])

        let otherDirectory = s.root.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: otherDirectory, withIntermediateDirectories: true)
        let otherURL = try wav("gamma.wav", in: otherDirectory)
        let (other, otherOutcome) = await open(otherURL, s.drafts)
        #expect(otherOutcome == .none)
        #expect(other.podcast.title == originalTitle)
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

        let (reopened, outcome) = await open(url, s.drafts)
        #expect(outcome == .confirm)
        #expect(reopened.podcast.title == originalTitle)
        #expect(!reopened.hasUnsavedChanges)
        reopened.markAsModified()
        #expect(s.drafts.keep(reopened, window: url) == .notNeeded)
        #expect(!s.drafts.canAutosave(reopened, at: url))
        #expect(draftTitle(s.drafts, url) == "Delta title")
        reopened.markAsSaved()
        s.drafts.answer(apply: true, draftFor: url, in: reopened)
        #expect(reopened.podcast.title == "Delta title")
        #expect(reopened.hasUnsavedChanges)

        _ = try wav("delta.wav", in: s.imported, seconds: 3)
        let (replaced, secondOutcome) = await open(url, s.drafts)
        #expect(secondOutcome == .confirm)
        s.drafts.answer(apply: false, draftFor: url, in: replaced)
        #expect(s.drafts.stored(for: url) == .none)
        #expect(replaced.podcast.title == originalTitle)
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
        #expect(!s.drafts.canAutosave(unreadable, at: zeta))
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
        #expect(!s.drafts.canAutosave(switching, at: iota))
        #expect(s.drafts.keep(switching, window: iota) == .notNeeded)
        #expect(draftTitle(s.drafts, theta) == "Theta")
        #expect(s.drafts.stored(for: iota) == .none)
    }

    @Test func onlyASaveThatWritesTagsResolvesTheDraft() async throws {
        let s = try sandbox()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let sample = try #require(Bundle(for: AudioFile.self).url(forResource: "intro", withExtension: "mp3")
                                  ?? Bundle.main.url(forResource: "intro", withExtension: "mp3"))
        let mp3 = s.imported.appendingPathComponent("draft sample.mp3")
        try FileManager.default.copyItem(at: sample, to: mp3)
        let (file, _) = await open(mp3, s.drafts)
        #expect(s.drafts.fileUnchanged(file, at: mp3))
        edit(file, title: "Show title", chapter: "Show chapter")
        #expect(s.drafts.keep(file, window: mp3) == .written)
        try s.drafts.save(file, to: mp3, includeTags: false)
        #expect(draftTitle(s.drafts, mp3) == "Show title")
        #expect(s.drafts.fileUnchanged(file, at: mp3))
        try s.drafts.save(file, to: mp3, includeTags: true)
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
        s.drafts.encodeFinished(source: kappa, written: encodedMP3, includeTags: false)
        #expect(draftTitle(s.drafts, kappa) == "Kappa")
        let encodedAAC = s.root.appendingPathComponent("kappa.m4a")
        s.drafts.encodeFinished(source: kappa, written: encodedAAC, includeTags: true)
        #expect(draftTitle(s.drafts, kappa) == "Kappa")
        s.drafts.encodeFinished(source: kappa, written: encodedMP3, includeTags: true)
        #expect(s.drafts.stored(for: kappa) == .none)

        let (reopened, _) = await open(mp3, s.drafts)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)],
                                              ofItemAtPath: mp3.path)
        #expect(!s.drafts.fileUnchanged(reopened, at: mp3))
        #expect(!s.drafts.canAutosave(reopened, at: mp3))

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
        s.drafts.resolve(for: file.podcast.url)
        #expect(s.drafts.stored(for: lambda) == .none)
        #expect(draftTitle(s.drafts, mu) == "Mu")

        try FileManager.default.removeItem(at: gone)
        let store = ImportedFilesStore(directory: s.imported, drafts: s.drafts)
        store.remove(ImportedFile(url: gone, size: 0, added: .now))
        #expect(draftTitle(s.drafts, gone) == "Nu")
        store.remove(try #require(store.files.first { $0.name == "mu.wav" }))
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
}
