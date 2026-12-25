//
//  HiddenMixTests.swift
//  CastSnipTests
//
//  A saved edit's mix folder: found from the review file's name, and removed with the edit.
//

import Foundation
import Testing
@testable import CastSnip

@MainActor
struct HiddenMixTests {
    private let review = "review-aaaa-bbbb.json"
    private let other = "review-cccc-dddd.json"

    private func temp() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("hidden-mix-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Writes a small file at `url`, creating the folders above it.
    @discardableResult
    private func write(_ url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("mix".utf8).write(to: url)
        return url
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func mixURL(_ review: String, in root: URL) -> URL {
        HiddenMix.folder(forReview: review, in: root).appendingPathComponent("run-1/episode-mix.wav")
    }

    private func draftStore(in root: URL) throws -> EditDrafts {
        let store = EditDrafts(folder: root.appendingPathComponent("Drafts", isDirectory: true),
                               importedDirectory: root.appendingPathComponent("Imported", isDirectory: true))
        try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
        return store
    }

    private func writeDraft(for mix: URL, in store: EditDrafts) throws -> URL {
        let draft = EditDraft(podcast: Podcast(), file: try store.identity(of: mix))
        let url = store.draftURL(for: mix)
        try JSONEncoder().encode(draft).write(to: url)
        return url
    }

    @Test func folderAndReviewRoundTrip() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = HiddenMix.folder(forReview: review, in: root)
        #expect(folder.lastPathComponent == "review-aaaa-bbbb")
        #expect(folder.deletingLastPathComponent().path == root.path)
        // a name already without .json gives the same folder, and another extension is kept
        #expect(HiddenMix.folder(forReview: "review-aaaa-bbbb", in: root).path == folder.path)
        #expect(HiddenMix.folder(forReview: "review-a.mp3-b.mp3", in: root).lastPathComponent == "review-a.mp3-b.mp3")
        // the root is on disk and the mix is not yet
        let mix = mixURL(review, in: root)
        #expect(HiddenMix.review(forMix: mix, in: root) == review)
        try write(mix)
        #expect(HiddenMix.review(forMix: mix, in: root) == review)
        // a path with `..` in it is read as the file it names
        #expect(HiddenMix.review(forMix: folder.appendingPathComponent("run-1/sub/../episode-mix.wav"), in: root) == review)
        // a root that is not on disk at all
        let nowhere = URL(fileURLWithPath: "/nowhere/Mixes", isDirectory: true)
        #expect(HiddenMix.review(forMix: mixURL(other, in: nowhere), in: nowhere) == other)
    }

    @Test func theRootDefaultsToTheMixCache() {
        let folder = HiddenMix.folder(forReview: review)
        #expect(folder.deletingLastPathComponent().path == MixCache.directory.path)
        #expect(HiddenMix.review(forMix: folder.appendingPathComponent("run-1/episode-mix.wav")) == review)
    }

    @Test func aFileOutsideAReviewRunFolderHasNoReview() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let elsewhere = try temp()
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        // directly in the root
        #expect(HiddenMix.review(forMix: root.appendingPathComponent("episode-mix.wav"), in: root) == nil)
        // outside the root, even in a folder named like a review
        #expect(HiddenMix.review(forMix: mixURL(review, in: elsewhere), in: root) == nil)
        // in a review folder but not in a run folder, or one level deeper
        let folder = HiddenMix.folder(forReview: review, in: root)
        #expect(HiddenMix.review(forMix: folder.appendingPathComponent("episode-mix.wav"), in: root) == nil)
        #expect(HiddenMix.review(forMix: folder.appendingPathComponent("run-1/deeper/episode-mix.wav"), in: root) == nil)
        // a folder that is not a saved edit's
        #expect(HiddenMix.review(forMix: root.appendingPathComponent("episode-mix/run-1/episode-mix.wav"), in: root) == nil)
    }

    @Test func removeDeletesOnlyItsOwnFolder() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let own = try write(mixURL(review, in: root))
        try write(own.deletingLastPathComponent().appendingPathComponent("episode-mix.chapters.json"))
        let sibling = try write(mixURL(other, in: root))
        let loose = try write(root.appendingPathComponent("loose.wav"))

        #expect(HiddenMix.remove(forReview: review, in: root, drafts: nil).isEmpty)
        #expect(!exists(HiddenMix.folder(forReview: review, in: root)))
        #expect(exists(sibling))
        #expect(exists(loose))
        // nothing left to remove
        #expect(HiddenMix.remove(forReview: review, in: root, drafts: nil).isEmpty)
        #expect(exists(sibling))
    }

    @Test func removeIgnoresANameThatIsNotAReview() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let own = try write(mixURL(review, in: root))
        let plain = try write(root.appendingPathComponent("episode-mix/run-1/episode-mix.wav"))
        let loose = try write(root.appendingPathComponent("loose.wav"))

        HiddenMix.remove(forReview: "episode-mix.json", in: root, drafts: nil)
        // an empty name would be the root itself
        HiddenMix.remove(forReview: "", in: root, drafts: nil)
        // a name with a path in it would reach another folder through the review's own
        HiddenMix.remove(forReview: "review-aaaa-bbbb/../episode-mix.json", in: root, drafts: nil)
        #expect(exists(own))
        #expect(exists(plain))
        #expect(exists(loose))
    }

    @Test func removeIgnoresASymlinkToAnotherReview() throws {
        let root = try temp()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let store = try draftStore(in: root)
        let sibling = try write(mixURL(other, in: root))
        let siblingDraft = try write(store.draftURL(for: sibling))
        let link = HiddenMix.folder(forReview: review, in: root)
        try fm.createSymbolicLink(at: link, withDestinationURL: HiddenMix.folder(forReview: other, in: root))

        #expect(HiddenMix.remove(forReview: review, in: root, drafts: store).isEmpty)
        #expect(try fm.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType == .typeSymbolicLink)
        #expect(exists(sibling))
        #expect(exists(siblingDraft))
    }

    @Test func removeIgnoresARegularFileAtTheReviewPath() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = HiddenMix.folder(forReview: review, in: root)
        let file = try write(URL(fileURLWithPath: folder.path, isDirectory: false))

        #expect(HiddenMix.remove(forReview: review, in: root, drafts: nil).isEmpty)
        #expect(exists(file))
    }

    @Test func removeDeletesTheDraftsOfItsMixes() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let mixes = root.appendingPathComponent("Mixes", isDirectory: true)
        let store = try draftStore(in: root)
        let own = try write(mixURL(review, in: mixes))
        let sidecar = try write(own.deletingLastPathComponent().appendingPathComponent("episode-mix.chapters.json"))
        let sibling = try write(mixURL(other, in: mixes))
        // a draft as earlier versions kept it: one file named for the audio file
        let ownDraft = try writeDraft(for: own, in: store)
        let sidecarDraft = try write(store.draftURL(for: sidecar))
        let siblingDraft = try write(store.draftURL(for: sibling))

        #expect(HiddenMix.remove(forReview: review, in: mixes, drafts: store).isEmpty)
        #expect(!exists(ownDraft))
        #expect(exists(sidecarDraft), "only a .wav has a draft to delete")
        #expect(exists(siblingDraft))
    }

    @Test func removingAMixPreservesItsDamagedDraft() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try draftStore(in: root)
        let mix = try write(mixURL(review, in: root))
        let draft = try write(store.draftURL(for: mix))
        let bytes = try Data(contentsOf: draft)
        try #require(exists(mix) && exists(draft))
        try #require((try? JSONDecoder().decode(EditDraft.self, from: bytes)) == nil)
        let failures = HiddenMix.remove(forReview: review, in: root, drafts: store)
        #expect(failures.count == 1)
        #expect(!exists(mix))
        #expect(try Data(contentsOf: draft) == bytes)
    }

    @Test func removingAReplacementMixPreservesItsOriginalTextDraft() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try draftStore(in: root)
        let mix = try write(mixURL(review, in: root))
        let identity = try store.identity(of: mix)
        let draft = try writeDraft(for: mix, in: store)
        let bytes = try Data(contentsOf: draft)
        try Data("longer replacement".utf8).write(to: mix)
        let replacement = try store.identity(of: mix)
        try #require(replacement.path == identity.path && replacement.size != identity.size)
        try #require(try JSONDecoder().decode(EditDraft.self, from: bytes).file == identity)
        let failures = HiddenMix.remove(forReview: review, in: root, drafts: store)
        let failure = try #require(failures.first as? EditDrafts.ResolutionError)
        #expect(!failure.canRetry)
        #expect(!exists(mix))
        #expect(try Data(contentsOf: draft) == bytes)
    }

    @Test func removeDeletesTheMixDraftInsideAWAVNamedDirectory() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try draftStore(in: root)
        let folder = HiddenMix.folder(forReview: review, in: root)
        let run = folder.appendingPathComponent("take.wav", isDirectory: true)
        let mix = try write(run.appendingPathComponent("mix.wav"))
        let mixDraft = try writeDraft(for: mix, in: store)
        let directoryDraft = try write(store.draftURL(for: run))

        #expect(HiddenMix.remove(forReview: review, in: root, drafts: store).isEmpty)
        #expect(!exists(folder))
        #expect(!exists(mixDraft))
        #expect(exists(directoryDraft))
    }

    @Test func removeReportsAnImmutableMixAndCanRetry() throws {
        let root = try temp()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let store = try draftStore(in: root)
        let mix = try write(mixURL(review, in: root))
        let draft = try writeDraft(for: mix, in: store)
        try fm.setAttributes([.immutable: true], ofItemAtPath: mix.path)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: mix.path) }

        let failures = HiddenMix.remove(forReview: review, in: root, drafts: store)
        #expect(failures.count == 1)
        #expect((failures.first as? CocoaError)?.code == .fileWriteNoPermission)
        #expect(exists(mix))
        #expect(exists(draft))

        try fm.setAttributes([.immutable: false], ofItemAtPath: mix.path)
        #expect(HiddenMix.remove(forReview: review, in: root, drafts: store).isEmpty)
        #expect(!exists(HiddenMix.folder(forReview: review, in: root)))
        #expect(!exists(draft))
    }

    @Test func removeReportsAReviewFolderThatCannotBeDeleted() throws {
        let root = try temp()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let folder = HiddenMix.folder(forReview: review, in: root)
        let sidecar = try write(folder.appendingPathComponent("chapters.json"))
        try fm.setAttributes([.immutable: true], ofItemAtPath: sidecar.path)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: sidecar.path) }

        let failures = HiddenMix.remove(forReview: review, in: root, drafts: nil)
        #expect(failures.count == 1)
        #expect((failures.first as? CocoaError)?.code == .fileWriteNoPermission)
        #expect(exists(sidecar))

        try fm.setAttributes([.immutable: false], ofItemAtPath: sidecar.path)
        #expect(HiddenMix.remove(forReview: review, in: root, drafts: nil).isEmpty)
        #expect(!exists(folder))
    }

    @Test func aDraftThatCannotBeDeletedIsReturned() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let mixes = root.appendingPathComponent("Mixes", isDirectory: true)
        let store = try draftStore(in: root)
        let own = try write(mixURL(review, in: mixes))
        let draft = try writeDraft(for: own, in: store)
        store.removeDraft = { _ in throw CocoaError(.fileWriteNoPermission) }

        let failures = HiddenMix.remove(forReview: review, in: mixes, drafts: store)
        #expect(failures.count == 1)
        let failure = try #require(failures.first as? EditDrafts.ResolutionError)
        #expect(failure.errorDescription?.contains("episode-mix.wav") == true)
        #expect(exists(draft))
        #expect(!exists(HiddenMix.folder(forReview: review, in: mixes)), "the mix is still removed")
    }
}
