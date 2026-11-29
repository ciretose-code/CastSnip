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

    /// Audio types CastSnip opens.
    static let audioTypes: [UTType] = [.mp3, .wav, .aiff, .mpeg4Audio]
    static let audioExtensions: Set<String> = ["mp3", "wav", "wave", "aif", "aiff", "aifc", "m4a"]

    let directory: URL
    private(set) var files: [ImportedFile] = []
    /// The last import's error, for the Imported list to show.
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

    static func isAudio(_ url: URL) -> Bool {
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
        // Open in… may hand over a copy in Documents/Inbox: it's ours to remove once imported
        if source.standardizedFileURL.deletingLastPathComponent().lastPathComponent == "Inbox",
           source.standardizedFileURL.path.hasPrefix(directory.deletingLastPathComponent().standardizedFileURL.path) {
            try? FileManager.default.removeItem(at: source)
        }
        lastError = nil
        reload()
        return url
    }

    private func copyIn(_ readable: URL, name: String) throws -> URL {
        // file attributes, not URL resource values (URLs cache those per instance)
        func fileSize(_ u: URL) -> Int64? { (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? NSNumber)?.int64Value }
        let size = fileSize(readable) ?? 0
        let existing = directory.appendingPathComponent(name)
        if let s = fileSize(existing), s == size, size > 0 {
            return existing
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
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var candidate = dir.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return candidate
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
            let final = written == temp ? dest : dest.deletingPathExtension().appendingPathExtension(written.pathExtension)
            if FileManager.default.fileExists(atPath: final.path) { try FileManager.default.removeItem(at: final) }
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

    /// The last document, if it still exists.
    static func load(defaults: UserDefaults = .standard) -> (url: URL, playhead: Double)? {
        guard let path = defaults.string(forKey: pathKey), FileManager.default.fileExists(atPath: path) else { return nil }
        return (URL(fileURLWithPath: path), defaults.double(forKey: playheadKey))
    }
}
