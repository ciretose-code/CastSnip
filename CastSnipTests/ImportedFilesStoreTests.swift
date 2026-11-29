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
        #expect(!store.files.contains { $0.url.lastPathComponent.hasSuffix(".partial") })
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
}
