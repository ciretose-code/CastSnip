//
//  ImportedListView.swift
//  CastSnip (iPad)
//
//  The start screen's Imported list: audio copied into the app (Open in… from Google Drive,
//  Share, the Files picker, drops). Tap a file to open it in the metadata editor. In Select
//  mode, check two files as a multitrack edit's host tracks (in the order the names suggest,
//  track A first). Long-press for Edit Metadata and Delete. A funnel above the list draws the
//  Edit → Finish workflow; its lanes show the checked files.
//  Saved multitrack edits are listed above the files. A tap reopens one in the editor where it was last changed.
//

import SwiftUI
import Synchronization
import UniformTypeIdentifiers

struct ImportedListView: View {
    @Environment(\.openPodcast) private var openPodcast
    @Environment(Workspace.self) private var workspace
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var store = ImportedFilesStore.shared
    @State private var selection = Set<URL>()
    @State private var selecting = false
    @State private var isTargeted = false
    /// Read when the screen appears because each read decodes every saved log.
    @State private var savedEdits: [MultitrackEditorModel.SavedEdit] = []
    /// Where each listed edit continues, by review file. Read with `savedEdits`.
    @State private var continueTargets: [URL: PadNavigation.ContinueTarget] = [:]

    private var selected: [ImportedFile] { store.files.filter { selection.contains($0.url) } }
    private var nothingImported: Bool { store.files.isEmpty && store.importing.isEmpty }
    private var continuing: [MultitrackEditorModel.SavedEdit] {
        Self.continueRows(savedEdits, selecting: selecting)
    }

    /// The saved edits offered above the files are the first three, hidden while choosing tracks.
    static func continueRows(_ saved: [MultitrackEditorModel.SavedEdit], selecting: Bool) -> [MultitrackEditorModel.SavedEdit] {
        selecting ? [] : Array(saved.prefix(3))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Imported").font(.title2.bold())
                Spacer()
                if !store.files.isEmpty {
                    Button(selecting ? "Done" : "Select") {
                        selecting.toggle()
                        selection = []
                        if selecting { workspace.cancelTrackReopen() }
                    }
                    .accessibilityIdentifier("importedSelect")
                }
                Button { PlatformFilePicker.open(types: ImportedFilesStore.audioTypes, allowsMultiple: true, done: importAll) } label: {
                    Label("Import…", systemImage: "square.and.arrow.down")
                }
            }
            .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 8)

            PadFunnelHeader(lanes: HostLanes(selection: selecting ? selection : []),
                            compact: PadFunnelLayout.isCompact(fileCount: store.files.count, narrow: sizeClass == .compact))

            if nothingImported && continuing.isEmpty {
                nothingImportedNotice
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    List {
                        if !continuing.isEmpty {
                            Section {
                                ForEach(continuing) { saved in continueRow(saved) }
                            } header: {
                                Text(WorkflowCopy.continueHeading).textCase(nil)
                            }
                        }
                        if nothingImported {
                            nothingImportedNotice
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        }
                        ForEach(store.importing) { item in importingRow(item) }
                        ForEach(store.files) { f in
                            row(f)
                                .id(f.url)
                                .listRowBackground(store.highlighted == f.url ? Color.accentColor.opacity(0.15) : nil)
                        }
                    }
                    .onChange(of: store.highlighted, initial: true) { _, url in
                        if let url { withAnimation { proxy.scrollTo(url, anchor: .center) } }
                    }
                }
            }

            if let error = store.lastError {
                Text(error).font(.caption).foregroundStyle(.red).padding(.horizontal, 20).padding(.bottom, 6)
            }
            DraftDeletionErrors(store: store).padding(.horizontal, 20)
            actions
        }
        .onAppear {
            store.reload()
            reloadContinue()
        }
        .onChange(of: store.encodesFinished) { reloadContinue() }
        .onChange(of: store.files.isEmpty) { _, empty in
            if empty {
                selecting = false
                selection = []
            }
        }
        .onDrop(of: [.audio, .fileURL], isTargeted: $isTargeted) { providers in
            PadDrop.receiveAudioBatch(providers) { await store.importBatch($0) }
        }
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 3).padding(8)
            .opacity(isTargeted ? 0.7 : 0).allowsHitTesting(false))
    }

    private var nothingImportedNotice: some View {
        ContentUnavailableView {
            Label("Nothing imported yet", systemImage: "tray")
        } description: {
            Text("In Google Drive or Files, use Open in… or Share › CastSnip. Or tap Import… to pick files.")
        }
    }

    private func reloadContinue() {
        savedEdits = MultitrackEditorModel.savedEdits()
        continueTargets = Dictionary(uniqueKeysWithValues: Self.continueRows(savedEdits, selecting: false).map {
            ($0.url, PadNavigation.continueTarget(for: $0, drafts: store.drafts))
        })
    }

    /// Opens the mix if the edit still continues there, otherwise the multitrack editor.
    private func continueInMetadata(_ saved: MultitrackEditorModel.SavedEdit, shown: PadNavigation.ContinueTarget,
                                    fromMenu: Bool = false) {
        if let mix = PadNavigation.continueMix(for: saved, shown: shown, fromMenu: fromMenu, drafts: store.drafts) {
            openPodcast(mix)
        } else {
            workspace.continueEdit(saved)
        }
    }

    /// The padding is inside the button label so the whole row takes the tap.
    private func continueRow(_ saved: MultitrackEditorModel.SavedEdit) -> some View {
        let target = continueTargets[saved.url] ?? .init()
        return Button { continueInMetadata(saved, shown: target) } label: {
            HStack(spacing: 10) {
                Image(systemName: "slider.horizontal.below.rectangle").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(saved.title).lineLimit(1).truncationMode(.middle)
                    Text(target.detail(saved.summary)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 20).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets())
        .accessibilityIdentifier("continue-\(saved.title)")
        .contextMenu {
            if target.mix != nil {
                Button("Metadata") { continueInMetadata(saved, shown: target, fromMenu: true) }
                Button("Multitrack Edit") { workspace.continueEdit(saved) }
            }
        }
    }

    private func row(_ f: ImportedFile) -> some View {
        Button {
            store.tapEpisode(f, selecting: selecting, selection: &selection, open: openPodcast)
        } label: {
            HStack(spacing: 10) {
                if selecting {
                    Image(systemName: selection.contains(f.url) ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selection.contains(f.url) ? Color.accentColor : .secondary)
                        .font(.title3)
                }
                Image(systemName: AudioFile.isMP3(f.url) ? "music.note" : "waveform")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(f.name).lineLimit(1).truncationMode(.middle)
                    Text("\(ByteCountFormatter.string(fromByteCount: f.size, countStyle: .file)) · \(f.added.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !selecting {
                    Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("imported-\(f.name)")
        .contextMenu {
            Button("Edit Metadata") { openPodcast(f.url) }
            Button("Delete", role: .destructive) { store.remove(f); selection.remove(f.url) }
        }
        .swipeActions {
            Button("Delete", role: .destructive) { store.remove(f); selection.remove(f.url) }
        }
    }

    /// A file still being read in, with Cancel.
    private func importingRow(_ item: ImportedFilesStore.Importing) -> some View {
        HStack(spacing: 10) {
            ProgressView()
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                if item.waitingCount > 0 {
                    Text("\(item.waitingCount) more waiting").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Cancel") { store.cancelImport(item.id) }
                .buttonStyle(.borderless)
        }
        .accessibilityIdentifier("importing-\(item.name)")
    }

    private var actions: some View {
        // One row when it fits. In a narrow row the hint wraps to two lines under the button.
        ViewThatFits(in: .horizontal) {
            actionRow(AnyLayout(HStackLayout(spacing: 12)), hintLines: 1)
            actionRow(AnyLayout(VStackLayout(alignment: .leading, spacing: 8)), hintLines: 2)
        }
        .labelStyle(.titleAndIcon)
        .padding(16)
        .background(.bar)
    }

    /// The Edit Host Tracks button (in Select mode) and the hint, side by side or stacked.
    private func actionRow(_ layout: AnyLayout, hintLines: Int) -> some View {
        layout {
            if selecting {
                Button {
                    let urls = Workspace.ordered(selected.map(\.url))
                    workspace.openHostTracks(urls)
                } label: { Label("Edit Host Tracks", systemImage: "waveform.badge.plus") }
                    .buttonStyle(.borderedProminent)
                    .fixedSize()
                    .disabled(!PadNavigation.canEditHostTracks(selectedCount: selected.count))
            }
            Text(hint).font(.caption).foregroundStyle(.secondary).lineLimit(hintLines)
                .frame(maxWidth: .infinity, alignment: hintLines == 1 ? .trailing : .leading)
        }
    }

    private var hint: String {
        guard selecting else { return WorkflowCopy.padSelectHint }
        switch selected.count {
        case 2: return Self.hostTracksHint(selected.map(\.url))
        default: return "Check both hosts' tracks (\(selected.count) of 2)."
        }
    }

    /// The hint for two checked files: their names in track order (A first), and that a saved edit continues.
    static func hostTracksHint(_ urls: [URL]) -> String {
        "Host tracks: \(Workspace.ordered(urls).map(\.lastPathComponent).joined(separator: " (A), ")) (B). "
            + "A saved edit of these tracks continues where you left off."
    }

    private func importAll(_ urls: [URL]) {
        Task { await store.importAll(urls) }
    }
}

/// Settings › Storage: what's imported and exported, and deleting it.
struct ImportedFilesSettingsView: View {
    @State private var store = ImportedFilesStore.shared
    @State private var exports: [URL] = []

    var body: some View {
        Form {
            Section {
                ForEach(store.files) { f in
                    LabeledContent(f.name, value: ByteCountFormatter.string(fromByteCount: f.size, countStyle: .file))
                }
                // collect first: each removal reloads the list, which would shift the remaining indexes
                .onDelete { idx in for f in idx.map({ store.files[$0] }) { store.remove(f) } }
                if store.files.isEmpty { Text("None").foregroundStyle(.secondary) }
                DraftDeletionErrors(store: store)
            } header: { Text("Imported") } footer: {
                Text("Copies of the audio you opened. Delete an episode's files once you've exported it; swipe to delete.")
            }
            Section {
                ForEach(exports, id: \.self) { u in Text(u.lastPathComponent) }
                    .onDelete { idx in
                        for i in idx { try? FileManager.default.removeItem(at: exports[i]) }
                        reloadExports()
                    }
                if exports.isEmpty { Text("None").foregroundStyle(.secondary) }
            } header: { Text("Exports") } footer: {
                Text("Also in Files › On My iPad › CastSnip › Exports.")
            }
        }
        .onAppear { store.reload(); reloadExports() }
    }

    private func reloadExports() {
        exports = ((try? FileManager.default.contentsOfDirectory(at: ExportsFolder.url, includingPropertiesForKeys: nil,
                                                                  options: [.skipsHiddenFiles])) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

private struct DraftDeletionErrors: View {
    let store: ImportedFilesStore

    var body: some View {
        ForEach(store.draftDeletionErrors.keys.sorted { $0.path < $1.path }, id: \.self) { url in
            if let error = store.draftDeletionErrors[url] {
                VStack(alignment: .leading, spacing: 4) {
                    Text(error.localizedDescription).font(.caption).foregroundStyle(.red)
                    if error.canRetry {
                        Button("Retry Draft Deletion") { store.retryDraftDeletion(for: url) }
                    }
                }
            }
        }
    }
}

/// Audio dropped from Files or another app: the dropped file is a temporary copy that lives
/// only during the callback, so it is copied to a holding folder first, then imported.
/// An item that carries only a file URL is copied from that URL when it names an audio file.
enum PadDrop {
    /// A drop on the editor: the file is imported while its holding copy still exists, then the
    /// app's copy opens. An import error goes to `failed`.
    @MainActor
    static func receiveAudio(_ providers: [NSItemProvider], into store: ImportedFilesStore,
                             then open: @escaping @MainActor (URL) -> Void,
                             failed: @escaping @MainActor (String) -> Void) {
        receiveAudioBatch(providers) { items in
            for case .file(let url) in items {
                do {
                    open(try await store.importFile(url))
                } catch is CancellationError {
                    // The import was cancelled from the Imported list.
                } catch {
                    failed(error.localizedDescription)
                }
            }
        }
    }

    /// Starts loading during the drop. Staged files are available until `finish` (and any import it awaits) returns.
    @MainActor
    @discardableResult
    static func receiveAudioBatch(_ providers: [NSItemProvider],
                                  then finish: @escaping @MainActor ([ImportedFilesStore.BatchItem]) async -> Void) -> Bool {
        // A nil type means the provider offers a file URL without an audio type.
        let accepted = providers.compactMap { provider -> (NSItemProvider, String?)? in
            if let type = PadNavigation.dropAudioTypeIdentifiers.first(where: provider.hasItemConformingToTypeIdentifier) {
                return (provider, type)
            }
            return provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) ? (provider, nil) : nil
        }
        guard !accepted.isEmpty else { return false }

        var items = [ImportedFilesStore.BatchItem?](repeating: nil, count: accepted.count)
        var remaining = accepted.count
        for (index, (provider, type)) in accepted.enumerated() {
            let suggestedName = provider.suggestedName
            let collect: @Sendable (ImportedFilesStore.BatchItem) -> Void = { item in
                Task { @MainActor in
                    items[index] = item
                    remaining -= 1
                    guard remaining == 0 else { return }
                    let batch = items.compactMap { $0 }
                    await finish(batch)
                    for case .file(let url) in batch {
                        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                    }
                }
            }
            if let type {
                _ = provider.loadFileRepresentation(forTypeIdentifier: type) { temporary, error in
                    collect(stageAudio(temporary, suggestedName: suggestedName, type: type, loadError: error))
                }
            } else {
                loadFileURL(from: provider) { url, error in
                    collect(stageFileURL(url, suggestedName: suggestedName, loadError: error))
                }
            }
        }
        return true
    }

    /// Starts both supported requests during the drop and resolves one URL after they complete.
    private static func loadFileURL(from provider: NSItemProvider,
                                    then finish: @escaping @Sendable (URL?, (any Error)?) -> Void) {
        let loadsObject = provider.canLoadObject(ofClass: URL.self)
        typealias Response = (url: URL?, error: (any Error)?)
        let responses = Mutex((remaining: loadsObject ? 2 : 1, object: Response(nil, nil), data: Response(nil, nil)))
        @Sendable func receive(_ response: Response, fromObject: Bool) {
            let resolved = responses.withLock { state -> Response? in
                if fromObject {
                    state.object = response
                } else {
                    state.data = response
                }
                state.remaining -= 1
                guard state.remaining == 0 else { return nil }
                // The URL object can carry security scope for the original file.
                let url = state.object.url.flatMap { $0.isFileURL ? $0 : nil } ?? state.data.url
                return (url, state.object.error ?? state.data.error)
            }
            if let resolved { finish(resolved.url, resolved.error) }
        }

        if loadsObject {
            _ = provider.loadObject(ofClass: URL.self) { url, error in
                receive((url, error), fromObject: true)
            }
        }
        _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, error in
            let url = data.flatMap { URL(dataRepresentation: $0, relativeTo: nil, isAbsolute: true) }
            receive((url, error), fromObject: false)
        }
    }

    static func stageAudio(_ temporary: URL?, suggestedName: String?, type: String,
                           loadError: (any Error)?) -> ImportedFilesStore.BatchItem {
        let name = PadNavigation.stagedDropName(suggested: suggestedName, temporary: temporary, typeIdentifier: type)
        guard let temporary else {
            let message = loadError.map { "The dropped file couldn’t be loaded: \($0.localizedDescription)" }
                ?? "The dropped file couldn’t be loaded."
            return .stagingFailure(name: name, message: message)
        }
        return stageAudio(temporary, named: name)
    }

    private static func stageAudio(_ source: URL, named name: String) -> ImportedFilesStore.BatchItem {
        let holding = FileManager.default.temporaryDirectory.appendingPathComponent("Dropped-\(UUID().uuidString)", isDirectory: true)
        let copy = holding.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: holding, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: copy)
            return .file(copy)
        } catch {
            try? FileManager.default.removeItem(at: holding)
            return stagingCopyFailure(name: name, error: error)
        }
    }

    private static func stagingCopyFailure(name: String, error: (any Error)?) -> ImportedFilesStore.BatchItem {
        let message = error.map { "The dropped file couldn’t be copied: \($0.localizedDescription)" }
            ?? "The dropped file couldn’t be copied."
        return .stagingFailure(name: name, message: message)
    }

    /// Copies the local audio file named by a dropped file URL.
    static func stageFileURL(_ url: URL?, suggestedName: String?,
                             loadError: (any Error)?) -> ImportedFilesStore.BatchItem {
        guard let url, url.isFileURL else {
            return stageAudio(nil, suggestedName: suggestedName, type: "public.audio", loadError: loadError)
        }
        let name = PadNavigation.stagedDropName(suggested: suggestedName, temporary: url)
        guard ImportedFilesStore.isAudio(url) else {
            return .stagingFailure(name: name, message: ImportError.notAudio(name).localizedDescription)
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }

        var staged: ImportedFilesStore.BatchItem?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { readable in
            do {
                guard try readable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    staged = .stagingFailure(name: name, message: "The dropped item isn’t a regular file.")
                    return
                }
                staged = stageAudio(readable, named: name)
            } catch {
                staged = stagingCopyFailure(name: name, error: error)
            }
        }
        return staged ?? stagingCopyFailure(name: name, error: coordinationError)
    }
}
