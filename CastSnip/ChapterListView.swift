//
//  ChapterListView.swift
//  CastSnip
//
//  Compact chapter table for the timeline editor. Chapters are contiguous, so only the start
//  time is shown; each chapter ends where the next one begins.
//

import AutoEditKit
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct ChapterListView: View {
    @Environment(AudioFile.self) private var audioFile
    @Environment(Workspace.self) private var workspace
    #if os(iOS)
    @Environment(\.documentActions) private var documentActions
    #endif
    @State private var pendingDelete: Chapter?
    #if os(iOS)
    private enum RowField: Hashable { case title(Chapter.ID), link(Chapter.ID) }
    @FocusState private var editedField: RowField?
    #endif

    var playheadMillis: UInt32
    var onAdd: () -> Void
    var onSeek: (Chapter) -> Void
    var onShowDetails: () -> Void = {}

    private var showHours: Bool { audioFile.podcast.shouldShowHours }

    static let iPadEmptyChapterHint = "Double-tap the waveform, or tap + to add a chapter. The first chapter starts at the beginning."

    @MainActor static func emptyMixNotes(for url: URL, titles: ChapterTitlesModel,
                                         savedNotes: EpisodeNotes?) -> EpisodeNotes? {
        guard titles.audioURL?.standardizedFileURL == url.standardizedFileURL,
              titles.audioSHA256 != nil else { return savedNotes }
        return titles.notes
    }

    var body: some View {
        let chapters = audioFile.podcast.chapters.sorted()
        let playingID = ChapterTimeline.chapter(at: playheadMillis, in: chapters)?.id

        VStack(spacing: 0) {
            Table(chapters, selection: selection) {
                TableColumn("") { chapter in
                    let index = chapters.firstIndex(of: chapter) ?? 0
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(WaveformView.chapterColor(at: index))
                            .frame(width: 4, height: 18)
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.caption2)
                            .foregroundStyle(Color.castSnipBlue)
                            .opacity(chapter.id == playingID ? 1 : 0)
                    }
                    // VoiceOver reads this cell as a summary of the row.
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(EditorAccessibility.chapterRow(
                        title: chapter.title,
                        start: ID3Parser.toTrackTime(millis: chapter.startTime, showHours: showHours),
                        end: ID3Parser.toTrackTime(millis: chapter.startTime + length(of: chapter, in: chapters), showHours: showHours)
                    ) + (chapter.id == playingID ? ", playing" : ""))
                }
                .width(30)

                TableColumn("#") { chapter in
                    Text("\((chapters.firstIndex(of: chapter) ?? 0) + 1)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .width(24)

                TableColumn("Start") { chapter in
                    Text(ID3Parser.toTrackTime(millis: chapter.startTime, showHours: showHours, showMillis: true))
                        .monospacedDigit()
                }
                .width(min: 72, ideal: 80, max: 110)

                TableColumn("Title") { chapter in
                    HStack(spacing: 6) {
                        Image(platformImage: chapter.image ?? audioFile.podcast.logo ?? PlatformImage())
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 20, height: 20)
                            .clipShape(.rect(cornerRadius: 3))
                        TextField(Chapter.DEFAULT_TITLE, text: audioFile.titleBinding(for: chapter))
                            .textFieldStyle(.plain)
                            #if os(iOS)
                            .focused($editedField, equals: .title(chapter.id))
                            .allowsHitTesting(audioFile.selectedChapter?.id == chapter.id)
                            #endif
                    }
                }
                .width(min: 160, ideal: 260)

                TableColumn("Link") { chapter in
                    TextField("Add link", text: audioFile.urlBinding(for: chapter))
                        .textFieldStyle(.plain)
                        #if os(iOS)
                        .focused($editedField, equals: .link(chapter.id))
                        .allowsHitTesting(audioFile.selectedChapter?.id == chapter.id)
                        #endif
                        .foregroundStyle(chapter.validate().contains(.invalidURL) ? Color.red : Color.primary)
                }
                .width(min: 140, ideal: 240)

                TableColumn("Length") { chapter in
                    Text(ID3Parser.toTrackTime(millis: length(of: chapter, in: chapters), showHours: showHours, showMillis: true))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .width(min: 72, ideal: 80, max: 110)

                TableColumn("Visible") { chapter in
                    Toggle("Show in podcast players", isOn: audioFile.visibleBinding(for: chapter))
                        .checkboxToggleStyle()
                        .labelsHidden()
                        .tint(.castSnipBlue)
                }
                .width(64)
            }
            #if os(iOS)
            // No primary action: a tap would run it, with no chapter, instead of selecting the row.
            .contextMenu(forSelectionType: Chapter.ID.self) { rowMenu($0) }
            .onChange(of: audioFile.selectedChapter?.id) { _, id in
                switch editedField {
                case .title(let edited), .link(let edited): if edited != id { editedField = nil }   // hides the keyboard
                case nil: break
                }
            }
            .onChange(of: editedField) { _, field in
                switch field {
                case .title(let id), .link(let id):
                    onShowDetails()
                    if audioFile.selectedChapter?.id != id { audioFile.selectedChapter = chapter(for: id) }
                case nil: break
                }
            }
            #else
            .contextMenu(forSelectionType: Chapter.ID.self) { rowMenu($0) } primaryAction: { ids in
                if let chapter = chapter(for: ids.first) { onSeek(chapter) }
            }
            #endif
            .platformDeleteCommand {
                pendingDelete = audioFile.selectedChapter
            }
            .overlay {
                if chapters.isEmpty {
                    emptyChapters
                }
            }

            Divider()
            footer(chapterCount: chapters.count)
        }
        .confirmationDialog(
            "Delete this chapter?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let pendingDelete {
                    audioFile.deleteChapter(pendingDelete)
                    audioFile.selectedChapter = nil
                }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) {
                pendingDelete = nil
            }
        } message: {
            Text("The previous chapter will extend to cover its time.")
        }
    }

    @ViewBuilder private var emptyChapters: some View {
        if let url = audioFile.podcast.url, let saved = workspace.savedEdit(forFile: url) {
            let titles = workspace.chapterTitles
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Label("This mix has no chapters", systemImage: "list.bullet.rectangle")
                        .font(.headline)
                    Text("You can return to the multitrack edit to find and accept chapters.")
                        .foregroundStyle(.secondary)
                    Button("Back to Multitrack Edit") {
                        #if os(iOS)
                        documentActions.continueMultitrack(saved)
                        #else
                        workspace.continueEdit(saved)
                        #endif
                    }
                        .buttonStyle(.borderedProminent)
                    if let notes = Self.emptyMixNotes(for: url, titles: titles, savedNotes: saved.log.notes),
                       !notes.topics.isEmpty {
                        Text("Topics in the attached notes").font(.headline)
                        ForEach(notes.topics) { topic in
                            Text(topic.heading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .onChange(of: titles.phase == .idle && titles.audioURL?.standardizedFileURL == url.standardizedFileURL,
                      initial: true) { _, needsPreparation in
                if needsPreparation { titles.prepare() }
            }
        } else {
            ContentUnavailableView {
                Label("No Chapters", systemImage: "list.bullet.rectangle")
            } description: {
                #if os(iOS)
                Text(Self.iPadEmptyChapterHint)
                #else
                Text("Double-click the waveform, or press ⌘N to add a chapter at the playhead.")
                #endif
            }
        }
    }

    private func footer(chapterCount: Int) -> some View {
        HStack(spacing: 0) {
            Button(action: onAdd) {
                Image(systemName: "plus").frame(width: 24, height: 20)
            }
            .help("Add a chapter at the playhead (⌘N)")
            .accessibilityLabel("Add chapter")
            .accessibilityIdentifier(EditorAccessibility.addChapter)
            Divider().frame(height: 14)
            Button {
                pendingDelete = audioFile.selectedChapter
            } label: {
                Image(systemName: "minus").frame(width: 24, height: 20)
            }
            .disabled(audioFile.selectedChapter == nil)
            .help("Delete the selected chapter")
            .accessibilityLabel("Delete chapter")

            Text(chapterCount == 1 ? "1 chapter" : "\(chapterCount) chapters")
                .padding(.leading, 12)
            Spacer()
            Text("\(audioFile.podcast.getDurationFormatted()) · \(audioFile.podcast.getFileSizeFormatted())")
                .monospacedDigit()
                .textSelection(.enabled)
                .help("Running time · file size")
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    @ViewBuilder private func rowMenu(_ ids: Set<Chapter.ID>) -> some View {
        if let chapter = chapter(for: ids.first) {
            Button("Play From Start") { onSeek(chapter) }
            Divider()
            Button("Delete Chapter…") { pendingDelete = chapter }
        }
    }

    private var selection: Binding<Chapter.ID?> {
        Binding(
            get: { audioFile.selectedChapter?.id },
            set: { id in
                #if os(iOS)
                if id != nil { onShowDetails() }
                // A tap on the selected row goes back to its start. A new selection seeks by itself.
                if let id, id == audioFile.selectedChapter?.id, let chapter = chapter(for: id) {
                    onSeek(chapter)
                    return
                }
                #endif
                audioFile.selectedChapter = chapter(for: id)
            }
        )
    }

    private func chapter(for id: Chapter.ID?) -> Chapter? {
        guard let id else { return nil }
        return audioFile.podcast.chapters.first { $0.id == id }
    }

    private func length(of chapter: Chapter, in sorted: [Chapter]) -> UInt32 {
        guard let index = sorted.firstIndex(of: chapter) else { return 0 }
        let end = index + 1 < sorted.count
            ? sorted[index + 1].startTime
            : (audioFile.podcast.durationInMillis ?? chapter.endTime)
        return end > chapter.startTime ? end - chapter.startTime : 0
    }
}

// MARK: - Chapter editing bindings

extension AudioFile {
    /// Bindings shared by the table and inspector so both mark the document edited and feed autofill.
    func titleBinding(for chapter: Chapter) -> Binding<String> {
        Binding(
            get: { chapter.title },
            set: { newValue in
                guard newValue != chapter.title else { return }
                chapter.title = newValue
                ShowAutofillStore.shared.applyToChapterIfEmpty(chapter)
                self.markAsModified()
            }
        )
    }

    func urlBinding(for chapter: Chapter) -> Binding<String> {
        Binding(
            get: { chapter.url },
            set: { newValue in
                guard newValue != chapter.url else { return }
                chapter.url = newValue
                self.markAsModified()
                self.rememberChapterIfFilled(chapter)
            }
        )
    }

    func visibleBinding(for chapter: Chapter) -> Binding<Bool> {
        Binding(
            get: { !chapter.isHidden },
            set: { newValue in
                chapter.isHidden = !newValue
                self.markAsModified()
            }
        )
    }

    func setImage(_ image: PlatformImage, for chapter: Chapter) {
        chapter.updateImage(image)
        markAsModified()
        rememberChapterIfFilled(chapter)
    }

    func addChapter(at millis: UInt32, durationMillis: UInt32) -> Chapter {
        let chapter = ChapterTimeline.insertChapter(into: &podcast.chapters, atPlayhead: millis, durationMillis: durationMillis)
        markAsModified()
        return chapter
    }

    func deleteChapter(_ chapter: Chapter) {
        ChapterTimeline.removeChapter(chapter, from: &podcast.chapters)
        markAsModified()
    }

    #if os(iOS)
    /// Checkpoint marker changes even while a touch drag is still in progress.
    @discardableResult
    func moveChapterStart(_ chapter: Chapter, to millis: UInt32, durationMillis: UInt32) -> UInt32 {
        let old = chapter.startTime
        let sorted = podcast.chapters.sorted()
        let previous = sorted.firstIndex(of: chapter).flatMap { $0 > 0 ? sorted[$0 - 1] : nil }
        let oldEnd = previous?.endTime
        let applied = ChapterTimeline.moveStart(of: chapter, to: millis, in: podcast.chapters, durationMillis: durationMillis)
        if applied != old || previous?.endTime != oldEnd { markAsModified() }
        return applied
    }
    #endif

    private func rememberChapterIfFilled(_ chapter: Chapter) {
        guard !chapter.url.isEmpty || chapter.image != nil else { return }
        ShowAutofillStore.shared.rememberChapter(title: chapter.title, url: chapter.url, image: chapter.image)
    }
}
