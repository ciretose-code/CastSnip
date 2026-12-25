//
//  AudioFile.swift
//  CastSnip
//
//  Created by ewuehler on 4/21/24.
//

import SwiftUI
import AVFoundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import OSLog
import AutoEditKit

@Observable
class AudioFile: Identifiable {
 
    let id3String = ["TALB", "TPE2", "TIT1", "TPE1", "TIT2", "COMM", "USLT", "TLEN", "TYER", "TDRC", "TENC"]
    let id3Data = ["CTOC", "CHAP", "APIC"]
    
    var podcast = Podcast()
    var isLoading = false
    /// A usable chapter read is required to reconcile metadata with the saved edit.
    @ObservationIgnored private(set) var chapterMetadataLoaded = false
    @ObservationIgnored private(set) var chapterReadComplete = false
    /// Retained only across verified in-place saves of the open episode.
    @ObservationIgnored private(set) var chapterReturnToken = UUID()
    @ObservationIgnored var loadedChapterBaseline: MetadataChapterBaseline?
    @ObservationIgnored private(set) var diskChapterSnapshot: MetadataChapterBaseline?
    /// Prior chapter values for rows the current read could not establish.
    @ObservationIgnored private(set) var unreadChapterRows: [MetadataChapterBaseline.Row] = []
    @ObservationIgnored private(set) var loadedFileIdentity: MixOrigin.FileIdentity?
    @ObservationIgnored var chapterDocumentID = UUID()
    @ObservationIgnored var chapterDocumentRevision: UInt64 = 0
    var errorMessage: String?
    /// After a re-mix: chapters typed on the previous mix that found no place in this one.
    var carryOverNote: String?
    var hasUnsavedChanges = false
    /// While set, the window shows this reason in place of the editor.
    var readOnlyReason: String?
    @ObservationIgnored var sessionPlayhead = SessionRestore.Playhead()
    @ObservationIgnored var checkpointEdits: (() -> Void)?
    @ObservationIgnored var checkpointEditsNow: (() -> Void)?
    #if os(iOS)
    /// The inspector's typed start time, awaiting submission or a document action.
    @ObservationIgnored var pendingChapterTimeEdit: (id: UUID, commit: @MainActor () -> Void)?

    @MainActor
    func commitPendingChapterTime(for id: UUID? = nil) {
        guard let pending = pendingChapterTimeEdit, id == nil || pending.id == id else { return }
        pendingChapterTimeEdit = nil
        pending.commit()
    }
    #endif
    @ObservationIgnored private(set) var carriedMetadataOnLoad = false
    @ObservationIgnored private(set) var editRevision: UInt64 = 0
    var selectedChapters: Set<Chapter> = []
    var selectedChapter: Chapter? {
        get { selectedChapters.min() }
        set {
            if let newValue {
                selectedChapters = [newValue]
            } else {
                selectedChapters = []
            }
        }
    }
    private let logger = Logger(subsystem: "com.castsnip", category: "AudioFile")
    
    @MainActor
    func loadPodcast(from url: URL, defaults: UserDefaults = .standard, diskOnly: Bool = false,
                     whileWanted: () -> Bool = { true }) async {
        guard whileWanted() else { return }
        #if os(iOS)
        pendingChapterTimeEdit = nil
        #endif
        checkpointEdits = nil
        checkpointEditsNow = nil
        carriedMetadataOnLoad = false
        isLoading = true
        chapterMetadataLoaded = false
        chapterReadComplete = false
        chapterReturnToken = UUID()
        loadedChapterBaseline = nil
        diskChapterSnapshot = nil
        unreadChapterRows = []
        loadedFileIdentity = nil
        chapterDocumentID = UUID()
        chapterDocumentRevision = 0
        let identity = MixOrigin.FileIdentity(url)
        errorMessage = nil
        readOnlyReason = nil
        let (loaded, markerError, chaptersLoaded) = await loadingPodcast(from: url)
        guard whileWanted() else { return }
        selectedChapters = []
        podcast = loaded
        errorMessage = markerError
        loadedFileIdentity = identity
        chapterMetadataLoaded = (chaptersLoaded || Self.isMP3(url)) && loaded.file != nil && identity != nil
            && identity == MixOrigin.FileIdentity(url)
        chapterReadComplete = chapterMetadataLoaded && chaptersLoaded
        EditDraft.identifyLoadedChapters(loaded.chapters)
        if let sidecar = MixOrigin.chapterSidecar(for: url, defaults: defaults) {
            let mp3 = Self.isMP3(url)
            let stored = MixOrigin.baseline(for: url, sidecar: sidecar, defaults: defaults)
            let persisted = MixOrigin.persistedBaseline(for: url, sidecar: sidecar, defaults: defaults)
            let encoded = persisted ?? stored.flatMap { $0.returned ? nil : $0 }
            if mp3, encoded == nil, stored?.returned == true || (loaded.chapters.isEmpty && !sidecar.chapters.isEmpty) {
                // Older returned baselines do not establish which chapter values were saved.
                chapterReadComplete = false
            }
            var baseline = encoded ?? MetadataChapterBaseline(sidecar: sidecar, mp3: mp3)
            if !mp3, persisted == nil, let stored, stored.returned {
                baseline.returned = true
                for i in baseline.rows.indices {
                    if let previous = stored.rows.first(where: { $0.identity == baseline.rows[i].identity }) {
                        baseline.rows[i].markID = previous.markID
                        baseline.rows[i].editor = previous.editor
                        baseline.rows[i].editorTitle = previous.editorTitle
                        baseline.rows[i].editorArtHash = previous.editorArtHash
                        baseline.rows[i].editorArtUnknown = previous.editorArtUnknown
                        baseline.rows[i].synthetic = previous.synthetic
                    }
                }
            }
            let matches = baseline.matches(loaded.chapters, mp3: mp3)
            // WAV cue markers must be readable before any deletion can be inferred.
            if !mp3, matches.count != baseline.rows.count {
                if matches.isEmpty { chapterMetadataLoaded = false }
                chapterReadComplete = false
            }
            if mp3, encoded != nil, baseline.rows.indices.contains(where: {
                baseline.rows[$0].identity != nil && !matches.values.contains($0)
            }) {
                chapterReadComplete = false
            }
            for (i, j) in matches {
                baseline.rows[j].id = loaded.chapters[i].id
                baseline.rows[j].identity = loaded.chapters[i].sourceIdentity
            }
            if !chapterReadComplete {
                unreadChapterRows = baseline.rows.indices.filter { !matches.values.contains($0) }.map { baseline.rows[$0] }
            }
            loadedChapterBaseline = baseline
            diskChapterSnapshot = baseline.diskSnapshot(loaded.chapters)
            if chapterMetadataLoaded { MixOrigin.pinLoadedMP3(url, defaults: defaults) }
        }
        
        if podcast.asset == nil {
            errorMessage = "Failed to load audio file. The file may be corrupted or in an unsupported format."
        } else if podcast.durationInSeconds == 0, errorMessage == nil {
            errorMessage = "Warning: Could not determine audio duration."
        }

        if !diskOnly {
            ShowAutofillStore.shared.applyToPodcastIfEmpty(podcast, filename: url.path)
        }

        var didMutateOnOpen = false
        // Mix & Finish of an edit already mixed: what was typed on the previous mix comes back
        if let carried = RemixCarryOver.take(for: url), !diskOnly {
            let outcome = carried.apply(to: podcast, newSidecar: try? ChapterSidecar.read(ChapterSidecar.url(forMix: url)))
            carryOverNote = outcome.note
            carriedMetadataOnLoad = true
            didMutateOnOpen = true
        }
        // Require a readable audio file — AVURLAsset can exist for missing paths.
        if podcast.file != nil, !diskOnly {
            // Default year in memory for the Episode UI, but do not dirty solely for that.
            _ = Podcast.ensureDefaultYear(&podcast.year)

            // Only auto-insert Intro on MP3 with a known duration. Save uses ID3Writer,
            // which would corrupt WAV/AIFF/M4A if we dirtied them on open.
            if Self.isMP3(url) {
                let insertedIntro = ChapterTimeline.ensureLeadingIntro(
                    into: &podcast.chapters,
                    durationMillis: podcast.durationInMillis ?? 0
                )
                if insertedIntro, let intro = podcast.chapters.first, var baseline = loadedChapterBaseline {
                    // MP3s get a leading Intro even when the mix did not export one.
                    intro.sourceIdentity = .marker(startTime: 0, occurrence: 0)
                    let existing: Int? = baseline.matches([intro], mp3: true)[0].flatMap {
                        baseline.rows[$0].synthetic ? $0 : nil
                    }
                    var row = baseline.generatedIntro ?? existing.map { baseline.rows[$0] } ?? .init(id: intro.id, identity: intro.sourceIdentity,
                        start: 0, title: "Intro", url: "", synthetic: true, identityOnly: true)
                    row.id = intro.id
                    row.identity = intro.sourceIdentity
                    if let existing { baseline.rows[existing] = row } else { baseline.rows.append(row) }
                    loadedChapterBaseline = baseline
                    diskChapterSnapshot?.generatedIntro = row
                }
                didMutateOnOpen = didMutateOnOpen || insertedIntro
            }
        }
        
        isLoading = false
        hasUnsavedChanges = didMutateOnOpen
    }

    /// A mix from the multitrack editor has a sidecar with each chapter's link and art (WAV
    /// markers carry only titles): fill empty chapter URLs and images by start time (±50 ms).
    static func applyChapterLinks(to chapters: [Chapter], mix url: URL) {
        let sidecar = ChapterSidecar.url(forMix: url)
        guard FileManager.default.fileExists(atPath: sidecar.path), let links = try? ChapterSidecar.read(sidecar) else { return }
        for c in chapters {
            let seconds = Double(c.startTime) / 1000
            if c.url.isEmpty, let u = links.url(near: seconds) { c.url = u }
            if c.image == nil, let path = links.entry(near: seconds)?.image, let image = PlatformImage(contentsOfFile: path) { c.image = image }
        }
    }

    static func isMP3(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "mp3"
    }

    @discardableResult
    func save(to destination: URL, includeTags: Bool = true, coordinatedURL: URL? = nil,
              defaults: UserDefaults = .standard) throws -> Data {
        guard let source = podcast.url else {
            throw ID3WriterError.unreadableSource
        }
        // ID3 tags only make an MP3 out of MP3 audio: never write PCM under an .mp3 name
        if Self.isMP3(destination), !Self.isMP3(source) {
            throw AudioFileSaveError.needsEncoding
        }
        let sourceReview = MixOrigin.review(for: source, defaults: defaults)
        let chapterOrigin = includeTags ? MetadataChapterBaseline.forEncoding(self, source: source, defaults: defaults) : nil
        let tag = try ID3Writer.write(podcast: podcast, from: coordinatedURL ?? source,
                                      to: coordinatedURL ?? destination, includeTags: includeTags)
        didSave(to: destination, includeTags: includeTags, sourceReview: sourceReview, chapterOrigin: chapterOrigin, defaults: defaults)
        return tag
    }

    func didSave(to destination: URL, includeTags: Bool = true) {
        let sourceReview = podcast.url.flatMap { MixOrigin.review(for: $0) }
        let chapterOrigin = includeTags ? podcast.url.flatMap { MetadataChapterBaseline.forEncoding(self, source: $0) } : nil
        didSave(to: destination, includeTags: includeTags, sourceReview: sourceReview, chapterOrigin: chapterOrigin)
    }

    private func didSave(to destination: URL, includeTags: Bool, sourceReview: String?,
                         chapterOrigin: MetadataChapterBaseline?, defaults: UserDefaults = .standard) {
        if let source = podcast.url {
            if source.standardizedFileURL != destination.standardizedFileURL || chapterOrigin == nil {
                chapterReturnToken = UUID()
            }
            MixOrigin.carry(from: source, to: destination, defaults: defaults, chapters: chapterOrigin,
                            includesChapters: chapterOrigin != nil, sourceReview: sourceReview)
            unreadChapterRows = []
            if chapterOrigin != nil, let sidecar = MixOrigin.chapterSidecar(for: destination, defaults: defaults),
               let chapterOrigin = MixOrigin.persistedBaseline(for: destination, sidecar: sidecar, defaults: defaults) {
                for (index, chapter) in podcast.chapters.sorted().enumerated() {
                    chapter.sourceIdentity = .elementID(ID3Writer.chapterElementID(at: index))
                }
                loadedChapterBaseline = chapterOrigin
                var snapshot = chapterOrigin.diskSnapshot(podcast.chapters)
                // The saved tag contains JPEG pictures, which may decode differently.
                for (index, chapter) in podcast.chapters.enumerated() {
                    if let image = chapter.image, let jpeg = ID3Writer.jpegData(from: image) {
                        snapshot.rows[index].equivalentArt = snapshot.rows[index].art
                        snapshot.rows[index].art = MetadataChapterBaseline.artDigest(PlatformImage(data: jpeg))
                    }
                }
                diskChapterSnapshot = snapshot
            } else {
                loadedChapterBaseline = nil
                diskChapterSnapshot = nil
                if sourceReview != nil || !includeTags {
                    chapterMetadataLoaded = false
                    chapterReadComplete = false
                }
            }
        }
        loadedFileIdentity = MixOrigin.FileIdentity(destination)
        chapterDocumentID = UUID()
        chapterDocumentRevision = 0
        podcast.url = destination
        if let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path),
           let size = attributes[.size] as? UInt64 {
            podcast.fileSizeInBytes = size
        }
        if !podcast.title.isEmpty,
           !destination.path.contains("/Contents/Resources/"),
           !SampleEpisode.isSample(destination),
           let parsed = ShowAutofillStore.parse(destination.lastPathComponent) {
            ShowAutofillStore.shared.rememberShow(
                prefix: parsed.prefix,
                title: podcast.title,
                artwork: podcast.logo
            )
        }
        markAsSaved()
    }

    func canSaveInPlace(to url: URL?) -> Bool {
        guard let url else { return false }
        // ID3Writer only produces safe in-place writes for MP3.
        guard Self.isMP3(url) else { return false }
        if url.path.contains("/Contents/Resources/") {
            return false
        }
        if let resourceURL = Bundle.main.resourceURL,
           url.standardizedFileURL.path.hasPrefix(resourceURL.standardizedFileURL.path) {
            return false
        }
        return true
    }
    
    func invalidateChapterMetadataRead() {
        chapterMetadataLoaded = false
        chapterReadComplete = false
    }

    func markAsModified() {
        editRevision += 1
        chapterDocumentRevision += 1
        hasUnsavedChanges = true
        checkpointEdits?()
    }
    
    func markAsSaved() {
        hasUnsavedChanges = false
    }

    func closeDocument() {
        #if os(iOS)
        pendingChapterTimeEdit = nil
        #endif
        checkpointEdits = nil
        checkpointEditsNow = nil
        carriedMetadataOnLoad = false
        podcast = Podcast()
        chapterMetadataLoaded = false
        chapterReadComplete = false
        chapterReturnToken = UUID()
        loadedChapterBaseline = nil
        diskChapterSnapshot = nil
        unreadChapterRows = []
        loadedFileIdentity = nil
        selectedChapter = nil
        hasUnsavedChanges = false
        errorMessage = nil
        readOnlyReason = nil
        isLoading = false
    }

    func silenceRanges(
        thresholdDb: Double? = nil,
        durationSeconds: TimeInterval? = nil,
        settings: SilenceSettingsStore = .shared
    ) -> [SilenceDetector.Range] {
        guard let file = podcast.file else { return [] }
        do {
            return try SilenceDetector.detect(
                in: file,
                thresholdDb: thresholdDb ?? settings.thresholdDb,
                durationSeconds: durationSeconds ?? settings.durationSeconds
            )
        } catch {
            logger.error("Silence detection failed: \(error.localizedDescription)")
            return []
        }
    }

    func selectNeighbor(going direction: ChapterTimeline.NeighborDirection) {
        selectedChapter = ChapterTimeline.neighbor(
            of: selectedChapter,
            in: podcast.chapters,
            going: direction
        )
    }
    
    func hasCoverArt() -> Bool {
        return podcast.logo != nil
    }
    
    func getCoverArt() -> Image? {
        if let logo = podcast.logo {
            return Image(platformImage: logo)
        }
        return nil
    }

    func setCoverArt(_ image: PlatformImage) {
        podcast.logo = image
        markAsModified()
    }
    
    func getTitle() -> Binding<String> {
        dirtyBinding(\.title)
    }
    
    func getEpisode() -> Binding<String> {
        dirtyBinding(\.episode)
    }

    func getAuthors() -> Binding<String> {
        dirtyBinding(\.artist)
    }

    func getYear() -> Binding<String> {
        dirtyBinding(\.year)
    }
    
    func getSummary() -> Binding<String> {
        dirtyBinding(\.summary)
    }
    
    func getChapterIndex(_ id: UUID) -> Int {
        podcast.chapters.firstIndex(where: { $0.id == id }) ?? 0
    }

    private func dirtyBinding(_ keyPath: ReferenceWritableKeyPath<Podcast, String>) -> Binding<String> {
        Binding(
            get: { self.podcast[keyPath: keyPath] },
            set: { newValue in
                if self.podcast[keyPath: keyPath] != newValue {
                    self.podcast[keyPath: keyPath] = newValue
                    self.markAsModified()
                }
            }
        )
    }
    
    private func getFile(from url: URL) -> AVAudioFile? {
        do {
            return try AVAudioFile(forReading: url)
        } catch {
            logger.error("Failed to read audio file: \(error.localizedDescription)")
            return nil
        }
    }
    
    private func loadingPodcast(from url: URL) async -> (Podcast, String?, Bool) {
        let pa = Podcast()
        pa.url = url
        pa.file = getFile(from: url)
        
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let fileSize = attributes[.size] as? UInt64 {
                pa.fileSizeInBytes = fileSize
            }
        } catch {
            logger.error("Failed to get file size: \(error.localizedDescription)")
        }
        
        pa.asset = AVURLAsset(url: url, options: nil)
        do {
            let dur = try await pa.asset?.load(.duration)
            let timescale = dur?.timescale ?? 1
            if timescale == 0 {
                pa.durationInSeconds = 0
                pa.durationInMillis = 0
            } else {
                pa.durationInSeconds = CGFloat(dur?.value ?? 1) / CGFloat(timescale)
                pa.durationInMillis = UInt32((pa.durationInSeconds ?? 0) * 1000)
            }
        } catch {
            logger.error("Failed to load duration: \(error.localizedDescription)")
            pa.durationInSeconds = 0
            pa.durationInMillis = 0
        }
        
        guard let asset = pa.asset else {
            logger.error("Asset is nil, cannot load metadata")
            return (pa, nil, false)
        }
        
        var chapterMetadataOK = true
        var tocChildIDs: [String]?
        var requiredChapterIDs = Set<String>()
        var showTitleFallbacks: [String: String] = [:]
        do {
            for item in try await asset.loadMetadata(for: .id3Metadata) {
                let key = item.key?.description ?? "unknown"
                if id3String.contains(key) {
                    do {
                        let value = try await item.load(.stringValue)
                        logger.debug("\(key) = \(value ?? "nil")")
                        if let value {
                            if ID3MetadataMapping.showTitleFallbackKeys.contains(key) {
                                if !value.isEmpty {
                                    showTitleFallbacks[key] = showTitleFallbacks[key] ?? value
                                }
                            } else {
                                ID3MetadataMapping.applyString(key: key, value: value, to: pa)
                            }
                        }
                    } catch {
                        logger.error("Failed to load string value for key \(key): \(error.localizedDescription)")
                    }
                } else if id3Data.contains(key) {
                    do {
                        if let value = try await item.load(.dataValue) {
                            if key == "CHAP" {
                                if let terminator = value.firstIndex(of: 0), terminator > value.startIndex,
                                   value.distance(from: terminator, to: value.endIndex) >= 17 {
                                    let c = Chapter(data: value, podcastDuration: pa.durationInMillis ?? 0)
                                    pa.chapters.append(c)
                                } else {
                                    chapterMetadataOK = false
                                }
                            } else if key == "CTOC" {
                                let ids = ID3Parser.ctocChildIDs(from: value)
                                tocChildIDs = ids
                                requiredChapterIDs.formUnion(ids)
                                if let terminator = value.firstIndex(of: 0),
                                   value.distance(from: terminator, to: value.endIndex) >= 3 {
                                    let count = Int(value[terminator + 2])
                                    let children = value.suffix(from: terminator + 3)
                                    if ids.count != count || (count > 0 && children.split(separator: 0, maxSplits: count,
                                        omittingEmptySubsequences: false).count < count + 1) {
                                        chapterMetadataOK = false
                                    }
                                } else {
                                    chapterMetadataOK = false
                                }
                            } else if key == "APIC" {
                                pa.logo = PlatformImage(data: value)
                            }
                        } else if key == "CHAP" || key == "CTOC" {
                            chapterMetadataOK = false
                        }
                    } catch {
                        if key == "CHAP" || key == "CTOC" { chapterMetadataOK = false }
                        logger.error("Failed to load data value for key \(key): \(error.localizedDescription)")
                    }
                } else {
                    do {
                        let value = try await item.load(.dataValue)
                        logger.debug("Unknown key: \(key), data length: \(value?.count ?? 0)")
                    } catch {
                        logger.error("Failed to load unknown key \(key): \(error.localizedDescription)")
                    }
                }
            }
        } catch {
            if Self.isMP3(url) { chapterMetadataOK = false }
            logger.error("Error loading id3 metadata: \(error.localizedDescription)")
        }

        ID3MetadataMapping.applyShowTitleFallback(showTitleFallbacks, to: pa)
        ChapterVisibility.apply(tocChildIDs: tocChildIDs, to: pa.chapters)
        let chapterIDs = Set(pa.chapters.map { $0.elementID })
        if (Self.isMP3(url) && !pa.chapters.isEmpty && tocChildIDs == nil)
            || !requiredChapterIDs.isSubset(of: chapterIDs) || chapterIDs.count != pa.chapters.count {
            chapterMetadataOK = false
        }

        if pa.chapters.isEmpty {
            do {
                pa.chapters = try await AudioMarkerImporter.chapters(from: url, durationMillis: pa.durationInMillis ?? 0)
            } catch {
                return (pa, error.localizedDescription, false)
            }
            Self.applyChapterLinks(to: pa.chapters, mix: url)
        }
        
        return (pa, nil, chapterMetadataOK)
    }
}

enum AudioFileSaveError: LocalizedError {
    case needsEncoding
    var errorDescription: String? {
        "This file isn't an MP3. Use File ▸ Encode to MP3 to make the MP3 with these tags."
    }
}
