//
//  ChapterTitleOptionsView.swift
//  CastSnip
//
//  The chapter inspector's "Title options" in the main window: the notes topic (popup),
//  and one-click titles from the linked article, the topic heading and what is said in
//  the chapter, looking like the multitrack editor's chapter panel.
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AutoEditChapters
import AutoEditKit
import SwiftUI

struct ChapterTitleOptionsSection: View {
    @Environment(AudioFile.self) private var audioFile
    @Environment(\.undoManager) private var undoManager
    let chapter: Chapter
    let model: ChapterTitlesModel
    @State private var features = DeviceFeatures.shared

    private var ranges: [ChapterTitlesModel.ChapterRange] {
        ChapterTitlesModel.ranges(audioFile.podcast.chapters, durationMillis: audioFile.podcast.durationInMillis)
    }

    private var chapterURLs: [String] { audioFile.podcast.chapters.map(\.url) }

    var body: some View {
        let ranges = self.ranges
        let range = ranges.first { $0.id == chapter.id }
        Section {
            if let range {
                content(range, ranges: ranges)
            }
        } header: {
            HStack {
                Text("Title Options")
                Spacer()
                notesMenu
            }
        }
        .onAppear { model.prepare(); refresh(ranges) }
        .onChange(of: model.phase) { refresh(self.ranges) }
        .onChange(of: model.notes?.sha256) { refresh(self.ranges) }
        .onChange(of: ranges) { refresh(self.ranges) }
        .onChange(of: range.map { model.titleRequestKey(for: $0) }) { refresh(self.ranges) }
        .onChange(of: chapter.title) { model.titleChanged(chapter) }
    }

    @ViewBuilder
    private func content(_ r: ChapterTitlesModel.ChapterRange, ranges: [ChapterTitlesModel.ChapterRange]) -> some View {
        let options = model.options(for: r)
        if let notes = model.notes {
            let current = model.topic(for: r)
            HStack(spacing: 4) {
                Picker("Topic", selection: Binding(get: { current?.topic.id }, set: { model.setTopic(chapter.id, to: $0) })) {
                    Text("No topic").tag(UUID?.none)
                    Divider()
                    ForEach(Array(notes.topics.enumerated()), id: \.element.id) { i, t in
                        Text("\(i + 1). \(t.heading)" + (t.id == model.matched[r.id]?.topicID ? "  (matched)" : "")).tag(Optional(t.id))
                    }
                }
                .help("The notes topic this chapter is about. Matched by what is said in the chapter; choose another here.")
                switch current?.source {
                case "match":
                    if let c = model.matched[r.id]?.confidence {
                        Text(c, format: .percent.precision(.fractionLength(0))).font(.caption).monospacedDigit()
                            .foregroundStyle(c < 0.35 ? .orange : .secondary)
                            .help(c < 0.35 ? "Weak match: check the topic" : "How clearly this chapter's words point at this topic")
                    }
                case "editor":
                    Image(systemName: "rectangle.split.3x1").foregroundStyle(.secondary).help("The topic this chapter had in the multitrack editor")
                case "user":
                    Image(systemName: "person.fill.checkmark").foregroundStyle(.secondary).help("You chose this topic")
                default:
                    EmptyView()
                }
            }
        }
        if model.isGeneratingTitles(for: r) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Finding chapter titles…")
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        if !options.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(options) { o in
                    Button {
                        model.apply(o, to: chapter, in: ranges, audioFile: audioFile, undoManager: undoManager)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: o.icon).frame(width: 14)
                            Text(o.text).lineLimit(1).truncationMode(.tail)
                            if let d = o.detail { Text(d).foregroundStyle(.tertiary).lineLimit(1) }
                            Spacer(minLength: 0)
                            if chapter.title == o.text { Image(systemName: "checkmark").foregroundStyle(.green) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .help(o.help + ". Click to use it as the title.")
                    .accessibilityLabel("Use chapter title \(o.text)")
                }
            }
        }
        if model.transcript == nil {
            HStack(spacing: 6) {
                Button {
                    model.transcribe()
                } label: {
                    Label("Find Spoken Titles", systemImage: "quote.bubble")
                }
                .disabled(model.isWorking || model.audioURL == nil || !features.speech.canRun)
                .help("Transcribe this episode on device (once; Suggest Titles uses the same transcript) to offer phrases said in each chapter")
                if model.isWorking { ProgressView().controlSize(.small) }
            }
            UnavailableNote(availability: features.speech)
        }
        if let status = model.statusText {
            Text(status).font(.caption).foregroundStyle(.secondary)
        }
        if model.canFetchArticles(for: r) {
            Button(model.fetchingArticleTitles ? "Fetching Article Titles…" : "Fetch Article Titles") {
                model.fetchArticleTitles(chapterURLs: chapterURLs)
            }
            .disabled(model.fetchingArticleTitles || model.audioSHA256 == nil)
            .help("Fetch the linked articles' page titles (one request per link, no cookies)")
        }
        if let progress = model.notesProgress {
            Text(progress).font(.caption).foregroundStyle(.secondary)
        }
        if let e = model.notesError {
            Text(e).font(.caption).foregroundStyle(.red)
        }
        if let source = sourceNote {
            Text(source).font(.caption2).foregroundStyle(.tertiary)
        }
    }

    private var notesMenu: some View {
        Menu {
            Button(model.notes == nil ? "Attach Episode Notes…" : "Replace Episode Notes…") {
                model.chooseNotesFile(chapterURLs: chapterURLs)
            }
            #if os(iOS)
            LocalNotesMenuSection { url in
                Task { await model.attachNotes(from: url, chapterURLs: chapterURLs) }
            }
            #endif
            if model.notes != nil {
                Button("Fetch Article Titles Again") { model.fetchArticleTitles(chapterURLs: chapterURLs, refetch: true) }
                Divider()
                Button("Remove Notes", role: .destructive) { model.removeNotes() }
            }
        } label: {
            Image(systemName: model.notes == nil ? "doc.badge.plus" : "doc.text")
        }
        .borderlessMenuStyle().fixedSize()
        .disabled(model.audioURL == nil)
        .help(model.notes.map { "Episode notes: \($0.fileName) (\($0.topics.count) topics)" }
              ?? "Attach the episode notes to offer topic and article titles (the notes file is never changed)")
    }

    private var sourceNote: String? {
        var parts: [String] = []
        if let n = model.notes { parts.append((model.notesFromEditor ? "Notes from the multitrack editor: " : "Notes: ") + n.fileName) }
        switch model.transcriptSource {
        case "editor": parts.append("transcript from the multitrack editor")
        case "suggest-titles", "transcribed": parts.append("transcript of this file")
        default: break
        }
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }

    private func refresh(_ ranges: [ChapterTitlesModel.ChapterRange]) {
        model.matchTopics(ranges)
        if let r = ranges.first(where: { $0.id == chapter.id }) { model.computeSpokenOptions(r) }
    }
}
