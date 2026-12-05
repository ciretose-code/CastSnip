//
//  ImportedFilesStoreTests.swift
//  CastSnipTests
//

import Foundation
import Testing
@testable import CastSnip

@MainActor
struct ImportedFilesStoreTests {
    private func temp() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    @Test func importsCopiesListsAndReusesTheSameFile() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        let source = root.appendingPathComponent("jon_episode_1.mp3")
        try Data(repeating: 1, count: 1000).write(to: source)

        let copy = try store.importFile(source)
        #expect(copy.deletingLastPathComponent().lastPathComponent == "Imported")
        #expect(FileManager.default.fileExists(atPath: source.path), "the source stays")
        #expect(store.files.map(\.name) == ["jon_episode_1.mp3"])
        #expect(try store.importFile(source) == copy, "the same file again is not copied twice")
        #expect(try store.importFile(copy) == copy)

        // same name, different contents: a second copy
        try Data(repeating: 2, count: 2000).write(to: source)
        let second = try store.importFile(source)
        #expect(second.lastPathComponent == "jon_episode_1 2.mp3")
        #expect(store.files.count == 2)

        store.remove(store.files[0])
        #expect(store.files.count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory.path) == store.files.map(\.name),
                "the folder holds only the listed file, nothing hidden beside it")
    }

    @Test func sameNameAndSizeWithOtherBytesIsADifferentFile() throws {
        // A new export of the same episode at a constant bitrate: same name, same size, new audio.
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        let source = root.appendingPathComponent("episode.mp3")
        let old = Data(repeating: 1, count: 1000), new = Data(repeating: 2, count: 1000)
        try old.write(to: source)
        let first = try store.importFile(source)
        try new.write(to: source)
        let second = try store.importFile(source)
        #expect(second.lastPathComponent == "episode 2.mp3")
        #expect(try Data(contentsOf: first) == old, "the earlier import is untouched")
        #expect(try Data(contentsOf: second) == new, "the new audio is what was imported")
        #expect(try store.importFile(source) == second, "the same new file again is reused, not copied a third time")
        #expect(store.files.count == 2)
    }

    @Test func onlyTheAppsOwnInboxCopyIsRemovedAfterImport() throws {
        let root = try temp()   // stands for Documents: Imported and Inbox sit side by side in it
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        let inbox = root.appendingPathComponent("Inbox"), elsewhere = root.appendingPathComponent("Shared/Inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)

        let handedOver = inbox.appendingPathComponent("a.mp3")
        try Data(repeating: 1, count: 500).write(to: handedOver)
        let a = try store.importFile(handedOver)
        #expect(!FileManager.default.fileExists(atPath: handedOver.path), "Open in's copy is removed")
        #expect(try Data(contentsOf: a) == Data(repeating: 1, count: 500))

        let users = elsewhere.appendingPathComponent("b.mp3")
        try Data(repeating: 3, count: 500).write(to: users)
        _ = try store.importFile(users)
        #expect(FileManager.default.fileExists(atPath: users.path), "a folder that is only named Inbox keeps its file")

        // Open in of a new export with the same name and size as an imported file: the Inbox copy
        // goes, and its bytes are in Imported under a new name, not thrown away.
        try Data(repeating: 9, count: 500).write(to: handedOver)
        let again = try store.importFile(handedOver)
        #expect(again.lastPathComponent == "a 2.mp3")
        #expect(try Data(contentsOf: again) == Data(repeating: 9, count: 500))
        #expect(!FileManager.default.fileExists(atPath: handedOver.path))
    }

    @Test func refusesNonAudioAndLowSpace() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        let text = root.appendingPathComponent("notes.txt")
        try Data("x".utf8).write(to: text)
        #expect(throws: ImportError.notAudio("notes.txt")) { try store.importFile(text) }

        let audio = root.appendingPathComponent("a.wav")
        try Data(repeating: 0, count: 10).write(to: audio)
        store.freeSpace = { 1024 }
        #expect(throws: ImportError.self) { try store.importFile(audio) }
        #expect(store.files.isEmpty)
        let message = ImportError.notEnoughSpace(needed: 300 * 1_048_576, free: 1024).errorDescription ?? ""
        #expect(message.contains("Not enough free space"))
    }

    @Test func aFailedFinalMoveLeavesOnlyTheOriginalImport() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let imported = root.appendingPathComponent("Imported")
        try FileManager.default.createDirectory(at: imported, withIntermediateDirectories: true)
        // The 255-byte name fits, but adding " 2" makes the final destination too long.
        let name = String(repeating: "a", count: 251) + ".mp3"
        let original = imported.appendingPathComponent(name)
        let originalData = Data(repeating: 1, count: 1000)
        try originalData.write(to: original)
        let source = root.appendingPathComponent(name)
        try Data(repeating: 2, count: 2000).write(to: source)

        let store = ImportedFilesStore(directory: imported)
        store.freeSpace = { nil }

        #expect(throws: ImportError.self) { try store.importFile(source) }
        let left = try FileManager.default.contentsOfDirectory(atPath: imported.path)
        #expect(left == [name], "only the original import remains, with no hidden staging file")
        #expect(try Data(contentsOf: original) == originalData)
    }

    @Test func aLaterSuccessInABatchKeepsTheEarlierFailure() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        store.freeSpace = { 200 * 1_048_576 + 1_500 }   // room for the small file only
        let big = root.appendingPathComponent("big.mp3"), small = root.appendingPathComponent("small.mp3")
        try Data(repeating: 1, count: 2000).write(to: big)
        try Data(repeating: 2, count: 1000).write(to: small)

        store.importAll([big, small])
        #expect(store.files.map(\.name) == ["small.mp3"])
        let error = try #require(store.lastError, "the failed file is still reported after the next one succeeds")
        #expect(error.contains("big.mp3"))
        #expect(error.contains("Not enough free space"))
        #expect(!error.contains("small.mp3"))

        store.importAll([small])
        #expect(store.lastError == nil, "a batch with no failures clears the error")
    }

    @Test func aBatchReportsStagingAndImportFailuresTogether() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        store.freeSpace = { 200 * 1_048_576 + 1_500 }
        let big = root.appendingPathComponent("big.mp3"), small = root.appendingPathComponent("small.mp3")
        try Data(repeating: 1, count: 2000).write(to: big)
        try Data(repeating: 2, count: 1000).write(to: small)
        store.lastError = "Earlier import failed"

        store.importBatch([.stagingFailure(name: "offline.mp3", message: "File unavailable"), .file(big), .file(small)])

        let error = try #require(store.lastError)
        let lines = error.components(separatedBy: "\n")
        #expect(lines.count == 2)
        #expect(lines.first == "offline.mp3: File unavailable")
        #expect(lines.last?.hasPrefix("big.mp3: Not enough free space") == true)
        #expect(store.files.map(\.name) == ["small.mp3"])
    }

    #if os(iOS)
    @Test func overlappingDropsPublishTheirOwnReports() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        store.freeSpace = { 200 * 1_048_576 + 1_500 }
        let big = root.appendingPathComponent("big.mp3"), small = root.appendingPathComponent("small.mp3")
        try Data(repeating: 1, count: 2000).write(to: big)
        try Data(repeating: 2, count: 1000).write(to: small)
        let (ready, releaseSmallFile) = AsyncStream<Void>.makeStream()
        defer { releaseSmallFile.finish() }
        let (completedDrops, completion) = AsyncStream<Int>.makeStream()
        let timeout = Task {
            try? await Task.sleep(for: .seconds(5))
            completion.finish()
        }
        defer { timeout.cancel() }

        PadDrop.receiveAudioBatch([audioProvider(named: "offline"), audioProvider(named: "big", url: big)]) { items in
            store.importBatch(items)
            completion.yield(1)
        }
        PadDrop.receiveAudioBatch([audioProvider(named: "small", url: small, ready: ready)]) { items in
            store.importBatch(items)
            completion.yield(2)
        }

        var reports = completedDrops.makeAsyncIterator()
        let first = await reports.next()
        try #require(first == 1, "The first drop finishes while the second is still loading")
        let error = try #require(store.lastError)
        let lines = error.components(separatedBy: "\n")
        #expect(lines.count == 2)
        #expect(lines.first?.hasPrefix("offline.mp3: The dropped file couldn’t be loaded") == true)
        #expect(lines.last?.hasPrefix("big.mp3: Not enough free space") == true)

        releaseSmallFile.finish()
        let second = await reports.next()
        try #require(second == 2, "The second drop finishes after its file is available")
        #expect(store.files.map(\.name) == ["small.mp3"])
        #expect(store.lastError == nil)
    }

    @Test func aDropReportsAStagingCopyFailureByName() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = root.appendingPathComponent("missing.mp3")

        let item = PadDrop.stageAudio(missing, suggestedName: "Episode 1", type: "public.mp3", loadError: nil)

        guard case .stagingFailure(let name, let message) = item else {
            Issue.record("Expected a staging failure")
            return
        }
        #expect(name == "Episode 1.mp3")
        #expect(message.hasPrefix("The dropped file couldn’t be copied"))
    }

    @Test func aFileURLDropReportsAnUnavailableSourceByName() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = root.appendingPathComponent("missing.wav")

        let item = PadDrop.stageFileURL(missing, suggestedName: "Episode 1", loadError: nil)

        guard case .stagingFailure(let name, let message) = item else {
            Issue.record("Expected a staging failure")
            return
        }
        #expect(name == "Episode 1.wav")
        #expect(message.hasPrefix("The dropped file couldn’t be copied"))
    }

    @Test func aDropOfOnlyAFileURLImportsTheAudioItNames() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        store.freeSpace = { 200 * 1_048_576 + 1_500 }
        let source = root.appendingPathComponent("Dropped from")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let wav = source.appendingPathComponent("host-a.wav"), notes = source.appendingPathComponent("notes.txt")
        let folder = source.appendingPathComponent("session.wav", isDirectory: true)
        try Data(repeating: 3, count: 1000).write(to: wav)
        try Data("x".utf8).write(to: notes)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let wavProvider = fileURLProvider(wav)
        try #require(!PadNavigation.dropAudioTypeIdentifiers.contains(where: wavProvider.hasItemConformingToTypeIdentifier),
                     "the provider carries only a file URL")
        let (finished, finish) = AsyncStream<Void>.makeStream()
        let timeout = Task {
            try? await Task.sleep(for: .seconds(5))
            finish.finish()
        }
        defer { timeout.cancel() }

        let accepted = PadDrop.receiveAudioBatch([wavProvider, fileURLProvider(notes), fileURLProvider(folder)]) { items in
            store.importBatch(items)
            finish.yield()
        }

        #expect(accepted, "a file-URL drop is taken")
        var done = finished.makeAsyncIterator()
        try #require(await done.next() != nil, "the drop finishes")
        #expect(store.files.map(\.name) == ["host-a.wav"])
        let imported = try #require(store.files.first)
        #expect(try Data(contentsOf: imported.url) == Data(repeating: 3, count: 1000))
        #expect(FileManager.default.fileExists(atPath: wav.path), "the dropped file stays where it was")
        #expect(FileManager.default.fileExists(atPath: source.path), "only the holding folder is cleaned up")
        #expect(FileManager.default.fileExists(atPath: folder.path), "the dropped folder stays where it was")
        let error = try #require(store.lastError)
        let lines = error.components(separatedBy: "\n")
        #expect(lines.count == 2)
        #expect(lines.first?.hasPrefix("notes.txt: ") == true)
        #expect(lines.first?.contains("isn't an audio file") == true)
        #expect(lines.last == "session.wav: The dropped item isn’t a regular file.")
    }

    @Test func aDropStartsLoadingTheURLObjectBeforeReturning() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let wav = root.appendingPathComponent("host-a.wav")
        let contents = Data(repeating: 3, count: 1000)
        try contents.write(to: wav)
        let provider = URLObjectProvider(object: wav as NSURL)
        try #require(provider.hasItemConformingToTypeIdentifier("public.file-url"))
        try #require(provider.canLoadObject(ofClass: URL.self))
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        store.freeSpace = { 200 * 1_048_576 + 1_500 }
        let (finished, finish) = AsyncStream<Int>.makeStream()
        let timeout = Task {
            try? await Task.sleep(for: .seconds(5))
            finish.finish()
        }
        defer { timeout.cancel() }

        let accepted = PadDrop.receiveAudioBatch([provider]) { items in
            store.importBatch(items)
            finish.yield(items.count)
        }

        #expect(accepted)
        #expect(provider.startedObjectLoad, "the URL object request starts during the drop action")
        var done = finished.makeAsyncIterator()
        try #require(await done.next() == 1, "the provider contributes one batch item")
        let imported = try #require(store.files.first)
        #expect(try Data(contentsOf: imported.url) == contents)
        #expect(store.lastError == nil)
    }

    @Test func aDropWithNeitherAudioNorAFileURLIsRefused() {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: "public.plain-text", visibility: .all) { completion in
            completion(Data("x".utf8), nil)
            return nil
        }
        #expect(!PadDrop.receiveAudioBatch([provider]) { _ in Issue.record("nothing to import") })
    }

    private func audioProvider(named name: String, url: URL? = nil, ready: AsyncStream<Void>? = nil) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = name
        provider.registerFileRepresentation(forTypeIdentifier: "public.mp3", fileOptions: [], visibility: .all) { finish in
            Task {
                if let ready {
                    for await _ in ready { break }
                }
                finish(url, false, url == nil ? CocoaError(.fileReadNoSuchFile) : nil)
            }
            return nil
        }
        return provider
    }

    /// A provider that offers a file URL as its only representation.
    private func fileURLProvider(_ url: URL) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: "public.file-url", visibility: .all) { completion in
            completion(url.dataRepresentation, nil)
            return nil
        }
        return provider
    }

    private final class URLObjectProvider: NSItemProvider, @unchecked Sendable {
        private(set) var startedObjectLoad = false

        override func loadDataRepresentation(forTypeIdentifier typeIdentifier: String,
                                             completionHandler: @escaping @Sendable (Data?, (any Error)?) -> Void) -> Progress {
            completionHandler(nil, CocoaError(.fileReadUnknown))
            return Progress(totalUnitCount: 1)
        }

        override func loadObject(ofClass aClass: any NSItemProviderReading.Type,
                                 completionHandler: @escaping @Sendable ((any NSItemProviderReading)?, (any Error)?) -> Void) -> Progress {
            startedObjectLoad = true
            return super.loadObject(ofClass: aClass, completionHandler: completionHandler)
        }
    }
    #endif
}

struct ExportsAndRestoreTests {
    @Test func atomicWriteMovesIntoPlaceAndCleansUpOnFailure() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("exports-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("episode.mp3")
        let out = try await ExportsFolder.writeAtomically(to: dest) { temp in
            try Data("mp3".utf8).write(to: temp); return temp
        }
        #expect(out == dest && FileManager.default.fileExists(atPath: dest.path))
        // AAC fallback: the writer returns an .m4a beside the temporary name
        let m4a = try await ExportsFolder.writeAtomically(to: dir.appendingPathComponent("b.mp3")) { temp in
            let w = temp.deletingPathExtension().appendingPathExtension("m4a")
            try Data("aac".utf8).write(to: w); return w
        }
        #expect(m4a.lastPathComponent == "b.m4a")
        await #expect(throws: CancellationError.self) {
            _ = try await ExportsFolder.writeAtomically(to: dir.appendingPathComponent("c.mp3")) { temp in
                try Data("half".utf8).write(to: temp); throw CancellationError()
            }
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(names == ["b.m4a", "episode.mp3"], "no partial file left behind")
    }

    @Test func atomicWriteNeverReplacesAFileThatIsAlreadyThere() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("exports-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let earlierAAC = dir.appendingPathComponent("episode.m4a"), earlierMP3 = dir.appendingPathComponent("episode.mp3")
        try Data("earlier aac".utf8).write(to: earlierAAC)
        // the MP3 name is free, the encoder falls back to AAC, and that name is taken
        let fallback = try await ExportsFolder.writeAtomically(to: earlierMP3) { temp in
            let w = temp.deletingPathExtension().appendingPathExtension("m4a")
            try Data("new aac".utf8).write(to: w); return w
        }
        #expect(fallback.lastPathComponent == "episode 2.m4a")
        #expect(try Data(contentsOf: earlierAAC) == Data("earlier aac".utf8))
        #expect(try Data(contentsOf: fallback) == Data("new aac".utf8))
        // the destination itself was taken while the job ran
        try Data("earlier mp3".utf8).write(to: earlierMP3)
        let late = try await ExportsFolder.writeAtomically(to: earlierMP3) { temp in
            try Data("new mp3".utf8).write(to: temp); return temp
        }
        #expect(late.lastPathComponent == "episode 2.mp3")
        #expect(try Data(contentsOf: earlierMP3) == Data("earlier mp3".utf8))
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(names == ["episode 2.m4a", "episode 2.mp3", "episode.m4a", "episode.mp3"])
    }

    @Test func restoresTheLastDocumentOnlyWhileItExists() throws {
        let suite = "restore-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("restore-\(UUID().uuidString).mp3")
        try Data("x".utf8).write(to: file)
        SessionRestore.save(url: file, playhead: 42.5, defaults: defaults)
        let r = try #require(SessionRestore.load(defaults: defaults))
        #expect(r.url.path == file.path && r.playhead == 42.5)
        try FileManager.default.removeItem(at: file)
        #expect(SessionRestore.load(defaults: defaults) == nil)
    }

    @Test @MainActor func leavingTheEpisodeUpdatesWhatARelaunchRestores() throws {
        let suite = "restore-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tmp = FileManager.default.temporaryDirectory
        let wav = tmp.appendingPathComponent("restore-\(UUID().uuidString).wav")
        let next = tmp.appendingPathComponent("restore-\(UUID().uuidString).mp3")
        let encoded = tmp.appendingPathComponent("restore-\(UUID().uuidString).mp3")
        defer { for url in [wav, next, encoded] { try? FileManager.default.removeItem(at: url) } }
        for url in [wav, next, encoded] { try Data("x".utf8).write(to: url) }

        let save = SaveByEncoding()
        var openURL: URL? = wav
        func startSave(for action: CastSnipApp.PendingDocumentAction) -> UUID {
            let request = UUID()
            save.begin(request, done: CastSnipApp.leaveSaveCompletion(for: action, defaults: defaults) { action in
                #expect(SessionRestore.load(defaults: defaults)?.url.path == wav.path)
                switch action {
                case .close: openURL = nil
                case .open(let url): openURL = url
                }
            })
            #expect(save.encodeStarted(request))
            return request
        }

        // The app recorded the WAV when it went to the background during encoding.
        SessionRestore.save(url: wav, playhead: 42.5, defaults: defaults)
        save.finish(startSave(for: .close), saved: false)
        #expect(openURL == wav)
        let failed = try #require(SessionRestore.load(defaults: defaults))
        #expect(failed.url.path == wav.path && failed.playhead == 42.5)

        save.finish(startSave(for: .close), written: encoded, includeTags: true)
        #expect(openURL == nil)
        #expect(SessionRestore.load(defaults: defaults) == nil)

        openURL = wav
        SessionRestore.save(url: wav, playhead: 42.5, defaults: defaults)
        save.finish(startSave(for: .open(next)), written: encoded, includeTags: true)
        #expect(openURL == next)
        let r = try #require(SessionRestore.load(defaults: defaults))
        #expect(r.url.path == next.path && r.playhead == 0)
    }
}
