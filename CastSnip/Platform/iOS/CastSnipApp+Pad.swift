//
//  CastSnipApp+Pad.swift
//  CastSnip (iPad)
//
//  The iPad side of the app shell: files arrive by Open in… / Share / the Files picker and
//  are copied into the Imported list; Save, Encode and Export Chapter Clips write into
//  Documents/Exports and offer the share sheet; work is saved when the app goes to the
//  background, and the last episode reopens after the system ends the app.
//

#if os(iOS)
import SwiftUI
import UIKit
import AVFoundation
import UniformTypeIdentifiers

/// iPad-only UI state of the app shell.
@MainActor
@Observable
final class PadAppState {
    var showSettings = false
    /// The Encode options sheet (format and tags), before encoding.
    var encodeOptions: EncodeOptions?
    /// A running job's title and progress (encode, export).
    var progressTitle: String?
    var progress: Double = 0
    var aircheckExport: AircheckExporter.FolderExport?
    /// A short note at the bottom of the window (an import, a background interruption).
    var note: String?
    /// Restoring the last episode at launch waits for (and yields to) an incoming file.
    let restoreGate = LaunchRestoreGate()
    /// A leave-dialog Save waiting on an encode.
    let saveByEncoding = SaveByEncoding()

    struct EncodeOptions: Identifiable {
        let id = UUID()
        let source: URL
        let requiresTags: Bool
        var format: EncodeFormat
        var includeTags: Bool
        var isShowFile: Bool
    }

    func show(_ note: String) {
        self.note = note
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if self.note == note { self.note = nil }
        }
    }
}

extension CastSnipApp {
    // MARK: Files in

    /// Open in… / Share from another app (Google Drive, Files, Mail): copy into Imported. An
    /// MP3 opens in the metadata editor (leaving the open episode, its edits saved); other
    /// audio shows in the Imported list, highlighted.
    func receive(_ url: URL) {
        guard url.isFileURL else { return }
        pad.restoreGate.noteIncoming()
        Task {
            do {
                let copy = try await ImportedFilesStore.shared.importFile(url)
                switch PadNavigation.incoming(copy) {
                case .openInEditor(let file):
                    ImportedFilesStore.shared.highlighted = nil
                    leaveEpisode(then: .open(file))
                case .showInImported(let file):
                    ImportedFilesStore.shared.highlighted = file
                    pad.show("Imported \(file.lastPathComponent)")
                    leaveEpisode(then: .close)
                }
            } catch is CancellationError {
                // The import was cancelled from the Imported list.
            } catch {
                ImportedFilesStore.shared.lastError = error.localizedDescription
                pad.show(error.localizedDescription)
            }
        }
    }

    /// The Episodes button: back to the start screen and the Imported list.
    func padShowEpisodes() {
        leaveEpisode(then: .close)
    }

    /// Leave the open episode, then open another file or close: edits on the app's own MP3
    /// copy are saved first (as on going to the background); others ask Save / Don't Save.
    func leaveEpisode(then action: PendingDocumentAction) {
        if workspace.multitrack != nil { workspace.closeMultitrack(confirm: false) }
        var steps = PadNavigation.leave(hasUnsavedChanges: podcastAudioFile.hasUnsavedChanges, canAutosave: canAutosave)
        while !steps.isEmpty {
            switch steps.removeFirst() {
            case .autosave: steps = PadNavigation.afterAutosave(written: autosave(), remaining: steps)
            case .ask: request(action)   // the Save / Don't Save / Cancel alert
            case .leave: perform(action)
            }
        }
    }

    /// A file picked or dropped: copy it in the background (unless it's already ours), then open it.
    func importAndOpen(_ url: URL) {
        if Self.isOwnFile(url) { request(.open(url)); return }
        Task {
            do {
                request(.open(try await ImportedFilesStore.shared.importFile(url)))
            } catch is CancellationError {
                // The import was cancelled from the Imported list.
            } catch {
                podcastAudioFile.errorMessage = error.localizedDescription
            }
        }
    }

    /// In the app's own container (Imported, Exports) or bundle: no copy needed.
    static func isOwnFile(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].standardizedFileURL.path
        return path.hasPrefix(docs + "/") || path.hasPrefix(Bundle.main.bundleURL.standardizedFileURL.path + "/")
    }

    // MARK: Lifecycle

    func sceneChanged(_ phase: ScenePhase) {
        switch phase {
        case .background:
            // iPadOS may end the app from here: keep what was typed, and where we were.
            keepUnsavedEdits()
            SessionRestore.save(url: fileURL ?? podcastAudioFile.podcast.url, playhead: SessionRestore.currentPlayhead)
        case .active:
            let restarted = BackgroundWork.shared.resumeInterrupted()
            if !restarted.isEmpty { pad.show("Picked up where you left off: \(restarted.joined(separator: ", ")).") }
        default:
            break
        }
    }

    /// Metadata edits on the app's own copy of an MP3 are written into it (as Save does).
    /// Returns false when edits are blocked from being written or the write fails.
    @discardableResult
    func autosave() -> Bool {
        guard podcastAudioFile.hasUnsavedChanges, canAutosave, let url = autosaveURL else { return true }
        guard EditDrafts.shared.canAutosave(podcastAudioFile, at: url) else { return false }
        return write(to: url, includeTags: true) { tag in
            pad.aircheckExport?.didSaveTags(tag, to: url)
        }
    }

    /// The loaded episode's own file, while the window is still on it (see `PadNavigation.autosaveTarget`).
    var autosaveURL: URL? {
        PadNavigation.autosaveTarget(window: fileURL, loaded: podcastAudioFile.podcast.url)
    }

    /// The open file is the app's own MP3 copy, so edits can be written into it without asking.
    var canAutosave: Bool {
        guard let url = autosaveURL else { return false }
        return Self.isOwnFile(url) && podcastAudioFile.canSaveInPlace(to: url)
    }

    /// After the system ended the app: reopen the last episode.
    func restoreSession() {
        guard fileURL == nil, podcastAudioFile.podcast.url == nil, workspace.multitrack == nil,
              let last = SessionRestore.load() else { return }
        SessionRestore.pendingPlayhead = last.playhead
        applyOpen(last.url)
    }

    /// Keeps a draft when the episode's edits can't be written into the audio file.
    func keepUnsavedEdits() {
        guard podcastAudioFile.hasUnsavedChanges else { return }
        if canAutosave, autosave() { return }
        if case .failed(let why) = EditDrafts.shared.keep(podcastAudioFile, window: fileURL) {
            logger.error("Unsaved edits not kept: \(why)")
            podcastAudioFile.errorMessage = "Your unsaved edits couldn't be kept in case CastSnip is closed: \(why) "
                + "Save them before switching away from CastSnip."
        }
    }

    /// Restores the current file's draft once the file has loaded.
    func padDidLoad() {
        guard let url = PadNavigation.autosaveTarget(window: fileURL, loaded: podcastAudioFile.podcast.url) else { return }
        let audioFile = podcastAudioFile
        switch EditDrafts.shared.didLoad(audioFile, from: url) {
        case .none, .applied:
            break
        case .unreadable(let why):
            let message = "Unsaved edits kept for \(url.lastPathComponent) couldn't be read (\(why)). "
                + "They are kept, and will be tried again the next time the file opens."
            audioFile.errorMessage = audioFile.errorMessage.map { $0 + "\n\n" + message } ?? message
        case .confirm:
            // A dismissed alert answers with the last choice. Apply keeps the draft.
            PlatformDialog.ask("This file changed after your unsaved edits were saved. Apply them anyway?",
                               message: "\(url.lastPathComponent): Apply puts back the title, details and chapters you typed. Discard deletes them.",
                               style: .warning,
                               choices: [.init(title: "Discard", role: .destructive), .init(title: "Apply", role: nil)]) { choice in
                EditDrafts.shared.answer(apply: choice == 1, draftFor: url, in: audioFile)
            }
        }
    }

    // MARK: Save, Save As

    /// Save writes tags into an MP3 after the long-silence check. A Save before leaving
    /// waits for a tagged MP3 if the episode needs encoding first.
    func padSave(done: ((Bool) -> Void)? = nil) {
        if let multitrack = workspace.multitrack { multitrack.saveNow(); done?(true); return }
        guard let url = fileURL ?? podcastAudioFile.podcast.url else { done?(false); return }
        guard podcastAudioFile.canSaveInPlace(to: url) else {
            showEncodeOptions(for: url, onSave: done)
            return
        }
        confirmSilence { go in
            guard go else { done?(false); return }
            let written = self.write(to: url, includeTags: true)
            done?(written)
        }
    }

    /// Save As: a tagged copy in Exports, then the share sheet.
    func padSaveAs() {
        guard let source = fileURL ?? podcastAudioFile.podcast.url else { return }
        guard AudioFile.isMP3(source) else { padEncodeOptions(); return }
        confirmSilence { go in
            guard go, let dest = try? ExportsFolder.destination(for: source.deletingPathExtension().lastPathComponent + ".mp3") else { return }
            if self.write(to: dest, includeTags: true) {
                RecentFilesStore.shared.remember(dest)
                self.fileURL = dest
                PlatformWorkspace.revealOrShare([dest])
            }
        }
    }

    /// The long-silence warning (the Mac's alert, as a SwiftUI alert).
    func confirmSilence(then go: @escaping (Bool) -> Void) {
        guard !UITestLaunchArguments().isActive else { go(true); return }   // as on the Mac
        guard let message = SilenceDetector.warningMessage(for: podcastAudioFile, settings: silenceSettings) else {
            go(true); return
        }
        PlatformDialog.confirm("Long silence detected", message: message, confirm: "Continue", style: .warning, done: go)
    }

    // MARK: Encode

    /// Encode to MP3…: the format sheet (the Mac's save-panel choices) comes first.
    func padEncodeOptions() {
        guard let source = fileURL ?? podcastAudioFile.podcast.url else { return }
        showEncodeOptions(for: source)
    }

    private func showEncodeOptions(for source: URL, onSave: ((Bool) -> Void)? = nil) {
        let show = ShowDefaultsStore.shared
        let isShow = show.isShowFile(source.lastPathComponent)
        let sourceChannels = (try? AVAudioFile(forReading: source)).map { Int($0.fileFormat.channelCount) } ?? 2
        let start = encodeBitrate.initialFormat(sourceChannels: sourceChannels, showFormat: isShow ? show.encodeFormat : nil)
        let options = PadAppState.EncodeOptions(source: source, requiresTags: onSave != nil, format: start,
                                                includeTags: onSave != nil || tagging.includeTags, isShowFile: isShow)
        if let onSave { pad.saveByEncoding.begin(options.id, done: onSave) }
        pad.encodeOptions = options
    }

    func padEncode(_ options: PadAppState.EncodeOptions) {
        guard pad.encodeOptions?.id == options.id else { return }
        let saveID = options.requiresTags ? options.id : nil
        if let saveID, !pad.saveByEncoding.encodeStarted(saveID) { return }
        pad.encodeOptions = nil
        padEncode(format: options.format, includeTags: options.includeTags, source: options.source, saveID: saveID)
    }

    /// Encodes into Exports and offers the share sheet. If the system stops the encode in
    /// the background, it starts again on return.
    func padEncode(format: EncodeFormat, includeTags: Bool, source: URL? = nil, saveID: UUID? = nil) {
        let podcast = podcastAudioFile.podcast
        guard let loaded = PadNavigation.autosaveTarget(window: fileURL, loaded: podcast.url),
              (source ?? loaded).standardizedFileURL == loaded.standardizedFileURL else {
            pad.saveByEncoding.finish(saveID, saved: false)
            return
        }
        let source = source ?? loaded
        let isShow = ShowDefaultsStore.shared.isShowFile(source.lastPathComponent)
        if !isShow { encodeBitrate.apply(format) }
        if saveID == nil { tagging.includeTags = includeTags }
        let includeTags = includeTags || saveID != nil
        confirmSilence { go in
            guard go else {
                self.pad.saveByEncoding.finish(saveID, saved: false)
                return
            }
            self.runEncode(from: source, format: format, podcast: podcast, includeTags: includeTags, saveID: saveID)
        }
    }

    private func runEncode(from source: URL, format: EncodeFormat, podcast: Podcast, includeTags: Bool, saveID: UUID?) {
        let name = source.deletingPathExtension().lastPathComponent + ".mp3"
        guard let dest = try? ExportsFolder.destination(for: name) else {
            pad.saveByEncoding.finish(saveID, saved: false)
            return
        }
        pad.progressTitle = "Encoding \(name)…"
        pad.progress = 0
        var job: BackgroundWork.Job?
        var outputWritten = false
        let work = Task { @MainActor in
            var success = false
            defer {
                pad.progressTitle = nil
                if let job { BackgroundWork.shared.end(job, success: success) }
            }
            do {
                let written = try await ExportsFolder.writeAtomically(to: dest) { temp in
                    try await PodcastEncoder.encode(from: source, to: temp, tagging: podcast, includeTags: includeTags,
                                                    bitrateKbps: format.bitrate.rawValue, channels: format.channels,
                                                    sampleRate: format.sampleRate,
                                                    progress: { value in
                                                        Task { @MainActor in
                                                            self.pad.progress = value
                                                            if let job { BackgroundWork.shared.report(job, fraction: value) }
                                                        }
                                                    })
                }
                outputWritten = true
                try await workspace.chapterTitles.carryOver(from: source, to: written)
                MixOrigin.carry(from: source, to: written)
                success = true
                EditDrafts.shared.encodeFinished(source: source, written: written, includeTags: includeTags)
                guard podcastAudioFile.podcast === podcast,
                      (fileURL ?? podcast.url)?.standardizedFileURL == source.standardizedFileURL,
                      !showDiscardAlert, pad.saveByEncoding.canOpenOutput(for: saveID) else {
                    RecentFilesStore.shared.remember(written)
                    PlatformWorkspace.revealOrShare([written])
                    pad.saveByEncoding.finish(saveID, saved: false)
                    return
                }
                workspace.summary.fileSaved(summary: podcast.summary)
                if AudioFile.isMP3(written) {
                    applyOpen(written)
                } else {
                    fileURL = written
                    await podcastAudioFile.loadPodcast(from: written)
                    RecentFilesStore.shared.remember(written)
                    if let message = EncodeCopy.aacFallbackMessage(for: written) {
                        podcastAudioFile.errorMessage = message
                    }
                    padDidLoad()
                }
                PlatformWorkspace.revealOrShare([written])
                pad.saveByEncoding.finish(saveID, written: written, includeTags: includeTags)
            } catch is CancellationError {
                // The resumed encode resolves any waiting Save after a background interruption.
            } catch {
                logger.error("Encode failed: \(error.localizedDescription)")
                podcastAudioFile.errorMessage = error.localizedDescription
                pad.saveByEncoding.finish(saveID, saved: false)
            }
        }
        // Once the file is written, its pending completion can continue when the app resumes.
        job = BackgroundWork.shared.begin("Encoding \(name)", continued: true,
                                          cancel: { if !outputWritten { work.cancel() } },
                                          resume: {
                                              guard !outputWritten else { return }
                                              self.runEncode(from: source, format: format, podcast: podcast,
                                                             includeTags: includeTags, saveID: saveID)
                                          })
    }

    // MARK: Export Chapter Clips

    func padExportAirchecks() {
        guard let source = fileURL ?? podcastAudioFile.podcast.url else { return }
        let chapters = AircheckExporter.chaptersToExport(selected: Array(podcastAudioFile.selectedChapters),
                                                         all: podcastAudioFile.podcast.chapters)
        guard !chapters.isEmpty else {
            podcastAudioFile.errorMessage = "No chapters to export. Select a chapter or give chapters a title."
            return
        }
        runAircheckExport(from: source, chapters: chapters)
    }

    /// Writes the clips into a folder in Exports and offers the share sheet.
    private func runAircheckExport(from source: URL, chapters: [Chapter]) {
        do {
            let folder = try ExportsFolder.destination(for: source.deletingPathExtension().lastPathComponent + " Clips")
            let export = try AircheckExporter.FolderExport(from: source, chapters: chapters)
            pad.aircheckExport = export
            pad.progressTitle = "Exporting chapter clips…"
            export.start(using: .shared, to: folder) { result in
                self.pad.aircheckExport = nil
                self.pad.progressTitle = nil
                switch result {
                case .success(let clips):
                    PlatformWorkspace.revealOrShare(clips)
                case .failure(let error):
                    self.logger.error("Aircheck export failed: \(error.localizedDescription)")
                    self.podcastAudioFile.errorMessage = error.localizedDescription
                }
            }
        } catch {
            pad.progressTitle = nil
            logger.error("Aircheck export could not start: \(error.localizedDescription)")
            podcastAudioFile.errorMessage = error.localizedDescription
        }
    }
}

extension SessionRestore {
    /// The editor's playhead (seconds), kept current by the editor for `save`.
    @MainActor static var currentPlayhead: Double = 0
    /// Where to put the playhead when the restored episode opens.
    @MainActor static var pendingPlayhead: Double?
}

// MARK: - Window chrome

/// The iPad window: a navigation bar with Settings, Undo and Redo around the editor, the
/// Settings and Encode sheets, job progress and short notes.
struct PadRoot<Content: View>: View {
    @Bindable var pad: PadAppState
    let silenceSettings: SilenceSettingsStore
    let encode: (PadAppState.EncodeOptions) -> Void
    /// Back to the start screen (shown while an episode is open).
    let showEpisodes: (() -> Void)?
    @ViewBuilder var content: Content
    @State private var work = BackgroundWork.shared

    var body: some View {
        NavigationStack {
            content
                .toolbar {
                    if let showEpisodes {
                        ToolbarItem(placement: .topBarLeading) {
                            Button(action: showEpisodes) {
                                Label("Episodes", systemImage: "chevron.backward")
                                    .labelStyle(.titleAndIcon)
                            }
                            .accessibilityIdentifier("episodesBack")
                        }
                    }
                    ToolbarItemGroup(placement: .topBarLeading) {
                        Button { pad.showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
                        UndoRedoButtons()
                    }
                }
                .navigationBarTitleDisplayMode(.inline)
        }
        .sheet(isPresented: $pad.showSettings) {
            PadSettingsView(silenceSettings: silenceSettings)
        }
        .sheet(item: $pad.encodeOptions) { options in
            EncodeOptionsSheet(options: options, encode: encode)
                .onDisappear { pad.saveByEncoding.optionsClosed(options.id) }
        }
        .overlay {
            if let title = pad.progressTitle {
                ZStack {
                    Color.black.opacity(0.15).ignoresSafeArea()
                    VStack(spacing: 12) {
                        Text(title).font(.headline)
                        ProgressView(value: pad.progress).frame(width: 260)
                        Text(BackgroundWork.slowerNote).font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).frame(width: 300)
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityIdentifier(EditorAccessibility.encoding)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let note = pad.note {
                Text(note)
                    .font(.callout)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.default, value: pad.note)
    }
}

/// Visible Undo and Redo (iPad has no Edit menu without a keyboard, and the three-finger
/// gesture is easy to miss).
struct UndoRedoButtons: View {
    @Environment(\.undoManager) private var undoManager
    @State private var canUndo = false
    @State private var canRedo = false

    var body: some View {
        Group {
            Button { undoManager?.undo(); refresh() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                .disabled(!canUndo)
                .help(undoManager?.undoMenuItemTitle ?? "Undo")
            Button { undoManager?.redo(); refresh() } label: { Label("Redo", systemImage: "arrow.uturn.forward") }
                .disabled(!canRedo)
                .help(undoManager?.redoMenuItemTitle ?? "Redo")
        }
        .onAppear(perform: refresh)
        // not NSUndoManagerCheckpoint: reading canUndo posts one, which would loop
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidUndoChange)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidRedoChange)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidCloseUndoGroup)) { _ in refresh() }
    }

    private func refresh() {
        canUndo = undoManager?.canUndo ?? false
        canRedo = undoManager?.canRedo ?? false
    }
}

/// Settings as a sheet: the Mac's Settings tabs (no update checks on iPad).
struct PadSettingsView: View {
    let silenceSettings: SilenceSettingsStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            TabView {
                SilenceSettingsView(store: silenceSettings)
                    .tabItem { Label("Silence", systemImage: "speaker.slash") }
                ShowDefaultsView()
                    .tabItem { Label("Show", systemImage: "mic") }
                AutoEditSettingsView()
                    .tabItem { Label("Auto Edit", systemImage: "waveform.badge.magnifyingglass") }
                ChapterArtSettingsView()
                    .tabItem { Label("Chapter Art", systemImage: "photo.on.rectangle") }
                ImportedFilesSettingsView()
                    .tabItem { Label("Storage", systemImage: "internaldrive") }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

/// Encode to MP3: the Mac save panel's choices (bitrate, channels, sample rate, ID3 tags).
struct EncodeOptionsSheet: View {
    @State var options: PadAppState.EncodeOptions
    let encode: (PadAppState.EncodeOptions) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Bitrate", selection: $options.format.bitrate) {
                        ForEach(EncodeBitrate.allCases) { Text($0.menuTitle).tag($0) }
                    }
                    Picker("Channels", selection: $options.format.channels) {
                        ForEach(EncodeChannels.allCases) { Text($0.menuTitle).tag($0) }
                    }
                    Picker("Sample rate", selection: $options.format.sampleRate) {
                        ForEach(EncodeSampleRate.allCases) { Text($0.menuTitle).tag($0) }
                    }
                } footer: {
                    Text(options.isShowFile ? "This show's format (Settings › Show)." : "Constant bitrate MP3 via in-process LAME.")
                }
                Section {
                    Toggle(ID3TaggingStore.checkboxTitle, isOn: $options.includeTags)
                        .disabled(options.requiresTags)
                } footer: {
                    let tagsHelp = options.requiresTags ? "ID3 tags keep your chapter and metadata edits in the MP3"
                        : ID3TaggingStore.checkboxHelp
                    Text(tagsHelp + ". The MP3 is saved in Files › On My iPad › CastSnip › Exports.")
                }
            }
            .navigationTitle("Encode \(options.source.lastPathComponent)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Encode") { encode(options) }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
#endif
