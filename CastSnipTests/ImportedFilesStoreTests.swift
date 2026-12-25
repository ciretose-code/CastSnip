//
//  ImportedFilesStoreTests.swift
//  CastSnipTests
//

import Foundation
import Testing
@testable import CastSnip

/// Holds a coordinated write until `release()` or five seconds pass. A coordinated read
/// waits as it would for a provider that is still downloading the file.
private final class CoordinatedWriteHold: @unchecked Sendable {
    private let held = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var coordinationError: (any Error)?
    private var expired = false
    var timedOut: Bool { lock.withLock { expired } }

    init(_ url: URL) throws {
        Thread.detachNewThread { [self] in
            var started = false
            var error: NSError?
            NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &error) { _ in
                started = true
                held.signal()
                let result = released.wait(timeout: .now() + 60)
                lock.withLock { expired = result == .timedOut }
            }
            if !started {
                lock.withLock { coordinationError = error ?? CocoaError(.fileWriteUnknown) }
                held.signal()
            }
        }
        try #require(held.wait(timeout: .now() + 5) == .success, "the coordinated write starts")
        if let error = lock.withLock({ coordinationError }) { throw error }
    }

    func release() { released.signal() }
}

@MainActor
struct ImportedFilesStoreTests {
    private func temp() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func inode(_ u: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: u.path)[.systemFileNumber] as? Int
    }

    private func waitForImport(_ store: ImportedFilesStore) async {
        for _ in 0..<1000 where store.importing.isEmpty { await Task.yield() }
    }

    @Test func importingTheSameFileAgainKeepsBoth() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        store.freeSpace = { nil }
        let source = root.appendingPathComponent("episode_1.mp3")
        let bytes = Data(repeating: 1, count: 1000)
        try bytes.write(to: source)

        let first = try await store.importFile(source)
        #expect(first == store.directory.appendingPathComponent("episode_1.mp3"))
        #expect(FileManager.default.fileExists(atPath: source.path), "the source stays")
        #expect(store.files.map(\.url) == [first])

        let second = try await store.importFile(source)
        let third = try await store.importFile(source)
        #expect(second.lastPathComponent == "episode_1 copy.mp3")
        #expect(third.lastPathComponent == "episode_1 copy 2.mp3")
        for url in [first, second, third] {
            #expect(try Data(contentsOf: url) == bytes)
        }
        #expect(Set(store.files.map(\.url)) == [first, second, third])
        #expect(try await store.importFile(first) == first)

        store.remove(try #require(store.files.first { $0.url == third }))
        #expect(Set(store.files.map(\.url)) == [first, second])
        let names = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
        #expect(Set(names) == Set(store.files.map(\.name)), "hidden files included")
    }

    @Test func importingNeverReplacesTheOpenEpisode() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let imported = root.appendingPathComponent("Imported")
        try FileManager.default.createDirectory(at: imported, withIntermediateDirectories: true)
        let open = imported.appendingPathComponent("episode.mp3")
        let source = root.appendingPathComponent("episode.mp3")
        let old = Data(repeating: 1, count: 1000), new = Data(repeating: 2, count: 1000)
        try old.write(to: open)
        let openInode = try #require(try inode(open))
        let modified = try #require(FileManager.default.attributesOfItem(atPath: open.path)[.modificationDate] as? Date)
        let store = ImportedFilesStore(directory: imported)
        store.freeSpace = { nil }

        try old.write(to: source)
        let first = try await store.importFile(source)
        #expect(first.lastPathComponent == "episode copy.mp3")
        #expect(try Data(contentsOf: first) == old)
        try new.write(to: source)
        let second = try await store.importFile(source)
        #expect(second.lastPathComponent == "episode copy 2.mp3")
        #expect(try Data(contentsOf: second) == new)
        #expect(try Data(contentsOf: open) == old)
        #expect(try inode(open) == openInode)
        #expect(try FileManager.default.attributesOfItem(atPath: open.path)[.modificationDate] as? Date == modified)
        #expect(store.files.count == 3)
    }

    @Test func anExternalSourceIsOnlyRead() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        store.freeSpace = { nil }
        let source = root.appendingPathComponent("episode.mp3")
        let bytes = Data(repeating: 1, count: 1000)
        try bytes.write(to: source)
        let sourceInode = try #require(try inode(source))
        let modified = try #require(FileManager.default.attributesOfItem(atPath: source.path)[.modificationDate] as? Date)

        let copy = try await store.importFile(source)

        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(try Data(contentsOf: source) == bytes)
        #expect(try inode(source) == sourceInode)
        #expect(try FileManager.default.attributesOfItem(atPath: source.path)[.modificationDate] as? Date == modified)
        let copyInode = try #require(try inode(copy))
        #expect(copyInode != sourceInode)
    }

    @Test func theAppsOwnInboxCopyIsMovedIn() async throws {
        let root = try temp()   // stands for Documents: Imported and Inbox sit side by side in it
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        store.freeSpace = { nil }
        let inbox = root.appendingPathComponent("Inbox"), elsewhere = root.appendingPathComponent("Shared/Inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)

        let handedOver = inbox.appendingPathComponent("a.mp3")
        try Data(repeating: 1, count: 500).write(to: handedOver)
        let inboxInode = try #require(try inode(handedOver))
        let a = try await store.importFile(handedOver)
        #expect(!FileManager.default.fileExists(atPath: handedOver.path), "Open in's copy moves to Imported")
        #expect(try inode(a) == inboxInode)
        #expect(try Data(contentsOf: a) == Data(repeating: 1, count: 500))
        #expect(store.importing.isEmpty)

        let users = elsewhere.appendingPathComponent("b.mp3")
        try Data(repeating: 3, count: 500).write(to: users)
        try await store.importFile(users)
        #expect(FileManager.default.fileExists(atPath: users.path), "a folder that is only named Inbox keeps its file")
        #expect(try Data(contentsOf: users) == Data(repeating: 3, count: 500))

        // An Inbox copy with the same name and size moves into Imported under a new name.
        try Data(repeating: 9, count: 500).write(to: handedOver)
        let again = try await store.importFile(handedOver)
        #expect(again.lastPathComponent == "a copy.mp3")
        #expect(try Data(contentsOf: again) == Data(repeating: 9, count: 500))
        #expect(!FileManager.default.fileExists(atPath: handedOver.path))

        store.freeSpace = { 1024 }
        let lowSpace = inbox.appendingPathComponent("c.mp3")
        let bytes = Data(repeating: 5, count: 500)
        try bytes.write(to: lowSpace)
        await #expect(throws: ImportError.self) { try await store.importFile(lowSpace) }
        #expect(FileManager.default.fileExists(atPath: lowSpace.path))
        #expect(try Data(contentsOf: lowSpace) == bytes)
    }

    @Test func refusesNonAudioAndLowSpace() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        let text = root.appendingPathComponent("notes.txt")
        try Data("x".utf8).write(to: text)
        await #expect(throws: ImportError.notAudio("notes.txt")) { try await store.importFile(text) }

        let audio = root.appendingPathComponent("a.wav")
        try Data(repeating: 0, count: 10).write(to: audio)
        store.freeSpace = { 1024 }
        await #expect(throws: ImportError.self) { try await store.importFile(audio) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory.path).isEmpty,
                "no staging file after a failed import, hidden files included")
        #expect(store.files.isEmpty)
        let message = ImportError.notEnoughSpace(needed: 300 * 1_048_576, free: 1024).errorDescription ?? ""
        #expect(message.contains("Not enough free space"))
    }

    @Test func aFailedFinalMoveLeavesOnlyTheOriginalImport() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let imported = root.appendingPathComponent("Imported")
        try FileManager.default.createDirectory(at: imported, withIntermediateDirectories: true)
        // The 255-byte name fits, but adding " copy" makes the final destination too long.
        let name = String(repeating: "a", count: 251) + ".mp3"
        let original = imported.appendingPathComponent(name)
        let originalData = Data(repeating: 1, count: 1000)
        try originalData.write(to: original)
        let source = root.appendingPathComponent(name)
        try Data(repeating: 2, count: 2000).write(to: source)

        let store = ImportedFilesStore(directory: imported)
        store.freeSpace = { nil }

        await #expect(throws: ImportError.self) { try await store.importFile(source) }
        let left = try FileManager.default.contentsOfDirectory(atPath: imported.path)
        #expect(left == [name], "only the original import remains, with no hidden staging file")
        #expect(try Data(contentsOf: original) == originalData)
    }

    @Test func aLaterSuccessInABatchKeepsTheEarlierFailure() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        store.freeSpace = { 200 * 1_048_576 + 1_500 }   // room for the small file only
        let big = root.appendingPathComponent("big.mp3"), small = root.appendingPathComponent("small.mp3")
        try Data(repeating: 1, count: 2000).write(to: big)
        try Data(repeating: 2, count: 1000).write(to: small)

        await store.importAll([big, small])
        #expect(store.files.map(\.name) == ["small.mp3"])
        let error = try #require(store.lastError, "the failed file is still reported after the next one succeeds")
        #expect(error.contains("big.mp3"))
        #expect(error.contains("Not enough free space"))
        #expect(!error.contains("small.mp3"))

        await store.importAll([small])
        #expect(Set(store.files.map(\.name)) == ["small.mp3", "small copy.mp3"])
        #expect(store.lastError == nil, "a batch with no failures clears the error")
    }

    @Test func aBatchReportsStagingAndImportFailuresTogether() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        store.freeSpace = { 200 * 1_048_576 + 1_500 }
        let big = root.appendingPathComponent("big.mp3"), small = root.appendingPathComponent("small.mp3")
        try Data(repeating: 1, count: 2000).write(to: big)
        try Data(repeating: 2, count: 1000).write(to: small)
        store.lastError = "Earlier import failed"

        await store.importBatch([.stagingFailure(name: "offline.mp3", message: "File unavailable"), .file(big), .file(small)])

        let error = try #require(store.lastError)
        let lines = error.components(separatedBy: "\n")
        #expect(lines.count == 2)
        #expect(lines.first == "offline.mp3: File unavailable")
        #expect(lines.last?.hasPrefix("big.mp3: Not enough free space") == true)
        #expect(store.files.map(\.name) == ["small.mp3"])
    }

    @Test func aSlowCoordinatedReadLeavesTheMainActorFree() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        store.freeSpace = { nil }
        let source = root.appendingPathComponent("slow.mp3")
        try Data(repeating: 4, count: 1000).write(to: source)
        let hold = try CoordinatedWriteHold(source)
        defer { hold.release() }
        let task = Task { try await store.importFile(source) }

        await waitForImport(store)
        #expect(store.importing.map(\.name) == ["slow.mp3"], "the import shows as running while its read waits")
        #expect(store.files.isEmpty)
        // A file takes the first name while the import is waiting, so the import uses the next name.
        let taken = store.directory.appendingPathComponent("slow.mp3")
        try Data(repeating: 5, count: 10).write(to: taken)
        hold.release()
        let url = try await task.value

        #expect(!hold.timedOut, "released from the main actor while the read waited")
        #expect(url == store.directory.appendingPathComponent("slow copy.mp3"))
        #expect(Set(store.files.map(\.url)) == [url, taken], "listed URLs equal the returned one")
        #expect(try Data(contentsOf: url) == Data(repeating: 4, count: 1000))
        #expect(try Data(contentsOf: taken) == Data(repeating: 5, count: 10))
        #expect(store.importing.isEmpty)
    }

    @Test func cancellingAnImportLeavesNoStagingFile() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        store.freeSpace = { nil }
        let source = root.appendingPathComponent("cancel.mp3")
        let bytes = Data(repeating: 4, count: 1000)
        try bytes.write(to: source)
        let hold = try CoordinatedWriteHold(source)
        defer { hold.release() }
        let task = Task { try await store.importFile(source) }

        await waitForImport(store)
        store.cancelImport(try #require(store.importing.first).id)
        #expect(store.importing.isEmpty)
        hold.release()
        await #expect(throws: CancellationError.self) { try await task.value }

        #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory.path).isEmpty, "hidden files included")
        #expect(store.files.isEmpty)
        #expect(store.lastError == nil)
        #expect(try Data(contentsOf: source) == bytes)
    }

    @Test func aCancelledImportInABatchIsNotReportedAsAFailure() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        store.freeSpace = { nil }
        let held = root.appendingPathComponent("held.mp3"), small = root.appendingPathComponent("small.mp3")
        try Data(repeating: 4, count: 1000).write(to: held)
        try Data(repeating: 5, count: 10).write(to: small)
        let hold = try CoordinatedWriteHold(held)
        defer { hold.release() }
        let batch = Task { await store.importAll([held, small]) }

        await waitForImport(store)
        let item = try #require(store.importing.first)
        try #require(item.name == "held.mp3")
        try #require(store.files.isEmpty)
        #expect(item.waitingCount == 1)
        store.cancelImport(item.id)
        #expect(store.importing.isEmpty)
        store.cancelImport(item.id)
        #expect(store.importing.isEmpty)
        #expect(!hold.timedOut)
        hold.release()
        await batch.value

        #expect(store.files.isEmpty)
        #expect(store.lastError == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory.path).isEmpty)
    }

    @Test func cancellingABatchKeepsCompletedFilesAndFailures() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        store.freeSpace = { nil }
        let inbox = root.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let finished = inbox.appendingPathComponent("finished.mp3")
        let invalid = root.appendingPathComponent("notes.txt")
        let held = root.appendingPathComponent("held.mp3")
        let waiting = root.appendingPathComponent("waiting.mp3")
        let last = root.appendingPathComponent("last.mp3")
        for url in [finished, invalid, held, waiting, last] {
            try Data(repeating: 1, count: 10).write(to: url)
        }
        let hold = try CoordinatedWriteHold(held)
        defer { hold.release() }
        let batch = Task {
            await store.importBatch([.file(finished), .file(invalid), .file(held), .file(waiting),
                                     .stagingFailure(name: "offline.mp3", message: "File unavailable"), .file(last)])
        }

        await waitForImport(store)
        let item = try #require(store.importing.first)
        try #require(item.name == "held.mp3")
        try #require(store.files.map { $0.name } == ["finished.mp3"])
        #expect(item.waitingCount == 2)
        store.cancelImport(item.id)
        #expect(store.importing.isEmpty)
        #expect(!hold.timedOut)
        hold.release()
        await batch.value

        #expect(store.files.map { $0.name } == ["finished.mp3"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory.path) == ["finished.mp3"])
        let lines = try #require(store.lastError).components(separatedBy: "\n")
        #expect(lines == ["notes.txt: \(ImportError.notAudio("notes.txt").localizedDescription)",
                          "offline.mp3: File unavailable"])
    }

    @Test func cancellingOneBatchLeavesOtherImportsRunning() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        store.freeSpace = { nil }
        let held = root.appendingPathComponent("held.mp3")
        let waiting = root.appendingPathComponent("waiting.mp3")
        let other = root.appendingPathComponent("other.mp3")
        let otherWaiting = root.appendingPathComponent("other-waiting.mp3")
        let single = root.appendingPathComponent("single.mp3")
        for url in [held, waiting, other, otherWaiting, single] {
            try Data(repeating: 1, count: 10).write(to: url)
        }
        let hold = try CoordinatedWriteHold(held)
        defer { hold.release() }
        let otherHold = try CoordinatedWriteHold(other)
        defer { otherHold.release() }
        let singleHold = try CoordinatedWriteHold(single)
        defer { singleHold.release() }
        let batch = Task { await store.importAll([held, waiting]) }
        let otherBatch = Task { await store.importAll([other, otherWaiting]) }
        let singleImport = Task { try await store.importFile(single) }

        for _ in 0..<1000 where store.importing.count < 3 { await Task.yield() }
        try #require(Set(store.importing.map { $0.name }) == ["held.mp3", "other.mp3", "single.mp3"])
        let item = try #require(store.importing.first { $0.name == "held.mp3" })
        let otherItem = try #require(store.importing.first { $0.name == "other.mp3" })
        let singleItem = try #require(store.importing.first { $0.name == "single.mp3" })
        #expect(otherItem.waitingCount == 1)
        #expect(singleItem.waitingCount == 0)
        store.cancelImport(item.id)
        store.cancelImport(item.id)
        #expect(Set(store.importing.map { $0.id }) == [otherItem.id, singleItem.id])
        hold.release()
        otherHold.release()
        singleHold.release()
        await batch.value
        await otherBatch.value
        _ = try await singleImport.value

        #expect(Set(store.files.map { $0.name }) == ["other.mp3", "other-waiting.mp3", "single.mp3"])
        #expect(store.importing.isEmpty)
        #expect(store.lastError == nil)
    }

    @Test func aSymlinkedImportedFolderListsTheURLsImportReturns() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("Real Imported", isDirectory: true)
        let imported = root.appendingPathComponent("Imported", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: imported, withDestinationURL: real)
        let store = ImportedFilesStore(directory: imported)
        store.freeSpace = { nil }
        let source = root.appendingPathComponent("a.mp3")
        try Data(repeating: 4, count: 1000).write(to: source)

        let url = try await store.importFile(source)
        #expect(url == store.directory.appendingPathComponent("a.mp3"))
        #expect(store.files.map(\.url) == [url])
        store.reload()
        #expect(store.files.map(\.url) == [url])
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
            await store.importBatch(items)
            completion.yield(1)
        }
        PadDrop.receiveAudioBatch([audioProvider(named: "small", url: small, ready: ready)]) { items in
            await store.importBatch(items)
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
            await store.importBatch(items)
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
            await store.importBatch(items)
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

    @Test func aDropOnTheEditorOpensTheImportedCopy() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ImportedFilesStore(directory: root.appendingPathComponent("Imported"))
        store.freeSpace = { nil }
        let mp3 = root.appendingPathComponent("source.mp3")
        let bytes = Data(repeating: 3, count: 1000)
        try bytes.write(to: mp3)
        let (urls, opened) = AsyncStream<URL>.makeStream()
        let timeout = Task {
            try? await Task.sleep(for: .seconds(5))
            opened.finish()
        }
        defer { timeout.cancel() }

        PadDrop.receiveAudio([audioProvider(named: "drop", url: mp3)], into: store) {
            opened.yield($0)
        } failed: {
            Issue.record("import failed: \($0)")
            opened.finish()
        }

        var iterator = urls.makeAsyncIterator()
        let url = try #require(await iterator.next(), "the drop opens an imported file")
        #expect(url == store.directory.appendingPathComponent("drop.mp3"))
        #expect(store.files.map(\.url) == [url])
        #expect(try Data(contentsOf: url) == bytes)
        #expect(FileManager.default.fileExists(atPath: mp3.path))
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

    @Test(arguments: [false, true])
    func restoresOldAbsoluteContainerPathsOnlyWhenTheirFilesExist(privateVar: Bool) throws {
        let suite = "restore-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("episode.wav")
        try Data([0]).write(to: file)
        let old = (privateVar ? "/private/var" : "/var") + "/mobile/Containers/Data/Application/\(UUID().uuidString)/episode.wav"
        let paths = ContainerPaths(home: home.path)
        try #require(old != file.path && !FileManager.default.fileExists(atPath: old))
        defaults.set(old, forKey: "sessionRestore.path")
        defaults.set(2.5, forKey: "sessionRestore.playhead")
        #expect(SessionRestore.load(defaults: defaults, paths: paths)?.url == file)
        #expect(SessionRestore.load(defaults: defaults, paths: paths)?.playhead == 2.5)
        #expect(paths.resolve("/external/episode.wav") == "/external/episode.wav")
        #expect(paths.resolve(old + ".missing") == old + ".missing")
        SessionRestore.save(url: file, playhead: 3, defaults: defaults, paths: paths)
        #expect(defaults.string(forKey: "sessionRestore.path") == "container:/episode.wav")
        try FileManager.default.removeItem(at: file)
        #expect(SessionRestore.load(defaults: defaults, paths: paths) == nil)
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
