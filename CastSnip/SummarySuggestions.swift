//
//  SummarySuggestions.swift
//  CastSnip
//
//  "Suggest Summary" for the episode summary: a short paragraph drafted on device
//  (AutoEditChapters' EpisodeSummaryDrafter), reviewed with Use, Regenerate and Copy HTML.
//
//  - The Summary field is plain text: it is written to ID3 COMM/USLT, which historically holds
//    only the paragraph (no HTML, no chapter list). Use puts the plain paragraph there.
//  - Copy HTML is the Libsyn/RSS description: the Summary field's text (as edited), HTML-escaped
//    in a <p>, then the chapter <ul> built from the current chapters in the feed's house shape.
//  - A field still holding HTML (from an older Use) is never double-wrapped, and "Convert to
//    Plain Text" turns it back into the paragraph in one (undoable) click.
//
//  - Inputs: the same transcript, notes, chapter topics and fetched articles as the chapter
//    title options (`ChapterTitlesModel`: Mix & Finish sidecars, per-SHA notes and transcripts).
//  - Labels: each draft, its inputs, whether it was used or copied, the summary after edits
//    and the one saved go in Application Support/AutoEdit/SummaryLabels (per audio SHA-256).
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AutoEditChapters
import AutoEditKit
import Foundation
import Observation
import SwiftUI

@MainActor
@Observable
final class SummarySuggestionModel {
    enum Phase: Equatable {
        case idle
        case preparing
        case drafting
        case ready
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var draft: EpisodeSummaryDraft?
    private(set) var inputs: EpisodeSummaryInputs?
    private(set) var languageModelAvailability: FeatureAvailability
    /// The draft was used (Use) for the current file.
    private(set) var usedDraft = false

    /// The language model (injected in tests). nil: the template only.
    @ObservationIgnored var generate: EpisodeSummaryDrafter.Generate? = {
        if #available(macOS 26.0, *) { return EpisodeSummaryLanguageModel.generate }
        return nil
    }()

    @ObservationIgnored let titles: ChapterTitlesModel
    @ObservationIgnored private let directory: URL?
    @ObservationIgnored private let checkLanguageModelAvailability: () -> FeatureAvailability
    /// Settings → Show → Authors, for episodes whose Artist is blank.
    @ObservationIgnored private let showAuthors: () -> String
    @ObservationIgnored private var labels: EpisodeSummaryLabelLog?
    @ObservationIgnored private var entry: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var regenerations: UInt64 = 0
    @ObservationIgnored private var fileURL: URL?

    /// `titles`: the window's chapter title model (its transcript, notes and articles).
    /// `directory`: where labels go (default Application Support/AutoEdit).
    init(titles: ChapterTitlesModel, directory: URL? = nil,
         checkLanguageModelAvailability: @escaping () -> FeatureAvailability = Capabilities.languageModel,
         showAuthors: @escaping () -> String = { ShowDefaultsStore.shared.authors }) {
        self.titles = titles
        self.directory = directory
        self.checkLanguageModelAvailability = checkLanguageModelAvailability
        self.showAuthors = showAuthors
        self.languageModelAvailability = checkLanguageModelAvailability()
    }

    var labelsDirectory: URL {
        (directory ?? TitleSuggestionModel.baseDirectory).appendingPathComponent("SummaryLabels", isDirectory: true)
    }

    var isWorking: Bool { phase == .preparing || phase == .drafting || titles.isWorking }

    var statusText: String? {
        switch phase {
        case .preparing: "Reading audio…"
        case .drafting: "Drafting summary…"
        case .failed(let m): m
        case .idle, .ready: titles.statusText
        }
    }

    /// Forget the draft (another file was opened).
    func reset(for url: URL?) {
        guard url?.standardizedFileURL != fileURL?.standardizedFileURL else { return }
        task?.cancel(); task = nil
        fileURL = url
        phase = .idle
        draft = nil; inputs = nil; usedDraft = false
        labels = nil; entry = nil
        regenerations = 0
    }

    /// The chapters as the list shows them: visible ones, in time order.
    static func summaryChapters(_ chapters: [Chapter]) -> [EpisodeSummaryChapter] {
        chapters.sorted().filter { !$0.isHidden }.map {
            EpisodeSummaryChapter(start: Double($0.startTime) / 1000, title: $0.title, url: $0.url.isEmpty ? nil : $0.url)
        }
    }

    /// The inputs for this file's chapters, from what the chapter title model has.
    func makeInputs(for podcast: Podcast) -> EpisodeSummaryInputs {
        let ranges = ChapterTitlesModel.ranges(podcast.chapters, durationMillis: podcast.durationInMillis)
        titles.matchTopics(ranges)
        let visible = ranges.filter { r in !(podcast.chapters.first { $0.id == r.id }?.isHidden ?? false) }
        let chapters = visible.map { r in
            EpisodeSummaryChapter(start: r.start, title: podcast.chapters.first { $0.id == r.id }?.title ?? "", url: r.url.isEmpty ? nil : r.url)
        }
        let topics: [UUID?] = visible.map { titles.topic(for: $0)?.topic.id }
        let artist = podcast.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        return EpisodeSummaryInputs.make(chapters: chapters, episodeTitle: podcast.episode.isEmpty ? nil : podcast.episode,
                                         notes: titles.notes, chapterTopics: topics, articles: titles.articles,
                                         transcript: titles.transcript, transcriptSource: titles.transcriptSource,
                                         hosts: EpisodeSummaryInputs.hosts(fromAuthors: artist.isEmpty ? showAuthors() : artist))
    }

    /// Draft a summary, using a different sample when regenerating.
    /// If the language model is unavailable, draft the paragraph and chapter list from the chapter titles.
    func suggest(for audioFile: AudioFile, regenerate: Bool = false) {
        guard task == nil else { return }
        languageModelAvailability = checkLanguageModelAvailability()
        let podcast = audioFile.podcast
        reset(for: podcast.url)
        if regenerate { regenerations += 1 }
        let seed: UInt64? = regenerate ? regenerations : nil
        let generate = languageModelAvailability.isAvailable ? self.generate : nil
        let before = podcast.summary
        phase = .preparing
        task = Task { [weak self] in
            guard let self else { return }
            defer { self.task = nil }
            _ = await self.titles.ensurePrepared()
            guard !Task.isCancelled, self.fileURL?.standardizedFileURL == podcast.url?.standardizedFileURL else { return }
            self.phase = .drafting
            let inputs = self.makeInputs(for: podcast)
            let draft = await EpisodeSummaryDrafter.draft(inputs, intro: inputs.introText(self.titles.transcript),
                                                          generate: generate, seed: seed)
            guard !Task.isCancelled, self.fileURL?.standardizedFileURL == podcast.url?.standardizedFileURL else { return }
            self.inputs = inputs
            self.draft = draft
            self.phase = .ready
            self.record(draft, inputs: inputs, summaryBefore: before)
        }
    }

    /// Wait for the draft being made (tests).
    func work() async { await task?.value }

    /// The draft's paragraph (plain text) becomes the episode summary (undoable).
    func use(in audioFile: AudioFile, undoManager: UndoManager? = nil) {
        guard let draft else { return }
        let plain = Self.plainText(draft.paragraph)
        audioFile.setSummary(plain, undoManager: undoManager)
        usedDraft = true
        if let entry { labels?.used(entry, summary: plain); saveLabels() }
    }

    /// The Libsyn description on the pasteboard: the Summary field's paragraph and the current
    /// chapter list, as HTML source text (Libsyn's HTML view) and as HTML and RTF (its visual
    /// editor keeps the links and list). An empty field falls back to the draft's paragraph.
    func copyHTML(from audioFile: AudioFile, to pasteboard: PlatformPasteboard = .general) {
        let p = audioFile.podcast
        let html = Self.libsynHTML(summary: p.summary, chapters: p.chapters, fallbackParagraph: draft?.paragraph)
        Self.copy(html: html, to: pasteboard)
        if let entry { labels?.copied(entry); saveLabels() }
    }

    /// Turn a Summary field that holds HTML (an older Use) back into its plain paragraph (undoable).
    func convertToPlainText(in audioFile: AudioFile, undoManager: UndoManager? = nil) {
        let s = audioFile.podcast.summary
        guard Self.looksLikeHTML(s) else { return }
        audioFile.setSummary(Self.plainText(s), undoManager: undoManager)
    }

    /// What to do with the hosts' line: a drafted one may be wrong, a placeholder is empty.
    nonisolated static func hostsPrompt(_ draft: EpisodeSummaryDraft) -> String {
        draft.hasHostsPlaceholder ? "Fill in what the hosts are up to (the bracketed part)."
            : "Check what the hosts are up to (the first sentence, drafted from the intro)."
    }

    // MARK: Plain text and the Libsyn HTML

    /// HTML markup in a summary (`<p>`, `<ul>`, `<li>`, `<a>`, `<br>`, …).
    nonisolated static func looksLikeHTML(_ s: String) -> Bool {
        s.range(of: #"<\s*/?\s*(p|ul|ol|li|a|br|div|span|b|i|em|strong)\b[^>]*>"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The summary as plain text: an HTML summary gives its paragraph (no list, no tags,
    /// entities decoded); plain text is kept as is (trimmed).
    nonisolated static func plainText(_ s: String) -> String {
        guard looksLikeHTML(s) else { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        return decodeEntities(EpisodeSummaryHTML.paragraph(in: s))
    }

    nonisolated static func decodeEntities(_ s: String) -> String {
        var out = s
        for (e, c) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&nbsp;", " "),
                       ("&rsquo;", "’"), ("&lsquo;", "‘"), ("&rdquo;", "”"), ("&ldquo;", "“"), ("&mdash;", "—"), ("&ndash;", "–")] {
            out = out.replacingOccurrences(of: e, with: c)
        }
        if let re = try? NSRegularExpression(pattern: #"&#(x?)([0-9a-fA-F]+);"#) {
            let ns = out as NSString
            var result = ""
            var last = 0
            for m in re.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
                result += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                let hex = ns.substring(with: m.range(at: 1)) == "x"
                let digits = ns.substring(with: m.range(at: 2))
                if let v = UInt32(digits, radix: hex ? 16 : 10), let u = Unicode.Scalar(v) { result += String(Character(u)) }
                else { result += ns.substring(with: m.range) }
                last = m.range.location + m.range.length
            }
            result += ns.substring(from: last)
            out = result
        }
        return out.replacingOccurrences(of: "&amp;", with: "&")
    }

    nonisolated static func escapeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    /// `<p>escaped paragraph</p> <ul>…current chapters…</ul>` for Libsyn and the feed.
    static func libsynHTML(summary: String, chapters: [Chapter], fallbackParagraph: String?) -> String {
        var paragraph = plainText(summary)
        if paragraph.isEmpty { paragraph = plainText(fallbackParagraph ?? "") }
        paragraph = paragraph.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return EpisodeSummaryHTML.compose(paragraph: escapeHTML(paragraph), chapters: summaryChapters(chapters))
    }

    static func copy(html: String, to pasteboard: PlatformPasteboard) {
        #if os(macOS)
        let rich = NSAttributedString(html: Data(html.utf8), options: [.characterEncoding: String.Encoding.utf8.rawValue],
                                      documentAttributes: nil)
        #else
        let rich = try? NSAttributedString(data: Data(html.utf8),
                                           options: [.documentType: NSAttributedString.DocumentType.html,
                                                     .characterEncoding: String.Encoding.utf8.rawValue],
                                           documentAttributes: nil)
        #endif
        let rtf = rich.flatMap { try? $0.data(from: NSRange(location: 0, length: $0.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]) }
        pasteboard.setHTML(html, rtf: rtf)
    }

    /// The summary field changed (recorded with the draft that was used).
    func summaryChanged(to summary: String) {
        guard usedDraft, labels != nil else { return }
        labels?.summaryChanged(to: summary)
        saveLabels()
    }

    /// The file was saved: the summary it now has is the final label.
    func fileSaved(summary: String) {
        guard labels != nil, entry != nil else { return }
        labels?.saved(summary: summary)
        saveLabels()
    }

    private func record(_ draft: EpisodeSummaryDraft, inputs: EpisodeSummaryInputs, summaryBefore: String) {
        guard let sha = titles.audioSHA256 else { return }
        var log = labels ?? EpisodeSummaryLabelLog.load(app: "CastSnip", audioSHA256: sha,
                                                        audioName: fileURL?.lastPathComponent ?? "", in: labelsDirectory)
        entry = log.shown(draft, inputs: inputs, summaryBefore: summaryBefore)
        labels = log
        saveLabels()
    }

    private func saveLabels() { try? labels?.save(in: labelsDirectory) }
}

/// "Suggest Summary" under the episode summary field, and the draft to review.
struct SummarySuggestionsView: View {
    @Environment(AudioFile.self) private var audioFile
    @Environment(\.undoManager) private var undoManager
    let model: SummarySuggestionModel
    @State private var features = DeviceFeatures.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    model.suggest(for: audioFile)
                } label: {
                    Label("Suggest Summary", systemImage: "sparkles")
                }
                .disabled(audioFile.podcast.url == nil || model.isWorking)
                .help("Draft the show-notes paragraph (on device) and the chapter list from the chapters, notes and transcript")
                .accessibilityIdentifier("suggestSummary")
                Button("Copy HTML") { model.copyHTML(from: audioFile) }
                    .disabled(audioFile.podcast.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && model.draft == nil)
                    .help("Copy the Libsyn description: this summary as a paragraph, then the current chapter list with links")
                if model.isWorking { ProgressView().controlSize(.small) }
                Spacer()
            }
            UnavailableNote(availability: model.languageModelAvailability)
            if SummarySuggestionModel.looksLikeHTML(audioFile.podcast.summary) {
                HStack(spacing: 6) {
                    Label("This summary holds HTML; the MP3 tag should be plain text.", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                    Button("Convert to Plain Text") { model.convertToPlainText(in: audioFile, undoManager: undoManager) }
                        .controlSize(.small)
                        .help("Keep only the paragraph's text (Copy HTML adds the chapter list for Libsyn)")
                }
            }
            if let status = model.statusText {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            if let draft = model.draft {
                draftView(draft)
            }
        }
        .onAppear { model.reset(for: audioFile.podcast.url) }
        .onChange(of: audioFile.podcast.url) { _, url in model.reset(for: url) }
        .onChange(of: audioFile.podcast.summary) { _, s in model.summaryChanged(to: s) }
    }

    @ViewBuilder
    private func draftView(_ draft: EpisodeSummaryDraft) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(draft.paragraph).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Label(SummarySuggestionModel.hostsPrompt(draft), systemImage: "pencil")
                .font(.caption).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(EpisodeSummaryHTML.chapters(in: draft.chapterList).enumerated()), id: \.offset) { _, c in
                    HStack(spacing: 4) {
                        Text(ChapterTitleOptionsBuilder.clock(c.start)).monospacedDigit().foregroundStyle(.secondary)
                        Text(c.title).foregroundStyle(c.url == nil ? Color.primary : Color.accentColor)
                    }
                    .help(c.url ?? "No link")
                }
            }
            .font(.caption)
            HStack {
                Button("Use") { model.use(in: audioFile, undoManager: undoManager) }
                    .help("Replace the episode summary with this paragraph (plain text, as the MP3 tag holds it)")
                Button("Regenerate") { model.suggest(for: audioFile, regenerate: true) }
                .disabled(model.isWorking)
                Button("Copy HTML") { model.copyHTML(from: audioFile) }
                    .help("Copy the Libsyn description: the summary field's paragraph (or this draft's, if the field is empty) and the current chapter list with links")
            }
            Text(sourceNote(draft)).font(.caption2).foregroundStyle(.tertiary)
            if model.titles.transcript == nil {
                Button {
                    model.titles.transcribe()
                } label: {
                    Label("Transcribe for a Better Summary", systemImage: "quote.bubble")
                }
                .disabled(model.isWorking || model.titles.audioURL == nil || !features.speech.canRun)
                .help("Transcribe this episode on device (once; Suggest Titles and chapter titles use the same transcript), then Regenerate")
                UnavailableNote(availability: features.speech)
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
    }

    private func sourceNote(_ draft: EpisodeSummaryDraft) -> String {
        var parts = [draft.source == .model ? "Drafted on device" : "Template from the chapter titles" + (draft.note.map { " (\($0))" } ?? "")]
        if let n = model.inputs?.notesFile { parts.append("notes: \(n)") }
        if model.inputs?.transcriptSource != nil { parts.append("with the transcript") }
        if model.inputs?.topics.contains(where: { $0.articleTitle != nil }) == true { parts.append("article titles") }
        return parts.joined(separator: "; ")
    }
}
