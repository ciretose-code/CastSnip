//
//  MacEpisodeWindow.swift
//  CastSnip
//
//  One editing window on the Mac. Each window has its own episode. The iPad app does not use
//  this file: it keeps the single episode on CastSnipApp.
//

import AppKit
import AVFoundation
import OSLog
import SwiftUI
import UniformTypeIdentifiers

extension FocusedValues {
    @Entry var editorSession: EditorSession?
    @Entry var editorSessionToken: Int?
}

/// The open episode windows. Open requests ask here so a file already on screen comes forward
/// instead of being loaded a second time.
@MainActor
final class MacWindowHub {
    static let shared = MacWindowHub()

    private struct Entry {
        var session: EditorSession
        weak var window: NSWindow?
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    private var pendingURLs: [URL] = []
    private var claimedFirstWindow = false
    /// Set by the key window. `openWindow` has to be called from a view, so the window installs it.
    var openNewWindow: () -> Void = {}

    var sessions: [EditorSession] { entries.values.map(\.session) }

    func register(_ session: EditorSession) {
        let key = ObjectIdentifier(session)
        if entries[key] == nil {
            entries[key] = Entry(session: session, window: session.window)
        }
    }

    func unregister(_ session: EditorSession) {
        entries.removeValue(forKey: ObjectIdentifier(session))
    }

    func attach(_ window: NSWindow, to session: EditorSession) {
        let key = ObjectIdentifier(session)
        entries[key] = Entry(session: session, window: window)
    }

    /// The first window handles launch arguments and the update check. Later windows do not.
    func claimFirstWindow() -> Bool {
        if claimedFirstWindow { return false }
        claimedFirstWindow = true
        return true
    }

    func consumePendingURL() -> URL? {
        guard !pendingURLs.isEmpty else { return nil }
        return pendingURLs.removeFirst()
    }

    func openNewEmptyWindow() {
        openNewWindow()
    }

    /// Opens `url` in `session`'s window when that window is free, in a new window when it is
    /// already editing, or brings forward the window that already has the file.
    func open(_ url: URL, in session: EditorSession?) {
        let path = MacEpisodeRouting.path(of: url)
        let openPaths = entries.values.compactMap { $0.session.fileURL }.map(MacEpisodeRouting.path(of:))
        let decision = MacEpisodeRouting.decide(
            opening: path,
            currentPath: session?.fileURL.map(MacEpisodeRouting.path(of:)),
            currentIsOccupied: session?.isOccupied ?? true,
            openPaths: openPaths
        )
        switch decision {
        case .focusExisting:
            focus(path: path)
        case .replaceCurrent:
            guard let session else {
                pendingURLs.append(url)
                openNewWindow()
                return
            }
            session.request(.open(url))
        case .newWindow:
            pendingURLs.append(url)
            openNewWindow()
        }
    }

    private func focus(path: String) {
        guard let entry = entries.values.first(where: {
            $0.session.fileURL.map(MacEpisodeRouting.path(of:)) == path
        }) else { return }
        entry.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// One Mac window's episode: the file, the multitrack edit, and save / encode.
@MainActor
@Observable
final class EditorSession {
    var audioFile = AudioFile()
    var fileURL: URL?
    /// Bumped on every open, including the file that is already open, so the window reloads from disk.
    var documentReloadID = 0
    var workspace = Workspace()
    var pendingAction: CastSnipApp.PendingDocumentAction?
    var showDiscardAlert = false
    var showShortcutsHelp = false
    var showAutofillBrowser = false
    /// Read by the menus so they refresh when the episode changes.
    var menuToken = 0
    /// This window's chapter-art strips and page snapshotter. Cache and settings stay app-wide.
    @ObservationIgnored let chapterArt = ChapterArtModel.windowFinder()

    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored var closeGate: WindowCloseGate?
    @ObservationIgnored private let logger = Logger(subsystem: "com.castsnip", category: "App")

    var isOccupied: Bool {
        fileURL != nil || audioFile.hasUnsavedChanges || workspace.multitrack != nil
    }

    /// Quit asks about these. A clean window closes with the app.
    var needsClosePrompt: Bool {
        if audioFile.hasUnsavedChanges { return true }
        guard let multitrack = workspace.multitrack else { return false }
        return Self.multitrackNeedsConfirm(multitrack)
    }

    var windowTitle: String {
        guard let name = fileURL?.lastPathComponent else { return "CastSnip" }
        return audioFile.hasUnsavedChanges ? "\(name) — Edited" : name
    }

    var discardAlertTitle: String {
        switch pendingAction {
        case .close:
            return "Save changes before closing?"
        default:
            return "Save changes before opening another file?"
        }
    }

    var documentActions: DocumentActions {
        DocumentActions(
            save: { [weak self] in _ = self?.saveCurrentDocument() },
            encode: { [weak self] in self?.encodeToMP3() },
            exportAirchecks: { [weak self] in self?.exportAirchecks() }
        )
    }

    func touchMenu() {
        menuToken += 1
    }

    func syncWindowChrome() {
        window?.isDocumentEdited = audioFile.hasUnsavedChanges
        window?.representedURL = fileURL
        touchMenu()
    }

    func requestOpenFromPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.mp3, .wav, .aiff, .mpeg4Audio]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        MacWindowHub.shared.open(url, in: self)
    }

    func requestOpenRecent(_ url: URL) {
        if let resolved = SecurityScopedBookmarkStore.shared.resolveAndAccess(path: url.path) {
            MacWindowHub.shared.open(resolved, in: self)
        } else {
            MacWindowHub.shared.open(url, in: self)
        }
    }

    func requestClose() {
        if workspace.multitrack != nil {
            workspace.closeMultitrack()
            touchMenu()
            return
        }
        request(.close)
    }

    func request(_ action: CastSnipApp.PendingDocumentAction) {
        if audioFile.hasUnsavedChanges {
            pendingAction = action
            showDiscardAlert = true
        } else {
            perform(action)
        }
    }

    func perform(_ action: CastSnipApp.PendingDocumentAction) {
        switch action {
        case .open(let url):
            applyOpen(url)
        case .close:
            applyClose()
        }
    }

    func openSampleEpisode() {
        guard let url = SampleEpisode.url() else { return }
        MacWindowHub.shared.open(url, in: self)
    }

    /// Loads `url`; if another file was opened meanwhile, loads that one.
    func loadDocument(_ url: URL) async {
        await DocumentLoad.settle(url, wanted: { self.fileURL }, loaded: { self.audioFile.podcast.url }) { target in
            await self.audioFile.loadPodcast(from: target)
        }
        syncWindowChrome()
    }

    func applyOpen(_ url: URL) {
        SecurityScopedBookmarkStore.shared.rememberAndAccess(url)
        RecentFilesStore.shared.remember(url)
        var state = DocumentOpenState(fileURL: fileURL, reloadID: documentReloadID)
        state.open(url)
        fileURL = state.fileURL
        documentReloadID = state.reloadID
        syncWindowChrome()
    }

    func applyClose() {
        fileURL = nil
        audioFile.closeDocument()
        syncWindowChrome()
    }

    /// Save / Don't Save / Cancel while the window is closing or the app is quitting.
    func allowWindowToClose() -> Bool {
        if audioFile.hasUnsavedChanges {
            let alert = NSAlert()
            alert.messageText = "Do you want to save the changes you made?"
            alert.informativeText = "Your chapter and metadata edits will be lost if you don't save."
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Don't Save")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                if !saveCurrentDocument() { return false }
            case .alertSecondButtonReturn:
                break
            default:
                return false
            }
        }
        if let multitrack = workspace.multitrack {
            if Self.multitrackNeedsConfirm(multitrack) {
                var allowed = false
                PlatformDialog.confirm(
                    "Close this edit?",
                    message: "Your edit is saved. Reopen these tracks (or use Continue on the start screen) to pick up where you left off.",
                    confirm: "Close"
                ) { allowed = $0 }
                if !allowed { return false }
            }
            multitrack.saveReviewNow()
            multitrack.stop()
        }
        return true
    }

    private static func multitrackNeedsConfirm(_ multitrack: MultitrackEditorModel) -> Bool {
        let hasEdits = !(multitrack.plan?.edits.isEmpty ?? true)
        let hasSilence = !(multitrack.plan?.silenceMutes.isEmpty ?? true)
        return (hasEdits || hasSilence) && !multitrack.exported
    }

    @discardableResult
    func saveCurrentDocument() -> Bool {
        if let multitrack = workspace.multitrack {
            multitrack.saveNow()
            syncWindowChrome()
            return true
        }
        if audioFile.canSaveInPlace(to: fileURL) {
            return saveInPlace()
        }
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
        if let url = fileURL ?? audioFile.podcast.url, !AudioFile.isMP3(url) {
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
        let tagsCheckbox = ID3TaggingStore.shared.attachCheckbox(to: panel)
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        ID3TaggingStore.shared.apply(from: tagsCheckbox)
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
            syncWindowChrome()
        }
        return didWrite
    }

    @discardableResult
    func write(to url: URL, includeTags: Bool? = nil) -> Bool {
        do {
            let tagStore = ID3TaggingStore.shared
            _ = try audioFile.save(to: url, includeTags: includeTags ?? tagStore.includeTags)
            window?.isDocumentEdited = false
            workspace.summary.fileSaved(summary: audioFile.podcast.summary)
            touchMenu()
            return true
        } catch {
            logger.error("Save failed: \(error.localizedDescription)")
            audioFile.errorMessage = error.localizedDescription
            return false
        }
    }

    func confirmSilenceOrContinue() -> Bool {
        guard let message = SilenceDetector.warningMessage(for: audioFile, settings: .shared) else {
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
        guard let source = fileURL ?? audioFile.podcast.url else { return }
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
            panel.nameFieldStringValue = MixCache.freeName(panel.nameFieldStringValue, in: folder)
        }
        panel.title = "Encode to MP3"
        let show = ShowDefaultsStore.shared
        let tagging = ID3TaggingStore.shared
        let isShow = show.isShowFile(source.lastPathComponent)
        let sourceChannels = (try? AVAudioFile(forReading: source))
            .map { Int($0.fileFormat.channelCount) } ?? 2
        let start = EncodeBitrateStore.shared.initialFormat(
            sourceChannels: sourceChannels,
            showFormat: isShow ? show.encodeFormat : nil
        )
        let accessory = EncodeBitrateStore.shared.attachAccessory(to: panel, tagging: tagging, format: start)
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        let chosen = accessory.format
        if !isShow { EncodeBitrateStore.shared.apply(chosen) }
        tagging.apply(from: accessory.tagsCheckbox)
        beginEncode(from: source, to: dest, format: chosen)
    }

    func beginEncode(from source: URL, to dest: URL, format: EncodeFormat = EncodeFormat(bitrate: .kbps192, channels: .stereo, sampleRate: .source)) {
        let directory = dest.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        SecurityScopedBookmarkStore.shared.rememberAndAccess(dest)
        let host = window
        Task { @MainActor in
            await self.performEncode(from: source, to: dest, format: format, host: host)
        }
    }

    func performEncode(from source: URL, to dest: URL, format: EncodeFormat, host: NSWindow?) async {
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

        if let host {
            alert.beginSheetModal(for: host) { _ in }
        }
        defer {
            if let host { host.endSheet(alert.window) }
        }

        let includeTags = ID3TaggingStore.shared.includeTags
        let preparedTag = includeTags ? ID3Writer.tagData(for: audioFile.podcast) : nil
        let sourceReview = MixOrigin.review(for: source)
        let chapterOrigin = includeTags ? MetadataChapterBaseline.forEncoding(audioFile, source: source) : nil
        do {
            let written = try await PodcastEncoder.encode(
                from: source,
                to: dest,
                includeTags: includeTags,
                preparedTag: preparedTag,
                bitrateKbps: rate.rawValue,
                channels: format.channels,
                sampleRate: format.sampleRate,
                progress: { value in
                    DispatchQueue.main.async { bar.doubleValue = value }
                }
            )
            MixOrigin.carry(from: source, to: written, chapters: chapterOrigin, includesChapters: chapterOrigin != nil,
                            sourceReview: sourceReview)
            try await workspace.chapterTitles.carryOver(from: source, to: written)
            workspace.summary.fileSaved(summary: audioFile.podcast.summary)
            fileURL = written
            await audioFile.loadPodcast(from: written)
            RecentFilesStore.shared.remember(written)
            syncWindowChrome()
            if let message = EncodeCopy.aacFallbackMessage(for: written) {
                audioFile.errorMessage = message
            }
        } catch {
            logger.error("Encode failed: \(error.localizedDescription)")
            audioFile.errorMessage = error.localizedDescription
        }
    }

    func exportAirchecks() {
        guard let source = fileURL ?? audioFile.podcast.url else { return }
        let chapters = AircheckExporter.chaptersToExport(
            selected: Array(audioFile.selectedChapters),
            all: audioFile.podcast.chapters
        )
        guard !chapters.isEmpty else {
            audioFile.errorMessage = "No chapters to export. Select a chapter or give chapters a title."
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
                self.logger.error("Aircheck export failed: \(error.localizedDescription)")
                self.audioFile.errorMessage = error.localizedDescription
            }
        }
    }
}

/// Forwards SwiftUI's window delegate and asks the session before the window closes.
final class WindowCloseGate: NSObject, NSWindowDelegate {
    weak var session: EditorSession?
    weak var forward: NSWindowDelegate?

    init(session: EditorSession, forward: NSWindowDelegate?) {
        self.session = session
        self.forward = forward
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard session?.allowWindowToClose() ?? true else { return false }
        if let forward, forward.responds(to: #selector(NSWindowDelegate.windowShouldClose(_:))) {
            return forward.windowShouldClose?(sender) ?? true
        }
        return true
    }

    override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) { return true }
        return forward?.responds(to: aSelector) ?? false
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        forward
    }
}

/// Reports the SwiftUI window so the session can mark it edited and bring it forward.
struct MacWindowAnchor: NSViewRepresentable {
    var onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { [weak view] in
            if let window = view?.window { onWindow(window) }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            if let window = nsView?.window { onWindow(window) }
        }
    }
}

private struct HostWindowWidthKey: EnvironmentKey {
    static let defaultValue: () -> CGFloat = { 0 }
}

extension EnvironmentValues {
    /// The width of the window hosting a view; 0 until the window is attached.
    var hostWindowWidth: () -> CGFloat {
        get { self[HostWindowWidthKey.self] }
        set { self[HostWindowWidthKey.self] = newValue }
    }
}

/// The Mac editor. A `WindowGroup` creates one of these per window, and the `@State` session
/// belongs to that window.
struct MacEpisodeWindow: View {
    /// `openWindow(id:value:)` uses a new value for each window, so a second call does not
    /// just bring the first window forward.
    static let id = "episode"
    @State private var session = EditorSession()
    @Environment(\.openWindow) private var openWindow
    #if OPEN_SOURCE
    var releaseChecks: ReleaseCheckManager
    #endif

    var body: some View {
        ContentView(documentURL: session.fileURL)
            .environment(session.audioFile)
            .environment(session.workspace)
            .environment(session.chapterArt)
            .environment(\.openPodcast, { MacWindowHub.shared.open($0, in: session) })
            .environment(\.openPodcastPanel, { session.requestOpenFromPanel() })
            .environment(\.documentActions, session.documentActions)
            .environment(\.hostWindowWidth, { session.window?.frame.width ?? 0 })
            .frame(minWidth: 900, maxWidth: .infinity, minHeight: 500, maxHeight: .infinity)
            .navigationTitle(session.windowTitle)
            .dialogHost()
            .filePickerHost()
            .focusedSceneValue(\.editorSession, session)
            .focusedSceneValue(\.editorSessionToken, session.menuToken)
            .background(MacWindowAnchor { window in
                if window.delegate !== session.closeGate {
                    let gate = WindowCloseGate(session: session, forward: window.delegate)
                    session.closeGate = gate
                    window.delegate = gate
                }
                guard session.window !== window else { return }
                session.window = window
                MacWindowHub.shared.attach(window, to: session)
                session.syncWindowChrome()
            })
            .onAppear {
                MacWindowHub.shared.openNewWindow = { openWindow(id: MacEpisodeWindow.id, value: UUID()) }
            }
            .onChange(of: session.audioFile.hasUnsavedChanges) { _, _ in
                session.syncWindowChrome()
            }
            .onChange(of: session.fileURL) { _, _ in
                session.syncWindowChrome()
            }
            .onChange(of: session.workspace.multitrack != nil) { _, _ in
                session.touchMenu()
            }
            .onChange(of: session.audioFile.podcast.chapters.count) { _, _ in
                session.touchMenu()
            }
            .onChange(of: session.documentReloadID) { _, reloadID in
                guard reloadID > 0, let url = session.fileURL else { return }
                Task { await session.loadDocument(url) }
            }
            .task {
                MacWindowHub.shared.register(session)
                let isFirst = MacWindowHub.shared.claimFirstWindow()
                if let pending = MacWindowHub.shared.consumePendingURL() {
                    session.applyOpen(pending)
                } else if isFirst, let url = UITestLaunchArguments().resolvedOpenURL() {
                    session.applyOpen(url)
                }
                #if OPEN_SOURCE
                if isFirst {
                    releaseChecks.startAutomaticChecks()
                }
                #endif
                #if DEBUG
                if isFirst {
                    let args = ProcessInfo.processInfo.arguments
                    if let i = args.firstIndex(of: "-multitrackModel"), args.count > i + 1 {
                        try? AutoEditModelStore.shared.install(from: URL(fileURLWithPath: args[i + 1]))
                    }
                    if let i = args.firstIndex(of: "-multitrackTracks"), args.count > i + 2 {
                        session.workspace.openHostTracks([
                            URL(fileURLWithPath: args[i + 1]),
                            URL(fileURLWithPath: args[i + 2])
                        ])
                        if args.contains("-multitrackAutoEdit"), let multitrack = session.workspace.multitrack {
                            while multitrack.plan == nil { try? await Task.sleep(nanoseconds: 200_000_000) }
                            multitrack.autoEditAll()
                        }
                    }
                }
                #endif
                if let url = session.fileURL {
                    await session.loadDocument(url)
                }
            }
            .onDisappear {
                MacWindowHub.shared.unregister(session)
            }
            .alert(session.discardAlertTitle, isPresented: Bindable(session).showDiscardAlert) {
                Button("Save") {
                    if session.saveCurrentDocument(), let pending = session.pendingAction {
                        session.perform(pending)
                    }
                    session.pendingAction = nil
                }
                Button("Don't Save", role: .destructive) {
                    if let pending = session.pendingAction {
                        session.perform(pending)
                    }
                    session.pendingAction = nil
                }
                Button("Cancel", role: .cancel) {
                    session.pendingAction = nil
                }
            } message: {
                Text("Your chapter and metadata edits will be lost if you don't save.")
            }
            .alert("Keyboard Shortcuts", isPresented: Bindable(session).showShortcutsHelp) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(KeyboardShortcutsHelp.text)
            }
            .sheet(isPresented: Bindable(session).showAutofillBrowser) {
                AutofillMemoryView()
            }
    }
}

/// File, episode, and help commands for the key window. Kept off `CastSnipApp` so the focused
/// session is not captured by the window's environment closures.
struct MacDocumentCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.editorSession) private var editorSession
    @FocusedValue(\.editorSessionToken) private var editorSessionToken

    var body: some Commands {
        let session = editorSession
        let _ = editorSessionToken
        let _ = installOpener()
        CommandGroup(replacing: .newItem) {
            Button("New") {
                session?.requestClose()
            }
            // ⌘N adds a chapter. New Window stays on the menu without that shortcut.
            Button("New Window") {
                MacWindowHub.shared.openNewEmptyWindow()
            }
            Button("Open...") {
                if let session {
                    session.requestOpenFromPanel()
                } else {
                    MacWindowHub.shared.openNewEmptyWindow()
                }
            }
            .keyboardShortcut("o", modifiers: .command)
        }

        CommandGroup(after: .newItem) {
            Button("New Multitrack Edit…") { session?.workspace.chooseHostTracks() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("Back to Multitrack Edit") {
                if let session, let url = session.audioFile.podcast.url, let saved = session.workspace.savedEdit(forFile: url) {
                    session.workspace.backToEdit(saved, audioFile: session.audioFile, file: session.fileURL)
                }
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(session?.workspace.multitrack != nil
                      || session?.audioFile.podcast.url.flatMap { session?.workspace.savedEdit(forFile: $0) } == nil)
            Menu("Continue Multitrack Edit") {
                let saved = MultitrackEditorModel.savedEdits()
                if saved.isEmpty {
                    Button("No Saved Edits") {}.disabled(true)
                } else {
                    ForEach(saved.prefix(10)) { edit in
                        Button("\(edit.title) — \(edit.log.updated.formatted(date: .abbreviated, time: .shortened))") {
                            session?.workspace.continueEdit(edit)
                        }
                    }
                }
            }
            .disabled(session?.workspace.multitrack != nil)
            Button((session?.workspace.multitrack.map { $0.notes == nil } ?? (session?.workspace.chapterTitles.notes == nil))
                   ? "Attach Episode Notes…" : "Replace Episode Notes…") {
                if let multitrack = session?.workspace.multitrack {
                    multitrack.chooseNotesFile()
                } else if let session {
                    session.workspace.chapterTitles.chooseNotesFile(chapterURLs: session.audioFile.podcast.chapters.map(\.url))
                }
            }
            .keyboardShortcut("a", modifiers: [.command, .option])
            .disabled(session?.workspace.multitrack.map { $0.plan == nil || $0.isBusy } ?? (session?.audioFile.podcast.url == nil))
            Menu("Open Recent") {
                let recent = RecentFilesStore.shared
                if recent.paths().isEmpty {
                    Button("No Recent Files") {}
                        .disabled(true)
                } else {
                    ForEach(recent.urls(), id: \.path) { url in
                        Button(url.lastPathComponent) {
                            if let session {
                                session.requestOpenRecent(url)
                            } else {
                                MacWindowHub.shared.open(url, in: nil)
                            }
                        }
                    }
                    Divider()
                    Button("Clear Menu") { recent.clear() }
                }
            }
        }

        CommandGroup(replacing: .saveItem) {
            Button("Save") { _ = session?.saveCurrentDocument() }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(session?.workspace.multitrack == nil && session?.fileURL == nil && session?.audioFile.hasUnsavedChanges != true)
            Button("Save As...") { _ = session?.saveAs() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
            Toggle(ID3TaggingStore.checkboxTitle, isOn: Bindable(ID3TaggingStore.shared).includeTags)
                .help(ID3TaggingStore.checkboxHelp)
            Button("Encode to MP3…") { session?.encodeToMP3() }
                .disabled(session?.fileURL == nil && session?.audioFile.podcast.url == nil)
            Button("Export Chapter Clips…") { session?.exportAirchecks() }
                .disabled(session?.fileURL == nil && session?.audioFile.podcast.url == nil)
            Button("Close Episode") { session?.requestClose() }
                .disabled(session?.fileURL == nil && session?.audioFile.hasUnsavedChanges != true)
        }

        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") { session?.showShortcutsHelp = true }
            Button("Open Sample Episode") { session?.openSampleEpisode() }
            Button("CastSnip Website") {
                if let url = URL(string: "https://castsnip.com") { PlatformWorkspace.open(url) }
            }
            Button(HelpCredits.menuTitle) { PlatformWorkspace.open(HelpCredits.lameURL) }
            Button(AutofillMemoryCopy.browseMenu) { session?.showAutofillBrowser = true }
        }
    }

    /// Menus are built outside the window, so this is what keeps `openWindow` reachable.
    private func installOpener() -> Bool {
        MacWindowHub.shared.openNewWindow = { openWindow(id: MacEpisodeWindow.id, value: UUID()) }
        return true
    }
}
