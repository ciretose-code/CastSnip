//
//  EditorInspector.swift
//  CastSnip
//
//  Leading inspector for the timeline editor: details for the selected chapter, and the
//  episode metadata that is usually set once per file.
//

import SwiftUI
import AutoEditKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import UniformTypeIdentifiers

struct EditorInspector: View {
    enum Pane: String, CaseIterable, Identifiable {
        case episode = "Episode"
        case chapter = "Chapter"
        var id: Self { self }
    }

    #if os(iOS)
    static let noChapterHint = "Tap a chapter in the list or on the waveform."
    #else
    static let noChapterHint = "Select a chapter in the list, or click inside a region on the waveform."
    #endif

    @Environment(AudioFile.self) private var audioFile
    @Binding var pane: Pane
    var playheadMillis: UInt32
    /// Moves a chapter's start and returns the start that was actually applied after clamping.
    var onRetime: (Chapter, UInt32) -> UInt32

    var body: some View {
        VStack(spacing: 0) {
            Picker("Inspector", selection: $pane) {
                ForEach(Pane.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            switch pane {
            case .chapter:
                if let chapter = audioFile.selectedChapter {
                    ChapterInspector(chapter: chapter, onRetime: onRetime)
                        .id(chapter.id)
                } else {
                    ContentUnavailableView(
                        "No Chapter Selected",
                        systemImage: "list.bullet.rectangle",
                        description: Text(Self.noChapterHint)
                    )
                }
            case .episode:
                EpisodeInspector()
            }
        }
    }
}

// MARK: - Chapter

private struct ChapterInspector: View {
    @Environment(AudioFile.self) private var audioFile
    @Environment(Workspace.self) private var workspace
    @Environment(ChapterArtModel.self) private var chapterArt
    @Environment(\.undoManager) private var undoManager
    let chapter: Chapter
    let onRetime: (Chapter, UInt32) -> UInt32

    private var showHours: Bool { audioFile.podcast.shouldShowHours }

    private var isLocked: Bool { ChapterTimeline.isStartLocked(chapter, in: audioFile.podcast.chapters) }

    private var artRequest: ChapterArtRequest {
        ChapterArtSection.request(for: chapter, in: audioFile, titles: workspace.chapterTitles)
    }

    private var endMillis: UInt32 {
        let sorted = audioFile.podcast.chapters.sorted()
        guard let index = sorted.firstIndex(of: chapter) else { return chapter.endTime }
        return index + 1 < sorted.count ? sorted[index + 1].startTime : (audioFile.podcast.durationInMillis ?? chapter.endTime)
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Spacer()
                    ArtworkWell(
                        image: chapter.image ?? audioFile.podcast.logo,
                        size: ArtworkWell.inspectorSize,
                        caption: nil,
                        prompt: "Select a chapter image"
                    ) { image in
                        chapterArt.clearPasteHelp(artRequest)
                        ChapterArtSection.setArt(.init(image: image, pick: nil), for: chapter, in: audioFile,
                                                 model: chapterArt, undoManager: undoManager)
                    }
                    #if os(iOS)
                    .contextMenu {
                        Button("Paste Image", systemImage: "doc.on.clipboard") {
                            Task {
                                await ChapterArtSection.pasteImage(for: chapter, in: audioFile, titles: workspace.chapterTitles,
                                                                   model: chapterArt, undoManager: undoManager)
                            }
                        }
                    }
                    #endif
                    Spacer()
                }
                .listRowBackground(Color.clear)
            }

            Section {
                InspectorPromptField(hint: "Title", text: audioFile.titleBinding(for: chapter))
                #if os(iOS)
                ChapterLinkRow(chapter: chapter, titles: workspace.chapterTitles)
                #else
                InspectorPromptField(hint: "Link", text: audioFile.urlBinding(for: chapter))
                #endif
                if chapter.validate().contains(.invalidURL) {
                    Label("Links need a scheme and host, like https://example.com", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Toggle("Show in podcast players", isOn: audioFile.visibleBinding(for: chapter))
            }

            ChapterArtSection(chapter: chapter, titles: workspace.chapterTitles)

            ChapterTitleOptionsSection(chapter: chapter, model: workspace.chapterTitles)

            Section {
                LabeledContent("Start") {
                    ChapterTimeField(chapter: chapter, showHours: showHours) { proposed in
                        onRetime(chapter, proposed)
                    }
                    .disabled(isLocked)
                }
                LabeledContent("End") {
                    Text(ID3Parser.toTrackTime(millis: endMillis, showHours: showHours, showMillis: true))
                        .monospacedDigit()
                }
                LabeledContent("Length") {
                    Text(ID3Parser.toTrackTime(millis: endMillis > chapter.startTime ? endMillis - chapter.startTime : 0, showHours: showHours, showMillis: true))
                        .monospacedDigit()
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Start-time field that commits on Return or when focus leaves, and shows the clamped result.
private struct ChapterTimeField: View {
    let chapter: Chapter
    private var millis: UInt32 { chapter.startTime }
    let showHours: Bool
    let onCommit: (UInt32) -> UInt32

    @State private var text = ""
    @State private var isInvalid = false
    @FocusState private var isFocused: Bool
    #if os(iOS)
    @Environment(AudioFile.self) private var audioFile
    @State private var editID = UUID()
    #endif

    private var editingText: Binding<String> {
        #if os(iOS)
        Binding(get: { text }, set: { value in
            guard !audioFile.isLoading, audioFile.readOnlyReason == nil,
                  audioFile.podcast.chapters.contains(where: { $0 === chapter }) else { return }
            if audioFile.pendingChapterTimeEdit?.id != editID {
                audioFile.commitPendingChapterTime()
            }
            text = value
            audioFile.pendingChapterTimeEdit = (editID, {
                guard !audioFile.isLoading, audioFile.readOnlyReason == nil,
                      audioFile.podcast.chapters.contains(where: { $0 === chapter }) else { return }
                commit(value)
            })
        })
        #else
        $text
        #endif
    }

    var body: some View {
        TextField("Start", text: editingText)
            .labelsHidden()
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
            .frame(width: 96)
            .focused($isFocused)
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(isInvalid ? Color.red : Color.clear, lineWidth: 1)
            )
            .onSubmit(commit)
            .onChange(of: isFocused) { if !isFocused { commit() } }
            .onChange(of: millis) { if !isFocused { sync(millis) } }
            .onAppear { sync(millis) }
            #if os(iOS)
            .onDisappear { audioFile.commitPendingChapterTime(for: editID) }
            #endif
            .help("Type a time like 1:23.500")
    }

    private func commit() {
        #if os(iOS)
        audioFile.commitPendingChapterTime(for: editID)
        #else
        commit(text)
        #endif
    }

    private func commit(_ value: String) {
        guard let parsed = ID3Parser.parseTrackTime(value) else {
            isInvalid = true
            return
        }
        isInvalid = false
        sync(onCommit(parsed))
    }

    private func sync(_ value: UInt32) {
        text = ID3Parser.toTrackTime(millis: value, showHours: showHours, showMillis: true)
    }
}

// MARK: - Episode

private struct EpisodeInspector: View {
    @Environment(AudioFile.self) private var audioFile
    @Environment(Workspace.self) private var workspace
    @State private var show = ShowDefaultsStore.shared
    @State private var feedCheckAttempt = 0
    @State private var checkedFeed: (key: FeedCheckKey, feed: EpisodePermalink.Feed)?

    private struct FeedCheckKey: Equatable {
        let url: URL?
        let attempt: Int
    }

    var body: some View {
        let feedText = show.feedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let checkKey = FeedCheckKey(url: EpisodePermalink.feedURL(from: feedText), attempt: feedCheckAttempt)
        Form {
            Section {
                HStack {
                    Spacer()
                    ArtworkWell(image: audioFile.podcast.logo, size: ArtworkWell.inspectorSize, caption: nil, prompt: "Select a cover art image") { image in
                        audioFile.setCoverArt(image)
                    }
                    .accessibilityLabel(EditorAccessibility.coverArt)
                    .accessibilityHint(EditorAccessibility.coverArtHint)
                    Spacer()
                }
                .listRowBackground(Color.clear)
            }

            Section {
                InspectorPromptField(hint: "Show", text: audioFile.getTitle())
                    .accessibilityIdentifier(EditorAccessibility.podcastTitle)
                    .accessibilityHint(EditorAccessibility.podcastTitleHelp)
                    .help(EditorAccessibility.podcastTitleHelp)
                InspectorPromptField(hint: "Episode", text: audioFile.getEpisode())
                    .accessibilityIdentifier(EditorAccessibility.episodeTitle)
                    .accessibilityHint(EditorAccessibility.episodeTitleHelp)
                    .help(EditorAccessibility.episodeTitleHelp)
                TitleSuggestionsView()
                InspectorPromptField(hint: "Authors", text: audioFile.getAuthors())
                    .accessibilityIdentifier(EditorAccessibility.authors)
                InspectorPromptField(hint: "Year", text: audioFile.getYear())
                    .accessibilityIdentifier(EditorAccessibility.year)
            }

            Section {
                TextField("Summary", text: audioFile.getSummary(), prompt: Text("Episode summary"), axis: .vertical)
                    .labelsHidden()
                    .lineLimit(4...12)
                SummarySuggestionsView(model: workspace.summary)
            }

            Section {
                LabeledContent("Name", value: audioFile.podcast.url?.lastPathComponent ?? "—")
                LabeledContent("Running Time") {
                    Text(audioFile.podcast.getDurationFormatted()).monospacedDigit().textSelection(.enabled)
                }
                LabeledContent("Size") {
                    Text(audioFile.podcast.getFileSizeFormatted()).textSelection(.enabled)
                }
                if !feedText.isEmpty {
                    EpisodePermalinkRow(status: permalinkStatus(for: checkKey)) { feedCheckAttempt += 1 }
                }
            }
        }
        .formStyle(.grouped)
        .task(id: checkKey) {
            guard !Task.isCancelled else { return }
            checkedFeed = nil
            guard let url = checkKey.url else { return }
            // Let changes to the feed URL settle before fetching.
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            let feed = await EpisodePermalink.fetch(from: url)
            guard !Task.isCancelled else { return }
            checkedFeed = (checkKey, feed)
        }
    }

    private func permalinkStatus(for checkKey: FeedCheckKey) -> EpisodePermalink.Status {
        guard checkKey.url != nil else { return .failed(EpisodePermalink.badFeedURLMessage) }
        guard let number = EpisodePermalink.episodeNumber(title: audioFile.podcast.episode,
                                                          fileURL: audioFile.podcast.url,
                                                          filePrefix: show.filePrefix) else { return .noNumber }
        guard let checkedFeed, checkedFeed.key == checkKey else { return .checking }
        return checkedFeed.feed.status(forEpisode: number)
    }
}

/// Shows the published episode's link or the reason it is unavailable.
private struct EpisodePermalinkRow: View {
    let status: EpisodePermalink.Status
    let onCheckAgain: () -> Void

    var body: some View {
        LabeledContent("Permalink") {
            switch status {
            case .checking:
                ProgressView().controlSize(.small)
            case .found(let link):
                HStack(spacing: 6) {
                    Text(link)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(link)
                    Button("Copy") { EpisodePermalink.copy(link) }
                        .help("Copy this episode's link from the show's feed")
                }
            default:
                VStack(alignment: .trailing, spacing: 4) {
                    Text(status.message ?? "")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Check Again", action: onCheckAgain)
                }
            }
        }
    }
}

// MARK: - Prompt fields

/// Full-width field: hint text when empty, left-aligned value when filled.
private struct InspectorPromptField: View {
    let hint: String
    @Binding var text: String

    var body: some View {
        #if os(iOS)
        // iPad: a filled-in field hides its prompt, so the name sits above it
        VStack(alignment: .leading, spacing: 2) {
            Text(hint).font(.caption).foregroundStyle(.secondary)
            field
        }
        #else
        field
        #endif
    }

    private var field: some View {
        TextField("", text: $text, prompt: Text(hint))
            .labelsHidden()
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(hint)
    }
}

#if os(iOS)
/// The chapter's link field and notes choices, refreshed as its timeline range changes.
struct ChapterLinkRow: View {
    @Environment(AudioFile.self) private var audioFile
    @Environment(\.undoManager) private var undoManager
    let chapter: Chapter
    let titles: ChapterTitlesModel

    private var ranges: [ChapterTitlesModel.ChapterRange] {
        ChapterTitlesModel.ranges(audioFile.podcast.chapters, durationMillis: audioFile.podcast.durationInMillis)
    }

    private func loadNotes() {
        titles.prepare()
        titles.matchTopics(ranges)
    }

    var body: some View {
        let groups = ranges.first { $0.id == chapter.id }.map(titles.linkGroups) ?? []
        HStack(spacing: 4) {
            InspectorPromptField(hint: "Link", text: audioFile.urlBinding(for: chapter))
            if ChapterLinkMenu.isAvailable(hasNotes: titles.notes != nil, groups: groups, current: chapter.url) {
                ChapterLinkMenu(groups: groups, current: chapter.url) {
                    audioFile.setChapterURL($0, for: chapter, undoManager: undoManager)
                }
            }
        }
        .onAppear(perform: loadNotes)
        .onChange(of: titles.phase) { loadNotes() }
        .onChange(of: titles.notes?.sha256) { loadNotes() }
        .onChange(of: ranges.map(\.start)) { loadNotes() }
    }
}

/// The links in the attached notes, to use as the chapter's link.
struct ChapterLinkMenu: View {
    let groups: [ChapterTitlesModel.LinkGroup]
    let current: String
    let choose: (String) -> Void

    static func isAvailable(hasNotes: Bool, groups: [ChapterTitlesModel.LinkGroup], current: String) -> Bool {
        hasNotes && (!groups.isEmpty || !current.isEmpty)
    }

    var body: some View {
        Menu {
            ForEach(groups) { group in
                Section(group.heading) {
                    ForEach(group.choices) { choice in
                        Button { choose(choice.url) } label: {
                            Text(choice.title)
                            Text(choice.url)
                            if choice.url == current { Image(systemName: "checkmark") }
                        }
                    }
                }
            }
            if !current.isEmpty {
                Section {
                    Button("Clear Link", systemImage: "xmark", role: .destructive) { choose("") }
                }
            }
        } label: {
            Image(systemName: "link").font(.system(size: 20)).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .borderlessMenuStyle().menuIndicator(.hidden)
        .accessibilityLabel("Choose chapter link")
    }
}
#endif

// MARK: - Artwork

/// Square image well: click to choose a file, or drop an image on it.
struct ArtworkWell: View {
    /// Shared size for episode and chapter artwork in the inspector.
    static let inspectorSize: CGFloat = 180

    let image: PlatformImage?
    let size: CGFloat
    let caption: String?
    let prompt: String
    let onChange: (PlatformImage) -> Void

    @State private var isHovering = false
    @State private var isTargeted = false

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                if let image {
                    Image(platformImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Rectangle().fill(.quaternary)
                    Image(systemName: "photo.badge.plus")
                        .font(.system(size: size / 5))
                        .foregroundStyle(.secondary)
                }
                if isHovering || isTargeted {
                    Rectangle().fill(.black.opacity(0.45))
                    Label(isTargeted ? "Drop Image" : "Choose…", systemImage: "photo")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: size, height: size)
            .clipShape(.rect(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(isTargeted ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: isTargeted ? 2 : 1)
            )
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
            .onTapGesture(perform: choose)
            .onDrop(of: [.image, .fileURL], isTargeted: $isTargeted, perform: handleDrop)
            .accessibilityAddTraits(.isButton)

            if let caption {
                Text(caption).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func choose() {
        #if os(iOS)
        PlatformFilePicker.open(types: [.image]) { urls in
            if let url = urls.first, let image = PlatformImage.contentsOf(url) { onChange(image) }
        }
        #else
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.image, .png, .jpeg]
        panel.message = prompt
        panel.begin { response in
            if response == .OK, let url = panel.url, let image = PlatformImage.contentsOf(url) {
                onChange(image)
            }
        }
        #endif
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        let type = provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
            ? UTType.image.identifier
            : UTType.fileURL.identifier
        provider.loadItem(forTypeIdentifier: type, options: nil) { item, _ in
            var image: PlatformImage?
            if let url = item as? URL {
                image = PlatformImage.contentsOf(url)
            } else if let data = item as? Data {
                image = PlatformImage(data: data) ?? URL(dataRepresentation: data, relativeTo: nil).flatMap(PlatformImage.contentsOf)
            } else if let nsImage = item as? PlatformImage {
                image = nsImage
            }
            if let image {
                DispatchQueue.main.async { onChange(image) }
            }
        }
        return true
    }
}
