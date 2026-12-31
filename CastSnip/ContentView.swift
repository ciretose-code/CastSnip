//
//  ContentView.swift
//  CastSnip
//
//  Created by Eric Wuehler on 4/19/24.
//

import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import QuartzCore
import AutoEditKit

struct ContentView: View {
    @Environment(AudioFile.self) var podcastAudioFile
    @Environment(\.openPodcast) private var openPodcast
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.documentActions) private var documentActions
    #endif
    @Environment(Workspace.self) private var workspace
    var documentURL: URL?

    init(documentURL: URL? = nil) {
        self.documentURL = documentURL
    }

    @State private var isDraggingAudio = false
    @State private var showInspector = true
    @State private var inspectorPane: EditorInspector.Pane = .episode
    /// Leading inspector column width; persisted by `InspectorWidthStore`.
    @State private var inspectorWidth = InspectorWidthStore.load()
    @State private var inspectorDragStartWidth: Double?
    @StateObject private var player = AudioPlayerManager()
    
    private let minViewportDuration: TimeInterval = 10   // initial window before a file loads
    @State private var viewportDuration: TimeInterval = 10
    @State private var viewportStart: TimeInterval = 0
    @State private var viewportOptions: [TimeInterval] = []
    @State private var suppressViewportUpdateAfterWaveformSeek = false
    /// Set when a selection change comes from the waveform, which already positioned the playhead.
    @State private var suppressSeekOnNextSelection = false
    /// A waveform tap selects a chapter but leaves the Episode pane open.
    @State private var keepsPaneOnNextSelection = false

    /// Set to true to snap the viewport immediately on the next `updateViewport()` call.
    @State private var shouldSnapViewport = true

    /// Throttled playhead for chapter list / toolbar labels (waveform uses `player.currentTime`).
    @State private var transportPlayheadMillis: UInt32 = 0
    @State private var lastTransportPublishAt: TimeInterval = 0

    /// Precise playhead for edit actions (add chapter, set start).
    private var actionPlayheadMillis: UInt32 { UInt32(max(player.currentTime, 0) * 1000) }

    private var durationMillis: UInt32 {
        podcastAudioFile.podcast.durationInMillis ?? UInt32(player.duration * 1000)
    }

    #if os(macOS)
    @Environment(\.hostWindowWidth) private var hostWindowWidth
    #endif

    var body: some View {
        if let multitrack = workspace.multitrack {
            #if os(macOS)
            MultitrackEditorView(model: multitrack,
                                 windowWidth: hostWindowWidth(),
                                 openInEditor: { url, previous in openMix(url, previousSidecar: previous) },
                                 close: { workspace.closeMultitrack() })
            #elseif os(iOS)
            MultitrackEditorView(model: multitrack, windowWidth: 0,
                                 openInEditor: { url, previous in openMix(url, previousSidecar: previous) },
                                 close: { workspace.closeMultitrack(confirm: false) },
                                 checkpointEpisode: { podcastAudioFile.checkpointEditsNow?() })
            .onChange(of: multitrack.player.map(ObjectIdentifier.init), initial: true) {
                workspace.observePlayback(of: multitrack)
            }
            #endif
        } else if podcastAudioFile.isLoading {
            VStack {
                ProgressView("Loading podcast...")
                    .progressViewStyle(.circular)
                    .controlSize(.large)
                    .padding()
                Text("Parsing ID3 tags and chapters...")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if podcastAudioFile.podcast.url == nil {
            StartView()
        } else if let reason = podcastAudioFile.readOnlyReason {
            readOnlyNotice(reason)
                // The player's controls are hidden here, so the previous file must not keep playing.
                // The playhead to restore is consumed when the editor appears.
                .onAppear { player.load(url: nil) }
        } else {
            editor
        }
    }

    /// The chapter title options follow the open file (read when first shown).
    private func openChapterTitles() {
        let p = podcastAudioFile.podcast
        workspace.chapterTitles.open(url: p.url, duration: Double(p.durationInSeconds ?? 0), document: ObjectIdentifier(p))
    }

    private var editor: some View {
        // Inspector on the trailing side, like the multitrack editor's edit list.
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                timelinePane
                chapterListDivider
                Self.chapterList(playheadMillis: transportPlayheadMillis,
                                 inspectorPane: $inspectorPane, keepsPaneOnNextSelection: $keepsPaneOnNextSelection,
                                 onAdd: { addChapter(atMillis: actionPlayheadMillis) },
                                 onSeek: { chapter in seekToChapter(chapter) })
                .frame(maxHeight: .infinity)
            }

            #if os(macOS)
            if showInspector {
                inspectorWidthDivider
                inspector
                .frame(width: inspectorWidth)
                .frame(maxHeight: .infinity)
            }
            #endif
        }
        #if os(iOS)
        // A trailing column in regular width; a sheet in compact width (Split View, Slide Over).
        .inspector(isPresented: $showInspector) {
            inspector
                .playgroundInspectorSheetHost()
                .sheetHosts(isActive: sizeClass == .compact)
                .inspectorColumnWidth(min: 300, ideal: InspectorWidthStore.defaultWidth, max: 520)
        }
        .task { await DeviceFeatures.shared.refreshIfNeeded() }
        #endif
        .toolbar { toolbarContent }
        .focusedSceneValue(\.editorCommands, editorCommands)
        .onAppear {
            openChapterTitles()
            Self.loadPlayer(player, url: podcastAudioFile.podcast.url, audioFile: podcastAudioFile)
            viewportStart = 0
            shouldSnapViewport = true
            refreshViewportOptions()
            clampViewportDuration()
            updateViewport()
            publishTransportIfNeeded(time: player.currentTime)
        }
        .onDisappear {
            workspace.chapterTitles.cancelNotesAttachment()
            workspace.chapterTitles.cancelTitleRequests()
        }
        .onChange(of: ChapterTitlesModel.ranges(podcastAudioFile.podcast.chapters,
                                                durationMillis: podcastAudioFile.podcast.durationInMillis), initial: true) { _, ranges in
            workspace.chapterTitles.updateRanges(ranges)
        }
        .onChange(of: ObjectIdentifier(podcastAudioFile.podcast)) { openChapterTitles() }
        .onChange(of: podcastAudioFile.podcast.url) { _, newValue in
            openChapterTitles()
            Self.loadPlayer(player, url: newValue, audioFile: podcastAudioFile)
            viewportStart = 0
            shouldSnapViewport = true
            refreshViewportOptions()
            clampViewportDuration()
            updateViewport()
            publishTransportIfNeeded(time: player.currentTime)
        }
        .onChange(of: player.duration) { _, _ in
            refreshViewportOptions()
            clampViewportDuration()
            shouldSnapViewport = true
            updateViewport()
        }
        .onChange(of: player.currentTime) { _, newTime in
            updateViewport()
            publishTransportIfNeeded(time: newTime)
        }
        .onChange(of: player.isPlaying) { _, playing in
            if playing {
                // Same as the editor: no re-center on play; the window pages only
                // when the playhead is outside it (see `ViewportMath.pagedStart`).
                updateViewport()
            }
            publishTransportIfNeeded(time: player.currentTime)
        }
        .onChange(of: podcastAudioFile.selectedChapter) { _, selected in
            guard let selected else { return }
            Self.chapterSelectionChanged(selected, inspectorPane: $inspectorPane,
                                         keepsPaneOnNextSelection: $keepsPaneOnNextSelection,
                                         suppressSeekOnNextSelection: $suppressSeekOnNextSelection,
                                         onSeek: seekToChapter)
        }
        .onDrop(of: [.mp3, .wav, .aiff, .mpeg4Audio, .audio], isTargeted: $isDraggingAudio) { providers in
            handleAudioDrop(providers: providers)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Color.accentColor, lineWidth: 3)
                .opacity(isDraggingAudio ? 0.7 : 0)
                .allowsHitTesting(false)
        )
        .alert("Carried Over from the Previous Mix", isPresented: OptionalAlert.isPresented(Bindable(podcastAudioFile).carryOverNote)) {
            Button("OK") { podcastAudioFile.carryOverNote = nil }
        } message: {
            Text(podcastAudioFile.carryOverNote ?? "")
        }
        .alert("Error Loading Podcast", isPresented: OptionalAlert.isPresented(Bindable(podcastAudioFile).errorMessage)) {
            Button("OK") {
                podcastAudioFile.errorMessage = nil
            }
        } message: {
            Text(podcastAudioFile.errorMessage ?? "")
        }
    }

    /// Shown in place of the editor while the episode can't be edited.
    private func readOnlyNotice(_ reason: String) -> some View {
        ContentUnavailableView {
            Label(podcastAudioFile.podcast.url?.lastPathComponent ?? "", systemImage: "lock")
        } description: {
            Text(reason)
        }
        .alert("Error Loading Podcast", isPresented: OptionalAlert.isPresented(Bindable(podcastAudioFile).errorMessage)) {
            Button("OK") { podcastAudioFile.errorMessage = nil }
        } message: {
            Text(podcastAudioFile.errorMessage ?? "")
        }
    }

    static func chapterList(playheadMillis: UInt32, inspectorPane: Binding<EditorInspector.Pane>,
                            keepsPaneOnNextSelection: Binding<Bool>, onAdd: @escaping () -> Void,
                            onSeek: @escaping (Chapter) -> Void) -> ChapterListView {
        ChapterListView(playheadMillis: playheadMillis, onAdd: onAdd, onSeek: onSeek, onShowDetails: {
            keepsPaneOnNextSelection.wrappedValue = false
            inspectorPane.wrappedValue = .chapter
        })
    }

    static func chapterSelectionChanged(_ chapter: Chapter, inspectorPane: Binding<EditorInspector.Pane>,
                                        keepsPaneOnNextSelection: Binding<Bool>, suppressSeekOnNextSelection: Binding<Bool>,
                                        onSeek: (Chapter) -> Void) {
        if keepsPaneOnNextSelection.wrappedValue {
            keepsPaneOnNextSelection.wrappedValue = false
        } else {
            inspectorPane.wrappedValue = .chapter
        }
        if suppressSeekOnNextSelection.wrappedValue {
            suppressSeekOnNextSelection.wrappedValue = false
        } else {
            onSeek(chapter)
        }
    }

    private var inspector: some View {
        EditorInspector(pane: $inspectorPane, playheadMillis: transportPlayheadMillis) { chapter, proposed in
            #if os(iOS)
            return podcastAudioFile.moveChapterStart(chapter, to: proposed, durationMillis: durationMillis)
            #else
            let applied = ChapterTimeline.moveStart(of: chapter, to: proposed, in: podcastAudioFile.podcast.chapters, durationMillis: durationMillis)
            podcastAudioFile.markAsModified()
            return applied
            #endif
        }
    }

    // MARK: - Timeline

    private var timelinePane: some View {
        let chapters = podcastAudioFile.podcast.chapters
        let current = ChapterTimeline.chapter(at: transportPlayheadMillis, in: chapters)

        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                if let current {
                    Circle()
                        .fill(WaveformView.chapterColor(at: chapters.sorted().firstIndex(of: current) ?? 0))
                        .frame(width: 8, height: 8)
                    Text(current.title.isEmpty ? Chapter.DEFAULT_TITLE : current.title)
                        .font(.headline)
                        .lineLimit(1)
                } else {
                    Text("No chapters yet").foregroundStyle(.secondary)
                }
                if let loadError = player.loadError {
                    Label(loadError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                zoomControls
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            WaveformView(
                audioFile: podcastAudioFile.podcast.file,
                viewportStart: viewportStart,
                viewportDuration: viewportDuration,
                currentTime: player.currentTime,
                isPlaying: player.isPlaying,
                followsPlayhead: player.isPlaying,
                markers: WaveformView.makeMarkers(from: chapters, selectedID: podcastAudioFile.selectedChapter?.id),
                onSeek: { time in
                    player.seek(to: time)
                    // Keep the current viewport fixed for this seek.
                    suppressViewportUpdateAfterWaveformSeek = true
                    shouldSnapViewport = false
                },
                onViewportPan: { deltaSeconds in
                    let duration = player.duration
                    guard duration > 0 else { return }
                    viewportStart = ViewportMath.clampViewportStart(
                        viewportStart + deltaSeconds,
                        audioDuration: duration,
                        viewportDuration: viewportDuration
                    )
                    shouldSnapViewport = false
                }
            )
            .onMarkerMove { id, time in
                guard let chapter = chapters.first(where: { $0.id == id }) else { return }
                #if os(iOS)
                podcastAudioFile.moveChapterStart(chapter, to: UInt32(max(time, 0) * 1000), durationMillis: durationMillis)
                #else
                ChapterTimeline.moveStart(of: chapter, to: UInt32(max(time, 0) * 1000), in: chapters, durationMillis: durationMillis)
                #endif
            }
            .onMarkerMoveEnded { id in
                guard let chapter = chapters.first(where: { $0.id == id }) else { return }
                #if os(macOS)
                podcastAudioFile.markAsModified()
                #endif
                // Park the playhead on the new boundary so it can be auditioned right away.
                suppressViewportUpdateAfterWaveformSeek = true
                player.seek(to: TimeInterval(chapter.startTime) / 1000)
                if podcastAudioFile.selectedChapter != chapter {
                    suppressSeekOnNextSelection = true
                    podcastAudioFile.selectedChapter = chapter
                }
            }
            .onAddChapter { time in
                addChapter(atMillis: UInt32(max(time, 0) * 1000))
            }
            #if os(iOS)
            .onTap { time in
                Self.selectChapterFromWaveform(at: time, audioFile: podcastAudioFile,
                                               suppressSeekOnNextSelection: $suppressSeekOnNextSelection,
                                               keepsPaneOnNextSelection: $keepsPaneOnNextSelection)
            }
            #endif
            .onOverviewSeek { time in
                // Like the editor's overview strip: move the window, don't seek.
                let duration = player.duration
                guard duration > 0 else { return }
                viewportStart = ViewportMath.centeredStart(
                    on: time, audioDuration: duration, viewportDuration: viewportDuration
                )
                shouldSnapViewport = false
            }
            .onZoom { factor, anchor in
                zoom(by: factor, around: anchor)
            }
            .background(Color(platformColor: .platformTextBackground).opacity(0.4))

            transportBar
        }
    }

    #if os(iOS)
    static func selectChapterFromWaveform(at time: TimeInterval, audioFile: AudioFile,
                                          suppressSeekOnNextSelection: Binding<Bool>, keepsPaneOnNextSelection: Binding<Bool>) {
        guard let chapter = ChapterTimeline.chapter(at: UInt32(max(time, 0) * 1000), in: audioFile.podcast.chapters),
              chapter.id != audioFile.selectedChapter?.id else { return }
        suppressSeekOnNextSelection.wrappedValue = true
        keepsPaneOnNextSelection.wrappedValue = true
        audioFile.selectedChapter = chapter
    }
    #endif

    /// Draggable divider between the leading inspector and the editor. Double-click resets it.
    private var inspectorWidthDivider: some View {
        Divider()
            .frame(maxHeight: .infinity)
            .padding(.horizontal, 3)
            .contentShape(Rectangle())
            .padding(.horizontal, -3)
            .zIndex(1)
            #if os(macOS)
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            #endif
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = inspectorDragStartWidth ?? inspectorWidth
                        inspectorDragStartWidth = start
                        inspectorWidth = InspectorWidthStore.clamp(start - value.translation.width)   // panel is on the right
                    }
                    .onEnded { _ in
                        inspectorDragStartWidth = nil
                        InspectorWidthStore.save(inspectorWidth)
                    }
            )
            .onTapGesture(count: 2) {
                inspectorWidth = InspectorWidthStore.defaultWidth
                InspectorWidthStore.save(inspectorWidth)
            }
            .help("Drag to resize · double-click to reset")
            .accessibilityHidden(true)
    }

    /// Hairline between the transport bar and the chapter list.
    private var chapterListDivider: some View {
        Divider()
    }

    /// Jump-to presets: the matching one is selected; off-preset (after a pinch) none is.
    private var selectedPreset: Binding<Int?> {
        Binding(
            get: { ViewportMath.matchingPresetIndex(of: viewportDuration, in: viewportOptions) },
            set: { index in
                guard let index, viewportOptions.indices.contains(index) else { return }
                applyPreset(viewportOptions[index])
            }
        )
    }

    private var zoomControls: some View {
        Picker(EditorAccessibility.viewport, selection: selectedPreset) {
            ForEach(Array(viewportOptions.enumerated()), id: \.offset) { index, duration in
                Text("\(Int(duration))s").tag(Optional(index))
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .disabled(viewportOptions.isEmpty)
        .help("Waveform zoom window")
        .accessibilityLabel(EditorAccessibility.viewport)
    }

    // MARK: - Transport

    private var transportBar: some View {
        HStack(spacing: 14) {
            Button { player.jumpBackward(10) } label: {
                Label(EditorAccessibility.back10, systemImage: "gobackward.10")
            }
            .disabled(player.duration <= 0)
            .accessibilityIdentifier(EditorAccessibility.back10)

            Button { player.togglePlayPause() } label: {
                Label(
                    player.isPlaying ? EditorAccessibility.pause : EditorAccessibility.play,
                    systemImage: player.isPlaying ? "pause.fill" : "play.fill"
                )
            }
            .disabled(player.duration <= 0)
            .keyboardShortcut(.space, modifiers: [])
            .help(player.loadError ?? (player.isPlaying ? EditorAccessibility.pause : EditorAccessibility.play))
            .accessibilityIdentifier(EditorAccessibility.playPause)

            Button { player.jumpForward(10) } label: {
                Label(EditorAccessibility.forward10, systemImage: "goforward.10")
            }
            .disabled(player.duration <= 0)
            .accessibilityIdentifier(EditorAccessibility.forward10)

            Text("\(ID3Parser.toTrackTime(millis: transportPlayheadMillis, showHours: podcastAudioFile.podcast.shouldShowHours, showMillis: true)) / \(ID3Parser.toTrackTime(millis: durationMillis, showHours: podcastAudioFile.podcast.shouldShowHours, showMillis: true))")
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize()
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if let url = podcastAudioFile.podcast.url, let saved = workspace.savedEdit(forFile: url) {
            ToolbarItem(placement: .navigation) {
                Button {
                    #if os(iOS)
                    documentActions.backToMultitrack(saved)
                    #else
                    workspace.backToEdit(saved, audioFile: podcastAudioFile, file: documentURL)
                    #endif
                } label: {
                    Label("Back to Multitrack Edit", systemImage: "slider.horizontal.below.rectangle")
                }
                .help("Back to the multitrack edit that made this file (\(saved.title)). This file stays open: "
                      + "close the edit to come back, or Mix & Finish again — what you typed here carries over to the new mix.")
            }
        }
        #if os(iOS)
        ToolbarItem(placement: .primaryAction) {
            PadShareButton(action: documentActions.share)
        }
        #endif
        ToolbarItem(placement: .primaryAction) {
            Button { showInspector.toggle() } label: {
                Label("Inspector", systemImage: "sidebar.trailing")
            }
            .help(showInspector ? "Hide inspector (⌥⌘I)" : "Show inspector (⌥⌘I)")
        }
    }

    /// Mix & Finish: open the new mix, carrying over what was typed on the previous mix of the
    /// same edit (open here now, as the mix or its MP3).
    private func openMix(_ url: URL, previousSidecar: ChapterSidecar?) {
        Self.openMix(url, previousSidecar: previousSidecar, workspace: workspace,
                     podcastAudioFile: podcastAudioFile, openPodcast: openPodcast)
    }

    /// On iPad, when no episode of the edit is open, the draft last kept for another of its mixes is used.
    @discardableResult
    static func openMix(_ url: URL, previousSidecar: ChapterSidecar?, workspace: Workspace,
                        podcastAudioFile: AudioFile, drafts: EditDrafts? = nil, openPodcast: @escaping (URL) -> Void,
                        notice: @escaping @MainActor (String, String) -> Void = { PlatformDialog.inform($0, message: $1) }) -> Task<Void, Never>? {
        let review = workspace.multitrack?.reviewFileName
        let open: URL? = podcastAudioFile.podcast.url.flatMap { file in
            guard review != nil,
                  file.standardizedFileURL == url.standardizedFileURL || MixOrigin.review(for: file) == review else { return nil }
            return file
        }
        #if os(iOS)
        if open == nil, let model = workspace.multitrack, let review {
            guard !model.isBusy else { return nil }
            let status = model.status
            // Keep the edit visible while reading the earlier draft. A close or a different edit
            // can supersede this open before the read finishes.
            let reading = MultitrackEditorModel.Status.busy("Reading earlier metadata…")
            model.status = reading
            return Task { @MainActor in
                guard workspace.multitrack === model, !model.isClosed else { return }
                let result: Result<MixMetadataSnapshot?, Error>
                do {
                    result = .success(try await RemixCarryOver.keptDraftSnapshot(for: url, review: review,
                                                                              drafts: drafts ?? .shared, defaults: workspace.defaults))
                } catch {
                    result = .failure(error)
                }
                guard workspace.multitrack === model, !model.isClosed, model.status == reading else { return }
                model.status = status
                guard !Task.isCancelled else { return }
                workspace.closeMultitrack(confirm: false)
                guard workspace.multitrack == nil else { return }
                switch result {
                case .success(let snapshot):
                    if let snapshot { RemixCarryOver.put(snapshot, for: url) }
                case .failure(let error):
                    notice("Earlier metadata couldn’t be carried over",
                           "Metadata kept with an earlier mix of this edit couldn’t be read "
                               + "(\(error.localizedDescription)). The new mix opens without it. "
                               + "The earlier mix and its metadata were left as they are.")
                }
                openPodcast(url)
            }
        }
        workspace.closeMultitrack(confirm: false)
        guard workspace.multitrack == nil else { return nil }
        #endif
        if let open {
            let loaded = podcastAudioFile.loadedChapterBaseline
            let sourceSidecar = loaded?.sidecar
                ?? (AudioFile.isMP3(open) ? MixOrigin.chapterSidecar(for: open, defaults: workspace.defaults) : nil)
                ?? previousSidecar
            let returned = loaded ?? sourceSidecar.flatMap {
                MixOrigin.baseline(for: open, sidecar: $0, defaults: workspace.defaults)
            }
            RemixCarryOver.put(MixMetadataSnapshot(podcast: podcastAudioFile.podcast, previousSidecar: sourceSidecar,
                                                   returnedBaseline: returned), for: url)
            #if os(macOS)
            // The metadata carries over to the new mix.
            podcastAudioFile.checkpointEditsNow?()
            podcastAudioFile.hasUnsavedChanges = false
            #endif
        }
        #if os(macOS)
        workspace.closeMultitrack(confirm: false)
        #endif
        openPodcast(url)
        return nil
    }

    // MARK: - Actions

    private var editorCommands: EditorCommands {
        let chapters = podcastAudioFile.podcast.chapters
        var setStart: (() -> Void)?
        if let selected = podcastAudioFile.selectedChapter, !ChapterTimeline.isStartLocked(selected, in: chapters) {
            setStart = {
                #if os(iOS)
                podcastAudioFile.moveChapterStart(selected, to: actionPlayheadMillis, durationMillis: durationMillis)
                #else
                ChapterTimeline.moveStart(of: selected, to: actionPlayheadMillis, in: chapters, durationMillis: durationMillis)
                podcastAudioFile.markAsModified()
                #endif
            }
        }
        return EditorCommands(
            addChapter: { addChapter(atMillis: actionPlayheadMillis) },
            setStartToPlayhead: setStart,
            zoomIn: player.duration > 0 ? { zoom(by: 2) } : nil,
            zoomOut: player.duration > 0 ? { zoom(by: 0.5) } : nil,
            zoomToFit: player.duration > 0 ? { zoomToFit() } : nil,
            isInspectorShown: showInspector,
            toggleInspector: { showInspector.toggle() }
        )
    }

    private func addChapter(atMillis millis: UInt32) {
        let added = podcastAudioFile.addChapter(at: millis, durationMillis: durationMillis)
        suppressViewportUpdateAfterWaveformSeek = true
        player.seek(to: TimeInterval(added.startTime) / 1000)
        suppressSeekOnNextSelection = true
        podcastAudioFile.selectedChapter = added
    }

    private func seekToChapter(_ chapter: Chapter) {
        let time = TimeInterval(chapter.startTime) / 1000.0
        player.seek(to: time)

        // Center the selected chapter in the viewport when possible.
        let duration = player.duration
        if duration > 0 {
            viewportStart = ViewportMath.viewportStart(
                currentTime: time,
                duration: duration,
                viewportDuration: viewportDuration
            )
        } else {
            viewportStart = 0
        }

        shouldSnapViewport = false
        updateViewport()
    }

    /// Continuous zoom, same math as the multitrack editor. Anchors on the time under the
    /// cursor, or the playhead. Never snaps the window to the playhead.
    private func zoom(by factor: Double, around anchor: TimeInterval? = nil) {
        let duration = player.duration
        guard duration > 0, factor.isFinite, factor > 0 else { return }
        let z = ViewportMath.zoomed(
            start: viewportStart,
            duration: viewportDuration,
            factor: factor,
            anchor: anchor ?? player.currentTime,
            audioDuration: duration
        )
        viewportDuration = z.duration
        viewportStart = ViewportMath.clampViewportStart(
            z.start, audioDuration: duration, viewportDuration: z.duration
        )
    }

    private func zoomToFit() {
        let duration = player.duration
        guard duration > 0 else { return }
        let f = ViewportMath.fitted(audioDuration: duration)
        viewportStart = f.start
        viewportDuration = f.duration
    }

    /// A preset tap: set that duration and snap/center on the playhead.
    private func applyPreset(_ duration: TimeInterval) {
        viewportDuration = min(duration, player.duration)
        shouldSnapViewport = true
        updateViewport()
    }

    private func handleAudioDrop(providers: [NSItemProvider]) -> Bool {
        #if os(iOS)
        PadDrop.receiveAudio(Array(providers.prefix(1)), into: .shared) { url in
            openPodcast(url)
        } failed: {
            podcastAudioFile.errorMessage = $0
        }
        return !providers.isEmpty
        #else
        guard let provider = providers.first else { return false }
        let types = ["public.mp3", "public.wav", "public.aiff-audio", "public.mpeg-4-audio", "public.audio"]
        guard let type = types.first(where: { provider.hasItemConformingToTypeIdentifier($0) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: type, options: nil) { item, _ in
            let url = item as? URL
            if let url {
                DispatchQueue.main.async {
                    openPodcast(url)
                }
            }
        }
        return true
        #endif
    }

    

    private func refreshViewportOptions() {
        let duration = player.duration
        guard duration > 0 else {
            viewportOptions = []
            return
        }

        let baseOptions: [TimeInterval] = [10, 20, 30, 45, 60, 90]
        viewportOptions = baseOptions.filter { $0 <= duration + 0.0001 }

        // New file: open on the preset closest to the current window.
        if let closest = viewportOptions.min(by: {
            abs($0 - viewportDuration) < abs($1 - viewportDuration)
        }) {
            applyPreset(closest)
        }
    }

    private func clampViewportDuration() {
        let duration = player.duration
        if duration <= 0 {
            viewportDuration = minViewportDuration
            return
        }

        let maxViewport = max(1, duration)
        viewportDuration = min(max(viewportDuration, ViewportMath.minZoomDuration), maxViewport)
    }

    private func updateViewport() {
        if suppressViewportUpdateAfterWaveformSeek {
            suppressViewportUpdateAfterWaveformSeek = false
            return
        }
        let duration = player.duration
        guard duration > 0 else {
            viewportStart = 0
            return
        }

        let snap = shouldSnapViewport
        viewportStart = ViewportMath.followedStart(
            currentStart: viewportStart,
            currentTime: player.currentTime,
            duration: duration,
            viewportDuration: viewportDuration,
            isPlaying: player.isPlaying,
            snap: snap
        )
        if snap {
            shouldSnapViewport = false
        }
    }

    static func loadPlayer(_ player: AudioPlayerManager, url: URL?, audioFile: AudioFile) {
        #if os(iOS)
        // A seek is recorded before returning, even if the view has not published its new time yet.
        player.didSeek = { [weak audioFile] url, seconds in
            guard let audioFile, audioFile.podcast.url == url else { return }
            audioFile.sessionPlayhead.update(for: url, seconds: seconds)
        }
        #endif
        player.load(url: url)
        #if os(iOS)
        if let url, let position = audioFile.sessionPlayhead.consume(for: url, duration: player.duration) {
            player.seek(to: position)
        }
        #endif
    }

    private func publishTransportIfNeeded(time: TimeInterval) {
        let now = CACurrentMediaTime()
        guard ViewportMath.shouldPublishTransport(
            now: now,
            lastPublishedAt: lastTransportPublishAt,
            isPlaying: player.isPlaying
        ) else {
            return
        }
        lastTransportPublishAt = now
        transportPlayheadMillis = UInt32(max(time, 0) * 1000)
        #if os(iOS)
        if let url = player.url, url == podcastAudioFile.podcast.url {
            podcastAudioFile.sessionPlayhead.update(for: url, seconds: time)
        }
        #endif
    }
}


#Preview("Load Sample Intro") {
    struct ContentTestView: View {
        let audioModel = AudioFile()
        var body: some View {
            ContentView().environment(audioModel)
                .task {
                    await audioModel.loadPodcast(from: Bundle.main.url(forResource:"intro", withExtension: "mp3")!)
                }
        }
    }
    return ContentTestView()
        .frame(width: 900, height: 600)
}

#Preview("Load Null") {
    struct ContentTestView: View {
        let audioModel = AudioFile()
        var body: some View {
            ContentView().environment(audioModel)
        }
    }
    return ContentTestView()
}

private extension Array {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
