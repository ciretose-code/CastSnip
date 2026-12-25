import AutoEditKit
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

/// Hidden mixes and the multitrack editor's export actions on iPad.
@MainActor
struct PadMultitrackExportTests {
    private let review = "review-aaaa-bbbb.json"
    private let other = "review-cccc-dddd.json"
    private let fm = FileManager.default

    @MainActor
    private struct Fixture {
        let suite: String
        let defaults: UserDefaults
        let root: URL
        let mixes: URL
        let imported: URL
        let drafts: EditDrafts

        init() throws {
            suite = "PadMultitrackExportTests-\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suite)!
            root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
            mixes = root.appendingPathComponent("Mixes", isDirectory: true)
            imported = root.appendingPathComponent("Imported", isDirectory: true)
            let folder = root.appendingPathComponent("Drafts", isDirectory: true)
            for dir in [mixes, imported, folder] {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            drafts = EditDrafts(folder: folder, importedDirectory: imported, defaults: defaults)
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        func completed(_ review: String, at seconds: TimeInterval, in root: URL? = nil) throws -> URL {
            let mix = try HiddenMix.newURL(named: "episode", review: review, in: root ?? mixes)
            try AutoEditSession.writeWAV([Float](repeating: 0.25, count: 800), rate: 8000, to: mix)
            let sidecar = ChapterSidecar(cues: [ChapterCue(frame: 0, title: "Start")], sampleRate: 8000)
            try sidecar.write(to: ChapterSidecar.url(forMix: mix))
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)],
                                                  ofItemAtPath: mix.deletingLastPathComponent().path)
            return mix
        }
    }

    private func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }

    @discardableResult
    private func write(_ url: URL) throws -> URL {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(url.lastPathComponent.utf8).write(to: url)
        return url
    }

    private func snapshot(_ root: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        for path in try fm.subpathsOfDirectory(atPath: root.path) {
            let file = root.appendingPathComponent(path)
            if try fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType == .typeRegular {
                files[path] = try Data(contentsOf: file)
            }
        }
        return files
    }

    private func savedEdit(updated: TimeInterval, changed: TimeInterval?) throws -> MultitrackEditorModel.SavedEdit {
        let sources = try ["a", "b"].map { track in
            try JSONDecoder().decode(SourceInfo.self, from: Data(
                #"{"path":"/x/\#(track).wav","sha256":"\#(track)","sampleRate":48000,"frames":48000}"#.utf8))
        }
        var log = ReviewLog(plan: EditPlan(sources: sources, settings: AutoEditSettings(), totalFrames: 48000),
                            app: "CastSnip", exported: false, now: Date(timeIntervalSince1970: updated))
        log.changed = changed.map { Date(timeIntervalSince1970: $0) }
        return MultitrackEditorModel.SavedEdit(url: URL(fileURLWithPath: "/x/\(review)"), log: log)
    }

    @discardableResult
    private func keepDraft(for mix: URL, at seconds: TimeInterval, in f: Fixture) throws -> URL {
        let folder = f.drafts.draftFolder(for: mix)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let json = folder.appendingPathComponent(EditDrafts.draftFileName)
        let draft = EditDraft(podcast: Podcast(), file: try f.drafts.identity(of: mix))
        try JSONEncoder().encode(draft).write(to: json)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: json.path)
        return json
    }

    @Test func metadataNewerThanTheLastEditChange() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let saved = try savedEdit(updated: 3000, changed: 1000)
        let mix = try f.completed(review, at: 1500)
        try keepDraft(for: mix, at: 2000, in: f)
        try #require(f.drafts.keptDate(for: mix) == Date(timeIntervalSince1970: 2000))
        let target = PadNavigation.continueTarget(for: saved, drafts: f.drafts, mixes: f.mixes)
        #expect(target.opensMetadata)
        #expect(target.mix == mix)
    }

    @Test(arguments: [3000.0, 2000.0])
    func multitrackChangedAtOrAfterTheDraft(changed: TimeInterval) throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let saved = try savedEdit(updated: 3000, changed: changed)
        let mix = try f.completed(review, at: 1500)
        try keepDraft(for: mix, at: 2000, in: f)
        try #require(f.drafts.keptDate(for: mix) == Date(timeIntervalSince1970: 2000))
        let target = PadNavigation.continueTarget(for: saved, drafts: f.drafts, mixes: f.mixes)
        #expect(!target.opensMetadata)
        #expect(target.mix == mix)
    }

    @Test func olderReviewUsesItsUpdatedDate() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let mix = try f.completed(review, at: 1500)
        try keepDraft(for: mix, at: 2000, in: f)
        var saved = try savedEdit(updated: 1000, changed: nil)
        try #require(saved.log.changed == nil)
        let first = PadNavigation.continueTarget(for: saved, drafts: f.drafts, mixes: f.mixes)
        #expect(first == .init(mix: mix, opensMetadata: true, hasKeptDraft: true))
        saved.log.updated = Date(timeIntervalSince1970: 3000)
        let second = PadNavigation.continueTarget(for: saved, drafts: f.drafts, mixes: f.mixes)
        #expect(second == .init(mix: mix, hasKeptDraft: true))
    }

    @Test func onlyTheLatestMixIsConsideredForContinue() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let saved = try savedEdit(updated: 1000, changed: 1000)
        let older = try f.completed(review, at: 1200)
        try keepDraft(for: older, at: 1300, in: f)
        try #require(PadNavigation.continueTarget(for: saved, drafts: f.drafts, mixes: f.mixes) == .init(mix: older, opensMetadata: true, hasKeptDraft: true))
        let newer = try f.completed(review, at: 1500)
        try #require(HiddenMix.latest(forReview: review, in: f.mixes) == newer)
        try #require(HiddenMix.isComplete(newer, review: review, in: f.mixes))
        try #require(f.drafts.stored(for: newer) == .none)
        #expect(PadNavigation.continueTarget(for: saved, drafts: f.drafts, mixes: f.mixes) == .init(mix: newer))
    }

    @Test func continueWithoutADraftOffersMetadataManually() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let saved = try savedEdit(updated: 1000, changed: 1000)
        let mix = try f.completed(review, at: 1500)
        try #require(HiddenMix.isComplete(mix, review: review, in: f.mixes))
        try #require(f.drafts.stored(for: mix) == .none)
        #expect(PadNavigation.continueTarget(for: saved, drafts: f.drafts, mixes: f.mixes) == .init(mix: mix))
    }

    @Test(arguments: ["text only", "legacy folder", "newer text", "superseded text", "ambiguous"])
    func continueUsesTheSameDraftAsOpeningTheMix(format: String) throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let drafts = EditDrafts(folder: f.drafts.folder, importedDirectory: f.imported,
                                paths: ContainerPaths(home: f.root.resolvingSymlinksInPath().path))
        let saved = try savedEdit(updated: 1500, changed: 1500)
        let mix = try f.completed(review, at: 1000)
        var draft = EditDraft(podcast: Podcast(), file: try drafts.identity(of: mix))
        try #require(draft.file.path.hasPrefix("container:/"))
        let text = drafts.draftURL(for: mix)
        let folder = drafts.draftFolder(for: mix)
        let winnerDate: TimeInterval
        let winnerTitle: String
        if format == "legacy folder" {
            draft.file.path = "/private/var/mobile/Containers/Data/Application/\(UUID().uuidString)/" +
                String(draft.file.path.dropFirst("container:/".count))
            let legacy = drafts.folder.appendingPathComponent(EditDrafts.digest(of: Data(draft.file.path.utf8)) + ".draft")
            try #require(legacy != folder)
            try fm.createDirectory(at: legacy, withIntermediateDirectories: true)
            let json = legacy.appendingPathComponent(EditDrafts.draftFileName)
            draft.title = "Legacy"
            try JSONEncoder().encode(draft).write(to: json)
            let date = Date(timeIntervalSince1970: 2000)
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: json.path)
            try #require(try fm.attributesOfItem(atPath: json.path)[.modificationDate] as? Date == date)
            try #require(!exists(folder) && !exists(text))
            winnerDate = 2000
            winnerTitle = "Legacy"
        } else {
            draft.title = "Text"
            let bytes = try JSONEncoder().encode(draft)
            try bytes.write(to: text)
            let textDate = Date(timeIntervalSince1970: 2000)
            try fm.setAttributes([.modificationDate: textDate], ofItemAtPath: text.path)
            try #require(try fm.attributesOfItem(atPath: text.path)[.modificationDate] as? Date == textDate)
            if format != "text only" {
                draft.title = "Folder"
                let destination: URL
                if format == "superseded text" {
                    draft.supersededTextDigest = EditDrafts.digest(of: bytes)
                    draft.file.path = "/private/var/mobile/Containers/Data/Application/\(UUID().uuidString)/" +
                        String(draft.file.path.dropFirst("container:/".count))
                    destination = drafts.folder.appendingPathComponent(EditDrafts.digest(of: Data(draft.file.path.utf8)) + ".draft")
                    try #require(destination != folder)
                } else {
                    destination = folder
                }
                try fm.createDirectory(at: destination, withIntermediateDirectories: true)
                let json = destination.appendingPathComponent(EditDrafts.draftFileName)
                try JSONEncoder().encode(draft).write(to: json)
                let date = Date(timeIntervalSince1970: format == "ambiguous" ? 2000 : 1000)
                try fm.setAttributes([.modificationDate: date], ofItemAtPath: json.path)
                try #require(try fm.attributesOfItem(atPath: json.path)[.modificationDate] as? Date == date)
            } else {
                try #require(!exists(folder))
            }
            winnerDate = format == "superseded text" ? 1000 : 2000
            winnerTitle = format == "superseded text" ? "Folder" : "Text"
        }
        try #require(HiddenMix.isComplete(mix, review: review, in: f.mixes))
        let before = try snapshot(f.root)
        try #require(before.keys.contains { $0.hasPrefix("Drafts/") })
        let target = PadNavigation.continueTarget(for: saved, drafts: drafts, mixes: f.mixes)
        #expect(try snapshot(f.root) == before)
        if format == "ambiguous" {
            #expect(target == .init())
            guard case .unreadable = drafts.stored(for: mix) else {
                Issue.record("Expected an ambiguous draft")
                return
            }
        } else {
            #expect(target == .init(mix: mix, opensMetadata: winnerDate > 1500, hasKeptDraft: true))
            #expect(drafts.keptDate(for: mix) == Date(timeIntervalSince1970: winnerDate))
            guard case .draft(let restored) = drafts.stored(for: mix) else {
                Issue.record("Expected a readable draft")
                return
            }
            #expect(restored.title == winnerTitle)
            #expect(drafts.keptDate(for: mix) == Date(timeIntervalSince1970: winnerDate))
        }
    }

    @Test func fractionalReviewChangeDateWinsAfterReload() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        var saved = try savedEdit(updated: 2000.8, changed: 2000.8)
        let mix = try f.completed(review, at: 1500)
        try keepDraft(for: mix, at: 2000.2, in: f)
        let kept = try #require(f.drafts.keptDate(for: mix))
        let changed = try #require(saved.log.changed)
        try #require(kept > Date(timeIntervalSince1970: 2000) && kept < changed)
        saved.url = f.root.appendingPathComponent(review)
        try saved.log.write(to: saved.url)
        saved.log = try ReviewLog.read(saved.url)
        #expect(saved.log.changed == changed)
        #expect(PadNavigation.continueTarget(for: saved, drafts: f.drafts, mixes: f.mixes) == .init(mix: mix, hasKeptDraft: true))
    }

    @Test func continueWithoutAMixOpensMultitrack() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let saved = try savedEdit(updated: 1000, changed: 1000)
        try fm.removeItem(at: f.mixes)
        try #require(!exists(f.mixes))
        #expect(PadNavigation.continueTarget(for: saved, drafts: f.drafts, mixes: f.mixes) == .init())
    }

    @Test(arguments: ["missing audio", "missing sidecar", "invalid audio"])
    func continueWithABrokenMixOpensMultitrack(damage: String) throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let saved = try savedEdit(updated: 1000, changed: 1000)
        let mix = try f.completed(review, at: 1500)
        try keepDraft(for: mix, at: 2000, in: f)
        try #require(PadNavigation.continueTarget(for: saved, drafts: f.drafts, mixes: f.mixes) == .init(mix: mix, opensMetadata: true, hasKeptDraft: true))
        switch damage {
        case "missing audio": try fm.removeItem(at: mix)
        case "missing sidecar": try fm.removeItem(at: ChapterSidecar.url(forMix: mix))
        default: try Data("broken audio".utf8).write(to: mix)
        }
        try #require(!HiddenMix.isComplete(mix, review: review, in: f.mixes))
        let before = try snapshot(f.root)
        #expect(PadNavigation.continueTarget(for: saved, drafts: f.drafts, mixes: f.mixes) == .init())
        #expect(try snapshot(f.root) == before)
    }

    @Test(arguments: ["invalid JSON", "missing picture", "damaged picture"])
    func continueWithAnUnreadableDraftOpensMultitrack(damage: String) throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let saved = try savedEdit(updated: 1000, changed: 1000)
        let mix = try f.completed(review, at: 1500)
        let json = try keepDraft(for: mix, at: 2000, in: f)
        var draft = try JSONDecoder().decode(EditDraft.self, from: Data(contentsOf: json))
        let picture = try #require(f.drafts.encodePicture(TestImage.solid(.red, side: 2)))
        let digest = EditDrafts.digest(of: picture)
        draft.cover = digest
        let cover = json.deletingLastPathComponent().appendingPathComponent(digest + ".png")
        try picture.write(to: cover)
        try JSONEncoder().encode(draft).write(to: json)
        try #require(PadNavigation.continueTarget(for: saved, drafts: f.drafts, mixes: f.mixes) == .init(mix: mix, opensMetadata: true, hasKeptDraft: true))
        switch damage {
        case "invalid JSON": try Data("invalid JSON".utf8).write(to: json)
        case "missing picture": try fm.removeItem(at: cover)
        default:
            let replacement = try #require(f.drafts.encodePicture(TestImage.solid(.blue, side: 2)))
            try #require(EditDrafts.digest(of: replacement) != digest)
            try replacement.write(to: cover)
        }
        let before = try snapshot(f.root)
        #expect(PadNavigation.continueTarget(for: saved, drafts: f.drafts, mixes: f.mixes) == .init())
        #expect(try snapshot(f.root) == before)
    }

    @Test func continueRowTextNamesTheDestination() throws {
        let saved = try savedEdit(updated: 1000, changed: 1000)
        let metadata = PadNavigation.ContinueTarget(opensMetadata: true, hasKeptDraft: true)
        let multitrack = PadNavigation.ContinueTarget()
        #expect(metadata.detail(saved.summary) == "Metadata · \(saved.summary)")
        #expect(multitrack.detail(saved.summary) == "Multitrack edit · \(saved.summary)")
    }

    @Test(arguments: [1000.0, 2000.0, 3000.0])
    func aDraftResolvedAfterTheRowWasDrawnOpensMultitrack(changed: TimeInterval) throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let saved = try savedEdit(updated: changed, changed: changed)
        let mix = try f.completed(review, at: 1500)
        try keepDraft(for: mix, at: 2000, in: f)
        try #require(f.drafts.keptDate(for: mix) == Date(timeIntervalSince1970: 2000))
        let shown = PadNavigation.continueTarget(for: saved, drafts: f.drafts, mixes: f.mixes)
        try #require(shown.mix == mix && shown.opensMetadata == (changed < 2000))
        func tapped(_ shown: PadNavigation.ContinueTarget, menu: Bool) -> URL? {
            PadNavigation.continueMix(for: saved, shown: shown, fromMenu: menu, drafts: f.drafts, mixes: f.mixes)
        }
        try #require(tapped(shown, menu: true) == mix)
        #expect(tapped(shown, menu: false) == (changed < 2000 ? mix : nil))

        try fm.removeItem(at: f.drafts.draftFolder(for: mix))
        try #require(f.drafts.keptDate(for: mix) == nil)
        #expect(tapped(shown, menu: false) == nil && tapped(shown, menu: true) == nil)

        // Drawn again, the menu can still open the mix.
        let redrawn = PadNavigation.continueTarget(for: saved, drafts: f.drafts, mixes: f.mixes)
        #expect(redrawn == .init(mix: mix))
        #expect(tapped(redrawn, menu: false) == nil && tapped(redrawn, menu: true) == mix)
        try fm.removeItem(at: mix)
        #expect(tapped(redrawn, menu: true) == nil)
    }

    /// Opens `mix`, edits it and keeps its draft with the given write date.
    private func keepDraft(for mix: URL, in f: Fixture, at seconds: TimeInterval, title: String) async throws {
        let file = AudioFile()
        await file.loadPodcast(from: mix, defaults: f.defaults)
        try #require(file.podcast.file != nil && file.podcast.url == mix)
        try #require(f.drafts.didLoad(file, from: mix) == .none)
        file.podcast.title = title
        file.podcast.logo = TestImage.solid(.red, side: 2)
        file.podcast.chapters = [Chapter(title: "Typed", startTime: 0)]
        file.markAsModified()
        try #require(f.drafts.keep(file, window: mix) == .written)
        let json = f.drafts.draftFolder(for: mix).appendingPathComponent(EditDrafts.draftFileName)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: json.path)
    }

    @Test func theLastKeptDraftOfTheSameEditIsCarriedOver() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let first = try f.completed(review, at: 100)
        let second = try f.completed(review, at: 200)
        let latest = try f.completed(review, at: 300)   // the latest earlier mix has no draft
        let foreign = try f.completed(other, at: 400)
        let mark = UUID()
        try ChapterSidecar(cues: [ChapterCue(frame: 0, title: "First mix", markID: mark)], sampleRate: 8000)
            .write(to: ChapterSidecar.url(forMix: first))
        // Replacing the sidecar changes the run's date.
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)],
                             ofItemAtPath: first.deletingLastPathComponent().path)
        try await keepDraft(for: second, in: f, at: 500, title: "Older draft")
        try await keepDraft(for: first, in: f, at: 600, title: "Last draft")
        try await keepDraft(for: foreign, in: f, at: 700, title: "Another edit")
        // The folder dates disagree with the dates of the JSON files inside them.
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)],
                             ofItemAtPath: f.drafts.draftFolder(for: first).path)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 200)],
                             ofItemAtPath: f.drafts.draftFolder(for: second).path)
        try #require(HiddenMix.latest(forReview: review, in: f.mixes)?.path == latest.path)
        try #require(f.drafts.stored(for: latest) == .none)
        // A changed audio timestamp does not prevent taking metadata from the draft.
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 750)], ofItemAtPath: first.path)
        guard case .draft(let kept) = f.drafts.stored(for: first) else {
            Issue.record("Expected the first mix's draft to be readable")
            return
        }
        let changedIdentity = try f.drafts.identity(of: first)
        try #require(kept.file != changedIdentity)
        let mix = try f.completed(review, at: 800)
        try #require(Set([first, second, foreign, mix].map { $0.lastPathComponent }).count == 1)
        try #require(f.drafts.stored(for: mix) == .none)

        let snapshot = try await RemixCarryOver.keptDraftSnapshot(for: mix, review: review, drafts: f.drafts, defaults: f.defaults)
        let carried = try #require(snapshot)
        #expect(carried.title == "Last draft")
        #expect(carried.logo != nil)
        #expect(carried.chapters.first?.title == "Typed")
        #expect(carried.chapters.first?.markID == mark)
        #expect(carried.chapters.first?.editorEntry?.title == "First mix")
    }

    @Test func aDraftOfAnotherEditIsNotCarriedOver() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let earlier = try f.completed(review, at: 100)
        let foreign = try f.completed(other, at: 200)
        try await keepDraft(for: foreign, in: f, at: 300, title: "Another edit")
        let mix = try f.completed(review, at: 400)
        try #require(f.drafts.stored(for: earlier) == .none)
        try #require(foreign.lastPathComponent == mix.lastPathComponent)
        let carried = try await RemixCarryOver.keptDraftSnapshot(for: mix, review: review, drafts: f.drafts, defaults: f.defaults)
        #expect(carried == nil)

        let foreignMix = try f.completed(other, at: 500)
        let foreignCarried = try await RemixCarryOver.keptDraftSnapshot(for: foreignMix, review: other, drafts: f.drafts, defaults: f.defaults)
        #expect(foreignCarried?.title == "Another edit")
    }

    @Test(arguments: [false, true])
    func anUnreadableDraftIsReportedAndLeftAlone(picture: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let older = try f.completed(review, at: 100), newer = try f.completed(review, at: 200)
        try await keepDraft(for: older, in: f, at: 300, title: "Older draft")
        try await keepDraft(for: newer, in: f, at: 400, title: "Damaged draft")
        let folder = f.drafts.draftFolder(for: newer)
        let name = picture ? try #require(fm.contentsOfDirectory(atPath: folder.path).first { $0.hasSuffix(".png") })
            : EditDrafts.draftFileName
        try Data("damaged".utf8).write(to: folder.appendingPathComponent(name))
        if !picture {
            // Rewriting the file changed its date. Keep it the newest draft.
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 400)],
                                 ofItemAtPath: folder.appendingPathComponent(name).path)
        }
        guard case .draft = f.drafts.stored(for: older), case .unreadable = f.drafts.stored(for: newer) else {
            Issue.record("Expected a readable older draft and an unreadable newer draft")
            return
        }
        let mix = try f.completed(review, at: 500)
        let before = try snapshot(f.root)
        await #expect(throws: EditDrafts.UnreadableDraft.self) {
            _ = try await RemixCarryOver.keptDraftSnapshot(for: mix, review: review, drafts: f.drafts, defaults: f.defaults)
        }
        #expect(RemixCarryOver.take(for: mix) == nil)
        #expect(try snapshot(f.root) == before)
    }

    @Test func aKeptDraftUsesTheChaptersReturnedToTheEdit() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let mix = try f.completed(review, at: 100)
        let mark = UUID()
        let sidecarURL = ChapterSidecar.url(forMix: mix)
        try ChapterSidecar(cues: [ChapterCue(frame: 0, title: "Start", markID: mark)], sampleRate: 8000)
            .write(to: sidecarURL)
        let file = AudioFile()
        await file.loadPodcast(from: mix, defaults: f.defaults)
        try #require(file.podcast.file != nil && file.podcast.url == mix)
        try #require(f.drafts.didLoad(file, from: mix) == .none)
        let chapter = Chapter(title: "Returned", startTime: 0)
        chapter.sourceIdentity = .marker(startTime: 0, occurrence: 0)
        file.podcast.chapters = [chapter]
        file.markAsModified()

        let sidecar = try ChapterSidecar.read(sidecarURL)
        var baseline = MetadataChapterBaseline(sidecar: sidecar, mp3: false)
        try #require(baseline.rows.count == 1)
        baseline.returned = true
        baseline.rows[0].title = "Returned"
        baseline.documentID = file.chapterDocumentID
        baseline.documentRevision = file.chapterDocumentRevision
        MixOrigin.store(baseline, for: mix, defaults: f.defaults)
        try #require(MixOrigin.baseline(for: mix, sidecar: sidecar, defaults: f.defaults)?.returned == true)
        try #require(f.drafts.keep(file, window: mix) == .written)
        let withoutReturn = MixMetadataSnapshot(podcast: file.podcast, previousSidecar: sidecar)
        try #require(withoutReturn.chapters.first?.reconciled == false)

        let newMix = try f.completed(review, at: 200)
        let snapshot = try await RemixCarryOver.keptDraftSnapshot(for: newMix, review: review, drafts: f.drafts, defaults: f.defaults)
        let carried = try #require(snapshot)
        #expect(carried.chapters.first?.reconciled == true)
        #expect(carried.chapters.first?.markID == mark)
    }

    @Test(arguments: [false, true])
    func aDraftUnderAnOldContainerPathIsCarriedOver(competingDraft: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let containers = f.root.resolvingSymlinksInPath().appendingPathComponent("Containers/Data/Application")
        let formerHome = containers.appendingPathComponent(UUID().uuidString)
        let currentHome = containers.appendingPathComponent(UUID().uuidString)
        let old = EditDrafts(folder: f.drafts.folder, importedDirectory: f.imported, paths: ContainerPaths(home: nil))
        let beforeMove = try f.completed(review, at: 100, in: formerHome.appendingPathComponent("Mixes"))
        let podcast = Podcast()
        podcast.title = "Legacy draft"
        let draft = EditDraft(podcast: podcast, file: try old.identity(of: beforeMove))
        let legacy = old.draftURL(for: beforeMove)
        let bytes = try JSONEncoder().encode(draft)
        try bytes.write(to: legacy)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 400)], ofItemAtPath: legacy.path)
        try fm.moveItem(at: formerHome, to: currentHome)
        let paths = ContainerPaths(home: currentHome.path)
        let earlier = URL(fileURLWithPath: paths.resolve(draft.file.path))
        let current = EditDrafts(folder: f.drafts.folder, importedDirectory: f.imported, paths: paths)
        try #require(!exists(beforeMove) && exists(earlier))
        try #require(paths.stored(draft.file.path) == current.key(for: earlier))
        try #require(legacy != current.draftURL(for: earlier))
        try #require(exists(legacy) && !exists(current.draftURL(for: earlier)))
        if competingDraft {
            podcast.title = "Older current draft"
            let competing = EditDraft(podcast: podcast, file: try current.identity(of: earlier))
            let text = current.draftURL(for: earlier)
            try JSONEncoder().encode(competing).write(to: text)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 300)], ofItemAtPath: text.path)
        }
        // Another earlier mix makes legacy discovery span more than one relative key.
        let mixes = currentHome.appendingPathComponent("Mixes")
        let otherMix = try f.completed(review, at: 200, in: mixes)
        try #require(current.key(for: otherMix).hasPrefix("container:/"))
        let mix = try f.completed(review, at: 500, in: mixes)
        try #require(try Set(HiddenMix.others(than: mix, review: review)) == Set([earlier, otherMix]))
        let before = try snapshot(f.drafts.folder)
        let threads = Mutex([Bool]())
        let checkExists = current.draftExists
        current.draftExists = { item in
            threads.withLock { $0.append(Thread.isMainThread) }
            return try checkExists(item)
        }
        try #require(Thread.isMainThread)
        let carried = try await RemixCarryOver.keptDraftSnapshot(for: mix, review: review, drafts: current, defaults: f.defaults)
        #expect(carried?.title == "Legacy draft")
        #expect(try Data(contentsOf: legacy) == bytes)
        #expect(try snapshot(f.drafts.folder) == before)
        let reads = threads.withLock { $0 }
        try #require(!reads.isEmpty)
        #expect(reads.allSatisfy { !$0 })
    }

    @Test(arguments: [false, true])
    func onlyEligibleDraftDatesDetermineWhichMixWins(superseded: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let first = try f.completed(review, at: 10)
        let second = try f.completed(review, at: 20)
        try await keepDraft(for: first, in: f, at: 100, title: "Older checkpoint")
        try await keepDraft(for: second, in: f, at: 200, title: "Newer checkpoint")
        let json = f.drafts.draftFolder(for: first).appendingPathComponent(EditDrafts.draftFileName)
        var checkpoint = try JSONDecoder().decode(EditDraft.self, from: Data(contentsOf: json))
        let podcast = Podcast()
        podcast.title = "Future-dated text"
        let text = f.drafts.draftURL(for: first)
        let bytes = try JSONEncoder().encode(EditDraft(podcast: podcast, file: checkpoint.file))
        try bytes.write(to: text)
        checkpoint.supersededTextDigest = superseded ? EditDrafts.digest(of: bytes) : nil
        try JSONEncoder().encode(checkpoint).write(to: json)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: json.path)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 300)], ofItemAtPath: text.path)
        let readCheckpoint = try JSONDecoder().decode(EditDraft.self, from: Data(contentsOf: json))
        try #require((readCheckpoint.supersededTextDigest == EditDrafts.digest(of: bytes)) == superseded)
        let secondJSON = f.drafts.draftFolder(for: second).appendingPathComponent(EditDrafts.draftFileName)
        let dates = try [json, secondJSON, text].map { file in
            try #require(fm.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        }
        try #require(dates == [100.0, 200.0, 300.0].map { Date(timeIntervalSince1970: $0) })
        let mix = try f.completed(review, at: 40)
        let before = try snapshot(f.drafts.folder)
        let carried = try await RemixCarryOver.keptDraftSnapshot(for: mix, review: review, drafts: f.drafts, defaults: f.defaults)
        #expect(carried?.title == (superseded ? "Newer checkpoint" : "Future-dated text"))
        #expect(try snapshot(f.drafts.folder) == before)
    }

    @Test func aMissingSidecarOnTheNewestDraftedMixBlocksCarryOver() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let older = try f.completed(review, at: 100), newer = try f.completed(review, at: 200)
        try await keepDraft(for: older, in: f, at: 300, title: "Older draft")
        try await keepDraft(for: newer, in: f, at: 400, title: "Newer draft")
        let mix = try f.completed(review, at: 500)
        let intact = try await RemixCarryOver.keptDraftSnapshot(for: mix, review: review, drafts: f.drafts, defaults: f.defaults)
        try #require(intact?.title == "Newer draft")

        try fm.removeItem(at: ChapterSidecar.url(forMix: newer))
        #expect(try Set(HiddenMix.others(than: mix, review: review)) == Set([older, newer]))
        let before = try snapshot(f.root)
        await #expect(throws: (any Error).self) {
            _ = try await RemixCarryOver.keptDraftSnapshot(for: mix, review: review, drafts: f.drafts, defaults: f.defaults)
        }
        #expect(try snapshot(f.root) == before)
    }

    @Test func aDamagedEarlierSidecarBlocksCarryOver() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let earlier = try f.completed(review, at: 100)
        let mark = UUID()
        let sidecar = ChapterSidecar.url(forMix: earlier)
        try ChapterSidecar(cues: [ChapterCue(frame: 0, title: "Original", markID: mark)], sampleRate: 8000).write(to: sidecar)
        try await keepDraft(for: earlier, in: f, at: 200, title: "Kept metadata")
        let mix = try f.completed(review, at: 300)
        let intact = try await RemixCarryOver.keptDraftSnapshot(for: mix, review: review, drafts: f.drafts, defaults: f.defaults)
        try #require(intact?.chapters.first?.markID == mark && intact?.chapters.first?.title == "Typed")
        try Data("{".utf8).write(to: sidecar)
        try #require(try HiddenMix.others(than: mix, review: review).contains(earlier))
        #expect(throws: (any Error).self) { _ = try ChapterSidecar.read(sidecar) }
        let before = try snapshot(f.root)
        await #expect(throws: (any Error).self) {
            _ = try await RemixCarryOver.keptDraftSnapshot(for: mix, review: review, drafts: f.drafts, defaults: f.defaults)
        }
        #expect(try snapshot(f.root) == before)
    }

    @Test func mixFileNameIsOneSafeComponent() {
        #expect(HiddenMix.fileName("episode") == "episode")
        #expect(HiddenMix.fileName("a/b:c") == "a-b-c")
        #expect(HiddenMix.fileName("a/\u{301}b:\u{301}c") == "a-\u{301}b-\u{301}c")
        #expect(HiddenMix.fileName(".episode") == "episode")
        #expect(HiddenMix.fileName("...Épisode 2.1 東京") == "Épisode 2.1 東京")
        for name in ["..", ".", ""] {
            #expect(HiddenMix.fileName(name) == "mix")
        }
    }

    @Test func eachMixGetsAFreshRunFolder() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let first = try HiddenMix.newURL(named: ".a/b:c", review: review, in: f.mixes)
        let second = try HiddenMix.newURL(named: ".a/b:c", review: review, in: f.mixes)
        #expect(first.deletingLastPathComponent() != second.deletingLastPathComponent())
        for mix in [first, second] {
            let run = mix.deletingLastPathComponent()
            #expect(UUID(uuidString: run.lastPathComponent) != nil)
            #expect(run.deletingLastPathComponent().path == HiddenMix.folder(forReview: review, in: f.mixes).path)
            #expect(try fm.attributesOfItem(atPath: run.path)[.type] as? FileAttributeType == .typeDirectory)
            #expect(mix.lastPathComponent == "a-b-c.wav")
            #expect(!exists(mix))
        }
    }

    @Test func latestUsesTheNewestCompletedRun() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let newer = try f.completed(review, at: 200)
        let older = try f.completed(review, at: 100)
        let incomplete = try HiddenMix.newURL(named: "episode", review: review, in: f.mixes)
        try write(incomplete)
        try write(ChapterSidecar.transcriptURL(forMix: incomplete))
        let run = incomplete.deletingLastPathComponent()
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 300)], ofItemAtPath: run.path)
        #expect(HiddenMix.latest(forReview: review, in: f.mixes)?.path == newer.path)
        try ChapterSidecar(cues: [], sampleRate: 8000).write(to: run.appendingPathComponent("other.chapters.json"))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 300)], ofItemAtPath: run.path)
        _ = try f.completed(other, at: 400)
        let empty = "review-empty.json"
        try fm.createDirectory(at: HiddenMix.folder(forReview: empty, in: f.mixes), withIntermediateDirectories: true)
        #expect(HiddenMix.latest(forReview: empty, in: f.mixes) == nil)
        #expect(HiddenMix.latest(forReview: review, in: f.mixes)?.path == newer.path)

        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 200)],
                             ofItemAtPath: older.deletingLastPathComponent().path)
        let expected = max(older.deletingLastPathComponent().lastPathComponent, newer.deletingLastPathComponent().lastPathComponent)
        #expect(HiddenMix.latest(forReview: review, in: f.mixes)?.deletingLastPathComponent().lastPathComponent == expected)
        #expect(exists(incomplete))
    }

    @Test func onlyTheRequestedAudioAndReadableSidecarCanBeHandedOff() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let mix = try f.completed(review, at: 100)
        #expect(HiddenMix.isComplete(mix, review: review, in: f.mixes))
        #expect(!HiddenMix.isComplete(mix, review: other, in: f.mixes))
        #expect(!HiddenMix.isComplete(mix, review: review, in: f.imported))

        let chapters = ChapterSidecar.url(forMix: mix)
        try fm.moveItem(at: chapters, to: mix.deletingLastPathComponent().appendingPathComponent("other.chapters.json"))
        #expect(!HiddenMix.isComplete(mix, review: review, in: f.mixes))
        try Data("{}".utf8).write(to: chapters)
        #expect(!HiddenMix.isComplete(mix, review: review, in: f.mixes))

        let second = try f.completed(review, at: 200)
        try Data("broken audio".utf8).write(to: second)
        #expect(!HiddenMix.isComplete(second, review: review, in: f.mixes))
        try fm.removeItem(at: second)
        #expect(!HiddenMix.isComplete(second, review: review, in: f.mixes))
        try fm.createSymbolicLink(at: second, withDestinationURL: mix)
        #expect(!HiddenMix.isComplete(second, review: review, in: f.mixes))
    }

    @Test func mixLookupAndHandoffDoNotFollowSymbolicLinks() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let sibling = try f.completed(other, at: 100)
        let draft = try write(f.drafts.draftURL(for: sibling))
        let newer = try f.completed(other, at: 200)
        let owner = HiddenMix.folder(forReview: review, in: f.mixes)
        let target = HiddenMix.folder(forReview: other, in: f.mixes)
        try fm.createSymbolicLink(at: owner, withDestinationURL: target)
        #expect(throws: (any Error).self) { try HiddenMix.newURL(named: "mix", review: review, in: f.mixes) }
        #expect(HiddenMix.latest(forReview: review, in: f.mixes) == nil)
        let alias = owner.appendingPathComponent(newer.deletingLastPathComponent().lastPathComponent)
            .appendingPathComponent(newer.lastPathComponent)
        #expect(!HiddenMix.isComplete(alias, review: review, in: f.mixes))
        #expect(exists(sibling))
        #expect(exists(draft))
        try fm.removeItem(at: owner)
        try write(URL(fileURLWithPath: owner.path, isDirectory: false))
        #expect(throws: (any Error).self) { try HiddenMix.newURL(named: "mix", review: review, in: f.mixes) }
        try fm.removeItem(atPath: owner.path)

        let current = try f.completed(review, at: 100)
        let link = owner.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: sibling.deletingLastPathComponent())
        let linkedMix = link.appendingPathComponent(sibling.lastPathComponent)
        #expect(!HiddenMix.isComplete(linkedMix, review: review, in: f.mixes))
        let incomplete = try HiddenMix.newURL(named: "new", review: review, in: f.mixes)
        try fm.copyItem(at: current, to: incomplete)
        try fm.createSymbolicLink(at: ChapterSidecar.url(forMix: incomplete),
                                  withDestinationURL: ChapterSidecar.url(forMix: sibling))
        #expect(HiddenMix.latest(forReview: review, in: f.mixes)?.path == current.path)
        #expect(!HiddenMix.isComplete(incomplete, review: review, in: f.mixes))
        #expect(exists(current))
        #expect(try fm.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType == .typeSymbolicLink)
        for invalid in ["plain.json", "review-aaaa-bbbb/../review-cccc-dddd.json", "review-x/../../outside.json"] {
            #expect(throws: (any Error).self) { try HiddenMix.newURL(named: "mix", review: invalid, in: f.mixes) }
            #expect(HiddenMix.latest(forReview: invalid, in: f.mixes) == nil)
            #expect(!HiddenMix.isComplete(current, review: invalid, in: f.mixes))
        }
        #expect(!exists(f.root.appendingPathComponent("outside")))
        #expect(exists(sibling))
        #expect(exists(ChapterSidecar.url(forMix: sibling)))
        #expect(exists(draft))
    }

    #if os(iOS)
    @Test func launchRetainsIncompleteHiddenRuns() throws {
        let review = "review-\(UUID().uuidString).json"
        let owner = HiddenMix.folder(forReview: review)
        try #require(!exists(owner))
        defer { try? fm.removeItem(at: owner) }
        let mix = try write(HiddenMix.newURL(named: "unfinished", review: review))
        try write(ChapterSidecar.transcriptURL(forMix: mix))
        let before = try snapshot(owner)
        _ = CastSnipApp()
        #expect(try snapshot(owner) == before)
    }
    #endif

    @Test func aLinkedRootAndItsTargetGiveTheSameAnswers() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        // One folder spelled two ways, as /var/… and /private/var/… are.
        let real = f.root.appendingPathComponent("Real", isDirectory: true)
        try fm.createDirectory(at: real.appendingPathComponent("Mixes"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: f.root.appendingPathComponent("Link"), withDestinationURL: real)
        let linked = f.root.appendingPathComponent("Link/Mixes", isDirectory: true)
        let direct = real.appendingPathComponent("Mixes", isDirectory: true)
        func spelled(_ mix: URL, in root: URL) -> URL {
            HiddenMix.folder(forReview: review, in: root)
                .appendingPathComponent(mix.deletingLastPathComponent().lastPathComponent)
                .appendingPathComponent(mix.lastPathComponent)
        }
        let current = try f.completed(review, at: 200, in: linked)
        #expect(HiddenMix.latest(forReview: review, in: linked)?.path == current.path)
        #expect(HiddenMix.latest(forReview: review, in: direct)?.path == spelled(current, in: direct).path)
        for root in [linked, direct] {
            #expect(HiddenMix.review(forMix: current, in: root) == review)
            #expect(HiddenMix.review(forMix: spelled(current, in: direct), in: root) == review)
            #expect(HiddenMix.isComplete(current, review: review, in: root))
            #expect(HiddenMix.isComplete(spelled(current, in: direct), review: review, in: root))
        }
    }

    @Test func hiddenMixOriginFallsBackToItsReview() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let path = "\(UUID().uuidString)/episode.wav"
        let hidden = HiddenMix.folder(forReview: review).appendingPathComponent(path)
        let outside = HiddenMix.folder(forReview: review, in: f.mixes).appendingPathComponent(path)
        #expect(MixOrigin.review(for: hidden, defaults: f.defaults) == review)
        #expect(MixOrigin.review(for: outside, defaults: f.defaults) == nil)
        MixOrigin.record(file: hidden, review: other, defaults: f.defaults)
        #expect(MixOrigin.review(for: hidden, defaults: f.defaults) == other)
    }

    @Test func macRootMixRequiresATableEntry() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let mix = MixCache.directory.appendingPathComponent("episode.wav")
        #expect(MixOrigin.review(for: mix, defaults: f.defaults) == nil)
        MixOrigin.record(file: mix, review: review, defaults: f.defaults)
        #expect(MixOrigin.review(for: mix, defaults: f.defaults) == review)
        f.defaults.removePersistentDomain(forName: f.suite)
        #expect(MixOrigin.review(for: mix, defaults: f.defaults) == nil)
    }

    private func waitReady(_ model: MultitrackEditorModel) async throws {
        for _ in 0..<300 where model.status != .ready {
            if case .failed(let message) = model.status {
                Issue.record("Editor failed: \(message)")
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
    }

    private func emptyModel(_ f: Fixture) -> MultitrackEditorModel {
        let settings = AutoEditSettingsStore(defaults: f.defaults)
        settings.tightenOnExport = false
        let model = MultitrackEditorModel(settings: settings)
        model.reviewsFolder = f.root.appendingPathComponent("Reviews", isDirectory: true)
        model.savesReviews = false
        model.playsAudio = false
        model.transcribesInBackground = false
        return model
    }

    private func loadedModel(_ f: Fixture, frequency: Double) async throws -> MultitrackEditorModel {
        let rate = 8000.0
        let first = f.imported.appendingPathComponent("host.wav")
        let second = f.imported.appendingPathComponent("guest.wav")
        let tone = (0..<48_000).map { Float(0.2 * sin(2 * Double.pi * frequency * Double($0) / rate)) }
        try AutoEditSession.writeWAV(tone, rate: rate, to: first)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: second)
        let model = emptyModel(f)
        model.importTracks([first, second], restore: false)
        try await waitReady(model)
        model.playhead = 2
        model.addChapterAtPlayhead()
        let id = try #require(model.chapters.first?.id)
        model.renameChapter(id, to: "The story")
        model.setChapterURL(id, to: "https://example.org/story")
        return model
    }

    @Test(.timeLimit(.minutes(1))) func renderLeavesImportedAndOtherFoldersUntouched() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let model = try await loadedModel(f, frequency: 210)
        let review = try #require(model.reviewFileName)
        let id = try #require(model.chapters.first?.id)
        try write(f.imported.appendingPathComponent("Archive/notes.txt"))
        let before = try snapshot(f.imported)
        var opened: URL?
        #if os(iOS)
        let view = editor(model) { url, _ in opened = url }
        view.padPerform(.mixAndOpen, root: f.mixes, defaults: f.defaults)
        #elseif os(macOS)
        let output = try HiddenMix.newURL(named: "episode", review: review, in: f.mixes)
        model.export(.mix(url: output)) { _ in opened = output }
        #endif
        try await waitReady(model)
        let mix = try #require(opened)
        #expect(try !Data(contentsOf: mix).isEmpty)
        let cues = try WAVCueChunks.read(mix)
        #expect(cues == [ChapterCue(frame: 0, title: "Intro"), ChapterCue(frame: model.frame(2), title: "The story")])
        let sidecar = try ChapterSidecar.read(ChapterSidecar.url(forMix: mix))
        let entry = try #require(sidecar.entry(near: 2))
        #expect(entry.markID == id)
        #expect(entry.url == "https://example.org/story")
        #expect(HiddenMix.latest(forReview: review, in: f.mixes)?.path == mix.path)
        #expect(try snapshot(f.imported) == before)
        for path in try fm.subpathsOfDirectory(atPath: f.root.path) where path.hasSuffix(".json") {
            #expect(path.hasPrefix("Mixes/"))
        }
    }

    #if os(iOS)
    private func editor(_ model: MultitrackEditorModel,
                        openInEditor: @escaping (URL, ChapterSidecar?) -> Void = { _, _ in }) -> MultitrackEditorView {
        MultitrackEditorView(model: model, windowWidth: 1180, openInEditor: openInEditor, close: {})
    }

    private func dismissNotices() {
        let center = DialogCenter.shared
        while let waiting = center.current { center.dismiss(waiting.id) }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func pendingChapterTitleIsIncludedWhenExportStarts(mix: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let model = try await loadedModel(f, frequency: 270)
        model.savesReviews = true
        defer { model.savesReviews = false }
        let id = try #require(model.chapters.first?.id)
        let review = try #require(model.reviewFileName)
        model.pendingChapterTitle = (id, "  Revised story  ")
        let output = f.mixes.appendingPathComponent("mix.wav")
        var files: [URL] = []
        model.export(mix ? .mix(url: output) : .twoTracks(directory: f.mixes)) { report in
            files = report.files.map { URL(fileURLWithPath: $0) }
        }
        try await waitReady(model)
        #expect(files.count == (mix ? 1 : 2))
        for file in files {
            #expect(try WAVCueChunks.read(file).last?.title == "Revised story")
        }
        if mix {
            let sidecar = try ChapterSidecar.read(ChapterSidecar.url(forMix: output))
            #expect(sidecar.entry(near: 2)?.title == "Revised story")
        } else {
            let exported = try ReviewLog.read(f.mixes.appendingPathComponent(review))
            let chapter = try #require(exported.restoredChapters().first { $0.id == id })
            #expect(chapter.title == "Revised story")
            #expect(chapter.titleSource == "typed")
        }
        let saved = try ReviewLog.read(model.reviewsFolder.appendingPathComponent(review))
        #expect(saved.restoredChapters().first { $0.id == id }?.title == "Revised story")
    }

    @Test(.timeLimit(.minutes(1))) func exportTracksSharesBothEditedTracks() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let model = try await loadedModel(f, frequency: 310)
        let before = try snapshot(f.imported)
        var shares: [[URL]] = []
        editor(model).padPerform(.exportTracks, root: f.mixes, defaults: f.defaults, share: { shares.append($0) })
        try await waitReady(model)
        try #require(shares.count == 1)
        let files = shares[0]
        let folder = try #require(files.first?.deletingLastPathComponent())
        defer { try? fm.removeItem(at: folder) }
        #expect(files.map { $0.lastPathComponent } == ["A-host-edited.wav", "B-guest-edited.wav"])
        #expect(Set(files.map { $0.deletingLastPathComponent().path }) == [folder.path])
        let prefix = "CastSnipExport-"
        #expect(folder.lastPathComponent.hasPrefix(prefix))
        #expect(UUID(uuidString: String(folder.lastPathComponent.dropFirst(prefix.count))) != nil)
        #expect(folder.deletingLastPathComponent().path == fm.temporaryDirectory.path)
        for file in files {
            #expect(exists(file))
            #expect(try !Data(contentsOf: file).isEmpty)
            #expect(try WAVCueChunks.read(file) == [ChapterCue(frame: 0, title: "Intro"),
                                                     ChapterCue(frame: model.frame(2), title: "The story")])
        }
        #expect(model.exported)
        #expect(try snapshot(f.imported) == before)
        #expect(try fm.contentsOfDirectory(atPath: f.mixes.path).isEmpty)
        #expect(f.defaults.dictionary(forKey: MixOrigin.key) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func exportTracksWaitsWhileBusy() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let model = try await loadedModel(f, frequency: 330)
        model.status = .busy("Editing")
        model.lastAction = nil
        dismissNotices()
        defer { dismissNotices() }
        func exportFolders() throws -> Set<String> {
            Set(try fm.contentsOfDirectory(atPath: fm.temporaryDirectory.path).filter { $0.hasPrefix("CastSnipExport-") })
        }
        let before = try exportFolders()
        editor(model).padPerform(.exportTracks, share: { _ in Issue.record("Unexpected share") })
        #expect(model.status == .busy("Editing"))
        #expect(model.lastAction == nil)
        #expect(!model.exported)
        #expect(DialogCenter.shared.current == nil)
        #expect(try exportFolders() == before)
    }

    @Test(.timeLimit(.minutes(1))) func mixAndOpenRequiresAnIdlePlan() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let empty = emptyModel(f)
        let busy = try await loadedModel(f, frequency: 230)
        busy.status = .busy("Editing")
        dismissNotices()
        defer { dismissNotices() }
        for model in [empty, busy] {
            let status = model.status
            model.lastAction = nil
            let view = editor(model) { _, _ in Issue.record("Unexpected open") }
            view.padPerform(.mixAndOpen, root: f.mixes, defaults: f.defaults)
            #expect(model.status == status)
            #expect(model.lastAction == nil)
            #expect(DialogCenter.shared.current == nil)
            #expect(f.defaults.dictionary(forKey: MixOrigin.key) == nil)
            #expect(try fm.contentsOfDirectory(atPath: f.mixes.path).isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1))) func mixWithoutChaptersWaitsForOneAnswerThenOpensTheMix() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let model = try await loadedModel(f, frequency: 240)
        model.deleteChapter(try #require(model.chapters.first?.id))
        try #require(model.chapters.isEmpty)
        let review = try #require(model.reviewFileName)
        var requests: [DialogRequest] = []
        var opened: [URL] = []
        let view = editor(model) { url, _ in opened.append(url) }
        view.padPerform(.mixAndOpen, root: f.mixes, defaults: f.defaults, ask: { requests.append($0) })
        view.padPerform(.mixAndOpen, root: f.mixes, defaults: f.defaults, ask: { requests.append($0) })
        try #require(requests.count == 1)
        #expect(model.status == .ready)
        #expect(opened.isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: f.mixes.path).isEmpty)
        #expect(requests[0].choices.map { $0.title } == ["Find Chapters", "Mix Without Chapters", "Cancel"])
        requests[0].answer(1)
        requests[0].answer(1)
        try await waitReady(model)
        try #require(opened.count == 1)
        #expect(requests.count == 1)
        #expect(HiddenMix.isComplete(opened[0], review: review, in: f.mixes))
        #expect(try WAVCueChunks.read(opened[0]).isEmpty)
        #expect(MixOrigin.review(for: opened[0], defaults: f.defaults) == review)
    }

    @Test(.timeLimit(.minutes(1))) func mixAndOpenHandsOffThePreviousSidecar() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let model = try await loadedModel(f, frequency: 250)
        let review = try #require(model.reviewFileName)
        var opened: [(url: URL, previous: ChapterSidecar?)] = []
        let view = editor(model) { url, previous in
            #expect(MixOrigin.review(for: url, defaults: f.defaults) == review)
            if let old = opened.first?.url {
                #expect(exists(old))
                #expect(exists(f.drafts.draftURL(for: old)))
            }
            opened.append((url, previous))
        }
        view.padPerform(.mixAndOpen, root: f.mixes, defaults: f.defaults)
        try await waitReady(model)
        try #require(opened.count == 1)
        let first = opened[0].url
        #expect(opened[0].previous == nil)
        #expect(MixOrigin.review(for: first, defaults: f.defaults) == review)
        let prior = try ChapterSidecar.read(ChapterSidecar.url(forMix: first))
        try write(f.drafts.draftURL(for: first))
        try write(f.drafts.draftFolder(for: first).appendingPathComponent(EditDrafts.draftFileName))
        let partial = try write(HiddenMix.newURL(named: "unfinished", review: review, in: f.mixes))
        try write(f.drafts.draftURL(for: partial))
        let before = try snapshot(f.root)
        let id = try #require(model.chapters.first?.id)
        model.renameChapter(id, to: "Updated story")
        view.padPerform(.mixAndOpen, root: f.mixes, defaults: f.defaults)
        try await waitReady(model)
        try #require(opened.count == 2)
        let second = opened[1].url
        #expect(first.deletingLastPathComponent() != second.deletingLastPathComponent())
        #expect(opened[1].previous == prior)
        #expect(MixOrigin.review(for: second, defaults: f.defaults) == review)
        let updated = try ChapterSidecar.read(ChapterSidecar.url(forMix: second))
        #expect(updated.entry(near: 2)?.title == "Updated story")
        let after = try snapshot(f.root)
        for (path, bytes) in before { #expect(after[path] == bytes, "\(path)") }
        #expect(HiddenMix.latest(forReview: review, in: f.mixes)?.path == second.path)
    }

    @Test(.timeLimit(.minutes(1))) func failedSidecarWriteDoesNotRecordOrOpenTheRender() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let model = try await loadedModel(f, frequency: 280)
        let review = try #require(model.reviewFileName)
        let previous = try f.completed(review, at: 100)
        try write(f.drafts.draftURL(for: previous))
        let before = try snapshot(f.root)
        let owner = HiddenMix.folder(forReview: review, in: f.mixes)
        let runs = try Set(fm.contentsOfDirectory(atPath: owner.path))
        var notices: [String] = []
        let view = editor(model) { _, _ in Issue.record("Unexpected open") }
        view.padPerform(.mixAndOpen, root: f.mixes, defaults: f.defaults, notice: { title, _ in notices.append(title) })
        #expect(f.defaults.dictionary(forKey: MixOrigin.key) == nil)

        // Block the chapter write before yielding the main actor to the render completion.
        let added = try Set(fm.contentsOfDirectory(atPath: owner.path)).subtracting(runs)
        let run = owner.appendingPathComponent(try #require(added.first), isDirectory: true)
        let name = ShowDefaultsStore.shared.mixName(forTracks: model.trackURLs)
        let mix = run.appendingPathComponent(HiddenMix.fileName(name)).appendingPathExtension("wav")
        try fm.createDirectory(at: ChapterSidecar.url(forMix: mix), withIntermediateDirectories: false)
        try await waitReady(model)
        #expect(try !Data(contentsOf: mix).isEmpty)
        #expect(notices == ["Couldn’t open mix"])
        #expect(f.defaults.dictionary(forKey: MixOrigin.key) == nil)
        #expect(HiddenMix.latest(forReview: review, in: f.mixes)?.path == previous.path)
        let after = try snapshot(f.root)
        for (path, bytes) in before { #expect(after[path] == bytes, "\(path)") }
    }

    @Test(.timeLimit(.minutes(1))) func mixPreparationFailureShowsANotice() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let model = try await loadedModel(f, frequency: 270)
        let blocked = try write(f.root.appendingPathComponent("file"))
        dismissNotices()
        defer { dismissNotices() }
        let view = editor(model) { _, _ in Issue.record("Unexpected open") }
        view.padPerform(.mixAndOpen, root: blocked, defaults: f.defaults)
        let notice = try #require(DialogCenter.shared.current)
        #expect(notice.title == "Couldn’t create mix")
        #expect(!notice.message.isEmpty)
        #expect(model.status == .ready)
        #expect(!model.exported)
        #expect(f.defaults.dictionary(forKey: MixOrigin.key) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func failedRenderKeepsThePreviousMix() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let model = try await loadedModel(f, frequency: 290)
        let review = try #require(model.reviewFileName)
        let previous = try f.completed(review, at: 100)
        let draft = try write(f.drafts.draftURL(for: previous))
        let track = try #require(model.trackURLs.first)
        try AutoEditSession.writeWAV([Float](repeating: 0, count: 48_000), rate: 8000, to: track)
        dismissNotices()
        defer { dismissNotices() }
        let view = editor(model) { _, _ in Issue.record("Unexpected open") }
        view.padPerform(.mixAndOpen, root: f.mixes, defaults: f.defaults)
        for _ in 0..<300 where model.isBusy { try await Task.sleep(nanoseconds: 50_000_000) }
        guard case .failed(let message) = model.status else {
            Issue.record("Expected the changed source to fail the render")
            return
        }
        #expect(message.contains("Source changed"))
        #expect(f.defaults.dictionary(forKey: MixOrigin.key) == nil)
        #expect(!model.exported)
        #expect(DialogCenter.shared.current == nil)
        #expect(HiddenMix.latest(forReview: review, in: f.mixes)?.path == previous.path)
        #expect(exists(draft))
    }

    @Test func hiddenMixIsAnOwnFile() {
        let mix = HiddenMix.folder(forReview: review).appendingPathComponent("\(UUID().uuidString)/episode.wav")
        let sibling = MixCache.directory.deletingLastPathComponent().appendingPathComponent("Mixes-old/file.wav")
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #expect(CastSnipApp.isOwnFile(mix))
        #expect(!CastSnipApp.isOwnFile(sibling))
        #expect(!CastSnipApp.isOwnFile(fm.temporaryDirectory.appendingPathComponent("file.wav")))
        #expect(CastSnipApp.isOwnFile(docs.appendingPathComponent("file.wav")))
        #expect(CastSnipApp.isOwnFile(Bundle.main.bundleURL.appendingPathComponent("file.wav")))
    }
    #endif
}
