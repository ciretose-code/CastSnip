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
#else
import UIKit
#endif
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

    init() {
        let titles = ChapterTitlesModel()
        chapterTitles = titles
        summary = SummarySuggestionModel(titles: titles)
    }

    func openHostTracks(_ urls: [URL], restore: Bool? = nil) {
        guard urls.count == 2 else { return }
        multitrack?.stop()
        let model = MultitrackEditorModel()
        model.importTracks(urls, restore: restore)
        multitrack = model
        savedEditCache = [:]
    }

    func continueEdit(_ saved: MultitrackEditorModel.SavedEdit) {
        guard let urls = MultitrackEditorModel.reopenURLs(saved) else {
            PlatformDialog.inform("Choose the tracks again",
                                  message: "This edit was saved before tracks could be reopened automatically. Drop or choose \(saved.title) once; your edit will be restored.")
            return
        }
        openHostTracks(urls, restore: true)
    }

    /// The saved multitrack edit that made `file` (a mix or the MP3 encoded from it), if any.
    /// Cached per file (toolbars ask on every redraw; review logs are read from disk).
    func savedEdit(forFile file: URL) -> MultitrackEditorModel.SavedEdit? {
        let key = file.standardizedFileURL.path
        if let cached = savedEditCache[key] { return cached }
        let found = MixOrigin.savedEdit(for: file, in: MultitrackEditorModel.savedEdits())
        savedEditCache[key] = .some(found)
        return found
    }
    @ObservationIgnored private var savedEditCache: [String: MultitrackEditorModel.SavedEdit?] = [:]

    /// Ask before leaving an edit that hasn't been exported (review labels are autosaved).
    func closeMultitrack(confirm: Bool = true) {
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
        m.saveReviewNow()
        m.stop()
        multitrack = nil
        savedEditCache = [:]
    }

    /// File panel for two tracks (one panel with both selected, or one at a time).
    func chooseHostTracks() {
        #if os(iOS)
        PlatformFilePicker.open(types: [.mp3, .wav, .aiff, .mpeg4Audio], allowsMultiple: true) { [weak self] urls in
            guard urls.count >= 2 else { return }
            self?.openHostTracks(Self.ordered(Array(urls.prefix(2))))
        }
        #else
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
        #endif
    }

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
/// Edit card → merge and arrow → Finish card, with Continue under Edit and the
/// one-file "skip to Finish" drop under Finish. Narrow windows stack the same pieces.
private struct FlowStartView: View {
    private static let laneBlockHeight: CGFloat = 62 * 2 + 10
    private static let connectorWidth: CGFloat = 104

    var body: some View {
        ScrollView {
            ViewThatFits(in: .horizontal) {
                wide.frame(minWidth: 860, idealWidth: 860, maxWidth: .infinity)
                stacked
            }
            .padding(32)
            .frame(maxWidth: 1100)
            .frame(maxWidth: .infinity)
        }
    }

    private var wide: some View {
        HStack(alignment: .top, spacing: Self.connectorWidth - 40) {
            VStack(spacing: 16) {
                EditCard(connector: .sideways)
                ContinueList()
            }
            VStack(spacing: 16) {
                FinishCard()
                SkipToFinishBox()
            }
        }
    }

    private var stacked: some View {
        VStack(spacing: 8) {
            EditCard(connector: .none)
            MergeGraphic(vertical: true).frame(height: 56).padding(.horizontal, 60)
            FlowArrow(down: true)
            FinishCard()
            SkipToFinishBox().padding(.top, 8)
            ContinueList().padding(.top, 8)
        }
        .frame(maxWidth: 560)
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
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(tint.opacity(0.4)))
    }
}

private struct FinishCard: View {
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
            Label(WorkflowCopy.encodeChip, systemImage: "arrow.down.circle.fill")
                .font(.callout.weight(.bold))
                .foregroundStyle(.black.opacity(0.8))
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Color.finishLine, in: RoundedRectangle(cornerRadius: 8))
                .padding(.top, 8)
        }
        .accessibilityElement(children: .combine)
    }
}

/// "Already have a finished mix?": the existing single-file drop and Open… (⌘O).
private struct SkipToFinishBox: View {
    var body: some View {
        EmptyPodcastView(compact: true)
            .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.finishLine.opacity(0.5), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])))
    }
}

private struct ContinueList: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        let saved = MultitrackEditorModel.savedEdits()
        if !saved.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Continue where you left off").font(.headline)
                ForEach(saved.prefix(5)) { s in
                    Button { workspace.continueEdit(s) } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(s.title).lineLimit(1).truncationMode(.middle)
                            Text("Saved \(s.log.updated.formatted(date: .abbreviated, time: .shortened)) · \(s.log.records.count) edits · \(s.log.records.filter { $0.decision != nil }.count) reviewed")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .linkButtonStyle()
                    .help(s.canReopen ? "Reopen both tracks and restore this edit" : "Choose these tracks once; the edit will be restored")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
        }
    }
}

private struct EditCard: View {
    enum Connector { case sideways, none }

    @Environment(Workspace.self) private var workspace
    let connector: Connector
    @State private var isTargeted = false
    /// A single dropped track waiting for its partner.
    @State private var pending: URL?

    private var lanes: HostLanes { HostLanes(pending: pending) }

    var body: some View {
        StageCard(label: WorkflowCopy.editLabel, tint: .blue) {
            Text(WorkflowCopy.editTitle).font(.title2.weight(.semibold))
            Text(WorkflowCopy.editDetail).foregroundStyle(.secondary).padding(.bottom, 8)
            VStack(spacing: 10) {
                HostLaneView(lane: .a, file: lanes.a, isNext: lanes.nextEmptyLane == .a && pending != nil)
                HostLaneView(lane: .b, file: lanes.b, isNext: lanes.nextEmptyLane == .b && pending != nil)
            }
            .overlay(alignment: .trailing) {
                if connector == .sideways {
                    HStack(spacing: 0) {
                        MergeGraphic().frame(width: 52)
                        FlowArrow()
                    }
                    .frame(width: 104, alignment: .leading)
                    .offset(x: 104)
                }
            }
            HStack(spacing: 12) {
                Button("Choose Tracks…") { workspace.chooseHostTracks() }
                if let pending {
                    Text("\(pending.lastPathComponent) added. Now drop the other host's track.")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Button { self.pending = nil } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.borderless)
                } else {
                    Text("or drop both files anywhere on this card").font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 8)
        }
        .contentShape(Rectangle())
        .onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in
            load(providers)
            return true
        }
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.accentColor, lineWidth: 3)
                .opacity(isTargeted ? 0.7 : 0)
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
#endif
