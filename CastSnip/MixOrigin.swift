//
//  MixOrigin.swift
//  CastSnip
//
//  Getting back from the metadata window to the multitrack edit that made the open file,
//  and keeping what was typed on a mix when the edit is mixed again.
//
//  - MixOrigin: which saved edit (review log) made a mix, and the MP3s encoded from it.
//  - MixMetadataSnapshot: the episode and chapter metadata of the previous mix (or its MP3),
//    carried onto the next mix of the same edit. Chapters are matched by the editor's chapter
//    mark id (`ChapterSidecar.Entry.markID`), then Intro to Intro, then nearest start (±2 s).
//    A chapter whose title, link or art changed in the editor keeps the editor's new value;
//    otherwise what was typed in the metadata window wins. Old chapters with no match are
//    reported, never dropped silently.
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AutoEditKit
import Foundation

enum MixOrigin {
    static let key = "mixOrigins"
    static let maxEntries = 200

    /// The saved edit's review log file name (`review-<sha>-<sha>.json`) that made `file`.
    static func review(for file: URL, defaults: UserDefaults = .standard) -> String? {
        table(defaults)[file.standardizedFileURL.path] ?? HiddenMix.review(forMix: file)
    }

    static func record(file: URL, review: String, defaults: UserDefaults = .standard) {
        var t = table(defaults)
        t[file.standardizedFileURL.path] = review
        if t.count > maxEntries {   // drop entries whose files are gone
            t = t.filter { FileManager.default.fileExists(atPath: $0.key) }
        }
        defaults.set(t, forKey: key)
    }

    /// `to` was encoded from `from`: it comes from the same edit.
    static func carry(from: URL, to: URL, defaults: UserDefaults = .standard) {
        guard let r = review(for: from, defaults: defaults) else { return }
        record(file: to, review: r, defaults: defaults)
    }

    private static func table(_ defaults: UserDefaults) -> [String: String] {
        (defaults.dictionary(forKey: key) as? [String: String]) ?? [:]
    }

    /// The saved edit that made `file`: the recorded origin, else (files made before origins
    /// were recorded) the one edit whose tracks share the file's episode number
    /// (`mostlysecurity468.mp3` ← `jon_episode_468` + `mostly_eric_468`).
    static func savedEdit(for file: URL, in edits: [MultitrackEditorModel.SavedEdit],
                          defaults: UserDefaults = .standard) -> MultitrackEditorModel.SavedEdit? {
        if let r = review(for: file, defaults: defaults), let e = edits.first(where: { $0.url.lastPathComponent == r }) {
            return e
        }
        let name = file.deletingPathExtension().lastPathComponent
        guard let number = name.matches(of: /\d+/).last.map({ String($0.output) }) else { return nil }
        let matching = edits.filter { e in
            ShowDefaultsStore.episodeNumber(fromTracks: e.log.sources.map { URL(fileURLWithPath: $0.path) }) == number
        }
        return matching.count == 1 ? matching[0] : nil
    }
}

/// What was typed on a mix (or the MP3 made from it), to put back on the next mix of the edit.
struct MixMetadataSnapshot {
    struct ChapterInfo {
        var start: UInt32
        var title: String
        var url: String
        var image: PlatformImage?
        var imageDescription: String
        var isHidden: Bool
        /// The editor's chapter mark and what the editor said last time (nil if unknown).
        var markID: UUID?
        var editorEntry: ChapterSidecar.Entry?

        var hasContent: Bool { !title.isEmpty || !url.isEmpty || image != nil }
        var timeLabel: String { String(format: "%d:%02d", Int(start / 1000) / 60, Int(start / 1000) % 60) }
    }

    var title: String
    var episode: String
    var summary: String
    var artist: String
    var year: String
    var logo: PlatformImage?
    var chapters: [ChapterInfo]

    struct Outcome {
        var matched = 0
        var unmatched: [ChapterInfo] = []
        /// A line for the person, or nil when everything found a place.
        var note: String? {
            let lost = unmatched.filter(\.hasContent)
            guard !lost.isEmpty else { return nil }
            let list = lost.map { c in
                "• \(c.timeLabel) \(c.title.isEmpty ? "(untitled)" : c.title)" + (c.url.isEmpty ? "" : " — \(c.url)")
            }.joined(separator: "\n")
            return "Titles, summary and art from the previous mix were carried over. "
                + "\(lost.count == 1 ? "This chapter has" : "These chapters have") no match in the new mix "
                + "(removed or moved in the edit), so add \(lost.count == 1 ? "it" : "them") again if needed:\n\(list)"
        }
    }

    static let nearSeconds = 0.05
    static let matchWindowMillis: UInt32 = 2000

    init(podcast: Podcast, previousSidecar: ChapterSidecar?) {
        title = podcast.title; episode = podcast.episode; summary = podcast.summary
        artist = podcast.artist; year = podcast.year; logo = podcast.logo
        chapters = podcast.chapters.map { c in
            let entry = previousSidecar?.entry(near: Double(c.startTime) / 1000, tolerance: Self.nearSeconds)
            return ChapterInfo(start: c.startTime, title: c.title, url: c.url, image: c.image,
                               imageDescription: c.imageDescription, isHidden: c.isHidden,
                               markID: entry?.markID, editorEntry: entry)
        }
    }

    /// Put the snapshot on `podcast` (a new mix of the same edit, with `newSidecar` next to it).
    @discardableResult
    func apply(to podcast: Podcast, newSidecar: ChapterSidecar?) -> Outcome {
        func fill(_ old: String, _ field: inout String) { if !old.trimmingCharacters(in: .whitespaces).isEmpty { field = old } }
        fill(title, &podcast.title); fill(episode, &podcast.episode); fill(summary, &podcast.summary)
        fill(artist, &podcast.artist); fill(year, &podcast.year)
        if let logo { podcast.logo = logo }

        let newEntries = podcast.chapters.map { newSidecar?.entry(near: Double($0.startTime) / 1000, tolerance: Self.nearSeconds) }
        var taken = Set<Int>()
        var outcome = Outcome()
        for old in chapters {
            var index: Int?
            if let id = old.markID {
                index = newEntries.indices.first { !taken.contains($0) && newEntries[$0]?.markID == id }
            }
            if index == nil, old.start == 0 {
                index = podcast.chapters.indices.first { !taken.contains($0) && podcast.chapters[$0].startTime == 0 }
            }
            if index == nil, old.markID == nil {   // a chapter the editor didn't make: nearest start
                index = podcast.chapters.indices
                    .filter { !taken.contains($0) && Self.distance(podcast.chapters[$0].startTime, old.start) <= Self.matchWindowMillis }
                    .min { Self.distance(podcast.chapters[$0].startTime, old.start) < Self.distance(podcast.chapters[$1].startTime, old.start) }
            }
            guard let i = index else { outcome.unmatched.append(old); continue }
            taken.insert(i); outcome.matched += 1
            let c = podcast.chapters[i], editorNow = newEntries[i]
            // the editor changed this field since the previous mix: its new value stands
            let titleChanged = old.editorEntry.map { $0.title != editorNow?.title } ?? false
            let urlChanged = old.editorEntry.map { ($0.url ?? "") != (editorNow?.url ?? "") } ?? false
            let artChanged = old.editorEntry.map { $0.image != editorNow?.image } ?? false
            if !titleChanged, !old.title.isEmpty { c.title = old.title }
            if !urlChanged, !old.url.isEmpty { c.url = old.url }
            if !artChanged, let image = old.image { c.image = image; c.imageDescription = old.imageDescription }
            c.isHidden = old.isHidden
        }
        return outcome
    }

    private static func distance(_ a: UInt32, _ b: UInt32) -> UInt32 { a > b ? a - b : b - a }
}

/// Snapshots waiting for their mix to open (Mix & Finish → the new document's load).
@MainActor
enum RemixCarryOver {
    private static var pending: [String: MixMetadataSnapshot] = [:]

    static func put(_ snapshot: MixMetadataSnapshot, for mix: URL) { pending[mix.standardizedFileURL.path] = snapshot }

    static func take(for url: URL) -> MixMetadataSnapshot? { pending.removeValue(forKey: url.standardizedFileURL.path) }
}

