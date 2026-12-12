//
//  TitleSuggestions.swift
//  CastSnip
//
//  "Suggest Titles" for the episode title: transcribes the open episode on device
//  (cached by audio SHA-256), proposes spoken phrases as titles (AutoEditTitles),
//  and records which one the user picked or what they typed instead as a label in
//  Application Support/AutoEdit/TitleLabels. Each suggestion shows where it was said
//  (m:ss–m:ss) with ▶ to hear exactly that range of the open file.
//

import AVFoundation
import AutoEditChapters
import AutoEditTitles
import Foundation
import Observation
import SwiftUI

@MainActor
@Observable
final class TitleSuggestionModel {
    enum Phase: Equatable {
        case idle
        case hashing
        case transcribing(Double)
        case ranking
        case ready
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var suggestions: [TitleSuggester.Suggestion] = []
    private(set) var source: TitleSuggester.Source = .ranker
    private(set) var audioURL: URL?
    /// Suggestions computed (and logged); the view shows `visible` of them until "More ideas".
    nonisolated static let offered = 10
    nonisolated static let visible = 5

    @ObservationIgnored private var log: TitleLabelLog?
    @ObservationIgnored private var session: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let directory: URL?
    /// The window's shared transcript lookup (`ChapterTitlesModel.titleTranscript(for:)`):
    /// the editor's mix sidecar or a transcript carried from the file this was encoded from.
    @ObservationIgnored var knownTranscript: (@MainActor (URL) async -> (sha: String, transcript: TitleTranscript)?)?
    /// Told about a transcript made here, so the window's chapter titles and summary use it.
    @ObservationIgnored var transcribed: (@MainActor (URL, String, TitleTranscript) -> Void)?
    @ObservationIgnored var transcriber: @Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> TitleTranscript = {
        try await TitleTranscriber.transcribe($0, progress: $1)
    }

    /// `directory`: where labels and transcripts go (default Application Support/AutoEdit).
    init(directory: URL? = nil) {
        self.directory = directory
    }

    nonisolated static var baseDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AutoEdit", isDirectory: true)
    }

    private var labelsDirectory: URL { (directory ?? Self.baseDirectory).appendingPathComponent("TitleLabels", isDirectory: true) }
    private var transcriptsDirectory: URL { (directory ?? Self.baseDirectory).appendingPathComponent("Transcripts", isDirectory: true) }

    var isWorking: Bool {
        switch phase {
        case .hashing, .transcribing, .ranking: return true
        default: return false
        }
    }

    var statusText: String? {
        switch phase {
        case .idle, .ready: return nil
        case .hashing: return "Reading audio…"
        case .transcribing(let f): return "Transcribing… \(Int(f * 100))%"
        case .ranking: return "Choosing titles…"
        case .failed(let message): return message
        }
    }

    /// Forget suggestions (another file was opened).
    func reset(for url: URL?) {
        guard url != audioURL else { return }
        task?.cancel()
        task = nil
        phase = .idle
        suggestions = []
        log = nil
        session = nil
        audioURL = url
    }

    func suggest(audio url: URL, currentTitle: String) {
        task?.cancel()
        audioURL = url
        suggestions = []
        phase = .hashing
        let transcripts = transcriptsDirectory
        let labels = labelsDirectory
        let known = knownTranscript, transcriber = self.transcriber
        // iPad: awake while it runs; stopped in the background, it runs again on return
        let job = BackgroundWork.shared.begin("Suggesting titles",
                                              cancel: { [weak self] in self?.task?.cancel() },
                                              resume: { [weak self] in self?.suggest(audio: url, currentTitle: currentTitle) })
        task = Task { [weak self] in
            defer { BackgroundWork.shared.end(job) }
            do {
                try FileManager.default.createDirectory(at: transcripts, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: labels, withIntermediateDirectories: true)
                // 1. the window's transcript (editor mix sidecar, carried over), 2. SHA cache, 3. transcribe
                let shared = await known?(url)
                try Task.checkCancellation()
                let sha: String
                if let shared { sha = shared.sha } else {
                    sha = try await Task.detached(priority: .userInitiated) { try TitleTranscriptCache.sha256(of: url) }.value
                }
                var transcript = shared?.transcript ?? TitleTranscriptCache.load(app: "CastSnip", audioSHA256: sha, in: transcripts)
                if transcript == nil {
                    self?.phase = .transcribing(0)
                    let owner = self
                    let t = try await transcriber(url) { fraction in
                        Task { @MainActor in
                            if case .transcribing = owner?.phase { owner?.phase = .transcribing(fraction) }
                        }
                    }
                    try? TitleTranscriptCache.store(t, app: "CastSnip", audioSHA256: sha, in: transcripts)
                    self?.transcribed?(url, sha, t)
                    transcript = t
                }
                try Task.checkCancellation()
                self?.phase = .ranking
                let result = await TitleSuggester(count: Self.offered).suggest(from: transcript!)
                try Task.checkCancellation()
                self?.present(result.suggestions, source: result.source, audioSHA256: sha,
                              audioName: url.lastPathComponent, currentTitle: currentTitle)
            } catch is CancellationError {
                return
            } catch {
                self?.phase = .failed(error.localizedDescription)
            }
        }
    }

    /// Shows suggestions and starts a label session for them.
    func present(_ suggestions: [TitleSuggester.Suggestion], source: TitleSuggester.Source, audioSHA256: String,
                 audioName: String, currentTitle: String) {
        self.suggestions = suggestions
        self.source = source
        phase = suggestions.isEmpty ? .failed("No title ideas found in this episode.") : .ready
        var log = TitleLabelLog.load(app: "CastSnip", audioSHA256: audioSHA256, audioName: audioName, in: labelsDirectory)
        session = log.begin(suggestions: suggestions, source: source.rawValue,
                            rankerVersion: TitleRanker.default.version, titleBefore: currentTitle,
                            initiallyVisible: min(Self.visible, suggestions.count))
        self.log = log
        liked = []
        saveLog()
    }

    /// The title to put in the field for suggestion `index` (keeps an "NNN: " episode-number prefix).
    func apply(_ index: Int, to currentTitle: String) -> String? {
        guard suggestions.indices.contains(index) else { return nil }
        let title = TitleSuggestionModel.applying(suggestions[index].text, to: currentTitle)
        if let session { log?.pick(index, session: session) }
        if let session { log?.finalize(title: title, session: session) }
        saveLog()
        return title
    }

    /// Suggestions marked "+" (liked or considered) in the current session.
    private(set) var liked: Set<Int> = []

    /// Toggle "+" on a suggestion: saved as a label even if it isn't the title used.
    func toggleLike(_ index: Int) {
        guard let session, suggestions.indices.contains(index) else { return }
        log?.toggleLike(index, session: session)
        if liked.contains(index) { liked.remove(index) } else { liked.insert(index) }
        saveLog()
    }

    /// The user revealed the suggestions beyond the first `visible`.
    func showMore() {
        guard let session else { return }
        log?.expand(session: session)
        saveLog()
    }

    /// Records the title as it is now (after the user edits it).
    func titleChanged(to title: String) {
        guard let session, log != nil else { return }
        log?.finalize(title: title, session: session)
        saveLog()
    }

    private func saveLog() {
        try? FileManager.default.createDirectory(at: labelsDirectory, withIntermediateDirectories: true)
        _ = try? log?.save(in: labelsDirectory)
    }

    /// Where the label file for `audioSHA256` is written.
    func labelURL(audioSHA256: String) -> URL {
        labelsDirectory.appendingPathComponent(TitleLabelLog.fileName(audioSHA256: audioSHA256))
    }

    /// "466: Old Name" + "Mummy Cheese" -> "466: Mummy Cheese".
    nonisolated static func applying(_ suggestion: String, to current: String) -> String {
        let trimmed = current.trimmingCharacters(in: .whitespaces)
        if let match = trimmed.firstMatch(of: /^(\d+)\s*([:.\-–])/) {
            return "\(match.1)\(match.2) " + suggestion
        }
        return suggestion
    }
}

/// Plays one suggestion's range of the open file: decoded with `AVAudioFile` (the same
/// decoder the transcript was made from) and scheduled by frame, so it starts and stops
/// on the words rather than wherever a compressed-file seek lands.
@MainActor
@Observable
final class TitleClipPlayer {
    /// Row whose range is playing.
    private(set) var playing: Int?
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var node: AVAudioPlayerNode?
    @ObservationIgnored private var generation = 0

    /// Lead-in and tail around the words (seconds), so word edges are not clipped.
    nonisolated static let lead = 0.1
    nonisolated static let tail = 0.25

    /// Frames to schedule for `start...end` seconds, padded and clamped to the file.
    nonisolated static func frames(start: Double, end: Double, sampleRate: Double, length: AVAudioFramePosition)
        -> (first: AVAudioFramePosition, count: AVAudioFrameCount) {
        let first = max(0, min(length, AVAudioFramePosition(((start - lead) * sampleRate).rounded(.down))))
        let last = max(first, min(length, AVAudioFramePosition(((end + tail) * sampleRate).rounded(.up))))
        return (first, AVAudioFrameCount(last - first))
    }

    /// ▶ on row `index`: plays its range; pressing it again (or another row) stops the current one.
    func toggle(_ index: Int, url: URL, start: Double, end: Double) {
        let wasPlaying = playing
        stop()
        guard wasPlaying != index else { return }
        do {
            let file = try AVAudioFile(forReading: url)
            let r = Self.frames(start: start, end: end, sampleRate: file.processingFormat.sampleRate, length: file.length)
            guard r.count > 0 else { return }
            let engine = AVAudioEngine()
            let node = AVAudioPlayerNode()
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: file.processingFormat)
            try engine.start()
            generation += 1
            let token = generation
            node.scheduleSegment(file, startingFrame: r.first, frameCount: r.count, at: nil,
                                 completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == token else { return }
                    self.stop()
                }
            }
            node.play()
            self.engine = engine
            self.node = node
            playing = index
        } catch {
            stop()
        }
    }

    func stop() {
        generation += 1
        node?.stop()
        engine?.stop()
        node = nil
        engine = nil
        playing = nil
    }
}

/// Button and candidate list shown under the episode title field.
struct TitleSuggestionsView: View {
    @Environment(AudioFile.self) private var audioFile
    @Environment(Workspace.self) private var workspace
    @Environment(\.undoManager) private var undoManager
    @State private var model = TitleSuggestionModel()
    @State private var features = DeviceFeatures.shared
    @State private var clip = TitleClipPlayer()
    @State private var showAll = false

    /// Transcription runs here (downloading the speech model first if needed), or this
    /// window already has the transcript.
    private var canTranscribe: Bool {
        features.speech.canRun || workspace.chapterTitles.transcript != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button {
                    guard let url = audioFile.podcast.url else { return }
                    showAll = false
                    let titles = workspace.chapterTitles
                    model.knownTranscript = { await titles.titleTranscript(for: $0) }
                    model.transcribed = { titles.adopt($2, url: $0, sha: $1) }
                    model.suggest(audio: url, currentTitle: audioFile.podcast.episode)
                } label: {
                    Label("Suggest Titles", systemImage: "sparkles")
                }
                .disabled(audioFile.podcast.url == nil || model.isWorking || !canTranscribe)
                .help("Propose titles from things said in this episode (on device)")
                .accessibilityIdentifier(EditorAccessibility.suggestTitles)
                if model.isWorking { ProgressView().controlSize(.small) }
                Spacer()
            }
            if !canTranscribe { UnavailableNote(availability: features.speech) }
            if let status = model.statusText {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            if !model.suggestions.isEmpty {
                let shown = showAll ? model.suggestions.count : min(TitleSuggestionModel.visible, model.suggestions.count)
                ForEach(Array(model.suggestions.prefix(shown).enumerated()), id: \.offset) { index, suggestion in
                    HStack(spacing: 6) {
                        Button {
                            model.toggleLike(index)
                        } label: {
                            Image(systemName: model.liked.contains(index) ? "plus.circle.fill" : "plus.circle")
                                .foregroundStyle(model.liked.contains(index) ? Color.green : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(model.liked.contains(index) ? "Liked: saved as a title you considered. Click to undo." :
                              "+ Liked or considered: saved as a label, even if you use a different title")
                        .accessibilityLabel(model.liked.contains(index) ? "Unmark \(suggestion.text)" : "Mark \(suggestion.text) as liked")
                        Button {
                            guard let url = model.audioURL else { return }
                            clip.toggle(index, url: url, start: suggestion.time, end: suggestion.end)
                        } label: {
                            Image(systemName: clip.playing == index ? "stop.fill" : "play.fill")
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        .disabled(model.audioURL == nil)
                        .help("Play \(Self.range(suggestion)), where this was said")
                        .accessibilityLabel(clip.playing == index ? "Stop \(suggestion.text)" : "Play \(suggestion.text)")
                        Button {
                            if let title = model.apply(index, to: audioFile.podcast.episode) {
                                audioFile.setEpisodeTitle(title, undoManager: undoManager)
                            }
                        } label: {
                            HStack {
                                Text(suggestion.text).frame(maxWidth: .infinity, alignment: .leading)
                                Text(Self.range(suggestion)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Said at \(Self.range(suggestion)). Click to use it as the title.")
                        .accessibilityLabel("Use title \(suggestion.text)")
                    }
                }
                if !showAll && model.suggestions.count > TitleSuggestionModel.visible {
                    Button("More ideas") { showAll = true; model.showMore() }
                        .linkButtonStyle()
                        .font(.caption)
                }
            }
        }
        .onAppear { model.reset(for: audioFile.podcast.url) }
        .onDisappear { clip.stop() }
        .onChange(of: audioFile.podcast.url) { _, url in clip.stop(); model.reset(for: url); showAll = false }
        .onChange(of: model.suggestions) { _, _ in clip.stop() }
        .onChange(of: audioFile.podcast.episode) { _, title in model.titleChanged(to: title) }
    }

    static func time(_ seconds: Double) -> String {
        let s = Int(max(0, seconds))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// "22:45–22:47": whole seconds that contain the words (start rounded down, end up).
    static func range(_ s: TitleSuggester.Suggestion) -> String {
        "\(time(s.time.rounded(.down)))–\(time(max(s.time, s.end).rounded(.up)))"
    }
}

extension TitleTranscript {
    /// The same words as a chapter transcript (the editor's mix sidecar), one segment per phrase.
    init(chapterTranscript t: ChapterTranscript) {
        var words: [Word] = []
        for (i, phrase) in t.phrases.enumerated() {
            for w in phrase.words {
                let text = w.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { words.append(Word(text: text, start: w.start, end: w.end, segment: i)) }
            }
        }
        self.init(engine: t.recognizer, duration: t.duration, words: words)
    }
}
