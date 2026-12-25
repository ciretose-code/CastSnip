import AutoEditKit
import Foundation
import SwiftUI
import Testing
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
            drafts = EditDrafts(folder: folder, importedDirectory: imported)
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
