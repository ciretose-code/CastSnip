import Testing
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Darwin
import Foundation
import AutoEditKit
@testable import CastSnip

/// Back from the metadata window to the multitrack edit, and re-mixes keep what was typed.
struct MixOriginTests {
    private func isolatedDefaults() -> UserDefaults {
        let suite = "CastSnip.MixOriginTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func savedEdit(_ a: String, _ b: String, sha: String) -> MultitrackEditorModel.SavedEdit {
        // SourceInfo has no public initializer: decode it as a review log stores it
        func source(_ name: String, _ s: String) -> SourceInfo {
            let json = #"{"path":"/eps/\#(name).mp3","sha256":"\#(s)","sampleRate":48000,"frames":48000}"#
            return try! JSONDecoder().decode(SourceInfo.self, from: Data(json.utf8))
        }
        let sources = [source(a, sha + "a"), source(b, sha + "b")]
        let plan = EditPlan(sources: sources, settings: AutoEditSettings(), totalFrames: 48000)
        let log = ReviewLog(plan: plan, app: "CastSnip", exported: true)
        return .init(url: URL(fileURLWithPath: "/reviews/" + ReviewLog.fileName(for: sources)), log: log)
    }

    @Test func originFollowsTheMixToItsMP3() {
        let d = isolatedDefaults()
        let mix = URL(fileURLWithPath: "/mixes/mostlysecurity468.wav")
        let mp3 = URL(fileURLWithPath: "/eps/468/mostlysecurity468.mp3")
        #expect(MixOrigin.review(for: mix, defaults: d) == nil)
        MixOrigin.record(file: mix, review: "review-x-y.json", defaults: d)
        MixOrigin.carry(from: mix, to: mp3, defaults: d)
        #expect(MixOrigin.review(for: mp3, defaults: d) == "review-x-y.json")
        // a file not from an edit carries nothing
        MixOrigin.carry(from: URL(fileURLWithPath: "/other.wav"), to: URL(fileURLWithPath: "/other.mp3"), defaults: d)
        #expect(MixOrigin.review(for: URL(fileURLWithPath: "/other.mp3"), defaults: d) == nil)
    }

    #if os(iOS)
    @Test func originTablesReadOldContainerPaths() throws {
        let defaults = isolatedDefaults()
        let home = try #require(ContainerPaths.appHome)
        let dir = URL(fileURLWithPath: home).appendingPathComponent("tmp/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mix = dir.appendingPathComponent("episode.wav")
        let mp3 = dir.appendingPathComponent("episode.mp3")
        let review = "review-a-b.json"
        let sidecar = ChapterSidecar(cues: [ChapterCue(frame: 0, title: "Opening")], sampleRate: 8000)
        try AutoEditSession.writeWAV([Float](repeating: 0, count: 8000), rate: 8000, to: mix)
        try sidecar.write(to: ChapterSidecar.url(forMix: mix))
        try Data([1, 2, 3]).write(to: mp3)
        MixOrigin.recordRenderedMix(file: mix, review: review, sidecar: sidecar, defaults: defaults)
        let baseline = try #require(MixOrigin.persistedBaseline(for: mix, sidecar: sidecar, defaults: defaults))
        MixOrigin.carry(from: mix, to: mp3, defaults: defaults, chapters: baseline)
        let encodedSidecar = try #require(MixOrigin.chapterSidecar(for: mp3, defaults: defaults))
        let encoded = try #require(MixOrigin.persistedBaseline(for: mp3, sidecar: encodedSidecar, defaults: defaults))
        MixOrigin.store(encoded, for: mp3, defaults: defaults)
        let paths = ContainerPaths()
        let oldRoot = "/private/var/mobile/Containers/Data/Application/\(UUID().uuidString)/"
        for key in ["mixOrigins", "mixOriginIdentities", "mixChapterSources", "mixChapterReturns", "mixChapterDiskBaselines"] {
            let records = try #require(defaults.dictionary(forKey: key))
            try #require(!records.isEmpty)
            var old: [String: Any] = [:]
            for (path, value) in records {
                try #require(path.hasPrefix("container:/"))
                let legacy = oldRoot + path.dropFirst("container:/".count)
                try #require(!FileManager.default.fileExists(atPath: legacy))
                old[legacy] = value
            }
            defaults.set(old, forKey: key)
        }
        #expect(MixOrigin.review(for: mp3, defaults: defaults) == review)
        #expect(MixOrigin.chapterSidecar(for: mp3, defaults: defaults) == encodedSidecar)
        #expect(MixOrigin.baseline(for: mp3, sidecar: encodedSidecar, defaults: defaults)?.sidecar == encodedSidecar)
        #expect(MixOrigin.persistedBaseline(for: mp3, sidecar: encodedSidecar, defaults: defaults)?.sidecar == encodedSidecar)
        #expect(MixOrigin.canDeleteChapters(for: mp3, sidecar: encodedSidecar, complete: true, defaults: defaults))
        MixOrigin.store(nil, for: mp3, defaults: defaults)
        #expect(MixOrigin.baseline(for: mp3, sidecar: encodedSidecar, defaults: defaults) == nil)
        MixOrigin.record(file: mp3, review: review, defaults: defaults)
        #expect(defaults.dictionary(forKey: MixOrigin.key)?[paths.stored(mp3.path)] as? String == review)
    }
    @Test func legacyOriginCollisionsKeepTheMatchingRevisionTogether() throws {
        let defaults = isolatedDefaults()
        let home = try #require(ContainerPaths.appHome)
        let dir = URL(fileURLWithPath: home).appendingPathComponent("tmp/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mp3 = dir.appendingPathComponent("episode.mp3")
        let mix = dir.appendingPathComponent("episode.wav")
        let keys = [MixOrigin.key, "mixOriginIdentities", "mixChapterSources", "mixChapterReturns", "mixChapterDiskBaselines"]
        let path = ContainerPaths().stored(mp3.path)
        try #require(path.hasPrefix("container:/"))

        func recordRevision(title: String, review: String, bytes: Data, returned: Bool) throws -> ChapterSidecar {
            let sidecar = ChapterSidecar(cues: [ChapterCue(frame: 0, title: title)], sampleRate: 8000)
            try AutoEditSession.writeWAV([Float](repeating: 0, count: 8000), rate: 8000, to: mix)
            try sidecar.write(to: ChapterSidecar.url(forMix: mix))
            try bytes.write(to: mp3, options: .atomic)
            MixOrigin.recordRenderedMix(file: mix, review: review, sidecar: sidecar, defaults: defaults)
            let baseline = try #require(MixOrigin.persistedBaseline(for: mix, sidecar: sidecar, defaults: defaults))
            MixOrigin.carry(from: mix, to: mp3, defaults: defaults, chapters: baseline)
            let encoded = try #require(MixOrigin.chapterSidecar(for: mp3, defaults: defaults))
            if returned {
                let baseline = try #require(MixOrigin.persistedBaseline(for: mp3, sidecar: encoded, defaults: defaults))
                MixOrigin.store(baseline, for: mp3, defaults: defaults)
            }
            return encoded
        }

        let stale = try recordRevision(title: "Old chapter", review: "review-old-edit.json", bytes: Data([1, 2, 3]), returned: true)
        let oldIdentity = try #require(MixOrigin.FileIdentity(mp3))
        let oldRecords = keys.map { defaults.dictionary(forKey: $0)?[path] }
        let current = try recordRevision(title: "New chapter", review: "review-new-edit.json", bytes: Data([4, 5, 6, 7]), returned: false)
        let currentIdentity = try #require(MixOrigin.FileIdentity(mp3))
        try #require(stale != current && oldIdentity != currentIdentity)
        try #require(oldRecords.allSatisfy { $0 != nil })
        try #require(MixOrigin.review(for: mp3, defaults: defaults) == "review-new-edit.json")
        let suffix = String(path.dropFirst("container:/".count))
        let oldPath = "/private/var/mobile/Containers/Data/Application/00000000-0000-0000-0000-000000000001/" + suffix
        let newPath = "/private/var/mobile/Containers/Data/Application/FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF/" + suffix
        try #require(oldPath < newPath && ContainerPaths().stored(oldPath) == path && ContainerPaths().stored(newPath) == path)
        for (key, old) in zip(keys, oldRecords) {
            var records = defaults.dictionary(forKey: key) ?? [:]
            records[newPath] = records.removeValue(forKey: path)
            records[oldPath] = old
            defaults.set(records, forKey: key)
        }
        try #require(defaults.dictionary(forKey: "mixChapterReturns")?[newPath] == nil)
        #expect(MixOrigin.review(for: mp3, defaults: defaults) == "review-new-edit.json")
        #expect(MixOrigin.chapterSidecar(for: mp3, defaults: defaults) == current)
        #expect(MixOrigin.persistedBaseline(for: mp3, sidecar: current, defaults: defaults)?.verifiedIdentity == currentIdentity)
        #expect(MixOrigin.canDeleteChapters(for: mp3, sidecar: current, complete: true, defaults: defaults))
        #expect(MixOrigin.baseline(for: mp3, sidecar: stale, defaults: defaults) == nil)
        #expect(defaults.dictionary(forKey: "mixChapterReturns")?[path] == nil)
    }
    #endif

    @Test func unrelatedReplacementDoesNotFallBackToTheOldEpisodeNumber() throws {
        let defaults = isolatedDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let destination = dir.appendingPathComponent("episode468.mp3")
        let unrelated = dir.appendingPathComponent("unrelated.wav")
        let edit = savedEdit("left_episode_468", "right_468", sha: "1111")
        // An unassociated legacy file with this number would navigate to the saved edit.
        try #require(MixOrigin.savedEdit(for: destination, in: [edit], defaults: defaults)?.url == edit.url)
        try Data([1, 2, 3]).write(to: destination)
        MixOrigin.record(file: destination, review: edit.url.lastPathComponent, defaults: defaults)
        try #require(MixOrigin.review(for: destination, defaults: defaults) == edit.url.lastPathComponent)
        try Data([4, 5, 6, 7]).write(to: destination, options: .atomic)
        MixOrigin.carry(from: unrelated, to: destination, defaults: defaults)
        #expect(MixOrigin.review(for: destination, defaults: defaults) == nil)
        #expect(MixOrigin.savedEdit(for: destination, in: [edit], defaults: defaults) == nil)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func olderEncodedMP3FindsItsOnlyMatchingCachedMix() async throws {
        let defaults = isolatedDefaults()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = dir.appendingPathComponent("Mixes")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mix = root.appendingPathComponent("episode.wav")
        let mp3 = dir.appendingPathComponent("episode.mp3")
        let review = "review-a-b.json"
        let cue = ChapterCue(frame: 0, title: "Opening", markID: UUID())
        let sidecar = ChapterSidecar(cues: [cue], sampleRate: 8000)
        try AutoEditSession.writeWAV([Float](repeating: 0, count: 8000), rate: 8000, to: mix, cues: [cue])
        try sidecar.write(to: ChapterSidecar.url(forMix: mix))
        MixOrigin.record(file: mix, review: review, defaults: defaults)
        _ = try await PodcastEncoder.encode(from: mix, to: mp3, using: .lameInProcess,
                                            bitrateKbps: 64, channels: .mono, sampleRate: .hz44100)
        // Old encodes recorded only the review, with no sidecar or marker associations.
        MixOrigin.record(file: mp3, review: review, defaults: defaults)
        try #require(!FileManager.default.fileExists(atPath: ChapterSidecar.url(forMix: mp3).path))
        let recovered = try #require(MixOrigin.chapterSidecar(for: mp3, defaults: defaults, mixRoot: root))
        #expect(recovered.chapters == sidecar.chapters)
        #expect(recovered.mixDuration == 1)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: mix.path)
        #expect(MixOrigin.chapterSidecar(for: mp3, defaults: defaults, mixRoot: root) == nil)
    }

    @Test func savedEditByOriginElseByEpisodeNumber() {
        let d = isolatedDefaults()
        let e468 = savedEdit("jon_episode_468", "mostly_eric_468", sha: "1111")
        let e467 = savedEdit("jon_episode_467", "mostly_eric_467", sha: "2222")
        let edits = [e468, e467]
        // no recorded origin (files made before origins were recorded): the edit with the same episode number
        #expect(MixOrigin.savedEdit(for: URL(fileURLWithPath: "/eps/468/mostlysecurity468.mp3"), in: edits, defaults: d)?.url == e468.url)
        #expect(MixOrigin.savedEdit(for: URL(fileURLWithPath: "/x/notes.mp3"), in: edits, defaults: d) == nil)
        // a recorded origin wins over the number
        let mix = URL(fileURLWithPath: "/mixes/mostlysecurity468.wav")
        MixOrigin.record(file: mix, review: e467.url.lastPathComponent, defaults: d)
        #expect(MixOrigin.savedEdit(for: mix, in: edits, defaults: d)?.url == e467.url)
        // two edits of the same episode: ambiguous without an origin
        let again = savedEdit("jon_episode_468", "mostly_eric_468", sha: "3333")
        #expect(MixOrigin.savedEdit(for: URL(fileURLWithPath: "/eps/mostlysecurity468.mp3"), in: [e468, again], defaults: d) == nil)
    }

    private func chapter(_ title: String, _ ms: UInt32, url: String = "") -> Chapter {
        Chapter(title: title, url: url, startTime: ms)
    }

    private func image() -> PlatformImage {
        let i = TestImage.solid(.red, side: 4)
        return i
    }

    /// The previous mix had metadata typed in the main window; the edit then cut time before
    /// chapter 2 (its start moves 40 s) and renamed chapter 3 in the editor.
    @Test func remixCarriesTypedMetadataByChapterMark() {
        let bees = UUID(), mars = UUID(), cats = UUID()
        let oldSidecar = ChapterSidecar(cues: [ChapterCue(frame: 0, title: "Intro"),
                                               ChapterCue(frame: 100_000, title: "bees", markID: bees),
                                               ChapterCue(frame: 200_000, title: "mars", url: "https://mars.example", markID: mars),
                                               ChapterCue(frame: 300_000, title: "cats", markID: cats)], sampleRate: 1000)
        let old = Podcast()
        old.title = "Porcupines Collect Bones"; old.summary = "Plain paragraph."; old.artist = "Eric and Jon"
        old.logo = image()
        let art = image()
        old.chapters = [chapter("Intro", 0), chapter("Killer Bees", 100_000, url: "https://bees.example"),
                        chapter("Mars Rover Radio", 200_000, url: "https://mars.example"), chapter("Cats", 300_000),
                        chapter("Typed Here Only", 350_000)]
        old.chapters[1].image = art
        let snapshot = MixMetadataSnapshot(podcast: old, previousSidecar: oldSidecar)

        // the new mix: chapter 2+ start 40 s earlier; "cats" was renamed in the editor
        let newSidecar = ChapterSidecar(cues: [ChapterCue(frame: 0, title: "Intro"),
                                               ChapterCue(frame: 60_000, title: "bees", markID: bees),
                                               ChapterCue(frame: 160_000, title: "mars", url: "https://mars.example", markID: mars),
                                               ChapterCue(frame: 260_000, title: "Cat Videos", markID: cats)], sampleRate: 1000)
        let new = Podcast()
        new.title = ""; new.artist = "Eric Wuehler and Jon King"
        new.chapters = [chapter("Intro", 0), chapter("bees", 60_000), chapter("mars", 160_000, url: "https://mars.example"),
                        chapter("Cat Videos", 260_000)]
        let outcome = snapshot.apply(to: new, newSidecar: newSidecar)

        #expect(new.title == "Porcupines Collect Bones")
        #expect(new.summary == "Plain paragraph.")
        #expect(new.artist == "Eric and Jon")
        #expect(new.logo != nil)
        #expect(new.chapters.map(\.title) == ["Intro", "Killer Bees", "Mars Rover Radio", "Cat Videos"])
        #expect(new.chapters[1].url == "https://bees.example")
        #expect(new.chapters[1].image === art)
        #expect(outcome.matched == 4)
        // the chapter typed only in the main window has no place: reported, not dropped silently
        #expect(outcome.unmatched.map(\.title) == ["Typed Here Only"])
        #expect(outcome.note?.contains("Typed Here Only") == true)
        #expect(outcome.note?.contains("5:50") == true)
    }

    @Test func remixWithNothingLostHasNoNote() {
        let id = UUID()
        let side = ChapterSidecar(cues: [ChapterCue(frame: 0, title: "Intro"), ChapterCue(frame: 5000, title: "a", markID: id)], sampleRate: 1000)
        let old = Podcast(); old.chapters = [chapter("Intro", 0), chapter("Alpha", 5000)]
        let new = Podcast(); new.chapters = [chapter("Intro", 0), chapter("a", 7000)]
        let moved = ChapterSidecar(cues: [ChapterCue(frame: 0, title: "Intro"), ChapterCue(frame: 7000, title: "a", markID: id)], sampleRate: 1000)
        let outcome = MixMetadataSnapshot(podcast: old, previousSidecar: side).apply(to: new, newSidecar: moved)
        #expect(new.chapters.map(\.title) == ["Intro", "Alpha"])
        #expect(outcome.note == nil)
    }
}

/// The multitrack review log is written into Reviews/.staging and published with one rename.
/// When backup protection is enabled, a log this session did not restore is kept under a backup name.
@MainActor
struct ReviewLogStagingTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("review-staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// An editor with two 20 s tone tracks loaded and audio output disabled. Saving is off until the test turns it on.
    private func loadedModel(_ dir: URL, restore: Bool = false) async throws -> MultitrackEditorModel {
        let rate = 8000.0
        let tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        let model = MultitrackEditorModel()
        model.reviewsFolder = dir.appendingPathComponent("Reviews", isDirectory: true)
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        model.importTracks([a, b], restore: restore)
        for _ in 0..<200 where model.status != .ready {
            if case .failed(let m) = model.status {
                Issue.record("import failed: \(m)")
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
        return model
    }

    private func names(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    private func staging(_ model: MultitrackEditorModel) -> URL {
        model.reviewsFolder.appendingPathComponent(".staging", isDirectory: true)
    }

    private func logURL(_ model: MultitrackEditorModel) throws -> URL {
        let plan = try #require(model.plan)
        return model.reviewsFolder.appendingPathComponent(ReviewLog.fileName(for: plan.sources))
    }

    /// An editor loaded beside a log for its tracks that cannot be read, so nothing was restored.
    private func modelBesideADamagedLog(_ dir: URL) async throws -> (MultitrackEditorModel, URL, Data) {
        let url = try logURL(await loadedModel(dir))
        let damaged = Data("not a review log".utf8)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try damaged.write(to: url)
        let model = try await loadedModel(dir)
        try #require(model.reviewLogURL == nil)
        return (model, url, damaged)
    }

    @Test(.timeLimit(.minutes(1))) func aSaveLeavesTheLogAndAnEmptyStagingFolder() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.savesReviews = true
        defer { model.savesReviews = false }   // pending autosaves must not recreate the folder
        model.setTrackGain(1, dB: -4)
        model.saveReviewNow()
        let url = try logURL(model)
        #expect(model.reviewLogURL == url)
        #expect(model.reviewSaveError == nil)
        #expect(try ReviewLog.read(url).trackOffsetDB == [0, -4])
        #expect(try names(in: staging(model)).isEmpty)
        #expect(try names(in: model.reviewsFolder) == [".staging", url.lastPathComponent])

        model.setTrackGain(0, dB: 3)
        model.saveReviewNow()
        #expect(try ReviewLog.read(url).trackOffsetDB == [3, -4])
        #expect(try names(in: staging(model)).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aFailedPublishKeepsThePreviousLogAndRemovesTheStagedFile() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.savesReviews = true
        defer { model.savesReviews = false }
        model.setTrackGain(1, dB: -4)
        model.saveReviewNow()
        let url = try logURL(model)
        let before = try Data(contentsOf: url)

        // The staging folder stays writable while the review folder refuses the rename.
        let reviews = model.reviewsFolder
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: reviews.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: reviews.path) }
        try #require(!FileManager.default.isWritableFile(atPath: reviews.path))
        model.setTrackGain(1, dB: -9)
        model.saveReviewNow()
        #expect(model.reviewSaveError?.hasPrefix("Could not save review labels:") == true)
        #expect(try Data(contentsOf: url) == before)
        #expect(try names(in: staging(model)).isEmpty)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: reviews.path)
        model.saveReviewNow()
        #expect(model.reviewSaveError == nil)
        #expect(try ReviewLog.read(url).trackOffsetDB == [0, -9])
    }

    @Test(.timeLimit(.minutes(1))) func aFailedPublishKeepsAnUnrestoredLogAtItsRestorePath() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try await loadedModel(dir)
        first.savesReviews = true
        first.setTrackGain(1, dB: -4)
        first.saveReviewNow()
        first.savesReviews = false
        let url = try #require(first.reviewLogURL)
        let before = try Data(contentsOf: url)

        let model = try await loadedModel(dir, restore: false)
        try #require(model.reviewLogURL == nil)
        let plan = try #require(model.plan)
        let reviews = model.reviewsFolder
        // An append-only folder allows a new backup link and prevents replacing the original.
        let result = chflags(reviews.path, UInt32(UF_APPEND))
        try #require(result == 0)
        defer { _ = chflags(reviews.path, 0) }
        model.keepsUnrestoredReviewLog = true
        model.savesReviews = true
        defer { model.savesReviews = false }
        model.setTrackGain(1, dB: -9)
        model.saveReviewNow()

        #expect(model.reviewSaveError?.hasPrefix("Could not save review labels:") == true)
        #expect(model.reviewLogURL == nil)
        #expect(try Data(contentsOf: url) == before)
        let saved = MultitrackEditorModel.savedEdit(for: plan.sources, in: reviews)
        #expect(saved?.log.trackOffsetDB == [0, -4])
        #expect(try names(in: staging(model)).isEmpty)
        let backups = try names(in: reviews).filter { $0.hasSuffix(".bak") }
        try #require(backups.count == 1)
        #expect(try Data(contentsOf: reviews.appendingPathComponent(backups[0])) == before)
    }

    @Test(.timeLimit(.minutes(1))) func staleStagedFilesAreSweptBeforeTheFirstSaveOnly() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        try FileManager.default.createDirectory(at: staging(model), withIntermediateDirectories: true)
        try Data("left by an earlier run".utf8).write(to: staging(model).appendingPathComponent("stale.json"))
        model.savesReviews = true
        defer { model.savesReviews = false }
        model.setTrackGain(1, dB: -4)
        model.saveReviewNow()
        #expect(model.reviewSaveError == nil)
        #expect(try names(in: staging(model)).isEmpty)

        // Later saves in this process leave the folder alone.
        try Data().write(to: staging(model).appendingPathComponent("other.json"))
        model.setTrackGain(1, dB: -5)
        model.saveReviewNow()
        #expect(try names(in: staging(model)) == ["other.json"])
    }

    @Test(.timeLimit(.minutes(1))) func aFailedStagingSweepIsRetriedOnTheNextSave() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let folder = staging(model)
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent("stale.json"))
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        try #require(!files.isWritableFile(atPath: folder.path))
        model.savesReviews = true
        defer { model.savesReviews = false }
        model.setTrackGain(1, dB: -4)
        model.saveReviewNow()

        #expect(model.reviewSaveError?.hasPrefix("Could not save review labels:") == true)
        #expect(model.reviewLogURL == nil)
        #expect(try names(in: folder) == ["stale.json"])

        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        model.saveReviewNow()
        #expect(model.reviewSaveError == nil)
        let url = try #require(model.reviewLogURL)
        #expect(try ReviewLog.read(url).trackOffsetDB == [0, -4])
        #expect(try names(in: folder).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func anUnreadableLogIsKeptAsABackupWhenAsked() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, url, damaged) = try await modelBesideADamagedLog(dir)
        model.keepsUnrestoredReviewLog = true
        model.savesReviews = true
        defer { model.savesReviews = false }
        model.setTrackGain(1, dB: -4)
        model.saveReviewNow()

        #expect(model.reviewSaveError == nil)
        #expect(model.reviewLogURL == url)
        #expect(try ReviewLog.read(url).trackOffsetDB == [0, -4])
        let backups = try names(in: model.reviewsFolder).filter { $0.hasSuffix(".bak") }
        try #require(backups.count == 1)
        #expect(backups[0].hasPrefix(url.deletingPathExtension().lastPathComponent + "."))
        #expect(try Data(contentsOf: model.reviewsFolder.appendingPathComponent(backups[0])) == damaged)
        #expect(model.lastAction?.contains("kept as a backup") == true)

        // Only the first save of the session backs up the unrestored log.
        model.setTrackGain(1, dB: -5)
        model.saveReviewNow()
        #expect(try names(in: model.reviewsFolder).filter { $0.hasSuffix(".bak") } == backups)
        #expect(try ReviewLog.read(url).trackOffsetDB == [0, -5])
    }

    @Test(.timeLimit(.minutes(1))) func aLogThatCannotBeBackedUpIsNotReplaced() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, url, damaged) = try await modelBesideADamagedLog(dir)
        // Every backup name the next few seconds could produce is taken.
        let now = Int(Date().timeIntervalSince1970)
        for stamp in now...(now + 5) {
            try Data().write(to: url.deletingPathExtension().appendingPathExtension("\(stamp).bak"))
        }
        model.keepsUnrestoredReviewLog = true
        model.savesReviews = true
        defer { model.savesReviews = false }
        model.setTrackGain(1, dB: -4)
        model.saveReviewNow()

        #expect(model.reviewSaveError?.hasPrefix("Could not save review labels:") == true)
        #expect(model.reviewLogURL == nil)
        #expect(try Data(contentsOf: url) == damaged)
        #expect(try names(in: staging(model)).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aRestoredLogIsNotBackedUp() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try await loadedModel(dir)
        first.savesReviews = true
        first.setTrackGain(1, dB: -4)
        first.saveReviewNow()
        first.savesReviews = false
        let url = try #require(first.reviewLogURL)

        let reopened = try await loadedModel(dir, restore: true)
        try #require(reopened.reviewLogURL == url)
        reopened.keepsUnrestoredReviewLog = true
        reopened.savesReviews = true
        defer { reopened.savesReviews = false }
        reopened.setTrackGain(0, dB: 2)
        reopened.saveReviewNow()
        #expect(try names(in: reopened.reviewsFolder) == [".staging", url.lastPathComponent])
        #expect(try ReviewLog.read(url).trackOffsetDB == [2, -4])
    }

    @Test(.timeLimit(.minutes(1))) func withTheFlagOffAnUnrestoredLogIsReplaced() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, url, _) = try await modelBesideADamagedLog(dir)
        model.keepsUnrestoredReviewLog = false
        model.savesReviews = true
        defer { model.savesReviews = false }
        model.setTrackGain(1, dB: -4)
        model.saveReviewNow()

        #expect(model.reviewSaveError == nil)
        #expect(try ReviewLog.read(url).trackOffsetDB == [0, -4])
        #expect(try names(in: model.reviewsFolder) == [".staging", url.lastPathComponent])
        #expect(model.lastAction?.contains("backup") != true)
    }

    @Test func keepingAnUnrestoredLogIsOnForIPadOnly() {
        #if os(iOS)
        #expect(MultitrackEditorModel().keepsUnrestoredReviewLog)
        #else
        #expect(!MultitrackEditorModel().keepsUnrestoredReviewLog)
        #endif
    }

    @Test(.timeLimit(.minutes(1))) func theSavePathKeepsTheHashesCapturedWhenLoadingFinished() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.savesReviews = true
        defer { model.savesReviews = false }
        model.setTrackGain(1, dB: -4)
        model.saveReviewNow()
        let url = try #require(model.reviewLogURL)

        // Track A changes on disk after loading. Hashing it again would give another file name.
        let rate = 8000.0
        let changed = (0..<Int(rate * 20)).map { Float(0.1 * sin(2 * Double.pi * 330 * Double($0) / rate)) }
        try AutoEditSession.writeWAV(changed, rate: rate, to: model.trackURLs[0])
        let onDisk = try AutoEditSession(tracks: model.trackURLs).load().sources
        try #require(ReviewLog.fileName(for: onDisk) != url.lastPathComponent)

        model.setTrackGain(0, dB: 3)
        model.saveReviewNow()
        #expect(model.reviewSaveError == nil)
        #expect(model.reviewLogURL == url)
        #expect(try names(in: model.reviewsFolder).filter { $0.hasPrefix("review-") } == [url.lastPathComponent])
        #expect(try ReviewLog.read(url).trackOffsetDB == [3, -4])
    }
}
