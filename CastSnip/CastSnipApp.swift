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

/// Loads the file requested by the window.
enum DocumentLoad {
    /// On Mac, overlapping loads settle on the newest URL, regardless of their completion order.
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
        var defaults: UserDefaults = .standard
        var paths: ContainerPaths = .init()

        /// The returned task ends once the load and draft check finish.
        @discardableResult
        func open(_ url: URL, defaults: UserDefaults? = nil, checkpoint: Bool = true,
                  diskOnly: Bool = false) -> Task<Void, Never> {
            #if os(iOS)
            if checkpoint { audioFile.commitPendingChapterTime() } else { audioFile.pendingChapterTimeEdit = nil }
            #endif
            if checkpoint { drafts.finishCheckpointing(audioFile, window: document().fileURL, dialogs: dialogs) }
            audioFile.checkpointEdits = nil
            audioFile.checkpointEditsNow = nil
            audioFile.sessionPlayhead.record(for: url, defaults: defaults ?? self.defaults, paths: paths)
            remember(url)
            var state = document()
            state.open(url)
            setDocument(state)
            let request = state
            // Even a reload of the same URL must block actions on the outgoing metadata.
            audioFile.isLoading = true
            return Task { @MainActor in
                // A newer open or a close can replace this request while it is queued or loading.
                await audioFile.loadPodcast(from: url, defaults: defaults ?? self.defaults, diskOnly: diskOnly,
                                            whileWanted: { document() == request })
                guard document() == request else { return }
                drafts.finishLoad(audioFile, window: url, dialogs: dialogs)
                audioFile.checkpointEdits = { [weak audioFile, weak drafts] in
                    guard let audioFile, let drafts else { return }
                    drafts.scheduleCheckpoint(audioFile)
                }
                audioFile.checkpointEditsNow = { [weak audioFile, weak drafts] in
                    guard let audioFile, let drafts else { return }
                    drafts.checkpointNow(audioFile, window: audioFile.podcast.url)
                }
            }
        }

        /// Save As switches the window to the tagged copy without reloading the podcast.
        func saveCopy(from source: URL, to destination: URL) throws -> (url: URL, result: EditDrafts.SaveResult) {
            let saved = try drafts.saveCopy(audioFile, from: source, to: destination)
            var state = document()
            state.fileURL = saved.url
            setDocument(state)
            audioFile.sessionPlayhead.record(for: saved.url, defaults: defaults, paths: paths)
            return saved
        }

        func close(checkpoint: Bool = true) {
            #if os(iOS)
            if checkpoint { audioFile.commitPendingChapterTime() }
            #endif
            if checkpoint { drafts.finishCheckpointing(audioFile, window: document().fileURL, dialogs: dialogs) }
            audioFile.sessionPlayhead = SessionRestore.Playhead()
            SessionRestore.save(url: nil, playhead: 0, defaults: defaults, paths: paths)
            var state = document()
            state.fileURL = nil
            setDocument(state)
            audioFile.closeDocument()
        }

        /// Check the result before letting navigation replace the loaded episode.
        func leaveFailure(canAutosave: Bool, autosave: () -> Bool) -> String? {
            #if os(iOS)
            audioFile.commitPendingChapterTime()
            #endif
            var steps = PadNavigation.leave(hasUnsavedChanges: audioFile.hasUnsavedChanges, canAutosave: canAutosave)
            var failure = "Couldn’t confirm that your latest edits were kept."
            while !steps.isEmpty {
                switch steps.removeFirst() {
                case .autosave:
                    steps = PadNavigation.afterAutosave(written: autosave(), remaining: steps)
                case .keepDraft:
                    let revision = audioFile.editRevision
                    let outcome = drafts.keep(audioFile, window: document().fileURL)
                    if case .failed(let why) = outcome { failure = "Couldn’t keep your latest edits: \(why)" }
                    if outcome == .written { drafts.reportCheckpoint(outcome, in: audioFile) }
                    steps = PadNavigation.afterKeepingDraft(written: outcome == .written && revision == audioFile.editRevision,
                                                            remaining: steps)
                case .ask: return failure
                case .leave: return nil
                }
            }
            return failure
        }

        @discardableResult
        func requestLeave(then action: CastSnipApp.PendingDocumentAction, canAutosave: Bool,
                          autosave: () -> Bool, ask: (String) -> Void) -> Task<Void, Never>? {
            if let failure = leaveFailure(canAutosave: canAutosave, autosave: autosave) {
                ask(failure)
                return nil
            }
            return perform(action)
        }

        @discardableResult
        func perform(_ action: CastSnipApp.PendingDocumentAction) -> Task<Void, Never>? {
            // The outgoing edits have been saved, kept, or deliberately discarded.
            audioFile.markAsSaved()
            switch action {
            case .open(let url): return open(url, checkpoint: false)
            case .close: close(checkpoint: false); return nil
            }
        }

        @discardableResult
        func discardAndReload() -> Task<Void, Never>? {
            guard audioFile.hasUnsavedChanges, !audioFile.isLoading, audioFile.readOnlyReason == nil,
                  let url = PadNavigation.autosaveTarget(window: document().fileURL, loaded: audioFile.podcast.url) else { return nil }
            var load: Task<Void, Never>?
            CastSnipApp.leaveWithoutSaving(.open(url), audioFile: audioFile, drafts: drafts, dialogs: dialogs) { _ in
                audioFile.markAsSaved()
                load = open(url, checkpoint: false, diskOnly: true)
            }
            return load
        }

        /// After the system ended the app: reopen the last episode at its position.
        @discardableResult
        func restoreSession(hasMultitrack: Bool, defaults: UserDefaults = .standard) -> Task<Void, Never>? {
            var load: Task<Void, Never>?
            SessionRestore.reopenLastEpisode(window: document().fileURL, audioFile: audioFile,
                                             hasMultitrack: hasMultitrack, defaults: defaults, paths: paths) { load = open($0, defaults: defaults) }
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
    #if os(iOS)
    var fileURL: URL? { pad.document.fileURL }
    var recentFiles: RecentFilesStore { pad.recentFiles }
    #else
    @State var fileURL: URL?
    /// Bumped on every open, including the file that is already open, so the scene reloads from disk.
    @State var documentReloadID = 0
    @State var recentFiles = RecentFilesStore.shared
    #endif
    @State var tagging = ID3TaggingStore.shared
    @State var encodeBitrate = EncodeBitrateStore.shared
    @State var silenceSettings = SilenceSettingsStore.shared
    #if os(macOS) && OPEN_SOURCE
    @StateObject var releaseChecks = ReleaseCheckManager()
    #endif
    #if os(macOS)
    @State var pendingAction: PendingDocumentAction?
    @State var showDiscardAlert = false
    #endif
    @State var showShortcutsHelp = false
    @State var showAutofillBrowser = false
    #if os(iOS)
    @State var workspace: Workspace
    @Environment(\.scenePhase) private var scenePhase
    @State var pad: PadAppState
    private let launchOpenURL: URL?

    private static var launchTrackURLs: [URL]? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-multitrackTracks"), args.count > i + 2 {
            return [URL(fileURLWithPath: args[i + 1]), URL(fileURLWithPath: args[i + 2])]
        }
        #endif
        return nil
    }

    init() {
        self.init(launchDefaults: .standard)
    }

    init(launchDefaults: UserDefaults, paths: ContainerPaths = .init(), padState: PadAppState? = nil) {
        let openURL = UITestLaunchArguments().resolvedOpenURL()
        launchOpenURL = openURL
        let restoreAtLaunch = openURL == nil && Self.launchTrackURLs == nil
        _pad = State(initialValue: padState ?? PadAppState())
        _workspace = State(initialValue: Workspace(defaults: launchDefaults, restoreAtLaunch: restoreAtLaunch, paths: paths))
        if let padState { workspace.importedFolder = padState.imports.directory }
        AircheckExporter.removeAbandonedAttempts()
    }
    #endif
    #if os(macOS)
    @State var workspace = Workspace()

    init() {
        // NSApp exists once launching finishes; apply the saved Settings → Appearance then.
        DispatchQueue.main.async { AppearanceMode.applyStored() }
    }
    #endif
    
    @SceneBuilder
    private var documentWindows: some Scene {
        #if os(macOS)
        WindowGroup(id: MacEpisodeWindow.id, for: UUID.self) { _ in
            macEpisodeWindow
        }
        #else
        WindowGroup {
            let question = pad.leaveQuestion
            rootView
                .environment(podcastAudioFile)
                .environment(workspace)
                .environment(ChapterArtModel.shared)
                .environment(\.openPodcast, requestOpen(url:))
                .environment(\.openPodcastPanel, requestOpenFromPanel)
                .environment(\.documentActions, documentActions)
                .navigationTitle(windowTitle)
                .dialogHost()
                .filePickerHost()
                .playgroundSheetHost()
                .task(id: scenePhase) {
                    if scenePhase == .active { await LocalNotesFiles.shared.reload() }
                }
                .task {
                    let launchLoad = launchOpenURL.map { padRoute.open($0) }
                    #if DEBUG
                    // Developer hook: [-multitrackModel <bundle>] -multitrackTracks <A> <B> [-multitrackAutoEdit]
                    let args = ProcessInfo.processInfo.arguments
                    if let i = args.firstIndex(of: "-multitrackModel"), args.count > i + 1 {
                        try? AutoEditModelStore.shared.install(from: URL(fileURLWithPath: args[i + 1]))
                    }
                    if let urls = Self.launchTrackURLs {
                        workspace.openHostTracks(urls)
                        if args.contains("-multitrackAutoEdit"), let m = workspace.multitrack {
                            while m.plan == nil { try? await Task.sleep(nanoseconds: 200_000_000) }
                            m.autoEditAll()
                        }
                    }
                    #endif
                    await launchLoad?.value
                    // the open edit or last episode comes back unless the launch brought a file (Open in…)
                    try? await Task.sleep(for: LaunchRestoreGate.grace)
                    restoreAfterLaunch()
                    #if DEBUG
                    // Developer hook: -UITestOpen <mp3> -UITestEncode x encodes into Exports right away
                    if UITestLaunchArguments().encodeURL != nil, fileURL != nil {
                        padEncode(format: EncodeFormat.showDefault, includeTags: true)
                    }
                    #endif
                }
                .onOpenURL { url in receive(url) }
                .onChange(of: scenePhase) { _, phase in sceneChanged(phase) }
                .alert(discardAlertTitle, isPresented: Binding(
                    get: { question != nil && pad.leaveQuestion?.id == question?.id },
                    set: { shown in
                        if !shown, let question {
                            Task { @MainActor in cancelLeaveQuestion(question) }
                        }
                    }
                ), presenting: question) { question in
                    Button("Save") {
                        answerLeaveQuestion(question, save: true)
                    }
                    Button("Don't Save", role: .destructive) {
                        answerLeaveQuestion(question, save: false)
                    }
                    Button("Cancel", role: .cancel) {
                        cancelLeaveQuestion(question)
                    }
                } message: { question in
                    Text("\(question.failure) Save your edits, discard them, or cancel to stay in the episode.")
                }
                .alert("Keyboard Shortcuts", isPresented: $showShortcutsHelp) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(KeyboardShortcutsHelp.text)
                }
                .sheet(isPresented: $showAutofillBrowser) {
                    AutofillMemoryView().sheetHosts()
                }
        }
        #endif
    }

    #if os(macOS)
    @ViewBuilder
    private var macEpisodeWindow: some View {
        #if OPEN_SOURCE
        MacEpisodeWindow(releaseChecks: releaseChecks)
        #else
        MacEpisodeWindow()
        #endif
    }
    #endif

    var body: some Scene {
        documentWindows
        .commands {
            #if os(macOS) && OPEN_SOURCE
            CommandGroup(after: .appInfo) {
                Button(releaseChecks.isChecking ? "Checking for Updates…" : "Check for Updates…") {
                    releaseChecks.checkForUpdates()
                }
                .disabled(releaseChecks.isChecking)
            }
            #elseif os(iOS)
            // Replace the system Settings… command to keep a single ⌘, shortcut.
            // UIKit rejects duplicate shortcuts while building the main menu.
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { pad.showSettings = true }
                    .keyboardShortcut(",", modifiers: .command)
            }
            #endif

            #if os(macOS)
            MacDocumentCommands()
            EditorMenuCommands()
            #else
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
                Button("New Multitrack Edit…") { padChooseHostTracks() }
                    .keyboardShortcut("N", modifiers: [.command, .shift])
                Button("Back to Multitrack Edit") {
                    if let url = podcastAudioFile.podcast.url, let saved = workspace.savedEdit(forFile: url) {
                        padBackToMultitrack(saved)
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
                                padContinueMultitrack(s)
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
                    padSaveAs()
                }
                .keyboardShortcut("S", modifiers: [.command, .shift])
                Button("Discard Edits…") { padDiscardEdits() }
                    .disabled(workspace.multitrack != nil || !podcastAudioFile.hasUnsavedChanges
                              || podcastAudioFile.isLoading || podcastAudioFile.readOnlyReason != nil || autosaveURL == nil)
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
                .disabled(workspace.multitrack == nil && fileURL == nil && !podcastAudioFile.hasUnsavedChanges)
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
            #endif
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
                AppearanceSettingsView()
                    .tabItem {
                        Label("Appearance", systemImage: "circle.lefthalf.filled")
                    }
                #if OPEN_SOURCE
                UpdateSettingsView(releaseChecks: releaseChecks)
                    .tabItem {
                        Label("Updates", systemImage: "arrow.triangle.2.circlepath")
                    }
                #endif
                DebugSettingsView()
                    .tabItem {
                        Label("Debug", systemImage: "ladybug")
                    }
            }
            .frame(minWidth: 420, minHeight: 240)
        }
        #endif
    }

    #if os(iOS)
    /// The window's content: the editor, plus the navigation bar (Settings, Undo, Redo),
    /// the Imported list's sheets and the encode progress.
    @ViewBuilder
    private var rootView: some View {
        let loading = workspace.restoreGate.loading
        PadRoot(pad: pad, silenceSettings: silenceSettings, encode: padEncode,
                showEpisodes: (loading != nil || podcastAudioFile.podcast.url != nil || workspace.multitrack != nil)
                    ? { padShowEpisodes() } : nil) {
            if let loading {
                ProgressView(loading.title)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(platformColor: .platformWindowBackground))
            } else {
                ContentView(documentURL: fileURL)
            }
        }
    }

    var documentActions: DocumentActions {
        DocumentActions(
            save: { padSave() },
            encode: padEncodeOptions,
            exportAirchecks: padExportAirchecks,
            continueMultitrack: padContinueMultitrack,
            backToMultitrack: padBackToMultitrack,
            share: padShare
        )
    }
    #endif

    enum PendingDocumentAction {
        case open(URL)
        case close
    }

    var windowTitle: String {
        guard let name = fileURL?.lastPathComponent else { return "CastSnip" }
        return podcastAudioFile.hasUnsavedChanges ? "\(name) — Edited" : name
    }

    var discardAlertTitle: String {
        #if os(iOS)
        let pendingAction = pad.leaveQuestion?.action
        #endif
        switch pendingAction {
        case .close:
            return "Save changes before closing?"
        default:
            return "Save changes before opening another file?"
        }
    }

    func requestOpenFromPanel() {
        #if os(iOS)
        if !cancelLaunchRestore() { workspace.cancelTrackReopen() }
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
        if !pad.imports.contains(url), !Self.isOwnFile(url) { importAndOpen(url); return }   // a Files/Drive file: work on a copy
        #endif
        request(.open(url))
    }

    func requestOpenRecent(_ url: URL) {
        #if os(iOS)
        let bookmarks = pad.bookmarks
        #else
        let bookmarks = SecurityScopedBookmarkStore.shared
        #endif
        if let resolved = bookmarks.resolveAndAccess(path: url.path) {
            requestOpen(url: resolved)
        } else {
            requestOpen(url: url)
        }
    }

    func requestClose() {
        if workspace.multitrack != nil {
            #if os(iOS)
            workspace.closeMultitrack(confirm: false)   // the edit is saved; it stays open only if that save fails or an export is rendering
            #else
            workspace.closeMultitrack()
            #endif
            return
        }
        request(.close)
    }

    func request(_ action: PendingDocumentAction) {
        #if os(iOS)
        if !cancelLaunchRestore() { workspace.cancelTrackReopen() }
        leaveEpisode(then: action)
        #else
        if podcastAudioFile.hasUnsavedChanges {
            pendingAction = action
            showDiscardAlert = true
        } else {
            perform(action)
        }
        #endif
    }

    func perform(_ action: PendingDocumentAction) {
        #if os(iOS)
        padRoute.perform(action)
        #else
        switch action {
        case .open(let url):
            applyOpen(url)
        case .close:
            applyClose()
        }
        #endif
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
                                   dialogs: DialogCenter? = nil, perform: (PendingDocumentAction) -> Void) {
        guard let action else { return }
        if let failure = drafts.discardEdits(in: audioFile) {
            guard failure.draftWasMovedAside else {
                audioFile.errorMessage = EditDrafts.removalFailedMessage
                return
            }
            drafts.offerResolutionRetry(failure, in: dialogs ?? .shared)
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
        padRoute.close()
        #else
        fileURL = nil
        podcastAudioFile.closeDocument()
        NSApp.keyWindow?.representedURL = nil
        NSApp.keyWindow?.isDocumentEdited = false
        #endif
    }

    /// Writes the episode to `url`. `includeTags` nil follows the "include ID3 tags" choice (the
    /// Mac's save panel shows it). The iPad's Save, Save As and autosave pass true: they write
    /// metadata edits into an MP3 and show no such choice, so the one left over from the last
    /// Encode must not strip the tags.
    @discardableResult
    func write(to url: URL, includeTags: Bool? = nil, autosaving: Bool = false, didSaveTags: (Data) -> Void = { _ in }) -> Bool {
        do {
            #if os(iOS)
            let drafts = pad.imports.drafts
            guard let result = try autosaving ? drafts.autosave(podcastAudioFile, at: url)
                : drafts.save(podcastAudioFile, to: url, includeTags: includeTags ?? tagging.includeTags) else { return false }
            if let failure = result.resolutionError { drafts.offerResolutionRetry(failure, in: pad.dialogs) }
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
    /// Every open window, not the one file the app used to hold.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        for session in MacWindowHub.shared.sessions {
            if session.needsClosePrompt {
                session.window?.makeKeyAndOrderFront(nil)
            }
            if !session.allowWindowToClose() {
                return .terminateCancel
            }
        }
        return .terminateNow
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
    #if os(iOS)
    let audioFile: AudioFile
    #endif
    @FocusedValue(\.editorCommands) private var editorCommands
    /// The selected chapter's Art strip: hide the square it shows and use the next one.
    @FocusedValue(\.hideCurrentChapterArt) private var hideCurrentChapterArt
    #if os(macOS)
    /// The key window's episode. A focused value stored on `CastSnipApp` rebuilt the hover crash.
    @FocusedValue(\.editorSession) private var editorSession
    @FocusedValue(\.editorSessionToken) private var editorSessionToken
    @AppStorage(DebugSettings.showsMenuKey) private var showsDebugMenu = false
    #endif

    private var chapterAudio: AudioFile? {
        #if os(macOS)
        let _ = editorSessionToken
        return editorSession?.audioFile
        #else
        audioFile
        #endif
    }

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
                chapterAudio?.selectNeighbor(going: .previous)
            }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(chapterAudio?.podcast.chapters.isEmpty ?? true)
            Button("Next Chapter") {
                chapterAudio?.selectNeighbor(going: .next)
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(chapterAudio?.podcast.chapters.isEmpty ?? true)
            Divider()
            Button("Hide This Art") {
                hideCurrentChapterArt?()
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])
            .disabled(hideCurrentChapterArt == nil)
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
