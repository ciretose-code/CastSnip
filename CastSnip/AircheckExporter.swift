//
//  AircheckExporter.swift
//  CastSnip
//
//  Writes one WAV per chapter time range (chapter clips).
//

import AVFoundation
import CryptoKit
import Darwin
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
        guard !chapters.isEmpty else { return try stageFolder(in: stagingRoot) { _ in [] } }
        return try await OpenedSource(source).stageFolder(chapters: chapters, in: stagingRoot)
    }

    private static func stageFolder(in stagingRoot: URL, write: (URL) throws -> [URL]) throws -> StagedFolder {
        let directory = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let clips = try write(directory)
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

    fileprivate struct FileVersion: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: UInt64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = UInt64(info.st_size)
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    fileprivate struct Fingerprint: Equatable {
        let tag: SHA256.Digest
        let audio: SHA256.Digest
    }

    fileprivate struct SourceFile {
        let handle: FileHandle
        let version: FileVersion

        init(_ source: URL) throws {
            let handle = try FileHandle(forReadingFrom: source)
            self.version = try Self.version(of: handle)
            self.handle = handle
        }

        private static func version(of handle: FileHandle) throws -> FileVersion {
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw ExportError.unreadableSource
            }
            return FileVersion(info)
        }

        func checkUnmodified() throws {
            guard try Self.version(of: handle) == version else { throw ExportError.sourceChanged }
        }

        func checkPath(_ source: URL) throws {
            var info = stat()
            let found = source.withUnsafeFileSystemRepresentation { path in
                path.map { stat($0, &info) == 0 } ?? false
            }
            guard found, FileVersion(info) == version else { throw ExportError.sourceChanged }
        }

        /// Hashes the complete file in bounded reads, keeping the leading ID3 tag digest separate.
        func fingerprint() throws -> Fingerprint {
            try checkUnmodified()
            let header = try handle.read(upToCount: 10) ?? Data()
            let tagSize: UInt64
            if header.count == 10, header.prefix(3).elementsEqual("ID3".utf8) {
                tagSize = min(10 + UInt64(ID3Parser.unsynchsafe(header.subdata(in: 6..<10))), version.size)
            } else {
                tagSize = 0
            }
            try handle.seek(toOffset: 0)
            let tag = try hash(byteCount: tagSize)
            let audio = try hash(byteCount: version.size - tagSize)
            try checkUnmodified()
            return Fingerprint(tag: tag, audio: audio)
        }

        private func hash(byteCount: UInt64) throws -> SHA256.Digest {
            var remaining = byteCount
            var digest = SHA256()
            while remaining > 0 {
                try Task.checkCancellation()
                guard let chunk = try handle.read(upToCount: Int(min(remaining, 1_048_576))), !chunk.isEmpty else {
                    throw ExportError.sourceChanged
                }
                digest.update(data: chunk)
                remaining -= UInt64(chunk.count)
            }
            return digest.finalize()
        }
    }

    struct OpenedSource {
        private let bytes: SourceFile
        private let reader: AVAudioFile

        init(_ source: URL) throws {
            try self.init(source, bytes: SourceFile(source))
        }

        fileprivate init(_ source: URL, bytes: SourceFile) throws {
            // Check for replacement while the decoder opens the verified path.
            try bytes.checkPath(source)
            let reader = try AVAudioFile(forReading: source)
            try bytes.checkPath(source)
            self.reader = reader
            self.bytes = bytes
        }

        /// The open reader keeps every clip on the same file even if its name is replaced.
        func stageFolder(chapters: [Chapter], in stagingRoot: URL) async throws -> StagedFolder {
            try Task.checkCancellation()
            return try AircheckExporter.stageFolder(in: stagingRoot) { directory in
                let clips = try chapters.map { try exportChapter(from: reader, chapter: $0, to: directory) }
                try bytes.checkUnmodified()
                return clips
            }
        }
    }

    @MainActor
    final class FolderExport {
        private let source: URL
        private let chapters: [Chapter]
        private let originalVersion: FileVersion
        private let originalFingerprint: Task<Fingerprint, Error>
        private var savedTag: SHA256.Digest?

        init(from source: URL, chapters: [Chapter]) throws {
            // Pin the original before the job can expire, even if hashing has yet to start.
            let original = try SourceFile(source)
            self.source = source
            self.chapters = chapters.map { Chapter(title: $0.title, startTime: $0.startTime, endTime: $0.endTime) }
            originalVersion = original.version
            originalFingerprint = Task.detached(priority: .userInitiated) { try original.fingerprint() }
        }

        func didSaveTags(_ tag: Data, to url: URL) {
            guard source.standardizedFileURL == url.standardizedFileURL else { return }
            savedTag = SHA256.hash(data: tag)
        }

        func start(using backgroundWork: BackgroundWork, to folder: URL, in stagingRoot: URL = stagingDirectory,
                   completion: @escaping (Result<[URL], Error>) -> Void) {
            start(using: backgroundWork, to: folder, in: stagingRoot, restarting: false, completion: completion)
        }

        private func start(using backgroundWork: BackgroundWork, to folder: URL, in stagingRoot: URL,
                           restarting: Bool, completion: @escaping (Result<[URL], Error>) -> Void) {
            var work: Task<Void, Never>?
            let job = backgroundWork.begin("Exporting chapter clips", cancel: { work?.cancel() }, resume: {
                self.start(using: backgroundWork, to: folder, in: stagingRoot, restarting: true, completion: completion)
            })
            work = Task { @MainActor in
                guard backgroundWork.running.contains(where: { $0 === job }) else { return }
                do {
                    let opened = try await openVerifiedSource(restarting: restarting)
                    let staged = try await opened.stageFolder(chapters: chapters, in: stagingRoot)
                    defer { staged.discard() }
                    let clips = try staged.publish(to: folder)
                    backgroundWork.end(job)
                    completion(.success(clips))
                } catch {
                    // An expired attempt leaves completion to its replacement.
                    guard !Task.isCancelled else { return }
                    backgroundWork.end(job, success: false)
                    completion(.failure(error))
                }
            }
        }

        func openVerifiedSource(restarting: Bool) async throws -> OpenedSource {
            let expected = try await originalFingerprint.value
            try Task.checkCancellation()
            return try await Self.openSource(from: source, verifiedVersion: restarting ? nil : originalVersion,
                                             expected: expected, savedTag: savedTag)
        }

        private nonisolated static func openSource(from source: URL, verifiedVersion: FileVersion?,
                                                   expected: Fingerprint, savedTag: SHA256.Digest?) async throws -> OpenedSource {
            let current = try SourceFile(source)
            if current.version != verifiedVersion {
                let found = try current.fingerprint()
                // A save can replace the leading tag with the exact bytes CastSnip wrote.
                guard found.audio == expected.audio, found.tag == expected.tag || found.tag == savedTag else {
                    throw ExportError.sourceChanged
                }
            }
            return try OpenedSource(source, bytes: current)
        }
    }

    private static func exportChapter(from source: URL, chapter: Chapter, to directory: URL) throws -> URL {
        try exportChapter(from: AVAudioFile(forReading: source), chapter: chapter, to: directory)
    }

    private static func exportChapter(from file: AVAudioFile, chapter: Chapter, to directory: URL) throws -> URL {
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
