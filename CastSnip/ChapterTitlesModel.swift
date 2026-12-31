//
//  ChapterTitlesModel.swift
//  CastSnip
//
//  Chapter title options in the main (metadata) window: the same one-click options the
//  multitrack editor shows (AutoEditChapters' ChapterTitleOptionsBuilder), for any opened
//  episode file.
//
//  - Transcript: a mix from the editor's Mix & Finish brings the edit's transcript
//    (<mix>.transcript.json); otherwise the file's "Suggest Titles" transcript (cached by
//    audio SHA-256 in Application Support/AutoEdit/Transcripts), or transcribe on demand.
//  - Notes: the mix's sidecar brings the editor's notes and each chapter's topic; otherwise
//    "Attach Episode Notes…" here. Kept per audio SHA-256 in Application Support/AutoEdit/
//    ChapterTitles (never in the audio file), with fetched article titles.
//  - Labels: each option picked goes in Application Support/AutoEdit/ChapterTitleLabels
//    (`ChapterTitleLabelLog`, per audio SHA-256).
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AutoEditChapters
import AutoEditKit
import AutoEditTitles
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// What the main window keeps per audio file (by SHA-256).
struct ChapterTitleFileState: Codable, Equatable {
    var format = "castsnip-chapter-titles"
    var formatVersion = 1
    var audioSHA256: String
    var audioName: String
    var duration: Double
    var notes: EpisodeNotes?
    /// The notes came with a mix from the multitrack editor.
    var notesFromEditor: Bool?
    var articles = ChapterTitleArticles()
    var updated: Date? = Date()
}

@MainActor
@Observable
final class ChapterTitlesModel {
    enum Phase: Equatable {
        case idle
        case hashing
        case transcribing(Double)
        case ready
        case failed(String)
    }

    private enum CarryOverError: LocalizedError {
        case readOutput(Error)
        case writeState(Error)
        case writeTranscript(Error)

        var errorDescription: String? {
            switch self {
            case .readOutput(let error):
                return "Could not read the encoded audio to save chapter data. \(error.localizedDescription)"
            case .writeState(let error):
                return "Could not save chapter notes and titles for the encoded audio. \(error.localizedDescription)"
            case .writeTranscript(let error):
                return "Could not save the transcript for the encoded audio. \(error.localizedDescription)"
            }
        }
    }

    /// A chapter's range on the file's timeline (seconds).
    struct ChapterRange: Equatable {
        var id: UUID
        var index: Int
        var start: Double
        var end: Double
        var url: String
        var title = ""
    }

    /// One topic's links, to choose a chapter link from.
    struct LinkGroup: Identifiable, Equatable {
        struct Choice: Identifiable, Equatable {
            var url: String
            var title: String
            var id: String { url }
        }
        var id: UUID
        var heading: String
        var choices: [Choice]
    }

    private(set) var phase: Phase = .idle
    private(set) var audioURL: URL?
    private(set) var audioSHA256: String?
    private(set) var duration: Double = 0
    private(set) var transcript: ChapterTranscript?
    /// "editor" (the multitrack editor's edit), "suggest-titles" (that transcript of this file), "transcribed".
    private(set) var transcriptSource: String?
    private(set) var notes: EpisodeNotes?
    private(set) var notesFromEditor = false
    private(set) var articles = ChapterTitleArticles()
    private(set) var fetchingArticleTitles = false
    var notesError: String?
    private(set) var notesProgress: String?
    @ObservationIgnored private var notesAttachmentTask: Task<Bool, Never>?
    /// Chapter starts and topics from the editor's mix sidecar.
    private(set) var editorTopics: [(start: Double, topicID: UUID)] = []
    private(set) var matched: [UUID: (topicID: UUID?, confidence: Double)] = [:]
    /// Topics chosen in the popup (a value of nil = "no topic").
    private(set) var userTopics: [UUID: UUID?] = [:]
    private let chapterTitleWork = ChapterTitleWork()
    private var currentRanges: [ChapterRange] = []
    @ObservationIgnored var chapterTitleGenerator: ChapterTitleGenerator.Generate = ChapterTitleGenerator.onDevice

    // Test switches and injected work (no network, model or speech in tests)
    @ObservationIgnored var fetchesArticleTitlesOnAttach = true
    @ObservationIgnored var transcriber: @Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> TitleTranscript = {
        try await TitleTranscriber.transcribe($0, progress: $1)
    }
    @ObservationIgnored var articleTitleFetcher: @Sendable (URL) async -> ArticlePage? = { await ArticleTitles.fetch($0) }
    @ObservationIgnored var googleDocTransport: GoogleDocNotes.Transport = { try await GoogleDocNotes.download($0) }
    @ObservationIgnored var articleTitleShortener: @Sendable (String, String?) async -> String = {
        await ArticleTitleShortener.shorten(title: $0, description: $1).text
    }

    @ObservationIgnored private let directory: URL?
    @ObservationIgnored private var document: ObjectIdentifier?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var transcribeTask: Task<Void, Never>?
    @ObservationIgnored private var matchKey = ""
    @ObservationIgnored private var labels: ChapterTitleLabelLog?
    @ObservationIgnored private var picks: [UUID: UUID] = [:]
    @ObservationIgnored private var makingShortTitles = false
    /// Chapter title state waiting for each encoded file to be prepared.
    @ObservationIgnored private var carried: [URL: (state: ChapterTitleFileState, transcript: ChapterTranscript?)] = [:]

    /// `directory`: where state, labels and transcripts go (default Application Support/AutoEdit).
    @ObservationIgnored private let paths: ContainerPaths

    init(directory: URL? = nil, paths: ContainerPaths = .init()) {
        self.directory = directory
        self.paths = paths
    }

    isolated deinit { chapterTitleWork.retain([:]) }

    private var base: URL { directory ?? TitleSuggestionModel.baseDirectory }
    private var stateDirectory: URL { base.appendingPathComponent("ChapterTitles", isDirectory: true) }
    var labelsDirectory: URL { base.appendingPathComponent("ChapterTitleLabels", isDirectory: true) }
    private var transcriptsDirectory: URL { base.appendingPathComponent("Transcripts", isDirectory: true) }

    var isWorking: Bool {
        switch phase {
        case .hashing, .transcribing: true
        default: false
        }
    }

    var statusText: String? {
        switch phase {
        case .idle, .ready: nil
        case .hashing: "Reading audio…"
        case .transcribing(let f): "Transcribing… \(Int(f * 100))%"
        case .failed(let message): message
        }
    }

    // MARK: Opening a file

    /// Another file was opened, or the same one again (`document` changes on every load). Cheap:
    /// the file is read when the chapter options are first shown.
    func open(url: URL?, duration: Double, document: ObjectIdentifier? = nil) {
        guard url?.standardizedFileURL != audioURL?.standardizedFileURL || document != self.document else {
            self.duration = duration; return
        }
        self.document = document
        cancelNotesAttachment()
        loadTask?.cancel(); transcribeTask?.cancel()
        chapterTitleWork.retain([:])
        currentRanges = []
        loadTask = nil; transcribeTask = nil
        phase = .idle
        audioURL = url
        self.duration = duration
        audioSHA256 = nil
        transcript = nil; transcriptSource = nil
        notes = nil; notesFromEditor = false; notesError = nil
        articles = ChapterTitleArticles()
        editorTopics = []; matched = [:]; userTopics = [:]
        matchKey = ""
        labels = nil; picks = [:]
    }

    /// Read the file: its SHA-256, saved notes and articles, the editor's sidecar, and a
    /// transcript if one exists (never transcribes).
    func prepare() {
        guard loadTask == nil, let url = audioURL else { return }
        phase = .hashing
        loadTask = Task { [weak self] in
            do {
                let sha = try await Task.detached(priority: .userInitiated) { try TitleTranscriptCache.sha256(of: url) }.value
                try Task.checkCancellation()
                guard let self, self.audioURL == url else { return }
                await self.loaded(url: url, sha: sha)
            } catch is CancellationError {
                return
            } catch {
                self?.phase = .failed(error.localizedDescription)
            }
        }
    }

    /// Wait for `prepare` (starting it if needed); the SHA-256, or nil if the file couldn't be read.
    func ensurePrepared() async -> String? {
        prepare()
        await loadTask?.value
        return audioSHA256
    }

    private func loaded(url: URL, sha: String) async {
        audioSHA256 = sha
        var state = loadState(sha)
        var changed = false
        let carriedState = carried.removeValue(forKey: url.standardizedFileURL)
        if state == nil, let c = carriedState, abs(c.state.duration - duration) < 1 {
            state = c.state
            if let t = c.transcript { try? store(transcript: t, sha: sha) }
            changed = true
        }
        if state == nil, let old = alias(for: url.standardizedFileURL.path), old != sha, let s = loadState(old), abs(s.duration - duration) < 0.1 {
            // the same file saved again (new tags, same audio)
            state = s
            if let t = loadOwnTranscript(old) { try? store(transcript: t, sha: sha) }
            if TitleTranscriptCache.load(app: "CastSnip", audioSHA256: sha, in: transcriptsDirectory) == nil,
               let t = TitleTranscriptCache.load(app: "CastSnip", audioSHA256: old, in: transcriptsDirectory) {
                try? TitleTranscriptCache.store(t, app: "CastSnip", audioSHA256: sha, in: transcriptsDirectory)
            }
            changed = true
        }
        if let s = state {
            notes = s.notes
            notesFromEditor = s.notesFromEditor ?? false
            articles = s.articles
        }
        // a mix from the multitrack editor: its notes, chapter topics and transcript
        let sidecarURL = ChapterSidecar.url(forMix: url)
        if FileManager.default.fileExists(atPath: sidecarURL.path), let side = try? ChapterSidecar.read(sidecarURL) {
            if let n = side.notes, notes == nil || notesFromEditor {
                notes = n
                notesFromEditor = true
                articles = articles.merging(ChapterTitleArticles(notes: n))
                changed = true
            }
            if let n = notes, notesFromEditor {
                editorTopics = side.chapters.compactMap { e in e.topicID.flatMap { n.topic($0) == nil ? nil : (e.start, $0) } }
            }
        }
        if let t = try? ChapterTranscript.read(ChapterSidecar.transcriptURL(forMix: url)), abs(t.duration - duration) < 1 || duration == 0 {
            transcript = t; transcriptSource = "editor"
        } else if let t = loadOwnTranscript(sha) {
            transcript = t; transcriptSource = "editor"
        } else if let t = TitleTranscriptCache.load(app: "CastSnip", audioSHA256: sha, in: transcriptsDirectory) {
            transcript = ChapterTranscript(titleTranscript: t, audioSHA256: sha)
            transcriptSource = "suggest-titles"
        }
        rememberAlias(path: paths.stored(url.standardizedFileURL.path), sha: sha)
        if changed { saveState() }
        phase = .ready
        makeShortTitles()
    }

    /// Transcribe the file on device (as "Suggest Titles" does, and into the same cache).
    func transcribe() {
        guard transcribeTask == nil, transcript == nil, let url = audioURL else { return }
        let transcripts = transcriptsDirectory, transcriber = self.transcriber
        // iPad: awake while it runs; stopped in the background, it runs again on return
        let job = BackgroundWork.shared.begin("Transcribing \(url.lastPathComponent)",
                                              cancel: { [weak self] in self?.transcribeTask?.cancel() },
                                              resume: { [weak self] in
                                                  if self?.audioURL == url, self?.transcript == nil { self?.phase = .ready; self?.transcribe() }
                                              })
        transcribeTask = Task { [weak self] in
            defer { BackgroundWork.shared.end(job) }
            guard let sha = await self?.ensurePrepared(), let self, self.audioURL == url else { return }
            defer { self.transcribeTask = nil }
            guard self.transcript == nil else { return }
            self.phase = .transcribing(0)
            do {
                let t = try await transcriber(url) { [weak model = self] fraction in
                    Task { @MainActor in
                        if case .transcribing = model?.phase { model?.phase = .transcribing(fraction) }
                    }
                }
                try Task.checkCancellation()
                try? FileManager.default.createDirectory(at: transcripts, withIntermediateDirectories: true)
                try? TitleTranscriptCache.store(t, app: "CastSnip", audioSHA256: sha, in: transcripts)
                guard self.audioURL == url else { return }
                self.transcript = ChapterTranscript(titleTranscript: t, audioSHA256: sha)
                self.transcriptSource = "transcribed"
                self.phase = .ready
            } catch is CancellationError {
                return
            } catch {
                self.phase = .failed(error.localizedDescription)
            }
        }
    }

    /// Encoding writes a new file (new SHA-256) with the same audio: its chapter title state
    /// (notes, articles, the editor's transcript) goes with it. It is also kept under the new
    /// file's SHA-256, so it is there after a relaunch or a rename even if the file is never
    /// opened in this window.
    func carryOver(from source: URL, to output: URL) async throws {
        guard let sha = audioSHA256, audioURL?.standardizedFileURL == source.standardizedFileURL else { return }
        let state = currentState(sha: sha, name: source.lastPathComponent)
        let transcript = self.transcript
        carried[output.standardizedFileURL] = (state, transcript)
        let outputSHA: String
        do {
            outputSHA = try await Task.detached(priority: .userInitiated) { try TitleTranscriptCache.sha256(of: output) }.value
        } catch {
            throw CarryOverError.readOutput(error)
        }
        if loadState(outputSHA) == nil {
            var kept = state
            kept.audioSHA256 = outputSHA
            kept.audioName = output.lastPathComponent
            kept.updated = Date()
            do {
                try writeState(kept)
            } catch {
                throw CarryOverError.writeState(error)
            }
        }
        if let transcript, loadOwnTranscript(outputSHA) == nil,
           TitleTranscriptCache.load(app: "CastSnip", audioSHA256: outputSHA, in: transcriptsDirectory) == nil {
            do {
                try store(transcript: transcript, sha: outputSHA)
            } catch {
                throw CarryOverError.writeTranscript(error)
            }
        }
    }

    // MARK: Shared transcript (Suggest Titles and Summary use this window's)

    /// The transcript this window already has for `url`, as "Suggest Titles" needs it: the
    /// editor's mix sidecar, one carried over from the file it was encoded from, one saved for
    /// this path before new tags, or the SHA-256 cache. Nil if `url` isn't this window's file
    /// or there is none yet (then the caller transcribes and hands it back with `adopt`).
    func titleTranscript(for url: URL) async -> (sha: String, transcript: TitleTranscript)? {
        func mine() -> Bool { audioURL?.standardizedFileURL == url.standardizedFileURL }
        guard mine(), let sha = await ensurePrepared(), mine(), let t = transcript else { return nil }
        return (sha, TitleTranscript(chapterTranscript: t))
    }

    /// A transcript "Suggest Titles" just made for this window's file.
    func adopt(_ t: TitleTranscript, url: URL, sha: String) {
        guard audioURL?.standardizedFileURL == url.standardizedFileURL, audioSHA256 == sha, transcript == nil else { return }
        transcript = ChapterTranscript(titleTranscript: t, audioSHA256: sha)
        transcriptSource = "suggest-titles"
    }

    // MARK: Chapters, topics and options

    /// The file's chapters in time order, each to the next start (the last to the end).
    static func ranges(_ chapters: [Chapter], durationMillis: UInt32?) -> [ChapterRange] {
        let sorted = chapters.sorted()
        return sorted.enumerated().map { i, c in
            let end = i + 1 < sorted.count ? sorted[i + 1].startTime : (durationMillis ?? c.endTime)
            return ChapterRange(id: c.id, index: i, start: Double(c.startTime) / 1000, end: Double(max(end, c.startTime)) / 1000, url: c.url, title: c.title)
        }
    }

    /// Keep in-flight requests valid even when the chapter inspector is hidden.
    func updateRanges(_ ranges: [ChapterRange]) {
        currentRanges = ranges
        retainSpokenOptions()
    }

    func cancelTitleRequests() { chapterTitleWork.retain([:]) }

    /// Match the notes' topics to the chapters by what is said in them (once per set of starts).
    func matchTopics(_ ranges: [ChapterRange]) {
        currentRanges = ranges
        defer { retainSpokenOptions() }
        guard let notes, let transcript, !ranges.isEmpty else { return }
        let key = (audioSHA256 ?? "") + "|" + (transcriptSource ?? "") + "|" + notes.sha256 + "|"
            + ranges.map { "\($0.id)@\($0.start)" }.joined(separator: ",")
        guard key != matchKey else { return }
        matchKey = key
        let m = ChapterTitleOptionsBuilder.matchTopics(notes: notes, transcript: transcript, starts: ranges.map(\.start))
        matched = Dictionary(uniqueKeysWithValues: zip(ranges.map(\.id), m.map { (topicID: $0.topicID, confidence: $0.confidence) }))
    }

    /// The chapter's topic and where it came from: "user" (the popup), "editor" (the
    /// multitrack editor's choice for this mix), "match".
    func topic(for r: ChapterRange) -> (topic: EpisodeNotes.Topic, source: String)? {
        guard let notes else { return nil }
        if let choice = userTopics[r.id] { return choice.flatMap { notes.topic($0) }.map { ($0, "user") } }
        if let e = editorTopics.first(where: { abs($0.start - r.start) <= 0.05 }), let t = notes.topic(e.topicID) { return (t, "editor") }
        return notes.topic(matched[r.id]?.topicID).map { ($0, "match") }
    }

    func setTopic(_ id: UUID, to topicID: UUID?) {
        userTopics.updateValue(topicID, forKey: id)
        retainSpokenOptions()
    }

    private func spokenKey(for r: ChapterRange) -> String {
        "\(transcriptSource ?? "")@\(r.start)-\(r.end)|\(topic(for: r)?.topic.id.uuidString ?? "")|\(spellingContext(for: r))"
    }

    private func spellingContext(for r: ChapterRange) -> String {
        topic(for: r).map { ChapterTitleOptionsBuilder.spellingContext(topic: $0.topic, articles: articles) } ?? ""
    }

    private func retainSpokenOptions() {
        chapterTitleWork.retain(Dictionary(uniqueKeysWithValues: currentRanges.map { ($0.id, spokenKey(for: $0)) }))
    }

    func titleRequestKey(for r: ChapterRange) -> String { "\(r.id)|" + spokenKey(for: r) }

    func isGeneratingTitles(for r: ChapterRange) -> Bool {
        chapterTitleWork.isPending(r.id, key: spokenKey(for: r))
    }

    private func otherChapterTitles(for r: ChapterRange) -> [String] {
        currentRanges.filter { $0.id != r.id }.map { $0.title }
    }

    /// The notes' links, the chapter's own topic first and then the others in the notes' order. Empty without notes.
    func linkGroups(for r: ChapterRange) -> [LinkGroup] {
        guard let notes else { return [] }
        let own = topic(for: r)?.topic.id
        let ordered = notes.topics.filter { $0.id == own } + notes.topics.filter { $0.id != own }
        return ordered.filter { !$0.links.isEmpty }.map { t in
            LinkGroup(id: t.id, heading: t.heading, choices: t.links.map { l in
                LinkGroup.Choice(url: l.url, title: articles.titles[l.url] ?? (l.label.map { "\($0): " } ?? "") + l.text)
            })
        }
    }

    /// The same options the multitrack editor shows for the same chapter.
    func options(for r: ChapterRange) -> [ChapterTitleOption] {
        ChapterTitleOptionsBuilder.options(url: r.url.isEmpty ? nil : r.url, topic: topic(for: r)?.topic, articles: articles,
                                           spoken: chapterTitleWork.options(for: r.id, key: spokenKey(for: r)),
                                           excluding: otherChapterTitles(for: r) + [r.title])
    }

    /// Suggest titles from the chapter's transcript (never starts transcribing).
    func computeSpokenOptions(_ r: ChapterRange) {
        guard let transcript else { return }
        chapterTitleWork.compute(r.id, key: spokenKey(for: r), transcript: transcript, start: r.start, end: r.end,
                                 context: spellingContext(for: r), excluding: otherChapterTitles(for: r) + [r.title], generate: chapterTitleGenerator)
    }

    /// Wait for the spoken options being worked out (tests).
    func spokenWork() async { await chapterTitleWork.wait() }

    /// One click: the option becomes the chapter's title (the document is modified, as for
    /// any edit), and the pick is recorded as a label.
    func apply(_ option: ChapterTitleOption, to chapter: Chapter, in ranges: [ChapterRange], audioFile: AudioFile,
               undoManager: UndoManager? = nil) {
        let before = chapter.title
        audioFile.setChapterTitle(option.text, for: chapter, undoManager: undoManager)
        guard let sha = audioSHA256, let r = ranges.first(where: { $0.id == chapter.id }) else { return }
        var log = labels ?? ChapterTitleLabelLog.load(app: "CastSnip", audioSHA256: sha,
                                                      audioName: audioURL?.lastPathComponent ?? "", in: labelsDirectory)
        let t = topic(for: r)
        picks[chapter.id] = log.pick(option, offered: options(for: r), chapterStart: r.start, chapterEnd: r.end, chapterIndex: r.index,
                                     titleBefore: before, chapterURL: r.url.isEmpty ? nil : r.url, topicHeading: t?.topic.heading,
                                     topicSource: t?.source, notesSHA256: notes?.sha256, transcriptSource: transcriptSource)
        labels = log
        try? log.save(in: labelsDirectory)
    }

    /// The chapter's title changed (typed after a pick: recorded with that pick).
    func titleChanged(_ chapter: Chapter) {
        guard let id = picks[chapter.id], labels != nil else { return }
        labels?.titleChanged(pick: id, to: chapter.title)
        try? labels?.save(in: labelsDirectory)
    }

    // MARK: Notes

    /// Attach (or replace) the episode notes for this file: parsed once, the file is only read.
    @discardableResult
    func attachNotes(from url: URL, chapterURLs: [String] = []) async -> Bool {
        cancelNotesAttachment()
        notesError = nil
        notesProgress = "Reading notes…"
        let task = Task { [weak self] () -> Bool in
            guard let self else { return false }
            defer {
                if !Task.isCancelled {
                    self.notesAttachmentTask = nil
                    self.notesProgress = nil
                }
            }
            guard !Task.isCancelled, await self.ensurePrepared() != nil, !Task.isCancelled else { return false }
            do {
                let parsed = try await PickedEpisodeNotes.load(url, transport: self.googleDocTransport) {
                    self.notesProgress = "Fetching Google Doc…"
                }
                try Task.checkCancellation()
                self.installNotes(parsed, chapterURLs: chapterURLs)
                return true
            } catch {
                if !Task.isCancelled { self.notesError = error.localizedDescription }
                return false
            }
        }
        notesAttachmentTask = task
        return await task.value
    }

    private func installNotes(_ parsed: EpisodeNotes, chapterURLs: [String]) {
        notes = parsed
        notesFromEditor = false
        notesError = nil
        articles = articles.merging(ChapterTitleArticles(notes: parsed))
        userTopics = [:]; matched = [:]; editorTopics = []; matchKey = ""
        retainSpokenOptions()
        saveState()
        if fetchesArticleTitlesOnAttach { fetchArticleTitles(chapterURLs: chapterURLs) }
    }

    func cancelNotesAttachment() {
        notesAttachmentTask?.cancel()
        notesAttachmentTask = nil
        notesProgress = nil
    }

    /// Detach the notes (the notes file is untouched; chapter titles stay).
    func removeNotes() {
        cancelNotesAttachment()
        notesError = nil
        notes = nil
        notesFromEditor = false
        userTopics = [:]; matched = [:]; editorTopics = []; matchKey = ""
        retainSpokenOptions()
        saveState()
    }

    func chooseNotesFile(chapterURLs: [String] = []) {
        #if os(iOS)
        PlatformFilePicker.openNotes { [weak self] urls in
            guard let self, let url = urls.first else { return }
            Task { await self.attachNotes(from: url, chapterURLs: chapterURLs) }
        }
        #else
        let panel = NSOpenPanel()
        panel.allowedContentTypes = MultitrackEditorModel.notesContentTypes
        panel.allowsMultipleSelection = false
        panel.title = notes == nil ? "Attach Episode Notes" : "Replace Episode Notes"
        panel.message = "Choose a Google Docs link (.gdoc) or notes downloaded as Markdown, Word, Web Page, Rich Text or Plain Text."
        panel.prompt = notes == nil ? "Attach" : "Replace"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await attachNotes(from: url, chapterURLs: chapterURLs) }
        #endif
    }

    // MARK: Article titles

    /// Fetch the page titles of each topic's first link and the chapters' links (only when
    /// asked or on attaching notes; the same polite fetcher as the multitrack editor).
    func fetchArticleTitles(chapterURLs: [String], refetch: Bool = false) {
        guard !fetchingArticleTitles, let sha = audioSHA256 else { return }
        let urls = ChapterTitleOptionsBuilder.linksToFetch(notes: notes, chapterURLs: chapterURLs, known: articles, refetch: refetch)
        guard !urls.isEmpty else { return }
        fetchingArticleTitles = true
        let fetch = articleTitleFetcher, shorten = articleTitleShortener
        Task { [weak self] in
            let found = await ChapterTitleOptionsBuilder.fetchArticles(urls, fetch: fetch, shorten: shorten)
            guard let self else { return }
            self.fetchingArticleTitles = false
            guard self.audioSHA256 == sha else { return }
            self.articles = self.articles.merging(found, replacingFetchedDescriptions: true)
            self.retainSpokenOptions()
            self.saveState()
            self.makeShortTitles()
        }
    }

    /// Whether the chapter's link or its topic's first link has no page title yet.
    func canFetchArticles(for r: ChapterRange) -> Bool {
        [r.url, topic(for: r)?.topic.links.first?.url ?? ""].contains { !$0.isEmpty && articles.titles[$0] == nil }
    }

    /// Short titles for headings and article titles that have none (on-device model, else rules).
    private func makeShortTitles() {
        guard fetchesArticleTitlesOnAttach, !makingShortTitles, let sha = audioSHA256 else { return }
        let headings = notes?.topics.map(\.heading) ?? [], current = articles
        guard ChapterTitleOptionsBuilder.needsShortTitles(headings: headings, articles: current) else { return }
        makingShortTitles = true
        let shorten = articleTitleShortener
        Task { [weak self] in
            let made = await ChapterTitleOptionsBuilder.makeShortTitles(headings: headings, articles: current, shorten: shorten)
            guard let self else { return }
            self.makingShortTitles = false
            guard self.audioSHA256 == sha else { return }
            self.articles = self.articles.merging(made)
            self.saveState()
        }
    }

    // MARK: Storage

    private func stateURL(_ sha: String) -> URL { stateDirectory.appendingPathComponent("chapter-titles-\(sha.prefix(16)).json") }
    private func ownTranscriptURL(_ sha: String) -> URL { stateDirectory.appendingPathComponent("transcript-\(sha.prefix(16)).json") }
    private var aliasesURL: URL { stateDirectory.appendingPathComponent("files.json") }

    private func currentState(sha: String, name: String) -> ChapterTitleFileState {
        ChapterTitleFileState(audioSHA256: sha, audioName: name, duration: duration, notes: notes,
                              notesFromEditor: notesFromEditor ? true : nil, articles: articles)
    }

    func loadState(_ sha: String) -> ChapterTitleFileState? {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: stateURL(sha)), let s = try? d.decode(ChapterTitleFileState.self, from: data),
              s.audioSHA256 == sha else { return nil }
        return s
    }

    private func saveState() {
        guard let sha = audioSHA256 else { return }
        var s = currentState(sha: sha, name: audioURL?.lastPathComponent ?? "")
        s.updated = Date()
        try? writeState(s)
    }

    private func writeState(_ s: ChapterTitleFileState) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        try e.encode(s).write(to: stateURL(s.audioSHA256), options: .atomic)
    }

    private func loadOwnTranscript(_ sha: String) -> ChapterTranscript? { try? ChapterTranscript.read(ownTranscriptURL(sha)) }

    private func store(transcript t: ChapterTranscript, sha: String) throws {
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        try t.write(to: ownTranscriptURL(sha))
    }

    /// Last SHA-256 seen per file path: saving rewrites the tags (a new SHA-256, the same audio).
    private func aliases() -> [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: aliasesURL))) ?? [:]
    }

    private func alias(for path: String) -> String? {
        let key = paths.stored(path)
        let matches = aliases().filter { paths.stored($0.key) == key }
        let hashes = Set(matches.values)
        if hashes.count <= 1 { return hashes.first }

        let dated = hashes.compactMap { hash -> (hash: String, date: Date)? in
            guard let date = loadState(hash)?.updated else { return nil }
            return (hash, date)
        }.sorted { $0.date > $1.date }
        if dated.count == hashes.count, dated[0].date > dated[1].date { return dated[0].hash }

        let current = Set(matches.filter { paths.isCurrentContainerPath($0.key) }.values)
        return current.count == 1 ? current.first : nil
    }

    private func rememberAlias(path: String, sha: String) {
        let previous = aliases()
        var a = previous.filter { paths.stored($0.key) != path }
        a[path] = sha
        guard a != previous else { return }
        try? FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(a).write(to: aliasesURL, options: .atomic)
    }
}
