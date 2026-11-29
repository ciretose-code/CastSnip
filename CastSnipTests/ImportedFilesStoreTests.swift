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
