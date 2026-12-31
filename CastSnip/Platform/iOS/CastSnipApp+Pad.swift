//
//  CastSnipApp+Pad.swift
//  CastSnip (iPad)
//
//  The iPad side of the app shell: files arrive by Open in… / Share / the Files picker and
//  are copied into the Imported list; Save, Encode and Export Chapter Clips write into
//  Documents/Exports and offer the share sheet; work is saved when the app goes to the
//  background, and the open multitrack edit or last episode reopens after the app ends.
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
    var document = DocumentOpenState()
    let imports: ImportedFilesStore
    let dialogs: DialogCenter
    let bookmarks: SecurityScopedBookmarkStore
    let recentFiles: RecentFilesStore
    let shareEncodedOutput: @MainActor ([URL]) -> Void

    init(imports: ImportedFilesStore = .shared, dialogs: DialogCenter = .shared,
         bookmarks: SecurityScopedBookmarkStore = .shared, recentFiles: RecentFilesStore = .shared,
         shareEncodedOutput: @escaping @MainActor ([URL]) -> Void = { PlatformWorkspace.revealOrShare($0) }) {
        self.imports = imports
        self.dialogs = dialogs
        self.bookmarks = bookmarks
        self.recentFiles = recentFiles
        self.shareEncodedOutput = shareEncodedOutput
    }

    var showSettings = false
    /// The Encode options sheet (format and tags), before encoding.
    var encodeOptions: EncodeOptions?
    @MainActor
    @Observable
    final class ExportJob {
        let title: String
        var progress: Double = 0

        init(title: String) { self.title = title }
    }

    /// Show the most recently started job until it finishes, then return to any earlier job.
    private var exportJobs: [ExportJob] = []
    var progressTitle: String? { exportJobs.last?.title }
    var progress: Double { exportJobs.last?.progress ?? 0 }

    func beginExport(_ title: String) -> ExportJob {
        let job = ExportJob(title: title)
        exportJobs.append(job)
        return job
    }

    func endExport(_ job: ExportJob) {
        exportJobs.removeAll { $0 === job }
    }

    var aircheckExport: AircheckExporter.FolderExport?
    /// A short note at the bottom of the window (an import, a background interruption).
    var note: String?
    struct Episode {
        let document: DocumentOpenState
        let podcast: Podcast
    }

    struct LeaveQuestion {
        let id = UUID()
        let episode: Episode
        let action: CastSnipApp.PendingDocumentAction
        let failure: String
        let outputWarning: String?
    }

    var leaveQuestion: LeaveQuestion?
    var pendingDiscard: UUID?
    /// Keep edits to a resolved review's host as a draft until the episode changes.
    var keepsReviewHostDraft = false
    /// A leave-dialog Save waiting on an encode.
    let saveByEncoding = SaveByEncoding()

    struct EncodeOptions: Identifiable {
        let id = UUID()
        let source: URL
        let requiresTags: Bool
        let isSaveAs: Bool
        var format: EncodeFormat
        var includeTags: Bool
        var isShowFile: Bool
        /// The source episode's metadata can change while the sheet is open.
        var sourcePodcast: Podcast? = nil

        var tagsFooter: String {
            let help = requiresTags ? "ID3 tags keep your chapter and metadata edits in the MP3"
                : ID3TaggingStore.checkboxHelp
            let hasTagContent = sourcePodcast.map { !$0.chapters.isEmpty || $0.logo != nil || !$0.summary.isEmpty } ?? false
            let warning = hasTagContent && !includeTags
                ? " With ID3 tags off, the MP3 will have no chapters, art or summary." : ""
            return help + "." + warning + " The MP3 is saved in Files › On My iPad › CastSnip › Exports."
        }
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
        noteIncomingFile()
        Task {
            do {
                let copy = try await pad.imports.importFile(url)
                switch PadNavigation.incoming(copy) {
                case .openInEditor(let file):
                    pad.imports.highlighted = nil
                    leaveEpisode(then: .open(file))
                case .showInImported(let file):
                    pad.imports.highlighted = file
                    pad.show("Imported \(file.lastPathComponent)")
                    leaveEpisode(then: .close)
                }
            } catch is CancellationError {
                // The import was cancelled from the Imported list.
            } catch {
                pad.imports.lastError = error.localizedDescription
                pad.show(error.localizedDescription)
            }
        }
    }

    func noteIncomingFile() {
        workspace.restoreGate.noteIncoming()
        if !cancelLaunchRestore() { workspace.cancelTrackReopen() }
    }

    /// The Episodes button: back to the start screen and the Imported list.
    func padShowEpisodes() {
        if cancelLaunchRestore() { return }
        leaveEpisode(then: .close)
    }

    /// Leave the open episode after saving its MP3 or keeping its draft.
    @discardableResult
    func leaveEpisode(then action: PendingDocumentAction) -> Task<Void, Never>? {
        workspace.closeMultitrack(confirm: false)
        guard workspace.multitrack == nil else { return nil }
        return requestEpisodeLeave(then: action, allowAutosave: true)
    }

    private func requestEpisodeLeave(then action: PendingDocumentAction, allowAutosave: Bool,
                                     outputWarning: String? = nil) -> Task<Void, Never>? {
        let load = padRoute.requestLeave(then: action, canAutosave: allowAutosave && canAutosave, autosave: { autosave() }) { failure in
            pad.leaveQuestion = .init(episode: currentEpisode, action: action, failure: failure, outputWarning: outputWarning)
        }
        return reportOutputWarning(outputWarning, after: load)
    }

    var showDiscardAlert: Bool { pad.leaveQuestion != nil }

    private var currentEpisode: PadAppState.Episode {
        .init(document: pad.document, podcast: podcastAudioFile.podcast)
    }

    private func isCurrent(_ episode: PadAppState.Episode) -> Bool {
        pad.document == episode.document && podcastAudioFile.podcast === episode.podcast
    }

    func cancelLeaveQuestion(_ question: PadAppState.LeaveQuestion) {
        if pad.leaveQuestion?.id == question.id { pad.leaveQuestion = nil }
    }

    func answerLeaveQuestion(_ question: PadAppState.LeaveQuestion, save: Bool) {
        guard pad.leaveQuestion?.id == question.id else { return }
        cancelLeaveQuestion(question)
        guard isCurrent(question.episode) else { return }
        let perform: (PendingDocumentAction) -> Void = { action in
            self.reportOutputWarning(question.outputWarning, after: self.padRoute.perform(action))
        }
        if save {
            padSave { saved in
                guard saved, self.isCurrent(question.episode) else { return }
                perform(question.action)
                SessionRestore.save(after: question.action, defaults: self.workspace.defaults)
            }
        } else {
            Self.leaveWithoutSaving(question.action, audioFile: podcastAudioFile, drafts: pad.imports.drafts,
                                     dialogs: pad.dialogs, perform: perform)
        }
    }

    /// A multitrack edit can cover the metadata editor while its episode stays loaded.
    func withKeptEpisodeEdits(_ action: @escaping () -> Void) {
        guard let failure = padRoute.leaveFailure(canAutosave: canAutosave, autosave: { autosave() }) else {
            pad.leaveQuestion = nil
            pad.pendingDiscard = nil
            action()
            return
        }
        let episode = currentEpisode
        PlatformDialog.confirm("Couldn’t keep unsaved edits", message: failure, confirm: "Retry", style: .warning) { retry in
            guard retry, self.isCurrent(episode) else { return }
            self.withKeptEpisodeEdits(action)
        }
    }

    func padChooseHostTracks(picker: FilePickerCenter = .shared) {
        workspace.chooseHostTracks(picker: picker, beforeOpening: withKeptEpisodeEdits)
    }

    func padBackToMultitrack(_ saved: MultitrackEditorModel.SavedEdit) {
        reopenMultitrack(saved, returningChapters: true)
    }

    func padContinueMultitrack(_ saved: MultitrackEditorModel.SavedEdit) {
        reopenMultitrack(saved, returningChapters: false)
    }

    private func reopenMultitrack(_ saved: MultitrackEditorModel.SavedEdit, returningChapters: Bool) {
        workspace.cancelTrackReopen()
        let episode = currentEpisode
        @MainActor func check(overlaps: Bool = false) -> Bool {
            guard isCurrent(episode), workspace.multitrack == nil else { return false }
            if overlaps { pad.keepsReviewHostDraft = true }
            guard let failure = padRoute.leaveFailure(canAutosave: canAutosave, autosave: { autosave() }) else {
                return true
            }
            pad.dialogs.present(DialogRequest(title: "Couldn’t keep unsaved edits", message: failure, style: .warning,
                                              choices: [.init(title: "Retry", role: nil), .init(title: "Cancel", role: .cancel)]) { answer in
                guard answer == 0, self.isCurrent(episode) else { return }
                self.reopenMultitrack(saved, returningChapters: returningChapters)
            })
            return false
        }
        // Defer MP3 writes until we know which files the review will reopen.
        if !canAutosave, !check() { return }
        let beforeOpening: @MainActor @Sendable ([URL]) -> Bool = { urls in
            let overlaps = self.autosaveURL.map { file in
                urls.contains { $0.resolvingSymlinksInPath() == file.resolvingSymlinksInPath() }
            } ?? false
            guard check(overlaps: overlaps) else { return false }
            self.pad.leaveQuestion = nil
            self.pad.pendingDiscard = nil
            return true
        }
        if returningChapters {
            workspace.backToEdit(saved, audioFile: podcastAudioFile, file: fileURL, beforeOpening: beforeOpening)
        } else {
            workspace.continueEdit(saved, beforeOpening: beforeOpening)
        }
    }

    func padDiscardEdits() {
        guard workspace.multitrack == nil, podcastAudioFile.hasUnsavedChanges,
              !podcastAudioFile.isLoading, podcastAudioFile.readOnlyReason == nil, autosaveURL != nil,
              pad.pendingDiscard == nil else { return }
        workspace.cancelTrackReopen()
        let episode = currentEpisode
        let id = UUID()
        pad.pendingDiscard = id
        pad.dialogs.present(DialogRequest(title: "Discard edits?",
                                          message: "This will delete your kept edits and reload the metadata from the file.",
                                          style: .warning, choices: [.init(title: "Discard Edits", role: .destructive),
                                                                    .init(title: "Cancel", role: .cancel)]) { answer in
            guard self.pad.pendingDiscard == id else { return }
            self.pad.pendingDiscard = nil
            guard answer == 0, self.isCurrent(episode), self.workspace.multitrack == nil else { return }
            self.padRoute.discardAndReload()
        })
    }

    /// A file picked or dropped: copy it in the background (unless it's already ours), then open it.
    func importAndOpen(_ url: URL) {
        if !cancelLaunchRestore() { workspace.cancelTrackReopen() }
        if pad.imports.contains(url) || Self.isOwnFile(url) { request(.open(url)); return }
        Task {
            do {
                request(.open(try await pad.imports.importFile(url)))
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
            || path.hasPrefix(MixCache.directory.standardizedFileURL.path + "/")
    }

    // MARK: Lifecycle

    /// The window's open route (see `DocumentLoad.Route`).
    var padRoute: DocumentLoad.Route {
        DocumentLoad.Route(document: { pad.document },
                           setDocument: {
                               pad.leaveQuestion = nil
                               pad.pendingDiscard = nil
                               pad.keepsReviewHostDraft = false
                               if let options = pad.encodeOptions, options.requiresTags {
                                   pad.saveByEncoding.finish(options.id, saved: false)
                                   pad.encodeOptions = nil
                               }
                               pad.document = $0
                           },
                           audioFile: podcastAudioFile, drafts: pad.imports.drafts, dialogs: pad.dialogs,
                           remember: { url in
                               pad.bookmarks.rememberAndAccess(url)
                               recentFiles.remember(url)
                           }, defaults: workspace.defaults)
    }

    func sceneChanged(_ phase: ScenePhase) {
        switch phase {
        case .background:
            // Record the episode and playhead before a draft write that iPadOS may interrupt.
            SessionRestore.save(window: fileURL, audioFile: podcastAudioFile, defaults: workspace.defaults)
            keepUnsavedEdits()
        case .active:
            pad.imports.drafts.askAboutChangedFile(podcastAudioFile, dialogs: pad.dialogs)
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
        return write(to: url, includeTags: true, autosaving: true) { tag in
            pad.aircheckExport?.didSaveTags(tag, to: url)
        }
    }

    /// The loaded episode's own file, while the window is still on it (see `PadNavigation.autosaveTarget`).
    var autosaveURL: URL? {
        PadNavigation.autosaveTarget(window: fileURL, loaded: podcastAudioFile.podcast.url)
    }

    /// The open file is the app's own MP3 copy, so edits can be written into it without asking.
    var canAutosave: Bool {
        guard pad.pendingDiscard == nil, !pad.keepsReviewHostDraft,
              workspace.trackReopenTask == nil, let url = autosaveURL else { return false }
        if let model = workspace.multitrack,
           model.trackURLs.contains(where: { $0.resolvingSymlinksInPath() == url.resolvingSymlinksInPath() }) { return false }
        return (pad.imports.contains(url) || Self.isOwnFile(url)) && podcastAudioFile.canSaveInPlace(to: url)
    }

    /// The end of the launch grace period: go back to what was open, unless the launch opened
    /// something else. In that case the recorded edit is no longer the last thing open.
    func restoreAfterLaunch(route: DocumentLoad.Route? = nil) {
        let route = route ?? padRoute
        let gate = workspace.restoreGate
        guard !gate.decided else { return }
        let somethingOpen = route.document().fileURL != nil || route.audioFile.podcast.url != nil || workspace.multitrack != nil
        guard gate.shouldRestore(somethingOpen: somethingOpen) else {
            if workspace.multitrack == nil { SessionRestore.saveMultitrack(nil, defaults: workspace.defaults) }
            return
        }
        switch gate.loading {
        case .edit:
            if !workspace.reopenLastEdit() { gate.finish(.edit) }
        case .episode:
            guard let load = route.restoreSession(hasMultitrack: false, defaults: workspace.defaults) else {
                gate.finish(.episode)
                return
            }
            Task { @MainActor in
                await load.value
                guard gate.loading == .episode else { return }
                if route.audioFile.podcast.file == nil { route.close() }
                gate.finish(.episode)
            }
        case nil:
            break
        }
    }

    /// Closes a launch restore and invalidates any result that has yet to arrive.
    func cancelLaunchRestore() -> Bool {
        let gate = workspace.restoreGate
        guard let loading = gate.loading else { return false }
        gate.cancel()
        switch loading {
        case .edit: workspace.closeMultitrack(confirm: false)
        case .episode: applyClose()
        }
        SessionRestore.saveMultitrack(nil, defaults: workspace.defaults)
        SessionRestore.save(url: nil, playhead: 0, defaults: workspace.defaults)
        return true
    }

    /// Keeps a draft when the episode's edits can't be written into the audio file. The draft is
    /// complete on disk before this returns.
    func keepUnsavedEdits() {
        podcastAudioFile.commitPendingChapterTime()
        guard podcastAudioFile.hasUnsavedChanges else { return }
        if !showDiscardAlert, canAutosave, autosave() { return }
        let drafts = pad.imports.drafts
        let outcome = drafts.keepWhileBackgrounding(podcastAudioFile, window: fileURL)
        if case .failed(let why) = outcome { logger.error("Unsaved edits not kept: \(why)") }
        drafts.reportCheckpoint(outcome, in: podcastAudioFile)
    }

    // MARK: Save, Save As

    /// Save writes tags into an MP3 after the long-silence check. A Save before leaving
    /// waits for a tagged MP3 if the episode needs encoding first.
    func padSave(done: ((Bool) -> Void)? = nil) {
        workspace.cancelTrackReopen()
        if let multitrack = workspace.multitrack {
            // Ordinary Save targets the review. The leave alert is asking about the episode behind it.
            guard let done else { multitrack.saveNow(); return }
            workspace.closeMultitrack(confirm: false)
            guard workspace.multitrack == nil else { done(false); return }
        }
        podcastAudioFile.commitPendingChapterTime()
        guard let url = fileURL ?? podcastAudioFile.podcast.url else { done?(false); return }
        let episode = currentEpisode
        guard podcastAudioFile.canSaveInPlace(to: url) else {
            showEncodeOptions(for: url, onSave: done)
            return
        }
        confirmSilence { go in
            guard go, self.isCurrent(episode) else { done?(false); return }
            self.workspace.cancelTrackReopen()
            let written = self.write(to: url, includeTags: true)
            done?(written)
        }
    }

    /// Save As: a tagged copy in Exports, then the share sheet.
    func padSaveAs() {
        podcastAudioFile.commitPendingChapterTime()
        guard let source = fileURL ?? podcastAudioFile.podcast.url else { return }
        guard AudioFile.isMP3(source) else { showEncodeOptions(for: source, isSaveAs: true); return }
        confirmSilence { go in
            guard go, self.autosaveURL?.standardizedFileURL == source.standardizedFileURL else { return }
            do {
                let drafts = self.pad.imports.drafts
                let requested = ExportsFolder.url.appendingPathComponent(source.deletingPathExtension().lastPathComponent + ".mp3")
                let (dest, result) = try self.padRoute.saveCopy(from: source, to: requested)
                if let failure = result.resolutionError { drafts.offerResolutionRetry(failure, in: self.pad.dialogs) }
                self.workspace.summary.fileSaved(summary: self.podcastAudioFile.podcast.summary)
                self.recentFiles.remember(dest)
                self.pad.shareEncodedOutput([dest])
            } catch {
                self.logger.error("Save failed: \(error.localizedDescription)")
                self.podcastAudioFile.errorMessage = error.localizedDescription
            }
        }
    }

    /// The Share button: Save As… for an MP3, Encode to MP3… for anything else. Nil without a
    /// loaded file and while a load, encode or export is running.
    var padShare: (() -> Void)? {
        guard let url = autosaveURL, podcastAudioFile.podcast.file != nil,
              !podcastAudioFile.isLoading, pad.progressTitle == nil else { return nil }
        if AudioFile.isMP3(url) { return { padSaveAs() } }
        return { padEncodeOptions() }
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

    private func showEncodeOptions(for source: URL, isSaveAs: Bool = false, onSave: ((Bool) -> Void)? = nil) {
        // The window names a new file before its metadata replaces the previous episode's.
        guard !podcastAudioFile.isLoading, autosaveURL != nil else { onSave?(false); return }
        let show = ShowDefaultsStore.shared
        let isShow = show.isShowFile(source.lastPathComponent)
        let sourceChannels = (try? AVAudioFile(forReading: source)).map { Int($0.fileFormat.channelCount) } ?? 2
        let start = encodeBitrate.initialFormat(sourceChannels: sourceChannels, showFormat: isShow ? show.encodeFormat : nil)
        let options = PadAppState.EncodeOptions(source: source, requiresTags: onSave != nil, isSaveAs: isSaveAs, format: start,
                                                includeTags: onSave != nil || tagging.includeTags, isShowFile: isShow,
                                                sourcePodcast: podcastAudioFile.podcast)
        if let onSave { pad.saveByEncoding.begin(options.id, done: onSave) }
        pad.encodeOptions = options
    }

    func padEncode(_ options: PadAppState.EncodeOptions) {
        guard pad.encodeOptions?.id == options.id else { return }
        let saveID = options.requiresTags ? options.id : nil
        if let saveID, !pad.saveByEncoding.encodeStarted(saveID) { return }
        pad.encodeOptions = nil
        padEncode(format: options.format, includeTags: options.includeTags, source: options.source,
                  saveID: saveID, isSaveAs: options.isSaveAs)
    }

    /// Encodes into Exports and offers the share sheet. If the system stops the encode in
    /// the background, it starts again on return.
    func padEncode(format: EncodeFormat, includeTags: Bool, source: URL? = nil, saveID: UUID? = nil,
                   isSaveAs: Bool = false) {
        let episode = currentEpisode
        let podcast = episode.podcast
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
            let audioFile = self.podcastAudioFile
            guard self.isCurrent(episode), podcast.file != nil, !audioFile.isLoading,
                  PadNavigation.autosaveTarget(window: self.fileURL, loaded: podcast.url)?.standardizedFileURL
                    == source.standardizedFileURL else {
                self.pad.saveByEncoding.finish(saveID, saved: false)
                return
            }
            audioFile.commitPendingChapterTime()
            let snapshot = includeTags ? pad.imports.drafts.encodeSnapshot(for: audioFile, source: source) : nil
            if includeTags, snapshot == nil {
                audioFile.errorMessage = EditDrafts.SaveError.draftUnresolved.localizedDescription
                self.pad.saveByEncoding.finish(saveID, saved: false)
                return
            }
            let sourceReview = MixOrigin.review(for: source)
            let chapterOrigin = snapshot == nil ? nil : MetadataChapterBaseline.forEncoding(audioFile, source: source)
            self.runEncode(from: source, format: format, episode: episode, snapshot: snapshot,
                           chapterOrigin: chapterOrigin, sourceReview: sourceReview, saveID: saveID, isSaveAs: isSaveAs)
        }
    }

    private func runEncode(from source: URL, format: EncodeFormat, episode: PadAppState.Episode,
                           snapshot: EditDrafts.EncodeSnapshot?, chapterOrigin: MetadataChapterBaseline?,
                           sourceReview: String?, saveID: UUID?, isSaveAs: Bool) {
        let podcast = episode.podcast
        let name = source.deletingPathExtension().lastPathComponent + ".mp3"
        let dest = isSaveAs ? ExportsFolder.url.appendingPathComponent(name) : (try? ExportsFolder.destination(for: name))
        guard let dest else {
            pad.saveByEncoding.finish(saveID, saved: false)
            return
        }
        let exportJob = pad.beginExport("Encoding \(name)…")
        var job: BackgroundWork.Job?
        var outputWritten = false
        let work = Task { @MainActor in
            var success = false
            defer {
                pad.endExport(exportJob)
                if let job { BackgroundWork.shared.end(job, success: success) }
            }
            do {
                let drafts = pad.imports.drafts
                let written = try await ExportsFolder.writeAtomically(to: dest, avoidingDrafts: isSaveAs ? drafts : nil) { temp in
                    try await PodcastEncoder.encode(from: source, to: temp, includeTags: snapshot != nil, preparedTag: snapshot?.tag,
                                                    bitrateKbps: format.bitrate.rawValue, channels: format.channels,
                                                    sampleRate: format.sampleRate,
                                                    progress: { value in
                                                        Task { @MainActor in
                                                            exportJob.progress = value
                                                            if let job { BackgroundWork.shared.report(job, fraction: value) }
                                                        }
                                                    })
                }
                outputWritten = true
                MixOrigin.carry(from: source, to: written, chapters: chapterOrigin, includesChapters: chapterOrigin != nil,
                                sourceReview: sourceReview)
                try await workspace.chapterTitles.carryOver(from: source, to: written)
                success = true
                if isCurrent(episode) { podcastAudioFile.commitPendingChapterTime() }
                let openingOutput = isCurrent(episode)
                    && (fileURL ?? podcast.url)?.standardizedFileURL == source.standardizedFileURL
                    && (snapshot.map { drafts.isCurrent($0, in: podcastAudioFile) } ?? true)
                    && !showDiscardAlert && pad.saveByEncoding.canOpenOutput(for: saveID)
                let resolutionError = drafts.encodeFinished(snapshot, written: written, openingOutput: openingOutput)
                pad.imports.encodesFinished += 1
                if let resolutionError { drafts.offerResolutionRetry(resolutionError, in: pad.dialogs) }
                guard openingOutput else {
                    recentFiles.remember(written)
                    pad.shareEncodedOutput([written])
                    pad.saveByEncoding.finish(saveID, saved: false)
                    return
                }
                workspace.summary.fileSaved(summary: podcast.summary)
                if saveID != nil, snapshot != nil, AudioFile.isMP3(written) {
                    // A Save before leaving completes against the source episode.
                    recentFiles.remember(written)
                    pad.shareEncodedOutput([written])
                    pad.saveByEncoding.finish(saveID, written: written, includeTags: true)
                    return
                }
                let load = openEncodedOutput(written)
                if !AudioFile.isMP3(written) {
                    await load?.value
                }
                pad.shareEncodedOutput([written])
                pad.saveByEncoding.finish(saveID, written: written, includeTags: snapshot != nil)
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
                                              self.runEncode(from: source, format: format, episode: episode,
                                                             snapshot: snapshot, chapterOrigin: chapterOrigin,
                                                             sourceReview: sourceReview, saveID: saveID, isSaveAs: isSaveAs)
                                          })
    }

    /// A tagged MP3 has already resolved the edits it covers. Keep any remaining edits
    /// as a draft before switching to the output.
    @discardableResult
    func openEncodedOutput(_ written: URL) -> Task<Void, Never>? {
        requestEpisodeLeave(then: .open(written), allowAutosave: false,
                            outputWarning: EncodeCopy.aacFallbackMessage(for: written))
    }

    @discardableResult
    private func reportOutputWarning(_ message: String?, after load: Task<Void, Never>?) -> Task<Void, Never>? {
        guard let message, let load else { return load }
        let document = pad.document
        return Task { @MainActor in
            await load.value
            guard pad.document == document, podcastAudioFile.podcast.url == document.fileURL else { return }
            let prior = podcastAudioFile.errorMessage
            podcastAudioFile.errorMessage = prior.map { $0 + "\n\n" + message } ?? message
        }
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
            let exportJob = pad.beginExport("Exporting chapter clips…")
            export.start(using: .shared, to: folder) { result in
                self.pad.aircheckExport = nil
                self.pad.endExport(exportJob)
                switch result {
                case .success(let clips):
                    PlatformWorkspace.revealOrShare(clips)
                case .failure(let error):
                    self.logger.error("Aircheck export failed: \(error.localizedDescription)")
                    self.podcastAudioFile.errorMessage = error.localizedDescription
                }
            }
        } catch {
            logger.error("Aircheck export could not start: \(error.localizedDescription)")
            podcastAudioFile.errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Window chrome

/// The iPad window: a navigation bar with Settings, Undo and Redo around the editor, the
/// Settings and Encode sheets, job progress and short notes.
struct PadRoot<Content: View>: View {
    @Bindable var pad: PadAppState
    let silenceSettings: SilenceSettingsStore
    @Environment(AudioFile.self) private var audioFile
    let encode: (PadAppState.EncodeOptions) -> Void
    /// Back to the start screen while opening or editing a session.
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
                            .disabled(audioFile.readOnlyReason != nil)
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

/// The metadata editor's Share button, disabled while it has no action.
struct PadShareButton: View {
    let action: (() -> Void)?

    var body: some View {
        Button { action?() } label: {
            Label("Share", systemImage: "square.and.arrow.up")
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .disabled(action == nil)
        .accessibilityLabel("Share")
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
        .sheetHosts()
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
                    Text(options.tagsFooter)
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
        .dialogCover()
    }
}
#endif
