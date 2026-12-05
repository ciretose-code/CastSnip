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

    init(podcast: Podcast, file: FileIdentity, archive: (PlatformImage) -> Data?,
         decode: (Data) -> PlatformImage?) throws {
        self.file = file
        title = podcast.title
        episode = podcast.episode
        summary = podcast.summary
        artist = podcast.artist
        year = podcast.year
        func artwork(_ image: PlatformImage?, named name: String) throws -> Data? {
            guard let image else { return nil }
            guard let data = archive(image), decode(data) != nil else { throw DraftArtworkError(name: name) }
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

    /// The cover art, then each chapter's art, decoded. Nil when any of it can't be decoded.
    func images(decode: (Data) -> PlatformImage?) -> [PlatformImage?]? {
        var images: [PlatformImage?] = []
        for data in [logo] + chapters.map(\.image) {
            guard let data else {
                images.append(nil)
                continue
            }
            guard let image = decode(data) else { return nil }
            images.append(image)
        }
        return images
    }

    /// Replaces the episode's metadata and chapters with the draft's, using `images(decode:)`.
    func apply(to podcast: Podcast, images: [PlatformImage?]) {
        podcast.title = title
        podcast.episode = episode
        podcast.summary = summary
        podcast.artist = artist
        podcast.year = year
        podcast.logo = images[0]
        let duration = podcast.durationInMillis ?? 0
        podcast.chapters = zip(chapters, images.dropFirst()).map { values, image in
            let chapter = Chapter(title: values.title, url: values.url, startTime: values.startTime,
                                  endTime: values.endTime, podcastDuration: duration, isHidden: values.isHidden)
            chapter.elementID = values.elementID
            chapter.imageDescription = values.imageDescription
            chapter.image = image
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
    private static let undecodableArtwork = "its artwork couldn’t be decoded"

    let folder: URL
    let importedDirectory: URL
    /// Atomic writes leave the previous draft intact if a write fails.
    var writeData: (Data, URL) throws -> Void = { data, url in try data.write(to: url, options: .atomic) }
    var archiveImage: (PlatformImage) -> Data? = { $0.archivalRepresentation() }
    var decodeImage: (Data) -> PlatformImage? = {
        #if os(iOS)
        // Reading the pixel data forces the lazy decoder to finish.
        guard let image = PlatformImage(data: $0), image.cgImage?.dataProvider?.data != nil else { return nil }
        return image
        #else
        PlatformImage(data: $0)
        #endif
    }
    var readAttributes: (URL) throws -> [FileAttributeKey: Any] = {
        try FileManager.default.attributesOfItem(atPath: $0.path)
    }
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
    enum LoadOutcome: Equatable {
        case none, applied, confirm, unreadable(String), identityUnavailable(String), draftNotChecked
    }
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
        var identity: EditDraft.FileIdentity
        var awaitingAnswer: EditDraft?
        var unreadDraft = false
        /// The Apply/Discard question while it is shown or queued.
        var question: UUID?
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

    /// A file in `folder` for a new copy named `name` that has neither an audio file nor a draft:
    /// `name`, then `name copy`, `name copy 2` … (as imports are named).
    func freeDestination(for name: String, in folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var n = 0
        while true {
            let candidate = folder.appendingPathComponent(ImportedFilesStore.keepBothName(name, n))
            if !FileManager.default.fileExists(atPath: candidate.path),
               !FileManager.default.fileExists(atPath: draftURL(for: candidate).path) {
                return candidate
            }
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

    /// Deletes the draft after a tagged Save or Encode, Don't Save, Discard, or file deletion.
    /// Returns nil when it succeeded, including when there was no draft.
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
        if session.awaitingAnswer == nil, !session.unreadDraft,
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
        session = Session(podcast: podcast, url: url, identity: loadedIdentity)
        switch stored(for: url) {
        case .none:
            return .none
        case .unreadable(let why):
            session?.unreadDraft = true
            return .unreadable(why)
        case .draft(let draft):
            guard let images = draft.images(decode: decodeImage) else {
                session?.unreadDraft = true
                audioFile.readOnlyReason = Self.unreadableDraftMessage(for: url, why: Self.undecodableArtwork)
                return .unreadable(Self.undecodableArtwork)
            }
            guard draft.file == loadedIdentity else {
                session?.awaitingAnswer = draft
                audioFile.readOnlyReason = Self.awaitingAnswerReason
                return .confirm
            }
            put(draft, images: images, on: audioFile)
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
            answer: { choice in self.answerChangedFile(apply: choice == 1, sessionID: sessionID, audioFile: audioFile) },
            onDismiss: {
                if self.session?.id == sessionID { self.session?.question = nil }
            })
        self.session?.question = request.id
        dialogs.present(request)
    }

    private func answerChangedFile(apply: Bool, sessionID: UUID, audioFile: AudioFile) {
        guard let session, session.id == sessionID, session.podcast === audioFile.podcast,
              let draft = session.awaitingAnswer else { return }
        self.session?.question = nil
        guard apply else {
            if resolve(for: session.url) == nil {
                audioFile.readOnlyReason = nil
            } else {
                audioFile.errorMessage = Self.removalFailedMessage
            }
            return
        }
        self.session?.awaitingAnswer = nil
        guard let images = draft.images(decode: decodeImage) else {
            self.session?.unreadDraft = true
            let message = Self.unreadableDraftMessage(for: session.url, why: Self.undecodableArtwork)
            audioFile.readOnlyReason = message
            audioFile.errorMessage = message
            return
        }
        put(draft, images: images, on: audioFile)
        audioFile.readOnlyReason = nil
    }

    private static func unreadableDraftMessage(for url: URL, why: String) -> String {
        "Unsaved edits kept for \(url.lastPathComponent) couldn’t be read (\(why)). "
            + "The draft was kept. Reopen the file to try again."
    }

    /// Keeps the loaded episode's unsaved edits when the app goes to the background.
    func keep(_ audioFile: AudioFile, window: URL?) -> KeepOutcome {
        guard audioFile.hasUnsavedChanges, !audioFile.isLoading, let session, session.podcast === audioFile.podcast,
              PadNavigation.autosaveTarget(window: window, loaded: audioFile.podcast.url) != nil,
              session.awaitingAnswer == nil else { return .notNeeded }
        guard !session.unreadDraft else {
            return .failed("Unsaved edits kept earlier for this file couldn't be read, so they were left as they are.")
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let draft = try EditDraft(podcast: audioFile.podcast, file: session.identity,
                                      archive: archiveImage, decode: decodeImage)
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
        guard let session, session.podcast === audioFile.podcast, audioFile.podcast.file != nil, !audioFile.isLoading,
              session.url.standardizedFileURL == audioFile.podcast.url?.standardizedFileURL else {
            throw SaveError.episodeUnavailable
        }
        guard session.awaitingAnswer == nil, !session.unreadDraft else {
            throw SaveError.draftUnresolved
        }
        let tag = try audioFile.save(to: url, includeTags: includeTags, coordinatedURL: coordinatedURL)
        let failure = includeTags ? resolve(for: session.url) : nil
        guard let writtenIdentity = try? identity(of: url) else {
            self.session = nil
            audioFile.readOnlyReason = "Couldn’t check \(url.lastPathComponent) after saving it. Reopen it to keep editing."
            return SaveResult(tag: tag, resolutionError: failure)
        }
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
        let covered = current.map { $0.session == snapshot.revision.session && $0.edit <= snapshot.revision.edit } ?? false
        guard current == snapshot.previousDraft || covered else { return nil }
        return resolve(for: snapshot.source)
    }

    private func put(_ draft: EditDraft, images: [PlatformImage?], on audioFile: AudioFile) {
        draft.apply(to: audioFile.podcast, images: images)
        audioFile.selectedChapters = []
        audioFile.markAsModified()
    }
}
