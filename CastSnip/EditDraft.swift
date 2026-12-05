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

    init(podcast: Podcast, file: FileIdentity) {
        self.file = file
        title = podcast.title
        episode = podcast.episode
        summary = podcast.summary
        artist = podcast.artist
        year = podcast.year
        logo = podcast.logo?.archivalRepresentation()
        chapters = podcast.chapters.map { chapter in
            ChapterValues(title: chapter.title, url: chapter.url, startTime: chapter.startTime,
                          endTime: chapter.endTime, isHidden: chapter.isHidden, elementID: chapter.elementID,
                          imageDescription: chapter.imageDescription, image: chapter.image?.archivalRepresentation())
        }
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

    init(folder: URL, importedDirectory: URL) {
        self.folder = folder
        self.importedDirectory = importedDirectory
    }

    enum Stored: Equatable { case none, draft(EditDraft), unreadable(String) }
    enum LoadOutcome: Equatable { case none, applied, confirm, unreadable(String) }
    enum KeepOutcome: Equatable { case notNeeded, written, failed(String) }

    private struct Session {
        weak var podcast: Podcast?
        var url: URL
        var identity: EditDraft.FileIdentity?
        var awaitingAnswer: EditDraft?
        var unreadDraft = false
    }
    private var session: Session?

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
    func resolve(for url: URL?) {
        guard let url else { return }
        do {
            try FileManager.default.removeItem(at: draftURL(for: url))
        } catch {
            let underlying = error as NSError
            guard underlying.domain == NSCocoaErrorDomain,
                  underlying.code == CocoaError.fileNoSuchFile.rawValue else { return }
        }
        if let session, key(for: session.url) == key(for: url) {
            self.session?.awaitingAnswer = nil
            self.session?.unreadDraft = false
        }
    }

    // MARK: The editor

    /// Records a successful load and restores a matching draft. A mismatch needs confirmation.
    func didLoad(_ audioFile: AudioFile, from url: URL) -> LoadOutcome {
        let podcast = audioFile.podcast
        guard podcast.url?.standardizedFileURL == url.standardizedFileURL, podcast.file != nil,
              session?.podcast !== podcast else { return .none }
        let loadedIdentity = try? identity(of: url)
        session = Session(podcast: podcast, url: url, identity: loadedIdentity)
        switch stored(for: url) {
        case .none:
            return .none
        case .unreadable(let why):
            session?.unreadDraft = true
            return .unreadable(why)
        case .draft(let draft):
            guard let loadedIdentity, draft.file == loadedIdentity else {
                session?.awaitingAnswer = draft
                return .confirm
            }
            put(draft, on: audioFile)
            return .applied
        }
    }

    func answer(apply: Bool, draftFor url: URL, in audioFile: AudioFile) {
        guard apply else { resolve(for: url); return }
        guard let session, session.podcast === audioFile.podcast, key(for: session.url) == key(for: url),
              let draft = session.awaitingAnswer else { return }
        self.session?.awaitingAnswer = nil
        put(draft, on: audioFile)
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
            let data = try JSONEncoder().encode(EditDraft(podcast: audioFile.podcast, file: identity))
            try writeData(data, draftURL(for: session.url))
            return .written
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Autosave must leave drafts awaiting a decision or a successful read alone.
    func canAutosave(_ audioFile: AudioFile, at url: URL) -> Bool {
        guard !audioFile.isLoading, let session, session.awaitingAnswer == nil, !session.unreadDraft else { return false }
        return fileUnchanged(audioFile, at: url)
    }

    /// True when the URL names the loaded episode's file and its identity still matches.
    func fileUnchanged(_ audioFile: AudioFile, at url: URL) -> Bool {
        guard let session, session.podcast === audioFile.podcast,
              session.url.standardizedFileURL == url.standardizedFileURL,
              let original = session.identity, let current = try? identity(of: url) else { return false }
        return original == current
    }

    /// A tagged Save resolves the source's draft. The written file becomes the loaded file.
    @discardableResult
    func save(_ audioFile: AudioFile, to url: URL, includeTags: Bool) throws -> Data {
        let source = audioFile.podcast.url
        let tag = try audioFile.save(to: url, includeTags: includeTags)
        if includeTags { resolve(for: source) }
        if let session, session.podcast === audioFile.podcast {
            let writtenIdentity = try? identity(of: url)
            if key(for: session.url) == key(for: url) {
                self.session?.url = url
                self.session?.identity = writtenIdentity
            } else {
                self.session = Session(podcast: audioFile.podcast, url: url, identity: writtenIdentity)
            }
        }
        return tag
    }

    /// A tagged MP3 holds the episode's edits.
    func encodeFinished(source: URL, written: URL, includeTags: Bool) {
        if includeTags && AudioFile.isMP3(written) { resolve(for: source) }
    }

    private func put(_ draft: EditDraft, on audioFile: AudioFile) {
        draft.apply(to: audioFile.podcast)
        audioFile.selectedChapters = []
        audioFile.markAsModified()
    }
}
