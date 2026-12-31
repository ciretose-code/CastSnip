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
//    otherwise what was typed in the metadata window wins. Changes already returned to the
//    multitrack edit follow that edit, and chapter timing changes that could not be placed are reported.
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AutoEditKit
import CryptoKit
import AVFoundation
import Foundation

enum MixOrigin {
    static let key = "mixOrigins"
    static let maxEntries = 200
    private static let paths = ContainerPaths()

    private static func pathKey(_ file: URL) -> String { paths.stored(file.standardizedFileURL.path) }

    /// Normalize all the records for a file together, using the recorded revision to resolve
    /// collisions between paths from different containers.
    private static func migrateTables(_ defaults: UserDefaults) {
        guard paths.home != nil else { return }
        let identityKey = "mixOriginIdentities"
        let keys = [key, identityKey, "mixChapterSources", "mixChapterReturns", "mixChapterDiskBaselines"]
        var tables = keys.map { defaults.dictionary(forKey: $0) ?? [:] }
        let allPaths = Set(tables.flatMap { $0.keys })
        let groups = Dictionary(grouping: allPaths, by: { paths.stored($0) })
        var changed = false
        for (path, aliases) in groups where aliases.contains(where: { $0 != path }) {
            let winner: String?
            if aliases.count == 1 {
                winner = aliases[0]
            } else {
                let file = URL(fileURLWithPath: paths.resolve(path))
                let identity = FileIdentity(file)
                let matching = aliases.filter { alias in
                    guard let identity, let data = tables[1][alias] as? Data,
                          let recorded = try? JSONDecoder().decode(FileIdentity.self, from: data) else { return false }
                    return identity == recorded
                }
                if matching.contains(path) {
                    winner = path
                } else if matching.count == 1 {
                    winner = matching[0]
                } else if matching.isEmpty, aliases.contains(path),
                          tables[1][path] != nil || aliases.allSatisfy({ tables[1][$0] == nil }) {
                    winner = path
                } else {
                    // Ambiguous or stale records cannot establish the current file's origin.
                    winner = nil
                }
            }
            for index in tables.indices {
                let value = winner.flatMap { tables[index][$0] }
                for alias in aliases { tables[index][alias] = nil }
                tables[index][path] = value
            }
            if winner == nil { tables[1][path] = Data() }
            changed = true
        }
        if changed {
            for (key, table) in zip(keys, tables) { defaults.set(table, forKey: key) }
        }
    }

    private static func dataTable(_ defaults: UserDefaults, key: String) -> [String: Data] {
        migrateTables(defaults)
        return defaults.dictionary(forKey: key) as? [String: Data] ?? [:]
    }

    /// The saved edit's review log file name (`review-<sha>-<sha>.json`) that made `file`.
    static func review(for file: URL, defaults: UserDefaults = .standard) -> String? {
        guard identityMatches(file, defaults: defaults) else { return nil }
        let path = pathKey(file)
        if let review = table(defaults)[path] { return review }
        if recordedIdentities(defaults)[path] != nil { return nil }
        return HiddenMix.review(forMix: file)
    }

    static func record(file: URL, review: String, defaults: UserDefaults = .standard) {
        var t = table(defaults)
        t[pathKey(file)] = review
        if t.count > maxEntries {   // drop entries whose files are gone
            t = t.filter { FileManager.default.fileExists(atPath: paths.resolve($0.key)) }
        }
        defaults.set(t, forKey: key)
        // WAV mix origins can be registered before rendering replaces the file.
        // Encoded MP3 origins are registered after the output has been written.
        if AudioFile.isMP3(file) { recordIdentity(file, defaults: defaults) }
    }

    /// Publish the render's identity and original chapter baseline only after writing both files.
    static func recordRenderedMix(file: URL, review: String, sidecar: ChapterSidecar, defaults: UserDefaults) {
        record(file: file, review: review, defaults: defaults)
        recordIdentity(file, defaults: defaults)
        var baseline = MetadataChapterBaseline(sidecar: sidecar, mp3: false)
        baseline.verifiedIdentity = FileIdentity(file)
        store(nil, for: file, defaults: defaults)
        storePersisted(baseline, for: file, defaults: defaults)
    }

    /// Only an association established at render or encode time can prove a deletion.
    static func canDeleteChapters(for file: URL, sidecar: ChapterSidecar, complete: Bool, defaults: UserDefaults) -> Bool {
        guard complete, recordedIdentities(defaults)[pathKey(file)] != nil,
              identityMatches(file, defaults: defaults) else { return false }
        guard let identity = FileIdentity(file) else { return false }
        return persistedBaseline(for: file, sidecar: sidecar, defaults: defaults)?.verifiedIdentity == identity
    }

    struct FileIdentity: Codable, Equatable, Sendable {
        var size: UInt64
        var modified: Date
        var inode: UInt64
        var device: UInt64

        init?(_ file: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.resolvingSymlinksInPath().path),
                  let size = attributes[.size] as? NSNumber,
                  let modified = attributes[.modificationDate] as? Date,
                  let inode = attributes[.systemFileNumber] as? NSNumber,
                  let device = attributes[.systemNumber] as? NSNumber else { return nil }
            self.size = size.uint64Value
            self.modified = modified
            self.inode = inode.uint64Value
            self.device = device.uint64Value
        }
    }

    private static func recordedIdentities(_ defaults: UserDefaults) -> [String: Data] {
        dataTable(defaults, key: "mixOriginIdentities")
    }

    private static func recordIdentity(_ file: URL, defaults: UserDefaults) {
        var records = recordedIdentities(defaults)
        records[pathKey(file)] = FileIdentity(file).flatMap { try? JSONEncoder().encode($0) }
            ?? (FileManager.default.fileExists(atPath: file.path) ? Data() : nil)
        if records.count > maxEntries {
            records = records.filter { FileManager.default.fileExists(atPath: paths.resolve($0.key)) }
        }
        defaults.set(records, forKey: "mixOriginIdentities")
    }

    /// Older encoded files recorded only their path. Pin the loaded revision to reject
    /// later replacements while leaving the original association unverified.
    static func pinLoadedMP3(_ file: URL, defaults: UserDefaults) {
        guard AudioFile.isMP3(file), recordedIdentities(defaults)[pathKey(file)] == nil,
              let review = review(for: file, defaults: defaults) else { return }
        record(file: file, review: review, defaults: defaults)
    }

    private static func identityMatches(_ file: URL, defaults: UserDefaults) -> Bool {
        guard let data = recordedIdentities(defaults)[pathKey(file)] else { return true }
        guard let recorded = try? JSONDecoder().decode(FileIdentity.self, from: data) else { return false }
        return FileIdentity(file) == recorded
    }

    /// `to` was encoded from `from`: it comes from the same edit.
    static func carry(from: URL, to: URL, defaults: UserDefaults = .standard,
                      chapters: MetadataChapterBaseline? = nil, includesChapters: Bool = true) {
        carry(from: from, to: to, defaults: defaults, chapters: chapters, includesChapters: includesChapters,
              sourceReview: review(for: from, defaults: defaults))
    }

    /// The review is captured before writing, which may replace the source itself.
    static func carry(from: URL, to: URL, defaults: UserDefaults = .standard,
                      chapters: MetadataChapterBaseline?, includesChapters: Bool, sourceReview: String?) {
        let path = pathKey(to)
        let r = sourceReview
        var copies = dataTable(defaults, key: "mixChapterSources")
        guard r != nil || table(defaults)[path] != nil || copies[path] != nil
                || dataTable(defaults, key: "mixChapterReturns")[path] != nil
                || dataTable(defaults, key: "mixChapterDiskBaselines")[path] != nil else { return }
        var sidecar = r != nil && includesChapters ? chapters?.sidecar ?? chapterSidecar(for: from, defaults: defaults) : nil
        if let r {
            record(file: to, review: r, defaults: defaults)
        } else {
            var origins = table(defaults)
            origins[path] = nil
            defaults.set(origins, forKey: key)
            recordIdentity(to, defaults: defaults)
        }
        if let original = sidecar, original.timeline == nil, original.mixDuration == nil,
           let audio = try? AVAudioFile(forReading: from) {
            sidecar?.mixDuration = Double(audio.length) / audio.processingFormat.sampleRate
        }
        copies[path] = sidecar.flatMap { try? JSONEncoder().encode($0) } ?? Data()
        if copies.count > maxEntries {
            copies = copies.filter { FileManager.default.fileExists(atPath: paths.resolve($0.key)) }
        }
        defaults.set(copies, forKey: "mixChapterSources")
        var chapters = chapters
        if let sidecar { chapters?.sidecar = sidecar }
        if chapters?.verifiedIdentity != nil { chapters?.verifiedIdentity = FileIdentity(to) }
        let encoded = sidecar == nil ? nil : chapters
        store(nil, for: to, defaults: defaults)
        storePersisted(encoded, for: to, defaults: defaults)
    }

    static func chapterSidecar(for file: URL, defaults: UserDefaults = .standard,
                               mixRoot: URL = MixCache.directory) -> ChapterSidecar? {
        guard identityMatches(file, defaults: defaults) else { return nil }
        if AudioFile.isMP3(file),
           let data = dataTable(defaults, key: "mixChapterSources")[pathKey(file)] {
            return try? JSONDecoder().decode(ChapterSidecar.self, from: data)
        }
        if let sidecar = try? ChapterSidecar.read(ChapterSidecar.url(forMix: file)) { return sidecar }
        guard AudioFile.isMP3(file), let review = review(for: file, defaults: defaults),
              review.hasPrefix("review-"), !review.contains("/"),
              let created = try? file.resourceValues(forKeys: [.creationDateKey]).creationDate,
              let audio = try? AVAudioFile(forReading: file) else { return nil }

        // Encodes from older builds only recorded their review name. Recover a sidecar only
        // if one cached render of that edit could have made this file.
        let duration = Double(audio.length) / audio.processingFormat.sampleRate
        let manager = FileManager.default
        let name = file.deletingPathExtension().lastPathComponent
        let classic = mixRoot.appendingPathComponent(name).appendingPathExtension("wav")
        let owner = HiddenMix.folder(forReview: review, in: mixRoot)
        let runs = (try? manager.contentsOfDirectory(at: owner, includingPropertiesForKeys: nil)) ?? []
        var candidates = runs.map { $0.appendingPathComponent(name).appendingPathExtension("wav") }
            .filter { HiddenMix.isComplete($0, review: review, in: mixRoot) }
        if self.review(for: classic, defaults: defaults) == review { candidates.append(classic) }
        let possible = candidates.compactMap { mix -> ChapterSidecar? in
            guard let modified = try? mix.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  modified <= created, let wav = try? AVAudioFile(forReading: mix),
                  var sidecar = try? ChapterSidecar.read(ChapterSidecar.url(forMix: mix)) else { return nil }
            let mixDuration = Double(wav.length) / wav.processingFormat.sampleRate
            // MP3 encoding can add a small number of padding frames.
            guard abs(mixDuration - duration) <= 0.3 else { return nil }
            if sidecar.timeline == nil { sidecar.mixDuration = mixDuration }
            return sidecar
        }
        return possible.count == 1 ? possible[0] : nil
    }

    static func baseline(for file: URL, sidecar: ChapterSidecar, defaults: UserDefaults = .standard) -> MetadataChapterBaseline? {
        readBaseline(for: file, sidecar: sidecar, key: "mixChapterReturns", defaults: defaults)
    }

    static func persistedBaseline(for file: URL, sidecar: ChapterSidecar, defaults: UserDefaults = .standard) -> MetadataChapterBaseline? {
        readBaseline(for: file, sidecar: sidecar, key: "mixChapterDiskBaselines", defaults: defaults)
    }

    private static func readBaseline(for file: URL, sidecar: ChapterSidecar, key: String, defaults: UserDefaults) -> MetadataChapterBaseline? {
        guard identityMatches(file, defaults: defaults),
              let data = dataTable(defaults, key: key)[pathKey(file)],
              let baseline = try? JSONDecoder().decode(MetadataChapterBaseline.self, from: data),
              baseline.sidecar == sidecar else { return nil }
        return baseline
    }

    static func store(_ baseline: MetadataChapterBaseline?, for file: URL, defaults: UserDefaults = .standard) {
        writeBaseline(baseline, for: file, key: "mixChapterReturns", defaults: defaults)
    }

    static func storePersisted(_ baseline: MetadataChapterBaseline?, for file: URL, defaults: UserDefaults = .standard) {
        writeBaseline(baseline, for: file, key: "mixChapterDiskBaselines", defaults: defaults)
    }

    private static func writeBaseline(_ baseline: MetadataChapterBaseline?, for file: URL, key: String, defaults: UserDefaults) {
        var records = dataTable(defaults, key: key)
        records[pathKey(file)] = baseline.flatMap { try? JSONEncoder().encode($0) }
        if records.count > maxEntries {
            records = records.filter { FileManager.default.fileExists(atPath: paths.resolve($0.key)) }
        }
        defaults.set(records, forKey: key)
    }

    private static func table(_ defaults: UserDefaults) -> [String: String] {
        migrateTables(defaults)
        return defaults.dictionary(forKey: key) as? [String: String] ?? [:]
    }

    /// The saved edit that made `file`: the recorded origin, else (files made before origins
    /// were recorded) the one edit whose tracks share the file's episode number
    /// (`mostlysecurity468.mp3` ← `jon_episode_468` + `mostly_eric_468`).
    static func savedEdit(for file: URL, in edits: [MultitrackEditorModel.SavedEdit],
                          defaults: UserDefaults = .standard) -> MultitrackEditorModel.SavedEdit? {
        if let r = review(for: file, defaults: defaults), let e = edits.first(where: { $0.url.lastPathComponent == r }) {
            return e
        }
        // A known replacement must not inherit an association based on its filename.
        guard recordedIdentities(defaults)[pathKey(file)] == nil else { return nil }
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
        var reconciled = false
        var artNeedsCarryOver = false
        var unplaced = false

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
        var unplaced: [ChapterInfo] = []
        /// A line for the person, or nil when everything found a place.
        var note: String? {
            let lost = unmatched.filter(\.hasContent)
            guard !lost.isEmpty || !unplaced.isEmpty else { return nil }
            func list(_ chapters: [ChapterInfo]) -> String {
                chapters.map { c in
                    "• \(c.timeLabel) \(c.title.isEmpty ? "(untitled)" : c.title)" + (c.url.isEmpty ? "" : " — \(c.url)")
                }.joined(separator: "\n")
            }
            var notes: [String] = []
            if !lost.isEmpty {
                notes.append("Titles, summary and art from the previous mix were carried over. "
                    + "\(lost.count == 1 ? "This chapter has" : "These chapters have") no match in the new mix "
                    + "(removed or moved in the edit), so add \(lost.count == 1 ? "it" : "them") again if needed:\n" + list(lost))
            }
            if !unplaced.isEmpty {
                notes.append("These chapter timing changes could not be placed on the edit's timeline:\n" + list(unplaced))
            }
            return notes.joined(separator: "\n")
        }
    }

    static let nearSeconds = 0.05
    static let matchWindowMillis: UInt32 = 2000

    init(podcast: Podcast, previousSidecar: ChapterSidecar?, returnedBaseline: MetadataChapterBaseline? = nil) {
        title = podcast.title; episode = podcast.episode; summary = podcast.summary
        artist = podcast.artist; year = podcast.year; logo = podcast.logo
        let returned = returnedBaseline.flatMap { $0.returned ? $0 : nil }
        let matches = returned?.matches(podcast.chapters, mp3: podcast.url.map(AudioFile.isMP3) ?? false) ?? [:]
        chapters = podcast.chapters.enumerated().map { i, c in
            let entry = previousSidecar?.entry(near: Double(c.startTime) / 1000, tolerance: Self.nearSeconds)
            var info = ChapterInfo(start: c.startTime, title: c.title, url: c.url, image: c.image,
                                   imageDescription: c.imageDescription, isHidden: c.isHidden,
                                   markID: entry?.markID, editorEntry: entry)
            if let returned, let j = matches[i] {
                let row = returned.rows[j]
                info.markID = row.markID
                info.reconciled = row.start == c.startTime && row.title == c.title && row.url == c.url
                    && row.matchesArt(MetadataChapterBaseline.artDigest(c.image))
                info.artNeedsCarryOver = row.editorArtUnknown == true
                info.unplaced = row.unplaced
            }
            return info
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
            if old.unplaced {
                outcome.unplaced.append(old)
                if old.markID == nil { continue }
            }
            var index: Int?
            if let id = old.markID {
                index = newEntries.indices.first { !taken.contains($0) && newEntries[$0]?.markID == id }
            }
            if index == nil, old.markID == nil, old.start == 0 {
                index = podcast.chapters.indices.first { !taken.contains($0) && podcast.chapters[$0].startTime == 0 }
            }
            if index == nil, old.markID == nil, !old.reconciled {   // a chapter the editor didn't make: nearest start
                index = podcast.chapters.indices
                    .filter { !taken.contains($0) && Self.distance(podcast.chapters[$0].startTime, old.start) <= Self.matchWindowMillis }
                    .min { Self.distance(podcast.chapters[$0].startTime, old.start) < Self.distance(podcast.chapters[$1].startTime, old.start) }
            }
            guard let i = index else {
                if !old.reconciled { outcome.unmatched.append(old) }
                continue
            }
            taken.insert(i); outcome.matched += 1
            let c = podcast.chapters[i], editorNow = newEntries[i]
            if old.artNeedsCarryOver, editorNow?.image == nil, let image = old.image {
                c.image = image
                c.imageDescription = old.imageDescription
            }
            if old.reconciled { c.isHidden = old.isHidden; continue }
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

/// The values last seen in the metadata editor, and the editor values they were compared with.
struct MetadataChapterBaseline: Codable, Sendable {
    struct Row: Codable, Sendable {
        var id: UUID?
        var identity: Chapter.SourceIdentity?
        var start: UInt32
        var title: String
        var url: String
        var art: String?
        /// A JPEG re-encode can change pixels without changing the selected picture.
        var equivalentArt: String?
        var markID: UUID?
        var editor: ChapterMark?
        var editorTitle: String?
        var editorArtHash: String?
        /// A restored legacy review did not record whether the editor had artwork.
        var editorArtUnknown: Bool?
        var synthetic: Bool
        var unplaced = false
        /// Do not guess an identity for a chapter that was already explicitly matched or deleted.
        var identityOnly = false

        func matchesArt(_ digest: String?) -> Bool {
            art == digest || (equivalentArt != nil && equivalentArt == digest)
        }

        mutating func copyAssociation(from row: Row) {
            markID = row.markID
            editor = row.editor
            editorTitle = row.editorTitle
            editorArtHash = row.editorArtHash
            editorArtUnknown = row.editorArtUnknown
            synthetic = row.synthetic
            unplaced = row.unplaced
        }
    }

    var sidecar: ChapterSidecar
    var rows: [Row]
    var returned = false
    var documentID: UUID?
    var documentRevision: UInt64?
    /// Identity recorded together with the verified render or encode baseline.
    var verifiedIdentity: MixOrigin.FileIdentity?
    /// The generated leading Intro has no CHAP frame until the tags are saved.
    var generatedIntro: Row?

    /// Capture the actual chapter values read from disk, before restoring drafts or editing.
    func diskSnapshot(_ chapters: [Chapter]) -> Self {
        var snapshot = self
        snapshot.rows = chapters.map { chapter in
            Row(id: chapter.id, identity: chapter.sourceIdentity, start: chapter.startTime,
                title: chapter.title, url: chapter.url, art: Self.artDigest(chapter.image), synthetic: false,
                identityOnly: true)
        }
        return snapshot
    }

    /// After returning changes, the saved file still has its old chapter values. Associate
    /// those values with the editor's new baseline without treating discarded edits as changes.
    func persisted(after returned: Self, unreadRows: [Row] = []) -> Self {
        var snapshot = self
        // Retain the last known values of unread chapters for a subsequent successful read.
        var rows = snapshot.rows + unreadRows
        let count = rows.count
        if let intro = snapshot.generatedIntro { rows.append(intro) }
        var matched = Set<Int>()
        var used = Set<Int>()
        func associate(_ matches: (Row, Row) -> Bool) {
            for i in rows.indices where !matched.contains(i) {
                if let j = returned.rows.indices.first(where: { !used.contains($0) && matches(rows[i], returned.rows[$0]) }) {
                    rows[i].copyAssociation(from: returned.rows[j])
                    matched.insert(i)
                    used.insert(j)
                }
            }
        }
        associate { disk, row in disk.id != nil && disk.id == row.id }
        associate { disk, row in disk.identity != nil && disk.identity == row.identity }
        snapshot.rows = Array(rows.prefix(count))
        if snapshot.generatedIntro != nil { snapshot.generatedIntro = rows.last }
        snapshot.returned = true
        snapshot.documentID = returned.documentID
        snapshot.documentRevision = returned.documentRevision
        return snapshot
    }

    static func millis(_ seconds: Double) -> UInt32 {
        UInt32(max(0, min(Double(UInt32.max), (seconds * 1000 + 0.000001).rounded(.down))))
    }

    static func artDigest(_ image: PlatformImage?) -> String? {
        image?.pngRepresentation().map { SHA256.hash(data: $0).description }
    }

    init(sidecar: ChapterSidecar, mp3: Bool) {
        self.sidecar = sidecar
        var occurrences: [UInt32: Int] = [:]
        rows = sidecar.chapters.map { entry in
            let start = Self.millis(entry.start)
            let occurrence = occurrences[start, default: 0]
            occurrences[start] = occurrence + 1
            var image = entry.image.flatMap { PlatformImage(contentsOfFile: $0) }
            if mp3, let original = image, let jpeg = ID3Writer.jpegData(from: original) {
                image = PlatformImage(data: jpeg)
            }
            return Row(identity: mp3 ? nil : .marker(startTime: start, occurrence: occurrence),
                       start: start, title: entry.title, url: entry.url ?? "", art: Self.artDigest(image),
                       markID: entry.markID, editor: sidecar.editorChapters?.first { $0.id == entry.markID },
                       editorTitle: entry.title, editorArtHash: entry.imageHash, synthetic: entry.markID == nil && start == 0 && entry.title == "Intro")
        }
    }

    /// Match originals before looking at editable times, then match remaining MP3 chapters by time
    /// and unique title. Each original can be used once.
    func matches(_ chapters: [Chapter], mp3: Bool) -> [Int: Int] {
        var result: [Int: Int] = [:]
        var used = Set<Int>()
        func match(_ candidates: (Int, Row, Chapter) -> Bool) {
            for i in chapters.indices where result[i] == nil {
                let available = rows.indices.filter { !used.contains($0) && candidates($0, rows[$0], chapters[i]) }
                if available.count == 1, let j = available.first {
                    result[i] = j
                    used.insert(j)
                }
            }
        }
        match { _, row, chapter in row.id == chapter.id }
        match { _, row, chapter in row.identity != nil && row.identity == chapter.sourceIdentity }
        match { _, row, chapter in
            guard case .marker(let original, let occurrence) = row.identity,
                  case .marker(let loaded, let index) = chapter.sourceIdentity else { return false }
            return occurrence == index && abs(Int64(original) - Int64(loaded)) <= 1
        }
        if mp3 {
            match { _, row, chapter in
                !row.identityOnly && row.identity == nil && abs(Int64(row.start) - Int64(chapter.startTime)) <= 1
            }
            match { _, row, chapter in !row.identityOnly && row.identity == nil && row.title == chapter.title }
        }
        return result
    }

    /// The ID3 writer numbers the sorted chapters afresh. Preserve their associations across encoding.
    static func forEncoding(_ audioFile: AudioFile, source: URL, defaults: UserDefaults = .standard) -> MetadataChapterBaseline? {
        let podcast = audioFile.podcast
        let loaded = audioFile.loadedChapterBaseline
        guard audioFile.chapterMetadataLoaded, !audioFile.isLoading, audioFile.errorMessage == nil,
              AudioFile.isMP3(source) || audioFile.chapterReadComplete,
              audioFile.readOnlyReason == nil, audioFile.loadedFileIdentity == MixOrigin.FileIdentity(source),
              podcast.url?.standardizedFileURL == source.standardizedFileURL,
              MixOrigin.review(for: source, defaults: defaults) != nil,
              let sidecar = MixOrigin.chapterSidecar(for: source, defaults: defaults),
              loaded?.sidecar == sidecar else { return nil }
        guard var baseline = loaded else { return nil }
        baseline.verifiedIdentity = MixOrigin.canDeleteChapters(for: source, sidecar: sidecar,
            complete: audioFile.chapterReadComplete, defaults: defaults) ? audioFile.loadedFileIdentity : nil
        baseline.generatedIntro = nil
        let chapters = podcast.chapters.sorted()
        let matches = baseline.matches(chapters, mp3: AudioFile.isMP3(source))
        for j in baseline.rows.indices {
            baseline.rows[j].id = nil
            baseline.rows[j].identity = nil
            baseline.rows[j].identityOnly = true
        }
        for (i, j) in matches {
            baseline.rows[j].identity = .elementID(ID3Writer.chapterElementID(at: i))
            // ID3 pictures are JPEG encoded, so their decoded pixels can differ from the WAV's.
            let digest = artDigest(chapters[i].image)
            if baseline.rows[j].matchesArt(digest),
               let image = chapters[i].image, let jpeg = ID3Writer.jpegData(from: image),
               let encoded = artDigest(PlatformImage(data: jpeg)) {
                baseline.rows[j].equivalentArt = digest
                baseline.rows[j].art = encoded
            }
        }
        baseline.documentID = nil
        baseline.documentRevision = nil
        return baseline
    }
}

/// A return request belongs to one open metadata document and one saved edit. It is checked
/// again after the tracks have loaded, before making any changes.
@MainActor
final class MetadataChapterReturn {
    let audioFile: AudioFile
    let podcast: Podcast
    let file: URL
    let review: String
    private let originalSidecar: ChapterSidecar
    private var fileIdentityAtReturn: MixOrigin.FileIdentity?
    let defaults: UserDefaults
    let documentToken: UUID

    var sidecar: ChapterSidecar {
        // The disk snapshot is refreshed on a successful in-place save of this document.
        guard audioFile.chapterReturnToken == documentToken else { return originalSidecar }
        return audioFile.diskChapterSnapshot?.sidecar ?? originalSidecar
    }

    init?(audioFile: AudioFile, file: URL?, review: String, defaults: UserDefaults = .standard) {
        guard let file, audioFile.podcast.url?.standardizedFileURL == file.standardizedFileURL,
              let identity = audioFile.loadedFileIdentity, identity == MixOrigin.FileIdentity(file),
              let audio = audioFile.podcast.file, !audioFile.isLoading, audioFile.errorMessage == nil,
              audioFile.readOnlyReason == nil, audioFile.chapterMetadataLoaded,
              MixOrigin.review(for: file, defaults: defaults) == review,
              let sidecar = MixOrigin.chapterSidecar(for: file, defaults: defaults),
              audioFile.loadedChapterBaseline?.sidecar == sidecar,
              audioFile.diskChapterSnapshot?.sidecar == sidecar else { return nil }
        if let renderedDuration = sidecar.timeline.map({ Double($0.outputFrames) / $0.sampleRate }) ?? sidecar.mixDuration {
            let duration = Double(audio.length) / audio.processingFormat.sampleRate
            let tolerance = AudioFile.isMP3(file) ? 0.3 : 1 / audio.processingFormat.sampleRate
            guard abs(duration - renderedDuration) <= tolerance else { return nil }
        }
        self.audioFile = audioFile
        podcast = audioFile.podcast
        self.file = file
        self.review = review
        originalSidecar = sidecar
        fileIdentityAtReturn = identity
        self.defaults = defaults
        documentToken = audioFile.chapterReturnToken
    }

    var isCurrent: Bool {
        guard let sidecar = audioFile.diskChapterSnapshot?.sidecar else { return false }
        return audioFile.podcast === podcast && audioFile.chapterReturnToken == documentToken && podcast.file != nil && !audioFile.isLoading && audioFile.errorMessage == nil
            && audioFile.readOnlyReason == nil && audioFile.chapterMetadataLoaded
            && podcast.url?.standardizedFileURL == file.standardizedFileURL
            && audioFile.loadedFileIdentity != nil && MixOrigin.FileIdentity(file) == audioFile.loadedFileIdentity
            && audioFile.loadedChapterBaseline?.sidecar == sidecar
            && MixOrigin.review(for: file, defaults: defaults) == review
            && MixOrigin.chapterSidecar(for: file, defaults: defaults) == sidecar
    }

    var canDeleteChapters: Bool {
        MixOrigin.canDeleteChapters(for: file, sidecar: sidecar, complete: audioFile.chapterReadComplete, defaults: defaults)
    }

    func commit(_ baseline: MetadataChapterBaseline) {
        guard isCurrent, let diskSnapshot = audioFile.diskChapterSnapshot else { return }
        var baseline = baseline
        if fileIdentityAtReturn != audioFile.loadedFileIdentity {
            // The writer renumbers element IDs. Refresh by document UUID before
            // comparing the saved rows with the pending return.
            for i in baseline.rows.indices {
                let id = baseline.rows[i].id
                baseline.rows[i].identity = diskSnapshot.rows.first { id != nil && $0.id == id }?.identity
            }
            baseline.generatedIntro = diskSnapshot.generatedIntro
        }
        baseline.sidecar = diskSnapshot.sidecar
        baseline.verifiedIdentity = diskSnapshot.verifiedIdentity
        baseline.documentID = audioFile.chapterDocumentID
        baseline.documentRevision = audioFile.chapterDocumentRevision
        MixOrigin.store(baseline, for: file, defaults: defaults)
        MixOrigin.storePersisted(diskSnapshot.persisted(after: baseline, unreadRows: audioFile.unreadChapterRows),
                                 for: file, defaults: defaults)
        audioFile.loadedChapterBaseline = baseline
    }

    func baseline() -> MetadataChapterBaseline {
        fileIdentityAtReturn = audioFile.loadedFileIdentity
        if let loaded = audioFile.loadedChapterBaseline, loaded.sidecar == sidecar {
            return loaded
        }
        return MixOrigin.persistedBaseline(for: file, sidecar: sidecar, defaults: defaults)
            ?? MetadataChapterBaseline(sidecar: sidecar, mp3: AudioFile.isMP3(file))
    }
}

/// Snapshots waiting for their mix to open (Mix & Finish → the new document's load).
@MainActor
enum RemixCarryOver {
    private static var pending: [String: MixMetadataSnapshot] = [:]

    static func put(_ snapshot: MixMetadataSnapshot, for mix: URL) { pending[mix.standardizedFileURL.path] = snapshot }

    static func take(for url: URL) -> MixMetadataSnapshot? { pending.removeValue(forKey: url.standardizedFileURL.path) }

    /// Rebuilds the metadata most recently kept for another mix of `review`, as if that mix were open.
    /// Throws when the draft or its editor chapter values cannot be read.
    static func keptDraftSnapshot(for mix: URL, review: String, drafts: EditDrafts, defaults: UserDefaults) async throws -> MixMetadataSnapshot? {
        let files = try await Task.detached(priority: .userInitiated) {
            try HiddenMix.others(than: mix, review: review)
        }.value
        guard let kept = try await drafts.latestDraft(among: files) else { return nil }
        let sidecar = try await Task.detached(priority: .userInitiated) {
            try ChapterSidecar.read(ChapterSidecar.url(forMix: kept.file))
        }.value
        let podcast = Podcast()
        podcast.url = kept.file
        kept.draft.apply(to: podcast)
        let returned: MetadataChapterBaseline?
        if let baseline = MixOrigin.baseline(for: kept.file, sidecar: sidecar, defaults: defaults),
           kept.draft.includesReturn(of: baseline) {
            returned = baseline
        } else {
            returned = MixOrigin.persistedBaseline(for: kept.file, sidecar: sidecar, defaults: defaults)
        }
        return MixMetadataSnapshot(podcast: podcast, previousSidecar: sidecar, returnedBaseline: returned)
    }
}

