//
//  AircheckExporter.swift
//  CastSnip
//
//  Writes one WAV per chapter time range (chapter clips).
//

import AVFoundation
import CryptoKit
import Foundation

enum AircheckExporter {
    enum ExportError: LocalizedError {
        case emptyRange
        case unreadableSource
        case sourceChanged

        var errorDescription: String? {
            switch self {
            case .emptyRange:
                return "Chapter has no exportable time range."
            case .unreadableSource:
                return "Could not read the source audio file."
            case .sourceChanged:
                return "The file changed after the export started, so the chapter clips were not exported. Export them again."
            }
        }
    }

    static func chaptersToExport(selected: Chapter?, all: [Chapter]) -> [Chapter] {
        chaptersToExport(selected: selected.map { [$0] } ?? [], all: all)
    }

    static func chaptersToExport(selected: [Chapter], all: [Chapter]) -> [Chapter] {
        if !selected.isEmpty {
            return selected.sorted()
        }
        return all.filter { !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    static func filename(for chapter: Chapter) -> String {
        let trimmed = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = sanitized(trimmed.isEmpty ? "chapter" : trimmed)
        return "\(base)_\(chapter.startTime).wav"
    }

    static func sanitized(_ title: String) -> String {
        let illegal = CharacterSet(charactersIn: "/:\\?%*|\"<>")
            .union(.newlines)
            .union(.controlCharacters)
        let mapped = title.unicodeScalars.map { illegal.contains($0) ? Character("-") : Character($0) }
        let cleaned = String(mapped).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "chapter" : cleaned
    }

    @discardableResult
    static func export(from source: URL, chapters: [Chapter], to directory: URL) async throws -> [URL] {
        var urls: [URL] = []
        for chapter in chapters {
            urls.append(try exportChapter(from: source, chapter: chapter, to: directory))
        }
        return urls
    }

    private static var stagingDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ChapterClipExports", isDirectory: true)
    }

    struct StagedFolder {
        fileprivate let directory: URL
        fileprivate let filenames: [String]

        /// Publishes the complete folder. The caller can finish its background job in the same
        /// main-actor turn, before an expiration handler can queue a restart.
        @MainActor
        func publish(to folder: URL) throws -> [URL] {
            try Task.checkCancellation()
            let final = ImportedFilesStore.freeName(folder.lastPathComponent, in: folder.deletingLastPathComponent())
            try FileManager.default.moveItem(at: directory, to: final)
            return filenames.map { final.appendingPathComponent($0) }
        }

        func discard() {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Writes each attempt into its own folder. The caller discards it when finished.
    static func stageFolder(from source: URL, chapters: [Chapter],
                            in stagingRoot: URL = stagingDirectory) async throws -> StagedFolder {
        let directory = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let clips = try await export(from: source, chapters: chapters, to: directory)
            return StagedFolder(directory: directory, filenames: clips.map(\.lastPathComponent))
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    /// Clears unfinished exports at process launch, before any new attempts can start.
    /// Cleanup is limited to private staging because published clips folders in Exports can have any name.
    static func removeAbandonedAttempts(in stagingRoot: URL = stagingDirectory) {
        try? FileManager.default.removeItem(at: stagingRoot)
    }

    /// Hashes the bytes after any leading ID3 tag, using the same offset as `ID3Writer.mpegAudioPayload`.
    /// Mapping the file and slicing the payload avoids copying large sources into memory.
    static func audioFingerprint(of source: URL) throws -> String {
        let data = try Data(contentsOf: source, options: .alwaysMapped)
        var start = 0
        if data.count >= 10, data.prefix(3).elementsEqual("ID3".utf8) {
            start = min(10 + ID3Parser.unsynchsafe(data.subdata(in: 6..<10)), data.count)
        }
        return SHA256.hash(data: data[start..<data.count]).map { String(format: "%02x", $0) }.joined()
    }

    /// Fingerprints the source off the main actor and checks it against the original attempt on restart.
    static func checkSource(_ source: URL, expected: String?) async throws -> String {
        let found = try await Task.detached(priority: .userInitiated) { try audioFingerprint(of: source) }.value
        if let expected, found != expected { throw ExportError.sourceChanged }
        return found
    }

    private static func exportChapter(from source: URL, chapter: Chapter, to directory: URL) throws -> URL {
        let file = try AVAudioFile(forReading: source)
        let format = file.processingFormat
        let sampleRate = format.sampleRate
        guard sampleRate > 0, file.length > 0 else {
            throw ExportError.unreadableSource
        }

        let startFrame = max(0, AVAudioFramePosition((Double(chapter.startTime) / 1000.0) * sampleRate))
        let endMillis: UInt32
        if chapter.endTime == 0 {
            endMillis = UInt32((Double(file.length) / sampleRate) * 1000.0)
        } else {
            endMillis = chapter.endTime
        }
        let endFrame = min(file.length, AVAudioFramePosition((Double(endMillis) / 1000.0) * sampleRate))
        guard endFrame > startFrame else {
            throw ExportError.emptyRange
        }

        let dest = directory.appendingPathComponent(filename(for: chapter))
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }

        let out = try AVAudioFile(forWriting: dest, settings: format.settings)
        file.framePosition = startFrame
        var remaining = AVAudioFrameCount(endFrame - startFrame)
        let chunk: AVAudioFrameCount = 8192
        while remaining > 0 {
            try Task.checkCancellation()   // iPad: the system can stop an export in the background
            let count = min(chunk, remaining)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else {
                throw ExportError.unreadableSource
            }
            try file.read(into: buffer, frameCount: count)
            guard buffer.frameLength > 0 else { break }
            try out.write(from: buffer)
            remaining -= buffer.frameLength
        }
        return dest
    }
}
