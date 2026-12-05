//
//  EditDraft.swift
//  CastSnip
//
//  Unsaved iPad metadata and chapters are kept per file so they survive a background exit.
//  A draft records the audio file's identity from the time it loaded. If the file changes,
//  applying the draft requires confirmation.
//

import Foundation
import CryptoKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// One file's unsaved edits.
struct EditDraft: Codable, Equatable {
    /// The file as it was when the episode finished loading.
    struct FileIdentity: Codable, Equatable {
        /// `Imported/<name>` for a direct import, or the full path for any other file.
        var path: String
        var size: Int64
        var modified: Date
    }

    struct ChapterValues: Codable, Equatable {
        var title: String
        var url: String
        var startTime: UInt32
        var endTime: UInt32
        var isHidden: Bool
        var elementID: String
        var imageDescription: String
        var image: Data?
    }

    var file: FileIdentity
    var title: String
    var episode: String
    var summary: String
    var artist: String
    var year: String
    var logo: Data?
    var chapters: [ChapterValues]

    init(podcast: Podcast, file: FileIdentity, archive: (PlatformImage) -> Data?) throws {
        self.file = file
        title = podcast.title
        episode = podcast.episode
        summary = podcast.summary
        artist = podcast.artist
        year = podcast.year
        func artwork(_ image: PlatformImage?, named name: String) throws -> Data? {
            guard let image else { return nil }
            guard let data = archive(image) else { throw DraftArtworkError(name: name) }
            return data
        }
        logo = try artwork(podcast.logo, named: "cover art")
        chapters = try podcast.chapters.map { chapter in
            try ChapterValues(title: chapter.title, url: chapter.url, startTime: chapter.startTime,
                              endTime: chapter.endTime, isHidden: chapter.isHidden, elementID: chapter.elementID,
                              imageDescription: chapter.imageDescription,
                              image: artwork(chapter.image, named: "artwork for “\(chapter.title)”"))
        }
    }

    private struct DraftArtworkError: LocalizedError {
        let name: String
        var errorDescription: String? { "Couldn’t archive the \(name)." }
    }

    /// Replaces the episode's metadata and chapters with the draft's.
    func apply(to podcast: Podcast) {
        podcast.title = title
        podcast.episode = episode
        podcast.summary = summary
        podcast.artist = artist
        podcast.year = year
        podcast.logo = logo.flatMap { PlatformImage(data: $0) }
        let duration = podcast.durationInMillis ?? 0
        podcast.chapters = chapters.map { values in
            let chapter = Chapter(title: values.title, url: values.url, startTime: values.startTime,
                                  endTime: values.endTime, podcastDuration: duration, isHidden: values.isHidden)
            chapter.elementID = values.elementID
            chapter.imageDescription = values.imageDescription
            chapter.image = values.image.flatMap { PlatformImage(data: $0) }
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

    let folder: URL
    let importedDirectory: URL
    /// Atomic writes leave the previous draft intact if a write fails.
    var writeData: (Data, URL) throws -> Void = { data, url in try data.write(to: url, options: .atomic) }
    var archiveImage: (PlatformImage) -> Data? = { $0.archivalRepresentation() }
    var removeDraft: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
    var coordinateWrite: (URL, (URL) -> Void) throws -> Void = { url, write in
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error, byAccessor: write)
        if let error { throw error }
    }

    init(folder: URL, importedDirectory: URL) {
        self.folder = folder
        self.importedDirectory = importedDirectory
    }

    enum Stored: Equatable { case none, draft(EditDraft), unreadable(String) }
    enum LoadOutcome: Equatable { case none, applied, confirm, unreadable(String), identityUnavailable(String) }
    enum KeepOutcome: Equatable { case notNeeded, written, failed(String) }

    fileprivate struct Revision: Equatable {
        let session: UUID
        let edit: UInt64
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

        var errorDescription: String? {
            "Couldn’t delete the draft for \(url.lastPathComponent): \(cause.localizedDescription)"
        }
    }

    private struct Session {
        let id = UUID()
        weak var podcast: Podcast?
        var url: URL
        var identity: EditDraft.FileIdentity?
        var awaitingAnswer: EditDraft?
        var unreadDraft = false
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

    func identity(of url: URL) throws -> EditDraft.FileIdentity {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = (attributes[.size] as? NSNumber)?.int64Value,
              let modified = attributes[.modificationDate] as? Date else {
            throw CocoaError(.fileReadUnknown)
        }
        return EditDraft.FileIdentity(path: key(for: url), size: size, modified: modified)
    }

    func stored(for url: URL) -> Stored {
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

    /// Resolves a draft after a tagged Save or Encode, Don't Save, Discard, or file deletion.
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
        draftRevisions[key] = nil
        if let session, self.key(for: session.url) == key {
            self.session?.awaitingAnswer = nil
            self.session?.unreadDraft = false
        }
        return nil
    }

    func importedFileDeleted(at url: URL) -> ResolutionError? {
        if let session, key(for: session.url) == key(for: url) { self.session = nil }
        return resolve(for: url)
    }

    func discardEdits(in audioFile: AudioFile) -> ResolutionError? {
        guard let session, session.podcast === audioFile.podcast else { return nil }
        if session.identity != nil, session.awaitingAnswer == nil, !session.unreadDraft,
           let error = resolve(for: session.url) {
            return error
        }
        self.session = nil
        return nil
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
        guard draftRevisions[key(for: error.url)] == error.revision else { return nil }
        return resolve(for: error.url)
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
            session = Session(podcast: podcast, url: url)
            return .identityUnavailable(error.localizedDescription)
        }
        session = Session(podcast: podcast, url: url, identity: loadedIdentity)
        switch stored(for: url) {
        case .none:
            return .none
        case .unreadable(let why):
            session?.unreadDraft = true
            return .unreadable(why)
        case .draft(let draft):
            guard draft.file == loadedIdentity else {
                session?.awaitingAnswer = draft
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
            message = "Unsaved edits kept for \(url.lastPathComponent) couldn’t be read (\(why)). "
                + "The draft was kept. Reopen the file to try again."
        case .identityUnavailable(let why):
            message = "Couldn’t read the size and date of \(url.lastPathComponent) (\(why)). "
                + "Any existing draft was kept. Reopen the file to try again."
        case .confirm:
            let sessionID = session?.id
            dialogs.present(DialogRequest(
                title: "This file changed after your unsaved edits were saved. Apply them anyway?",
                message: "\(url.lastPathComponent): Apply puts back your edits. Discard deletes them. Later keeps the draft for the next time you open the file.",
                style: .warning,
                choices: [.init(title: "Discard", role: .destructive), .init(title: "Apply", role: nil),
                          .init(title: "Later", role: .cancel)]
            ) { choice in
                guard let session = self.session, session.id == sessionID, session.podcast === audioFile.podcast,
                      let draft = session.awaitingAnswer else { return }
                switch choice {
                case 0:
                    if let failure = self.resolve(for: url) { self.offerResolutionRetry(failure, in: dialogs) }
                case 1:
                    self.session?.awaitingAnswer = nil
                    self.put(draft, on: audioFile)
                default:
                    break
                }
            })
            return
        }
        audioFile.errorMessage = audioFile.errorMessage.map { $0 + "\n\n" + message } ?? message
    }

    /// Keeps the loaded episode's unsaved edits when the app goes to the background.
    func keep(_ audioFile: AudioFile, window: URL?) -> KeepOutcome {
        guard audioFile.hasUnsavedChanges, !audioFile.isLoading, let session, session.podcast === audioFile.podcast,
              PadNavigation.autosaveTarget(window: window, loaded: audioFile.podcast.url) != nil,
              session.awaitingAnswer == nil else { return .notNeeded }
        guard !session.unreadDraft else {
            return .failed("Unsaved edits kept earlier for this file couldn't be read, so they were left as they are.")
        }
        guard let identity = session.identity else { return .failed("The file's size and date couldn't be read.") }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let draft = try EditDraft(podcast: audioFile.podcast, file: identity, archive: archiveImage)
            let data = try JSONEncoder().encode(draft)
            try writeData(data, draftURL(for: session.url))
            draftRevisions[key(for: session.url)] = Revision(session: session.id, edit: audioFile.editRevision)
            return .written
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Autosave must leave drafts awaiting a decision or a successful read alone.
    func autosave(_ audioFile: AudioFile, at url: URL) throws -> SaveResult? {
        guard !audioFile.isLoading, let session, session.podcast === audioFile.podcast,
              session.awaitingAnswer == nil, !session.unreadDraft, session.identity != nil else { return nil }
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
              let original = session.identity, let current = try? identity(of: url) else { return false }
        return original == current
    }

    /// A tagged Save resolves the source's draft. The written file becomes the loaded file.
    @discardableResult
    func save(_ audioFile: AudioFile, to url: URL, includeTags: Bool, coordinatedURL: URL? = nil) throws -> SaveResult {
        guard let session, session.podcast === audioFile.podcast, audioFile.podcast.file != nil, !audioFile.isLoading,
              session.url.standardizedFileURL == audioFile.podcast.url?.standardizedFileURL else {
            throw SaveError.episodeUnavailable
        }
        guard session.identity != nil, session.awaitingAnswer == nil, !session.unreadDraft else {
            throw SaveError.draftUnresolved
        }
        let tag = try audioFile.save(to: url, includeTags: includeTags, coordinatedURL: coordinatedURL)
        let failure = includeTags ? resolve(for: session.url) : nil
        let writtenIdentity = try? identity(of: url)
        if key(for: session.url) == key(for: url) {
            self.session?.url = url
            self.session?.identity = writtenIdentity
        } else {
            self.session = Session(podcast: audioFile.podcast, url: url, identity: writtenIdentity)
        }
        return SaveResult(tag: tag, resolutionError: failure)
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
        guard let session, session.podcast === audioFile.podcast, session.identity != nil,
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
        let covered = current.map { $0.session == snapshot.revision.session && $0.edit <= snapshot.revision.edit } ?? false
        guard current == snapshot.previousDraft || covered else { return nil }
        return resolve(for: snapshot.source)
    }

    private func put(_ draft: EditDraft, on audioFile: AudioFile) {
        draft.apply(to: audioFile.podcast)
        audioFile.selectedChapters = []
        audioFile.markAsModified()
    }
}
