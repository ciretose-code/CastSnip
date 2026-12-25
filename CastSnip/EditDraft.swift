//
//  EditDraft.swift
//  CastSnip
//
//  Unsaved iPad metadata, chapters and artwork are kept per file so they survive a background exit.
//  A draft records the audio file's identity from the time it loaded. If the file changes,
//  applying the draft requires confirmation.
//  Each draft is a folder: draft.json and one PNG per picture, named by its SHA-256. A new version is
//  written in full in a scratch folder, then swapped in with one rename. Drafts from earlier versions
//  are a single JSON file with text only.
//

import Foundation
import CryptoKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// One file's unsaved edits.
struct EditDraft: Codable, Equatable, Sendable {
    /// The file as it was when the episode finished loading.
    struct FileIdentity: Codable, Equatable, Sendable {
        /// A direct import name, a container-relative path, or an external absolute path.
        var path: String
        var size: Int64
        var modified: Date
    }

    struct ChapterValues: Codable, Equatable, Sendable {
        var id: UUID?
        var title: String
        var url: String
        var startTime: UInt32
        var endTime: UInt32
        var isHidden: Bool
        var elementID: String
        var sourceIdentity: Chapter.SourceIdentity?
        var imageDescription: String?
        /// The SHA-256 of this chapter's picture in the draft folder.
        var art: String?
    }

    var file: FileIdentity
    var title: String
    var episode: String
    var summary: String
    var artist: String
    var year: String
    var chapters: [ChapterValues]
    /// The SHA-256 of the cover picture in the draft folder.
    var cover: String?
    var chapterDocumentID: UUID?
    var chapterDocumentRevision: UInt64?
    var chapterBaselineDocumentID: UUID?
    var chapterBaselineRevision: UInt64?
    /// Identifies the text-only revision this checkpoint superseded, independent of the clock.
    var supersededTextDigest: String?
    /// The draft folder's pictures by SHA-256, each checked against its name. Nil for a text-only
    /// draft from an earlier version, whose chapters take the loaded chapters' art.
    var pictures: [String: PlatformImage]?

    private enum CodingKeys: String, CodingKey {
        case file, title, episode, summary, artist, year, chapters, cover, chapterDocumentID, chapterDocumentRevision, chapterBaselineDocumentID, chapterBaselineRevision, supersededTextDigest
    }

    init(podcast: Podcast, file: FileIdentity) {
        self.file = file
        title = podcast.title
        episode = podcast.episode
        summary = podcast.summary
        artist = podcast.artist
        year = podcast.year
        chapters = podcast.chapters.map { chapter in
            ChapterValues(id: chapter.id, title: chapter.title, url: chapter.url, startTime: chapter.startTime,
                          endTime: chapter.endTime, isHidden: chapter.isHidden, elementID: chapter.elementID,
                          sourceIdentity: chapter.sourceIdentity, imageDescription: chapter.imageDescription)
        }
    }

    /// Whether this draft was kept at or after the return to the multitrack edit that `baseline` records.
    func includesReturn(of baseline: MetadataChapterBaseline) -> Bool {
        guard let documentID = chapterDocumentID, documentID == baseline.documentID,
              let revision = chapterDocumentRevision, let returned = baseline.documentRevision else { return false }
        return revision >= returned
    }

    /// Records marker identities before the editor can change any of their start times.
    static func identifyLoadedChapters(_ chapters: [Chapter]) {
        var occurrences: [UInt32: Int] = [:]
        for chapter in chapters {
            if chapter.elementID.isEmpty {
                let occurrence = occurrences[chapter.startTime, default: 0]
                occurrences[chapter.startTime] = occurrence + 1
                chapter.sourceIdentity = .marker(startTime: chapter.startTime, occurrence: occurrence)
            } else {
                chapter.sourceIdentity = .elementID(chapter.elementID)
            }
        }
    }

    /// Replaces the episode's metadata and chapters with the draft's. A draft with pictures also
    /// replaces the cover and each chapter's art. A text-only draft leaves the cover in place, and
    /// each chapter keeps the art of the loaded chapter it came from.
    func apply(to podcast: Podcast) {
        podcast.title = title
        podcast.episode = episode
        podcast.summary = summary
        podcast.artist = artist
        podcast.year = year
        if let pictures { podcast.logo = cover.flatMap { pictures[$0] } }
        let duration = podcast.durationInMillis ?? 0
        var loaded = podcast.chapters
        podcast.chapters = chapters.map { values in
            let chapter = Chapter(title: values.title, url: values.url, startTime: values.startTime,
                                  endTime: values.endTime, podcastDuration: duration, isHidden: values.isHidden,
                                  id: values.id ?? UUID())
            chapter.elementID = values.elementID
            chapter.sourceIdentity = values.sourceIdentity ?? (values.elementID.isEmpty ? nil : .elementID(values.elementID))
            if let pictures {
                chapter.image = values.art.flatMap { pictures[$0] }
                chapter.imageDescription = values.imageDescription ?? ""
                return chapter
            }
            // Older drafts only recorded a source identifier for chapters with an element ID.
            let source = values.sourceIdentity ?? (values.elementID.isEmpty ? nil : .elementID(values.elementID))
            if let source, let index = loaded.firstIndex(where: { $0.sourceIdentity == source }) {
                let art = loaded.remove(at: index)
                chapter.sourceIdentity = source
                chapter.image = art.image
                chapter.imageDescription = art.imageDescription
            }
            return chapter
        }
    }
}

/// The drafts folder and the editor's episode as it was when it finished loading.
@MainActor
final class EditDrafts {
    static let shared = EditDrafts(
        folder: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drafts", isDirectory: true),
        importedDirectory: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Imported", isDirectory: true))

    static let uncheckedFileMessage =
        "Couldn’t check this file, so your unsaved edits were not restored. They’re kept and will be offered again."
    static let removalFailedMessage = "Couldn’t remove the saved edits for this episode."
    static let awaitingAnswerReason = "This file changed after your unsaved edits were saved. "
        + "Choose Apply or Discard to edit it. The question comes back when you reopen the file or return to CastSnip."

    let folder: URL
    let importedDirectory: URL
    private let defaults: UserDefaults
    private let paths: ContainerPaths
    /// Writes one file of a staged draft.
    var writeData: @Sendable (Data, URL) throws -> Void = { data, url in try data.write(to: url, options: .atomic) }
    var readAttributes: (URL) throws -> [FileAttributeKey: Any] = {
        try FileManager.default.attributesOfItem(atPath: $0.path)
    }
    var removeDraft: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
    /// Whether a draft file exists. Throws when that can't be checked.
    var draftExists: @Sendable (URL) throws -> Bool = { url in
        do {
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
            return true
        } catch {
            let underlying = error as NSError
            guard underlying.domain == NSCocoaErrorDomain,
                  [CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue].contains(underlying.code) else {
                throw error
            }
            return false
        }
    }
    var coordinateWrite: (URL, (URL) -> Void) throws -> Void = { url, write in
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error, byAccessor: write)
        if let error { throw error }
    }

    /// The boundaries of staging and publishing a draft. Throwing stops the write at that point.
    enum WriteStep: Sendable { case picturesStaged, staged, swapped }
    var writeStep: @MainActor (WriteStep) throws -> Void = { _ in }
    /// Lossless bytes for a draft picture.
    var encodePicture: @Sendable (PlatformImage) -> Data? = { $0.pngRepresentation() }
    /// Staging and removed drafts, deleted at launch if a run ended before it could delete them.
    static let scratchPrefix = ".scratch-"
    nonisolated static let draftFileName = "draft.json"
    /// Reuses files for unchanged picture objects without keeping the pictures alive.
    private let pictureDigests = NSMapTable<PlatformImage, NSString>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)

    init(folder: URL, importedDirectory: URL, defaults: UserDefaults = .standard, paths: ContainerPaths = .init()) {
        self.folder = folder
        self.importedDirectory = importedDirectory
        self.defaults = defaults
        self.paths = paths
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasPrefix(Self.scratchPrefix) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    enum Stored: Equatable { case none, draft(EditDraft), unreadable(String) }
    enum LoadOutcome: Equatable {
        case none, applied, confirm, unreadable(String), identityUnavailable(String), draftNotChecked
    }
    enum KeepOutcome: Equatable, Sendable { case notNeeded, written, failed(String) }

    fileprivate struct Revision: Equatable, Sendable {
        let session: UUID
        let edit: UInt64

        func isCovered(by other: Revision) -> Bool {
            session == other.session && edit <= other.edit
        }
    }

    struct EncodeSnapshot {
        let tag: Data
        fileprivate let source: URL
        fileprivate let revision: Revision
        fileprivate let previousDraft: Revision?
    }

    struct SaveResult {
        let tag: Data
        let resolutionError: ResolutionError?
    }

    struct ResolutionError: LocalizedError {
        fileprivate let url: URL
        fileprivate let revision: Revision?
        fileprivate let cause: Error
        fileprivate var retiredSession: Session?
        /// A draft folder already moved out of place, left to delete.
        fileprivate var aside: URL?
        fileprivate var scope: ResolutionScope = .edits

        var canRetry: Bool {
            switch scope {
            case .preserve, .deletedFile(nil): false
            case .deletedFile: !(cause is UnmatchedDraft)
            case .edits: true
            }
        }

        var draftWasMovedAside: Bool { aside != nil }

        var errorDescription: String? {
            "Couldn’t delete the draft for \(url.lastPathComponent): \(cause.localizedDescription)"
        }
    }

    fileprivate enum ResolutionScope {
        case edits, deletedFile(EditDraft.FileIdentity?), preserve
    }

    fileprivate struct Session {
        let id = UUID()
        weak var podcast: Podcast?
        /// The editor showing `podcast`, whose read-only state belongs to this session.
        weak var audioFile: AudioFile?
        weak var dialogs: DialogCenter?
        var url: URL
        var identity: EditDraft.FileIdentity
        var awaitingAnswer: EditDraft?
        var unreadDraft = false
        /// The editor revision already represented by the kept draft.
        var keptRevision: UInt64?
        var reportedCheckpointFailure = false
        /// The Apply/Discard question while it is shown or queued.
        var question: UUID?

        @MainActor func clearAnswerNotice() {
            if awaitingAnswer != nil, let audioFile, audioFile.podcast === podcast,
               audioFile.readOnlyReason == EditDrafts.awaitingAnswerReason {
                audioFile.readOnlyReason = nil
            }
        }
    }
    private var session: Session?
    private var checkpointTask: Task<Void, Never>?
    private var checkpointLimit: ContinuousClock.Instant?
    private var checkpointDeadline: ContinuousClock.Instant?
    // A duplicate load completion must not revive a retired draft session.
    private weak var lastLoadedPodcast: Podcast?
    /// Revisions of drafts written during this run. Drafts already on disk have no revision here.
    private var draftRevisions: [String: Revision] = [:]

    // MARK: Keys and files

    /// Resolves symlinks in the parent so the key stays the same if the audio file is removed.
    func key(for url: URL) -> String {
        Self.key(for: url, importedDirectory: importedDirectory, paths: paths)
    }

    nonisolated private static func key(for url: URL, importedDirectory: URL, paths: ContainerPaths) -> String {
        let file = url.standardizedFileURL
        let parent = file.deletingLastPathComponent().resolvingSymlinksInPath()
        let imported = importedDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let path = parent.path == imported.path
            ? "Imported/" + file.lastPathComponent
            : parent.appendingPathComponent(file.lastPathComponent, isDirectory: false).path
        return paths.stored(path).precomposedStringWithCanonicalMapping
    }

    func draftURL(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(key(for: url).utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(digest + ".json")
    }

    /// The folder holding a file's draft.json and pictures.
    func draftFolder(for url: URL) -> URL {
        draftURL(for: url).deletingPathExtension().appendingPathExtension("draft")
    }

    nonisolated static func digest(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func scratchURL() -> URL {
        folder.appendingPathComponent(Self.scratchPrefix + UUID().uuidString, isDirectory: true)
    }

    nonisolated private static func isNoSuchFile(_ error: Error) -> Bool {
        let underlying = error as NSError
        return underlying.domain == NSCocoaErrorDomain
            && [CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue].contains(underlying.code)
    }

    private struct UnmatchedDraft: LocalizedError {
        var errorDescription: String? { "The saved edits couldn’t be matched to this file." }
    }

    private struct UnresolvedDraft: LocalizedError {
        var errorDescription: String? { "The saved edits were kept because they still need review." }
    }

    private struct AmbiguousDrafts: LocalizedError {
        var errorDescription: String? { "Couldn’t determine which saved edits are newer." }
    }

    struct DamagedPicture: LocalizedError {
        let name: String
        var errorDescription: String? { "The saved picture \(name) is damaged." }
    }

    struct NoFreeName: LocalizedError {
        let name: String
        var errorDescription: String? {
            "Couldn’t choose a free name for \(name) because the saved drafts folder couldn’t be checked."
        }
    }

    /// A name is taken while a draft is kept for it, or while that can't be checked.
    private func draftReserves(_ url: URL, name: String) throws -> Bool {
        do {
            if try draftExists(draftURL(for: url)) || draftExists(draftFolder(for: url)) { return true }
            let key = key(for: url)
            guard key != paths.resolve(key) else { return false }
            return try !legacyDrafts(for: key, requiringExistingFile: false).isEmpty
        } catch {
            // A problem with one entry reserves its name. A directory error prevents further checks.
            do {
                if try draftExists(folder) {
                    _ = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                    guard access(folder.path, X_OK) == 0 else { throw CocoaError(.fileReadNoPermission) }
                }
            } catch {
                throw NoFreeName(name: name)
            }
            return true
        }
    }

    /// A file in `folder` for a new copy named `name` that has neither an audio file nor a draft:
    /// `name`, then `name copy`, `name copy 2` … (as imports are named).
    func freeDestination(for name: String, in folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try findDestination(for: name, in: folder) { candidate in
            !FileManager.default.fileExists(atPath: candidate.path)
        }
    }

    /// Moves `file` into `folder` under the first free name. The rename fails instead of replacing
    /// a file that appeared meanwhile, and the next name is tried.
    func place(_ file: URL, as name: String, in folder: URL) throws -> URL {
        try findDestination(for: name, in: folder) { candidate in
            if renamex_np(file.path, candidate.path, UInt32(RENAME_EXCL)) == 0 { return true }
            let code = errno
            if code == EEXIST { return false }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    private func findDestination(for name: String, in folder: URL, claim: (URL) throws -> Bool) throws -> URL {
        var n = 0
        while true {
            let candidate = folder.appendingPathComponent(ImportedFilesStore.keepBothName(name, n))
            if try !draftReserves(candidate, name: name), try claim(candidate) { return candidate }
            n += 1
        }
    }

    func identity(of url: URL) throws -> EditDraft.FileIdentity {
        let attributes = try readAttributes(url)
        guard let size = (attributes[.size] as? NSNumber)?.int64Value,
              let modified = attributes[.modificationDate] as? Date else {
            throw CocoaError(.fileReadUnknown)
        }
        return EditDraft.FileIdentity(path: key(for: url), size: size, modified: modified)
    }

    func stored(for url: URL, onPreserved: () -> Void = {}) -> Stored {
        let key = key(for: url)
        do {
            try migrateDrafts(for: url, key: key, onPreserved: onPreserved)
        } catch {
            return .unreadable(error.localizedDescription)
        }
        let result = readStored(for: url)
        if case .draft(let original) = result {
            do {
                let draft = try Self.normalized(original, key: key, paths: paths)
                if draft.file.path != original.file.path {
                    // Filename migration may have finished before the identity was rewritten.
                    let target = draftFolder(for: url)
                    let json = FileManager.default.fileExists(atPath: target.path)
                        ? target.appendingPathComponent(Self.draftFileName) : draftURL(for: url)
                    // Preserve the edit date when normalizing the path.
                    let staging = scratchURL()
                    defer { try? FileManager.default.removeItem(at: staging) }
                    try JSONEncoder().encode(draft).write(to: staging, options: .atomic)
                    try Self.copyTimestamps(from: json, to: staging)
                    guard rename(staging.path, json.path) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
                return .draft(draft)
            } catch {
                return .unreadable(error.localizedDescription)
            }
        }
        return result
    }

    enum KeptStatus {
        case none, readable(Date), unreadable
    }

    /// Selects the same draft as opening the episode, without migrating or rewriting it.
    func keptStatus(for url: URL) -> KeptStatus {
        let key = key(for: url)
        let reader = draftReader
        do {
            guard let item = try reader.selected(for: key) else { return .none }
            _ = try Self.normalized(Self.readDraft(at: item), key: key, paths: paths)
            return .readable(try reader.written(item))
        } catch {
            return .unreadable
        }
    }

    /// Copies the filesystem timestamps without losing subsecond precision on repeated checkpoints.
    nonisolated private static func copyTimestamps(from source: URL, to destination: URL) throws {
        var info = stat()
        guard stat(source.path, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let times = [info.st_atimespec, info.st_mtimespec]
        guard utimensat(AT_FDCWD, destination.path, times, 0) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    struct UnreadableDraft: LocalizedError {
        let why: String
        var errorDescription: String? { why }
    }

    /// The most recently written eligible draft for another mix, without migrating its files.
    /// The scan and picture validation can be slow on a large drafts folder.
    func latestDraft(among files: [URL]) async throws -> (file: URL, draft: EditDraft)? {
        let reader = draftReader
        return try await Task.detached(priority: .userInitiated) {
            try reader.latestDraft(among: files)
        }.value
    }

    private var draftReader: DraftReader {
        DraftReader(folder: folder, importedDirectory: importedDirectory, paths: paths, exists: draftExists)
    }

    private struct DraftHeader: Decodable {
        struct File: Decodable { let path: String }
        let file: File
    }

    private struct DraftOrder: Decodable {
        let file: EditDraft.FileIdentity
        let supersededTextDigest: String?
    }

    /// Old absolute keys were hashed into filenames, so read their paths to locate them.
    private func legacyDrafts(for key: String, requiringExistingFile: Bool = true) throws -> [URL] {
        try draftReader.legacyDrafts(for: [key], requiringExistingFile: requiringExistingFile)[key] ?? []
    }

    private struct DraftCandidate {
        let url: URL
        let date: Date
        let error: Error?
        let identity: EditDraft.FileIdentity?
        let orderKnown: Bool
        let textDigest: String?
        let supersededTextDigest: String?
    }

    /// Filesystem-only draft selection, shared by recovery and read-only carry-over.
    private struct DraftReader: Sendable {
        let folder: URL
        let importedDirectory: URL
        let paths: ContainerPaths
        let exists: @Sendable (URL) throws -> Bool

        func legacyDrafts(for keys: Set<String>, requiringExistingFile: Bool = true) throws -> [String: [URL]] {
            guard !keys.isEmpty else { return [:] }
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            } catch let error where EditDrafts.isNoSuchFile(error) {
                return [:]
            }
            let stableDigests = Dictionary(uniqueKeysWithValues: keys.map { ($0, EditDrafts.digest(of: Data($0.utf8))) })
            var candidates: [String: Set<String>] = [:]
            // A matching absolute identity locates both legacy formats, even after one filename
            // has already been moved to the stable key.
            for name in names where !name.hasPrefix(".") {
                let item = folder.appendingPathComponent(name)
                guard item.pathExtension == "draft" || item.pathExtension == "json" else { continue }
                let json = jsonURL(for: item)
                guard let data = try? Data(contentsOf: json),
                      let draft = try? JSONDecoder().decode(DraftHeader.self, from: data) else { continue }
                let key = paths.stored(draft.file.path, requiringExistingFile: requiringExistingFile)
                guard draft.file.path != key, let stableDigest = stableDigests[key] else { continue }
                let legacyDigest = EditDrafts.digest(of: Data(draft.file.path.utf8))
                let basename = item.deletingPathExtension().lastPathComponent
                guard basename == legacyDigest || basename == stableDigest else { continue }
                for ext in ["json", "draft"] {
                    let legacy = folder.appendingPathComponent(legacyDigest + "." + ext)
                    if try exists(legacy) { candidates[key, default: []].insert(legacy.path) }
                }
            }
            return candidates.mapValues { $0.map { URL(fileURLWithPath: $0) } }
        }

        func items(for key: String, legacy: [URL]) throws -> [URL] {
            let digest = EditDrafts.digest(of: Data(key.utf8))
            var items = legacy
            let text = folder.appendingPathComponent(digest + ".json")
            let checkpoint = text.deletingPathExtension().appendingPathExtension("draft")
            for item in [checkpoint, text] where try exists(item) { items.append(item) }
            return items
        }

        private func jsonURL(for item: URL) -> URL {
            item.pathExtension == "draft" ? item.appendingPathComponent(EditDrafts.draftFileName) : item
        }

        /// The timestamp of the JSON, or of a damaged folder whose JSON is missing.
        func written(_ item: URL) throws -> Date {
            let json = jsonURL(for: item)
            let source = item.pathExtension == "draft" && !FileManager.default.fileExists(atPath: json.path) ? item : json
            return try FileManager.default.attributesOfItem(atPath: source.path)[.modificationDate] as? Date ?? .distantPast
        }

        func candidates(_ items: [URL], key: String, legacy: [URL], validatePictures: Bool) throws -> [DraftCandidate] {
            try items.map { item in
                let isFolder = item.pathExtension == "draft"
                let json = jsonURL(for: item)
                // Without a JSON timestamp we cannot establish which version is newer.
                guard let date = try FileManager.default.attributesOfItem(atPath: json.path)[.modificationDate] as? Date else {
                    throw CocoaError(.fileReadUnknown)
                }
                var failure: Error?
                var identity: EditDraft.FileIdentity?
                var orderKnown = !isFolder
                var textDigest: String?
                var supersededTextDigest: String?
                do {
                    let data = try Data(contentsOf: json)
                    if isFolder {
                        if let order = try? JSONDecoder().decode(DraftOrder.self, from: data) {
                            supersededTextDigest = order.supersededTextDigest?.lowercased()
                            orderKnown = supersededTextDigest.map { digest in
                                digest.count == 64 && digest.allSatisfy { $0.isASCII && $0.isHexDigit }
                            } ?? true
                        }
                    } else {
                        textDigest = EditDrafts.digest(of: data)
                    }
                    let draft = try JSONDecoder().decode(EditDraft.self, from: data)
                    guard paths.stored(draft.file.path) == key,
                          !legacy.contains(item) || item.deletingPathExtension().lastPathComponent == EditDrafts.digest(of: Data(draft.file.path.utf8)) else {
                        throw UnmatchedDraft()
                    }
                    identity = EditDraft.FileIdentity(path: key, size: draft.file.size, modified: draft.file.modified)
                    if isFolder, validatePictures { _ = try EditDrafts.readDraft(in: item) }
                } catch let error as UnmatchedDraft {
                    throw error
                } catch {
                    failure = error
                }
                return DraftCandidate(url: item, date: date, error: failure, identity: identity,
                                      orderKnown: orderKnown, textDigest: textDigest, supersededTextDigest: supersededTextDigest)
            }
        }

        func eligible(_ candidates: [DraftCandidate]) throws -> [DraftCandidate] {
            // A damaged checkpoint header or digest can hide a supersession recorded before a
            // clock correction. Timestamps alone cannot order it against a competing text draft.
            if candidates.contains(where: { !$0.orderKnown }),
               candidates.contains(where: { $0.url.pathExtension == "json" }) {
                throw AmbiguousDrafts()
            }
            // The checkpoint records the exact text bytes it replaced. A clock correction cannot
            // make those bytes newer, but an independently written text draft still competes by date.
            return candidates.filter { candidate in
                guard let digest = candidate.textDigest else { return true }
                return !candidates.contains { other in
                    other.url.pathExtension == "draft" && other.supersededTextDigest == digest
                }
            }.sorted { $0.date > $1.date }
        }

        func winner(_ eligible: [DraftCandidate]) throws -> DraftCandidate {
            if let error = eligible[0].error { throw error }
            if eligible.count > 1, eligible[1].date == eligible[0].date { throw AmbiguousDrafts() }
            return eligible[0]
        }

        /// The version that opening the file would restore, chosen without moving anything.
        func selected(for key: String) throws -> URL? {
            let legacy = key != paths.resolve(key) ? try self.legacyDrafts(for: [key])[key] ?? [] : []
            let items = try self.items(for: key, legacy: legacy)
            guard !legacy.isEmpty || items.count > 1 else { return items.first }
            return try winner(eligible(candidates(items, key: key, legacy: legacy, validatePictures: true))).url
        }

        func latestDraft(among files: [URL]) throws -> (file: URL, draft: EditDraft)? {
            let keyed = files.map { (file: $0, key: EditDrafts.key(for: $0, importedDirectory: importedDirectory, paths: paths)) }
            let legacy = try legacyDrafts(for: Set(keyed.map { $0.key }.filter { $0 != paths.resolve($0) }))
            var latest: (file: URL, key: String, date: Date, item: Result<URL, Error>)?
            for (file, key) in keyed {
                let old = legacy[key] ?? []
                let items = try self.items(for: key, legacy: old)
                guard !items.isEmpty else { continue }
                // If the competing versions cannot be ordered, rank the unreadable set by
                // its latest observed write date.
                var date = try items.map { try written($0) }.max() ?? .distantPast
                let selected = Result<URL, Error> {
                    guard !old.isEmpty || items.count > 1 else { return items[0] }
                    let eligible = try self.eligible(candidates(items, key: key, legacy: old, validatePictures: false))
                    // Even an unreadable winner ranks by its eligible timestamp.
                    date = eligible[0].date
                    return try winner(eligible).url
                }
                if latest.map({ date > $0.date }) ?? true { latest = (file, key, date, selected) }
            }
            guard let latest else { return nil }
            do {
                let draft = try EditDrafts.readDraft(at: latest.item.get())
                return (latest.file, try EditDrafts.normalized(draft, key: latest.key, paths: paths))
            } catch {
                throw UnreadableDraft(why: error.localizedDescription)
            }
        }
    }

    /// Preserve superseded versions under backup names outside the active key space.
    private func migrateDrafts(for url: URL, key: String, onPreserved: () -> Void) throws {
        let targetFolder = draftFolder(for: url)
        let targetJSON = draftURL(for: url)
        let reader = draftReader
        let legacy = key != paths.resolve(key) ? try legacyDrafts(for: key) : []
        let items = try reader.items(for: key, legacy: legacy)
        guard !legacy.isEmpty || items.count > 1 else { return }
        let candidates = try reader.candidates(items, key: key, legacy: legacy, validatePictures: true)
        let selected = try reader.winner(reader.eligible(candidates))
        let winner = selected.url
        let accepted = selected.identity
        if legacy.isEmpty, winner == targetFolder,
           candidates.allSatisfy({ $0.error == nil && $0.identity == accepted }) {
            // The older text-only draft can be resolved together with the current folder.
            return
        }
        var preservedUnmatched = false
        defer { if preservedUnmatched { onPreserved() } }
        for candidate in candidates where candidate.url != winner {
            try preserve(candidate.url)
            if candidate.error != nil || candidate.identity != accepted { preservedUnmatched = true }
        }
        if winner.path != targetFolder.path && winner.path != targetJSON.path {
            let target = winner.pathExtension == "draft" ? targetFolder : targetJSON
            try FileManager.default.moveItem(at: winner, to: target)
        }
    }

    private func preservedURL(for item: URL) -> URL {
        folder.appendingPathComponent(".preserved-" + UUID().uuidString)
            .appendingPathExtension(item.pathExtension)
    }

    private func preserve(_ item: URL) throws {
        try FileManager.default.moveItem(at: item, to: preservedURL(for: item))
    }

    private func readStored(for url: URL) -> Stored {
        let draftFolder = draftFolder(for: url)
        do {
            return .draft(try Self.readDraft(at: draftFolder))
        } catch let error where !Self.isNoSuchFile(error) || FileManager.default.fileExists(atPath: draftFolder.path) {
            return .unreadable(error.localizedDescription)
        } catch {
            // No draft folder: a text-only draft from an earlier version, or none.
        }
        do {
            return .draft(try Self.readDraft(at: draftURL(for: url)))
        } catch {
            let underlying = error as NSError
            if underlying.domain == NSCocoaErrorDomain, underlying.code == CocoaError.fileReadNoSuchFile.rawValue {
                return .none
            }
            return .unreadable(error.localizedDescription)
        }
    }

    /// Checks the draft’s file key and normalizes its path in memory.
    nonisolated private static func normalized(_ draft: EditDraft, key: String, paths: ContainerPaths) throws -> EditDraft {
        var draft = draft
        draft.file.path = paths.stored(draft.file.path, requiringExistingFile: false)
        guard draft.file.path == key else { throw UnmatchedDraft() }
        return draft
    }

    nonisolated private static func readDraft(at item: URL) throws -> EditDraft {
        if item.pathExtension == "draft" { return try readDraft(in: item) }
        return try JSONDecoder().decode(EditDraft.self, from: Data(contentsOf: item))
    }

    /// Reads a draft folder. Every picture must match its SHA-256 before the draft is returned.
    nonisolated private static func readDraft(in draftFolder: URL, checkCancellation: () throws -> Void = {}) throws -> EditDraft {
        let json = try Data(contentsOf: draftFolder.appendingPathComponent(Self.draftFileName))
        var draft = try JSONDecoder().decode(EditDraft.self, from: json)
        var pictures: [String: PlatformImage] = [:]
        for digest in Set([draft.cover] + draft.chapters.map(\.art)).compactMap({ $0 }) {
            try checkCancellation()
            let data = try Data(contentsOf: draftFolder.appendingPathComponent(digest + ".png"))
            guard Self.digest(of: data) == digest, let picture = PlatformImage(data: data) else {
                throw DamagedPicture(name: digest + ".png")
            }
            pictures[digest] = picture
        }
        draft.pictures = pictures
        return draft
    }

    private struct TextRevision: Sendable {
        let identity: EditDraft.FileIdentity
        let digest: String
    }

    private struct ValidatedDrafts: Sendable {
        var folderIdentity: EditDraft.FileIdentity?
        var text: TextRevision?
    }

    /// Recheck both active formats before replacing or removing them.
    private struct DraftFiles: Sendable {
        let key: String
        let target: URL
        let text: URL
        let paths: ContainerPaths
        let exists: @Sendable (URL) throws -> Bool

        func validate(scope: ResolutionScope = .edits, checkCancellation: () throws -> Void = {}) throws -> ValidatedDrafts {
            var validated = ValidatedDrafts()
            var identity: EditDraft.FileIdentity?
            for item in [target, text] where try exists(item) {
                try checkCancellation()
                var draft: EditDraft
                let digest: String?
                if item == target {
                    draft = try EditDrafts.readDraft(in: item, checkCancellation: checkCancellation)
                    digest = nil
                } else {
                    let data = try Data(contentsOf: item)
                    draft = try JSONDecoder().decode(EditDraft.self, from: data)
                    digest = EditDrafts.digest(of: data)
                }
                draft.file.path = paths.stored(draft.file.path, requiringExistingFile: false)
                if let digest {
                    validated.text = TextRevision(identity: draft.file, digest: digest)
                } else {
                    validated.folderIdentity = draft.file
                }
                guard draft.file.path == key, identity == nil || draft.file == identity else { throw UnmatchedDraft() }
                if case .deletedFile(let expected) = scope, draft.file != expected { throw UnmatchedDraft() }
                identity = draft.file
            }
            return validated
        }
    }

    private func draftFiles(for url: URL) -> DraftFiles {
        DraftFiles(key: key(for: url), target: draftFolder(for: url), text: draftURL(for: url),
                   paths: paths, exists: draftExists)
    }

    /// Puts a staged draft folder in place with one rename. A previous draft is swapped out to `staging`.
    private func swap(_ staging: URL, into target: URL) throws {
        let flags = FileManager.default.fileExists(atPath: target.path) ? RENAME_SWAP : RENAME_EXCL
        guard renamex_np(staging.path, target.path, UInt32(flags)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Deletes the draft after a tagged Save or Encode, Don't Save, Discard, or file deletion.
    /// Returns nil when it succeeded, including when there was no draft. A moved-aside folder that couldn't be deleted is returned as an error.
    /// The text-only file goes first, so an older draft can't outlive the folder.
    private func resolve(for url: URL, scope: ResolutionScope = .edits) -> ResolutionError? {
        let key = key(for: url)
        do {
            _ = try draftFiles(for: url).validate(scope: scope)
        } catch {
            return ResolutionError(url: url, revision: draftRevisions[key], cause: error, scope: scope)
        }
        do {
            try removeDraft(draftURL(for: url))
        } catch {
            let underlying = error as NSError
            guard underlying.domain == NSCocoaErrorDomain,
                  [CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue].contains(underlying.code) else {
                return ResolutionError(url: url, revision: draftRevisions[key], cause: error, scope: scope)
            }
        }
        let aside = scratchURL()
        var leftover: ResolutionError?
        if renamex_np(draftFolder(for: url).path, aside.path, UInt32(RENAME_EXCL)) == 0 {
            do {
                try removeDraft(aside)
            } catch let failure where !Self.isNoSuchFile(failure) {
                // The draft is no longer in place. Only its moved-aside copy is left to delete.
                leftover = ResolutionError(url: url, revision: nil, cause: failure, aside: aside)
            } catch {}
        } else if errno != ENOENT {
            let cause = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            return ResolutionError(url: url, revision: draftRevisions[key], cause: cause, scope: scope)
        }
        draftRevisions[key] = nil
        if let session, self.key(for: session.url) == key {
            cancelCheckpoint()
            session.clearAnswerNotice()
            self.session?.awaitingAnswer = nil
            self.session?.unreadDraft = false
        }
        return leftover
    }

    func importedFileDeleted(at url: URL, identity: EditDraft.FileIdentity?) -> ResolutionError? {
        let isOpen = session.map { key(for: $0.url) == key(for: url) } ?? false
        var failure: ResolutionError?
        if isOpen, session?.unreadDraft == true || session?.awaitingAnswer != nil {
            failure = ResolutionError(url: url, revision: draftRevisions[key(for: url)],
                                      cause: UnresolvedDraft(), scope: .preserve)
        } else {
            failure = resolve(for: url, scope: .deletedFile(identity))
        }
        if let session, isOpen {
            failure?.retiredSession = session
            cancelCheckpoint()
            self.session = nil
        }
        return failure
    }

    /// Retires the editing session once the draft is out of place, even if cleanup still needs a retry.
    func discardEdits(in audioFile: AudioFile) -> ResolutionError? {
        guard let session, session.podcast === audioFile.podcast else { return nil }
        let failure = session.awaitingAnswer == nil && !session.unreadDraft ? resolve(for: session.url) : nil
        if let failure, !failure.draftWasMovedAside { return failure }
        cancelCheckpoint()
        self.session = nil
        return failure
    }

    func offerResolutionRetry(_ error: ResolutionError, in dialogs: DialogCenter) {
        dialogs.present(DialogRequest(title: "Draft couldn’t be deleted", message: error.localizedDescription,
                                      style: .warning,
                                      choices: [.init(title: "Retry", role: nil), .init(title: "Later", role: .cancel)]) { choice in
            guard choice == 0 else { return }
            if let failure = self.retryResolution(error) { self.offerResolutionRetry(failure, in: dialogs) }
        })
    }

    func retryResolution(_ error: ResolutionError) -> ResolutionError? {
        guard error.canRetry else { return error }
        if let aside = error.aside {
            do {
                try removeDraft(aside)
            } catch let failure where !Self.isNoSuchFile(failure) {
                return error
            } catch {}
            return nil
        }
        guard draftRevisions[key(for: error.url)] == error.revision else { return nil }
        var failure = resolve(for: error.url, scope: error.scope)
        if failure == nil || failure?.aside != nil {
            error.retiredSession?.clearAnswerNotice()
        } else {
            failure?.retiredSession = error.retiredSession
        }
        return failure
    }

    // MARK: The editor

    /// Records a successful load and restores a matching draft. A mismatch needs confirmation.
    func didLoad(_ audioFile: AudioFile, from url: URL) -> LoadOutcome {
        let podcast = audioFile.podcast
        guard podcast.url?.standardizedFileURL == url.standardizedFileURL, podcast.file != nil,
              lastLoadedPodcast !== podcast else { return .none }
        cancelCheckpoint()
        lastLoadedPodcast = podcast
        let loadedIdentity: EditDraft.FileIdentity
        do {
            loadedIdentity = try identity(of: url)
        } catch {
            session = nil
            // Check for drafts without migrating them until the audio identity is available.
            if (try? draftReserves(url, name: url.lastPathComponent)) == false {
                let why = error.localizedDescription
                audioFile.readOnlyReason = "Couldn’t read the size and date of \(url.lastPathComponent) (\(why)). "
                    + "Reopen the file to edit it."
                return .identityUnavailable(why)
            }
            audioFile.readOnlyReason = Self.uncheckedFileMessage
            return .draftNotChecked
        }
        EditDraft.identifyLoadedChapters(podcast.chapters)
        session = Session(podcast: podcast, audioFile: audioFile, url: url, identity: loadedIdentity)
        switch stored(for: url, onPreserved: { warnPreserved(for: url, in: audioFile) }) {
        case .none:
            return .none
        case .unreadable(let why):
            session?.unreadDraft = true
            audioFile.invalidateChapterMetadataRead()
            return .unreadable(why)
        case .draft(let draft):
            guard draft.file == loadedIdentity else {
                session?.awaitingAnswer = draft
                audioFile.readOnlyReason = Self.awaitingAnswerReason
                return .confirm
            }
            put(draft, on: audioFile)
            return .applied
        }
    }

    func finishLoad(_ audioFile: AudioFile, window: URL?, dialogs: DialogCenter) {
        guard let url = PadNavigation.autosaveTarget(window: window, loaded: audioFile.podcast.url) else { return }
        let message: String
        let outcome = didLoad(audioFile, from: url)
        if session?.podcast === audioFile.podcast { session?.dialogs = dialogs }
        switch outcome {
        case .none:
            // Loading a new mix can itself apply unsaved metadata.
            if audioFile.carriedMetadataOnLoad { checkpointNow(audioFile, window: url) }
            return
        case .applied:
            return
        case .unreadable(let why):
            session?.reportedCheckpointFailure = true
            message = Self.unreadableDraftMessage(for: url, why: why)
        case .identityUnavailable:
            message = audioFile.readOnlyReason ?? ""
        case .draftNotChecked:
            message = Self.uncheckedFileMessage
        case .confirm:
            askAboutChangedFile(audioFile, dialogs: dialogs)
            return
        }
        audioFile.errorMessage = audioFile.errorMessage.map { $0 + "\n\n" + message } ?? message
    }

    /// Asks about a changed file once at a time. Closing the question keeps the draft and the lock.
    func askAboutChangedFile(_ audioFile: AudioFile, dialogs: DialogCenter) {
        guard let session, session.podcast === audioFile.podcast, session.awaitingAnswer != nil,
              session.question == nil else { return }
        let sessionID = session.id
        let request = DialogRequest(
            title: "This file changed after your unsaved edits were saved. Apply them anyway?",
            message: "\(session.url.lastPathComponent): Apply puts back your edits. Discard deletes them.",
            style: .warning,
            choices: [.init(title: "Discard", role: .destructive), .init(title: "Apply", role: nil)],
            answer: { [weak dialogs] choice in
                guard let dialogs else { return }
                self.answerChangedFile(apply: choice == 1, sessionID: sessionID, audioFile: audioFile, dialogs: dialogs)
            },
            onDismiss: {
                if self.session?.id == sessionID { self.session?.question = nil }
            })
        self.session?.question = request.id
        dialogs.present(request)
    }

    private func answerChangedFile(apply: Bool, sessionID: UUID, audioFile: AudioFile, dialogs: DialogCenter) {
        guard let session, session.id == sessionID, session.podcast === audioFile.podcast,
              let draft = session.awaitingAnswer else { return }
        self.session?.question = nil
        guard apply else {
            if let failure = resolve(for: session.url) {
                guard failure.draftWasMovedAside else {
                    audioFile.errorMessage = Self.removalFailedMessage
                    return
                }
                offerResolutionRetry(failure, in: dialogs)
            }
            audioFile.readOnlyReason = nil
            if audioFile.carriedMetadataOnLoad { checkpointNow(audioFile, window: session.url) }
            return
        }
        self.session?.awaitingAnswer = nil
        put(draft, on: audioFile)
        audioFile.readOnlyReason = nil
    }

    private func warnPreserved(for url: URL, in audioFile: AudioFile) {
        let message = "Other saved edits for \(url.lastPathComponent) couldn’t be matched or read. They were kept separately."
        audioFile.errorMessage = audioFile.errorMessage.map { $0 + "\n\n" + message } ?? message
    }

    private static func unreadableDraftMessage(for url: URL, why: String) -> String {
        "Unsaved edits kept for \(url.lastPathComponent) couldn’t be read (\(why)). "
            + "The draft was kept. Reopen the file to try again."
    }

    /// Coalesce typing, but checkpoint periodically even during continuous editing.
    func scheduleCheckpoint(_ audioFile: AudioFile) {
        guard let session, session.podcast === audioFile.podcast, !session.unreadDraft,
              session.awaitingAnswer == nil else { return }
        let now = ContinuousClock.now
        let limit = checkpointLimit ?? now.advanced(by: .seconds(4))
        checkpointLimit = limit
        checkpointDeadline = min(now.advanced(by: .seconds(1)), limit)
        guard checkpointTask == nil else { return }
        let sessionID = session.id
        checkpointTask = Task { @MainActor [weak self, weak audioFile] in
            while let deadline = self?.checkpointDeadline {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard !Task.isCancelled, let self, let audioFile, self.session?.id == sessionID else { return }
                if let deadline = self.checkpointDeadline, deadline <= ContinuousClock.now {
                    self.checkpointLimit = nil
                    self.checkpointDeadline = nil
                    await self.checkpointInBackground(audioFile)
                    guard !Task.isCancelled, self.session?.id == sessionID else { return }
                    if self.checkpointDeadline == nil {
                        self.checkpointTask = nil
                        return
                    }
                }
            }
        }
    }

    private func cancelCheckpoint() {
        checkpointTask?.cancel()
        checkpointTask = nil
        checkpointLimit = nil
        checkpointDeadline = nil
    }

    @discardableResult
    func finishCheckpointing(_ audioFile: AudioFile, window: URL?, dialogs: DialogCenter) -> KeepOutcome {
        let outcome = keep(audioFile, window: window)
        cancelCheckpoint()
        if session?.podcast === audioFile.podcast { session?.dialogs = dialogs }
        reportCheckpoint(outcome, in: audioFile)
        return outcome
    }

    func checkpointNow(_ audioFile: AudioFile, window: URL?) {
        reportCheckpoint(keep(audioFile, window: window), in: audioFile)
    }

    func reportCheckpoint(_ outcome: KeepOutcome, in audioFile: AudioFile) {
        guard let session, session.podcast === audioFile.podcast else { return }
        switch outcome {
        case .failed(let why) where !session.reportedCheckpointFailure:
            self.session?.reportedCheckpointFailure = true
            let message = "Your unsaved edits couldn’t be kept: \(why)"
            if let dialogs = session.dialogs {
                dialogs.present(DialogRequest(title: "Couldn’t keep unsaved edits",
                                              message: "\(session.url.lastPathComponent): \(message)", style: .warning,
                                              choices: [.init(title: "OK", role: nil)]) { _ in })
            } else {
                audioFile.errorMessage = audioFile.errorMessage.map { $0 + "\n\n" + message } ?? message
            }
        case .written:
            self.session?.reportedCheckpointFailure = false
        default:
            break
        }
    }

    /// The editor replaces artwork objects when editing. Retain those immutable picture
    /// references, along with the captured metadata and cached digests, for this write only.
    private struct Picture: @unchecked Sendable {
        let image: PlatformImage
        let digest: String?
    }

    private struct CheckpointSnapshot: Sendable {
        let revision: Revision
        let files: DraftFiles
        let url: URL
        let staging: URL
        let draft: EditDraft
        let preservesChangeDate: Bool
        let pictures: [Picture?]
        let writeData: @Sendable (Data, URL) throws -> Void
        let encodePicture: @Sendable (PlatformImage) -> Data?
    }

    private struct StagedDraft: Sendable {
        let draft: EditDraft
        let pictures: [ObjectIdentifier: Picture]
        let previous: ValidatedDrafts
    }

    private func checkpointSession(_ audioFile: AudioFile, window: URL?) -> Session? {
        guard audioFile.hasUnsavedChanges, !audioFile.isLoading, let session, session.podcast === audioFile.podcast,
              PadNavigation.autosaveTarget(window: window, loaded: audioFile.podcast.url)?.standardizedFileURL
                == session.url.standardizedFileURL,
              session.awaitingAnswer == nil else { return nil }
        return session
    }

    private func checkpointSnapshot(_ audioFile: AudioFile, session: Session) -> CheckpointSnapshot {
        let podcast = audioFile.podcast
        var draft = EditDraft(podcast: podcast, file: session.identity)
        draft.chapterDocumentID = audioFile.chapterDocumentID
        draft.chapterDocumentRevision = audioFile.chapterDocumentRevision
        draft.chapterBaselineDocumentID = audioFile.loadedChapterBaseline?.documentID
        draft.chapterBaselineRevision = audioFile.loadedChapterBaseline?.documentRevision
        let pictures = ([podcast.logo] + podcast.chapters.map { $0.image }).map { image in
            image.map { Picture(image: $0, digest: pictureDigests.object(forKey: $0) as String?) }
        }
        return CheckpointSnapshot(revision: Revision(session: session.id, edit: audioFile.editRevision),
                                  files: draftFiles(for: session.url), url: session.url, staging: scratchURL(), draft: draft,
                                  preservesChangeDate: session.keptRevision == audioFile.editRevision,
                                  pictures: pictures, writeData: writeData, encodePicture: encodePicture)
    }

    nonisolated private static func stagePictures(_ snapshot: CheckpointSnapshot,
                                                  checkCancellation: () throws -> Void = {}) throws -> StagedDraft {
        try checkCancellation()
        var draft = snapshot.draft
        let previous = try snapshot.files.validate(checkCancellation: checkCancellation)
        draft.supersededTextDigest = previous.text?.digest
        try checkCancellation()
        let staging = snapshot.staging
        try FileManager.default.createDirectory(at: staging.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        var staged: [ObjectIdentifier: Picture] = [:]
        func stage(_ picture: Picture?) throws -> String? {
            try checkCancellation()
            guard let picture else { return nil }
            let id = ObjectIdentifier(picture.image)
            if let known = staged[id] { return known.digest }
            if let cached = picture.digest {
                let file = staging.appendingPathComponent(cached + ".png")
                if !FileManager.default.fileExists(atPath: file.path),
                   (try? FileManager.default.linkItem(at: snapshot.files.target.appendingPathComponent(cached + ".png"), to: file)) != nil,
                   (try? Data(contentsOf: file)).map(Self.digest(of:)) != cached {
                    try FileManager.default.removeItem(at: file)
                }
                if FileManager.default.fileExists(atPath: file.path) {
                    staged[id] = picture
                    return cached
                }
            }
            guard let data = snapshot.encodePicture(picture.image) else { throw CocoaError(.fileWriteUnknown) }
            let digest = Self.digest(of: data)
            let file = staging.appendingPathComponent(digest + ".png")
            if !FileManager.default.fileExists(atPath: file.path) { try snapshot.writeData(data, file) }
            staged[id] = Picture(image: picture.image, digest: digest)
            return digest
        }
        draft.cover = try stage(snapshot.pictures[0])
        for index in draft.chapters.indices {
            draft.chapters[index].art = try stage(snapshot.pictures[index + 1])
        }
        return StagedDraft(draft: draft, pictures: staged, previous: previous)
    }

    nonisolated private static func stageJSON(_ staged: StagedDraft, snapshot: CheckpointSnapshot) throws {
        let json = snapshot.staging.appendingPathComponent(Self.draftFileName)
        try snapshot.writeData(JSONEncoder().encode(staged.draft), json)
        guard snapshot.preservesChangeDate else { return }
        // Without a new edit, the draft keeps the date of the version it replaces.
        let previous: URL?
        if staged.previous.folderIdentity != nil {
            previous = snapshot.files.target.appendingPathComponent(Self.draftFileName)
        } else {
            previous = staged.previous.text != nil ? snapshot.files.text : nil
        }
        if let previous { try Self.copyTimestamps(from: previous, to: json) }
    }

    private func publish(_ staged: StagedDraft, snapshot: CheckpointSnapshot, in audioFile: AudioFile) throws {
        var preservedUnmatched = false
        defer { if preservedUnmatched { warnPreserved(for: snapshot.url, in: audioFile) } }
        // When applying edits to changed audio, swap the original folder directly into a
        // permanent backup so neither scratch cleanup nor an interrupted write can delete it.
        if let identity = staged.previous.folderIdentity, identity != snapshot.draft.file {
            let backup = preservedURL(for: snapshot.files.target)
            try FileManager.default.moveItem(at: snapshot.staging, to: backup)
            do {
                try swap(backup, into: snapshot.files.target)
            } catch {
                try? FileManager.default.removeItem(at: backup)
                throw error
            }
            preservedUnmatched = true
        } else {
            try swap(snapshot.staging, into: snapshot.files.target)
        }
        draftRevisions[snapshot.files.key] = snapshot.revision
        session?.keptRevision = snapshot.revision.edit
        pictureDigests.removeAllObjects()
        for entry in staged.pictures.values {
            if let digest = entry.digest { pictureDigests.setObject(digest as NSString, forKey: entry.image) }
        }
        // Applying a changed-file draft can rebase its checkpoint onto the loaded audio.
        // Keep any text revision for the previous identity separately once the new folder exists.
        if let text = staged.previous.text, text.identity != snapshot.draft.file {
            try preserve(snapshot.files.text)
            preservedUnmatched = true
        }
        try writeStep(.swapped)
    }

    private func checkpointInBackground(_ audioFile: AudioFile) async {
        guard let session = checkpointSession(audioFile, window: audioFile.podcast.url), !session.unreadDraft else { return }
        let snapshot = checkpointSnapshot(audioFile, session: session)
        let step = writeStep
        let worker = Task.detached(priority: .utility) {
            let staged = try Self.stagePictures(snapshot, checkCancellation: { try Task.checkCancellation() })
            try Task.checkCancellation()
            try await step(.picturesStaged)
            try Task.checkCancellation()
            try Self.stageJSON(staged, snapshot: snapshot)
            try Task.checkCancellation()
            try await step(.staged)
            return staged
        }
        // Only this task owns its scratch folder. Wait for the worker to finish before
        // deleting it, including when a synchronous save or an episode change cancels it.
        defer {
            let staging = snapshot.staging
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: staging) }
        }
        do {
            let staged = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled,
                  let current = checkpointSession(audioFile, window: audioFile.podcast.url),
                  current.id == snapshot.revision.session, !current.unreadDraft,
                  snapshot.revision.edit <= audioFile.editRevision else { return }
            // A checkpoint captured during continuous typing may still be useful. Never
            // publish it over a newer revision; subsequent edits have their own deadline.
            if let written = draftRevisions[snapshot.files.key], snapshot.revision.isCovered(by: written) { return }
            try publish(staged, snapshot: snapshot, in: audioFile)
            reportCheckpoint(.written, in: audioFile)
        } catch {
            guard !Task.isCancelled, self.session?.id == snapshot.revision.session else { return }
            reportCheckpoint(.failed(error.localizedDescription), in: audioFile)
        }
    }

    /// Keeps the loaded episode's unsaved edits. The new draft folder is written in full beside the
    /// old one, then swapped in with one rename, so the draft on disk is always one complete version.
    func keep(_ audioFile: AudioFile, window: URL?) -> KeepOutcome {
        guard let session = checkpointSession(audioFile, window: window) else { return .notNeeded }
        cancelCheckpoint()
        guard !session.unreadDraft else {
            return .failed("Unsaved edits kept earlier for this file couldn't be read, so they were left as they are.")
        }
        let snapshot = checkpointSnapshot(audioFile, session: session)
        // After an ordinary swap, staging holds the previous version.
        defer { try? FileManager.default.removeItem(at: snapshot.staging) }
        do {
            let staged = try Self.stagePictures(snapshot)
            try writeStep(.picturesStaged)
            try Self.stageJSON(staged, snapshot: snapshot)
            try writeStep(.staged)
            try publish(staged, snapshot: snapshot, in: audioFile)
            return .written
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Writes the draft before returning, holding a background task so the system leaves time to finish.
    func keepWhileBackgrounding(_ audioFile: AudioFile, window: URL?, work: BackgroundWork? = nil) -> KeepOutcome {
        let work = work ?? BackgroundWork.shared
        let job = work.begin("Keeping unsaved edits", cancel: {})
        defer { work.end(job) }
        return keep(audioFile, window: window)
    }

    /// Autosave must leave drafts awaiting a decision or a successful read alone.
    func autosave(_ audioFile: AudioFile, at url: URL) throws -> SaveResult? {
        guard !audioFile.isLoading, let session, session.podcast === audioFile.podcast,
              session.awaitingAnswer == nil, !session.unreadDraft else { return nil }
        var result: Result<SaveResult, Error>?
        try coordinateWrite(url) { coordinatedURL in
            guard self.fileUnchanged(audioFile, at: coordinatedURL) else { return }
            result = Result { try self.save(audioFile, to: url, includeTags: true, coordinatedURL: coordinatedURL) }
        }
        return try result?.get()
    }

    /// True when the URL names the loaded episode's file and its identity still matches.
    func fileUnchanged(_ audioFile: AudioFile, at url: URL) -> Bool {
        guard let session, session.podcast === audioFile.podcast,
              let current = try? identity(of: url) else { return false }
        return session.identity == current
    }

    /// A tagged Save resolves the source's draft. The written file becomes the loaded file.
    @discardableResult
    func save(_ audioFile: AudioFile, to url: URL, includeTags: Bool, coordinatedURL: URL? = nil) throws -> SaveResult {
        try save(audioFile, includeTags: includeTags) {
            let tag = try audioFile.save(to: url, includeTags: includeTags, coordinatedURL: coordinatedURL)
            return (url, tag)
        }.result
    }

    /// Writes a tagged MP3 beside its final destination, then claims a name without replacing a file.
    func saveCopy(_ audioFile: AudioFile, from source: URL, to destination: URL) throws -> (url: URL, result: SaveResult) {
        guard AudioFile.isMP3(source), AudioFile.isMP3(destination) else { throw AudioFileSaveError.needsEncoding }
        guard source.standardizedFileURL == audioFile.podcast.url?.standardizedFileURL else {
            throw SaveError.episodeUnavailable
        }
        return try save(audioFile, includeTags: true) {
            let directory = destination.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let staged = ExportsFolder.temporaryURL(for: destination)
            defer { try? FileManager.default.removeItem(at: staged) }
            let tag = try ID3Writer.write(podcast: audioFile.podcast, from: source, to: staged)
            let url = try place(staged, as: destination.lastPathComponent, in: directory)
            audioFile.didSave(to: url)
            return (url, tag)
        }
    }

    private func save(_ audioFile: AudioFile, includeTags: Bool,
                      write: () throws -> (url: URL, tag: Data)) throws -> (url: URL, result: SaveResult) {
        guard let session, session.podcast === audioFile.podcast, audioFile.podcast.file != nil, !audioFile.isLoading,
              session.url.standardizedFileURL == audioFile.podcast.url?.standardizedFileURL else {
            throw SaveError.episodeUnavailable
        }
        guard session.awaitingAnswer == nil, !session.unreadDraft else {
            throw SaveError.draftUnresolved
        }
        checkpointNow(audioFile, window: session.url)
        let (url, tag) = try write()
        cancelCheckpoint()
        // A tagged save writes fresh element IDs in chapter order.
        for (index, chapter) in audioFile.podcast.chapters.sorted().enumerated() {
            chapter.sourceIdentity = includeTags ? .elementID(ID3Writer.chapterElementID(at: index)) : nil
        }
        let failure = includeTags ? resolve(for: session.url) : nil
        let result = SaveResult(tag: tag, resolutionError: failure)
        guard let writtenIdentity = try? identity(of: url) else {
            self.session = nil
            audioFile.readOnlyReason = "Couldn’t check \(url.lastPathComponent) after saving it. Reopen it to keep editing."
            return (url, result)
        }
        if key(for: session.url) == key(for: url) {
            self.session?.url = url
            self.session?.identity = writtenIdentity
        } else {
            self.session = Session(podcast: audioFile.podcast, audioFile: audioFile, dialogs: session.dialogs,
                                   url: url, identity: writtenIdentity)
        }
        return (url, result)
    }

    enum SaveError: LocalizedError, Equatable {
        case episodeUnavailable, draftUnresolved

        var errorDescription: String? {
            switch self {
            case .episodeUnavailable: "Reopen the episode successfully before saving it."
            case .draftUnresolved: "Reopen the episode and review any saved draft before saving it."
            }
        }
    }

    func encodeSnapshot(for audioFile: AudioFile, source: URL) -> EncodeSnapshot? {
        guard let session, session.podcast === audioFile.podcast,
              !audioFile.isLoading, session.awaitingAnswer == nil, !session.unreadDraft,
              session.url.standardizedFileURL == source.standardizedFileURL else { return nil }
        checkpointNow(audioFile, window: source)
        return EncodeSnapshot(tag: ID3Writer.tagData(for: audioFile.podcast), source: source,
                              revision: Revision(session: session.id, edit: audioFile.editRevision),
                              previousDraft: draftRevisions[key(for: source)])
    }

    func isCurrent(_ snapshot: EncodeSnapshot, in audioFile: AudioFile) -> Bool {
        guard let session, session.podcast === audioFile.podcast, !audioFile.isLoading,
              session.url.standardizedFileURL == snapshot.source.standardizedFileURL else { return false }
        return session.id == snapshot.revision.session && audioFile.editRevision == snapshot.revision.edit
    }

    /// Resolves only a draft whose edits were included in the tagged MP3.
    func encodeFinished(_ snapshot: EncodeSnapshot?, written: URL, openingOutput: Bool = false) -> ResolutionError? {
        guard let snapshot, AudioFile.isMP3(written) else { return nil }
        if let session, let audioFile = session.audioFile, session.podcast === audioFile.podcast,
           session.url.standardizedFileURL == snapshot.source.standardizedFileURL {
            guard session.id == snapshot.revision.session, !session.unreadDraft else { return nil }
            guard audioFile.editRevision == snapshot.revision.edit else {
                checkpointNow(audioFile, window: session.url)
                return nil
            }
            // Keep the source dirty and its checkpoint available while it remains open.
            guard openingOutput else { return nil }
            cancelCheckpoint()
        }
        let current = draftRevisions[key(for: snapshot.source)]
        let covered = current?.isCovered(by: snapshot.revision) ?? false
        guard current == snapshot.previousDraft || covered else { return nil }
        let failure = resolve(for: snapshot.source)
        if openingOutput, let audioFile = session?.audioFile, isCurrent(snapshot, in: audioFile) {
            audioFile.markAsSaved()
        }
        return failure
    }

    private func put(_ draft: EditDraft, on audioFile: AudioFile) {
        draft.apply(to: audioFile.podcast)
        if draft.file != session?.identity {
            audioFile.invalidateChapterMetadataRead()
        } else if let file = audioFile.podcast.url, let sidecar = audioFile.loadedChapterBaseline?.sidecar,
                  let baseline = MixOrigin.baseline(for: file, sidecar: sidecar, defaults: defaults), baseline.returned {
            if draft.includesReturn(of: baseline) {
                audioFile.loadedChapterBaseline = baseline
            } else if draft.chapterBaselineDocumentID == nil || draft.chapterBaselineDocumentID != baseline.documentID
                       || draft.chapterBaselineRevision != baseline.documentRevision {
                // A draft from before the last return cannot establish which metadata changes
                // were subsequently accepted in the multitrack edit.
                audioFile.invalidateChapterMetadataRead()
            }
        }
        if let documentID = draft.chapterDocumentID, let revision = draft.chapterDocumentRevision {
            audioFile.chapterDocumentID = documentID
            audioFile.chapterDocumentRevision = revision
        }
        // Restored pictures already have files in the draft folder.
        pictureDigests.removeAllObjects()
        for (digest, picture) in draft.pictures ?? [:] { pictureDigests.setObject(digest as NSString, forKey: picture) }
        audioFile.selectedChapters = []
        audioFile.markAsModified()
        session?.keptRevision = audioFile.editRevision
    }
}
