//
//  StartView.swift
//  CastSnip
//
//  Main-window start screen and workspace switching. The start screen draws the
//  workflow: Edit (drop two host tracks; they merge into one episode) then Finish
//  (chapters, title, art, MP3). Mac: a flow canvas. iPad: the Imported list.
//  The multitrack editor opens in the main window, replacing this screen.
//

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
import AutoEditKit
#endif
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Which editor the main window shows when a multitrack edit is open.
@MainActor
@Observable
final class Workspace {
    private(set) var multitrack: MultitrackEditorModel?
    /// Chapter title options for the file open in the main window.
    let chapterTitles: ChapterTitlesModel
    /// "Suggest Summary" for that file (the same transcript, notes and articles).
    let summary: SummarySuggestionModel
    /// The iPad Imported folder to search when a bookmark can't reopen the saved audio.
    @ObservationIgnored var importedFolder: URL?
    /// iPad: where the open edit is recorded for the next launch. Tests use their own suite.
    @ObservationIgnored var defaults: UserDefaults
    /// iPad: the review folder for edits opened here. Tests use a temporary folder.
    @ObservationIgnored var reviewsFolder: URL = MultitrackEditorModel.reviewsDirectory
    #if os(iOS)
    let restoreGate: LaunchRestoreGate
    #endif

    init(defaults: UserDefaults = .standard, restoreAtLaunch: Bool = false, paths: ContainerPaths = .init()) {
        self.defaults = defaults
        let titles = ChapterTitlesModel()
        chapterTitles = titles
        summary = SummarySuggestionModel(titles: titles)
        #if os(iOS)
        restoreGate = LaunchRestoreGate(defaults: restoreAtLaunch ? defaults : nil, paths: paths)
        importedFolder = ImportedFilesStore.shared.directory
        #endif
    }

    #if os(iOS)
    func observePlayback(of model: MultitrackEditorModel) {
        guard let player = model.player else { return }
        player.playbackChanged = { [weak self, weak model, weak player] playing in
            guard playing, let player else { return }
            guard model?.allowsInterruptionResume == true else {
                player.pause()
                return
            }
            Task { @MainActor in
                guard let model, self?.multitrack === model, !model.isClosed, model.player === player else {
                    player.pause()
                    return
                }
                guard player.isPlaying, !model.isPlaying else { return }
                guard model.allowsInterruptionResume else {
                    player.pause()
                    return
                }
                model.playbackDidStart(audition: nil)
            }
        }
    }
    #endif

    /// `reopening`: the review log a reopen expects to restore.
    @discardableResult
    func openHostTracks(_ urls: [URL], restore: Bool? = nil, reopening reviewFileName: String? = nil,
                        outputFrame: Int64? = nil, returning chapters: MetadataChapterReturn? = nil) -> Bool {
        guard urls.count == 2 else { return false }
        #if os(iOS)
        cancelTrackReopen()
        #endif
        // On iPad, save and detach the current edit before opening another.
        if let open = multitrack, open.detachesOnClose, !open.close() { explain(open); return false }
        multitrack?.stop()
        let model = MultitrackEditorModel(listDefaults: .standard)
        model.reviewsFolder = reviewsFolder
        #if os(iOS)
        SessionRestore.saveMultitrack(nil, defaults: defaults)   // the previous edit has closed
        // Changed tracks can load a different review. Allow saves only after checking its name.
        model.savesReviews = reviewFileName == nil
        model.transcribesInBackground = transcribesInBackground
        model.didSaveReview = { [weak self, weak model] name, frame in
            guard let self, let model, self.multitrack === model, !model.isClosed else { return }
            SessionRestore.saveMultitrack(name, outputFrame: frame, defaults: self.defaults)
        }
        #endif
        model.importTracks(urls, restore: restore, holdsBackgroundTranscript: reviewFileName != nil) { [weak self] loaded in
            guard self?.multitrack === loaded, let chapters else { return }
            #if os(iOS)
            if let reviewFileName {
                guard loaded.reviewLogURL?.lastPathComponent == reviewFileName else { return }
                loaded.savesReviews = true
            }
            #endif
            loaded.returnChapters(chapters)
        }
        multitrack = model
        savedEditCache = [:]
        #if os(iOS)
        recordWhenLoaded(model, reopening: reviewFileName, outputFrame: outputFrame)
        if reviewFileName == nil { restoreGate.finish(.edit) }
        #endif
        return true
    }

    func backToEdit(_ saved: MultitrackEditorModel.SavedEdit, audioFile: AudioFile, file: URL?,
                    beforeOpening: @escaping @MainActor @Sendable ([URL]) -> Bool = { _ in true }) {
        let chapters = MetadataChapterReturn(audioFile: audioFile, file: file, review: saved.url.lastPathComponent,
                                             defaults: defaults)
        continueEdit(saved, returning: chapters, beforeOpening: beforeOpening)
    }

    func continueEdit(_ saved: MultitrackEditorModel.SavedEdit, returning chapters: MetadataChapterReturn? = nil,
                      beforeOpening: @escaping @MainActor @Sendable ([URL]) -> Bool = { _ in true }) {
        let open: @MainActor @Sendable (Workspace, [URL]?) -> Bool = { workspace, urls in
            if let urls {
                guard beforeOpening(urls) else { return false }
                #if os(iOS)
                return workspace.openHostTracks(urls, restore: true, reopening: saved.url.lastPathComponent, returning: chapters)
                #else
                return workspace.openHostTracks(urls, restore: true, returning: chapters)
                #endif
            }
            PlatformDialog.inform("Choose the tracks again",
                                  message: "This edit was saved before tracks could be reopened automatically. Drop or choose \(saved.title) once; your edit will be restored.")
            return false
        }
        #if os(iOS)
        if let importedFolder {
            resolveTrackReopen(in: importedFolder, saved: { saved }, then: open)
            return
        }
        cancelTrackReopen()
        #endif
        _ = open(self, MultitrackEditorModel.reopenURLs(saved, importedFolder: importedFolder))
    }

    #if os(iOS)
    @ObservationIgnored private(set) var trackReopenTask: Task<Void, Never>?
    /// Tests can disable speech before the asynchronous reopen creates its model.
    @ObservationIgnored var transcribesInBackground = true

    func cancelTrackReopen() {
        guard let task = trackReopenTask else { return }
        task.cancel()
        trackReopenTask = nil
        restoreGate.finish(.edit)
    }

    private func resolveTrackReopen(in folder: URL?,
                                    saved: @escaping @Sendable () -> MultitrackEditorModel.SavedEdit?,
                                    then open: @escaping @MainActor @Sendable (Workspace, [URL]?) -> Bool) {
        cancelTrackReopen()
        trackReopenTask = Task.detached(priority: .userInitiated) { [weak self] in
            let tracks = saved().flatMap { MultitrackEditorModel.resolveReopenTracks($0, importedFolder: folder) }
            await MainActor.run { [weak self] in
                guard !Task.isCancelled, let self else {
                    tracks?.stopAccessing()
                    return
                }
                self.trackReopenTask = nil
                if !open(self, tracks?.urls) { tracks?.stopAccessing() }
            }
        }
    }

    /// At launch: reopens the edit that was open when the app ended. False when none was recorded.
    /// The record is removed first and written back once the edit has loaded, so an edit that
    /// never finishes loading is not tried again. A missing edit or track opens nothing.
    func reopenLastEdit() -> Bool {
        guard let saved = SessionRestore.multitrack(defaults: defaults) else { return false }
        // The episode record goes too, so an unfinished reopen leads to the start screen.
        SessionRestore.save(url: nil, playhead: 0, defaults: defaults)
        SessionRestore.saveMultitrack(nil, defaults: defaults)
        let url = reviewsFolder.appendingPathComponent(saved.name)
        resolveTrackReopen(in: importedFolder) {
            (try? ReviewLog.read(url)).map { .init(url: url, log: $0) }
        } then: { workspace, urls in
            guard let urls, urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }),
                  workspace.openHostTracks(urls, restore: true, reopening: saved.name, outputFrame: saved.outputFrame) else {
                workspace.restoreGate.finish(.edit)
                return false
            }
            return true
        }
        return true
    }

    /// Records the edit once its tracks have loaded. A reopen that did not restore
    /// the expected review log closes.
    private func recordWhenLoaded(_ model: MultitrackEditorModel, reopening name: String?, outputFrame: Int64?) {
        withObservationTracking {
            _ = model.status
        } onChange: { [weak self, weak model] in
            // This runs before the new status is stored. The task runs after the import has finished.
            Task { @MainActor [weak self, weak model] in
                guard let self, let model, self.multitrack === model, !model.isClosed else { return }
                if let name, model.plan == nil || model.reviewLogURL?.lastPathComponent != name {
                    self.finishClosing(model)
                } else if let plan = model.plan {
                    var restoredFrame: Int64?
                    if name != nil {
                        if let outputFrame, let room = plan.gapSegment(atOutput: outputFrame),
                           model.seconds(room.sourceStart) == model.playhead {
                            model.playheadOutput = (outputFrame, model.playhead)
                            restoredFrame = outputFrame
                        }
                        model.savesReviews = true
                    }
                    SessionRestore.saveMultitrack(model.reviewFileName, outputFrame: restoredFrame, defaults: self.defaults)
                    if name != nil {
                        self.restoreGate.finish(.edit)
                        model.startBackgroundTranscript()
                    }
                }
            }
        }
    }
    #endif

    /// The saved multitrack edit that made `file` (a mix or the MP3 encoded from it), if any.
    /// Cached per file (toolbars ask on every redraw; review logs are read from disk).
    func savedEdit(forFile file: URL) -> MultitrackEditorModel.SavedEdit? {
        let key = file.standardizedFileURL.path
        if let cached = savedEditCache[key] { return cached }
        let found = MixOrigin.savedEdit(for: file, in: MultitrackEditorModel.savedEdits(in: reviewsFolder), defaults: defaults)
        savedEditCache[key] = .some(found)
        return found
    }
    @ObservationIgnored private var savedEditCache: [String: MultitrackEditorModel.SavedEdit?] = [:]

    /// Ask before leaving an edit that hasn't been exported (review labels are autosaved).
    func closeMultitrack(confirm: Bool = true) {
        #if os(iOS)
        cancelTrackReopen()
        #endif
        guard let m = multitrack else { return }
        if confirm, !(m.plan?.edits.isEmpty ?? true) || !(m.plan?.silenceMutes.isEmpty ?? true), !m.exported {
            PlatformDialog.confirm("Close this edit?",
                                   message: "Your edit is saved. Reopen these tracks (or use Continue on the start screen) to pick up where you left off.",
                                   confirm: "Close") { [weak self] ok in
                if ok, self?.multitrack === m { self?.finishClosing(m) }
            }
            return
        }
        finishClosing(m)
    }

    private func finishClosing(_ m: MultitrackEditorModel) {
        guard m.close() else { explain(m); return }
        multitrack = nil
        #if os(iOS)
        m.didSaveReview = nil
        SessionRestore.saveMultitrack(nil, defaults: defaults)
        restoreGate.finish(.edit)
        #endif
        savedEditCache = [:]
    }

    /// Tell the user which condition kept the edit open.
    private func explain(_ m: MultitrackEditorModel) {
        if m.isRendering {
            PlatformDialog.inform("Export in progress", message: "Close the edit when the export has finished.")
        } else {
            PlatformDialog.inform("This edit couldn't be saved", message: m.reviewSaveError ?? "")
        }
    }

    /// File panel for two tracks (one panel with both selected, or one at a time).
    #if os(iOS)
    func chooseHostTracks(picker: FilePickerCenter = .shared,
                          beforeOpening: @escaping (@escaping () -> Void) -> Void = { $0() }) {
        cancelTrackReopen()
        picker.present(FilePickerRequest(types: [.mp3, .wav, .aiff, .mpeg4Audio], allowsMultiple: true) { [weak self] urls in
            guard urls.count >= 2 else { return }
            beforeOpening { self?.openHostTracks(Self.ordered(Array(urls.prefix(2)))) }
        })
    }
    #else
    func chooseHostTracks() {
        var urls: [URL] = []
        for title in ["Choose both hosts' tracks (or track A first)", "Choose track B (second host)"] {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.mp3, .wav, .aiff, .mpeg4Audio]
            panel.allowsMultipleSelection = urls.isEmpty
            panel.title = title
            guard panel.runModal() == .OK else { return }
            urls += panel.urls
            if urls.count >= 2 { break }
        }
        openHostTracks(Self.ordered(Array(urls.prefix(2))))
    }
    #endif

    /// Two files dropped or picked together have no order: sort by name (A first).
    nonisolated static func ordered(_ urls: [URL]) -> [URL] {
        urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}

struct StartView: View {
    var body: some View {
        #if os(iOS)
        ImportedListView()
        #else
        FlowStartView()
        #endif
    }
}

#if os(macOS)
/// A two-column grid, always left to right, centered across the window and pinned to the top:
///   Edit card ──merge→ Finish card      (same size)
///   Choose Tracks box   Finish-a-mix box (same size)
///   Continue cards
private struct FlowStartView: View {
    /// A single dropped track waiting for its partner, shared by the Edit card and the Choose Tracks box.
    @State private var pending: URL?

    var body: some View {
        GeometryReader { geo in
            let column = FlowLayoutMetrics.columnWidth(available: geo.size.width)
            ScrollView([.horizontal, .vertical]) {
                Grid(alignment: .top, horizontalSpacing: FlowLayoutMetrics.gap, verticalSpacing: 16) {
                    GridRow {
                        EditCard(pending: $pending).frame(width: column)
                            .zIndex(1)   // the arrow tip draws over the Finish card
                        FinishCard().frame(width: column)
                    }
                    GridRow {
                        ChooseTracksBox(pending: $pending).frame(width: column)
                        SkipToFinishBox().frame(width: column)
                    }
                    GridRow {
                        ContinueList().frame(width: column)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)   // rows take their content's height; extra window height isn't spread over them
                .padding(FlowLayoutMetrics.outerPadding)
                .frame(minWidth: geo.size.width, minHeight: geo.size.height, alignment: .top)   // centered across, pinned to the top
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

private struct StageCard<Content: View>: View {
    let label: String
    let tint: Color
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label.uppercased()).font(.caption.weight(.semibold)).tracking(0.8).foregroundStyle(tint)
            content
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(tint.opacity(0.4)))
    }
}

private extension View {
    /// The dashed action boxes under each stage card: a fixed height that fits two lines of text, so pairs always match.
    func flowBox(_ tint: Color) -> some View { modifier(FlowBox(tint: tint)) }
}

private struct FlowBox: ViewModifier {
    let tint: Color
    @ScaledMetric private var height = FlowLayoutMetrics.boxHeight

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12)
                .strokeBorder(tint.opacity(0.5), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])))
    }
}

private struct FinishCard: View {
    @State private var isTargeted = false

    var body: some View {
        StageCard(label: WorkflowCopy.finishLabel, tint: .finishLine) {
            Text(WorkflowCopy.finishTitle).font(.title2.weight(.semibold))
            Text(WorkflowCopy.finishDetail).foregroundStyle(.secondary).padding(.bottom, 8)
            ForEach(WorkflowCopy.finishRows, id: \.title) { row in
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.title).fontWeight(.medium)
                    Text(row.detail).font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
            }
            Spacer(minLength: 8)
            Label(WorkflowCopy.encodeChip, systemImage: "arrow.down.circle.fill")
                .font(.callout.weight(.bold))
                .foregroundStyle(.black.opacity(0.8))
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Color.finishLine, in: RoundedRectangle(cornerRadius: 8))
        }
        .accessibilityElement(children: .combine)
        .contentShape(Rectangle())
        .openAudioDrop(isTargeted: $isTargeted)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.finishLine, lineWidth: 3)
                .opacity(isTargeted ? 0.7 : 0)
                .allowsHitTesting(false)
        )
    }
}

/// "Choose the host tracks": the file panel, and the waiting-for-the-other-host state.
private struct ChooseTracksBox: View {
    @Environment(Workspace.self) private var workspace
    @Binding var pending: URL?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform.badge.plus")
                .font(.title2)
                .foregroundStyle(.blue)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(WorkflowCopy.chooseHeading).font(.headline)
                Text(pending.map { WorkflowCopy.pendingHint($0.lastPathComponent) } ?? WorkflowCopy.chooseDetail)
                    .font(.callout).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if pending != nil {
                Button { pending = nil } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .help("Forget the dropped track")
            }
            Button("Choose Tracks…") { workspace.chooseHostTracks() }
        }
        .padding(14)
        .flowBox(.blue)
        .hostTracksDrop(pending: $pending, cornerRadius: 12)
    }
}

/// "Already have a finished mix?": the existing single-file drop and Open… (⌘O).
private struct SkipToFinishBox: View {
    var body: some View {
        EmptyPodcastView(compact: true)
            .flowBox(.finishLine)
    }
}

private struct ContinueList: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        let saved = MultitrackEditorModel.savedEdits()
        if !saved.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(WorkflowCopy.continueHeading).font(.headline)
                ForEach(saved.prefix(5)) { s in
                    Button { workspace.continueEdit(s) } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(s.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                Text(s.summary)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.tertiary)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(EditPalette.resume.opacity(0.85)))
                        .contentShape(RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                    .help(s.canReopen ? "Reopen both tracks and restore this edit" : "Choose these tracks once; the edit will be restored")
                }
            }
        }
    }
}

private struct EditCard: View {
    @Environment(Workspace.self) private var workspace
    @Binding var pending: URL?

    private var lanes: HostLanes { HostLanes(pending: pending) }

    var body: some View {
        StageCard(label: WorkflowCopy.editLabel, tint: .blue) {
            Text(WorkflowCopy.editTitle).font(.title2.weight(.semibold))
            Text(WorkflowCopy.editDetail).foregroundStyle(.secondary).padding(.bottom, 8)
            VStack(spacing: 10) {
                HostLaneView(lane: .a, file: lanes.a, isNext: lanes.nextEmptyLane == .a && pending != nil)
                HostLaneView(lane: .b, file: lanes.b, isNext: lanes.nextEmptyLane == .b && pending != nil)
            }
            .background(alignment: .trailing) {
                // Behind the lanes, above the card: straight runs that curve in, starting just under each lane's
                // right edge, merging in the gap into the green arrow, whose tip lands just inside the Finish card.
                let behindLanes: CGFloat = 8, curves: CGFloat = 80
                let total = FlowLayoutMetrics.gap + 24 + behindLanes
                HStack(spacing: -14) {
                    MergeGraphic().frame(width: curves).zIndex(1)   // square ends float on top of the arrow's tail
                    FlowArrow()
                }
                .frame(width: total, alignment: .leading)
                .offset(x: total - behindLanes)
            }
        }
        .hostTracksDrop(pending: $pending, cornerRadius: 14)
    }
}

/// Two audio files dropped together, or one at a time (A then B), open the multitrack editor.
/// Shared by the Edit card and the Choose Tracks box.
private struct HostTracksDrop: ViewModifier {
    @Environment(Workspace.self) private var workspace
    @Binding var pending: URL?
    let cornerRadius: CGFloat
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in
                load(providers)
                return true
            }
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .opacity(isTargeted ? 0.7 : 0)
                    .allowsHitTesting(false)
            )
    }

    private func load(_ providers: [NSItemProvider]) {
        let group = DispatchGroup()
        var urls: [URL] = []
        let lock = NSLock()
        for p in providers.prefix(2) {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url { lock.lock(); urls.append(url); lock.unlock() }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let audio = urls.filter { ["mp3", "wav", "aif", "aiff", "m4a"].contains($0.pathExtension.lowercased()) }
            if audio.count >= 2 {
                pending = nil
                workspace.openHostTracks(Workspace.ordered(Array(audio.prefix(2))))
            } else if let one = audio.first {
                if let first = pending, first != one {
                    pending = nil
                    workspace.openHostTracks([first, one])   // one at a time: drop order is A, B
                } else {
                    pending = one
                }
            }
        }
    }
}

private extension View {
    func hostTracksDrop(pending: Binding<URL?>, cornerRadius: CGFloat) -> some View {
        modifier(HostTracksDrop(pending: pending, cornerRadius: cornerRadius))
    }
}
#endif

#Preview("Launch page") {
    StartView()
        .environment(Workspace())
        .environment(AudioFile())
        #if os(macOS)
        .frame(width: 1180, height: 760)
        #endif
}

#if os(macOS)
#Preview("Launch page, narrow") {
    StartView()
        .environment(Workspace())
        .environment(AudioFile())
        .frame(width: 900, height: 600)
}
#endif
