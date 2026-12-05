//
//  StartView.swift
//  CastSnip
//
//  Main-window start screen and workspace switching. Left: edit the hosts' raw
//  tracks (drop two files). Right: edit an episode's metadata (drop one file).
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
    @Environment(Workspace.self) private var workspace

    var body: some View {
        HStack(spacing: 0) {
            #if os(iOS)
            ImportedListView()
            #else
            HostTracksDropPane()
            #endif
            Divider()
            EmptyPodcastView()   // the existing single-file metadata drop target
                .overlay(alignment: .top) {
                    Text("Edit Metadata").font(.headline).foregroundStyle(.secondary).padding(.top, 24)
                }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct HostTracksDropPane: View {
    @Environment(Workspace.self) private var workspace
    @State private var isTargeted = false
    /// A single dropped track waiting for its partner.
    @State private var pending: URL?

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "waveform.badge.plus")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("Edit Host Tracks").font(.title2)
            Text("Drop both hosts' raw tracks here to remove silence, fillers and long pauses, then review every edit.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            if let pending {
                HStack {
                    Image(systemName: "a.circle").foregroundStyle(.blue)
                    Text(pending.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Button { self.pending = nil } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.borderless)
                }
                Text("Now drop the other host's track.").font(.callout).foregroundStyle(.secondary)
            }
            Button("Choose Tracks…") { workspace.chooseHostTracks() }
            let saved = MultitrackEditorModel.savedEdits()
            if !saved.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Continue").font(.headline)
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
                .padding(.top, 12)
                .frame(maxWidth: 380, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
        .contentShape(Rectangle())
        .onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in
            load(providers)
            return true
        }
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.accentColor, lineWidth: 3)
                .padding(16)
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
