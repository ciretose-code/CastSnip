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
    var errorMessage: String?
    /// After a re-mix: chapters typed on the previous mix that found no place in this one.
    var carryOverNote: String?
    var hasUnsavedChanges = false
    /// While set, the window shows this reason in place of the editor.
    var readOnlyReason: String?
    @ObservationIgnored var sessionPlayhead = SessionRestore.Playhead()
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
    func loadPodcast(from url: URL, whileWanted: () -> Bool = { true }) async {
        guard whileWanted() else { return }
        isLoading = true
        errorMessage = nil
        readOnlyReason = nil
        let (loaded, markerError) = await loadingPodcast(from: url)
        guard whileWanted() else { return }
        podcast = loaded
        errorMessage = markerError
        
        if podcast.asset == nil {
            errorMessage = "Failed to load audio file. The file may be corrupted or in an unsupported format."
        } else if podcast.durationInSeconds == 0, errorMessage == nil {
            errorMessage = "Warning: Could not determine audio duration."
        }

        ShowAutofillStore.shared.applyToPodcastIfEmpty(podcast, filename: url.path)

        var didMutateOnOpen = false
        // Mix & Finish of an edit already mixed: what was typed on the previous mix comes back
        if let carried = RemixCarryOver.take(for: url) {
            let outcome = carried.apply(to: podcast, newSidecar: try? ChapterSidecar.read(ChapterSidecar.url(forMix: url)))
            carryOverNote = outcome.note
            didMutateOnOpen = true
        }
        // Require a readable audio file — AVURLAsset can exist for missing paths.
        if podcast.file != nil {
            // Default year in memory for the Episode UI, but do not dirty solely for that.
            _ = Podcast.ensureDefaultYear(&podcast.year)

            // Only auto-insert Intro on MP3 with a known duration. Save uses ID3Writer,
            // which would corrupt WAV/AIFF/M4A if we dirtied them on open.
            if Self.isMP3(url) {
                let insertedIntro = ChapterTimeline.ensureLeadingIntro(
                    into: &podcast.chapters,
                    durationMillis: podcast.durationInMillis ?? 0
                )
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
    func save(to destination: URL, includeTags: Bool = true, coordinatedURL: URL? = nil) throws -> Data {
        guard let source = podcast.url else {
            throw ID3WriterError.unreadableSource
        }
        // ID3 tags only make an MP3 out of MP3 audio: never write PCM under an .mp3 name
        if Self.isMP3(destination), !Self.isMP3(source) {
            throw AudioFileSaveError.needsEncoding
        }
        let tag = try ID3Writer.write(podcast: podcast, from: coordinatedURL ?? source,
                                      to: coordinatedURL ?? destination, includeTags: includeTags)
        didSave(to: destination)
        return tag
    }

    func didSave(to destination: URL) {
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
    
    func markAsModified() {
        editRevision += 1
        hasUnsavedChanges = true
    }
    
    func markAsSaved() {
        hasUnsavedChanges = false
    }

    func closeDocument() {
        podcast = Podcast()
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
    
    private func loadingPodcast(from url: URL) async -> (Podcast, String?) {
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
            return (pa, nil)
        }
        
        var tocChildIDs: [String]?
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
                                let c = Chapter(data: value, podcastDuration: pa.durationInMillis ?? 0)
                                pa.chapters.append(c)
                            } else if key == "CTOC" {
                                tocChildIDs = ID3Parser.ctocChildIDs(from: value)
                            } else if key == "APIC" {
                                pa.logo = PlatformImage(data: value)
                            }
                        }
                    } catch {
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
            logger.error("Error loading id3 metadata: \(error.localizedDescription)")
        }

        ID3MetadataMapping.applyShowTitleFallback(showTitleFallbacks, to: pa)
        ChapterVisibility.apply(tocChildIDs: tocChildIDs, to: pa.chapters)

        if pa.chapters.isEmpty {
            do {
                pa.chapters = try await AudioMarkerImporter.chapters(from: url, durationMillis: pa.durationInMillis ?? 0)
            } catch {
                return (pa, error.localizedDescription)
            }
            Self.applyChapterLinks(to: pa.chapters, mix: url)
        }
        
        return (pa, nil)
    }
}

enum AudioFileSaveError: LocalizedError {
    case needsEncoding
    var errorDescription: String? {
        "This file isn't an MP3. Use File ▸ Encode to MP3 to make the MP3 with these tags."
    }
}
