//
//  CastSnipApp.swift
//  CastSnip
//
//  Created by Eric Wuehler on 4/19/24.
//

import SwiftUI
import AVFoundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import UniformTypeIdentifiers
import OSLog

/// Open request for the editor. `reloadID` increments even when `fileURL` is unchanged
/// so reopening the current file loads it from disk again.
struct DocumentOpenState: Equatable {
    var fileURL: URL?
    var reloadID: Int = 0

    mutating func open(_ url: URL) {
        fileURL = url
        reloadID += 1
    }
}

/// Loading the file the window is on. Opens can overlap and their loads finish in any order,
/// so after each load this checks that what is loaded is what the window wants, and loads
/// again until it is. Whichever load finishes last therefore ends on the newest open.
enum DocumentLoad {
    @MainActor
    static func settle(_ first: URL, wanted: () -> URL?, loaded: () -> URL?, load: (URL) async -> Void) async {
        var target = first
        while true {
            await load(target)
            // done when the window wants this file, or wants nothing, or already shows what it wants;
            // a file that fails to load is not tried twice in a row
            guard let now = wanted(), now != target, loaded() != now else { return }
            target = now
        }
    }

    @MainActor
    static func loadEpisode(_ url: URL, wanted: () -> URL?, in audioFile: AudioFile,
                            drafts: EditDrafts, dialogs: DialogCenter) async {
        await settle(url, wanted: wanted, loaded: { audioFile.podcast.url }) { target in
            await audioFile.loadPodcast(from: target)
        }
        drafts.finishLoad(audioFile, window: wanted(), dialogs: dialogs)
    }

    /// The iPad window's open route. Records the open, then loads the file the window is on
    /// and applies its draft or asks what to do with it.
    @MainActor
    struct Route {
        let document: @MainActor () -> DocumentOpenState
        let setDocument: @MainActor (DocumentOpenState) -> Void
        let audioFile: AudioFile
        let drafts: EditDrafts
        let dialogs: DialogCenter
        /// Bookmarks and Recent.
        var remember: @MainActor (URL) -> Void = { _ in }

        /// The returned task ends once the load and draft check finish.
        @discardableResult
        func open(_ url: URL) -> Task<Void, Never> {
            audioFile.sessionPlayhead.keepOnly(for: url)
            remember(url)
            var state = document()
            state.open(url)
            setDocument(state)
            return Task { @MainActor in
                await DocumentLoad.loadEpisode(url, wanted: { document().fileURL }, in: audioFile,
                                               drafts: drafts, dialogs: dialogs)
            }
        }

        /// After the system ended the app: reopen the last episode at its position.
        @discardableResult
        func restoreSession(hasMultitrack: Bool, defaults: UserDefaults = .standard) -> Task<Void, Never>? {
            var load: Task<Void, Never>?
            SessionRestore.reopenLastEpisode(window: document().fileURL, audioFile: audioFile,
                                             hasMultitrack: hasMultitrack, defaults: defaults) { load = open($0) }
            return load
        }
    }
}

@main
struct CastSnipApp: App {
    
    let logger = Logger(subsystem: "com.castsnip", category: "App")
    #if os(macOS)
    @NSApplicationDelegateAdaptor(CastSnipAppDelegate.self) private var appDelegate
    #endif
    
    @State var podcastAudioFile = AudioFile()
    @State var fileURL: URL?
    /// Bumped on every open, including the file that is already open, so the scene reloads from disk.
    @State var documentReloadID = 0
    @State var recentFiles = RecentFilesStore.shared
    @State var tagging = ID3TaggingStore.shared
    @State var encodeBitrate = EncodeBitrateStore.shared
    @State var silenceSettings = SilenceSettingsStore.shared
    #if os(macOS)
    @StateObject var releaseChecks = ReleaseCheckManager()
    #endif
    @State var pendingAction: PendingDocumentAction?
    @State var showDiscardAlert = false
    @State var showShortcutsHelp = false
    @State var showAutofillBrowser = false
    @State var workspace = Workspace()
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    @State var pad = PadAppState()

    init() {
        AircheckExporter.removeAbandonedAttempts()
    }
    #endif
    
    var body: some Scene {
        WindowGroup {
            rootView
                .environment(podcastAudioFile)
                .environment(workspace)
                .environment(\.openPodcast, requestOpen(url:))
                .environment(\.openPodcastPanel, requestOpenFromPanel)
                .environment(\.documentActions, documentActions)
                #if os(macOS)
                .frame(minWidth: 900, maxWidth: .infinity, minHeight: 500, maxHeight: .infinity)
                #endif
                .navigationTitle(windowTitle)
                .dialogHost()
                .filePickerHost()
                .task {
                    #if os(macOS)
                    appDelegate.configure(
                        audioFile: podcastAudioFile,
                        currentURL: { fileURL },
                        saveInPlace: { saveInPlace() },
                        saveAs: { saveAs() }
                    )
                    releaseChecks.startAutomaticChecks()
                    if let url = UITestLaunchArguments().resolvedOpenURL() {
                        applyOpen(url)
                    }
                    #else
                    let launchLoad = UITestLaunchArguments().resolvedOpenURL().map { padRoute.open($0) }
                    #endif
                    #if DEBUG
                    // Developer hook: [-multitrackModel <bundle>] -multitrackTracks <A> <B> [-multitrackAutoEdit]
                    let args = ProcessInfo.processInfo.arguments
                    if let i = args.firstIndex(of: "-multitrackModel"), args.count > i + 1 {
                        try? AutoEditModelStore.shared.install(from: URL(fileURLWithPath: args[i + 1]))
                    }
                    if let i = args.firstIndex(of: "-multitrackTracks"), args.count > i + 2 {
                        workspace.openHostTracks([URL(fileURLWithPath: args[i + 1]), URL(fileURLWithPath: args[i + 2])])
                        if args.contains("-multitrackAutoEdit"), let m = workspace.multitrack {
                            while m.plan == nil { try? await Task.sleep(nanoseconds: 200_000_000) }
                            m.autoEditAll()
                        }
                    }
                    #endif
                    #if os(iOS)
                    await launchLoad?.value
                    // the last episode comes back unless the launch brought a file (Open in…)
                    try? await Task.sleep(for: LaunchRestoreGate.grace)
                    if pad.restoreGate.shouldRestore(somethingOpen: fileURL != nil || podcastAudioFile.podcast.url != nil
                                                     || workspace.multitrack != nil) {
                        restoreSession()
                    }
                    #else
                    if let url = fileURL {
                        await loadDocument(url)
                    }
                    #endif
                    #if os(iOS) && DEBUG
                    // Developer hook: -UITestOpen <mp3> -UITestEncode x encodes into Exports right away
                    if UITestLaunchArguments().encodeURL != nil, fileURL != nil {
                        padEncode(format: EncodeFormat.showDefault, includeTags: true)
                    }
                    #endif
                }
                #if os(macOS)
                .onChange(of: podcastAudioFile.hasUnsavedChanges) {
                    NSApp.keyWindow?.isDocumentEdited = podcastAudioFile.hasUnsavedChanges
                }
                .onChange(of: fileURL) {
                    NSApp.keyWindow?.representedURL = fileURL
                }
                #else
                .onOpenURL { url in receive(url) }
                .onChange(of: scenePhase) { _, phase in sceneChanged(phase) }
                #endif
                .alert(discardAlertTitle, isPresented: $showDiscardAlert) {
                    Button("Save") {
                        #if os(macOS)
                        if saveCurrentDocument(), let pendingAction {
                            perform(pendingAction)
                        }
                        pendingAction = nil
                        #else
                        let action = pendingAction
                        pendingAction = nil
                        padSave(done: Self.leaveSaveCompletion(for: action, perform: perform))
                        #endif
                    }
                    Button("Don't Save", role: .destructive) {
                        #if os(iOS)
                        Self.leaveWithoutSaving(pendingAction, audioFile: podcastAudioFile, drafts: .shared, perform: perform)
                        #else
                        if let pendingAction {
                            perform(pendingAction)
                        }
                        #endif
                        pendingAction = nil
                    }
                    Button("Cancel", role: .cancel) {
                        pendingAction = nil
                    }
                } message: {
                    Text("Your chapter and metadata edits will be lost if you don't save.")
                }
                .alert("Keyboard Shortcuts", isPresented: $showShortcutsHelp) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(KeyboardShortcutsHelp.text)
                }
                .sheet(isPresented: $showAutofillBrowser) {
                    AutofillMemoryView()
                }
        }
        #if os(macOS)
        // On iPad, DocumentLoad.Route starts the load.
        .onChange(of: documentReloadID) {
            guard documentReloadID > 0, let url = fileURL else { return }
            Task {
                await loadDocument(url)
            }
        }
        #endif
        .commands {
            #if os(macOS)
            CommandGroup(after: .appInfo) {
                Button(releaseChecks.isChecking ? "Checking for Updates…" : "Check for Updates…") {
                    releaseChecks.checkForUpdates()
                }
                .disabled(releaseChecks.isChecking)
            }
            #else
            // Replace the system Settings… command to keep a single ⌘, shortcut.
            // UIKit rejects duplicate shortcuts while building the main menu.
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { pad.showSettings = true }
                    .keyboardShortcut(",", modifiers: .command)
            }
            #endif

            CommandGroup(replacing: .newItem) {
                Button("New") {
                    requestClose()
                }
                Button("Open...") {
                    requestOpenFromPanel()
                }
                .keyboardShortcut("O", modifiers: .command)
            }

            CommandGroup(after: .newItem) {
                Button("New Multitrack Edit…") { workspace.chooseHostTracks() }
                    .keyboardShortcut("N", modifiers: [.command, .shift])
                Button("Back to Multitrack Edit") {
                    if let url = podcastAudioFile.podcast.url, let saved = workspace.savedEdit(forFile: url) {
                        workspace.continueEdit(saved)
                    }
                }
                .keyboardShortcut("E", modifiers: [.command, .shift])
                .disabled(workspace.multitrack != nil
                          || podcastAudioFile.podcast.url.flatMap { workspace.savedEdit(forFile: $0) } == nil)
                Menu("Continue Multitrack Edit") {
                    let saved = MultitrackEditorModel.savedEdits()
                    if saved.isEmpty {
                        Button("No Saved Edits") {}.disabled(true)
                    } else {
                        ForEach(saved.prefix(10)) { s in
                            Button("\(s.title) — \(s.log.updated.formatted(date: .abbreviated, time: .shortened))") {
                                workspace.continueEdit(s)
                            }
                        }
                    }
                }
                .disabled(workspace.multitrack != nil)
                Button((workspace.multitrack.map { $0.notes == nil } ?? (workspace.chapterTitles.notes == nil))
                       ? "Attach Episode Notes…" : "Replace Episode Notes…") {
                    if let m = workspace.multitrack {
                        m.chooseNotesFile()
                    } else {
                        // the main window: notes for this file's chapter title options
                        workspace.chapterTitles.chooseNotesFile(chapterURLs: podcastAudioFile.podcast.chapters.map(\.url))
                    }
                }
                .keyboardShortcut("a", modifiers: [.command, .option])
                .disabled(workspace.multitrack.map { $0.plan == nil || $0.isBusy } ?? (podcastAudioFile.podcast.url == nil))
                Menu("Open Recent") {
                    if recentFiles.paths().isEmpty {
                        Button("No Recent Files") {}
                            .disabled(true)
                    } else {
                        ForEach(recentFiles.urls(), id: \.path) { url in
                            Button(url.lastPathComponent) {
                                requestOpenRecent(url)
                            }
                        }
                        Divider()
                        Button("Clear Menu") {
                            recentFiles.clear()
                        }
                    }
                }
            }

            CommandGroup(replacing: .saveItem) {
                Button("Save") {
                    documentActions.save()
                }
                .keyboardShortcut("S", modifiers: .command)
                .disabled(workspace.multitrack == nil && fileURL == nil && !podcastAudioFile.hasUnsavedChanges)
                Button("Save As...") {
                    #if os(macOS)
                    _ = saveAs()
                    #else
                    padSaveAs()
                    #endif
                }
                .keyboardShortcut("S", modifiers: [.command, .shift])
                Toggle(ID3TaggingStore.checkboxTitle, isOn: Bindable(tagging).includeTags)
                    .help(ID3TaggingStore.checkboxHelp)
                Button("Encode to MP3…") {
                    documentActions.encode()
                }
                .disabled(fileURL == nil && podcastAudioFile.podcast.url == nil)
                Button("Export Chapter Clips…") {
                    documentActions.exportAirchecks()
                }
                .disabled(fileURL == nil && podcastAudioFile.podcast.url == nil)
                Button("Close") {
                    requestClose()
                }
                .keyboardShortcut("W", modifiers: .command)
                .disabled(fileURL == nil && !podcastAudioFile.hasUnsavedChanges)
            }

            EditorMenuCommands(audioFile: podcastAudioFile)

            CommandGroup(replacing: .help) {
                Button("Keyboard Shortcuts") {
                    showShortcutsHelp = true
                }
                Button("Open Sample Episode") {
                    openSampleEpisode()
                }
                Button("CastSnip Website") {
                    openCastSnipWebsite()
                }
                Button(HelpCredits.menuTitle) {
                    openLAMECredits()
                }
                Button(AutofillMemoryCopy.browseMenu) {
                    showAutofillBrowser = true
                }
            }
        }
        #if os(macOS)
        .defaultSize(width: 1180, height: 760)
        #endif

        #if os(macOS)
        Settings {
            TabView {
                SilenceSettingsView(store: silenceSettings)
                    .tabItem {
                        Label("Silence", systemImage: "speaker.slash")
                    }
                ShowDefaultsView()
                    .tabItem {
                        Label("Show", systemImage: "mic")
                    }
                AutoEditSettingsView()
                    .tabItem {
                        Label("Auto Edit", systemImage: "waveform.badge.magnifyingglass")
                    }
                ChapterArtSettingsView()
                    .tabItem {
                        Label("Chapter Art", systemImage: "photo.on.rectangle")
                    }
                UpdateSettingsView(releaseChecks: releaseChecks)
                    .tabItem {
                        Label("Updates", systemImage: "arrow.triangle.2.circlepath")
                    }
                DebugSettingsView()
                    .tabItem {
                        Label("Debug", systemImage: "ladybug")
                    }
            }
            .frame(minWidth: 420, minHeight: 240)
        }
        #endif
    }

    /// Loads `url`; if another file was opened meanwhile, loads that one, and keeps going until
    /// what is loaded is what the window is on (see `DocumentLoad`).
    func loadDocument(_ url: URL) async {
        #if os(iOS)
        await DocumentLoad.loadEpisode(url, wanted: { fileURL }, in: podcastAudioFile, drafts: .shared, dialogs: .shared)
        #else
        await DocumentLoad.settle(url, wanted: { fileURL }, loaded: { podcastAudioFile.podcast.url }) { target in
            await podcastAudioFile.loadPodcast(from: target)
        }
        #endif
    }

    /// The window's content: the editor, plus on iPad the navigation bar (Settings, Undo,
    /// Redo), the Imported list's sheets and the encode progress.
    @ViewBuilder
    private var rootView: some View {
        #if os(macOS)
        ContentView()
        #else
        PadRoot(pad: pad, silenceSettings: silenceSettings, encode: padEncode,
                showEpisodes: (podcastAudioFile.podcast.url != nil || workspace.multitrack != nil) ? { padShowEpisodes() } : nil) {
            ContentView()
        }
        #endif
    }

    private var documentActions: DocumentActions {
        #if os(macOS)
        DocumentActions(
            save: { _ = saveCurrentDocument() },
            encode: encodeToMP3,
            exportAirchecks: exportAirchecks
        )
        #else
        DocumentActions(
            save: { padSave() },
            encode: padEncodeOptions,
            exportAirchecks: padExportAirchecks
        )
        #endif
    }

    enum PendingDocumentAction {
        case open(URL)
        case close
    }

    var windowTitle: String {
        guard let name = fileURL?.lastPathComponent else { return "CastSnip" }
        return podcastAudioFile.hasUnsavedChanges ? "\(name) — Edited" : name
    }

    var discardAlertTitle: String {
        switch pendingAction {
        case .close:
            return "Save changes before closing?"
        default:
            return "Save changes before opening another file?"
        }
    }

    func requestOpenFromPanel() {
        #if os(iOS)
        PlatformFilePicker.open(types: ImportedFilesStore.audioTypes) { urls in
            if let url = urls.first { importAndOpen(url) }
        }
        #else
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.mp3, .wav, .aiff, .mpeg4Audio]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        requestOpen(url: url)
        #endif
    }

    func requestOpen(url: URL) {
        #if os(iOS)
        if !Self.isOwnFile(url) { importAndOpen(url); return }   // a Files/Drive file: work on a copy
        #endif
        request(.open(url))
    }

    func requestOpenRecent(_ url: URL) {
        if let resolved = SecurityScopedBookmarkStore.shared.resolveAndAccess(path: url.path) {
            requestOpen(url: resolved)
        } else {
            requestOpen(url: url)
        }
    }

    func requestClose() {
        if workspace.multitrack != nil {
            workspace.closeMultitrack()
            return
        }
        request(.close)
    }

    func request(_ action: PendingDocumentAction) {
        if podcastAudioFile.hasUnsavedChanges {
            pendingAction = action
            showDiscardAlert = true
        } else {
            perform(action)
        }
    }

    func perform(_ action: PendingDocumentAction) {
        switch action {
        case .open(let url):
            applyOpen(url)
        case .close:
            applyClose()
        }
    }

    /// An encoding Save can finish after the session was recorded in the background.
    static func leaveSaveCompletion(for action: PendingDocumentAction?, defaults: UserDefaults = .standard,
                                    perform: @escaping (PendingDocumentAction) -> Void) -> (Bool) -> Void {
        { saved in
            guard saved, let action else { return }
            perform(action)
            SessionRestore.save(after: action, defaults: defaults)
        }
    }

    @MainActor
    static func leaveWithoutSaving(_ action: PendingDocumentAction?, audioFile: AudioFile, drafts: EditDrafts,
                                   perform: (PendingDocumentAction) -> Void) {
        guard let action else { return }
        if drafts.discardEdits(in: audioFile) != nil {
            audioFile.errorMessage = EditDrafts.removalFailedMessage
            return
        }
        perform(action)
    }

    func applyOpen(_ url: URL) {
        #if os(iOS)
        padRoute.open(url)
        #else
        SecurityScopedBookmarkStore.shared.rememberAndAccess(url)
        RecentFilesStore.shared.remember(url)
        var state = DocumentOpenState(fileURL: fileURL, reloadID: documentReloadID)
        state.open(url)
        fileURL = state.fileURL
        documentReloadID = state.reloadID
        NSApp.keyWindow?.representedURL = url
        #endif
    }

    func openSampleEpisode() {
        guard let url = SampleEpisode.url() else { return }
        requestOpen(url: url)
    }

    func applyClose() {
        #if os(iOS)
        podcastAudioFile.sessionPlayhead = SessionRestore.Playhead()
        #endif
        fileURL = nil
        podcastAudioFile.closeDocument()
        #if os(macOS)
        NSApp.keyWindow?.representedURL = nil
        NSApp.keyWindow?.isDocumentEdited = false
        #endif
    }

    #if os(macOS)

    @discardableResult
    func saveCurrentDocument() -> Bool {
        if let multitrack = workspace.multitrack {
            multitrack.saveNow()
            return true
        }
        if podcastAudioFile.canSaveInPlace(to: fileURL) {
            return saveInPlace()
        }
        // a WAV/AIFF/M4A (e.g. the multitrack editor's mix): saveAs() encodes the MP3 with
        // these tags; writing tags onto the PCM file would make a fake .mp3
        return saveAs()
    }

    @discardableResult
    func saveInPlace() -> Bool {
        guard let url = fileURL else { return saveAs() }
        guard confirmSilenceOrContinue() else { return false }
        return write(to: url)
    }

    @discardableResult
    func saveAs() -> Bool {
        // not an MP3 (e.g. the editor's WAV mix): Save As means Encode to MP3
        if let url = fileURL ?? podcastAudioFile.podcast.url, !AudioFile.isMP3(url) {
            encodeToMP3()
            return false
        }
        let uiTest = UITestLaunchArguments()
        if !uiTest.isActive {
            guard confirmSilenceOrContinue() else { return false }
        }
        if let dest = uiTest.saveAsURL {
            return writeSaveDestination(dest)
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mp3]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = (fileURL?.deletingPathExtension().lastPathComponent ?? "episode") + ".mp3"
        panel.title = "Save Podcast MP3"
        let tagsCheckbox = tagging.attachCheckbox(to: panel)
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        tagging.apply(from: tagsCheckbox)
        return writeSaveDestination(url)
    }

    @discardableResult
    func writeSaveDestination(_ url: URL) -> Bool {
        let directory = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        SecurityScopedBookmarkStore.shared.rememberAndAccess(url)
        let didWrite = write(to: url)
        if didWrite {
            RecentFilesStore.shared.remember(url)
            fileURL = url
        }
        return didWrite
    }

    #endif

    /// Writes the episode to `url`. `includeTags` nil follows the "include ID3 tags" choice (the
    /// Mac's save panel shows it). The iPad's Save, Save As and autosave pass true: they write
    /// metadata edits into an MP3 and show no such choice, so the one left over from the last
    /// Encode must not strip the tags.
    @discardableResult
    func write(to url: URL, includeTags: Bool? = nil, autosaving: Bool = false, didSaveTags: (Data) -> Void = { _ in }) -> Bool {
        do {
            #if os(iOS)
            let drafts = EditDrafts.shared
            guard let result = try autosaving ? drafts.autosave(podcastAudioFile, at: url)
                : drafts.save(podcastAudioFile, to: url, includeTags: includeTags ?? tagging.includeTags) else { return false }
            if let failure = result.resolutionError { drafts.offerResolutionRetry(failure, in: .shared) }
            let tag = result.tag
            #else
            let tag = try podcastAudioFile.save(to: url, includeTags: includeTags ?? tagging.includeTags)
            #endif
            didSaveTags(tag)
            #if os(macOS)
            NSApp.keyWindow?.isDocumentEdited = false
            #endif
            workspace.summary.fileSaved(summary: podcastAudioFile.podcast.summary)   // the summary label's final text
            return true
        } catch {
            logger.error("Save failed: \(error.localizedDescription)")
            podcastAudioFile.errorMessage = error.localizedDescription
            return false
        }
    }

    #if os(macOS)
    /// Warns on long accidental gaps. Detection failure logs and continues.
    func confirmSilenceOrContinue() -> Bool {
        guard let message = SilenceDetector.warningMessage(for: podcastAudioFile, settings: silenceSettings) else {
            return true
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Long silence detected"
        alert.informativeText = message
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    func encodeToMP3() {
        guard let source = fileURL ?? podcastAudioFile.podcast.url else { return }
        let uiTest = UITestLaunchArguments()
        if !uiTest.isActive {
            guard confirmSilenceOrContinue() else { return }
        }

        if let dest = uiTest.encodeURL {
            beginEncode(from: source, to: dest)
            return
        }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mp3]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = source.deletingPathExtension().appendingPathExtension("mp3").lastPathComponent
        if let folder = MixCache.episodeFolder(for: source) {
            panel.directoryURL = folder
            // never offer an existing file (a historical final) as the default
            panel.nameFieldStringValue = MixCache.freeName(panel.nameFieldStringValue, in: folder)
        }
        panel.title = "Encode to MP3"
        let show = ShowDefaultsStore.shared
        let isShow = show.isShowFile(source.lastPathComponent)
        let sourceChannels = (try? AVAudioFile(forReading: source))
            .map { Int($0.fileFormat.channelCount) } ?? 2
        let start = encodeBitrate.initialFormat(sourceChannels: sourceChannels,
                                                showFormat: isShow ? show.encodeFormat : nil)
        let accessory = encodeBitrate.attachAccessory(to: panel, tagging: tagging, format: start)
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        let chosen = accessory.format
        // A show file's format lives in Settings → Show; other files remember the last choice.
        if !isShow { encodeBitrate.apply(chosen) }
        tagging.apply(from: accessory.tagsCheckbox)
        beginEncode(from: source, to: dest, format: chosen)
    }

    func beginEncode(from source: URL, to dest: URL,
                             format: EncodeFormat = EncodeFormat(bitrate: .kbps192, channels: .stereo, sampleRate: .source)) {
        let directory = dest.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        SecurityScopedBookmarkStore.shared.rememberAndAccess(dest)
        Task { @MainActor in
            await performEncode(from: source, to: dest, format: format)
        }
    }

    func performEncode(from source: URL, to dest: URL, format: EncodeFormat) async {
        let rate = format.bitrate
        let alert = NSAlert()
        alert.messageText = "Encoding…"
        alert.informativeText = "Creating a podcast file (\(rate.rawValue) kbps CBR \(format.channels.menuTitle.lowercased())\(format.sampleRate.hertz.map { ", \(Double($0) / 1000) kHz" } ?? "") MP3 via in-process LAME)."
        let dismiss = alert.addButton(withTitle: "OK")
        dismiss.isHidden = true
        dismiss.isEnabled = false
        let bar = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 240, height: 16))
        bar.minValue = 0
        bar.maxValue = 1
        bar.isIndeterminate = false
        bar.doubleValue = 0
        alert.accessoryView = bar
        alert.window.setAccessibilityIdentifier(EditorAccessibility.encoding)

        let window = NSApp.keyWindow
        if let window {
            alert.beginSheetModal(for: window) { _ in }
        }
        defer {
            if let window { window.endSheet(alert.window) }
        }

        do {
            let written = try await PodcastEncoder.encode(
                from: source,
                to: dest,
                tagging: podcastAudioFile.podcast,
                includeTags: tagging.includeTags,
                bitrateKbps: rate.rawValue,
                channels: format.channels,
                sampleRate: format.sampleRate,
                progress: { value in
                    DispatchQueue.main.async {
                        bar.doubleValue = value
                    }
                }
            )
            try await workspace.chapterTitles.carryOver(from: source, to: written)
            MixOrigin.carry(from: source, to: written)   // the MP3 comes from the same multitrack edit
            workspace.summary.fileSaved(summary: podcastAudioFile.podcast.summary)
            fileURL = written
            await podcastAudioFile.loadPodcast(from: written)
            RecentFilesStore.shared.remember(written)
            if let message = EncodeCopy.aacFallbackMessage(for: written) {
                podcastAudioFile.errorMessage = message
            }
        } catch {
            logger.error("Encode failed: \(error.localizedDescription)")
            podcastAudioFile.errorMessage = error.localizedDescription
        }
    }

    func exportAirchecks() {
        guard let source = fileURL ?? podcastAudioFile.podcast.url else { return }
        let chapters = AircheckExporter.chaptersToExport(
            selected: Array(podcastAudioFile.selectedChapters),
            all: podcastAudioFile.podcast.chapters
        )
        guard !chapters.isEmpty else {
            podcastAudioFile.errorMessage = "No chapters to export. Select a chapter or give chapters a title."
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export"
        panel.title = "Export Chapter Clips"
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        SecurityScopedBookmarkStore.shared.rememberAndAccess(directory)

        Task { @MainActor in
            do {
                _ = try await AircheckExporter.export(from: source, chapters: chapters, to: directory)
            } catch {
                logger.error("Aircheck export failed: \(error.localizedDescription)")
                podcastAudioFile.errorMessage = error.localizedDescription
            }
        }
    }
    
    #endif

    func openCastSnipWebsite() {
        let address = "https://castsnip.com"
        guard let url = URL(string: address) else {
            logger.error("Invalid URL: \(address)")
            return
        }
        PlatformWorkspace.open(url)
    }

    func openLAMECredits() {
        PlatformWorkspace.open(HelpCredits.lameURL)
    }
}

#if os(macOS)
final class CastSnipAppDelegate: NSObject, NSApplicationDelegate {
    private var audioFile: AudioFile?
    private var currentURL: () -> URL? = { nil }
    private var saveInPlace: () -> Bool = { false }
    private var saveAs: () -> Bool = { false }

    func configure(
        audioFile: AudioFile,
        currentURL: @escaping () -> URL?,
        saveInPlace: @escaping () -> Bool,
        saveAs: @escaping () -> Bool
    ) {
        self.audioFile = audioFile
        self.currentURL = currentURL
        self.saveInPlace = saveInPlace
        self.saveAs = saveAs
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let audioFile, audioFile.hasUnsavedChanges else {
            return .terminateNow
        }

        let alert = NSAlert()
        alert.messageText = "Do you want to save the changes you made?"
        alert.informativeText = "Your chapter and metadata edits will be lost if you don't save."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don't Save")
        alert.addButton(withTitle: "Cancel")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let saved = audioFile.canSaveInPlace(to: currentURL()) ? saveInPlace() : saveAs()
            return saved ? .terminateNow : .terminateCancel
        case .alertSecondButtonReturn:
            return .terminateNow
        default:
            return .terminateCancel
        }
    }
}
#endif

/// The editor's menu items (View zoom/inspector, Chapter menu). They live in their own
/// `Commands` so the focused `EditorCommands` is NOT a stored property of `CastSnipApp`.
/// Otherwise every closure that captures the app (the `openPodcast` / `documentActions`
/// environment closures) also captures the focused commands, whose closures capture
/// `ContentView`, which holds those environment closures again: each render added a
/// generation to that chain, and releasing a ~33,000-deep chain overflowed the main
/// thread's stack (a crash on hover, 2026-11-27).
struct EditorMenuCommands: Commands {
    let audioFile: AudioFile
    @FocusedValue(\.editorCommands) private var editorCommands
    #if os(macOS)
    @AppStorage(DebugSettings.showsMenuKey) private var showsDebugMenu = false
    #endif

    var body: some Commands {
        CommandGroup(before: .toolbar) {
            Button("Zoom In") { editorCommands?.zoomIn?() }
                .keyboardShortcut("=", modifiers: .command)
                .disabled(editorCommands?.zoomIn == nil)
            Button("Zoom Out") { editorCommands?.zoomOut?() }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(editorCommands?.zoomOut == nil)
            Button("Zoom to Fit") { editorCommands?.zoomToFit?() }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(editorCommands?.zoomToFit == nil)
            Divider()
            Button(editorCommands?.isInspectorShown == false ? "Show Inspector" : "Hide Inspector") {
                editorCommands?.toggleInspector()
            }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .disabled(editorCommands == nil)
            Divider()
        }

        CommandMenu("Chapter") {
            Button("Add Chapter at Playhead") {
                editorCommands?.addChapter()
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(editorCommands == nil)
            Button("Set Start to Playhead") {
                editorCommands?.setStartToPlayhead?()
            }
            .keyboardShortcut("t", modifiers: .command)
            .disabled(editorCommands?.setStartToPlayhead == nil)
            Divider()
            Button("Previous Chapter") {
                audioFile.selectNeighbor(going: .previous)
            }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(audioFile.podcast.chapters.isEmpty)
            Button("Next Chapter") {
                audioFile.selectNeighbor(going: .next)
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(audioFile.podcast.chapters.isEmpty)
        }

        #if os(macOS)
        // After Chapter. Off by default; Settings → Debug turns it on.
        if showsDebugMenu {
            CommandMenu("Debug") {
                Button("Show Review Labels in Finder") { editorCommands?.showReviewLabels?() }
                    .disabled(editorCommands?.showReviewLabels == nil)
                Button("Show Auto Edit Folder in Finder") { DebugSettings.showAutoEditFolder() }
            }
        }
        #endif
    }
}
