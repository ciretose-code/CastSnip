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

    /// A file still being read in (a Drive or iCloud file downloads first), shown in the
    /// Imported list with a spinner and Cancel.
    struct Importing: Identifiable, Equatable {
        let id = UUID()
        let name: String
        let waitingCount: Int
    }

    /// Audio types CastSnip opens.
    static let audioTypes: [UTType] = [.mp3, .wav, .aiff, .mpeg4Audio]
    nonisolated static let audioExtensions: Set<String> = ["mp3", "wav", "wave", "aif", "aiff", "aifc", "m4a"]

    let directory: URL
    let drafts: EditDrafts
    private(set) var files: [ImportedFile] = []
    private(set) var draftDeletionErrors: [URL: EditDrafts.ResolutionError] = [:]
    /// Imports whose file is still being read.
    private(set) var importing: [Importing] = []
    @ObservationIgnored private var cancellers: [UUID: () -> Void] = [:]
    /// The last import's errors (one line per failed file in a batch), for the Imported list to show.
    var lastError: String?
    /// A file just received from another app, shown highlighted in the Imported list.
    var highlighted: URL?
    /// Counts finished encodes. One can resolve a kept draft while the Imported list is showing.
    var encodesFinished = 0

    /// Free bytes on the volume (injectable for tests).
    @ObservationIgnored var freeSpace: () -> Int64? = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let values = try? docs.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    init(directory: URL? = nil, drafts: EditDrafts? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Imported", isDirectory: true)
        self.drafts = drafts ?? .shared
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
        // Listing a directory symlink directly returns nothing, so list its target.
        // Use only the listed names and build URLs from `directory`.
        let items = (try? FileManager.default.contentsOfDirectory(at: directory.resolvingSymlinksInPath(),
                                                                   includingPropertiesForKeys: keys,
                                                                   options: [.skipsHiddenFiles])) ?? []
        files = items.filter(Self.isAudio).map { item in
            // Match `importFile`'s URL spelling because the listing can expand /var to /private/var.
            let u = directory.appendingPathComponent(item.lastPathComponent)
            let v = try? u.resourceValues(forKeys: Set(keys))
            return ImportedFile(url: u, size: Int64(v?.fileSize ?? 0), added: v?.creationDate ?? .distantPast)
        }
        .sorted { $0.added != $1.added ? $0.added > $1.added : $0.name < $1.name }
    }

    /// Adds `source` to Imported under a free name (`name`, `name copy`, `name copy 2` …), never
    /// replacing a file that is already there. The coordinated read (a Drive or iCloud file is
    /// downloaded first) and the copy run off the main actor. Open in…'s own copy in
    /// Documents/Inbox is moved in instead. Throws `CancellationError` when cancelled.
    @discardableResult
    func importFile(_ source: URL) async throws -> URL {
        try await importFile(source, clearingErrorOnSuccess: true, waitingCount: 0)
    }

    @discardableResult
    private func importFile(_ source: URL, clearingErrorOnSuccess: Bool, waitingCount: Int) async throws -> URL {
        if contains(source) { return directory.appendingPathComponent(source.lastPathComponent) }
        guard Self.isAudio(source) else { throw ImportError.notAudio(source.lastPathComponent) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url: URL
        if isInboxCopy(source) {
            // Open in… hands over a copy in the app's own Documents/Inbox: a rename makes its
            // bytes the import. If the move fails, the Inbox file stays where it was.
            try Self.checkSpace(for: Self.fileSize(source) ?? 0, free: freeSpace())
            url = try place(source, as: source.lastPathComponent)
        } else {
            url = try await copyIn(source, waitingCount: waitingCount)
        }
        if clearingErrorOnSuccess { lastError = nil }
        reload()
        return url
    }

    /// Stops a running import (and its batch) and removes its hidden staging file after any in-progress copy ends.
    func cancelImport(_ id: Importing.ID) {
        guard let cancel = cancellers.removeValue(forKey: id) else { return }
        importing.removeAll { $0.id == id }
        cancel()
    }

    /// Identifies Open in…'s copy by checking for this app's Documents/Inbox.
    private func isInboxCopy(_ source: URL) -> Bool {
        let inbox = directory.deletingLastPathComponent().appendingPathComponent("Inbox", isDirectory: true)
        return source.standardizedFileURL.deletingLastPathComponent().path == inbox.standardizedFileURL.path
    }

    /// Imports each of `urls` and reports failed files one per line in `lastError`.
    func importAll(_ urls: [URL]) async {
        await importBatch(urls.map { .file($0) })
    }

    /// Imports the staged files and publishes one report for all failures in this batch.
    func importBatch(_ items: [BatchItem]) async {
        var failures: [String] = []
        var waitingCount = items.reduce(into: 0) { count, item in
            if case .file = item { count += 1 }
        }
        var cancelled = false
        for item in items {
            switch item {
            case .file(let url):
                guard !cancelled else { continue }
                waitingCount -= 1
                do {
                    try await importFile(url, clearingErrorOnSuccess: false, waitingCount: waitingCount)
                } catch is CancellationError {
                    cancelled = true
                } catch {
                    failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
                }
            case .stagingFailure(let name, let message):
                // Staging failures have already occurred when the batch begins.
                failures.append("\(name): \(message)")
            }
        }
        lastError = failures.isEmpty ? nil : failures.joined(separator: "\n")
    }

    /// Reads `source` off the main actor into a hidden file in Imported, then moves it to a free name.
    private func copyIn(_ source: URL, waitingCount: Int) async throws -> URL {
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let name = source.lastPathComponent
        let staging = directory.appendingPathComponent(".\(UUID().uuidString).partial")
        let coordinator = NSFileCoordinator()   // cancel() may be called from any thread
        let free = freeSpace()
        let work = Task.detached(priority: .userInitiated) {
            try Self.copy(source, to: staging, free: free, coordinator: coordinator)
        }
        let item = Importing(name: name, waitingCount: waitingCount)
        importing.append(item)
        cancellers[item.id] = {
            work.cancel()
            coordinator.cancel()
        }
        defer {
            importing.removeAll { $0.id == item.id }
            cancellers[item.id] = nil
        }
        do {
            try await work.value
            guard !work.isCancelled else { throw CancellationError() }
            return try place(staging, as: name)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw work.isCancelled ? CancellationError() : error
        }
    }

    /// The part that can wait on a download: the coordinated read and the copy to `staging`.
    nonisolated private static func copy(_ source: URL, to staging: URL, free: Int64?,
                                         coordinator: NSFileCoordinator) throws {
        try Task.checkCancellation()
        var result: Result<Void, Error> = .failure(ImportError.copyFailed("no access"))
        var coordinationError: NSError?
        coordinator.coordinate(readingItemAt: source, options: .withoutChanges, error: &coordinationError) { readable in
            result = Result {
                try Task.checkCancellation()
                try checkSpace(for: fileSize(readable) ?? 0, free: free)
                do {
                    try FileManager.default.copyItem(at: readable, to: staging)
                } catch {
                    throw ImportError.copyFailed(error.localizedDescription)
                }
            }
        }
        if let coordinationError { throw ImportError.copyFailed(coordinationError.localizedDescription) }
        try result.get()
    }

    /// Room for the copy plus the decoded track cache and an export (about 3x a compressed file).
    nonisolated private static func checkSpace(for size: Int64, free: Int64?) throws {
        let needed = size + max(size * 2, 200 * 1_048_576)
        if let free, free < needed { throw ImportError.notEnoughSpace(needed: needed, free: free) }
    }

    /// File attributes, not URL resource values (URLs cache those per instance).
    nonisolated private static func fileSize(_ u: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? NSNumber)?.int64Value
    }

    /// Moves `file` into Imported as `name`, or `name copy`, `name copy 2` … when taken. The move
    /// fails instead of replacing a file that is already there, and the next name is tried.
    private func place(_ file: URL, as name: String) throws -> URL {
        var n = 0
        while true {
            let target = directory.appendingPathComponent(Self.keepBothName(name, n))
            if renamex_np(file.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            let code = errno
            guard code == EEXIST else {
                throw ImportError.copyFailed(POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO).localizedDescription)
            }
            n += 1
        }
    }

    /// Deletes an imported file and its draft.
    func remove(_ file: ImportedFile) {
        let identity = try? drafts.identity(of: file.url)
        if (try? FileManager.default.removeItem(at: file.url)) != nil {
            draftDeletionErrors[file.url] = drafts.importedFileDeleted(at: file.url, identity: identity)
        }
        reload()
    }

    func retryDraftDeletion(for url: URL) {
        guard let error = draftDeletionErrors[url] else { return }
        draftDeletionErrors[url] = drafts.retryResolution(error)
    }

    /// Routes an Imported row tap to the editor or the current selection.
    func tapEpisode(_ file: ImportedFile, selecting: Bool, selection: inout Set<URL>, open: (URL) -> Void) {
        guard let url = PadNavigation.tap(file.url, selecting: selecting, selection: &selection) else { return }
        highlighted = nil
        open(url)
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

    /// The `n`th name for `name` when keeping both: `name` itself, then `name copy`, `name copy 2` ….
    nonisolated static func keepBothName(_ name: String, _ n: Int) -> String {
        guard n > 0 else { return name }
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        let stem = n == 1 ? "\(base) copy" : "\(base) copy \(n)"
        return ext.isEmpty ? stem : "\(stem).\(ext)"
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

    static func temporaryURL(for destination: URL) -> URL {
        destination.deletingLastPathComponent()
            .appendingPathComponent(".partial-\(UUID().uuidString)-\(destination.lastPathComponent)")
    }

    /// Writes through a temporary name in the same folder and moves the result into place, so
    /// a job stopped part-way never leaves a half-written file under the real name.
    @MainActor
    static func writeAtomically(to dest: URL, avoidingDrafts drafts: EditDrafts? = nil,
                                _ write: (URL) async throws -> URL) async throws -> URL {
        let dir = dest.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let temp = temporaryURL(for: dest)
        do {
            let written = try await write(temp)
            let wanted = written == temp ? dest : dest.deletingPathExtension().appendingPathExtension(written.pathExtension)
            // Choose the final name after encoding, using the actual output format.
            if let drafts {
                return try drafts.place(written, as: wanted.lastPathComponent, in: dir)
            }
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

/// Stable storage paths for files inside the iPad data container.
struct ContainerPaths {
    private static let prefix = "container:/"
    let home: String?

    static var appHome: String? {
        #if os(iOS)
        NSHomeDirectory()
        #else
        nil
        #endif
    }

    init(home: String? = Self.appHome) {
        self.home = home.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
    }

    private func comparable(_ path: String) -> String {
        path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path
    }

    func stored(_ path: String, requiringExistingFile: Bool = true) -> String {
        guard let home else { return path }
        let root = comparable(home) + "/"
        let resolved = comparable(resolve(path, requiringExistingFile: requiringExistingFile))
        guard resolved.hasPrefix(root) else { return path }
        return Self.prefix + resolved.dropFirst(root.count)
    }

    func resolve(_ path: String, requiringExistingFile: Bool = true) -> String {
        guard let home else { return path }
        if path.hasPrefix(Self.prefix) {
            let rest = String(path.dropFirst(Self.prefix.count))
            guard !rest.isEmpty, !rest.split(separator: "/").contains("..") else { return path }
            return home + "/" + rest
        }
        let root = comparable(home) + "/"
        if comparable(path).hasPrefix(root) {
            return home + "/" + comparable(path).dropFirst(root.count)
        }
        let marker = "/Containers/Data/Application/"
        guard path.hasPrefix("/") else { return path }
        var start = path.startIndex
        var missingCandidate: String?
        while let range = path.range(of: marker, range: start..<path.endIndex) {
            start = range.upperBound
            let parts = path[start...].split(separator: "/", maxSplits: 1)
            guard parts.count == 2, UUID(uuidString: String(parts[0])) != nil,
                  !parts[1].split(separator: "/").contains("..") else { continue }
            let candidate = home + "/" + parts[1]
            if FileManager.default.fileExists(atPath: candidate) { return candidate }
            missingCandidate = candidate
        }
        return requiringExistingFile ? path : missingCandidate ?? path
    }

    /// The spelling of a path identifies the current container only if it is already inside it.
    func isCurrentContainerPath(_ path: String) -> Bool {
        guard let home else { return false }
        return comparable(path).hasPrefix(comparable(home) + "/")
    }
}

/// iPad: what was open, so a relaunch after the app ended goes back to it: the episode and its
/// position, or the multitrack edit (whose review log holds its own view and playhead).
enum SessionRestore {
    private static let pathKey = "sessionRestore.path"
    private static let playheadKey = "sessionRestore.playhead"
    private static let multitrackKey = "sessionRestore.multitrack"

    /// The current or pending position belongs to one file in the window.
    struct Playhead {
        private var url: URL?
        private var seconds: Double = 0
        private var needsSeek = false
        private var checkpoint: ((URL, Double) -> Void)?

        mutating func record(for url: URL, defaults: UserDefaults, paths: ContainerPaths) {
            keepOnly(for: url)
            SessionRestore.save(url: url, playhead: position(for: url), defaults: defaults, paths: paths)
            self.url = url.standardizedFileURL
            let path = paths.stored(url.path)
            checkpoint = { file, seconds in
                guard file.standardizedFileURL == url.standardizedFileURL,
                      defaults.string(forKey: SessionRestore.pathKey) == path else { return }
                defaults.set(seconds, forKey: SessionRestore.playheadKey)
            }
        }

        mutating func prepare(for url: URL, seconds: Double) {
            self.url = url.standardizedFileURL
            self.seconds = max(seconds, 0)
            needsSeek = true
        }

        mutating func keepOnly(for url: URL) {
            if self.url != url.standardizedFileURL { self = Playhead() }
        }

        func position(for url: URL?) -> Double {
            url?.standardizedFileURL == self.url ? seconds : 0
        }

        mutating func consume(for url: URL, duration: Double) -> Double? {
            guard needsSeek, self.url == url.standardizedFileURL, duration > 0 else { return nil }
            needsSeek = false
            seconds = min(seconds, duration)
            checkpoint?(url, seconds)
            return seconds
        }

        mutating func update(for url: URL, seconds: Double) {
            guard !needsSeek, checkpoint == nil || self.url == url.standardizedFileURL else { return }
            let seconds = max(seconds, 0)
            guard self.url != url.standardizedFileURL || self.seconds != seconds else { return }
            self.url = url.standardizedFileURL
            self.seconds = seconds
            checkpoint?(url, seconds)
        }
    }

    /// Requests the saved episode when the window is empty and holds its position until playback is ready.
    @MainActor
    static func reopenLastEpisode(window: URL?, audioFile: AudioFile, hasMultitrack: Bool,
                                  defaults: UserDefaults = .standard, paths: ContainerPaths = .init(), open: (URL) -> Void) {
        guard window == nil, audioFile.podcast.url == nil, !hasMultitrack,
              let last = load(defaults: defaults, paths: paths) else { return }
        audioFile.sessionPlayhead.prepare(for: last.url, seconds: last.playhead)
        open(last.url)
    }

    static func save(url: URL?, playhead: Double, defaults: UserDefaults = .standard, paths: ContainerPaths = .init()) {
        defaults.set(url.map { paths.stored($0.path) }, forKey: pathKey)
        defaults.set(playhead, forKey: playheadKey)
    }

    @MainActor
    static func save(window: URL?, audioFile: AudioFile, defaults: UserDefaults = .standard) {
        let url = window ?? audioFile.podcast.url
        save(url: url, playhead: audioFile.sessionPlayhead.position(for: url), defaults: defaults)
    }

    /// After leaving the episode: the file opened instead (from the start), or nothing for Episodes.
    static func save(after action: CastSnipApp.PendingDocumentAction, defaults: UserDefaults = .standard) {
        switch action {
        case .open(let url): save(url: url, playhead: 0, defaults: defaults)
        case .close: save(url: nil, playhead: 0, defaults: defaults)
        }
    }

    /// Uses the review file name because the app container can move when the app is updated.
    static func saveMultitrack(_ name: String?, outputFrame: Int64? = nil, defaults: UserDefaults = .standard) {
        if let name, let outputFrame {
            defaults.set(["name": name, "outputFrame": outputFrame], forKey: multitrackKey)
        } else {
            defaults.set(name, forKey: multitrackKey)
        }
    }

    static func multitrack(defaults: UserDefaults = .standard) -> (name: String, outputFrame: Int64?)? {
        if let record = defaults.dictionary(forKey: multitrackKey), let name = record["name"] as? String {
            return (name, record["outputFrame"] as? Int64)
        }
        return defaults.string(forKey: multitrackKey).map { ($0, nil) }
    }

    /// The last document, if it still exists.
    static func load(defaults: UserDefaults = .standard, paths: ContainerPaths = .init()) -> (url: URL, playhead: Double)? {
        guard let stored = defaults.string(forKey: pathKey) else { return nil }
        let path = paths.resolve(stored)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return (URL(fileURLWithPath: path), defaults.double(forKey: playheadKey))
    }
}
