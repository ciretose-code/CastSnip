//
//  ImportedFilesStore.swift
//  CastSnip
//
//  iPad: audio copied into the app (Documents/Imported, visible in Files under
//  On My iPad › CastSnip). Files arrive one at a time from Open in… / Share (Google Drive),
//  the Files picker or a drop. They are copied because a Drive or iCloud file can be evicted
//  or go offline later. The Imported list shows them; two of them become a multitrack edit's
//  host tracks, one of them opens in the metadata editor.
//

import Foundation
import Observation
import UniformTypeIdentifiers

struct ImportedFile: Identifiable, Equatable, Sendable {
    var url: URL
    var size: Int64
    var added: Date
    var id: URL { url }
    var name: String { url.lastPathComponent }
}

enum ImportError: LocalizedError, Equatable {
    case notAudio(String)
    case notEnoughSpace(needed: Int64, free: Int64)
    case copyFailed(String)

    var errorDescription: String? {
        switch self {
        case .notAudio(let name): "\(name) isn't an audio file CastSnip can open (MP3, WAV, AIFF or M4A)."
        case .notEnoughSpace(let needed, let free):
            "Not enough free space on this iPad to import this file: it needs about \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)), "
                + "and \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) is free. Delete imported episodes you've finished, or free up space in Settings."
        case .copyFailed(let why): "The file couldn't be copied into CastSnip: \(why)"
        }
    }
}

@MainActor
@Observable
final class ImportedFilesStore {
    static let shared = ImportedFilesStore()

    enum BatchItem: Sendable {
        case file(URL)
        case stagingFailure(name: String, message: String)
    }

    /// Audio types CastSnip opens.
    static let audioTypes: [UTType] = [.mp3, .wav, .aiff, .mpeg4Audio]
    nonisolated static let audioExtensions: Set<String> = ["mp3", "wav", "wave", "aif", "aiff", "aifc", "m4a"]

    let directory: URL
    private(set) var files: [ImportedFile] = []
    /// The last import's errors (one line per failed file in a batch), for the Imported list to show.
    var lastError: String?
    /// A file just received from another app, shown highlighted in the Imported list.
    var highlighted: URL?

    /// Free bytes on the volume (injectable for tests).
    @ObservationIgnored var freeSpace: () -> Int64? = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let values = try? docs.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Imported", isDirectory: true)
        reload()
    }

    nonisolated static func isAudio(_ url: URL) -> Bool {
        audioExtensions.contains(url.pathExtension.lowercased())
    }

    /// True when `url` is already one of the imported copies.
    func contains(_ url: URL) -> Bool {
        url.standardizedFileURL.deletingLastPathComponent().path == directory.standardizedFileURL.path
    }

    func reload() {
        let keys: [URLResourceKey] = [.fileSizeKey, .creationDateKey]
        let items = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys,
                                                                   options: [.skipsHiddenFiles])) ?? []
        files = items.filter(Self.isAudio).map { u in
            let v = try? u.resourceValues(forKeys: Set(keys))
            return ImportedFile(url: u, size: Int64(v?.fileSize ?? 0), added: v?.creationDate ?? .distantPast)
        }
        .sorted { $0.added != $1.added ? $0.added > $1.added : $0.name < $1.name }
    }

    /// Copies `source` in (reading it through file coordination, so a Drive or iCloud file is
    /// downloaded first). An identical file (same name and size) that's already imported is reused.
    @discardableResult
    func importFile(_ source: URL) throws -> URL {
        try importFile(source, clearingErrorOnSuccess: true)
    }

    @discardableResult
    private func importFile(_ source: URL, clearingErrorOnSuccess: Bool) throws -> URL {
        if contains(source) { return source }
        guard Self.isAudio(source) else { throw ImportError.notAudio(source.lastPathComponent) }
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var result: Result<URL, Error> = .failure(ImportError.copyFailed("no access"))
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: source, options: .withoutChanges, error: &coordinationError) { readable in
            result = Result { try self.copyIn(readable, name: source.lastPathComponent) }
        }
        if let coordinationError { throw ImportError.copyFailed(coordinationError.localizedDescription) }
        let url = try result.get()
        // Open in… hands over a copy in the app's own Documents/Inbox: that one is ours to remove
        // once imported. A folder that only happens to be called Inbox is left alone.
        let inbox = directory.deletingLastPathComponent().appendingPathComponent("Inbox", isDirectory: true)
        if source.standardizedFileURL.deletingLastPathComponent().path == inbox.standardizedFileURL.path {
            try? FileManager.default.removeItem(at: source)
        }
        if clearingErrorOnSuccess { lastError = nil }
        reload()
        return url
    }

    /// Imports each of `urls` and reports failed files one per line in `lastError`.
    func importAll(_ urls: [URL]) {
        importBatch(urls.map { .file($0) })
    }

    /// Imports the staged files and publishes one report for all failures in this batch.
    func importBatch(_ items: [BatchItem]) {
        var failures: [String] = []
        for item in items {
            switch item {
            case .file(let url):
                do {
                    try importFile(url, clearingErrorOnSuccess: false)
                } catch {
                    failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
                }
            case .stagingFailure(let name, let message):
                failures.append("\(name): \(message)")
            }
        }
        lastError = failures.isEmpty ? nil : failures.joined(separator: "\n")
    }

    private func copyIn(_ readable: URL, name: String) throws -> URL {
        // file attributes, not URL resource values (URLs cache those per instance)
        func fileSize(_ u: URL) -> Int64? { (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? NSNumber)?.int64Value }
        let size = fileSize(readable) ?? 0
        // The same file again is reused, under whichever name an earlier import gave it. Same name
        // and size is not enough to call it the same: a new export of an episode at a constant
        // bitrate has both, so the bytes are compared.
        var n = 1
        while size > 0 {
            let earlier = Self.numbered(name, n, in: directory)
            guard FileManager.default.fileExists(atPath: earlier.path) else { break }
            if fileSize(earlier) == size, FileManager.default.contentsEqual(atPath: earlier.path, andPath: readable.path) {
                return earlier
            }
            n += 1
        }
        // the copy plus room for the decoded track cache and an export (about 3x a compressed file)
        let needed = size + max(size * 2, 200 * 1_048_576)
        if let free = freeSpace(), free < needed { throw ImportError.notEnoughSpace(needed: needed, free: free) }
        let target = Self.freeName(name, in: directory)
        let partial = directory.appendingPathComponent(".\(UUID().uuidString).partial")
        do {
            try FileManager.default.copyItem(at: readable, to: partial)
            try FileManager.default.moveItem(at: partial, to: target)   // never a half-copied file in the list
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw ImportError.copyFailed(error.localizedDescription)
        }
        return target
    }

    /// Deletes an imported file.
    func remove(_ file: ImportedFile) {
        try? FileManager.default.removeItem(at: file.url)
        reload()
    }

    /// `name`, or `name 2`, `name 3` … when taken.
    nonisolated static func freeName(_ name: String, in dir: URL) -> URL {
        var n = 1
        while FileManager.default.fileExists(atPath: numbered(name, n, in: dir).path) { n += 1 }
        return numbered(name, n, in: dir)
    }

    /// The `n`th name for `name` in `dir`: `name` itself, then `name 2`, `name 3` ….
    nonisolated static func numbered(_ name: String, _ n: Int, in dir: URL) -> URL {
        guard n > 1 else { return dir.appendingPathComponent(name) }
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        return dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
    }
}

/// Where the iPad app writes what it makes: Documents/Exports (Files › On My iPad › CastSnip).
enum ExportsFolder {
    static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Exports", isDirectory: true)
    }

    /// A free file name for `name` in Exports (created if needed).
    static func destination(for name: String) throws -> URL {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return ImportedFilesStore.freeName(name, in: url)
    }

    /// Writes through a temporary name in the same folder and moves the result into place, so
    /// a job stopped part-way never leaves a half-written file under the real name.
    static func writeAtomically(to dest: URL, _ write: (URL) async throws -> URL) async throws -> URL {
        let dir = dest.deletingLastPathComponent()
        let temp = dir.appendingPathComponent(".partial-\(UUID().uuidString)-\(dest.lastPathComponent)")
        do {
            let written = try await write(temp)
            let wanted = written == temp ? dest : dest.deletingPathExtension().appendingPathExtension(written.pathExtension)
            // Never replace a file that is already there. `dest` was free when the job started, but
            // the writer may have fallen back to another format (whose name was never checked), or
            // another export may have finished since.
            let final = ImportedFilesStore.freeName(wanted.lastPathComponent, in: dir)
            try FileManager.default.moveItem(at: written, to: final)
            return final
        } catch {
            try? FileManager.default.removeItem(at: temp)
            try? FileManager.default.removeItem(at: temp.deletingPathExtension().appendingPathExtension("m4a"))
            throw error
        }
    }
}

/// iPad: the document that was open, and where, so a relaunch after the system ended the app
/// reopens it at the same position.
enum SessionRestore {
    private static let pathKey = "sessionRestore.path"
    private static let playheadKey = "sessionRestore.playhead"

    static func save(url: URL?, playhead: Double, defaults: UserDefaults = .standard) {
        defaults.set(url?.path, forKey: pathKey)
        defaults.set(playhead, forKey: playheadKey)
    }

    /// After leaving the episode: the file opened instead (from the start), or nothing for Episodes.
    static func save(after action: CastSnipApp.PendingDocumentAction, defaults: UserDefaults = .standard) {
        switch action {
        case .open(let url): save(url: url, playhead: 0, defaults: defaults)
        case .close: save(url: nil, playhead: 0, defaults: defaults)
        }
    }

    /// The last document, if it still exists.
    static func load(defaults: UserDefaults = .standard) -> (url: URL, playhead: Double)? {
        guard let path = defaults.string(forKey: pathKey), FileManager.default.fileExists(atPath: path) else { return nil }
        return (URL(fileURLWithPath: path), defaults.double(forKey: playheadKey))
    }
}
