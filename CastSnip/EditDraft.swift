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
        /// `Imported/<name>` for a direct import, or the full path for any other file.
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
    /// The draft folder's pictures by SHA-256, each checked against its name. Nil for a text-only
    /// draft from an earlier version, whose chapters take the loaded chapters' art.
    var pictures: [String: PlatformImage]?

    private enum CodingKeys: String, CodingKey {
        case file, title, episode, summary, artist, year, chapters, cover, chapterDocumentID, chapterDocumentRevision, chapterBaselineDocumentID, chapterBaselineRevision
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
    /// Writes one file of a staged draft.
    var writeData: (Data, URL) throws -> Void = { data, url in try data.write(to: url, options: .atomic) }
    var readAttributes: (URL) throws -> [FileAttributeKey: Any] = {
        try FileManager.default.attributesOfItem(atPath: $0.path)
    }
    var removeDraft: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
    /// Whether a draft file exists. Throws when that can't be checked.
    var draftExists: (URL) throws -> Bool = { url in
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
    var writeStep: (WriteStep) throws -> Void = { _ in }
    /// Lossless bytes for a draft picture.
    var encodePicture: (PlatformImage) -> Data? = { $0.pngRepresentation() }
    /// Staging and removed drafts, deleted at launch if a run ended before it could delete them.
    static let scratchPrefix = ".scratch-"
    static let draftFileName = "draft.json"
    /// Reuses files for unchanged picture objects without keeping the pictures alive.
    private let pictureDigests = NSMapTable<PlatformImage, NSString>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)

    init(folder: URL, importedDirectory: URL, defaults: UserDefaults = .standard) {
        self.folder = folder
        self.importedDirectory = importedDirectory
        self.defaults = defaults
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

    fileprivate struct Revision: Equatable {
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

        var draftWasMovedAside: Bool { aside != nil }

        var errorDescription: String? {
            "Couldn’t delete the draft for \(url.lastPathComponent): \(cause.localizedDescription)"
        }
    }

    fileprivate struct Session {
        let id = UUID()
        weak var podcast: Podcast?
        /// The editor showing `podcast`, whose read-only state belongs to this session.
        weak var audioFile: AudioFile?
        var url: URL
        var identity: EditDraft.FileIdentity
        var awaitingAnswer: EditDraft?
        var unreadDraft = false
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
    // A duplicate load completion must not revive a retired draft session.
    private weak var lastLoadedPodcast: Podcast?
    /// Revisions of drafts written during this run. Drafts already on disk have no revision here.
    private var draftRevisions: [String: Revision] = [:]

    // MARK: Keys and files

    /// Resolves symlinks in the parent so the key stays the same if the audio file is removed.
    func key(for url: URL) -> String {
        let file = url.standardizedFileURL
        let parent = file.deletingLastPathComponent().resolvingSymlinksInPath()
        let imported = importedDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let path = parent.path == imported.path
            ? "Imported/" + file.lastPathComponent
            : parent.appendingPathComponent(file.lastPathComponent, isDirectory: false).path
        return path.precomposedStringWithCanonicalMapping
    }

    func draftURL(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(key(for: url).utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(digest + ".json")
    }

    /// The folder holding a file's draft.json and pictures.
    func draftFolder(for url: URL) -> URL {
        draftURL(for: url).deletingPathExtension().appendingPathExtension("draft")
    }

    static func digest(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func scratchURL() -> URL {
        folder.appendingPathComponent(Self.scratchPrefix + UUID().uuidString, isDirectory: true)
    }

    private static func isNoSuchFile(_ error: Error) -> Bool {
        let underlying = error as NSError
        return underlying.domain == NSCocoaErrorDomain
            && [CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue].contains(underlying.code)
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
            return try draftExists(draftURL(for: url)) || draftExists(draftFolder(for: url))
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

    func stored(for url: URL) -> Stored {
        let draftFolder = draftFolder(for: url)
        do {
            return .draft(try readDraft(in: draftFolder))
        } catch let error where !Self.isNoSuchFile(error) || FileManager.default.fileExists(atPath: draftFolder.path) {
            return .unreadable(error.localizedDescription)
        } catch {
            // No draft folder: a text-only draft from an earlier version, or none.
        }
        do {
            let data = try Data(contentsOf: draftURL(for: url))
            return .draft(try JSONDecoder().decode(EditDraft.self, from: data))
        } catch {
            let underlying = error as NSError
            if underlying.domain == NSCocoaErrorDomain, underlying.code == CocoaError.fileReadNoSuchFile.rawValue {
                return .none
            }
            return .unreadable(error.localizedDescription)
        }
    }

    /// Reads a draft folder. Every picture must match its SHA-256 before the draft is returned.
    private func readDraft(in draftFolder: URL) throws -> EditDraft {
        let json = try Data(contentsOf: draftFolder.appendingPathComponent(Self.draftFileName))
        var draft = try JSONDecoder().decode(EditDraft.self, from: json)
        var pictures: [String: PlatformImage] = [:]
        for digest in Set([draft.cover] + draft.chapters.map(\.art)).compactMap({ $0 }) {
            let data = try Data(contentsOf: draftFolder.appendingPathComponent(digest + ".png"))
            guard Self.digest(of: data) == digest, let picture = PlatformImage(data: data) else {
                throw DamagedPicture(name: digest + ".png")
            }
            pictures[digest] = picture
        }
        draft.pictures = pictures
        return draft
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
    private func resolve(for url: URL) -> ResolutionError? {
        let key = key(for: url)
        do {
            try removeDraft(draftURL(for: url))
        } catch {
            let underlying = error as NSError
            guard underlying.domain == NSCocoaErrorDomain,
                  [CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue].contains(underlying.code) else {
                return ResolutionError(url: url, revision: draftRevisions[key], cause: error)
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
            return ResolutionError(url: url, revision: draftRevisions[key], cause: cause)
        }
        draftRevisions[key] = nil
        if let session, self.key(for: session.url) == key {
            session.clearAnswerNotice()
            self.session?.awaitingAnswer = nil
            self.session?.unreadDraft = false
        }
        return leftover
    }

    func importedFileDeleted(at url: URL) -> ResolutionError? {
        var failure = resolve(for: url)
        if let session, key(for: session.url) == key(for: url) {
            failure?.retiredSession = session
            self.session = nil
        }
        return failure
    }

    /// Retires the editing session once the draft is out of place, even if cleanup still needs a retry.
    func discardEdits(in audioFile: AudioFile) -> ResolutionError? {
        guard let session, session.podcast === audioFile.podcast else { return nil }
        let failure = session.awaitingAnswer == nil && !session.unreadDraft ? resolve(for: session.url) : nil
        if let failure, !failure.draftWasMovedAside { return failure }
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
        if let aside = error.aside {
            do {
                try removeDraft(aside)
            } catch let failure where !Self.isNoSuchFile(failure) {
                return error
            } catch {}
            return nil
        }
        guard draftRevisions[key(for: error.url)] == error.revision else { return nil }
        var failure = resolve(for: error.url)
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
        lastLoadedPodcast = podcast
        let loadedIdentity: EditDraft.FileIdentity
        do {
            loadedIdentity = try identity(of: url)
        } catch {
            session = nil
            if case .none = stored(for: url) {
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
        switch stored(for: url) {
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
        switch didLoad(audioFile, from: url) {
        case .none, .applied:
            return
        case .unreadable(let why):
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
            return
        }
        self.session?.awaitingAnswer = nil
        put(draft, on: audioFile)
        audioFile.readOnlyReason = nil
    }

    private static func unreadableDraftMessage(for url: URL, why: String) -> String {
        "Unsaved edits kept for \(url.lastPathComponent) couldn’t be read (\(why)). "
            + "The draft was kept. Reopen the file to try again."
    }

    /// Keeps the loaded episode's unsaved edits. The new draft folder is written in full beside the
    /// old one, then swapped in with one rename, so the draft on disk is always one complete version.
    func keep(_ audioFile: AudioFile, window: URL?) -> KeepOutcome {
        guard audioFile.hasUnsavedChanges, !audioFile.isLoading, let session, session.podcast === audioFile.podcast,
              PadNavigation.autosaveTarget(window: window, loaded: audioFile.podcast.url)?.standardizedFileURL
                == session.url.standardizedFileURL,
              session.awaitingAnswer == nil else { return .notNeeded }
        guard !session.unreadDraft else {
            return .failed("Unsaved edits kept earlier for this file couldn't be read, so they were left as they are.")
        }
        let target = draftFolder(for: session.url)
        let staging = scratchURL()
        // After the swap, staging holds the previous version.
        defer { try? FileManager.default.removeItem(at: staging) }
        var staged: [ObjectIdentifier: (picture: PlatformImage, digest: String)] = [:]
        func stage(_ picture: PlatformImage?) throws -> String? {
            guard let picture else { return nil }
            let id = ObjectIdentifier(picture)
            if let known = staged[id] { return known.digest }
            if let cached = pictureDigests.object(forKey: picture) as String? {
                let file = staging.appendingPathComponent(cached + ".png")
                if !FileManager.default.fileExists(atPath: file.path),
                   (try? FileManager.default.linkItem(at: target.appendingPathComponent(cached + ".png"), to: file)) != nil,
                   (try? Data(contentsOf: file)).map(Self.digest(of:)) != cached {
                    try FileManager.default.removeItem(at: file)
                }
                if FileManager.default.fileExists(atPath: file.path) {
                    staged[id] = (picture, cached)
                    return cached
                }
            }
            guard let data = encodePicture(picture) else { throw CocoaError(.fileWriteUnknown) }
            let digest = Self.digest(of: data)
            let file = staging.appendingPathComponent(digest + ".png")
            if !FileManager.default.fileExists(atPath: file.path) { try writeData(data, file) }
            staged[id] = (picture, digest)
            return digest
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
            let podcast = audioFile.podcast
            var draft = EditDraft(podcast: podcast, file: session.identity)
            draft.chapterDocumentID = audioFile.chapterDocumentID
            draft.chapterDocumentRevision = audioFile.chapterDocumentRevision
            draft.chapterBaselineDocumentID = audioFile.loadedChapterBaseline?.documentID
            draft.chapterBaselineRevision = audioFile.loadedChapterBaseline?.documentRevision
            draft.cover = try stage(podcast.logo)
            for (index, chapter) in podcast.chapters.enumerated() {
                draft.chapters[index].art = try stage(chapter.image)
            }
            try writeStep(.picturesStaged)
            try writeData(JSONEncoder().encode(draft), staging.appendingPathComponent(Self.draftFileName))
            try writeStep(.staged)
            try swap(staging, into: target)
            draftRevisions[key(for: session.url)] = Revision(session: session.id, edit: audioFile.editRevision)
            pictureDigests.removeAllObjects()
            for entry in staged.values { pictureDigests.setObject(entry.digest as NSString, forKey: entry.picture) }
            try writeStep(.swapped)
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
        let (url, tag) = try write()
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
            self.session = Session(podcast: audioFile.podcast, audioFile: audioFile, url: url, identity: writtenIdentity)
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
    func encodeFinished(_ snapshot: EncodeSnapshot?, written: URL) -> ResolutionError? {
        guard let snapshot, AudioFile.isMP3(written) else { return nil }
        let current = draftRevisions[key(for: snapshot.source)]
        let covered = current?.isCovered(by: snapshot.revision) ?? false
        guard current == snapshot.previousDraft || covered else { return nil }
        return resolve(for: snapshot.source)
    }

    private func put(_ draft: EditDraft, on audioFile: AudioFile) {
        draft.apply(to: audioFile.podcast)
        if draft.file != session?.identity {
            audioFile.invalidateChapterMetadataRead()
        } else if let file = audioFile.podcast.url, let sidecar = audioFile.loadedChapterBaseline?.sidecar,
                  let baseline = MixOrigin.baseline(for: file, sidecar: sidecar, defaults: defaults), baseline.returned {
            if let documentID = draft.chapterDocumentID, documentID == baseline.documentID,
               let revision = draft.chapterDocumentRevision, let returnedRevision = baseline.documentRevision,
               revision >= returnedRevision {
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
    }
}
